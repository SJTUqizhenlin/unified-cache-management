#pragma once

#include <cstdint>
#include <functional>
#include <optional>
#include <string>
#include <string_view>
#include <type_traits>
#include <unordered_set>
#include <variant>

#include "replica_selection.h"
#include "rpc_types.h"

namespace metadata_bench {

enum class Medium { Memory, NoF, Disk, LocalDisk, Dfs, SharedKv };

// Non-owning: these views are consumed before the RPC response is destroyed.
struct ReplicaPlan {
    Medium medium;
    uint64_t bytes;
    uint64_t address_or_offset = 0;
    std::string_view endpoint_or_path{};
    std::string_view protocol{};
    mooncake::UUID owner{};
    uint64_t aligned_bytes = 0;
    int dfs_shard = 0;
    uint64_t allocation_id = 0;
};

inline ReplicaPlan PlanReplica(const mooncake::Replica::Descriptor& replica) {
    using namespace mooncake;
    return std::visit(
        [](const auto& descriptor) -> ReplicaPlan {
            using T = std::decay_t<decltype(descriptor)>;
            if constexpr (std::is_same_v<T, MemoryDescriptor> ||
                          std::is_same_v<T, NoFDescriptor>) {
                const auto& buffer = descriptor.buffer_descriptor;
                return {std::is_same_v<T, MemoryDescriptor> ? Medium::Memory
                                                            : Medium::NoF,
                        buffer.size_, buffer.buffer_address_,
                        buffer.transport_endpoint_, buffer.protocol_};
            } else if constexpr (std::is_same_v<T, DiskDescriptor>) {
                return {Medium::Disk, descriptor.object_size, 0,
                        descriptor.file_path};
            } else if constexpr (std::is_same_v<T, LocalDiskDescriptor>) {
                return {Medium::LocalDisk, descriptor.object_size, 0,
                        descriptor.transport_endpoint, {}, descriptor.client_id};
            } else if constexpr (std::is_same_v<T, DistributedFSDescriptor>) {
                return {.medium = Medium::Dfs,
                        .bytes = descriptor.object_size,
                        .address_or_offset = descriptor.offset,
                        .endpoint_or_path = descriptor.file_path,
                        .aligned_bytes = descriptor.aligned_size,
                        .dfs_shard = descriptor.shard_idx};
            } else {
                static_assert(std::is_same_v<T, SharedKvDescriptor>);
                return {.medium = Medium::SharedKv,
                        .bytes = descriptor.object_size,
                        .allocation_id = descriptor.allocation_id};
            }
        },
        replica.descriptor_variant);
}

struct ReadPlan {
    std::string_view key;
    ReplicaPlan source;
    uint64_t advertised_lease_ttl_ms;
    std::optional<uint64_t> object_checksum;
};

inline std::optional<ReadPlan> PlanRead(
    std::string_view key, const mooncake::GetReplicaListResponse& response,
    const std::unordered_set<std::string>& local_endpoints) {
    const auto* selected =
        mooncake::SelectBestReplica(response.replicas, local_endpoints);
    if (!selected) return std::nullopt;
    return ReadPlan{key, PlanReplica(*selected), response.lease_ttl_ms,
                    response.object_checksum};
}

struct PlanStats {
    uint64_t count = 0;
    uint64_t bytes = 0;
    uint64_t digest = 0;

    void Add(std::string_view key, const ReplicaPlan& plan,
             uint64_t advertised_lease_ttl_ms = 0,
             std::optional<uint64_t> checksum = std::nullopt) {
        uint64_t token = static_cast<uint64_t>(plan.medium);
        const auto mix = [&](uint64_t value) {
            token ^= value + 0x9e3779b97f4a7c15ULL + (token << 6) + (token >> 2);
        };
        mix(std::hash<std::string_view>{}(key));
        mix(plan.bytes);
        mix(plan.address_or_offset);
        mix(std::hash<std::string_view>{}(plan.endpoint_or_path));
        mix(std::hash<std::string_view>{}(plan.protocol));
        mix(plan.owner.first);
        mix(plan.owner.second);
        mix(plan.aligned_bytes);
        mix(static_cast<uint64_t>(plan.dfs_shard));
        mix(plan.allocation_id);
        mix(advertised_lease_ttl_ms);
        mix(checksum.has_value());
        if (checksum) mix(*checksum);
        ++count;
        bytes += plan.bytes;
        digest += token;
    }

    void Merge(const PlanStats& other) {
        count += other.count;
        bytes += other.bytes;
        digest += other.digest;
    }
};

}  // namespace metadata_bench
