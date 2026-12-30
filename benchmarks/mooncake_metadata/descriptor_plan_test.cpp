#include <gtest/gtest.h>

#include "descriptor_plan.h"
#include "workload_keys.h"

namespace metadata_bench {
namespace {
using namespace mooncake;

TEST(WorkloadKeys, DifferentIdsUseTheSameWidthWithoutCollisions) {
    const auto first = FormatKey(0, 34);
    const auto last = FormatKey(999999, 34);
    EXPECT_EQ(first, "metadata-bench/" + std::string(19, '0'));
    EXPECT_EQ(last, "metadata-bench/" + std::string(13, '0') + "999999");
    EXPECT_EQ(FormatKey(0, 64).size(), 64);
    EXPECT_EQ(FormatKey(999999, 64).size(), 64);
}

TEST(WorkloadKeys, RejectsWidthThatCannotRepresentTheId) {
    EXPECT_THROW(FormatKey(999999, 20), std::invalid_argument);
    EXPECT_EQ(FormatKey(999999, 21), "metadata-bench/999999");
}

Replica::Descriptor Memory(const std::string& endpoint, uintptr_t address,
                           ReplicaStatus status) {
    Replica::Descriptor replica;
    replica.status = status;
    replica.descriptor_variant = MemoryDescriptor{
        .buffer_descriptor = {1024, address, "tcp", endpoint}, .locality = {}};
    return replica;
}

TEST(DescriptorPlan, ReadSelectsReadyLocalReplicaAndKeepsResponseMetadata) {
    GetReplicaListResponse response;
    response.replicas = {
        Memory("local", 100, ReplicaStatus::PROCESSING),
        Memory("other", 200, ReplicaStatus::COMPLETE),
        Memory("local", 300, ReplicaStatus::COMPLETE),
    };
    response.lease_ttl_ms = 10000;
    response.object_checksum = 73;
    const auto plan = PlanRead("cache-key", response, {"local"});
    ASSERT_TRUE(plan);
    EXPECT_EQ(plan->key, "cache-key");
    EXPECT_EQ(plan->source.address_or_offset, 300);
    EXPECT_EQ(plan->source.endpoint_or_path, "local");
    EXPECT_EQ(plan->source.protocol, "tcp");
    EXPECT_EQ(plan->advertised_lease_ttl_ms, 10000);
    EXPECT_EQ(plan->object_checksum, 73);

    response.replicas.resize(1);
    EXPECT_FALSE(PlanRead("cache-key", response, {"local"}));
}

TEST(DescriptorPlan, StorageReplicasKeepTheirRoutingFields) {
    Replica::Descriptor replica;
    replica.status = ReplicaStatus::COMPLETE;

    replica.descriptor_variant = NoFDescriptor{{2048, 8192, "nof", "remote"}};
    auto plan = PlanReplica(replica);
    EXPECT_EQ(plan.medium, Medium::NoF);
    EXPECT_EQ(plan.address_or_offset, 8192);
    EXPECT_EQ(plan.endpoint_or_path, "remote");

    replica.descriptor_variant = DiskDescriptor{"file", 1024};
    plan = PlanReplica(replica);
    EXPECT_EQ(plan.medium, Medium::Disk);
    EXPECT_EQ(plan.endpoint_or_path, "file");

    const UUID owner{12, 34};
    replica.descriptor_variant = LocalDiskDescriptor{owner, 1024, "disk-owner"};
    plan = PlanReplica(replica);
    EXPECT_EQ(plan.medium, Medium::LocalDisk);
    EXPECT_EQ(plan.owner, owner);

    replica.descriptor_variant = DistributedFSDescriptor{"dfs", 4096, 1024, 4096, 3};
    plan = PlanReplica(replica);
    EXPECT_EQ(plan.medium, Medium::Dfs);
    EXPECT_EQ(plan.address_or_offset, 4096);
    EXPECT_EQ(plan.aligned_bytes, 4096);
    EXPECT_EQ(plan.dfs_shard, 3);

    replica.descriptor_variant = SharedKvDescriptor{1024, 73};
    plan = PlanReplica(replica);
    EXPECT_EQ(plan.medium, Medium::SharedKv);
    EXPECT_EQ(plan.allocation_id, 73);
}
}  // namespace
}  // namespace metadata_bench
