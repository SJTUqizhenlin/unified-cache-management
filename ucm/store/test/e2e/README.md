# Manual POSIX filesystem benchmark

Run [posix_multifile_fio.sh](./posix_multifile_fio.sh) on the Linux host or
pod that uses the target filesystem. It requires Bash, Python 3 with PyYAML,
and the `fio` I/O benchmark. Pass the same YAML config used by UCM, or set
`UCM_CONFIG`:

```bash
bash ucm/store/test/e2e/posix_multifile_fio.sh examples/ucm_config_example.yaml
```

The script reads `ucm_connectors[].ucm_connector_config.storage_backends`
for connectors with a `Posix` stage in `store_pipeline`. It tests each
distinct configured path separately, in config order (multiple backend
paths in one field are separated by `:`). The paths must already exist
and be writable. Run outside production traffic: even though the script
does not modify existing cache files, it shares the filesystem with UCM.

Each case writes then reads 1 GiB using 64 KiB I/O with one synchronous
worker. The file layouts are 1 × 1 GiB, 256 × 4 MiB, and 16,384 × 64 KiB.
Files are created during the write run, not pre-created. Each invocation
creates a fresh `ucm-fio.*` directory under each backend and prints its
path. Allow at least 3 GiB plus filesystem metadata per backend path and
remove the printed test directories after collecting the results.

Compare `fio` bandwidth and I/O p99 together with the reported wall time,
which also includes file handling and `fio` startup. On NFS, use
`nfsiostat` or `mountstats` to inspect RPC behavior. Direct I/O bypasses
the Linux client data cache where supported, not the server cache. This
benchmark does not measure an explicit `fsync` or UCM's `rename` publication
step, and reads run on the same client immediately after writes. It is a
manual benchmark, not part of CI.
