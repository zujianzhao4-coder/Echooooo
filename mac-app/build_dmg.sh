#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

RAW_DMG="${1:-${ECHOBEAN_DMG_OUTPUT:-$REPO_ROOT/dist/Echooooo-macOS-arm64.dmg}}"
mkdir -p "$(dirname "$RAW_DMG")"
OUTPUT_DMG_DIR="$(cd "$(dirname "$RAW_DMG")" && pwd)"
OUTPUT_DMG="$OUTPUT_DMG_DIR/$(basename "$RAW_DMG")"

RUNTIME_DIR="$REPO_ROOT/dist/backend-runtime"
APP_BUNDLE="$REPO_ROOT/dist/Echooooo.app"

STAGING_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGING_DIR"' EXIT

echo "==> [1/3] Building self-contained backend runtime..."
bash "$SCRIPT_DIR/build_runtime.sh" "$RUNTIME_DIR"

echo "==> [2/3] Building standalone Echooooo.app..."
bash "$SCRIPT_DIR/build_app.sh" --standalone --runtime-dir "$RUNTIME_DIR" "$APP_BUNDLE"

echo "==> [3/3] Creating DMG image at $OUTPUT_DMG..."
ditto "$APP_BUNDLE" "$STAGING_DIR/Echooooo.app"
ln -s /Applications "$STAGING_DIR/Applications"

rm -f "$OUTPUT_DMG"
hdiutil create \
  -volname "Echooooo" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  "$OUTPUT_DMG"

if [[ ! -f "$OUTPUT_DMG" ]]; then
  echo "Error: DMG was not created at $OUTPUT_DMG" >&2
  exit 1
fi

echo "Done! Packaged DMG: $OUTPUT_DMG ($(du -sh "$OUTPUT_DMG" | awk '{print $1}'))"
