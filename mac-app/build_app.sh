#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PKG_DIR="$SCRIPT_DIR/EchoBeanMac"

OUTPUT_APP="${1:-${ECHOBEAN_APP_OUTPUT:-$REPO_ROOT/dist/录音豆.app}}"
OUTPUT_DIR="$(dirname "$OUTPUT_APP")"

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

echo "==> [3/4] Assembling bundle at $OUTPUT_APP..."
rm -rf "$OUTPUT_APP"
mkdir -p "$OUTPUT_DIR"
mkdir -p "$OUTPUT_APP/Contents/MacOS"
mkdir -p "$OUTPUT_APP/Contents/Resources"

cp "$BIN_PATH" "$OUTPUT_APP/Contents/MacOS/EchoBeanMac"
chmod +x "$OUTPUT_APP/Contents/MacOS/EchoBeanMac"
cp "$ICNS_PATH" "$OUTPUT_APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$OUTPUT_APP/Contents/PkgInfo"

cat > "$OUTPUT_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>录音豆</string>
    <key>CFBundleExecutable</key>
    <string>EchoBeanMac</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.echobean.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>录音豆</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>EchoBeanRepoPath</key>
    <string>$REPO_ROOT</string>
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
    <string>录音豆需要访问局域网以发现 iPhone 端设备并连接本地转录服务。</string>
</dict>
</plist>
PLIST

echo "==> [4/4] Ad-hoc codesigning $OUTPUT_APP..."
codesign --force --deep --sign - "$OUTPUT_APP"
codesign --verify --deep --strict "$OUTPUT_APP"

echo "Done! Built and signed: $OUTPUT_APP"
