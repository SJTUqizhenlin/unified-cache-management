#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
    echo 'Usage: bash smoke.sh MOONCAKE_BUILD_DIR' >&2
    exit 2
fi
launcher=$(dirname "${BASH_SOURCE[0]}")/run.sh

result=$(bash "$launcher" "$1" --clients=3 --puts=5 --gets=7 --batch_size=4 \
    --get_begin=19 --get_end=20 --put_rate=20 --get_rate=20)
printf '%s\n' "$result"
grep -q '^PUT batches=5 keys=20 committed=20 ' <<<"$result"
grep -q '^GET batches=7 keys=28 hits=28 misses=0 ' <<<"$result"
awk '
    $1 == "PUT" || $1 == "GET" {
        for (i = 2; i <= NF; i++) {
            if ($i ~ /^seconds=/) {
                elapsed = substr($i, 9) + 0
                if (elapsed >= ($1 == "PUT" ? 0.2 : 0.3)) checked++
            }
        }
    }
    END { exit checked != 2 }
' <<<"$result"

result=$(bash "$launcher" "$1" --clients=2 --puts=0 --gets=3 --batch_size=2 \
    --get_begin=20 --get_end=21)
printf '%s\n' "$result"
grep -q '^GET batches=3 keys=6 hits=0 misses=6 ' <<<"$result"
if grep -q '^PUT ' <<<"$result"; then
    echo 'Get-only run unexpectedly executed Put' >&2
    exit 1
fi
