#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PKG_DIR="$SCRIPT_DIR/EchoBeanMac"

STANDALONE_FLAG=""
RUNTIME_DIR="${ECHOBEAN_RUNTIME_DIR:-$REPO_ROOT/dist/backend-runtime}"
SIGN_IDENTITY="${MACOS_SIGN_IDENTITY:-}"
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
    --sign-identity)
      if [[ $# -lt 2 ]]; then
        echo "Error: --sign-identity requires a signing identity argument" >&2
        exit 1
      fi
      SIGN_IDENTITY="$2"
      shift 2
      ;;
    -h|--help)
      cat <<USAGE
Usage: bash mac-app/build_app.sh [--standalone|--no-standalone] [--runtime-dir <dir>] [--sign-identity "<Developer ID Application: ...>"] [output_app_path]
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
if [[ "$OUTPUT_APP" != /* ]]; then
  OUTPUT_APP="$PWD/$OUTPUT_APP"
fi
OUTPUT_DIR="$(dirname "$OUTPUT_APP")"

# Read single version truth from root VERSION (fallback 1.6.1)
APP_VERSION="1.6.1"
if [[ -f "$REPO_ROOT/VERSION" ]]; then
  RAW_VERSION="$(tr -d '[:space:]' < "$REPO_ROOT/VERSION")"
  if [[ -n "$RAW_VERSION" ]]; then
    APP_VERSION="$RAW_VERSION"
  fi
fi

APP_VERSION_CORE="${APP_VERSION%%-*}"
IFS='.' read -r V_MAJOR V_MINOR V_PATCH <<< "$APP_VERSION_CORE"
V_MAJOR="${V_MAJOR:-1}"
V_MINOR="${V_MINOR:-6}"
V_PATCH="${V_PATCH:-0}"
if [[ "$V_MINOR" -lt 10 && "$V_PATCH" -lt 10 ]]; then
  APP_BUILD="$((10#$V_MAJOR * 100 + 10#$V_MINOR * 10 + 10#$V_PATCH))"
else
  APP_BUILD="$(printf '%d%02d%02d' "$((10#$V_MAJOR))" "$((10#$V_MINOR))" "$((10#$V_PATCH))")"
fi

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

PYTHON_BIN="${ECHOBEAN_PYTHON:-}"
if [[ -z "$PYTHON_BIN" ]]; then
  if [[ -x "$REPO_ROOT/.venv/bin/python" ]]; then
    PYTHON_BIN="$REPO_ROOT/.venv/bin/python"
  elif [[ -x "$HOME/miniforge3/bin/python" ]]; then
    PYTHON_BIN="$HOME/miniforge3/bin/python"
  elif command -v python3 >/dev/null 2>&1; then
    PYTHON_BIN="$(command -v python3)"
  else
    echo "Error: Python 3 interpreter not found." >&2
    exit 1
  fi
fi

echo "==> [1/4] Building SwiftPM release binary (v${APP_VERSION}, build ${APP_BUILD})..."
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

ASSETS_DIR="$PKG_DIR/Sources/EchoBeanMac/Resources/Assets"
if [[ -d "$ASSETS_DIR" ]]; then
  mkdir -p "$OUTPUT_APP/Contents/Resources/Assets"
  ditto "$ASSETS_DIR" "$OUTPUT_APP/Contents/Resources/Assets"
fi
BIN_DIR="$(dirname "$BIN_PATH")"
for spm_bundle in "$BIN_DIR"/*.bundle; do
  if [[ -d "$spm_bundle" ]]; then
    bundle_name="$(basename "$spm_bundle")"
    if [[ "$bundle_name" == "EchoBeanMac_EchoBeanMac.bundle" && -d "$OUTPUT_APP/Contents/Resources/Assets" ]]; then
      continue
    fi
    ditto "$spm_bundle" "$OUTPUT_APP/Contents/Resources/$bundle_name"
  fi
done

VOICE_MEMO_SHORTCUT="$REPO_ROOT/shortcuts/Echooooo_VoiceMemo_Inbox.shortcut"
if [[ -f "$VOICE_MEMO_SHORTCUT" ]]; then
  mkdir -p "$OUTPUT_APP/Contents/Resources/shortcuts"
  cp "$VOICE_MEMO_SHORTCUT" "$OUTPUT_APP/Contents/Resources/shortcuts/"
fi

PRIVACY_MANIFEST="$PKG_DIR/Resources/PrivacyInfo.xcprivacy"
if [[ -f "$PRIVACY_MANIFEST" ]]; then
  cp "$PRIVACY_MANIFEST" "$OUTPUT_APP/Contents/Resources/PrivacyInfo.xcprivacy"
else
  echo "Warning: PrivacyInfo.xcprivacy not found at $PRIVACY_MANIFEST" >&2
fi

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
    if [[ -d "$REPO_ROOT/docs/flasher" ]]; then
      ditto "$REPO_ROOT/docs/flasher" "$OUTPUT_APP/Contents/Resources/docs/flasher"
    fi
  fi
  REPO_PLIST_BLOCK=""
else
  REPO_PLIST_BLOCK="    <key>EchoBeanRepoPath</key>
    <string>$REPO_ROOT</string>"
fi

GIT_COMMIT="unknown"
if command -v git >/dev/null 2>&1 && git -C "$REPO_ROOT" rev-parse --short HEAD >/dev/null 2>&1; then
  GIT_COMMIT="$(git -C "$REPO_ROOT" rev-parse --short HEAD)"
  if [[ -n "$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null)" ]]; then
    GIT_COMMIT="${GIT_COMMIT}-dirty"
  fi
fi
BUILD_TIME="$(date '+%Y-%m-%d %H:%M')"
BUILD_MODE="$([[ "$EMBED_RUNTIME" -eq 1 ]] && echo 'standalone' || echo 'dev')"

# Read pinned Ed25519 OTA public key from UpdateTrustAnchor.swift (single source of truth)
OTA_PUBLIC_KEY=""
TRUST_ANCHOR_SWIFT="$PKG_DIR/Sources/EchoUpdater/UpdateTrustAnchor.swift"
if [[ -f "$TRUST_ANCHOR_SWIFT" ]]; then
  OTA_PUBLIC_KEY="$(sed -n 's/.*pinnedPublicKeyBase64 = "\([^"]*\)".*/\1/p' "$TRUST_ANCHOR_SWIFT" | head -n 1)"
fi
OTA_FEED_URL="${ECHOBEAN_UPDATE_FEED_URL:-https://github.com/zujianzhao4-coder/Echooooo/releases/latest/download/latest-mac.json}"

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
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>EchoGitCommit</key>
    <string>${GIT_COMMIT}</string>
    <key>EchoBuildTime</key>
    <string>${BUILD_TIME}</string>
    <key>EchoBuildMode</key>
    <string>${BUILD_MODE}</string>
    <key>EchoUpdatePublicKey</key>
    <string>${OTA_PUBLIC_KEY}</string>
    <key>EchoUpdateFeedURLs</key>
    <array>
        <string>${OTA_FEED_URL}</string>
    </array>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>CFBundleURLName</key>
            <string>com.echobean.mac.url</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>echobean</string>
            </array>
        </dict>
    </array>
${REPO_PLIST_BLOCK}
    <key>ITSAppUsesNonExemptEncryption</key>
    <false/>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>NSBonjourServices</key>
    <array>
        <string>_echobean._tcp</string>
    </array>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Echooooo Contributors. MIT License.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Echooooo 需要访问局域网以发现 iPhone 端设备并连接本地转录服务。 / Echooooo uses the local network to discover companion iPhone devices and sync with the local transcription service.</string>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>Echooooo 需要使用蓝牙以直接发现并同步 Echooooo AI 工牌的实时与离线录音。 / Echooooo uses Bluetooth to discover and sync live or offline recordings from Echooooo AI Passport hardware.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>Echooooo 需要使用您的麦克风来录制本地语音并自动转为文字笔记。 / Echooooo uses your microphone to record local voice memos and transcribe them automatically into notes.</string>
</dict>
</plist>
PLIST

MAC_ENTITLEMENTS="$SCRIPT_DIR/entitlements/EchoBeanMac.entitlements"
BACKEND_ENTITLEMENTS="$SCRIPT_DIR/entitlements/BackendRuntime.entitlements"

sign_nested_runtime_macho() {
  local runtime_dest="$1"
  local identity="$2"
  local hardened="$3"

  find "$runtime_dest" -type f ! -path "$runtime_dest/echobean-backend" -print0 | while IFS= read -r -d '' candidate; do
    case "$candidate" in
      *.dylib|*.so)
        if [[ "$hardened" -eq 1 ]]; then
          codesign --force --options runtime --timestamp --sign "$identity" "$candidate" >/dev/null
        else
          codesign --force --sign - "$candidate" >/dev/null
        fi
        ;;
      *)
        if [[ -x "$candidate" ]] && file -b "$candidate" 2>/dev/null | grep -q "Mach-O"; then
          if [[ "$hardened" -eq 1 ]]; then
            codesign --force --options runtime --timestamp --sign "$identity" "$candidate" >/dev/null
          else
            codesign --force --sign - "$candidate" >/dev/null
          fi
        fi
        ;;
    esac
  done
}

if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "==> [4/4] Inside-out Hardened Runtime codesigning $OUTPUT_APP with '$SIGN_IDENTITY'..."
  if [[ ! -f "$MAC_ENTITLEMENTS" || ! -f "$BACKEND_ENTITLEMENTS" ]]; then
    echo "Error: macOS entitlement files missing under $SCRIPT_DIR/entitlements/" >&2
    exit 1
  fi
  if [[ "$EMBED_RUNTIME" -eq 1 ]]; then
    RUNTIME_DEST="$OUTPUT_APP/Contents/Resources/backend-runtime"
    sign_nested_runtime_macho "$RUNTIME_DEST" "$SIGN_IDENTITY" 1
    codesign --force --options runtime --timestamp \
      --entitlements "$BACKEND_ENTITLEMENTS" \
      --sign "$SIGN_IDENTITY" \
      "$RUNTIME_DEST/echobean-backend"
  fi
  codesign --force --options runtime --timestamp \
    --entitlements "$MAC_ENTITLEMENTS" \
    --sign "$SIGN_IDENTITY" \
    "$OUTPUT_APP/Contents/MacOS/EchoBeanMac"
  codesign --force --options runtime --timestamp \
    --entitlements "$MAC_ENTITLEMENTS" \
    --sign "$SIGN_IDENTITY" \
    "$OUTPUT_APP"
  codesign --verify --deep --strict --verbose=2 "$OUTPUT_APP"
else
  echo "==> [4/4] Inside-out ad-hoc codesigning $OUTPUT_APP ($0 local build)..."
  if [[ "$EMBED_RUNTIME" -eq 1 ]]; then
    RUNTIME_DEST="$OUTPUT_APP/Contents/Resources/backend-runtime"
    sign_nested_runtime_macho "$RUNTIME_DEST" "-" 0
    codesign --force --sign - "$RUNTIME_DEST/echobean-backend" >/dev/null
  fi
  codesign --force --sign - "$OUTPUT_APP/Contents/MacOS/EchoBeanMac" >/dev/null
  codesign --force --sign - "$OUTPUT_APP"
  codesign --verify --deep --strict "$OUTPUT_APP"
fi

if [[ "$OUTPUT_DIR" == "$REPO_ROOT/dist" ]]; then
  touch "$OUTPUT_DIR/.metadata_never_index" 2>/dev/null || true
fi

echo "Done! Built and signed: $OUTPUT_APP (v${APP_VERSION}, build ${APP_BUILD}, ${GIT_COMMIT}, ${BUILD_MODE})"
