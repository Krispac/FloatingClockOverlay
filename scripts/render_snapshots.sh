#!/bin/bash
# Render the app's SwiftUI views offscreen and check the number-field logic.
# No window is opened and the running app is not touched.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/build/snapshots}"
WORK="$ROOT/build/snapshot-src"

rm -rf "$WORK"
mkdir -p "$WORK" "$OUT"

for f in "$ROOT"/FloatingClockOverlay/*.swift; do
    base="$(basename "$f")"
    [ "$base" = "main.swift" ] && continue
    cp "$f" "$WORK/$base"
done
cp "$ROOT/scripts/render_snapshots_main.swift" "$WORK/main.swift"

xcrun swiftc -O -target "$(uname -m)-apple-macos13.0" \
    -o "$ROOT/build/snapshot-render" "$WORK"/*.swift

FCO_HEADLESS_RENDER=1 "$ROOT/build/snapshot-render" "$OUT"
