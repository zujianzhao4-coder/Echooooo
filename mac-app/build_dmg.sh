#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

SIGN_IDENTITY="${ECHOBEAN_CODESIGN_IDENTITY:-${MACOS_SIGN_IDENTITY:-}}"
ADHOC_FLAG=0
NOTARY_PROFILE="${MACOS_NOTARY_PROFILE:-}"
POSITIONAL_DMG=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sign-identity)
      if [[ $# -lt 2 ]]; then
        echo "Error: --sign-identity requires a signing identity argument" >&2
        exit 1
      fi
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    --adhoc)
      ADHOC_FLAG=1
      SIGN_IDENTITY=""
      shift
      ;;
    --notary-profile)
      if [[ $# -lt 2 ]]; then
        echo "Error: --notary-profile requires a keychain profile name" >&2
        exit 1
      fi
      NOTARY_PROFILE="$2"
      shift 2
      ;;
    -h|--help)
      cat <<USAGE
Usage: bash mac-app/build_dmg.sh [--sign-identity "<identity>" | --adhoc] [--notary-profile "<keychain-profile>"] [output_dmg_path]
USAGE
      exit 0
      ;;
    *)
      POSITIONAL_DMG="$1"
      shift
      ;;
  esac
done

HOST_ARCH="$(uname -m)"
RAW_DMG="${POSITIONAL_DMG:-${ECHOBEAN_DMG_OUTPUT:-$REPO_ROOT/dist/Echooooo-macOS-${HOST_ARCH}.dmg}}"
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
BUILD_APP_ARGS=(--standalone --runtime-dir "$RUNTIME_DIR")
if [[ "$ADHOC_FLAG" -eq 1 ]]; then
  BUILD_APP_ARGS+=(--adhoc)
elif [[ -n "$SIGN_IDENTITY" ]]; then
  BUILD_APP_ARGS+=(--sign-identity "$SIGN_IDENTITY")
fi
bash "$SCRIPT_DIR/build_app.sh" "${BUILD_APP_ARGS[@]}" "$APP_BUNDLE"

echo "==> [3/3] Creating canonical DMG image at $OUTPUT_DMG..."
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

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "==> Signing DMG with '$SIGN_IDENTITY'..."
  codesign --force --timestamp --sign "$SIGN_IDENTITY" "$OUTPUT_DMG"
  codesign --verify --verbose=2 "$OUTPUT_DMG"
fi

if [[ -n "$NOTARY_PROFILE" ]]; then
  if [[ -z "$SIGN_IDENTITY" ]]; then
    echo "Error: --notary-profile requires --sign-identity (or ECHOBEAN_CODESIGN_IDENTITY / MACOS_SIGN_IDENTITY) to be set." >&2
    exit 1
  fi
  echo "==> Submitting DMG to Apple notarization service (profile: $NOTARY_PROFILE)..."
  NOTARY_ARGS=(--keychain-profile "$NOTARY_PROFILE" --wait)
  if [[ -n "${MACOS_NOTARY_KEYCHAIN:-}" ]]; then
    NOTARY_ARGS+=(--keychain "$MACOS_NOTARY_KEYCHAIN")
  fi
  xcrun notarytool submit "$OUTPUT_DMG" "${NOTARY_ARGS[@]}"
  echo "==> Stapling notarization ticket to $OUTPUT_DMG..."
  xcrun stapler staple "$OUTPUT_DMG"
  xcrun stapler validate "$OUTPUT_DMG"
fi

echo "Done! Packaged DMG: $OUTPUT_DMG ($(du -sh "$OUTPUT_DMG" | awk '{print $1}'))"
