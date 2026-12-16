#!/bin/bash
# Builds Timeshift Recorder.app and Timeshift Player.app into ./Build
# Requires Xcode (or the Xcode command line tools) on an Apple Silicon Mac.
set -euo pipefail
cd "$(dirname "$0")"

# Keep build intermediates out of OneDrive.
SCRATCH="$HOME/Library/Caches/TimeshiftBuild"
OUT="Build"

echo "==> Compiling (release)…"
swift build -c release --scratch-path "$SCRATCH"
BIN="$(swift build -c release --scratch-path "$SCRATCH" --show-bin-path)"

mkdir -p "$OUT"

# The Companion module package ships inside the Player (Settings → Companion → Save Companion Module…).
# If the module's source folder sits next to this one, use its newest package.
MODULE_DIR="../companion-module-ncc-timeshift"
NEWEST_MODULE="$(ls -t "$MODULE_DIR"/ncc-timeshift-*.tgz 2>/dev/null | head -n 1 || true)"
if [ -n "$NEWEST_MODULE" ]; then
    rm -f Support/Companion/ncc-timeshift-*.tgz
    cp "$NEWEST_MODULE" Support/Companion/
fi

make_app() {
    local product="$1" display="$2" plist="$3" iconset="$4"
    local app="$OUT/$display.app"
    echo "==> Packaging $display.app"
    rm -rf "$app"
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
    cp "$BIN/$product" "$app/Contents/MacOS/$product"
    cp "$plist" "$app/Contents/Info.plist"
    iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
    if [ "$product" = "TimeshiftPlayer" ] && ls Support/Companion/ncc-timeshift-*.tgz >/dev/null 2>&1; then
        mkdir -p "$app/Contents/Resources/Companion"
        cp Support/Companion/ncc-timeshift-*.tgz "$app/Contents/Resources/Companion/"
    fi
    codesign --force --sign - "$app"
    # A zip copies cleanly between Macs (OneDrive can damage .app bundles).
    rm -f "$OUT/$display.zip"
    ditto -c -k --keepParent "$app" "$OUT/$display.zip"
}

make_app TimeshiftRecorder "Timeshift Recorder" Support/Recorder-Info.plist Support/Icons/Recorder.iconset
make_app TimeshiftPlayer "Timeshift Player" Support/Player-Info.plist Support/Icons/Player.iconset

echo "==> Done. Apps are in $(pwd)/$OUT"
