#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: bash run.sh MOONCAKE_BUILD_DIR [benchmark flags]

Flags: --clients=N --prefill_keys=N --batch_size=N --key_bytes=N
       --batches=N --read_percent=N (or --puts=N --gets=N)
       --get_begin=N --get_end=N --put_rate=N --get_rate=N
       --object_bytes=N --seed=N
Defaults: key_bytes=64; unset or zero get_end follows prefill_keys.
Reports separate Master and client CPU percentages for the mixed phase.
Environment: MASTER_PORT (50051), METRICS_PORT (51051),
             MASTER_RPC_THREADS (16),
             MC_STORE_RPC_CLIENT_IO_THREADS (defaults to MASTER_RPC_THREADS),
             MASTER_LOG (a temporary file by default)
EOF
}

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
    usage
    exit 0
fi
if [[ $# == 0 ]]; then
    usage >&2
    exit 2
fi

build_dir=$1
shift
master=$build_dir/mooncake-store/src/mooncake_master
benchmark=$build_dir/ucm_mooncake_metadata_bench
for executable in "$master" "$benchmark"; do
    if [[ ! -x "$executable" ]]; then
        printf 'Missing executable: %s (see third_party/README.md for build commands)\n' \
            "$executable" >&2
        exit 2
    fi
done
if ! command -v curl >/dev/null; then
    printf 'curl is required to check Master readiness.\n' >&2
    exit 2
fi
for arg in "$@"; do
    case "$arg" in
        --master|--master=*|-master|-master=*|--master_pid|--master_pid=*|-master_pid|-master_pid=*|--flagfile|--flagfile=*|-flagfile|-flagfile=*|--fromenv*|-fromenv*|--tryfromenv*|-tryfromenv*)
            printf 'The launcher owns the Master settings; unsupported flag: %s\n' "$arg" >&2
            exit 2
            ;;
    esac
done

master_port=${MASTER_PORT:-50051}
metrics_port=${METRICS_PORT:-51051}
for port in "$master_port" "$metrics_port"; do
    if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] || (( port > 65535 )); then
        printf 'Invalid port: %s\n' "$port" >&2
        exit 2
    fi
    if ( : >"/dev/tcp/127.0.0.1/$port" ) 2>/dev/null; then
        printf 'Port %s is already in use; choose a free port.\n' "$port" >&2
        exit 2
    fi
done
if [[ "$master_port" == "$metrics_port" ]]; then
    printf 'MASTER_PORT and METRICS_PORT must differ.\n' >&2
    exit 2
fi

export MC_RPC_PROTOCOL=tcp
master_rpc_threads=${MASTER_RPC_THREADS:-16}
client_rpc_io_threads=${MC_STORE_RPC_CLIENT_IO_THREADS:-$master_rpc_threads}
master_log=${MASTER_LOG:-$(mktemp "${TMPDIR:-/tmp}/mooncake-master.XXXXXX")}
printf 'Master log: %s\n' "$master_log" >&2
printf 'RPC thread settings: master=%s client_io=%s\n' \
    "$master_rpc_threads" "$client_rpc_io_threads" >&2
master_pid=
bench_pid=
cleanup() {
    if [[ -n "$bench_pid" ]]; then
        kill "$bench_pid" 2>/dev/null || true
        wait "$bench_pid" 2>/dev/null || true
    fi
    if [[ -n "$master_pid" ]]; then
        kill "$master_pid" 2>/dev/null || true
        wait "$master_pid" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

"$master" --rpc_address=127.0.0.1 --rpc_port="$master_port" \
    --metrics_host=127.0.0.1 --metrics_port="$metrics_port" \
    --enable_metric_reporting=true --enable_ha=false --enable_offload=false \
    --rpc_thread_num="$master_rpc_threads" --memory_allocator=offset \
    --eviction_high_watermark_ratio=1.0 >"$master_log" 2>&1 &
master_pid=$!

ready=0
deadline=$((SECONDS + 30))
while kill -0 "$master_pid" 2>/dev/null && (( SECONDS < deadline )); do
    if health=$(curl --noproxy '*' --fail --silent --max-time 1 \
        "http://127.0.0.1:$metrics_port/health") &&
        grep -Eq '"service_ready"[[:space:]]*:[[:space:]]*true' <<<"$health" &&
        ( : >"/dev/tcp/127.0.0.1/$master_port" ) 2>/dev/null; then
        ready=1
        break
    fi
    sleep 0.2
done
if (( ! ready )); then
    printf 'Master did not become ready; see %s\n' "$master_log" >&2
    exit 1
fi

MC_STORE_RPC_CLIENT_IO_THREADS="$client_rpc_io_threads" \
    "$benchmark" --master="127.0.0.1:$master_port" --master_pid="$master_pid" "$@" &
bench_pid=$!
status=0
wait "$bench_pid" || status=$?
bench_pid=
if ! kill -0 "$master_pid" 2>/dev/null; then
    printf 'Master exited during the run; see %s\n' "$master_log" >&2
    exit 1
fi
exit "$status"
