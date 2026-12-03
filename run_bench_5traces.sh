#!/usr/bin/env bash
# run_bench_5traces.sh — 一键串行跑 TRACE_LIST 中的全部压测（默认 13 组）：
# 同一套 server 参数（默认开启 msprof；--no-msprof 或 MSPROF=0 可关闭），
# client 逐个回放 hot_prefix trace，每组产出：benchmark 指标快照 + server 日志 +
# msprof 目录 + mstx 视图目录。
#
# 轮次设计：
#   server 每轮重启（参数完全一致；默认每轮清空 UCM 磁盘缓存 = 冷启动基线，
#   设 KEEP_CACHE=1 可保留）。每轮 msprof 输出目录独立：
#       $PROF_BASE/round_<i>_<trace短名>/            （msprof 采集）
#       $PROF_BASE/round_<i>_<trace短名>_mstx_view   （Insight 可导入视图，自动生成）
#   client 每轮用 client_test_pod.sh --replay-only --stop-server（server 停止由
#   client 收尾；msprof 的 mstx 视图由 server 脚本拉起的监视进程在采集窗口结束时
#   自动拼装并杀掉设备解析——见 scripts/build_mstx_view.sh）。
#
# TRACE_LIST（TRACE_DIR 下须已存在）：
#   hot_prefix_4k_64_s7             64 请求 x 4096 tok
#   hot_prefix_8k_128_s15_burst0    128 请求 x 8192 tok（burst）
#   hot_prefix_16k_128_s31_burst0   128 请求 x 16384 tok（burst）
#   hot_prefix_32k_128_s63_burst0   128 请求 x 32768 tok（burst）
#   hot_prefix_64k_128_s127_burst0  128 请求 x 65536 tok（burst）
#   hot_prefix_128k_128_s255_burst0 128 请求 x 131072 tok（burst）
#   hot_prefix_256k_128_s511_burst0 128 请求 x 262144 tok（burst；需 max_model_len>=262400）
#   hot_prefix_32k_128_t512_burst0  32k，共享 63 块 + 1 独有块（≡ s63）
#   hot_prefix_32k_128_t1024_burst0 32k，共享 62 块 + 2 独有块
#   hot_prefix_32k_128_t2048_burst0 32k，共享 60 块 + 4 独有块
#   hot_prefix_32k_128_t4096_burst0 32k，共享 56 块 + 8 独有块
#   hot_prefix_32k_128_t7680_burst0 32k，共享 49 块 + 15 独有块
#   hot_prefix_32k_128_t15360_burst0 32k，共享 34 块 + 30 独有块
#   （burst0 trace 时间戳全为 0，实际节奏由 MAX_CONCURRENCY 与服务端算力决定；
#    参考：并发 1 时 8k/16k 轮回放约 50-60 分钟，13 轮全程预计 12 小时以上）
#
# 用法：
#   ./run_bench_5traces.sh                     # 全部 13 轮
#   ./run_bench_5traces.sh --rounds 16k,4k     # 只跑指定轮（短名或序号 1-13）
#   ./run_bench_5traces.sh --store-stats 60,180 # 每轮正式回放开始后 60s / 180s 采样
#   STORE_STATS=1 ./run_bench_5traces.sh      # 用 STORE_STATS_START / STORE_STATS_END（默认 60 / 180 秒）
#   ./run_bench_5traces.sh --no-msprof --store-stats 60,180 # 只采集 Store Stats
#   ./run_bench_5traces.sh --dry-run           # 只打印将执行的轮次
#
# 环境变量（透传给 server/client 脚本，全部可选）：
#   PORT / MODEL / DEVICES / CACHE_DIR / KEEP_CACHE / MAX_CONCURRENCY /
#   GPU_MEMORY_UTILIZATION / MSPROF（默认 1）/ MSPROF_DELAY（默认 800）/ MSPROF_DURATION（默认 200）
#   WAIT_NPU_FREE_SEC（client 健康检查总预算，默认 3600s；TP8+msprof 冷启动较慢）
#
# 换模型：MODEL=/mnt/model/XXX ./run_bench_5traces.sh（server/client 同步切换；
#   server_test_pod.sh 会为 GLM-5.2-w4a8 / DeepSeek-V4-Flash 自动加量化、EP、
#   chunked-prefill、MTP 等参数；其它模型如需同等参数用 MAX_NUM_SEQS /
#   MAX_NUM_BATCHED_TOKENS env 显式给）
#
# 结果（每轮结束打印，最后输出总表）：
#   $RESULTS_BASE（默认 ~/ucm-bench/<时间戳>/）：
#     round_<i>_<trace>/metrics.xlsx     该轮 benchmark 指标快照
#     round_<i>_<trace>/server_*.log     该轮 server 完整 stdout/stderr
#     round_<i>_<trace>/replay.log       该轮 client/回放完整输出
#     summary.md / summary.tsv           全部轮次数据总表
#   Store Stats 启用后：每轮 store_stats.log 合并两次完整采样输出；
#   store_stats_{start,end}.prom 供差分使用，store_stats_delta.tsv 在 MSTX 兜底重建前汇总。
#   短轮未到采样点时记为缺失。

set -euo pipefail

REPO="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
PORT="${PORT:-7780}"
TRACE_DIR="${TRACE_DIR:-/workspace-genet/Downloads}"
PROF_BASE="${PROF_BASE:-$HOME/ucm-prof/$PORT/bench_$(date +%Y%m%d_%H%M%S)}"
RESULTS_BASE="${RESULTS_BASE:-$HOME/ucm-bench/$(date +%Y%m%d_%H%M%S)}"
MSPROF="${MSPROF:-1}"
# msprof 的 delay 从 msprof 启动算起（不是从 run_bench 开始），必须落在回放阶段内。
# 本轮 12 个 trace 在 msprof 启动后约 11-27 分钟结束；600s delay + 200s duration
# 能覆盖每一轮回放（旧默认 2000s 会晚于 4k~256k 轮的结束时间，导致采集不到数据）。
MSPROF_DELAY="${MSPROF_DELAY:-800}"
MSPROF_DURATION="${MSPROF_DURATION:-200}"
# 两个采样点均从每轮正式回放开始计时，不含初始试跑。
STORE_STATS="${STORE_STATS:-0}"
STORE_STATS_START="${STORE_STATS_START:-60}"
STORE_STATS_END="${STORE_STATS_END:-180}"
WAIT_VIEW_SECS="${WAIT_VIEW_SECS:-900}"   # 每轮结束后等 mstx 视图生成的最长时间
WAIT_NPU_FREE_SEC="${WAIT_NPU_FREE_SEC:-18000}"  # client 健康检查总预算（TP8+msprof 冷启动较慢）
MODEL="${MODEL:-/mnt/model/DeepSeek-V4-Flash-w8a8-mtp}"  # 透传 server/client（换模型示例：MODEL=/mnt/model/XXX ./run_bench_5traces.sh）
export MODEL

# 轮次定义：短名|trace 文件名
# 命中长度变体系列（均 32k/128 请求，input 32768 tok 不变，共享前缀块递减、
# 每请求独有尾部块递增；t 短名 = 每请求独有 token 数）：
#   t512  = 63 共享 + 1 独有块（≡ 原 s63）
#   t1024 = 62 共享 + 2 独有块
#   t2048 = 60 共享 + 4 独有块
#   t4096 = 56 共享 + 8 独有块
#   t7680 = 49 共享 + 15 独有块
#   t15360 = 34 共享 + 30 独有块
# 大前缀系列（128 请求，1 个独有尾块）：
#   128k/s255 = 255 共享 + 1 独有块
#   256k/s511 = 511 共享 + 1 独有块
TRACE_LIST=(
  "4k|hot_prefix_4k_64_s7.jsonl"
  "8k|hot_prefix_8k_128_s15_burst0.jsonl"
  "16k|hot_prefix_16k_128_s31_burst0.jsonl"
  "32k|hot_prefix_32k_128_s63_burst0.jsonl"
  "64k|hot_prefix_64k_128_s127_burst0.jsonl"
  "128k|hot_prefix_128k_128_s255_burst0.jsonl"
  "256k|hot_prefix_256k_128_s511_burst0.jsonl"
  "t512|hot_prefix_32k_128_t512_burst0.jsonl"
  "t1024|hot_prefix_32k_128_t1024_burst0.jsonl"
  "t2048|hot_prefix_32k_128_t2048_burst0.jsonl"
  "t4096|hot_prefix_32k_128_t4096_burst0.jsonl"
  "t7680|hot_prefix_32k_128_t7680_burst0.jsonl"
  "t15360|hot_prefix_32k_128_t15360_burst0.jsonl"
)

# ---------------- 参数解析 ----------------
ROUNDS=""
DRY_RUN=0
STORE_STATS_CLI=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rounds) ROUNDS="$2"; shift 2 ;;
    --no-msprof) MSPROF=0; shift ;;
    --store-stats)
      if [[ $# -lt 2 || ! "$2" =~ ^(0|[1-9][0-9]{0,8}),([1-9][0-9]{0,8})$ ]]; then
        echo "Error: --store-stats requires START,END in whole seconds (0 <= START < END)" >&2
        exit 2
      fi
      STORE_STATS=1
      STORE_STATS_CLI="$2"
      shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) grep '^#' "$0" | sed 's/^# \{0,1\}//' | sed -n '1,40p'; exit 0 ;;
    *) echo "Error: unknown argument '$1' (supported: --rounds LIST | --no-msprof | --store-stats START,END | --dry-run)" >&2; exit 2 ;;
  esac
done

STORE_STATS_AT=""
if [[ "$STORE_STATS" != 0 && "$STORE_STATS" != 1 ]]; then
  echo "Error: STORE_STATS must be 0 or 1" >&2
  exit 2
fi
if [[ "$STORE_STATS" == 1 ]]; then
  if [[ -n "$STORE_STATS_CLI" ]]; then
    IFS=',' read -r STORE_STATS_START STORE_STATS_END <<< "$STORE_STATS_CLI"
  fi
  if [[ ! "$STORE_STATS_START" =~ ^(0|[1-9][0-9]{0,8})$ ||
        ! "$STORE_STATS_END" =~ ^[1-9][0-9]{0,8}$ ]] ||
     (( STORE_STATS_START >= STORE_STATS_END )); then
    echo "Error: Store Stats requires whole-second offsets (0 <= START < END, at most 9 digits each)" >&2
    exit 2
  fi
  STORE_STATS_AT="$STORE_STATS_START,$STORE_STATS_END"
fi

log()  { echo "[$(date '+%m-%d %H:%M:%S')] $*"; }
fail() { echo "[$(date '+%m-%d %H:%M:%S')] ERROR: $*" >&2; exit 1; }

port_in_use() {
  python3 - "$1" <<'PY'
import sys

port = int(sys.argv[1])
want = f":{port:04X}"
for name in ("/proc/net/tcp", "/proc/net/tcp6"):
    try:
        for line in open(name):
            flds = line.split()
            if flds and flds[0] != "sl" and flds[3] == "0A" and flds[1].endswith(want):
                sys.exit(0)
    except OSError:
        pass
sys.exit(1)
PY
}

# ---------------- 轮次选择 ----------------
selected=()
if [[ -n "$ROUNDS" ]]; then
  IFS=',' read -ra want <<< "$ROUNDS"
  for w in "${want[@]}"; do
    w="$(echo "$w" | tr -d ' ')"
    matched=""
    for idx in "${!TRACE_LIST[@]}"; do
      short="${TRACE_LIST[$idx]%%|*}"
      file="${TRACE_LIST[$idx]##*|}"
      if [[ "$w" == "$short" || "$w" == "$file" || "$w" == "$((idx + 1))" ]]; then
        selected+=("$idx"); matched=1; break
      fi
    done
    [[ -n "$matched" ]] || fail "--rounds 项 '$w' 不匹配任何 trace（可用: 4k,8k,16k,32k,64k,128k,256k,t512,t1024,t2048,t4096,t7680,t15360 或 1-13）"
  done
else
  selected=("${!TRACE_LIST[@]}")
fi

# ---------------- 预检 ----------------
[[ "$MSPROF" == 0 || "$MSPROF" == 1 ]] || fail "MSPROF 必须为 0 或 1"
if [[ "$MSPROF" == 1 ]]; then
  PROF_LABEL="msprof delay=${MSPROF_DELAY}s duration=${MSPROF_DURATION}s"
else
  PROF_LABEL="msprof 关闭"
fi
[[ -d "$TRACE_DIR" ]] || fail "trace 目录不存在: $TRACE_DIR"
for idx in "${selected[@]}"; do
  f="$TRACE_DIR/${TRACE_LIST[$idx]##*|}"
  [[ -f "$f" ]] || fail "trace 不存在: $f"
done
if [[ "$DRY_RUN" != 1 ]]; then
  if [[ "$MSPROF" == 1 ]]; then
    command -v msprof >/dev/null 2>&1 || fail "msprof 不在 PATH（CANN toolkit）"
  fi
  if port_in_use "$PORT"; then
    fail "端口 $PORT 已被占用；请先停止旧 server 或换 PORT"
  fi
  # 换模型预检：路径与 config.json 提前验证（server 脚本第 4 步才检查，此时 6 轮
  # 启动开销已白花；trace 长度上限由 client 按服务端 max_model_len 自校验）
  [[ -f "$MODEL/config.json" ]] || fail "模型不存在或 NFS 未挂载: $MODEL（config.json 缺失）"
  if [[ "$MSPROF" == 1 ]]; then
    mkdir -p "$PROF_BASE"
  fi
  mkdir -p "$RESULTS_BASE"
fi

log "运行计划：${#selected[@]} 轮（model=$(basename "${MODEL%/}") | $PROF_LABEL）"
if [[ -n "$STORE_STATS_AT" ]]; then
  log "  UCM Store Stats: 每轮正式回放开始后 ${STORE_STATS_AT/,/s 和 }s"
fi
for idx in "${selected[@]}"; do
  short="${TRACE_LIST[$idx]%%|*}"
  log "  轮 $((idx + 1)): $short  (${TRACE_LIST[$idx]##*|})"
done
[[ "$DRY_RUN" == 1 ]] && { log "dry-run 结束，不执行"; exit 0; }

# ---------------- 每轮执行 ----------------
wait_mstx_view() {  # $1: msprof 输出目录；超时仅告警不失败（视图可后补 --build）
  local prof="$1" view="${1}_mstx_view" watch_log="${1}.mstx_view.log" waited=0
  if [[ -d "$view" ]] && compgen -G "$view/PROF_*/msprof_*.db" >/dev/null; then
    log "    mstx 视图已就绪: $view"
    return 0
  fi
  log "    等待 mstx 视图生成（最长 ${WAIT_VIEW_SECS}s）: $view"
  while (( waited < WAIT_VIEW_SECS )); do
    if [[ -d "$view" ]] && compgen -G "$view/PROF_*/msprof_*.db" >/dev/null; then
      log "    mstx 视图已生成（等待 ${waited}s）: $view"
      return 0
    fi
    # 监视进程已退出或明确报错时不要白等满 WAIT_VIEW_SECS。
    if [[ -f "$watch_log" ]] && grep -q "ERROR:" "$watch_log"; then
      log "    WARN: 监视进程报错，提前结束等待: $(tail -1 "$watch_log")"
      log "    可稍后手动: scripts/build_mstx_view.sh --build --msprof-dir $prof"
      return 1
    fi
    if [[ -f "$watch_log" ]] && \
       ! pgrep -f "build_mstx_view.sh --watch --msprof-dir ${prof}" >/dev/null 2>&1; then
      log "    WARN: 监视进程已退出且视图未生成（日志 $watch_log）"
      log "    可稍后手动: scripts/build_mstx_view.sh --build --msprof-dir $prof"
      return 1
    fi
    sleep 10; waited=$((waited + 10))
  done
  log "    WARN: 视图 ${WAIT_VIEW_SECS}s 内未生成（监视日志 ${watch_log}；"
  log "    可稍后手动: scripts/build_mstx_view.sh --build --msprof-dir $prof）"
  return 1
}

write_store_stats_log() {
  local dir="$1" label offset snapshot
  for label in start end; do
    if [[ "$label" == start ]]; then
      offset="$STORE_STATS_START"
    else
      offset="$STORE_STATS_END"
    fi
    printf '=== Store Stats %s (scheduled +%ss from replay start) ===\n' "$label" "$offset" || return 1
    snapshot="$dir/store_stats_${label}.prom"
    if [[ -f "$snapshot" ]]; then
      cat -- "$snapshot" || return 1
    else
      printf 'Snapshot missing; see replay.log for details.\n' || return 1
    fi
    printf '\n' || return 1
  done
}

declare -a ROUND_DIRS=()
overall_rc=0

for idx in "${selected[@]}"; do
  short="${TRACE_LIST[$idx]%%|*}"
  trace="${TRACE_LIST[$idx]##*|}"
  round="round_$((idx + 1))_$short"
  prof_dir="$PROF_BASE/$round"
  res_dir="$RESULTS_BASE/$round"
  mkdir -p "$res_dir"

  log "=================================================================="
  log "==> 轮 $((idx + 1))/${#selected[@]}: $short（$trace）"
  server_args=()
  if [[ "$MSPROF" == 1 ]]; then
    server_args=(--msprof --msprof-dir "$prof_dir" --msprof-delay "$MSPROF_DELAY"
      --msprof-duration "$MSPROF_DURATION")
    log "    msprof: $prof_dir | 结果: $res_dir"
  else
    log "    结果: $res_dir"
  fi

  # 1) 启动 server（后台；参数每轮完全一致）
  if port_in_use "$PORT"; then
    fail "端口 $PORT 被占用，无法启动本轮 server"
  fi
  SERVER_OUT="$res_dir/server_start.log"
  log "    启动 server（$PROF_LABEL，日志 $SERVER_OUT）..."
  (
    cd "$REPO"
    MSPROF="$MSPROF" ./server_test_pod.sh "${server_args[@]}"
  ) > "$SERVER_OUT" 2>&1 &
  SERVER_PID=$!

  # 2) client 回放该 trace（内部含健康检查等待；结束自动停 server）
  #    WAIT_NPU_FREE_SEC 放宽：TP8 + msprof 冷启动较慢，默认 900s 余量太小
  REPLAY_OUT="$res_dir/replay.log"
  if [[ -n "$STORE_STATS_AT" ]]; then
    rm -f -- "$res_dir/store_stats_start.prom" "$res_dir/store_stats_end.prom" "$res_dir/store_stats.log"
  fi
  log "    回放 trace（client_test_pod.sh --replay-only --stop-server，日志 $REPLAY_OUT）..."
  REPLAY_RC=0
  ( cd "$REPO" && TRACE_FILE="$TRACE_DIR/$trace" PORT="$PORT" \
      WAIT_NPU_FREE_SEC="${WAIT_NPU_FREE_SEC:-3600}" \
      BENCH_STORE_STATS_AT="$STORE_STATS_AT" BENCH_STORE_STATS_DIR="$(cd "$res_dir" && pwd)" \
      ./client_test_pod.sh --replay-only --stop-server ) \
      > "$REPLAY_OUT" 2>&1 || REPLAY_RC=$?

  if [[ -n "$STORE_STATS_AT" ]]; then
    if write_store_stats_log "$res_dir" > "$res_dir/store_stats.log"; then
      log "    Store Stats 快照: $res_dir/store_stats.log"
    else
      log "    WARN: 写入 Store Stats 快照日志失败: $res_dir/store_stats.log"
      overall_rc=1
    fi
  fi

  if (( REPLAY_RC != 0 )); then
    log "    WARN: client 回放退出码 $REPLAY_RC（详见 $REPLAY_OUT）；继续本轮收尾"
    overall_rc=1
  fi
  if ! grep -q "Serving Benchmark Result" "$REPLAY_OUT" 2>/dev/null; then
    log "    WARN: 本轮未产出 Benchmark Result（server 启动失败或回放中断），该轮数据判废"
    overall_rc=1
  fi

  # 3) 指标快照：metrics.xlsx 是单 sheet 覆盖写，必须每轮立刻拷走
  if [[ -s "$REPO/benchmarks/metrics.xlsx" ]]; then
    cp -f "$REPO/benchmarks/metrics.xlsx" "$res_dir/metrics.xlsx"
    log "    指标快照: $res_dir/metrics.xlsx"
  else
    log "    WARN: benchmarks/metrics.xlsx 不存在，无指标快照"
  fi
  # server 完整运行日志（server_test_pod.sh 自己 tee 的那份，含 UCM hit 行）
  SERVER_TEE_LOG="$(grep -o "$HOME/ucm-logs/$PORT/server_[0-9]*_[0-9]*\.log" "$SERVER_OUT" | tail -1 || true)"
  [[ -n "$SERVER_TEE_LOG" && -f "$SERVER_TEE_LOG" ]] && cp -f "$SERVER_TEE_LOG" "$res_dir/" || true

  # 4) 等 mstx 视图（采集窗口 delay+duration 结束后由监视进程自动生成）
  if [[ "$MSPROF" == 1 ]]; then
    wait_mstx_view "$prof_dir" || overall_rc=1
  fi

  # 5) 记录轮目录供汇总
  ROUND_DIRS+=("$res_dir")
  log "==> 轮 $((idx + 1)) 完成（结果 $res_dir）"
done

# ---------------- 汇总 ----------------
log "=================================================================="
log "==> 汇总 -> $RESULTS_BASE/summary.{md,tsv}"
SUMMARY_RC=0
python3 - "$RESULTS_BASE" "$PROF_LABEL" "${ROUND_DIRS[@]}" <<'PY' || SUMMARY_RC=$?
import os
import sys

import openpyxl

results_base = sys.argv[1]
prof_label = sys.argv[2]
round_dirs = sys.argv[3:]
cols = ["mean_ttft_ms", "p99_ttft_ms", "mean_tpot_ms", "p99_tpot_ms",
        "mean_itl_ms", "p99_itl_ms", "mean_e2el_ms", "p99_e2el_ms",
        "total_input_tokens", "total_output_tokens", "completed requests",
        "request_throughput", "output_throughput", "total_token_throughput"]

rows = []
for rd in round_dirs:
    xlsx = os.path.join(rd, "metrics.xlsx")
    if not os.path.isfile(xlsx):
        rows.append({"round": os.path.basename(rd), "ERROR": "no metrics.xlsx"})
        continue
    wb = openpyxl.load_workbook(xlsx)
    ws = wb["Metrics"]
    it = ws.iter_rows(values_only=True)
    header = list(next(it))
    last = None
    for r in it:
        if any(c is not None for c in r):
            last = r
    if last is None:
        rows.append({"round": os.path.basename(rd), "ERROR": "empty Metrics sheet"})
        continue
    row = {"round": os.path.basename(rd)}
    for c, v in zip(header, last):
        if c in cols:
            row[c] = v
    row["time"] = last[header.index("time")] if "time" in header else None
    rows.append(row)

md = [f"# 压测汇总（server 参数一致：{prof_label}）", ""]
md.append("| 轮次 | TTFT mean (ms) | TTFT p99 (ms) | TPOT mean (ms) | TPOT p99 (ms) | "
          "E2EL mean (s) | 请求吞吐 (req/s) | 输出吞吐 (tok/s) | 输入 tok |")
md.append("|---|---|---|---|---|---|---|---|---|")
tsv_cols = ["round", "mean_ttft_ms", "p99_ttft_ms", "mean_tpot_ms", "p99_tpot_ms",
            "mean_e2el_ms", "request_throughput", "output_throughput",
            "total_input_tokens", "total_output_tokens"]
tsv = ["\t".join(tsv_cols)]
for row in rows:
    def g(k, fmt=None):
        v = row.get(k)
        if v is None:
            return "n/a"
        return fmt(v) if fmt else v
    md.append("| {} | {} | {} | {} | {} | {} | {} | {} | {} |".format(
        g("round"), g("mean_ttft_ms", lambda v: f"{v:.1f}"),
        g("p99_ttft_ms", lambda v: f"{v:.1f}"),
        g("mean_tpot_ms", lambda v: f"{v:.1f}"), g("p99_tpot_ms", lambda v: f"{v:.1f}"),
        g("mean_e2el_ms", lambda v: f"{v / 1000:.1f}"),
        g("request_throughput", lambda v: f"{v:.4f}"),
        g("output_throughput", lambda v: f"{v:.2f}"),
        g("total_input_tokens"), g("total_output_tokens")))
    tsv.append("\t".join(str(row.get(k, "n/a")) for k in tsv_cols))

md.append("")
md.append("明细列（ITL/吞吐/完成数等）见 summary.tsv；每轮完整指标在 round_*/metrics.xlsx。")
with open(os.path.join(results_base, "summary.md"), "w") as f:
    f.write("\n".join(md) + "\n")
with open(os.path.join(results_base, "summary.tsv"), "w") as f:
    f.write("\n".join(tsv) + "\n")
print("\n".join(md[2:]))
PY
if (( SUMMARY_RC != 0 )); then
  log "WARN: 汇总生成失败（openpyxl 缺失或 metrics 快照缺失）；逐轮快照仍在 $RESULTS_BASE"
  overall_rc=1
fi

if [[ -n "$STORE_STATS_AT" ]]; then
  log "==> UCM Store Stats 差值（后减前） -> $RESULTS_BASE/store_stats_delta.tsv"
  if ! python3 "$REPO/scripts/ucm_store_stats_delta.py" "$RESULTS_BASE/store_stats_delta.tsv" "${ROUND_DIRS[@]}"; then
    log "WARN: UCM Store Stats 汇总生成失败；继续 MSTX 收尾"
  fi
fi

# ---------------- mstx 视图兜底重建 ----------------
# msprof 的 --watch 有时在 WAIT_VIEW_SECS 内没拼完视图（或 export 失败），
# 这里在全部轮次结束后对缺失/不完整的轮次再跑一次 --build（脚本幂等；
# 已完整的轮次直接跳过）。设 MSTX_RETRY=0 可跳过本步骤。
if [[ "$MSPROF" == 0 ]]; then
  log "msprof 已关闭，跳过 MSTX 视图兜底重建"
elif [[ "${MSTX_RETRY:-1}" == "1" ]]; then
  log "=================================================================="
  log "==> mstx 视图兜底重建（仅处理缺失/不完整的轮次）"
  for idx in "${selected[@]}"; do
    short="${TRACE_LIST[$idx]%%|*}"
    prof_dir="$PROF_BASE/round_$((idx + 1))_$short"
    view="${prof_dir}_mstx_view"
    src_n=$(compgen -G "$prof_dir/PROF_*" | wc -l | tr -d ' ' || true)
    db_n=$(compgen -G "$view/PROF_*/msprof_*.db" | wc -l | tr -d ' ' || true)
    if (( src_n > 0 && db_n >= src_n )); then
      log "    $short: 视图完整（$db_n/$src_n ranks），跳过"
      continue
    fi
    log "    $short: 视图缺失/不完整（${db_n}/${src_n} ranks），重跑 build_mstx_view.sh --build"
    if ( cd "$REPO" && ./scripts/build_mstx_view.sh --build --msprof-dir "$prof_dir" ); then
      log "    $short: 视图重建完成 -> $view"
    else
      log "    WARN: $short 视图重建失败；可稍后手动: scripts/build_mstx_view.sh --build --msprof-dir $prof_dir"
      overall_rc=1
    fi
  done
else
  log "MSTX_RETRY=0 → 跳过 mstx 视图兜底重建"
fi

log "=================================================================="
log "全部轮次执行完毕。结果根目录: $RESULTS_BASE"
if [[ "$MSPROF" == 1 ]]; then
  log "msprof 目录:  $PROF_BASE/<round>（各轮 *_mstx_view 可直接用 Insight 导入）"
fi
(( overall_rc == 0 )) || log "注意：部分轮次有 WARN/失败，见上方日志"
exit $overall_rc
