#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
NATIVE_DIR="$ROOT_DIR/native-macos"
OUT_BIN="$ROOT_DIR/bin/open-computer-use-daemon"

echo "[Open Computer Use] Building zero-install native Swift daemon (release)..."
swift build --package-path "$NATIVE_DIR" -c release

BUILT_BIN="$(swift build --package-path "$NATIVE_DIR" -c release --show-bin-path)/open-computer-use-daemon"
if [ ! -x "$BUILT_BIN" ]; then
  echo "[Open Computer Use] Error: built binary not found at $BUILT_BIN" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUT_BIN")"
# Restart running daemon cleanly so the next call picks up the updated binary
pkill -x open-computer-use-daemon 2>/dev/null || true
cp "$BUILT_BIN" "$OUT_BIN"
chmod +x "$OUT_BIN"

echo "[Open Computer Use] Ready (no .app install needed): $OUT_BIN"
