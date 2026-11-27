"""Fail closed if selected NPUs are busy or their HBM usage cannot be parsed."""

import argparse
import re
import sys


def _parse_strict(text):
    """原逻辑：依赖 Bus-Id 为 PCIe BDF 的表格格式。"""
    usage = {}
    npu = None
    for line in text.splitlines():
        fields = [field.strip() for field in line.split("|")[1:-1]]
        if len(fields) < 3:
            continue
        if "Process id" in line:
            break
        if re.fullmatch(r"\d+\s+\S+", fields[0]):
            npu = int(fields[0].split()[0])
        elif (npu is not None and re.fullmatch(r"\d+", fields[0])
              and re.fullmatch(r"[0-9a-fA-F]+:[0-9a-fA-F]+:[0-9a-fA-F]+\.[0-9a-fA-F]+", fields[1])):
            pairs = re.findall(r"(\d+)\s*/\s*(\d+)", fields[-1])
            if not pairs:
                continue
            used, total = map(int, pairs[-1])
            if total <= 0 or used > total:
                raise ValueError(f"invalid HBM usage for NPU {npu}: {used}/{total}")
            usage[npu] = max(usage.get(npu, 0), used)
    return usage


def _parse_relaxed(text):
    """宽松逻辑：不依赖 Bus-Id（UB/URMA 互联时 Bus-Id 为 NA）；
    设备首行取 NPU 编号，本设备块内所有 'x / y' 数对里取 total 最大的当 HBM。"""
    usage = {}
    npu = None
    pairs = []

    def flush():
        nonlocal npu, pairs
        if npu is not None and pairs:
            used, total = max(pairs, key=lambda p: p[1])
            if total > 0 and used <= total:
                usage[npu] = max(usage.get(npu, 0), used)
        pairs = []

    for line in text.splitlines():
        if "Process id" in line:
            break
        if "|" not in line:
            continue
        fields = [field.strip() for field in line.split("|")[1:-1]]
        if len(fields) < 2:
            continue
        match = re.match(r"^(\d+)(?:\s|$)", fields[0])
        if match:
            flush()
            npu = int(match.group(1))
        elif npu is None:
            continue
        pairs.extend((int(a), int(b)) for a, b in re.findall(r"(\d+)\s*/\s*(\d+)", line))
    flush()
    return usage


def parse_hbm(text):
    # 先走原严格规则，保证老环境 / BDF 表格行为不变
    try:
        usage = _parse_strict(text)
    except ValueError:
        usage = {}
    if usage:
        return usage
    # 严格规则一张卡都没解析到 → 兼容 NA 表格的宽松规则
    usage = _parse_relaxed(text)
    if usage:
        print(f"WARN: 严格解析失败，已用宽松规则解析到 NPU {sorted(usage)}",
              file=sys.stderr)
    return usage



def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--devices", required=True)
    parser.add_argument("--threshold-mb", type=int, default=8000)
    args = parser.parse_args()
    try:
        devices = [int(device.strip()) for device in args.devices.split(",")]
        if not devices or any(device < 0 for device in devices):
            raise ValueError("invalid device IDs")
        usage = parse_hbm(sys.stdin.read())
        missing = sorted(set(devices) - usage.keys())
        if missing:
            raise ValueError(f"no valid HBM usage for selected NPUs: {missing}")
    except ValueError as error:
        print(f"ERROR: NPU HBM check failed: {error}", file=sys.stderr)
        return 1
    busy = False
    for device in devices:
        blocked = usage[device] > args.threshold_mb
        print(f"    NPU {device}: HBM {usage[device]} MB"
              f" (threshold {args.threshold_mb} MB): {'BUSY' if blocked else 'OK'}")
        busy |= blocked
    return int(busy)


if __name__ == "__main__":
    sys.exit(main())
