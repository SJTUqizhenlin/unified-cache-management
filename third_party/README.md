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
