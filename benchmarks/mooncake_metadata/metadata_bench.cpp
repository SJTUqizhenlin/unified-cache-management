#include <gflags/gflags.h>
#include <glog/logging.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <future>
#include <iostream>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <random>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#include "master_client.h"

DEFINE_string(master, "127.0.0.1:50051", "Master RPC address");
DEFINE_uint32(clients, 4, "Logical clients (one virtual segment each)");
DEFINE_uint64(puts, 1000, "Total number of logical Put batches");
DEFINE_uint64(gets, 1000, "Total number of GetReplicaList batches");
DEFINE_uint32(batch_size, 32, "Keys per Put or Get batch");
DEFINE_uint64(get_begin, 0, "First query key ID (inclusive)");
DEFINE_uint64(get_end, 0,
              "Last query key ID (exclusive); 0 means puts * batch_size");
DEFINE_uint64(put_rate, 0, "Global Put batches/s; 0 means unlimited");
DEFINE_uint64(get_rate, 0, "Global Get batches/s; 0 means unlimited");
DEFINE_uint64(object_bytes, 1024, "Virtual allocation size per key");
DEFINE_uint64(seed, 42, "Seed for uniform query sampling");

namespace {
using Clock = std::chrono::steady_clock;
using mooncake::ErrorCode;
using mooncake::ReplicaType;
using namespace std::chrono_literals;

constexpr uintptr_t kBase = 0x200000000ULL;
constexpr uint64_t kGiB = 1ULL << 30;

std::string Key(uint64_t index) {
    return "metadata-bench/" + std::to_string(index);
}

void ValidateCount(uint64_t count, uint64_t batch_size) {
    if (count > std::numeric_limits<uint64_t>::max() / batch_size) {
        throw std::invalid_argument("batch count * batch_size overflows");
    }
}

class Client {
   public:
    Client(uint32_t index, uint64_t segment_bytes)
        : rpc_(mooncake::generate_uuid()) {
        const auto result = rpc_.Connect(FLAGS_master);
        if (result != ErrorCode::OK) {
            throw std::runtime_error("Connect: " + mooncake::toString(result));
        }
        segment_.id = mooncake::generate_uuid();
        segment_.name = "metadata-bench-" + std::to_string(index);
        segment_.te_endpoint = segment_.name;
        segment_.base = kBase + index * segment_bytes;
        segment_.size = segment_bytes;
        const auto mounted = rpc_.ReMountSegment({segment_});
        if (!mounted) {
            throw std::runtime_error("ReMountSegment: " +
                                     mooncake::toString(mounted.error()));
        }
    }

    ~Client() {
        const auto unmounted = rpc_.UnmountSegment(segment_.id);
        if (!unmounted) {
            LOG(WARNING) << "UnmountSegment: "
                         << mooncake::toString(unmounted.error());
        }
    }

    bool Ping() {
        const auto result = rpc_.Ping();
        return result &&
               result->client_status != mooncake::ClientStatus::NEED_REMOUNT;
    }

    uint64_t Put(const std::vector<std::string>& keys) {
        std::vector<std::vector<uint64_t>> sizes(keys.size(),
                                                 {FLAGS_object_bytes});
        mooncake::ReplicateConfig config;
        config.replica_num = 1;
        config.preferred_segments = {segment_.name};
        const auto started = rpc_.BatchPutStart(keys, sizes, config);
        CheckSize("BatchPutStart", keys.size(), started.size());
        std::vector<mooncake::ObjectMeta> objects;
        std::vector<std::string> allocated;
        for (size_t i = 0; i < keys.size(); ++i) {
            if (started[i]) {
                allocated.push_back(keys[i]);
                objects.emplace_back(keys[i], std::nullopt);
            }
        }
        for (const auto& result : started) {
            if (!result) {
                Revoke(allocated);
                throw std::runtime_error("BatchPutStart: " +
                                         mooncake::toString(result.error()));
            }
        }
        const auto ended = rpc_.BatchPutEnd(objects, ReplicaType::MEMORY);
        CheckSize("BatchPutEnd", keys.size(), ended.size());
        allocated.clear();
        std::optional<ErrorCode> error;
        for (size_t i = 0; i < keys.size(); ++i) {
            if (!ended[i]) {
                allocated.push_back(keys[i]);
                error = ended[i].error();
            }
        }
        if (error) {
            Revoke(allocated);
            throw std::runtime_error("BatchPutEnd: " +
                                     mooncake::toString(*error));
        }
        return keys.size();
    }

    uint64_t Get(const std::vector<std::string>& keys) {
        const auto results = rpc_.BatchGetReplicaList(keys);
        CheckSize("BatchGetReplicaList", keys.size(), results.size());
        uint64_t hits = 0;
        for (const auto& result : results) {
            if (result && !result->replicas.empty()) {
                ++hits;
            } else if (result || result.error() != ErrorCode::OBJECT_NOT_FOUND) {
                throw std::runtime_error(
                    result ? "BatchGetReplicaList: empty replica list"
                           : "BatchGetReplicaList: " +
                                 mooncake::toString(result.error()));
            }
        }
        return hits;
    }

   private:
    static void CheckSize(const char* operation, size_t expected, size_t actual) {
        if (expected != actual) {
            throw std::runtime_error(std::string(operation) +
                                     ": unexpected result count " +
                                     std::to_string(actual));
        }
    }

    void Revoke(const std::vector<std::string>& keys) {
        if (keys.empty()) return;
        const auto results = rpc_.BatchPutRevoke(keys, ReplicaType::MEMORY);
        CheckSize("BatchPutRevoke", keys.size(), results.size());
        for (const auto& result : results) {
            if (!result) {
                LOG(WARNING) << "BatchPutRevoke: "
                             << mooncake::toString(result.error());
            }
        }
    }

    mooncake::MasterClient rpc_;
    mooncake::Segment segment_;
};

struct Samples {
    uint64_t hits = 0;
    std::vector<double> latency_us;
    Clock::time_point last_completion;
};

void RunPhase(const std::vector<std::unique_ptr<Client>>& clients, bool put,
              uint64_t count, uint64_t rate, uint64_t get_end,
              std::atomic<bool>& failed) {
    if (!count) return;
    const auto interval =
        rate ? std::chrono::ceil<Clock::duration>(
                   std::chrono::duration<double>(1.0 / rate))
             : Clock::duration::zero();
    std::mutex scheduler;
    auto next = Clock::now();
    const auto begin = next;
    std::vector<std::future<Samples>> workers;
    for (size_t client = 0; client < clients.size(); ++client) {
        workers.push_back(std::async(std::launch::async, [&, client] {
            Samples samples;
            try {
                std::vector<std::string> keys;
                keys.reserve(FLAGS_batch_size);
                std::uniform_int_distribution<uint64_t> query(
                    put ? 0 : FLAGS_get_begin, put ? 0 : get_end - 1);
                std::mt19937_64 rng;
                rng.seed(FLAGS_seed + client);
                for (uint64_t id = client; id < count && !failed.load();) {
                    keys.clear();
                    for (uint32_t i = 0; i < FLAGS_batch_size; ++i) {
                        keys.push_back(Key(put ? id * FLAGS_batch_size + i
                                               : query(rng)));
                    }
                    if (rate) {
                        std::lock_guard lock(scheduler);
                        if (failed.load()) break;
                        std::this_thread::sleep_until(next);
                        if (failed.load()) break;
                        next = Clock::now() + interval;
                    }
                    const auto start = Clock::now();
                    samples.hits += put ? clients[client]->Put(keys)
                                        : clients[client]->Get(keys);
                    samples.last_completion = Clock::now();
                    samples.latency_us.push_back(
                        std::chrono::duration<double, std::micro>(
                            samples.last_completion - start)
                            .count());
                    if (count - id <= clients.size()) break;
                    id += clients.size();
                }
            } catch (...) {
                failed.store(true);
                throw;
            }
            return samples;
        }));
    }
    Samples summary;
    for (auto& worker : workers) {
        auto samples = worker.get();
        summary.hits += samples.hits;
        summary.last_completion =
            std::max(summary.last_completion, samples.last_completion);
        summary.latency_us.insert(summary.latency_us.end(),
                                  samples.latency_us.begin(),
                                  samples.latency_us.end());
    }
    if (failed.load() || summary.latency_us.size() != count) {
        throw std::runtime_error("phase stopped before all batches completed");
    }
    const double elapsed =
        std::chrono::duration<double>(summary.last_completion - begin).count();
    std::sort(summary.latency_us.begin(), summary.latency_us.end());
    const auto percentile = [&](size_t pct) {
        const size_t n = summary.latency_us.size();
        const size_t rank = n / 100 * pct + (n % 100 * pct + 99) / 100;
        return summary.latency_us[rank - 1];
    };
    std::cout << (put ? "PUT" : "GET") << " batches=" << count
              << " keys=" << count * FLAGS_batch_size
              << (put ? " committed=" : " hits=") << summary.hits;
    if (!put) {
        std::cout << " misses=" << count * FLAGS_batch_size - summary.hits;
    }
    std::cout << " seconds=" << elapsed << " batches/s=" << count / elapsed
              << " p50_us=" << percentile(50) << " p95_us=" << percentile(95)
              << " p99_us=" << percentile(99) << std::endl;
}
}  // namespace

int main(int argc, char** argv) {
    google::InitGoogleLogging(argv[0]);
    gflags::SetUsageMessage("Run phased Put/Get metadata RPCs against a fresh Master.");
    gflags::ParseCommandLineFlags(&argc, &argv, true);
    try {
        if (argc != 1 || !FLAGS_clients || !FLAGS_batch_size ||
            !FLAGS_object_bytes || (!FLAGS_puts && !FLAGS_gets)) {
            throw std::invalid_argument(
                "clients, batch_size and object_bytes must be positive; "
                "at least one of puts or gets must be positive; no positional arguments");
        }
        ValidateCount(FLAGS_puts, FLAGS_batch_size);
        ValidateCount(FLAGS_gets, FLAGS_batch_size);
        const auto written_keys = FLAGS_puts * FLAGS_batch_size;
        const auto get_end = FLAGS_get_end ? FLAGS_get_end : written_keys;
        if (FLAGS_gets && FLAGS_get_begin >= get_end) {
            throw std::invalid_argument("Get requires a nonempty [get_begin, get_end)");
        }
        const auto max_segment =
            (std::numeric_limits<uintptr_t>::max() - kBase) / FLAGS_clients;
        const auto client_batches =
            FLAGS_puts / FLAGS_clients + (FLAGS_puts % FLAGS_clients != 0);
        const auto client_keys = client_batches * FLAGS_batch_size;
        if (max_segment < kGiB ||
            client_keys > (max_segment / 2) / FLAGS_object_bytes) {
            throw std::invalid_argument("virtual segment address range overflows");
        }
        // Each client owns every Nth Put batch; leave headroom in its segment.
        const auto segment_bytes =
            std::max<uint64_t>(kGiB, 2 * client_keys * FLAGS_object_bytes);
        std::vector<std::unique_ptr<Client>> clients;
        for (uint32_t i = 0; i < FLAGS_clients; ++i) {
            clients.push_back(std::make_unique<Client>(i, segment_bytes));
        }
        std::atomic<bool> failed{false};
        std::jthread heartbeat([&](std::stop_token stop) {
            std::mutex mutex;
            std::condition_variable_any cv;
            std::unique_lock lock(mutex);
            while (!stop.stop_requested()) {
                for (size_t i = 0; i < clients.size(); ++i) {
                    if (stop.stop_requested()) return;
                    if (!clients[i]->Ping()) {
                        LOG(ERROR) << "Master heartbeat failed or requested "
                                      "remount for client "
                                   << i;
                        failed.store(true);
                        return;
                    }
                }
                cv.wait_for(lock, stop, 1s, [] { return false; });
            }
        });
        std::cout << "clients=" << clients.size()
                  << " batch_size=" << FLAGS_batch_size << " get_range=["
                  << FLAGS_get_begin << ',' << get_end << ") put_rate="
                  << FLAGS_put_rate << " get_rate=" << FLAGS_get_rate
                  << " virtual_bytes_per_client=" << segment_bytes << std::endl;
        RunPhase(clients, true, FLAGS_puts, FLAGS_put_rate, get_end, failed);
        RunPhase(clients, false, FLAGS_gets, FLAGS_get_rate, get_end, failed);
        heartbeat.request_stop();
        heartbeat.join();
        return failed.load() ? 1 : 0;
    } catch (const std::exception& error) {
        std::cerr << "metadata benchmark: " << error.what() << '\n';
        return 1;
    }
}
