#!/bin/bash
# 构建 Maclator Installer.app：swift build 产出二进制，这里负责拼成可双击的 bundle。
#
#   scripts/build-installer.sh [--release] [<输出.app 路径>]
#
# 默认输出到 ./build/Maclator Installer.app。bundle 里放四样东西：
# 可执行文件、Info.plist、图标、签名。图标由 scripts/make-icon.sh 现画（品牌标记，
# 几何在 apps/brand-icon/main.m）；安装器自己没有状态可报，所以不带角标。
#
# 和外壳一样：本地生成、无 quarantine，ad-hoc 签名后双击即可打开（同 D7 风险条）。
set -uo pipefail

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
log() { printf '%s\n' "$*" >&2; }

CONFIG=debug
OUT=""
for arg in "$@"; do
  case "$arg" in
    --release) CONFIG=release ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) [ -n "${OUT:-}" ] && die "too many arguments: $arg"; OUT=$arg ;;
  esac
done

HERE=$(cd "$(dirname "$0")/.." && pwd)
[ -n "${OUT:-}" ] || OUT="$HERE/build/Maclator Installer.app"
APP_NAME="Maclator Installer"

log "building ($CONFIG)…"
(cd "$HERE/apps/MaclatorInstaller" && swift build ${CONFIG:+-c "$CONFIG"}) || die "swift build failed"

BIN="$HERE/apps/MaclatorInstaller/.build/$CONFIG/MaclatorInstaller"
[ -x "$BIN" ] || die "built binary not found: $BIN"

log "assembling ${OUT}…"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/maclator-installer.XXXXXX") || die "cannot create a temp directory"
trap 'rm -rf "$TMP"' EXIT

STAGE="$TMP/$APP_NAME.app"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources" || die "cannot create the bundle layout"
cp "$BIN" "$STAGE/Contents/MacOS/Maclator Installer" || die "cannot install the binary"
chmod 755 "$STAGE/Contents/MacOS/Maclator Installer"

# 图标：没有它安装器在访达/Dock 上是一片空白。现画一个，不做角标（角标只属于被安装应用）。
bash "$HERE/scripts/make-icon.sh" "$STAGE/Contents/Resources/AppIcon.icns" \
  || die "cannot build the installer icon"

# Info.plist：标准三件（BundleName/PackageType/版本）+ NSPrincipalClass。
cat > "$STAGE/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.maclator.installer</string>
  <key>CFBundleName</key><string>Maclator Installer</string>
  <key>CFBundleDisplayName</key><string>Maclator Installer</string>
  <key>CFBundleExecutable</key><string>Maclator Installer</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
EOF
plutil -lint "$STAGE/Contents/Info.plist" >/dev/null 2>&1 || die "generated Info.plist is not valid"

# Ship the scripts the installer depends on (installer-tool + repack helpers).
mkdir -p "$STAGE/Contents/Resources/scripts"
cp "$HERE/scripts/installer-tool.sh" "$STAGE/Contents/Resources/scripts/" || die "cannot bundle installer-tool.sh"
cp -R "$HERE/scripts/repack" "$STAGE/Contents/Resources/scripts/" 2>/dev/null || true
cp -R "$HERE/scripts/electron-repack" "$STAGE/Contents/Resources/scripts/" 2>/dev/null || true

codesign -f -s - "$STAGE" >/dev/null 2>&1 || log "warning: ad-hoc signing failed"

[ -e "$OUT" ] && die "destination already exists: $OUT"
mkdir -p "$(dirname "$OUT")" || die "cannot create $(dirname "$OUT")"
# 替换要装的部分：没有 codesign --deep 的需求，单独给可执行文件和主 bundle 签一下即可
codesign -f -s - "$STAGE/Contents/MacOS/Maclator Installer" >/dev/null 2>&1 || true
ditto "$STAGE" "$OUT" || die "cannot move the app into place"
log "built: ${OUT}"
codesign -dv "$OUT" 2>&1 | head -2
