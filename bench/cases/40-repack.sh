#!/bin/sh
# L4: repacked ZCode smoke metrics (line protocol for report.py).
set -u
APP=$1
[ -d "$APP" ] || { echo "error: repacked app not found: $APP" >&2; exit 2; }
EXE=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist" 2>/dev/null)
V=$(ELECTRON_RUN_AS_NODE=1 "$APP/Contents/MacOS/$EXE" -e 'console.log(process.versions.electron+" "+process.versions.chrome+" "+process.versions.modules)' 2>/dev/null | tail -1)
set -- $V
printf 'metric=repack electron_version version=%s\n' "${1:-unknown}"
printf 'metric=repack chrome_version version=%s\n' "${2:-unknown}"
printf 'metric=repack node_abi abi=%s\n' "${3:-unknown}"
N=$(find "$APP/Contents/Resources/app.asar.unpacked" -name '*.node' 2>/dev/null | wc -l | tr -d ' ')
printf 'metric=repack native_modules count=%s\n' "$N"
if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then printf 'metric=repack signature ok=1\n'; else printf 'metric=repack signature ok=0\n'; fi
MIN=$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP/Contents/Info.plist" 2>/dev/null)
printf 'metric=repack minimum_macos version=%s\n' "${MIN:-unknown}"
