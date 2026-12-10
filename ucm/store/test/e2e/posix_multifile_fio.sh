#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

usage() {
    printf 'Usage: %s [UCM_CONFIG_YAML]\n' "${0##*/}"
    echo "Read POSIX storage_backends from UCM_CONFIG_YAML (or UCM_CONFIG)."
    echo "Writes 3 GiB per backend in fresh subdirectories and keeps the files."
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    usage
    exit 0
fi
config=${1:-${UCM_CONFIG:-}}
if [[ $# -gt 1 || -z $config || ! -f $config ]]; then
    printf 'Error: provide an existing UCM YAML config (got %s).\n' "${config:-none}" >&2
    usage >&2
    exit 2
fi
if ! command -v python3 >/dev/null; then
    echo "Error: Python 3 with PyYAML is required." >&2
    exit 1
fi
if ! command -v fio >/dev/null || [[ $(fio --version) != fio-* ]]; then
    echo "Error: the fio I/O benchmark is required." >&2
    exit 1
fi

backend_paths=$(python3 - "$config" <<'PY'
import sys

try:
    import yaml
except ImportError:
    sys.exit("Error: PyYAML is required to read the UCM config.")

try:
    with open(sys.argv[1], encoding="utf-8") as stream:
        config = yaml.safe_load(stream)
except (OSError, yaml.YAMLError) as exc:
    sys.exit(f"Error reading UCM config: {exc}")

connectors = config.get("ucm_connectors") if isinstance(config, dict) else None
if not isinstance(connectors, list):
    sys.exit("Error: UCM config must contain a ucm_connectors list.")

paths = {}
for index, connector in enumerate(connectors):
    settings = connector.get("ucm_connector_config") if isinstance(connector, dict) else None
    if not isinstance(settings, dict):
        sys.exit(f"Error: ucm_connectors[{index}].ucm_connector_config must be a mapping.")
    pipeline = settings.get("store_pipeline", "")
    if not isinstance(pipeline, str) or "Posix" not in pipeline.split("|"):
        continue
    backends = settings.get("storage_backends")
    if not isinstance(backends, str) or not backends:
        sys.exit(f"Error: POSIX connector {index} needs a storage_backends string.")
    for path in backends.split(":"):
        if not path or "\n" in path or "\r" in path or "\x00" in path:
            sys.exit(f"Error: invalid path in storage_backends for POSIX connector {index}.")
        paths[path] = None

if not paths:
    sys.exit("Error: no storage_backends found for a Posix store pipeline.")
print(*paths, sep="\n")
PY
)
mapfile -t backends <<< "$backend_paths"
for base in "${backends[@]}"; do
    if [[ ! -d $base || ! -w $base || ! -x $base ]]; then
        printf 'Error: POSIX backend is not an accessible, writable directory: %s\n' "$base" >&2
        exit 1
    fi
done

TIMEFORMAT='Wall time: %3R s'

bench() {
    local root=$1 label=$2 files=$3 per_file=$4 dir="$1/$2"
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

for base in "${backends[@]}"; do
    base=$(cd -- "$base" && pwd -P)
    root=$(mktemp -d "$base/ucm-fio.XXXXXX")
    printf '\nPOSIX backend: %s\nTest data directory: %s\n' "$base" "$root"
    bench "$root" single 1 1g
    bench "$root" multi 256 4m
    bench "$root" small 16384 64k
done
