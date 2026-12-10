#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
import argparse
import mmap
import os
import tempfile
import time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
from math import ceil, isfinite
from pathlib import Path
from threading import Event

KIB = 1024
MIB = 1024 * 1024
DEFAULT_FILES = 256
DEFAULT_SIZE_MIB = 1024
DEFAULT_THREADS = 8
DEFAULT_IO_SIZE_KIB = 64
DEFAULT_DURATION_SEC = 30


def load_backends(config_path: Path) -> list[Path]:
    try:
        import yaml
    except ImportError as exc:
        raise ValueError("PyYAML is required to read the UCM config") from exc

    try:
        with config_path.open(encoding="utf-8") as stream:
            config = yaml.safe_load(stream)
    except yaml.YAMLError as exc:
        raise ValueError(f"invalid YAML in {config_path}: {exc}") from exc

    connectors = config.get("ucm_connectors") if isinstance(config, dict) else None
    if not isinstance(connectors, list):
        raise ValueError("UCM config must contain a ucm_connectors list")

    paths: dict[Path, None] = {}
    for index, connector in enumerate(connectors):
        settings = (
            connector.get("ucm_connector_config") if isinstance(connector, dict) else None
        )
        if not isinstance(settings, dict):
            raise ValueError(f"ucm_connectors[{index}].ucm_connector_config must be a mapping")
        pipeline = settings.get("store_pipeline", "")
        if not isinstance(pipeline, str) or "Posix" not in pipeline.split("|"):
            continue
        backends = settings.get("storage_backends")
        if not isinstance(backends, str) or not backends:
            raise ValueError(f"Posix connector {index} needs a storage_backends string")
        for path in backends.split(":"):
            if not path or "\x00" in path:
                raise ValueError(f"invalid storage_backends path for Posix connector {index}")
            backend = Path(path).resolve(strict=True)
            if not backend.is_dir():
                raise ValueError(f"Posix backend is not a directory: {backend}")
            paths[backend] = None

    if not paths:
        raise ValueError("no storage_backends found for a Posix store pipeline")
    return list(paths)


def run_worker(
    directory: Path,
    file_count: int,
    blocks_per_file: int,
    io_size: int,
    worker: int,
    workers: int,
    write: bool,
    direct_flag: int,
    deadline_ns: int | None,
    stop_event: Event,
) -> Counter[int]:
    samples: Counter[int] = Counter()
    if file_count == 1:
        # All workers share the file, but each gets a full-block-aligned range.
        start = blocks_per_file * worker // workers
        stop = blocks_per_file * (worker + 1) // workers
        indices = range(1)
    else:
        start, stop = 0, blocks_per_file
        indices = range(worker, file_count, workers)
    flags = (os.O_WRONLY if write else os.O_RDONLY) | direct_flag
    if write and deadline_ns is None and file_count > 1:
        flags |= os.O_CREAT | os.O_EXCL
    if hasattr(os, "O_BINARY"):
        flags |= os.O_BINARY

    with mmap.mmap(-1, io_size) as buffer:
        if write:
            buffer[:] = os.urandom(io_size)
        while True:
            for index in indices:
                if stop_event.is_set() or (
                    deadline_ns is not None and time.perf_counter_ns() >= deadline_ns
                ):
                    return samples
                path = directory / f"block-{index:06d}"
                fd = os.open(path, flags, 0o600)
                with os.fdopen(fd, "wb" if write else "rb", buffering=0) as file:
                    if start:
                        file.seek(start * io_size)
                    transfer = file.write if write else file.readinto
                    for block in range(start, stop):
                        before = time.perf_counter_ns()
                        if stop_event.is_set() or (deadline_ns is not None and before >= deadline_ns):
                            return samples
                        transferred = transfer(buffer)
                        if transferred != io_size:
                            action = "write" if write else "read"
                            raise OSError(
                                f"short {action}: {path} at {block * io_size}: "
                                f"{transferred}/{io_size} bytes"
                            )
                        if deadline_ns is not None:
                            ns = time.perf_counter_ns() - before
                            # Bucket upper bounds keep quantile memory independent of run time.
                            shift = max(0, ns.bit_length() - 6)
                            upper_ns = (((ns >> shift) + 1) << shift) - 1
                            samples[upper_ns] += 1
            if deadline_ns is None:
                return samples


def run_phase(
    directory: Path,
    files: int,
    blocks_per_file: int,
    io_size: int,
    threads: int,
    write: bool,
    direct_flag: int,
    duration_ns: int | None = None,
) -> None:
    workers = min(threads, files if files > 1 else blocks_per_file)
    stop_event = Event()
    samples: Counter[int] = Counter()
    with ThreadPoolExecutor(max_workers=workers) as pool:
        start = time.perf_counter_ns()
        deadline_ns = None if duration_ns is None else start + duration_ns
        jobs = [
            pool.submit(
                run_worker,
                directory,
                files,
                blocks_per_file,
                io_size,
                worker,
                workers,
                write,
                direct_flag,
                deadline_ns,
                stop_event,
            )
            for worker in range(workers)
        ]
        try:
            for job in as_completed(jobs):
                samples.update(job.result())
        finally:
            stop_event.set()
    elapsed = (time.perf_counter_ns() - start) / 1e9
    if duration_ns is None:
        return
    action = "write" if write else "read"
    operations = sum(samples.values())
    if not operations:
        raise ValueError(f"no {action} I/O completed; increase --duration-sec")
    rank = (99 * operations + 99) // 100
    for upper_ns, count in sorted(samples.items()):
        rank -= count
        if rank <= 0:
            p99_ms = upper_ns / 1e6
            break
    print(
        f"  {action:5s}: {operations * io_size / MIB / elapsed:9.2f} MiB/s"
        f" | {operations / blocks_per_file / elapsed:9.2f} equiv files/s"
        f" | I/O p99 ~{p99_ms:8.3f} ms | {operations} I/Os"
        f" | wall {elapsed:.3f} s | threads {workers}",
        flush=True,
    )


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Benchmark multi-threaded POSIX file I/O.",
        formatter_class=argparse.ArgumentDefaultsHelpFormatter,
    )
    parser.add_argument("config", nargs="?", default=os.environ.get("UCM_CONFIG"))
    parser.add_argument(
        "--threads", type=int, default=DEFAULT_THREADS, help="maximum threads per phase"
    )
    parser.add_argument(
        "--size-mib", type=int, default=DEFAULT_SIZE_MIB, help="total MiB per backend"
    )
    parser.add_argument(
        "--io-size-kib", type=int, default=DEFAULT_IO_SIZE_KIB, help="KiB per I/O call"
    )
    parser.add_argument(
        "--files",
        type=int,
        default=DEFAULT_FILES,
        metavar="N",
        help="number of equal-size files per backend",
    )
    parser.add_argument(
        "--duration-sec",
        type=float,
        default=DEFAULT_DURATION_SEC,
        help="seconds for each of the write and read phases",
    )
    parser.add_argument(
        "--buffered", action="store_true", help="use OS page caching instead of O_DIRECT"
    )
    args = parser.parse_args()
    if not args.config:
        parser.error("provide a UCM YAML config path or set UCM_CONFIG")
    if args.threads < 1:
        parser.error("--threads must be positive")
    if args.size_mib < 1 or args.io_size_kib < 1:
        parser.error("--size-mib and --io-size-kib must be positive")
    if args.files < 1:
        parser.error("--files must be positive")
    if not isfinite(args.duration_sec) or args.duration_sec <= 0:
        parser.error("--duration-sec must be finite and positive")
    seconds, fraction = divmod(args.duration_sec, 1)
    duration_ns = int(seconds) * 10**9 + ceil(fraction * 1e9)
    total = args.size_mib * MIB
    io_size = args.io_size_kib * KIB
    file_size, remainder = divmod(total, args.files)
    if remainder:
        parser.error(f"total size ({total} bytes) must be divisible by --files ({args.files})")
    blocks_per_file, remainder = divmod(file_size, io_size)
    if remainder:
        parser.error(
            f"file size ({file_size} bytes) must be divisible by I/O size ({io_size} bytes)"
        )
    direct_flag = 0
    if not args.buffered:
        direct_flag = getattr(os, "O_DIRECT", 0)
        if not direct_flag:
            parser.error("O_DIRECT is unavailable on this OS; use --buffered to test page-cached I/O")

    try:
        backends = load_backends(Path(args.config))
        print(f"I/O mode: {'O_DIRECT' if direct_flag else 'buffered (OS page cache)'}")
        print(
            f"Per backend: {args.size_mib} MiB, {args.files} file(s) x {file_size // KIB} KiB, "
            f"{args.io_size_kib} KiB/I/O, "
            f"up to {args.threads} threads, {args.duration_sec:g} s per phase"
        )
        for backend in backends:
            root = Path(tempfile.mkdtemp(prefix="ucm-posix-bench.", dir=backend))
            print(f"\nPOSIX backend: {backend}\nTest data directory: {root}", flush=True)
            if args.files == 1:
                (root / "block-000000").touch(exist_ok=False)
            print("Preparing files (not timed)...", flush=True)
            run_phase(root, args.files, blocks_per_file, io_size, args.threads, True, direct_flag)
            for write in (True, False):
                print(f"Running {'write' if write else 'read'} phase...", flush=True)
                run_phase(
                    root,
                    args.files,
                    blocks_per_file,
                    io_size,
                    args.threads,
                    write,
                    direct_flag,
                    duration_ns,
                )
    except (OSError, ValueError) as exc:
        parser.exit(1, f"Error: {exc}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
