#!/bin/bash
# 渲染外壳图标：原应用图标 + 状态角标 -> 一个 .icns（design D5）。
#
#   scripts/render-icon.sh <输出.icns> <状态> <图标源>
#
# 状态就是 installer-tool.sh badge-state 给出的 ready / warning / error / unknown。
# 图标源可以是原应用包（.app）或它的 .icns。
#
# 拆成独立脚本是为了让 build-wrapper.sh 与安装器都能复用同一条渲染链路：角标“在安装时
# 现做”，但状态变了还要重绘（D5 的状态漂移），两条路径必须是同一套代码。
set -uo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ $# -eq 3 ] || { echo "usage: render-icon.sh <out.icns> <state> <icon-source>" >&2; exit 2; }
OUT=$1; STATE=$2; SRC=$3

case "$STATE" in
  ready|warning|error|unknown) ;;
  *) die "unknown badge state: $STATE (expected ready|warning|error|unknown)" ;;
esac

HERE=$(cd "$(dirname "$0")/.." && pwd)
BADGER_SRC="$HERE/apps/icon-badger/main.m"
MARK_SRC="$HERE/apps/brand-icon/main.m"
[ -f "$BADGER_SRC" ] || die "missing $BADGER_SRC"
[ -f "$MARK_SRC" ] || die "missing $MARK_SRC"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/maclator-icon.XXXXXX") || die "cannot create a temp directory"
trap 'rm -rf "$TMP"' EXIT

# 角标渲染器是一个很小的 AppKit 程序；每次现编比维护一个预编译二进制更适合这个仓库
# （仓库没有构建产物目录，gpu/out 是个例外）。
# 两个 .m 一起编译：标记的几何只存在 apps/brand-icon/main.m 一处（design D6）。
BADGER="$TMP/icon-badger"
clang -arch "$(uname -m)" -fobjc-arc -framework AppKit -framework Foundation \
      -framework UniformTypeIdentifiers -DBRAND_ICON_NO_MAIN -O2 \
      -o "$BADGER" "$BADGER_SRC" "$MARK_SRC" \
  || die "cannot compile the icon badger"

SET="$TMP/Icon.iconset"
"$BADGER" "$SET" "$STATE" "$SRC" >/dev/null || die "badger failed for $SRC"

# 抽查一下产物：iconutil 对尺寸集很严格，缺 512x512@2x 会直接失败，所以先自己确认。
[ -f "$SET/icon_512x512@2x.png" ] || die "the iconset is missing icon_512x512@2x.png"

[ -e "$OUT" ] && die "destination already exists: $OUT"
mkdir -p "$(dirname "$OUT")" || die "cannot create $(dirname "$OUT")"
iconutil -c icns "$SET" -o "$OUT" || die "iconutil failed"

printf 'icon=%s\n' "$OUT"
printf 'state=%s\n' "$STATE"
