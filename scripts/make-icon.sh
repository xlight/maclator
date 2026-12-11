#!/bin/bash
# 生成 Maclator 的品牌图标 .icns：跑 apps/brand-icon 画出全部尺寸，再交给 iconutil。
#
#   scripts/make-icon.sh <输出.icns>
#
# 和 render-icon.sh 一样"现编现用"：仓库不放构建产物，为一个几十行的绘图程序
# 维护预编译二进制不值得。几何只存在 apps/brand-icon/main.m 一处（design D6）。
set -uo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ $# -eq 1 ] || { echo "usage: make-icon.sh <out.icns>" >&2; exit 2; }
OUT=$1

HERE=$(cd "$(dirname "$0")/.." && pwd)
SRC="$HERE/apps/brand-icon/main.m"
[ -f "$SRC" ] || die "missing $SRC"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/maclator-icon.XXXXXX") || die "cannot create a temp directory"
trap 'rm -rf "$TMP"' EXIT

BIN="$TMP/brand-icon"
clang -arch "$(uname -m)" -fobjc-arc -framework AppKit -framework Foundation -O2 \
      -o "$BIN" "$SRC" || die "cannot compile the brand icon renderer"

SET="$TMP/Icon.iconset"
mkdir -p "$SET" || die "cannot create the iconset"

# 文件名 -> 边长。iconutil 对名字是严格的，少一个就会失败。
gen() { # $1 = points, $2 = scale, $3 = filename
  local px=$(( $1 * $2 ))
  "$BIN" icon "$SET/$3" "$px" >/dev/null || die "renderer failed for $3"
}

gen 16  1 "icon_16x16.png"
gen 16  2 "icon_16x16@2x.png"
gen 32  1 "icon_32x32.png"
gen 32  2 "icon_32x32@2x.png"
gen 128 1 "icon_128x128.png"
gen 128 2 "icon_128x128@2x.png"
gen 256 1 "icon_256x256.png"
gen 256 2 "icon_256x256@2x.png"
gen 512 1 "icon_512x512.png"
gen 512 2 "icon_512x512@2x.png"

# 抽查：iconutil 缺 512x512@2x 会直接失败，先自己确认。
[ -f "$SET/icon_512x512@2x.png" ] || die "the iconset is missing icon_512x512@2x.png"

[ -e "$OUT" ] && die "destination already exists: $OUT"
mkdir -p "$(dirname "$OUT")" || die "cannot create $(dirname "$OUT")"
iconutil -c icns "$SET" -o "$OUT" || die "iconutil failed"

printf 'icon=%s\n' "$OUT"
