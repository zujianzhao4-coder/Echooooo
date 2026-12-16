#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PKG_DIR="$SCRIPT_DIR/EchoBeanMac"

STANDALONE_FLAG=""
RUNTIME_DIR="${ECHOBEAN_RUNTIME_DIR:-$REPO_ROOT/dist/backend-runtime}"
POSITIONAL_OUTPUT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --standalone)
      STANDALONE_FLAG="yes"
      shift
      ;;
    --no-standalone)
      STANDALONE_FLAG="no"
      shift
      ;;
    --runtime-dir)
      if [[ $# -lt 2 ]]; then
        echo "Error: --runtime-dir requires a directory argument" >&2
        exit 1
      fi
      RUNTIME_DIR="$2"
      shift 2
      ;;
    -h|--help)
      cat <<USAGE
Usage: bash mac-app/build_app.sh [--standalone|--no-standalone] [--runtime-dir <dir>] [output_app_path]
USAGE
      exit 0
      ;;
    *)
      POSITIONAL_OUTPUT="$1"
      shift
      ;;
  esac
done

OUTPUT_APP="${POSITIONAL_OUTPUT:-${ECHOBEAN_APP_OUTPUT:-$REPO_ROOT/dist/Echooooo.app}}"
OUTPUT_DIR="$(dirname "$OUTPUT_APP")"

EMBED_RUNTIME=0
if [[ "$STANDALONE_FLAG" == "yes" ]]; then
  if [[ ! -x "$RUNTIME_DIR/echobean-backend" ]]; then
    echo "Error: --standalone specified, but bundled runtime not found at $RUNTIME_DIR/echobean-backend" >&2
    echo "Run: bash mac-app/build_runtime.sh" >&2
    exit 1
  fi
  EMBED_RUNTIME=1
elif [[ "$STANDALONE_FLAG" == "no" ]]; then
  EMBED_RUNTIME=0
elif [[ "${ECHOBEAN_EMBED_RUNTIME:-0}" == "1" ]]; then
  if [[ ! -x "$RUNTIME_DIR/echobean-backend" ]]; then
    echo "Error: ECHOBEAN_EMBED_RUNTIME=1 set, but bundled runtime not found at $RUNTIME_DIR/echobean-backend" >&2
    exit 1
  fi
  EMBED_RUNTIME=1
elif [[ -x "$RUNTIME_DIR/echobean-backend" ]]; then
  EMBED_RUNTIME=1
fi

PYTHON_BIN="$REPO_ROOT/.venv/bin/python"
if [[ ! -x "$PYTHON_BIN" ]]; then
  PYTHON_BIN="$HOME/miniforge3/bin/python"
fi

echo "==> [1/4] Building SwiftPM release binary..."
cd "$PKG_DIR"
swift build -c release
BIN_PATH="$(swift build -c release --show-bin-path)/EchoBeanMac"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "Error: compiled binary not found at $BIN_PATH" >&2
  exit 1
fi

echo "==> [2/4] Generating AppIcon.icns..."
TMP_ICON_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_ICON_DIR"' EXIT
ICONSET_DIR="$TMP_ICON_DIR/AppIcon.iconset"
ICNS_PATH="$TMP_ICON_DIR/AppIcon.icns"

"$PYTHON_BIN" "$SCRIPT_DIR/generate_icon.py" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH"

echo "==> [3/4] Assembling bundle at $OUTPUT_APP (standalone=$EMBED_RUNTIME)..."
rm -rf "$OUTPUT_APP"
mkdir -p "$OUTPUT_DIR"
mkdir -p "$OUTPUT_APP/Contents/MacOS"
mkdir -p "$OUTPUT_APP/Contents/Resources"

cp "$BIN_PATH" "$OUTPUT_APP/Contents/MacOS/EchoBeanMac"
chmod +x "$OUTPUT_APP/Contents/MacOS/EchoBeanMac"
cp "$ICNS_PATH" "$OUTPUT_APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$OUTPUT_APP/Contents/PkgInfo"

if [[ "$EMBED_RUNTIME" -eq 1 ]]; then
  echo "    Embedding self-contained backend runtime from $RUNTIME_DIR..."
  ditto "$RUNTIME_DIR" "$OUTPUT_APP/Contents/Resources/backend-runtime"
  chmod +x "$OUTPUT_APP/Contents/Resources/backend-runtime/echobean-backend"
  if [[ -x "$OUTPUT_APP/Contents/Resources/backend-runtime/bin/ffmpeg" ]]; then
    chmod +x "$OUTPUT_APP/Contents/Resources/backend-runtime/bin/ffmpeg"
  fi
  if [[ -d "$REPO_ROOT/docs" ]]; then
    mkdir -p "$OUTPUT_APP/Contents/Resources/docs"
    cp "$REPO_ROOT/docs/"*.md "$OUTPUT_APP/Contents/Resources/docs/" 2>/dev/null || true
  fi
  REPO_PLIST_BLOCK=""
else
  REPO_PLIST_BLOCK="    <key>EchoBeanRepoPath</key>
    <string>$REPO_ROOT</string>"
fi

cat > "$OUTPUT_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>Echooooo</string>
    <key>CFBundleExecutable</key>
    <string>EchoBeanMac</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.echobean.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Echooooo</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.5.0</string>
    <key>CFBundleVersion</key>
    <string>150</string>
${REPO_PLIST_BLOCK}
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Echooooo 需要访问局域网以发现 iPhone 端设备并连接本地转录服务。</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Echooooo 需要使用您的麦克风来录制本地语音并自动转为文字笔记。</string>
</dict>
</plist>
PLIST

echo "==> [4/4] Ad-hoc codesigning $OUTPUT_APP..."
if [[ "$EMBED_RUNTIME" -eq 1 ]]; then
  RUNTIME_DEST="$OUTPUT_APP/Contents/Resources/backend-runtime"
  # Sign nested shared libraries & standalone binaries before sealing the outer app bundle
  find "$RUNTIME_DEST" -type f \( -name "*.dylib" -o -name "*.so" \) -print0 | while IFS= read -r -d '' lib_file; do
    codesign --force --sign - "$lib_file" >/dev/null
  done
  if [[ -f "$RUNTIME_DEST/bin/ffmpeg" ]]; then
    codesign --force --sign - "$RUNTIME_DEST/bin/ffmpeg" >/dev/null
  fi
  codesign --force --sign - "$RUNTIME_DEST/echobean-backend" >/dev/null
fi

codesign --force --deep --sign - "$OUTPUT_APP"
codesign --verify --deep --strict "$OUTPUT_APP"

echo "Done! Built and signed: $OUTPUT_APP"
