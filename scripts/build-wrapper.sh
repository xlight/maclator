#!/bin/bash
# 拼装一个外壳 .app：外壳就是把 maclator 拉起来的那层壳（design D2/D16）。
#
#   scripts/build-wrapper.sh <输出外壳路径> <参数...>
#
# 参数都用 --key=value 传，避免位置参数一多就乱：
#   --target=PATH        受管存储里的原包路径（必填，写进 Info.plist）
#   --binary=PATH        maclator 的绝对路径（必填，外壳不走 PATH 找它，D20）
#   --sysroot=PATH       生效的 sysroot，可为空
#   --dyld=PATH          生效的 dyld，可为空（空则让 maclator 用宿主 /usr/lib/dyld）
#   --log-base=NAME      日志文件基名（安装器用 log-name 算出，与 bundle id 无关，D24）
#   --bundle-id=ID       外壳自己的 bundle id（必填，且必须与原应用不同，D4）
#   --name=NAME          外壳文件名（不含 .app，由安装器净化过，D24）
#   --display-name=NAME  写入 CFBundleName/CFBundleDisplayName 的展示名
#   --icon-from=APP      从哪个包取图标资源（原应用）
#   --icon=PATH          直接用这个 .icns（优先于 --icon-from，角标渲染好后走这条，D5）
#   --target-bundle-id=ID  原应用的 bundle id（写到外壳里，供 badge-refresh 找回状态记录）
#
# 刻意不做的事：
#   * 不复制原应用的 LSMinimumSystemVersion（那是 guest 用户态的要求，抄进外壳会让宿主抢先
#     拒绝打开外壳，D4）；
#   * 不依赖安装器状态文件（D16）——所有配置都写进外壳自己；
#   * 不要求签名与公证（本地自用），但会做 ad-hoc 签名，否则 Gatekeeper 会拦。
set -uo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '%s\n' "$*" >&2; }

[ $# -ge 1 ] || { echo "usage: build-wrapper.sh <output.app> --target=.. --binary=.. --bundle-id=.. --name=.." >&2; exit 2; }

OUT=$1; shift
TARGET=''; BINARY=''; SYSROOT=''; DYLD=''; LOG_BASE=''; BUNDLE_ID=''
NAME=''; DISPLAY_NAME=''; ICON_FROM=''; ICON=''; TARGET_BUNDLE_ID=''

for arg in "$@"; do
  case "$arg" in
    --target=*)       TARGET=${arg#*=} ;;
    --binary=*)       BINARY=${arg#*=} ;;
    --sysroot=*)      SYSROOT=${arg#*=} ;;
    --dyld=*)         DYLD=${arg#*=} ;;
    --log-base=*)     LOG_BASE=${arg#*=} ;;
    --bundle-id=*)    BUNDLE_ID=${arg#*=} ;;
    --name=*)         NAME=${arg#*=} ;;
    --display-name=*) DISPLAY_NAME=${arg#*=} ;;
    --icon-from=*)    ICON_FROM=${arg#*=} ;;
    --icon=*)         ICON=${arg#*=} ;;
    --target-bundle-id=*) TARGET_BUNDLE_ID=${arg#*=} ;;
    *) die "unrecognized argument: $arg" ;;
  esac
done

[ -n "$TARGET" ]    || die "--target is required"
[ -n "$BINARY" ]    || die "--binary is required"
[ -n "$BUNDLE_ID" ] || die "--bundle-id is required"
[ -n "$NAME" ]      || die "--name is required"

HERE=$(cd "$(dirname "$0")/.." && pwd)
SRC="$HERE/apps/wrapper-launcher/main.m"
[ -f "$SRC" ] || die "missing launcher source: $SRC"

# 外壳是给 Intel 宿主跑的：架构不对就会被系统当成“不能执行”。
ARCH=$(uname -m)
case "$ARCH" in
  x86_64) ;;                                  # Intel Mac，直接就是宿主架构
  arm64)  ARCH=arm64 ;;                        # 在 Apple Silicon 上构建就产出 arm64
  *) die "unsupported host architecture: $ARCH" ;;
esac

TMP=$(mktemp -d "${TMPDIR:-/tmp}/maclator-wrapper.XXXXXX") || die "cannot create a temp directory"
trap 'rm -rf "$TMP"' EXIT

# --- 编译启动器 -------------------------------------------------------------------------
BIN="$TMP/MaclatorWrapper"
clang -arch "$ARCH" -mmacosx-version-min=12.0 -fobjc-arc -framework AppKit -framework Foundation -O2 \
  -o "$BIN" "$SRC" || die "cannot compile the launcher"

# --- 组 bundle --------------------------------------------------------------------------
STAGE="$TMP/Stage.app"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources" || die "cannot create the bundle layout"
cp "$BIN" "$STAGE/Contents/MacOS/MaclatorWrapper" || die "cannot install the launcher"
chmod 755 "$STAGE/Contents/MacOS/MaclatorWrapper"

# 图标：优先用已经渲染好角标的 .icns（D5）；否则从原应用里找 CFBundleIconFile 抄一份。
ICON_DEST="$STAGE/Contents/Resources/icon.icns"
ICON_KEY=''
if [ -n "$ICON" ] && [ -f "$ICON" ]; then
  cp "$ICON" "$ICON_DEST" || die "cannot copy $ICON"
  ICON_KEY=icon
elif [ -n "$ICON_FROM" ]; then
  ICON_NAME=''
  if [ -f "$ICON_FROM/Contents/Info.plist" ]; then
    ICON_NAME=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' \
                  "$ICON_FROM/Contents/Info.plist" 2>/dev/null || true)
  fi
  for cand in "$ICON_FROM/Contents/Resources/$ICON_NAME" \
              "$ICON_FROM/Contents/Resources/$ICON_NAME.icns" \
              "$ICON_FROM/Contents/Resources/AppIcon.icns" \
              "$ICON_FROM/Contents/Resources/app.icns"; do
    if [ -n "$cand" ] && [ -f "$cand" ]; then
      cp "$cand" "$ICON_DEST" && ICON_KEY=icon
      break
    fi
  done
  [ -n "$ICON_KEY" ] || log "warning: no .icns found in $ICON_FROM; the wrapper will use the generic icon"
fi

# --- Info.plist -------------------------------------------------------------------------
# 只声明宿主侧的要求：不复制原应用的 LSMinimumSystemVersion（D4）。
PLIST="$STAGE/Contents/Info.plist"
{
  printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>'
  printf '%s\n' '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
  printf '%s\n' '<plist version="1.0">'
  printf '%s\n' '<dict>'
  printf '  <key>CFBundleIdentifier</key><string>%s</string>\n' "$BUNDLE_ID"
  printf '  <key>CFBundleExecutable</key><string>MaclatorWrapper</string>\n'
  printf '  <key>CFBundlePackageType</key><string>APPL</string>\n'
  printf '  <key>CFBundleName</key><string>%s</string>\n' "${DISPLAY_NAME:-$NAME}"
  printf '  <key>CFBundleDisplayName</key><string>%s</string>\n' "${DISPLAY_NAME:-$NAME}"
  printf '  <key>CFBundleShortVersionString</key><string>1.0</string>\n'
  printf '  <key>CFBundleVersion</key><string>1</string>\n'
  printf '  <key>LSMinimumSystemVersion</key><string>12.0</string>\n'
  [ -n "$ICON_KEY" ] && printf '  <key>CFBundleIconFile</key><string>%s</string>\n' "$ICON_KEY"
  # 外壳自包含所需的全部配置（D16）
  printf '  <key>MaclatorTargetApp</key><string>%s</string>\n' "$TARGET"
  printf '  <key>MaclatorBinary</key><string>%s</string>\n' "$BINARY"
  printf '  <key>MaclatorSysroot</key><string>%s</string>\n' "$SYSROOT"
  printf '  <key>MaclatorDyld</key><string>%s</string>\n' "$DYLD"
  printf '  <key>MaclatorLogBase</key><string>%s</string>\n' "$LOG_BASE"
  # 原应用的 bundle id：badge-refresh 靠它在 state.json 里找回这条记录
  printf '  <key>MaclatorTargetBundleId</key><string>%s</string>\n' "${TARGET_BUNDLE_ID:-}"
  printf '%s\n' '</dict>'
  printf '%s\n' '</plist>'
} > "$PLIST" || die "cannot write $PLIST"

plutil -lint "$PLIST" >/dev/null 2>&1 || die "generated Info.plist is not a valid plist"

# --- ad-hoc 签名 -------------------------------------------------------------------------
# 不签名的话，带 quarantine 的情况下 Gatekeeper 会拦；本地生成的外壳本身没有 quarantine，
# 但 ad-hoc 签名仍然值得做：它让系统能看出这个 bundle 是完整的。
codesign -f -s - "$STAGE" >/dev/null 2>&1 || log "warning: ad-hoc signing failed"

# --- 落地 --------------------------------------------------------------------------------
[ -e "$OUT" ] && die "destination already exists: $OUT"
mkdir -p "$(dirname "$OUT")" || die "cannot create $(dirname "$OUT")"
ditto "$STAGE" "$OUT" || die "cannot move the wrapper into place"

printf 'wrapper=%s\n' "$OUT"
printf 'wrapper_id=%s\n' "$BUNDLE_ID"
printf 'arch=%s\n' "$ARCH"
printf 'launcher=%s\n' "$OUT/Contents/MacOS/MaclatorWrapper"
