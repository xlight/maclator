#!/bin/bash
# 本机跑 GPU 桥实验（design D1 / tasks 7.2）。
#
#   gpu-exp.sh "ENV=1 ENV2=1" [bench-seconds]
#
# 参数与输出语义不变；只把远程驱动换成本机执行。
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
LOG="${TMPDIR:-/tmp}/gpu.log"

pkill -f '[m]aclator.*Chromium' 2>/dev/null
sleep 2
rm -f "$LOG"
env MCL_STATS=1 $1 nohup "$HOME/bin/${CG:-chromium-gpu}" \
  --disable-backgrounding-occluded-windows \
  --disable-renderer-backgrounding \
  --disable-background-timer-throttling \
  about:blank >"$LOG" 2>&1 &
sleep 42
echo up
python3 "$HERE/gpubench.py" "${2:-30}"
grep -c 'GPU process exited' "$LOG"
grep 'mclbridge]' "$LOG" | sort | uniq -c | head -5
grep 'mclguest' "$LOG" | tail -2 | cut -c1-260
