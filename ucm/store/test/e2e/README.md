# Manual POSIX filesystem benchmark

Run [posix_multifile_fio.sh](./posix_multifile_fio.sh) on the Linux host or
pod that uses the target filesystem. It requires Bash and the `fio` I/O
benchmark. Pass an existing, writable test directory on the mount, not an
active UCM cache directory:

```bash
bash ucm/store/test/e2e/posix_multifile_fio.sh /mnt/nfs/bench
```

Each case writes then reads 1 GiB using 64 KiB I/O with one synchronous
worker. The file layouts are 1 × 1 GiB, 256 × 4 MiB, and 16,384 × 64 KiB.
Files are created during the write run, not pre-created. Each invocation
creates a fresh `ucm-fio.*` directory and prints its path; allow at least
3 GiB plus filesystem metadata and remove that specific directory after
collecting the results.

Compare `fio` bandwidth and I/O p99 together with the reported wall time,
which also includes file handling and `fio` startup. On NFS, use
`nfsiostat` or `mountstats` to inspect RPC behavior. Direct I/O bypasses
the Linux client data cache where supported, not the server cache. This
benchmark does not measure an explicit `fsync` or UCM's `rename` publication
step, and reads run on the same client immediately after writes. It is a
manual benchmark, not part of CI.
