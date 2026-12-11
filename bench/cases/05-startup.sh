#!/bin/sh
# 启动耗时用例（task 7.1）：进程启动到输出 --version 的墙钟时间。
set -u
N=${1:-10}
[ "$N" -ge 5 ] 2>/dev/null || { echo "error: N must be >= 5" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")/.." && pwd)
RG="$HERE/apps/cli/bin/rg"
[ -x "$RG" ] || { echo "error: missing $RG" >&2; exit 1; }
eval "$(/bin/sh "$HERE/env.sh" 2>/dev/null | grep -E '^(maclator_path)=')"
MACLATOR=${MACLATOR_BIN:-${maclator_path:-$HOME/bin/maclator}}
[ -x "$MACLATOR" ] || MACLATOR="$HERE/../target/release/maclator"
SYSROOT=${MACLATOR_SYSROOT:-}
if [ -z "$SYSROOT" ]; then
  for d in "$HOME"/maclator-sysroot/*/; do
    [ -f "$d/dyld_shared_cache_arm64e" ] && SYSROOT="${d%/}"
  done
fi
[ -x "$MACLATOR" ] || { echo "error: maclator not executable" >&2; exit 1; }
W=$(mktemp -d "${TMPDIR:-/tmp}/maclator-startup.XXXXXX") || exit 1
trap 'rm -rf "$W"' EXIT INT TERM
i=0
while [ $i -lt "$N" ]; do
  python3 - "$MACLATOR" "$SYSROOT" "$RG" > "$W/$i.txt" <<'PY'
import subprocess, sys, time
m,s,r=sys.argv[1],sys.argv[2],sys.argv[3]
t=time.perf_counter()
subprocess.run([m,'--no-aot','--sysroot',s,r,'--version'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
print(int((time.perf_counter()-t)*1000))
PY
  i=$((i+1))
done
python3 - "$W" "$N" <<'PY'
import sys, statistics, glob, os
w,n=sys.argv[1],int(sys.argv[2])
vals=sorted(int(open(p).read().strip()) for p in glob.glob(os.path.join(w,'*.txt')))
med=statistics.median(vals)
mad=statistics.median([abs(v-med) for v in vals])
cv=(statistics.pstdev(vals)/med*100) if med else 0
print(f'metric=startup median_ms={med:.1f} mad={mad:.1f} cv={cv:.1f} n={n}')
PY