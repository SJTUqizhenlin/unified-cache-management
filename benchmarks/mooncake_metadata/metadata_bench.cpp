#include <gflags/gflags.h>
#include <glog/logging.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <fstream>
#include <future>
#include <iostream>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <random>
#include <sstream>
#include <stdexcept>
#include <string>
#include <thread>
#include <unordered_set>
#include <vector>

#include <unistd.h>

#include "descriptor_plan.h"
#include "master_client.h"
#include "workload_keys.h"

DEFINE_string(master, "127.0.0.1:50051", "Master RPC address");
DEFINE_uint32(master_pid, 0, "Local Master PID for phase-boundary RSS and CPU readings");
DEFINE_uint32(clients, 4, "Logical clients (one virtual segment each)");
DEFINE_uint64(prefill_keys, 1000000, "Unique keys to insert before measurement");
DEFINE_uint64(batches, 0, "Mixed batches; 0 uses --puts and --gets");
DEFINE_uint32(read_percent, 80, "Percent of mixed batches that are Get");
DEFINE_uint64(puts, 1000, "Measured in-place Upsert batches in explicit-count mode");
DEFINE_uint64(gets, 1000, "Measured Get batches in explicit-count mode");
DEFINE_uint32(batch_size, 32, "Keys per Put or Get batch");
DEFINE_uint32(key_bytes, 64, "Exact ASCII key length in bytes, including prefix");
DEFINE_uint64(get_begin, 0, "First query key ID (inclusive)");
DEFINE_uint64(get_end, 0,
              "Last query key ID (exclusive); unset or 0 follows --prefill_keys");
DEFINE_uint64(put_rate, 0, "Global Put batches/s; 0 means unlimited");
DEFINE_uint64(get_rate, 0, "Global Get batches/s; 0 means unlimited");
DEFINE_uint64(object_bytes, 1024, "Virtual allocation size per key");
DEFINE_uint64(seed, 42, "Seed for uniform query sampling");

namespace {
using Clock = std::chrono::steady_clock;
using metadata_bench::PlanStats;
using mooncake::ErrorCode;
using mooncake::ReplicaStatus;
using mooncake::ReplicaType;
using namespace std::chrono_literals;

constexpr uintptr_t kBase = 0x200000000ULL;
constexpr uint64_t kGiB = 1ULL << 30;

std::string Key(uint64_t index) {
    return metadata_bench::FormatKey(index, FLAGS_key_bytes);
}

void ValidateCount(uint64_t count, uint64_t batch_size) {
    if (count > std::numeric_limits<uint64_t>::max() / batch_size) {
        throw std::invalid_argument("batch count * batch_size overflows");
    }
}

struct ReadCounts {
    uint64_t not_ready = 0;
    PlanStats plans;
};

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
        local_endpoints_.insert(segment_.name);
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

    PlanStats Write(const std::vector<std::string>& keys,
                    const std::vector<uint64_t>& ids,
                    std::vector<uintptr_t>& addresses, bool overwrite) {
        const char* start_op = overwrite ? "BatchUpsertStart" : "BatchPutStart";
        const char* end_op = overwrite ? "BatchUpsertEnd" : "BatchPutEnd";
        std::vector<std::vector<uint64_t>> sizes(keys.size(),
                                                 {FLAGS_object_bytes});
        mooncake::ReplicateConfig config;
        config.replica_num = 1;
        config.preferred_segments = {segment_.name};
        const auto started = overwrite ? rpc_.BatchUpsertStart(keys, sizes, config)
                                       : rpc_.BatchPutStart(keys, sizes, config);
        CheckSize(start_op, keys.size(), started.size());
        std::vector<mooncake::ObjectMeta> objects;
        std::vector<std::string> allocated;
        std::string start_error;
        PlanStats plans;
        for (size_t i = 0; i < keys.size(); ++i) {
            if (!started[i]) {
                start_error = mooncake::toString(started[i].error());
                continue;
            }
            allocated.push_back(keys[i]);
            objects.emplace_back(keys[i], std::nullopt);
            const auto& replicas = *started[i];
            if (replicas.size() != 1 || !replicas.front().is_memory_replica() ||
                replicas.front().status != ReplicaStatus::PROCESSING) {
                start_error = "expected one processing memory replica for " + keys[i];
                continue;
            }
            const auto plan = metadata_bench::PlanReplica(replicas.front());
            if (!plan.address_or_offset || plan.bytes != FLAGS_object_bytes ||
                plan.endpoint_or_path.empty()) {
                start_error = "invalid destination descriptor for " + keys[i];
            } else if (overwrite && plan.address_or_offset != addresses[ids[i]]) {
                start_error = "did not reuse prefilled allocation for " + keys[i];
            } else if (!overwrite && !addresses.empty()) {
                addresses[ids[i]] = plan.address_or_offset;
            }
            if (overwrite) plans.Add(keys[i], plan);
        }
        if (!start_error.empty()) {
            Revoke(allocated, overwrite);
            throw std::runtime_error(std::string(start_op) + ": " + start_error);
        }
        const auto ended = overwrite ? rpc_.BatchUpsertEnd(objects)
                                     : rpc_.BatchPutEnd(objects, ReplicaType::MEMORY);
        CheckSize(end_op, keys.size(), ended.size());
        allocated.clear();
        std::optional<ErrorCode> error;
        for (size_t i = 0; i < keys.size(); ++i) {
            if (!ended[i]) {
                allocated.push_back(keys[i]);
                error = ended[i].error();
            }
        }
        if (error) {
            Revoke(allocated, overwrite);
            throw std::runtime_error(std::string(end_op) + ": " +
                                     mooncake::toString(*error));
        }
        return plans;
    }

    ReadCounts Get(const std::vector<std::string>& keys) {
        const auto results = rpc_.BatchGetReplicaListReadOnly(keys);
        CheckSize("BatchGetReplicaListReadOnly", keys.size(), results.size());
        ReadCounts counts;
        for (size_t i = 0; i < results.size(); ++i) {
            const auto& result = results[i];
            if (!result) {
                if (result.error() == ErrorCode::OBJECT_NOT_FOUND) continue;
                if (result.error() != ErrorCode::REPLICA_IS_NOT_READY) {
                    throw std::runtime_error("BatchGetReplicaListReadOnly: " +
                                             mooncake::toString(result.error()));
                }
                ++counts.not_ready;
                continue;
            }
            if (result->replicas.empty()) {
                throw std::runtime_error("BatchGetReplicaListReadOnly: empty replica list");
            }
            const auto plan =
                metadata_bench::PlanRead(keys[i], *result, local_endpoints_);
            if (!plan) {
                ++counts.not_ready;
                continue;
            }
            if (!plan->source.bytes) {
                throw std::runtime_error("Invalid read descriptor size for " + keys[i]);
            }
            counts.plans.Add(plan->key, plan->source, plan->advertised_lease_ttl_ms,
                             plan->object_checksum);
        }
        return counts;
    }

   private:
    static void CheckSize(const char* operation, size_t expected, size_t actual) {
        if (expected != actual) {
            throw std::runtime_error(std::string(operation) +
                                     ": unexpected result count " +
                                     std::to_string(actual));
        }
    }

    void Revoke(const std::vector<std::string>& keys, bool overwrite) {
        if (keys.empty()) return;
        const char* operation = overwrite ? "BatchUpsertRevoke" : "BatchPutRevoke";
        const auto results = overwrite ? rpc_.BatchUpsertRevoke(keys)
                                       : rpc_.BatchPutRevoke(keys, ReplicaType::MEMORY);
        CheckSize(operation, keys.size(), results.size());
        for (const auto& result : results) {
            if (!result) {
                LOG(WARNING) << operation << ": " << mooncake::toString(result.error());
            }
        }
    }

    mooncake::MasterClient rpc_;
    mooncake::Segment segment_;
    std::unordered_set<std::string> local_endpoints_;
};

struct Counts {
    uint64_t puts;
    uint64_t gets;
};

Counts MeasuredCounts() {
    const auto explicit_flag = [](const char* flag) {
        return !gflags::GetCommandLineFlagInfoOrDie(flag).is_default;
    };
    if (!FLAGS_batches) {
        if (explicit_flag("read_percent")) {
            throw std::invalid_argument("--read_percent requires positive --batches");
        }
        return {FLAGS_puts, FLAGS_gets};
    }
    if (FLAGS_read_percent > 100 || explicit_flag("puts") ||
        explicit_flag("gets")) {
        throw std::invalid_argument(
            "Use --batches with --read_percent in [0, 100], or --puts/--gets");
    }
    const auto gets = FLAGS_batches / 100 * FLAGS_read_percent +
                      (FLAGS_batches % 100 * FLAGS_read_percent + 50) / 100;
    return {FLAGS_batches - gets, gets};
}

uint64_t BatchesForClient(uint64_t total, size_t client, size_t clients) {
    return total / clients + (client < total % clients ? 1 : 0);
}

using Clients = std::vector<std::unique_ptr<Client>>;

template <typename Work>
void RunClients(const Clients& clients, std::atomic<bool>& failed, Work work) {
    std::vector<std::future<void>> workers;
    workers.reserve(clients.size());
    for (size_t client = 0; client < clients.size(); ++client) {
        workers.push_back(std::async(std::launch::async, [&, client] {
            try {
                work(client, *clients[client]);
            } catch (...) {
                failed.store(true);
                throw;
            }
        }));
    }
    for (auto& worker : workers) worker.get();
    if (failed.load()) {
        throw std::runtime_error("phase stopped before all batches completed");
    }
}

uint64_t PrefilledKeysForClient(size_t index, size_t clients) {
    const auto full_batches = FLAGS_prefill_keys / FLAGS_batch_size;
    const auto tail = index == full_batches % clients
                          ? FLAGS_prefill_keys % FLAGS_batch_size
                          : 0;
    return BatchesForClient(full_batches, index, clients) * FLAGS_batch_size + tail;
}

void MakeKeys(std::vector<std::string>& keys, const std::vector<uint64_t>& ids) {
    keys.clear();
    for (const auto id : ids) keys.push_back(Key(id));
}

void Prefill(const Clients& clients, uint64_t batches,
             std::vector<uintptr_t>& addresses,
             std::atomic<bool>& failed) {
    if (!batches) return;
    RunClients(clients, failed, [&](size_t index, Client& client) {
        std::vector<std::string> keys;
        keys.reserve(FLAGS_batch_size);
        std::vector<uint64_t> ids;
        ids.reserve(FLAGS_batch_size);
        for (uint64_t i = 0, n = BatchesForClient(batches, index, clients.size());
             i < n && !failed.load(); ++i) {
            const auto first = (i * clients.size() + index) * FLAGS_batch_size;
            const auto count = std::min<uint64_t>(FLAGS_batch_size,
                                                  FLAGS_prefill_keys - first);
            ids.clear();
            for (uint64_t j = 0; j < count; ++j) ids.push_back(first + j);
            MakeKeys(keys, ids);
            client.Write(keys, ids, addresses, false);
        }
    });
    std::cout << "PREFILL keys=" << FLAGS_prefill_keys << std::endl;
}

class Pacer {
   public:
    explicit Pacer(uint64_t rate)
        : interval_(rate ? std::chrono::ceil<Clock::duration>(
                               std::chrono::duration<double>(1.0 / rate))
                         : Clock::duration::zero()) {}

    void Wait(const std::atomic<bool>& failed) {
        if (interval_ == Clock::duration::zero()) return;
        std::lock_guard lock(mutex_);
        if (failed.load()) return;
        std::this_thread::sleep_until(next_);
        next_ = Clock::now() + interval_;
    }

   private:
    Clock::duration interval_;
    Clock::time_point next_;
    std::mutex mutex_;
};

struct Samples {
    uint64_t not_ready = 0;
    PlanStats plans;
    std::vector<double> latency_us;
};

struct ClientSamples {
    Samples put;
    Samples get;
    Clock::time_point last_completion;
};

struct CpuTicks {
    uint64_t user = 0;
    uint64_t system = 0;
};

CpuTicks ReadCpuTicks(const std::string& stat_path) {
    std::ifstream stat(stat_path);
    std::string line;
    std::getline(stat, line);
    // comm may contain spaces and parentheses. The next token is field 3.
    const auto comm_end = line.rfind(')');
    if (comm_end != std::string::npos) {
        std::istringstream fields(line.substr(comm_end + 1));
        std::string skipped;
        for (int field = 3; field < 14; ++field) fields >> skipped;
        CpuTicks ticks;
        if (fields >> ticks.user >> ticks.system) return ticks;
    }
    throw std::runtime_error("Cannot read process CPU times from " + stat_path);
}

void PrintCpuUsage(const char* process, long pid, CpuTicks begin, CpuTicks end,
                   long ticks_per_second, double seconds) {
    if (end.user < begin.user || end.system < begin.system || seconds <= 0) {
        throw std::runtime_error("Invalid CPU measurement for " +
                                 std::string(process));
    }
    const double scale = 100.0 / (ticks_per_second * seconds);
    const double user = (end.user - begin.user) * scale;
    const double system = (end.system - begin.system) * scale;
    std::cout << "CPU process=" << process << " pid=" << pid
              << " window_seconds=" << seconds << " user_pct=" << user
              << " system_pct=" << system << " cpu_pct=" << user + system
              << std::endl;
}

uint64_t MasterRss() {
    std::ifstream status("/proc/" + std::to_string(FLAGS_master_pid) + "/status");
    std::string field;
    while (status >> field) {
        if (field == "VmRSS:") {
            uint64_t kib;
            if (status >> kib) return kib;
            break;
        }
        status.ignore(std::numeric_limits<std::streamsize>::max(), '\n');
    }
    throw std::runtime_error("Cannot read Master VmRSS for PID " +
                             std::to_string(FLAGS_master_pid));
}

void PrintSamples(bool put, Samples& samples, uint64_t count, double elapsed) {
    if (!count) return;
    std::sort(samples.latency_us.begin(), samples.latency_us.end());
    const auto percentile = [&](size_t pct) {
        const size_t n = samples.latency_us.size();
        const size_t rank = n / 100 * pct + (n % 100 * pct + 99) / 100;
        return samples.latency_us[rank - 1];
    };
    std::cout << (put ? "PUT" : "GET") << " batches=" << count
              << " keys=" << count * FLAGS_batch_size
              << (put ? " committed=" : " hits=") << samples.plans.count;
    if (!put) {
        std::cout << " misses=" << count * FLAGS_batch_size - samples.plans.count
                  << " not_ready=" << samples.not_ready;
    } else {
        std::cout << " in_place=" << samples.plans.count;
    }
    std::cout << " seconds=" << elapsed << " batches/s=" << count / elapsed
              << " p50_us=" << percentile(50) << " p95_us=" << percentile(95)
              << " p99_us=" << percentile(99)
              << " planned=" << samples.plans.count
              << " planned_bytes=" << samples.plans.bytes
              << " descriptor_digest=" << samples.plans.digest << std::endl;
}

void RunMixed(const Clients& clients, Counts count, uint64_t get_end,
              std::vector<uintptr_t>& addresses,
              std::atomic<bool>& failed) {
    std::vector<ClientSamples> results(clients.size());
    Pacer put_pacer(FLAGS_put_rate);
    Pacer get_pacer(FLAGS_get_rate);
    const long ticks_per_second = sysconf(_SC_CLK_TCK);
    if (ticks_per_second <= 0) {
        throw std::runtime_error("Cannot read clock ticks per second");
    }
    const auto master_stat = "/proc/" + std::to_string(FLAGS_master_pid) + "/stat";
    const auto rss_begin = FLAGS_master_pid ? MasterRss() : 0;
    const auto master_cpu_begin = FLAGS_master_pid ? ReadCpuTicks(master_stat) : CpuTicks{};
    const auto client_cpu_begin = ReadCpuTicks("/proc/self/stat");
    const auto begin = Clock::now();
    RunClients(clients, failed, [&](size_t index, Client& client) {
        auto& result = results[index];
        const auto puts = BatchesForClient(count.puts, index, clients.size());
        const auto gets = BatchesForClient(count.gets, index, clients.size());
        const auto owned_keys = PrefilledKeysForClient(index, clients.size());
        std::vector<uint64_t> ids;
        std::unordered_set<uint64_t> selected;
        if (puts) {
            ids.reserve(FLAGS_batch_size);
            selected.reserve(FLAGS_batch_size);
        }
        std::mt19937_64 rng(FLAGS_seed + index);
        std::uniform_int_distribution<uint64_t> query(
            gets ? FLAGS_get_begin : 0, gets ? get_end - 1 : 0);
        uint64_t put_id = 0;
        uint64_t get_id = 0;
        // Spread exact read/write quotas evenly through each client's stream.
        uint64_t read_credit = puts / 2;
        while ((put_id < puts || get_id < gets) && !failed.load()) {
            const bool read = get_id < gets &&
                              (put_id == puts || read_credit >= puts);
            (read ? get_pacer : put_pacer).Wait(failed);
            if (failed.load()) break;
            auto& samples = read ? result.get : result.put;
            const auto start = Clock::now();
            {
                std::vector<std::string> keys;
                keys.reserve(FLAGS_batch_size);
                if (read) {
                    if (put_id < puts) read_credit -= puts;
                    ++get_id;
                    for (uint32_t i = 0; i < FLAGS_batch_size; ++i) {
                        keys.push_back(Key(query(rng)));
                    }
                    const auto response = client.Get(keys);
                    samples.plans.Merge(response.plans);
                    samples.not_ready += response.not_ready;
                } else {
                    if (get_id < gets) read_credit += gets;
                    ++put_id;
                    ids.clear();
                    selected.clear();
                    // Sample without replacement from this writer's prefill partition.
                    for (auto j = owned_keys - FLAGS_batch_size; j < owned_keys; ++j) {
                        const auto candidate =
                            std::uniform_int_distribution<uint64_t>(0, j)(rng);
                        const auto id = selected.contains(candidate) ? j : candidate;
                        selected.insert(id);
                        const auto batch = id / FLAGS_batch_size * clients.size() + index;
                        ids.push_back(batch * FLAGS_batch_size + id % FLAGS_batch_size);
                    }
                    MakeKeys(keys, ids);
                    samples.plans.Merge(client.Write(keys, ids, addresses, true));
                }
            }
            result.last_completion = Clock::now();
            samples.latency_us.push_back(std::chrono::duration<double, std::micro>(
                                             result.last_completion - start)
                                             .count());
        }
    });
    const auto cpu_end = Clock::now();
    const auto client_cpu_end = ReadCpuTicks("/proc/self/stat");
    const auto master_cpu_end = FLAGS_master_pid ? ReadCpuTicks(master_stat) : CpuTicks{};
    const auto rss_end = FLAGS_master_pid ? MasterRss() : 0;
    Samples put;
    Samples get;
    auto last_completion = begin;
    const auto merge = [](Samples& total, const Samples& part) {
        total.plans.Merge(part.plans);
        total.not_ready += part.not_ready;
        total.latency_us.insert(total.latency_us.end(),
                                part.latency_us.begin(), part.latency_us.end());
    };
    for (const auto& result : results) {
        merge(put, result.put);
        merge(get, result.get);
        last_completion = std::max(last_completion, result.last_completion);
    }
    if (put.latency_us.size() != count.puts || get.latency_us.size() != count.gets) {
        throw std::runtime_error("mixed phase did not complete the planned counts");
    }
    const double elapsed =
        std::chrono::duration<double>(last_completion - begin).count();
    const auto total = count.puts + count.gets;
    std::cout << "MIXED batches=" << total << " put_batches=" << count.puts
              << " get_batches=" << count.gets << " seconds=" << elapsed
              << " batches/s=" << total / elapsed << std::endl;
    PrintSamples(true, put, count.puts, elapsed);
    PrintSamples(false, get, count.gets, elapsed);
    const double cpu_seconds = std::chrono::duration<double>(cpu_end - begin).count();
    PrintCpuUsage("client", getpid(), client_cpu_begin, client_cpu_end,
                  ticks_per_second, cpu_seconds);
    if (FLAGS_master_pid) {
        PrintCpuUsage("master", FLAGS_master_pid, master_cpu_begin, master_cpu_end,
                      ticks_per_second, cpu_seconds);
        std::cout << "master_rss_mixed_begin_kib=" << rss_begin
                  << " master_rss_mixed_end_kib=" << rss_end << std::endl;
    }
}
}  // namespace

int main(int argc, char** argv) {
    google::InitGoogleLogging(argv[0]);
    gflags::SetUsageMessage("Prefill a Master, then measure in-place Upserts and read-only Gets.");
    gflags::ParseCommandLineFlags(&argc, &argv, true);
    try {
        const auto count = MeasuredCounts();
        if (argc != 1 || !FLAGS_clients || !FLAGS_batch_size ||
            !FLAGS_object_bytes || (!count.puts && !count.gets)) {
            throw std::invalid_argument(
                "clients, batch_size and object_bytes must be positive; "
                "at least one of puts or gets must be positive; no positional arguments");
        }
        ValidateCount(count.puts, FLAGS_batch_size);
        ValidateCount(count.gets, FLAGS_batch_size);
        if (count.puts > std::numeric_limits<uint64_t>::max() - count.gets) {
            throw std::invalid_argument("mixed batch count overflows");
        }
        const auto writers = std::min<uint64_t>(count.puts, FLAGS_clients);
        if (writers && PrefilledKeysForClient(writers - 1, FLAGS_clients) <
                           FLAGS_batch_size) {
            throw std::invalid_argument("each writer needs a full batch of prefilled keys; "
                                        "raise --prefill_keys or lower --clients or --batch_size");
        }
        const bool get_end_from_prefill = FLAGS_get_end == 0;
        const auto get_end = get_end_from_prefill ? FLAGS_prefill_keys : FLAGS_get_end;
        if (count.gets && FLAGS_get_begin >= get_end) {
            throw std::invalid_argument("Get requires a nonempty [get_begin, get_end)");
        }
        const auto key_limit = std::max(FLAGS_prefill_keys, count.gets ? get_end : 0);
        (void)Key(key_limit ? key_limit - 1 : 0);
        const auto max_segment =
            (std::numeric_limits<uintptr_t>::max() - kBase) / FLAGS_clients;
        const auto prefill_batches = FLAGS_prefill_keys / FLAGS_batch_size +
                                     (FLAGS_prefill_keys % FLAGS_batch_size != 0);
        const auto client_keys = PrefilledKeysForClient(0, FLAGS_clients);
        if (max_segment < kGiB ||
            client_keys > (max_segment / 2) / FLAGS_object_bytes) {
            throw std::invalid_argument("virtual segment address range overflows");
        }
        // Only prefill allocates space; measured writes must reuse it.
        const auto segment_bytes =
            std::max<uint64_t>(kGiB, 2 * client_keys * FLAGS_object_bytes);
        std::vector<uintptr_t> addresses;
        if (writers) addresses.resize(FLAGS_prefill_keys);
        Clients clients;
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
                  << " batch_size=" << FLAGS_batch_size
                  << " key_bytes=" << FLAGS_key_bytes << " get_range=["
                  << FLAGS_get_begin << ',' << get_end << ") get_end_source="
                  << (get_end_from_prefill ? "prefill" : "explicit")
                  << " put_rate="
                  << FLAGS_put_rate << " get_rate=" << FLAGS_get_rate
                  << " virtual_bytes_per_client=" << segment_bytes << std::endl;
        Prefill(clients, prefill_batches, addresses, failed);
        RunMixed(clients, count, get_end, addresses, failed);
        heartbeat.request_stop();
        heartbeat.join();
        return failed.load() ? 1 : 0;
    } catch (const std::exception& error) {
        std::cerr << "metadata benchmark: " << error.what() << '\n';
        return 1;
    }
}
