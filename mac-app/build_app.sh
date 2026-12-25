#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PKG_DIR="$SCRIPT_DIR/EchoBeanMac"

STANDALONE_FLAG=""
ADHOC_FLAG=0
CLEAN_FLAG=0
RUNTIME_DIR="${ECHOBEAN_RUNTIME_DIR:-$REPO_ROOT/dist/backend-runtime}"
SIGN_IDENTITY="${ECHOBEAN_CODESIGN_IDENTITY:-${MACOS_SIGN_IDENTITY:-}}"
SIGN_IDENTITY_HASH=""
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
    --adhoc)
      ADHOC_FLAG=1
      shift
      ;;
    --clean)
      CLEAN_FLAG=1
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
Usage: bash mac-app/build_app.sh [--standalone|--no-standalone] [--adhoc] [--clean] [--runtime-dir <dir>] [--sign-identity "<identity>"] [output_app_path]

Options:
  --standalone          Require and embed backend-runtime from --runtime-dir
  --no-standalone       Build dev bundle without embedded backend-runtime
  --adhoc               Force \$0 ad-hoc signing (skip keychain auto-discovery)
  --clean               Remove and recreate output bundle instead of in-place update
  --runtime-dir <dir>   Override backend-runtime directory (default: dist/backend-runtime)
  --sign-identity <id>  Explicit codesign identity or SHA-1 (env: ECHOBEAN_CODESIGN_IDENTITY / MACOS_SIGN_IDENTITY; default: auto-discover Developer ID / Apple Development, else ad-hoc)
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
APP_BUILD="$((10#$V_MAJOR * 10000 + 10#$V_MINOR * 100 + 10#$V_PATCH))"

EMBED_RUNTIME=0
REUSE_EXISTING_RUNTIME=0
EFFECTIVE_RUNTIME_DIR="$RUNTIME_DIR"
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
elif [[ "$CLEAN_FLAG" -eq 0 && -x "$OUTPUT_APP/Contents/Resources/backend-runtime/echobean-backend" ]]; then
  EMBED_RUNTIME=1
  REUSE_EXISTING_RUNTIME=1
  EFFECTIVE_RUNTIME_DIR="$OUTPUT_APP/Contents/Resources/backend-runtime"
  echo "==> Reusing embedded backend-runtime from existing $OUTPUT_APP"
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
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT
ICONSET_DIR="$WORK_DIR/AppIcon.iconset"
ICNS_PATH="$WORK_DIR/AppIcon.icns"
STAGE_APP="$WORK_DIR/Echooooo.app"

"$PYTHON_BIN" "$SCRIPT_DIR/generate_icon.py" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH"

echo "==> [3/4] Assembling bundle for $OUTPUT_APP (standalone=$EMBED_RUNTIME, clean=$CLEAN_FLAG)..."
mkdir -p "$STAGE_APP/Contents/MacOS"
mkdir -p "$STAGE_APP/Contents/Resources"

cp "$BIN_PATH" "$STAGE_APP/Contents/MacOS/EchoBeanMac"
chmod +x "$STAGE_APP/Contents/MacOS/EchoBeanMac"
cp "$ICNS_PATH" "$STAGE_APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$STAGE_APP/Contents/PkgInfo"

ASSETS_DIR="$PKG_DIR/Sources/EchoBeanMac/Resources/Assets"
if [[ -d "$ASSETS_DIR" ]]; then
  mkdir -p "$STAGE_APP/Contents/Resources/Assets"
  ditto "$ASSETS_DIR" "$STAGE_APP/Contents/Resources/Assets"
fi
BIN_DIR="$(dirname "$BIN_PATH")"
for spm_bundle in "$BIN_DIR"/*.bundle; do
  if [[ -d "$spm_bundle" ]]; then
    bundle_name="$(basename "$spm_bundle")"
    if [[ "$bundle_name" == "EchoBeanMac_EchoBeanMac.bundle" && -d "$STAGE_APP/Contents/Resources/Assets" ]]; then
      continue
    fi
    ditto "$spm_bundle" "$STAGE_APP/Contents/Resources/$bundle_name"
  fi
done

VOICE_MEMO_SHORTCUT="$REPO_ROOT/shortcuts/Echooooo_VoiceMemo_Inbox.shortcut"
if [[ -f "$VOICE_MEMO_SHORTCUT" ]]; then
  mkdir -p "$STAGE_APP/Contents/Resources/shortcuts"
  cp "$VOICE_MEMO_SHORTCUT" "$STAGE_APP/Contents/Resources/shortcuts/"
fi

PRIVACY_MANIFEST="$PKG_DIR/Resources/PrivacyInfo.xcprivacy"
if [[ -f "$PRIVACY_MANIFEST" ]]; then
  cp "$PRIVACY_MANIFEST" "$STAGE_APP/Contents/Resources/PrivacyInfo.xcprivacy"
else
  echo "Warning: PrivacyInfo.xcprivacy not found at $PRIVACY_MANIFEST" >&2
fi

if [[ "$EMBED_RUNTIME" -eq 1 ]]; then
  if [[ "$REUSE_EXISTING_RUNTIME" -eq 1 ]]; then
    echo "    Reusing existing embedded backend runtime from $EFFECTIVE_RUNTIME_DIR..."
  else
    echo "    Embedding self-contained backend runtime from $EFFECTIVE_RUNTIME_DIR..."
  fi
  ditto "$EFFECTIVE_RUNTIME_DIR" "$STAGE_APP/Contents/Resources/backend-runtime"
  chmod +x "$STAGE_APP/Contents/Resources/backend-runtime/echobean-backend"
  if [[ -x "$STAGE_APP/Contents/Resources/backend-runtime/bin/ffmpeg" ]]; then
    chmod +x "$STAGE_APP/Contents/Resources/backend-runtime/bin/ffmpeg"
  fi
  if [[ -d "$REPO_ROOT/docs" ]]; then
    mkdir -p "$STAGE_APP/Contents/Resources/docs"
    cp "$REPO_ROOT/docs/"*.md "$STAGE_APP/Contents/Resources/docs/" 2>/dev/null || true
    if [[ -d "$REPO_ROOT/docs/flasher" ]]; then
      ditto "$REPO_ROOT/docs/flasher" "$STAGE_APP/Contents/Resources/docs/flasher"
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

cat > "$STAGE_APP/Contents/Info.plist" <<PLIST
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

mkdir -p "$OUTPUT_DIR"
if [[ "$CLEAN_FLAG" -eq 0 && -d "$OUTPUT_APP" ]]; then
  echo "    Syncing Contents/ in place to preserve root inode: $OUTPUT_APP"
  rm -rf "$OUTPUT_APP/Contents/_CodeSignature"
  mkdir -p "$OUTPUT_APP/Contents"
  rsync -a --delete "$STAGE_APP/Contents/" "$OUTPUT_APP/Contents/"
else
  rm -rf "$OUTPUT_APP"
  mv "$STAGE_APP" "$OUTPUT_APP"
fi

# Strip stray FinderInfo / quarantine xattrs before inside-out codesigning
xattr -d com.apple.FinderInfo "$OUTPUT_APP" 2>/dev/null || true
xattr -dr com.apple.quarantine "$OUTPUT_APP" 2>/dev/null || true

MAC_ENTITLEMENTS="$SCRIPT_DIR/entitlements/EchoBeanMac.entitlements"
BACKEND_ENTITLEMENTS="$SCRIPT_DIR/entitlements/BackendRuntime.entitlements"

discover_signing_identity() {
  if ! command -v security >/dev/null 2>&1; then
    return 0
  fi
  local identities dev_id_line apple_dev_line chosen_line
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  dev_id_line="$(printf '%s\n' "$identities" | grep -m 1 '"Developer ID Application:' || true)"
  apple_dev_line="$(printf '%s\n' "$identities" | grep -m 1 '"Apple Development:' || true)"
  if [[ -n "$dev_id_line" ]]; then
    chosen_line="$dev_id_line"
  elif [[ -n "$apple_dev_line" ]]; then
    chosen_line="$apple_dev_line"
  else
    return 0
  fi
  SIGN_IDENTITY_HASH="$(printf '%s\n' "$chosen_line" | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*\([0-9A-Fa-f]\{40\}\)[[:space:]]*".*/\1/p' | head -n 1)"
  SIGN_IDENTITY="$(printf '%s\n' "$chosen_line" | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*[0-9A-Fa-f]\{40\}[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
}

extract_cert_team_id() {
  local identity="$1"
  local identity_hash="${2:-}"
  local cert_pem=""
  local team_id=""

  if ! command -v security >/dev/null 2>&1 || ! command -v openssl >/dev/null 2>&1; then
    return 0
  fi

  local target_hash=""
  if [[ -n "$identity_hash" ]]; then
    target_hash="$identity_hash"
  elif [[ "$identity" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    target_hash="$identity"
  fi

  if [[ -n "$target_hash" ]]; then
    cert_pem="$(security find-certificate -a -Z -p 2>/dev/null | awk -v target="$(printf '%s' "$target_hash" | tr '[:lower:]' '[:upper:]')" '
      /^SHA-1 hash:/ { match_ok = (!done && toupper($3) == target); next }
      match_ok && /-----BEGIN CERTIFICATE-----/ { in_cert = 1 }
      in_cert { print }
      in_cert && /-----END CERTIFICATE-----/ { in_cert = 0; match_ok = 0; done = 1 }
    ' || true)"
  else
    cert_pem="$(security find-certificate -c "$identity" -p 2>/dev/null || true)"
  fi

  if [[ -n "$cert_pem" ]]; then
    team_id="$(printf '%s\n' "$cert_pem" | openssl x509 -noout -subject 2>/dev/null \
      | sed -nE 's/.*[^A-Za-z]OU[[:space:]]*=[[:space:]]*([A-Z0-9]{10})([^A-Za-z0-9].*|$)/\1/p' | head -n 1 || true)"
    if [[ -z "$team_id" ]]; then
      team_id="$(printf '%s\n' "$cert_pem" | openssl x509 -noout -subject -nameopt RFC2253 2>/dev/null \
        | sed -nE 's/.*[^A-Za-z]OU=([A-Z0-9]{10})([^A-Za-z0-9].*|$)/\1/p' | head -n 1 || true)"
    fi
  fi

  printf '%s' "$team_id"
}

SIGN_MODE="adhoc"
TEAM_ID=""
DESIGNATED_REQ=""
SIGN_TARGET="-"

resolve_identity_from_hash() {
  local target_hash="$1"
  if ! command -v security >/dev/null 2>&1; then
    return 0
  fi
  local upper_hash chosen_line
  upper_hash="$(printf '%s' "$target_hash" | tr '[:lower:]' '[:upper:]')"
  chosen_line="$(security find-identity -v -p codesigning 2>/dev/null | awk -v target="$upper_hash" 'toupper($2) == target { print; exit }' || true)"
  if [[ -n "$chosen_line" ]]; then
    SIGN_IDENTITY_HASH="$(printf '%s\n' "$chosen_line" | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*\([0-9A-Fa-f]\{40\}\)[[:space:]]*".*/\1/p' | head -n 1)"
    SIGN_IDENTITY="$(printf '%s\n' "$chosen_line" | sed -n 's/^[[:space:]]*[0-9]*)[[:space:]]*[0-9A-Fa-f]\{40\}[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  fi
}

if [[ "$ADHOC_FLAG" -eq 1 || "$SIGN_IDENTITY" == "-" ]]; then
  SIGN_MODE="adhoc"
  SIGN_IDENTITY="-"
  SIGN_IDENTITY_HASH=""
  SIGN_TARGET="-"
else
  if [[ -z "$SIGN_IDENTITY" ]]; then
    discover_signing_identity
  elif [[ "$SIGN_IDENTITY" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    SIGN_IDENTITY_HASH="$SIGN_IDENTITY"
    resolve_identity_from_hash "$SIGN_IDENTITY"
  fi
  if [[ -z "$SIGN_IDENTITY" ]]; then
    echo "    No valid Developer ID / Apple Development certificate found in keychain; falling back to ad-hoc."
    SIGN_MODE="adhoc"
    SIGN_IDENTITY="-"
    SIGN_TARGET="-"
  else
    SIGN_TARGET="${SIGN_IDENTITY_HASH:-$SIGN_IDENTITY}"
    case "$SIGN_IDENTITY" in
      "Developer ID Application:"*)
        SIGN_MODE="developer-id"
        TEAM_ID="$(extract_cert_team_id "$SIGN_IDENTITY" "$SIGN_IDENTITY_HASH")"
        ;;
      "Apple Development:"*)
        SIGN_MODE="apple-development"
        TEAM_ID="$(extract_cert_team_id "$SIGN_IDENTITY" "$SIGN_IDENTITY_HASH")"
        if [[ ! "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
          echo "Error: failed to extract 10-character TeamIdentifier (OU) from '$SIGN_IDENTITY'" >&2
          exit 1
        fi
        DESIGNATED_REQ="designated => identifier \"com.echobean.mac\" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.1] /* exists */ and certificate leaf[subject.OU] = \"${TEAM_ID}\""
        ;;
      *)
        SIGN_MODE="custom"
        TEAM_ID="$(extract_cert_team_id "$SIGN_IDENTITY" "$SIGN_IDENTITY_HASH")"
        ;;
    esac
  fi
fi

sign_nested_runtime_macho() {
  local runtime_dest="$1"
  local identity="$2"
  local mode="$3"
  local -a cs_flags=(--force)

  case "$mode" in
    developer-id|custom)
      cs_flags+=(--options runtime --timestamp)
      ;;
    apple-development)
      cs_flags+=(--options runtime)
      ;;
    adhoc)
      ;;
  esac

  find "$runtime_dest" -type f ! -path "$runtime_dest/echobean-backend" -print0 | while IFS= read -r -d '' candidate; do
    case "$candidate" in
      *.dylib|*.so)
        codesign "${cs_flags[@]}" --sign "$identity" "$candidate" >/dev/null
        ;;
      *)
        if [[ -x "$candidate" ]] && file -b "$candidate" 2>/dev/null | grep -q "Mach-O"; then
          codesign "${cs_flags[@]}" --sign "$identity" "$candidate" >/dev/null
        fi
        ;;
    esac
  done
}

if [[ "$SIGN_MODE" != "adhoc" ]]; then
  TEAM_LABEL="${TEAM_ID:-unknown}"
  echo "==> [4/4] Inside-out Hardened Runtime codesigning $OUTPUT_APP (mode=$SIGN_MODE, team=$TEAM_LABEL, identity='$SIGN_IDENTITY')..."
  if [[ ! -f "$MAC_ENTITLEMENTS" || ! -f "$BACKEND_ENTITLEMENTS" ]]; then
    echo "Error: macOS entitlement files missing under $SCRIPT_DIR/entitlements/" >&2
    exit 1
  fi
  BASE_CS_FLAGS=(--force --options runtime)
  if [[ "$SIGN_MODE" == "developer-id" || "$SIGN_MODE" == "custom" ]]; then
    BASE_CS_FLAGS+=(--timestamp)
  fi
  MAIN_CS_FLAGS=("${BASE_CS_FLAGS[@]}" --entitlements "$MAC_ENTITLEMENTS")
  if [[ -n "$DESIGNATED_REQ" ]]; then
    MAIN_CS_FLAGS+=(-r="$DESIGNATED_REQ")
  fi
  if [[ "$EMBED_RUNTIME" -eq 1 ]]; then
    RUNTIME_DEST="$OUTPUT_APP/Contents/Resources/backend-runtime"
    sign_nested_runtime_macho "$RUNTIME_DEST" "$SIGN_TARGET" "$SIGN_MODE"
    codesign "${BASE_CS_FLAGS[@]}" \
      --entitlements "$BACKEND_ENTITLEMENTS" \
      --sign "$SIGN_TARGET" \
      "$RUNTIME_DEST/echobean-backend"
  fi
  codesign "${MAIN_CS_FLAGS[@]}" \
    --sign "$SIGN_TARGET" \
    "$OUTPUT_APP/Contents/MacOS/EchoBeanMac"
  codesign "${MAIN_CS_FLAGS[@]}" \
    --sign "$SIGN_TARGET" \
    "$OUTPUT_APP"
  codesign --verify --deep --strict --verbose=2 "$OUTPUT_APP"
  echo "    Signing DR: $(codesign -dr - "$OUTPUT_APP" 2>&1 | grep '^designated' || echo 'unavailable')"
else
  echo "==> [4/4] Inside-out ad-hoc codesigning $OUTPUT_APP (\$0 local build)..."
  if [[ "$EMBED_RUNTIME" -eq 1 ]]; then
    RUNTIME_DEST="$OUTPUT_APP/Contents/Resources/backend-runtime"
    sign_nested_runtime_macho "$RUNTIME_DEST" "-" "adhoc"
    codesign --force --sign - "$RUNTIME_DEST/echobean-backend" >/dev/null
  fi
  codesign --force --sign - "$OUTPUT_APP/Contents/MacOS/EchoBeanMac" >/dev/null
  codesign --force --sign - "$OUTPUT_APP"
  codesign --verify --deep --strict "$OUTPUT_APP"
  echo "    Signing DR: $(codesign -dr - "$OUTPUT_APP" 2>&1 | grep '^designated' || echo 'ad-hoc')"
fi

if [[ "$OUTPUT_DIR" == "$REPO_ROOT/dist" ]]; then
  touch "$OUTPUT_DIR/.metadata_never_index" 2>/dev/null || true
fi

echo "Done! Built and signed: $OUTPUT_APP (v${APP_VERSION}, build ${APP_BUILD}, ${GIT_COMMIT}, ${BUILD_MODE}, sign=${SIGN_MODE}, team=${TEAM_ID:-not-set})"
