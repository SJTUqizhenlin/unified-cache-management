#!/usr/bin/env python3
"""Generate hot_prefix hit-length variation traces from the 32k/s63 baseline.

Hit length = shared 512-token prefix blocks; per-request compute = the
request-unique tail blocks. All variants keep input_length=32768
(64 blocks x 512 tok), output_length=128, timestamps=0 (burst0: pacing is
decided by MAX_CONCURRENCY / server capacity).

  t512  = 63 shared + 1 unique tail block  -> 512 unique tok / request (== s63)
  t1024 = 62 shared + 2 unique tail blocks -> 1024 unique tok / request
  t2048 = 60 shared + 4 unique tail blocks -> 2048 unique tok / request
  t4096 = 56 shared + 8 unique tail blocks -> 4096 unique tok / request

Hash layout follows the baseline s63 file:
  * shared prefix hashes: 1000 .. 1062 (same ids as the original trace, so
    prefix blocks stay byte-identical across variants);
  * request i, tail block j of variant KIND: VARIANT_BASE[KIND] + 1000*i + j.
    Each variant gets its own tail-hash numbering space so the same hash never
    appears in two variants: identical hashes render identical token blocks,
    and a shared tail hash would silently let one variant's "unique" block
    hit another variant's cache (polluting the per-request-compute metric).
    None of the variant bases collide with the baseline s63 space either
    (s63 tails are 100000 + 1000*i, i < 128 -> < 228000).

Usage:  python3 scripts/gen_hitlen_traces.py --out-dir /workspace-genet/Downloads
"""
import argparse
import json
import os

BLOCK = 512
N_REQ = 128
TOTAL_BLOCKS = 64
OUTPUT_LEN = 128

# kind -> number of request-unique tail blocks
SPEC = {"t512": 1, "t1024": 2, "t2048": 4, "t4096": 8}
# Per-variant tail-hash base: spaces are disjoint from each other and from the
# baseline s63 tails (100000 + 1000*i, i < 128 -> max 227000). Each variant's
# tails span base + 1000*(N_REQ-1) + (k-1) ~ base + 128k, so bases must be at
# least 1M apart to be safe.
VARIANT_BASE = {"t512": 1_000_000, "t1024": 2_000_000, "t2048": 3_000_000,
                "t4096": 4_000_000}


def gen(kind: str, out_dir: str) -> str:
    k = SPEC[kind]
    base = VARIANT_BASE[kind]
    shared = list(range(1000, 1000 + (TOTAL_BLOCKS - k)))
    path = os.path.join(out_dir, f"hot_prefix_32k_128_{kind}_burst0.jsonl")
    with open(path, "w", encoding="utf-8") as f:
        for i in range(N_REQ):
            tail = [base + 1000 * i + j for j in range(k)]
            rec = {
                "timestamp": 0,
                "input_length": TOTAL_BLOCKS * BLOCK,
                "output_length": OUTPUT_LEN,
                "hash_ids": shared + tail,
            }
            f.write(json.dumps(rec) + "\n")
    return path


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--out-dir", default="/workspace-genet/Downloads")
    ap.add_argument("--kinds", default=",".join(SPEC),
                    help="comma list of t512,t1024,t2048,t4096")
    args = ap.parse_args()

    os.makedirs(args.out_dir, exist_ok=True)
    for kind in [k.strip() for k in args.kinds.split(",") if k.strip()]:
        if kind not in SPEC:
            raise SystemExit(f"unknown kind '{kind}' (known: {', '.join(SPEC)})")
        path = gen(kind, args.out_dir)
        hit = (TOTAL_BLOCKS - SPEC[kind]) * BLOCK
        print(f"{path}: {N_REQ} req x {TOTAL_BLOCKS * BLOCK} tok "
              f"(shared={TOTAL_BLOCKS - SPEC[kind]} blocks / hit {hit} tok, "
              f"unique tail {SPEC[kind] * BLOCK} tok)")


if __name__ == "__main__":
    main()
