# Manual POSIX filesystem benchmark

Run [posix_multifile_bench.py](./posix_multifile_bench.py) on the Linux host
or pod that uses the target filesystem. It requires Python 3 with PyYAML
but does not use `fio`. Pass the same YAML config used by UCM, or set
`UCM_CONFIG`:

```bash
python3 ucm/store/test/e2e/posix_multifile_bench.py examples/ucm_config_example.yaml
```

The script reads `ucm_connectors[].ucm_connector_config.storage_backends`
for connectors with a `Posix` stage in `store_pipeline`. It tests each
distinct configured path separately, in config order (multiple backend
paths in one field are separated by `:`). The paths must already exist
and be writable. Run outside production traffic: even though the script
does not modify existing cache files, it shares the filesystem with UCM.

Each run tests one file count per backend. The script defaults to
`--files 256 --size-mib 1024 --threads 8 --io-size-kib 64`, giving
256 files of 4 MiB. Override the defaults on the command line:

```bash
python3 ucm/store/test/e2e/posix_multifile_bench.py examples/ucm_config_example.yaml \
    --files 256 --size-mib 512 --threads 16 --io-size-kib 128
```

The total bytes must be divisible by the file count, and the resulting
per-file size must be divisible by the I/O size. Invalid combinations
are rejected before any benchmark files are created. Threads work on
disjoint I/O ranges for `--files 1` and on separate files otherwise.
Thread count need not divide the workload; the actual count is capped by
the number of available I/O blocks in a single file or by the file count
in a multi-file run. The single file is created empty before timing,
whereas file creation is timed in a multi-file run.
Use `--threads 1` for a serial baseline or `--files 16 --size-mib 8` for a smoke run.
Each invocation leaves a new `ucm-posix-bench.*` directory under each
backend. Allow at least 1 GiB plus metadata per backend with default
settings; remove the printed directories after collecting the results.

Compare throughput (MiB/s and files/s), per-call I/O p99, and wall time
(including file handling during the phase). The default is `O_DIRECT`,
which bypasses the Linux client data page cache where supported, not the
server cache. Use `--buffered` explicitly to measure page-cached I/O; the
script does not silently fall back if direct I/O fails. Writes reuse a
random block per worker, so results on deduplicating storage may not
represent unique data. On NFS, use `nfsiostat` or `mountstats` to inspect RPC
behavior. The benchmark does not measure `fsync` or UCM's `rename`
publication step. Reads run on the same client immediately after writes.
This is a manual benchmark, not part of CI.
