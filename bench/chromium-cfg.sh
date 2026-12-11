#!/bin/bash
# 本机跑 Chromium 配置实验（design D1 / tasks 7.1）。
#
#   chromium-cfg.sh <label> <script> "<extra chromium flags>"
#
# 原来靠远程目标变量 + 文件拷贝 + 远程执行，从另一台开发机驱动测试机；
# 现在直接在本机跑，参数与输出格式不变（只少了远程那一层）。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
LOG="${TMPDIR:-/tmp}/gpu.log"

pkill -f '[m]aclator.*Chromium' 2>/dev/null
sleep 2
rm -f "$LOG"
t0=$(date +%s)
nohup "$HOME/bin/$2" \
  --disable-backgrounding-occluded-windows \
  --disable-renderer-backgrounding \
  --disable-background-timer-throttling \
  $3 about:blank >"$LOG" 2>&1 &
for k in $(seq 1 120); do
  curl -s -m 1 http://127.0.0.1:9333/json/version >/dev/null && break
  sleep 1
done
echo "$1: devtools up in $(( $(date +%s) - t0 ))s"
python3 "$HERE/cfgbench.py"
grep -c 'GPU process exited' "$LOG"
