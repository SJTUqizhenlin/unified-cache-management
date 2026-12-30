#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
    echo 'Usage: bash smoke.sh MOONCAKE_BUILD_DIR' >&2
    exit 2
fi
launcher=$(dirname "${BASH_SOURCE[0]}")/run.sh

result=$(bash "$launcher" "$1" --clients=3 --prefill_keys=19 --batches=10 \
    --read_percent=70 --batch_size=4 --key_bytes=34 --get_begin=18 \
    --put_rate=20 --get_rate=20)
printf '%s\n' "$result"
grep -Fq 'key_bytes=34 get_range=[18,19) get_end_source=prefill' <<<"$result"
grep -qx 'PREFILL keys=19' <<<"$result"
grep -q '^MIXED batches=10 put_batches=3 get_batches=7 ' <<<"$result"
grep -q '^PUT batches=3 keys=12 committed=12 in_place=12 ' <<<"$result"
grep -Eq '^PUT .* planned=12 planned_bytes=12288 descriptor_digest=[0-9]+$' <<<"$result"
grep -q '^GET batches=7 keys=28 ' <<<"$result"
grep -Eq '^master_rss_mixed_begin_kib=[1-9][0-9]* master_rss_mixed_end_kib=[1-9][0-9]*$' \
    <<<"$result"
awk '
    $1 == "PREFILL" { prefill = NR; if (NF != 2) exit 1 }
    $1 == "MIXED" {
        if (!prefill || prefill >= NR) exit 1
        for (i = 2; i <= NF; i++) {
            if ($i ~ /^seconds=/) {
                elapsed = substr($i, 9) + 0
                if (elapsed >= 0.3) checked++
            }
        }
    }
    $1 == "GET" {
        split($4, hits, "=")
        split($5, misses, "=")
        split($6, not_ready, "=")
        for (i = 7; i <= NF; i++) {
            if ($i ~ /^planned=/) planned = substr($i, 9) + 0
            if ($i ~ /^planned_bytes=/) bytes = substr($i, 15) + 0
        }
        if (hits[2] + not_ready[2] == 28 && misses[2] == not_ready[2] &&
            planned == hits[2] && bytes == 1024 * planned) reads++
    }
    $1 == "CPU" {
        split($2, process, "=")
        split($3, pid, "=")
        split($4, window, "=")
        split($5, user, "=")
        split($6, kernel, "=")
        split($7, total, "=")
        number = "^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$"
        if ($2 !~ /^process=(master|client)$/ || $3 !~ /^pid=[1-9][0-9]*$/ ||
            $4 !~ /^window_seconds=/ || window[2] + 0 < 0.3 ||
            $5 !~ /^user_pct=/ || user[2] !~ number ||
            $6 !~ /^system_pct=/ || kernel[2] !~ number ||
            $7 !~ /^cpu_pct=/ || total[2] !~ number) exit 1
        error = user[2] + kernel[2] - total[2]
        if (error < -0.01 || error > 0.01 || process[2] in pids) exit 1
        pids[process[2]] = pid[2]
    }
    END {
        if (checked != 1 || reads != 1 || !("master" in pids) ||
            !("client" in pids) || pids["master"] == pids["client"]) exit 1
    }
' <<<"$result"

result=$(bash "$launcher" "$1" --clients=2 --prefill_keys=20 --puts=0 \
    --gets=3 --batch_size=2 --get_begin=20 --get_end=21)
printf '%s\n' "$result"
grep -Fq 'key_bytes=64 get_range=[20,21) get_end_source=explicit' <<<"$result"
grep -q '^GET batches=3 keys=6 hits=0 misses=6 ' <<<"$result"
grep -Eq '^GET .* planned=0 planned_bytes=0 descriptor_digest=0$' <<<"$result"
if grep -q '^PUT ' <<<"$result"; then
    echo 'Get-only run unexpectedly executed Put' >&2
    exit 1
fi

result=$(bash "$launcher" "$1" --clients=1 --prefill_keys=1 --batches=8 \
    --read_percent=50 --batch_size=1 --get_end=0)
printf '%s\n' "$result"
grep -Fq 'get_range=[0,1) get_end_source=prefill' <<<"$result"
grep -q '^PUT batches=4 keys=4 committed=4 in_place=4 ' <<<"$result"
grep -q '^GET batches=4 keys=4 hits=4 misses=0 not_ready=0 ' <<<"$result"
