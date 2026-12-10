#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

usage() {
    printf 'Usage: %s TEST_DIRECTORY\n' "${0##*/}"
    echo "Run fio against an existing directory on the target filesystem."
    echo "Writes 3 GiB in a fresh subdirectory and keeps the files for inspection."
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    usage
    exit 0
fi
if [[ $# != 1 || ! -d $1 ]]; then
    usage >&2
    exit 2
fi
if ! command -v fio >/dev/null || [[ $(fio --version) != fio-* ]]; then
    echo "Error: the fio I/O benchmark is required." >&2
    exit 1
fi

base=$(cd -- "$1" && pwd -P)
root=$(mktemp -d "$base/ucm-fio.XXXXXX")
printf 'Test data directory: %s\n' "$root"
TIMEFORMAT='Wall time: %3R s'

bench() {
    local label=$1 files=$2 per_file=$3 dir="$root/$1"
    mkdir -- "$dir"

    local common=(
        --name=bench --directory="$dir" --ioengine=psync --direct=1
        --numjobs=1 --iodepth=1 --bs=64k --io_size=1g
        --nrfiles="$files" --filesize="$per_file" --openfiles=1
        --file_service_type=sequential --group_reporting
    )

    printf '\n=== %s: write (%s x %s) ===\n' "$label" "$files" "$per_file"
    time fio "${common[@]}" --rw=write --create_on_open=1 --fallocate=none

    printf '\n=== %s: read (%s x %s) ===\n' "$label" "$files" "$per_file"
    time fio "${common[@]}" --rw=read --allow_file_create=0
}

bench single 1 1g
bench multi 256 4m
bench small 16384 64k
