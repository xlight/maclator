#!/bin/sh
# L0 计算用例（design D3 / D10 / tasks 2.1–2.5）。
#
#   bench/cases/00-cpu.sh [N]
#
# 同一份 bench.c 分别编成 arm64（模拟）与 x86_64（原生），各跑 N 次，
# 输出每个内核的：中位数 ms、模拟/原生倍率、MAD、CV。
#
# 输出走行协议（design D11），由 report.py 汇总：
#   metric=<名称> median_ms=<x> median_ratio=<y> mad=<z> cv=<c> n=<n>
set -u

N=${1:-10}
[ "$N" -ge 5 ] 2>/dev/null || { echo "error: N must be >= 5 (got $N)" >&2; exit 2; }

HERE=$(cd "$(dirname "$0")/.." && pwd)
SRC="$HERE/bench.c"
[ -f "$SRC" ] || { echo "error: missing $SRC" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/maclator-bench-cpu.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT INT TERM

# --- 编译（缺 clang 就报错，不静默跳过）---------------------------------
for arch in arm64 x86_64; do
  clang -arch "$arch" -O2 -g "$SRC" -o "$WORK/bench-$arch" 2>"$WORK/cc-$arch.err" || {
    echo "error: cannot compile $arch bench.c:" >&2
    sed -n '1,5p' "$WORK/cc-$arch.err" >&2
    exit 1
  }
done
# arm64 二进制必须签名才能在 macOS 上执行
codesign -f -s - "$WORK/bench-arm64" >/dev/null 2>&1 || {
    echo "error: cannot ad-hoc sign the arm64 binary" >&2; exit 1; }

# maclator 与 sysroot：与 installer-tool 同一套发现规则（env.sh 已算好 maclator 路径）
eval "$(/bin/sh "$HERE/env.sh" 2>/dev/null | grep -E '^(maclator_path)=')"
MACLATOR=${MACLATOR_BIN:-${maclator_path:-$HOME/bin/maclator}}
SYSROOT=${MACLATOR_SYSROOT:-}
if [ -z "$SYSROOT" ]; then
  for d in "$HOME"/maclator-sysroot/*/; do
    [ -f "$d/dyld_shared_cache_arm64e" ] && SYSROOT="${d%/}"
  done
fi
[ -n "$SYSROOT" ] || SYSROOT="$HOME/maclator-sysroot"
[ -x "$MACLATOR" ] || { echo "error: maclator not executable: $MACLATOR" >&2; exit 1; }

# --- AOT 冷热判定（热身前后 newest .aot 的 mtime 是否变化）------------
aot_newest_mtime() {
  f=$(ls -t "$HOME/Library/Caches/Maclator/aot"/*.aot 2>/dev/null | head -1)
  if [ -n "$f" ]; then stat -f %m "$f" 2>/dev/null; else echo 0; fi
}
mtime_before=$(aot_newest_mtime)

# --- 热身 2 次（不计数，AOT 冷启动时重建一次可能不够）-------------------
i=1
while [ "$i" -le 2 ]; do
  "$MACLATOR" --sysroot "$SYSROOT" "$WORK/bench-arm64" >/dev/null 2>&1 || true
  i=$((i + 1))
done
mtime_after=$(aot_newest_mtime)
if [ "$mtime_before" = "0" ]; then
  aot_state=cold
elif [ "$mtime_before" != "$mtime_after" ]; then
  aot_state=warm-rebuilt
else
  aot_state=warm
fi

# --- 正式取样 -----------------------------------------------------------
i=1
while [ "$i" -le "$N" ]; do
  # 默认配置（AOT 开）：墙上时间用这一份；
  MACLATOR_STATS=1 "$MACLATOR" ${MACLATOR_EXTRA_ARGS:-} --sysroot "$SYSROOT" "$WORK/bench-arm64" > "$WORK/emu-$i.txt" 2>"$WORK/stats-$i.txt" || true
  # --no-aot：host 字节/膨胀率只在翻译路径累计，计数用这一份。
  MACLATOR_STATS=1 "$MACLATOR" --no-aot ${MACLATOR_EXTRA_ARGS:-} --sysroot "$SYSROOT" "$WORK/bench-arm64" > "$WORK/emu-noaot-$i.txt" 2>"$WORK/stats-noaot-$i.txt" || true
  "$WORK/bench-x86_64" > "$WORK/nat-$i.txt" 2>/dev/null || true
  i=$((i + 1))
done

cat "$WORK"/emu-[0-9]*.txt > "$WORK/emu-all.txt"
cat "$WORK"/emu-noaot-*.txt > "$WORK/emu-noaot-all.txt"
cat "$WORK"/nat-*.txt > "$WORK/nat-all.txt"

# --- 统计（awk 单遍：按内核名分组，分别算模拟/原生中位数、MAD、CV 与倍率）--
# bench.c 每行形如 "qsort        897 ms" 与 "TOTAL       4834 ms"。
# Collect per-kernel D1 counts from stats files (kernel name -> "guest host_bytes inflation").
# Parse the last run's stats; counts are deterministic per-kernel so any run suffices.
D1FILE=$(ls "$WORK"/stats-noaot-*.txt 2>/dev/null | tail -1)
INSTR_INFL=$(grep -o 'dyn_instr_inflation=[0-9.]*' "$D1FILE" 2>/dev/null | tail -1 | cut -d= -f2)
[ -n "$INSTR_INFL" ] || INSTR_INFL=n/a
# Hot/cold split and static host-instruction count come from the same no-AOT stats file.
HOT_BYTES=$(grep -o 'hot_bytes=[0-9]*' "$D1FILE" 2>/dev/null | tail -1 | cut -d= -f2)
COLD_BYTES=$(grep -o 'cold_bytes=[0-9]*' "$D1FILE" 2>/dev/null | tail -1 | cut -d= -f2)
HOST_IPG=$(grep -o 'host_insn_per_guest=[0-9.]*' "$D1FILE" 2>/dev/null | tail -1 | cut -d= -f2)
# Hot-path inflation is printed on the `hot_bytes=...` line; use it as the reported `inflation`.
# Hot-path inflation is on the `hot_bytes=` line; the legacy all-bytes figure is
# `inflation_total=` on the `insns_executed=` line. Restrict to jit lines so the
# per-kernel `d1 kernel` rows (which also say `inflation=`) cannot be picked up.
INFL_HOT=$(grep '^\[maclator\] jit: hot_bytes=' "$D1FILE" 2>/dev/null | grep -o 'inflation=[0-9.]*' | tail -1 | cut -d= -f2)
[ -n "$INFL_HOT" ] || INFL_HOT=unknown
INFL_TOTAL=$(grep '^\[maclator\] jit:' "$D1FILE" 2>/dev/null | grep -o 'inflation_total=[0-9.]*' | tail -1 | cut -d= -f2)
[ -n "$INFL_TOTAL" ] || INFL_TOTAL=n/a
[ -n "$HOT_BYTES" ] || HOT_BYTES=0
[ -n "$COLD_BYTES" ] || COLD_BYTES=0
[ -n "$HOST_IPG" ] || HOST_IPG=n/a
: > "$WORK/d1.txt"
if [ -n "$D1FILE" ]; then
  # `host_insn_static` sits between host_bytes and inflation; tolerate its absence
  # so the same script still parses an older binary's stats.
  grep 'd1 kernel ' "$D1FILE" | sed -E 's/^.*d1 kernel ([^ ]+) +guest=([0-9]+) +static=[0-9]+ +host_bytes=([0-9]+)( +host_insn_static=([0-9]+))? +inflation=([0-9.]+)$/\1 \2 \3 \6 \5/' >> "$WORK/d1.txt" 2>/dev/null || true
fi

awk -v aot="$aot_state" -v d1file="$WORK/d1.txt" -v instr="$INSTR_INFL" -v hotb="$HOT_BYTES" -v coldb="$COLD_BYTES" -v hipg="$HOST_IPG" -v inflhot="$INFL_HOT" -v infltot="$INFL_TOTAL" '
  BEGIN {
    # load D1 per-kernel rows into d1g/d1h/d1i keyed by name (strip kernel_ prefix)
    while ((getline line < d1file) > 0) {
      split(line, f, " ")
      kname = f[1]; sub(/^kernel_/, "", kname)
      if (firstline == "") firstline = line
      d1g[kname] = f[2]; d1h[kname] = f[3]; d1i[kname] = f[4]; d1n[kname] = f[5]
    }
    close(d1file)
    d1raw = "first=" firstline
  }
  function kkey(name,   k) {
    k = name; sub(/\(.*/, "", k)
    return k
  }
  function median(arr, cnt,   i, j, t) {
    for (i = 1; i <= cnt; i++)
      for (j = i + 1; j <= cnt; j++)
        if (arr[i] > arr[j]) { t = arr[i]; arr[i] = arr[j]; arr[j] = t }
    if (cnt % 2 == 1) return arr[(cnt + 1) / 2]
    return (arr[cnt / 2] + arr[cnt / 2 + 1]) / 2
  }
  / ms$/ {
    name = $1; val = $2 + 0
    if (FILENAME ~ /emu-all/) ec[name, ++en[name]] = val
    else                      nc[name, ++nn[name]] = val
  }
  END {
    for (name in en) {
      ecnt = en[name]; ncnt = nn[name]
      if (ecnt == 0 || ncnt == 0) continue
      for (i = 1; i <= ecnt; i++) ea[i] = ec[name, i]
      for (i = 1; i <= ncnt; i++) na[i] = nc[name, i]
      em = median(ea, ecnt); nm = median(na, ncnt)
      for (i = 1; i <= ecnt; i++) { dd = ea[i] - em; ed[i] = (dd < 0) ? -dd : dd }
      emad = median(ed, ecnt)
      s = 0; for (i = 1; i <= ecnt; i++) s += ea[i]
      mean = s / ecnt
      vv = 0; for (i = 1; i <= ecnt; i++) vv += (ea[i] - mean) * (ea[i] - mean)
      sd = (ecnt > 0) ? sqrt(vv / ecnt) : 0
      cv = (mean > 0) ? 100 * sd / mean : 0
      ratio = (nm > 0) ? em / nm : 0
      k = kkey(name)
      printf "metric=%s median_ms=%.0f median_ratio=%.2f mad=%.0f cv=%.1f n=%d insn_guest=%s insn_host=%s host_insn_static=%s inflation=%s inflation_total=%s hot_bytes=%s cold_bytes=%s host_insn_per_guest=%s code_source=jit\n", name, em, ratio, emad, cv, ecnt, d1g[k], d1h[k], d1n[k], inflhot, infltot, hotb, coldb, hipg
      delete ea; delete na; delete ed
    }
    printf "metric=_aot_state text=%s\n", aot
    printf "metric=_instr_inflation value=%s\n", instr
  }
' "$WORK/emu-all.txt" "$WORK/nat-all.txt"

# 预估总耗时（task 2.5）：单轮耗时 × N × 2（模拟 + 原生）
eta=$(awk -v n="$N" '/^TOTAL/ { s += $2; c++ } END { printf "%d", (s / c) * n * 3 + 20 }' "$WORK/emu-all.txt" "$WORK/emu-noaot-all.txt" "$WORK/nat-all.txt" 2>/dev/null)
[ -n "$eta" ] || eta=0
echo "metric=_eta_seconds value=$eta"
echo "aot=$aot_state"
