#!/bin/sh
# L3 资源用例（design D15 / tasks 3.1–3.3）。
#
#   bench/cases/30-resources.sh <app> [N] [window-seconds]
#
# 在窗口内**等间隔取 N 次快照**（design D15），每项输出中位数与 MAD。
# 只读：MUST NOT 启动/关闭任何应用——被测应用由调用方（--with-load）负责起停。
#
# 输出行协议（design D11）：metric=<名称> median=<x> mad=<y> n=<n>
set -u

APP=${1:-}
N=${2:-10}
WINDOW=${3:-20}

[ -n "$APP" ] || { echo "error: usage: 30-resources.sh <app> [N] [window-seconds]" >&2; exit 2; }
[ -e "$APP" ] || { echo "error: no such app: $APP" >&2; exit 1; }
MACLATOR=${MACLATOR_BIN:-$HOME/bin/maclator}
# 受管存储里的同名包（模拟器进程真正指向的路径）
STORE_APP="$HOME/.maclator/apps/$(basename "$APP")"

SNAP=$(mktemp -d "${TMPDIR:-/tmp}/maclator-bench-res.XXXXXX") || exit 1
trap 'rm -rf "$SNAP"' EXIT INT TERM
[ "$N" -ge 3 ] 2>/dev/null || { echo "error: N must be >= 3 (got $N)" >&2; exit 2; }

# 采样：只统计“maclator 进程 且 命令行里带该 app 路径”的那些。
# 不能直接用 pgrep -f "$APP"：那样会匹配到调用方自己（命令行里也有这个路径）。
# 候选路径：传进来的可能是 /Applications 下的外壳，也可能是受管存储里的原包。
# 模拟器进程的命令行里是**受管存储**那个路径，所以两个都要认。
maclator_pids() {
  ps -ax -o pid=,command= 2>/dev/null > "$SNAP/ps.txt"
  awk -v m="$MACLATOR" -v a1="$APP" -v a2="$STORE_APP" '
    index($0, m) > 0 && (index($0, a1) > 0 || index($0, a2) > 0) { print $1 }
  ' "$SNAP/ps.txt" | tr '\n' ' '
}

# 一次快照，输出 4 个字段：进程数 / 合计 RSS(KB) / 线程数 / load1(千分)
sample() {
  pids=$(maclator_pids)
  count=0; rss=0; thr=0
  if [ -n "$pids" ]; then
    count=$(printf '%s' "$pids" | wc -w | tr -d ' ')
    for p in $pids; do
      r=$(ps -o rss= -p "$p" 2>/dev/null | tr -d ' ')
      [ -n "$r" ] && rss=$((rss + r))
      # ps -M 每行一个线程，首行是表头；所以行数减 1 就是线程数
      t=$(ps -M -p "$p" 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')
      [ -n "$t" ] && thr=$((thr + t))
    done
  fi
  load=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print $2}')
  [ -n "$load" ] || load=0
  loadm=$(awk -v l="$load" 'BEGIN{printf "%d", l*1000}')
  echo "$count $rss $thr $loadm"
}

# 等间隔取样：窗口 / N
[ "$WINDOW" -ge "$N" ] 2>/dev/null || WINDOW=$N
interval=$((WINDOW / N))
[ "$interval" -ge 1 ] 2>/dev/null || interval=1

i=1
: > "$SNAP/samples.txt"
while [ "$i" -le "$N" ]; do
  sample >> "$SNAP/samples.txt"
  [ "$i" -lt "$N" ] && sleep "$interval"
  i=$((i + 1))
done

# 统计：每列的中位数与 MAD
awk -v n="$N" '
  { c[NR,1]=$1; c[NR,2]=$2; c[NR,2]=$2; c[NR,3]=$3; c[NR,4]=$4 }
  function median(arr, cnt,   i, j, t) {
    for (i = 1; i <= cnt; i++)
      for (j = i + 1; j <= cnt; j++)
        if (arr[i] > arr[j]) { t = arr[i]; arr[i] = arr[j]; arr[j] = t }
    if (cnt % 2 == 1) return arr[(cnt + 1) / 2]
    return (arr[cnt / 2] + arr[cnt / 2 + 1]) / 2
  }
  function stat(col, name, scale,   i, cnt, arr, dev, m, d, s) {
    cnt = NR
    for (i = 1; i <= cnt; i++) arr[i] = c[i, col]
    m = median(arr, cnt)
    for (i = 1; i <= cnt; i++) { d = arr[i] - m; dev[i] = (d < 0) ? -d : d }
    s = median(dev, cnt)
    printf "metric=%s median=%d mad=%d n=%d\n", name, m, s, cnt
  }
  END {
    stat(1, "proc_count", 1)
    stat(2, "rss_bytes", 1)
    stat(3, "threads", 1)
    stat(4, "load1_x1000", 1)
  }
' "$SNAP/samples.txt"
echo "aot=na"
