#!/bin/bash
# 本机 A/B 两个 maclator 构建的 canvas+JS 基准（design D1 / tasks 7.3）。
#
#   jsbench.sh <binary suffix in ~/bin/maclator.<suffix>>
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
LOG="${TMPDIR:-/tmp}/gpu.log"

pkill -f '[m]aclator.*Chromium' 2>/dev/null
sleep 2
cp "$HOME/bin/maclator.$1" "$HOME/bin/maclator"
rm -f "$LOG"
nohup "$HOME/bin/chromium-gpu" \
  --disable-backgrounding-occluded-windows \
  --disable-renderer-backgrounding \
  --disable-background-timer-throttling \
  about:blank >"$LOG" 2>&1 &
sleep 40
echo "started $1"
python3 "$HERE/gpubench.py" 15 200 js
