# Mooncake metadata research

Mooncake is kept as a separate source tree in `third_party/mooncake` and is
not committed to UCM. Use upstream revision
`d44ebc29d1a784dac1f199e6afa3246a33499ce6` for reproducible comparisons.

- [Pinned GitHub source archive](https://codeload.github.com/kvcache-ai/Mooncake/tar.gz/d44ebc29d1a784dac1f199e6afa3246a33499ce6)
  (SHA-256: `88238298ab080af30a3d20c268a8ca2a24f01c7f351823e6a5cc8e11d332404b`).
  Extract its top-level directory as `third_party/mooncake` for inspection.
  The archive does not contain Git history or submodule source.
- For builds, use a Git checkout at that revision with the upstream submodules
  initialized, and follow the [Mooncake build guide](https://kvcache-ai.github.io/Mooncake/getting_started/build.html)
  in a supported Linux environment.

## Metadata-only benchmarks

Enable `BUILD_BENCHMARK` in the upstream CMake build. Start with
[`exists_evict_bench`](https://github.com/kvcache-ai/Mooncake/blob/d44ebc29d1a784dac1f199e6afa3246a33499ce6/mooncake-store/benchmarks/README.md#existence-lookup-and-eviction-benchmark):
it drives `MasterService` in-process using a synthetic segment, with no RPC
or payload I/O. Compare `--lookup_mode=probe` against the default lease-granting
lookup, with and without eviction.

Use [`master_trace_bench`](https://github.com/kvcache-ai/Mooncake/blob/d44ebc29d1a784dac1f199e6afa3246a33499ce6/mooncake-store/benchmarks/master_trace_bench.md)
for a separate RPC-inclusive measurement. It exercises batched reads and writes
against `mooncake_master` with virtual segments, without transferring KV payloads.

## Prefill and mixed metadata RPC load test

The UCM harness adds a synthetic benchmark without modifying the Mooncake
checkout. After preparing the upstream dependencies on Linux, configure with
CMake 3.20 or newer from the **UCM root**:

```bash
cmake -S third_party/mooncake -B third_party/mooncake/build-metadata \
  -DCMAKE_BUILD_TYPE=Release -DWITH_STORE_RUST=OFF \
  -DCMAKE_PROJECT_mooncake_INCLUDE="$PWD/benchmarks/mooncake_metadata/register.cmake"
cmake --build third_party/mooncake/build-metadata \
  --target mooncake_master ucm_mooncake_metadata_bench -j

bash benchmarks/mooncake_metadata/run.sh third_party/mooncake/build-metadata \
  --clients=8 --prefill_keys=1000000 --batches=10000 --read_percent=80 \
  --batch_size=32 --key_bytes=64 \
  --put_rate=250 --get_rate=1000
```

- Each logical client has its own UUID and virtual memory segment. Clients
  share the query keyspace. Master starts on loopback, uses TCP RPC, and is
  stopped when the script exits. There is no Transfer Engine or payload I/O.
- Phase 1 inserts exactly `prefill_keys` unique keys without rate limiting
  and waits for all batches to commit. `PREFILL` reports only the setup size.
- Phase 2 interleaves in-place overwrites and Get across the same clients. The
  example issues 8,000 Get and 2,000 overwrite batches globally. Get's quota is the nearest integer
  to `batches * read_percent / 100`. For exact counts, use `--puts` and
  `--gets` instead; these now count **only the mixed phase**.
- Each writer randomly picks distinct keys from its own prefill partition
  per batch, and can overwrite the same keys again in later batches. Each
  writer needs at least one full batch of prefilled keys. The benchmark
  checks that each `BatchUpsertStart` reuses the prefilled buffer address
  before issuing `BatchUpsertEnd`; `PUT in_place` counts confirmed overwrites.
  No keys are inserted during measurement; process RSS may still fluctuate.
- Get samples uniformly with replacement from `[get_begin, get_end)`. Leave
  `--get_end` unset or set it to `0` to follow `--prefill_keys` each run
  (with the default `--get_begin=0`, this is the whole prefilled range).
  A positive `--get_end` overrides it, for example to measure misses. The
  startup line reports the effective range and `get_end_source`.
  Get uses `BatchGetReplicaListReadOnly`: the server
  returns replica descriptors over TCP without granting a lease. The client
  runs Mooncake's replica selector over the response, picks a complete
  replica, and builds a read plan from its memory, NoF, SharedKV, local disk,
  DFS, or disk descriptor. The read plan includes the advertised
  `lease_ttl_ms` and optional `object_checksum`, but the TTL is not a lease.
  Readers and writers can still contend on the same key. A key temporarily
  unreadable during an overwrite is counted in `misses` and separately in
  `not_ready`; an unwritten key is a miss but not `not_ready`.
- `--key_bytes` sets the exact ASCII key length for prefill, PUT and GET,
  including the `metadata-bench/` prefix. The decimal ID is left-padded with
  zeros. The default is 64 bytes; use 34 for a UCM-length comparison. Widths
  too small for the largest prefilled or queried ID are rejected up front.
  `object_bytes` (1,024 by default) is
  the virtual space reserved per key. Prefill uses `BatchPutStart` and
  `BatchPutEnd`; neither phase transfers payload data.
- `put_rate` and `get_rate` cap global batch starts per second for each
  operation during the mixed phase (`0` is unpaced). The exact ratio applies
  to the whole phase; observed rates can be lower. `MIXED`, `PUT`, and `GET`
  use the same measurement window. Batch latency starts after the pacing
  wait and includes key generation, request construction, RPC encoding
  and decoding, Master processing, descriptor validation/selection, plan
  construction, and destruction of request and response objects. Write
  latency includes consuming the start descriptors before the commit RPC.
  `planned` and `planned_bytes` summarize plans, not bytes transferred;
  `descriptor_digest` folds metadata into a counter so plan construction
  remains observable. It is not a payload checksum. The default workload
  only provisions memory replicas and does not measure lease renewal,
  capacity-driven eviction, or any payload access, copy, or transfer.
  Linux Master RSS is sampled at the start and end of the mixed phase,
  not reported as a whole-run peak.
- The `CPU process=master` and `CPU process=client` lines report separate
  process-wide `user_pct`, `system_pct`, and `cpu_pct` from Linux
  `/proc/<pid>/stat` deltas. `100%` means one logical CPU. The CPU window
  covers launching and joining the mixed-phase workers, including pacing
  waits in the wall-time denominator, but excludes prefill and result
  aggregation. `window_seconds` may therefore be slightly larger than
  `MIXED seconds`. Use a longer run for stable estimates at tick granularity.
- The launcher uses `curl` for readiness. Use `MASTER_PORT` and `METRICS_PORT`
  to override the ports; `MASTER_LOG` sets the log path. `MASTER_RPC_THREADS`
  defaults to `16` and sets the Master RPC I/O thread count. The benchmark
  process's shared RPC I/O pool defaults to the same setting; set
  `MC_STORE_RPC_CLIENT_IO_THREADS` explicitly to tune it independently (for
  example, `MASTER_RPC_THREADS=32 MC_STORE_RPC_CLIENT_IO_THREADS=16`).
  Use positive values to fix both thread counts in a comparison.

Run `bash benchmarks/mooncake_metadata/smoke.sh third_party/mooncake/build-metadata`
to check prefill isolation, fixed-key overwrites, mixed batch counts, measured
pacing, plan counters, automatic and explicit query ranges, RSS, CPU, and Get-only
misses with real RPCs. With
`BUILD_UNIT_TESTS=ON`, build `ucm_mooncake_descriptor_plan_test` and run
`ctest --test-dir third_party/mooncake/build-metadata -R '^ucm_mooncake_descriptor_plan_test$'`
to exercise fixed-width keys, replica selection and synthetic storage descriptors.
