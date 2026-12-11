#!/bin/bash
# 本机跑 VS Code 的启动 + 按键延迟基准（design D1 / tasks 7.4）。
#
#   vscode-run.sh [VSCODE_DIR]
#
# 默认目录与原来一致（~/vscode-arm64）。会优雅关闭浏览器，从而让 AOT 配置落盘。
# 参数与输出语义不变；只把远程驱动换成本机执行。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
VSC=${1:-$HOME/vscode-arm64}
LOG="${TMPDIR:-/tmp}/vscode.log"

[ -d "$VSC" ] || { echo "error: no such directory: $VSC" >&2; exit 1; }

pkill -f '[m]aclator.*Code' 2>/dev/null
pkill -f '[m]aclator.*Chromium' 2>/dev/null
sleep 3
cd "$VSC" || exit 1
nohup "$HOME/bin/maclator" "./Visual Studio Code.app/Contents/MacOS/Code" \
  --no-sandbox --disable-gpu --js-flags=--jitless \
  --user-data-dir="$HOME/vscode-data" --disable-workspace-trust \
  --remote-debugging-port=9222 >"$LOG" 2>&1 &
sleep 2
echo launched
perl -e 'alarm 560; exec @ARGV' python3 "$HERE/typebench.py" 9222 "$(date +%s)" 2>&1 | tail -12

# 优雅关闭：让 AOT profile 落盘，然后等进程真的退出
cp "$HERE/closebrowser.py" "${TMPDIR:-/tmp}/closebrowser9222.py" 2>/dev/null
sed -i '' 's/9333/9222/' "${TMPDIR:-/tmp}/closebrowser9222.py" 2>/dev/null
python3 "${TMPDIR:-/tmp}/closebrowser9222.py" 2>/dev/null
for i in $(seq 1 120); do
  n=$(pgrep -f '[m]aclator' | wc -l | tr -d ' ')
  [ "$n" -eq 0 ] && break
  sleep 3
done
echo "remaining=$(pgrep -f '[m]aclator' | wc -l | tr -d ' ')"
