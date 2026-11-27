#!/usr/bin/env python3
"""Generate hot_prefix hit-length variation traces.

Two families are supported.

1) 32k t-series (input_length=32768, 64 blocks x 512 tok). Hit length =
   shared prefix blocks; per-request compute = the request-unique tail blocks.
   output_length=128, timestamps=0 (burst0: pacing is decided by
   MAX_CONCURRENCY / server capacity).

     t512  = 63 shared + 1 unique tail block  -> 512 unique tok / request (== s63)
     t1024 = 62 shared + 2 unique tail blocks -> 1024 unique tok / request
     t2048 = 60 shared + 4 unique tail blocks -> 2048 unique tok / request
     t4096 = 56 shared + 8 unique tail blocks -> 4096 unique tok / request
     t7680 = 49 shared + 15 unique tail blocks -> 7680 unique tok / request
     t15360 = 34 shared + 30 unique tail blocks -> 15360 unique tok / request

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

2) Large s-series with a single unique tail block (same layout as the
   existing 64k/s127 and 128k/s255 traces):

     128k/s255 = 256 blocks: 255 shared (hit 130560 tok) + 1 unique (512 tok)
     256k/s511 = 512 blocks: 511 shared (hit 261632 tok) + 1 unique (512 tok)

Usage:
  # 32k t-series (default; includes the new t15360)
  python3 scripts/gen_hitlen_traces.py --out-dir /workspace-genet/Downloads
  # only the large traces
  python3 scripts/gen_hitlen_traces.py --out-dir /workspace-genet/Downloads \
      --kinds '' --large-kinds 256k
"""
import argparse
import json
import os

BLOCK = 512
N_REQ = 128
OUTPUT_LEN = 128

# 32k t-series: kind -> number of request-unique tail blocks
SPEC = {"t512": 1, "t1024": 2, "t2048": 4, "t4096": 8, "t7680": 15,
        "t15360": 30}
TOTAL_BLOCKS = 64
# Per-variant tail-hash base: spaces are disjoint from each other and from the
# baseline s63 tails (100000 + 1000*i, i < 128 -> max 227000). Each variant's
# tails span base + 1000*(N_REQ-1) + (k-1) ~ base + 128k, so bases must be at
# least 1M apart to be safe.
VARIANT_BASE = {"t512": 1_000_000, "t1024": 2_000_000, "t2048": 3_000_000,
                "t4096": 4_000_000, "t7680": 5_000_000, "t15360": 6_000_000}

# Large s-series: kind -> total 512-token blocks (one unique tail block).
LARGE_SPEC = {"128k": 256, "256k": 512}
LARGE_TAIL_BASE = 100_000


def gen_t(kind: str, out_dir: str) -> str:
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


def gen_large(kind: str, out_dir: str) -> str:
    total = LARGE_SPEC[kind]
    shared_blocks = total - 1
    shared = list(range(1000, 1000 + shared_blocks))
    path = os.path.join(
        out_dir, f"hot_prefix_{kind}_128_s{shared_blocks}_burst0.jsonl")
    with open(path, "w", encoding="utf-8") as f:
        for i in range(N_REQ):
            tail = [LARGE_TAIL_BASE + 1000 * i]
            rec = {
                "timestamp": 0,
                "input_length": total * BLOCK,
                "output_length": OUTPUT_LEN,
                "hash_ids": shared + tail,
            }
            f.write(json.dumps(rec) + "\n")
    return path


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--out-dir", default="/workspace-genet/Downloads")
    ap.add_argument("--kinds", default=",".join(SPEC),
                    help="comma list of " + ",".join(SPEC))
    ap.add_argument("--large-kinds", default="",
                    help="comma list of " + ",".join(LARGE_SPEC))
    args = ap.parse_args()

    os.makedirs(args.out_dir, exist_ok=True)
    for kind in [k.strip() for k in args.kinds.split(",") if k.strip()]:
        if kind not in SPEC:
            raise SystemExit(f"unknown kind '{kind}' (known: {', '.join(SPEC)})")
        path = gen_t(kind, args.out_dir)
        hit = (TOTAL_BLOCKS - SPEC[kind]) * BLOCK
        print(f"{path}: {N_REQ} req x {TOTAL_BLOCKS * BLOCK} tok "
              f"(shared={TOTAL_BLOCKS - SPEC[kind]} blocks / hit {hit} tok, "
              f"unique tail {SPEC[kind] * BLOCK} tok)")

    for kind in [k.strip() for k in args.large_kinds.split(",") if k.strip()]:
        if kind not in LARGE_SPEC:
            raise SystemExit(
                f"unknown large kind '{kind}' (known: {', '.join(LARGE_SPEC)})")
        path = gen_large(kind, args.out_dir)
        total = LARGE_SPEC[kind]
        hit = (total - 1) * BLOCK
        print(f"{path}: {N_REQ} req x {total * BLOCK} tok "
              f"(shared={total - 1} blocks / hit {hit} tok, unique tail {BLOCK} tok)")


if __name__ == "__main__":
    main()
