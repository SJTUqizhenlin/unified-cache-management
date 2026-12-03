"""Report deltas between two raw UCM Store Stats snapshots per benchmark round."""

import argparse
import csv
import re
from collections import defaultdict
from decimal import Decimal
from pathlib import Path


COUNTERS = {
    "posix_write_bytes": "ucm:posix_h2s_bytes_total",
    "posix_read_bytes": "ucm:posix_s2h_bytes_total",
    "cache_dump_bytes": "ucm:cache_dump_bytes_total",
    "cache_load_bytes": "ucm:cache_load_bytes_total",
    "cache_dump_shards": "ucm:cache_dump_shards_total",
    "lookup_blocks": "ucm:posix_lookup_query_blocks_total",
    "lookup_hit_blocks": "ucm:posix_lookup_hit_blocks_total",
    "prefix_query_tokens": "ucm:total_prefix_query_tokens_total",
    "hbm_hit_tokens": "ucm:gpu_hbm_hit_tokens_total",
    "ucm_hit_tokens": "ucm:ucm_hit_tokens_total",
}
GAUGES = {"file_count": "ucm_bench:files", "file_bytes": "ucm_bench:file_bytes"}
HISTOGRAMS = {
    "posix_dump_mean_ms": "ucm:posix_dump_task_duration_ms",
    "posix_load_mean_ms": "ucm:posix_load_task_duration_ms",
    "save_wait_mean_ms": "ucm:save_completion_wait_duration",
    "fawa_load_wait_mean_ms": "ucm:fawa_load_wait_duration_ms",
}
SAMPLE = re.compile(r"([\w:]+)(\{.*\})?\s+(\S+)(?:\s+\S+)?")


def read_snapshot(path):
    samples = defaultdict(dict)
    times = {}
    with path.open(encoding="utf-8") as stream:
        for line in stream:
            line = line.strip()
            if line.startswith(("# replay_started_at ", "# sampled_at ")):
                _, key, value = line.split()
                times[key] = Decimal(value)
            match = SAMPLE.fullmatch(line)
            if match:
                name, labels, raw = match.groups()
                value = Decimal(raw)
                if value.is_finite():
                    samples[name][labels or ""] = value
    elapsed = times["sampled_at"] - times["replay_started_at"]
    return samples, elapsed


def delta(start, end, name, *, counter=True):
    before, after = start.get(name), end.get(name)
    if not before or not after or before.keys() != after.keys():
        return None
    changes = [after[labels] - value for labels, value in before.items()]
    if counter and any(change < 0 for change in changes):
        return None
    return sum(changes)


def round_stats(directory):
    row = {"round": directory.name, "status": "ok"}
    snapshots = {}
    for label in ("start", "end"):
        path = directory / f"store_stats_{label}.prom"
        if path.is_file():
            snapshots[label], elapsed = read_snapshot(path)
            row[f"{label}_s"] = f"{elapsed:.3f}"
    missing = [label for label in ("start", "end") if label not in snapshots]
    if missing:
        row["status"] = "missing_" + "_".join(missing)
        return row
    if Decimal(row["end_s"]) < Decimal(row["start_s"]):
        row["status"] = "out_of_order"
        return row
    start, end = snapshots["start"], snapshots["end"]
    row.update({key: delta(start, end, name) for key, name in COUNTERS.items()})
    row.update({key: delta(start, end, name, counter=False) for key, name in GAUGES.items()})
    for key, name in HISTOGRAMS.items():
        total = delta(start, end, f"{name}_sum")
        count = delta(start, end, f"{name}_count")
        row[key] = f"{total / count:.3f}" if total is not None and count else None
    if all(row[key] is None for key in COUNTERS):
        row["status"] = "no_comparable_counters"
    return row


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("rounds", nargs="+", type=Path)
    args = parser.parse_args()
    columns = ["round", "status", "start_s", "end_s", *COUNTERS, *GAUGES, *HISTOGRAMS]
    with args.output.open("w", encoding="utf-8", newline="") as stream:
        writer = csv.writer(stream, delimiter="\t", lineterminator="\n")
        writer.writerow(columns)
        for directory in args.rounds:
            row = round_stats(directory)
            values = {key: "n/a" if row.get(key) is None else str(row[key]) for key in columns}
            writer.writerow(values.values())
            print(
                "{round}: {status} | t={start_s}..{end_s}s | Posix 写/读 Δ {posix_write_bytes}"
                " / {posix_read_bytes} B | Cache dump/load Δ {cache_dump_bytes} / "
                "{cache_load_bytes} B | 文件数 Δ {file_count}".format(**values)
            )


if __name__ == "__main__":
    main()
