#!/bin/bash
# Headless editor tests: simulates clicks/drags on the real timeline code against a synthetic
# 30 s test clip — no window, no screen recording, nothing touches your desktop.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${TMPDIR:-/tmp}/backtrack-editor-tests"
mkdir -p "$OUT"
CLIP="$OUT/test-pattern.mp4"
[ -f "$CLIP" ] || ffmpeg -v error -y -f lavfi -i "testsrc2=size=2560x1440:rate=60" \
  -f lavfi -i "sine=frequency=660:sample_rate=48000" -t 30 -c:v hevc_videotoolbox -b:v 10M -tag:v hvc1 -c:a aac "$CLIP"
SRC=$(ls Sources/Backtrack/*.swift | grep -v main.swift)
# shellcheck disable=SC2086
swiftc -O -parse-as-library -target arm64-apple-macos15 $SRC Tests/EditorTests.swift -o "$OUT/edtests" \
  -framework ScreenCaptureKit -framework VideoToolbox -framework Carbon
"$OUT/edtests" "$CLIP" "$OUT"
echo "Timeline snapshot: $OUT/timeline.png"
