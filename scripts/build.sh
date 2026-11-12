#!/bin/bash
# Builds Backtrack.app, signs it with the SAME certificate every time (so macOS keeps the
# Screen Recording grant across rebuilds), and installs it to /Applications.
set -euo pipefail
cd "$(dirname "$0")/.."
IDENTITY="${BACKTRACK_SIGN_ID:-962E514FEF579C877FF9F1239377B229B7007575}"   # "MedalMac Development"
APP=build/Backtrack.app
DEST=/Applications/Backtrack.app

swift build -c release --arch arm64 2>&1 | grep -vE "^\[|Compiling|Building|Write" || true
BIN=$(swift build -c release --arch arm64 --show-bin-path)/Backtrack
[ -x "$BIN" ] || { echo "build failed"; exit 1; }

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Backtrack"
strip -x "$APP/Contents/MacOS/Backtrack"
cp Resources/Info.plist "$APP/Contents/Info.plist"
[ -f Resources/AppIcon.icns ] && cp Resources/AppIcon.icns "$APP/Contents/Resources/"
codesign --force --sign "$IDENTITY" --identifier dev.xapqrt.backtrack "$APP"

if [ "${1:-}" = "--install" ]; then
  pkill -x Backtrack 2>/dev/null && sleep 0.8 || true
  rm -rf "$DEST"
  cp -R "$APP" "$DEST"
  echo "Installed $DEST"
  codesign -d -r- "$DEST" 2>&1 | grep designated
fi
