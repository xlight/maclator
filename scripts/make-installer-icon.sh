#!/bin/bash
# 生成安装器自己的 .icns：跑 apps/installer-icon 画出全部尺寸，再交给 iconutil 打包。
#
#   scripts/make-installer-icon.sh <输出.icns>
#
# 和 render-icon.sh 一样“现编现用”：仓库不放构建产物，为一个几十行的绘图程序
# 维护预编译二进制不值得。图标源是代码而不是某个应用的资源，所以这里不需要参数。
set -uo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ $# -eq 1 ] || { echo "usage: make-installer-icon.sh <out.icns>" >&2; exit 2; }
OUT=$1

HERE=$(cd "$(dirname "$0")/.." && pwd)
SRC="$HERE/apps/installer-icon/main.m"
[ -f "$SRC" ] || die "missing $SRC"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/maclator-installer-icon.XXXXXX") || die "cannot create a temp directory"
trap 'rm -rf "$TMP"' EXIT

BIN="$TMP/installer-icon"
clang -arch "$(uname -m)" -fobjc-arc -framework AppKit -framework Foundation -O2 \
      -o "$BIN" "$SRC" || die "cannot compile the installer icon renderer"

SET="$TMP/Icon.iconset"
"$BIN" "$SET" >/dev/null || die "the renderer failed"

# iconutil 对尺寸集很严格：缺 512x512@2x 会直接失败，先自己确认再打包。
[ -f "$SET/icon_512x512@2x.png" ] || die "the iconset is missing icon_512x512@2x.png"

[ -e "$OUT" ] && die "destination already exists: $OUT"
mkdir -p "$(dirname "$OUT")" || die "cannot create $(dirname "$OUT")"
iconutil -c icns "$SET" -o "$OUT" || die "iconutil failed"

printf 'icon=%s\n' "$OUT"
