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

## Phased metadata RPC load test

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
  --clients=8 --puts=1000 --gets=2000 --batch_size=32 \
  --get_begin=16000 --get_end=48000 --put_rate=500 --get_rate=1000
```

- Each logical client has its own UUID and virtual memory segment. Clients
  share the query keyspace. Master starts on loopback, uses TCP RPC, and is
  stopped when the script exits. There is no Transfer Engine or payload I/O.
- `puts` and `gets` are **global batch counts**, not counts per client. The
  example writes keys `[0, 32000)` before issuing any Get. A Put batch consists
  of two RPCs (`BatchPutStart` and `BatchPutEnd`); a Get batch only looks up
  replicas (`BatchGetReplicaList`).
- Get samples uniformly with replacement from `[get_begin, get_end)`. The
  example intentionally queries some unwritten keys; these count as misses,
  not failures. An omitted `get_end` defaults to the number of written keys.
- Rates are **global batch starts per second**, independently for each phase;
  `0` means unpaced. A slow Master can lower the achieved rate. Latency
  percentiles exclude pacing and key generation; output also includes actual
  throughput, hit/miss counts, and the Master process peak RSS on Linux.
- The launcher uses `curl` for readiness. Use `MASTER_PORT`, `METRICS_PORT`, or
  `MASTER_RPC_THREADS` to override the defaults; `MASTER_LOG` sets the log path.

Run `bash benchmarks/mooncake_metadata/smoke.sh third_party/mooncake/build-metadata`
to verify exact counts, a single-key hit range, Get-only misses, and both rate
limits with real RPCs.
