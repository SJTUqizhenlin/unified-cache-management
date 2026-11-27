#!/usr/bin/env bash
# build_mstx_view.sh — 从 msprof app 模式采集目录拼装 MindStudio Insight 可导入的
# mstx 视图目录（每 TP rank 一条 mstx 泳道）。
#
# 背景（2026-11-16 实测，见 experience_diagnostics_msprof-db-query.md）：
#   * msprof 采集结束后的 export 按 PROF 目录串行解析设备数据（TstrackParser
#     单目录 ~99 分钟，8 rank ≈ 13 小时），而 mstx 时间线只需要 host 侧数据
#     （host/ 在采集结束时就已完整拷出）。
#   * host-only 导出配方：把 <run>/PROF_*/host/ 拷到视图目录（保持 PROF 目录名，
#     排除已导出的 sqlite/），`msprof.py export db -dir=<视图目录>` 每目录约 5-7 秒，
#     在每个 PROF 目录根部产出 msprof_<时间戳>.db（含全量 MSTX_EVENTS）。
#   * host-only db 的 RANK_DEVICE_MAP/NPU_INFO 设备号是 -1，Insight 会把无效设备
#     的泳道静默丢弃；需从源 PROF 目录的 device_N 目录名取真实设备号 patch 进 db。
#   * Insight 只读 PROF 根级 msprof_*.db，不读 host/ 子目录。
#
# 两种用法：
#   1) 立即构建：build_mstx_view.sh --build --msprof-dir <MSPROF_OUTPUT> [--view-dir DIR]
#      （--view-dir 缺省为 <MSPROF_OUTPUT>_mstx_view，与 run 目录同级）
#   2) 监视模式：build_mstx_view.sh --watch --msprof-dir <MSPROF_OUTPUT>
#        [--tp N] [--wait-timeout SEC] [--kill-msprof]
#      等到所有 PROF 目录出现 host/end_info（采集结束标志）且目录数稳定后自动构建；
#      --kill-msprof 在视图构建成功后杀掉对应 msprof 进程树（msprof ELF 及其
#      export 子进程），省掉后续 rank 每目录 ~99 分钟的设备解析。
#      server_test_pod.sh --msprof 在 MSPROF_MSTX_ONLY=1 时自动以监视模式拉起本脚本。
#
# 注意：
#   * 若某 PROF 目录已完成完整 export（根部已有 msprof_*.db，RANK_DEVICE_MAP 已含
#     真实设备号），本脚本直接拷贝该 db 并按源目录 device_N 修正设备号，不再重导。
#   * 视图目录已存在时直接复用（幂等）；--force 可删除重建。

set -euo pipefail

MSPROF_DIR=""
VIEW_DIR=""
MODE="build"
TP=""
WAIT_TIMEOUT=3600
STABLE_SECS=20
KILL_MSPROF=0
FORCE=0
MSPROF_EXPORT_PY="/usr/local/Ascend/cann-9.1.0/tools/profiler/profiler_tool/analysis/msprof/msprof.py"

usage() {
  echo "Usage: $0 --build|--watch --msprof-dir DIR [--view-dir DIR] [--tp N]
          [--wait-timeout SEC] [--kill-msprof] [--force]" >&2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --build) MODE="build"; shift ;;
    --watch) MODE="watch"; shift ;;
    --msprof-dir)
      [[ $# -lt 2 ]] && { echo "ERROR: --msprof-dir requires a directory." >&2; usage; exit 2; }
      MSPROF_DIR="$2"; shift 2 ;;
    --view-dir)
      [[ $# -lt 2 ]] && { echo "ERROR: --view-dir requires a directory." >&2; usage; exit 2; }
      VIEW_DIR="$2"; shift 2 ;;
    --tp)
      [[ $# -lt 2 ]] && { echo "ERROR: --tp requires a number." >&2; usage; exit 2; }
      TP="$2"; shift 2 ;;
    --wait-timeout)
      [[ $# -lt 2 ]] && { echo "ERROR: --wait-timeout requires seconds." >&2; usage; exit 2; }
      WAIT_TIMEOUT="$2"; shift 2 ;;
    --stable-secs)
      [[ $# -lt 2 ]] && { echo "ERROR: --stable-secs requires seconds." >&2; usage; exit 2; }
      STABLE_SECS="$2"; shift 2 ;;
    --kill-msprof) KILL_MSPROF=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown argument '$1'." >&2; usage; exit 2 ;;
  esac
done

if [[ -z "$MSPROF_DIR" ]]; then
  echo "ERROR: --msprof-dir is required." >&2; usage; exit 2
fi
# watch 模式下 msprof 输出目录要等 server 启动后才会创建，不能在这里提前退出；
# 由 wait_dir_appear() 负责等待。build 模式则要求目录已存在。
if [[ "$MODE" == "build" && ! -d "$MSPROF_DIR" ]]; then
  echo "ERROR: msprof dir not found: $MSPROF_DIR" >&2
  exit 1
fi
if [[ ! -f "$MSPROF_EXPORT_PY" ]]; then
  # Fallback: derive from ASCEND_TOOLKIT_HOME (set by CANN env files).
  if [[ -n "${ASCEND_TOOLKIT_HOME:-}" ]]; then
    MSPROF_EXPORT_PY="$ASCEND_TOOLKIT_HOME/tools/profiler/profiler_tool/analysis/msprof/msprof.py"
  fi
fi
if [[ ! -f "$MSPROF_EXPORT_PY" ]]; then
  echo "ERROR: msprof.py export tool not found ($MSPROF_EXPORT_PY)." >&2
  exit 1
fi

# 视图目录默认与 run 目录同级：.../msprof_20261116_163905 -> .../msprof_20261116_163905_mstx_view
if [[ -z "$VIEW_DIR" ]]; then
  VIEW_DIR="${MSPROF_DIR%/}_mstx_view"
fi

log() { echo "[$(date '+%m-%d %H:%M:%S')] [mstx-view] $*"; }

# ---------- 监视模式：等采集结束（每个 PROF 目录的 host/end_info 出现） ----------
# 目录可能尚不存在：watcher 由 server_test_pod.sh 在 exec msprof 前拉起，而 msprof
# 的 PROF 目录要 NPU 空闲 + 模型加载完（TP8 实测 ~880s）才创建，先等目录出现。
wait_dir_appear() {
  local waited=0
  while [[ ! -d "$MSPROF_DIR" ]]; do
    if (( waited >= WAIT_TIMEOUT )); then
      log "WARN: ${WAIT_TIMEOUT}s 内 msprof 目录仍未出现: $MSPROF_DIR，放弃"
      return 1
    fi
    sleep 5
    waited=$((waited + 5))
    if (( waited % 120 == 0 )); then
      log "msprof 目录未创建，已等待 ${waited}s（server 仍在启动/NPU 空闲等待中）..."
    fi
  done
  log "msprof 目录已出现（等待 ${waited}s）: $MSPROF_DIR"
}

wait_collection_end() {
  local waited=0 stable=0
  local prev_count=-1
  while :; do
    local dirs=0 ended=0
    for d in "$MSPROF_DIR"/PROF_*/; do
      [[ -d "$d" ]] || continue
      dirs=$((dirs + 1))
      [[ -f "$d/host/end_info" ]] && ended=$((ended + 1))
    done
    if (( dirs > 0 && dirs == ended )); then
      if (( dirs == prev_count )); then
        stable=$((stable + 2))
      else
        stable=0
      fi
      if (( stable >= STABLE_SECS )); then
        log "采集结束确认：$dirs/$dirs 个 PROF 目录已有 host/end_info（稳定 ${STABLE_SECS}s）"
        return 0
      fi
    fi
    if (( TP > 0 && dirs >= TP )); then
      prev_count=$dirs
    else
      prev_count=$dirs
    fi
    prev_count=$dirs
    if (( waited >= WAIT_TIMEOUT )); then
      if (( dirs > 0 && ended > 0 )); then
        log "WARN: 等待超时（${WAIT_TIMEOUT}s），以已有 $ended/$dirs 个完成目录继续构建"
        return 0
      fi
      log "WARN: 等待超时（${WAIT_TIMEOUT}s）且无任何完成的 PROF 目录，放弃"
      return 1
    fi
    sleep 2
    waited=$((waited + 2))
  done
}

# ---------- 构建视图 ----------
build_view() {
  if [[ -d "$VIEW_DIR" && "$FORCE" == "1" ]]; then
    log "--force: 删除旧视图目录 $VIEW_DIR"
    rm -rf "${VIEW_DIR:?}/"PROF_*/
  fi
  mkdir -p "$VIEW_DIR"
  local total=0 ok=0 skipped=0 failed=0
  local prof_dirs=("$MSPROF_DIR"/PROF_*/)
  total=${#prof_dirs[@]}
  log "开始构建 mstx 视图: $VIEW_DIR（$total 个 PROF 目录）"

  # 导出目标按"是否已有 root db"分两类：已导出的直接拷 db；未导出的 host-only 导出。
  # host-only 的目录先放进独立 staging（<视图>/.staging/PROF_*）再一次性 export：
  # 直接混在视图目录里 export 会因"复用目录没有 host/data"而报 PROF dir 校验错误。
  local staging="$VIEW_DIR/.staging"
  rm -rf "$staging"
  local need_export=()
  local p name dst dev
  for p in "${prof_dirs[@]}"; do
    p="${p%/}"
    name="$(basename "$p")"
    dst="$VIEW_DIR/$name"
    mkdir -p "$dst"
    # 真实设备号：从源 PROF 目录的 device_N 目录名取（每个 rank 目录恰有一个）。
    dev="$(ls -d "$p"/device_* 2>/dev/null | head -1 | sed -n 's/.*device_\([0-9][0-9]*\).*/\1/p')"
    if compgen -G "$p/msprof_*.db" >/dev/null; then
      # 完整 export 已覆盖该目录：直接拷根级 db（含全量数据），按 device_N 修正设备号
      # （完整导出的 db 设备号本来就对，这里幂等再 patch 一次也无害）。
      cp -n "$p"/msprof_*.db "$dst/" 2>/dev/null || true
      patch_device_id "$dst" "$dev" "$name" && ok=$((ok + 1)) || failed=$((failed + 1))
      log "  $name: 复用已导出的根级 db（device=$dev）"
    else
      # host-only 导出：拷 host/（排除 sqlite/，由 export 重新生成）+ mindstudio_profiler_log
      local sdst="$staging/$name"
      mkdir -p "$sdst/host" "$sdst/mindstudio_profiler_log"
      cp -r "$p/host/." "$sdst/host/" 2>/dev/null || true
      rm -rf "$sdst/host/sqlite"
      cp -r "$p/mindstudio_profiler_log/." "$sdst/mindstudio_profiler_log/" 2>/dev/null || true
      need_export+=("$name|$dev")
    fi
  done

  # 一次 export 调用处理 staging 下所有 host-only 的 PROF 目录（串行，每个 5-7 秒）
  if (( ${#need_export[@]} > 0 )); then
    log "host-only 导出 ${#need_export[@]} 个目录（每个约 5-7 秒）..."
    if timeout 600 python3 "$MSPROF_EXPORT_PY" export db -dir="$staging" \
        > "$VIEW_DIR/export.log" 2>&1; then
      :
    else
      log "WARN: export 退出码非 0（详见 $VIEW_DIR/export.log）；若根级 db 已产出则继续"
    fi
    local entry
    for entry in "${need_export[@]}"; do
      name="${entry%%|*}"
      dev="${entry##*|}"
      dst="$VIEW_DIR/$name"
      if compgen -G "$staging/$name/msprof_*.db" >/dev/null; then
        mv "$staging"/"$name"/msprof_*.db "$dst/" 2>/dev/null || true
        patch_device_id "$dst" "$dev" "$name" && ok=$((ok + 1)) || failed=$((failed + 1))
      else
        log "ERROR: $name 导出后无根级 msprof_*.db（详见 $VIEW_DIR/export.log）" >&2
        failed=$((failed + 1))
      fi
    done
    rm -rf "$staging"
    skipped=$((total - ok - failed))
  else
    skipped=0
  fi

  log "视图构建完成: ok=$ok failed=$failed reuse=$skipped 总计=$total -> $VIEW_DIR"
  (( failed == 0 )) || return 1
  (( ok > 0 )) || { log "ERROR: 没有产出任何视图 db"; return 1; }
  return 0
}

patch_device_id() {
  local dst="$1" dev="$2" name="$3"
  python3 - "$dst" "$dev" <<'PY'
import glob
import sqlite3
import sys

dst, dev = sys.argv[1], sys.argv[2]
dbs = sorted(glob.glob(f"{dst}/msprof_*.db"))
if not dbs:
    sys.exit(1)
con = sqlite3.connect(dbs[0])
try:
    con.execute("update RANK_DEVICE_MAP set deviceId=?", (int(dev),))
    con.execute('update NPU_INFO set id=?, name="Ascend910B"', (int(dev),))
    con.commit()
    check = con.execute("pragma integrity_check").fetchone()[0]
finally:
    con.close()
if check != "ok":
    print(f"ERROR: integrity_check failed for {dbs[0]}", file=sys.stderr)
    sys.exit(1)
PY
  [[ $? == 0 ]] || { log "ERROR: patch device id 失败: $name (device=$dev)"; return 1; }
}

# ---------- 杀 msprof 进程树（msprof ELF + 其 export 子进程） ----------
kill_msprof_tree() {
  local out="$MSPROF_DIR"
  # export 子进程：cmdline 含 "msprof.py export db -dir=<MSPROF_DIR>/PROF_*"
  pkill -f "msprof.py export db -dir=$out/PROF_" 2>/dev/null || true
  # msprof 主进程：comm=msprof 且 --output=<MSPROF_DIR>（避免误杀同机其它采集）
  local pid
  for pid in $(pgrep -x msprof 2>/dev/null); do
    if tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q -- "--output=$out"; then
      log "终止 msprof 主进程 $pid（后续 rank 的设备解析已不需要）"
      kill "$pid" 2>/dev/null || true
    fi
  done
  sleep 2
  # 兜底：仍存活的 export 子进程再补一刀（SIGKILL），避免占着 CPU/磁盘
  pkill -9 -f "msprof.py export db -dir=$out/PROF_" 2>/dev/null || true
  for pid in $(pgrep -x msprof 2>/dev/null); do
    if tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q -- "--output=$out"; then
      kill -9 "$pid" 2>/dev/null || true
    fi
  done
  log "msprof 进程树清理完成"
}

case "$MODE" in
  watch)
    log "监视模式启动: run=$MSPROF_DIR view=$VIEW_DIR tp=${TP:-auto} timeout=${WAIT_TIMEOUT}s kill=$KILL_MSPROF"
    if wait_dir_appear && wait_collection_end; then
      if build_view; then
        (( KILL_MSPROF == 1 )) && kill_msprof_tree
        log "全部完成。用 MindStudio Insight 导入: $VIEW_DIR"
        exit 0
      fi
      log "ERROR: 视图构建失败（保留 msprof 进程继续完整导出，可稍后手工重跑 --build）" >&2
      exit 1
    fi
    exit 1
    ;;
  build)
    build_view
    ;;
esac
