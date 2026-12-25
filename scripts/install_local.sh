#!/usr/bin/env bash
# Single-canonical-copy local installer for Echooooo on macOS.
# Always installs ONLY to /Applications/Echooooo.app, removes & unregisters duplicate
# local bundles (e.g. ~/Applications/Echooooo.app, dist/Echooooo.app), restarts both
# the Mac app and backend cleanly, and verifies /api/health.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CANONICAL_APP="/Applications/Echooooo.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

STANDALONE=0
LAUNCH=1
CHECK_DUPES_ONLY=0
KEEP_DIST=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --standalone) STANDALONE=1; shift ;;
    --no-launch) LAUNCH=0; shift ;;
    --check-dupes) CHECK_DUPES_ONLY=1; shift ;;
    --keep-dist) KEEP_DIST=1; shift ;;
    -h|--help)
      cat <<USAGE
Usage: bash scripts/install_local.sh [options]
  --standalone    Embed bundled backend runtime (rebuilds dist/backend-runtime first)
  --no-launch     Do not launch $CANONICAL_APP after installing
  --keep-dist     Keep dist/Echooooo.app after install (otherwise removed to avoid Spotlight dupes)
  --check-dupes   Only print all Echooooo.app copies found on this Mac
USAGE
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

list_app_copies() {
  local found=()
  local candidate
  for candidate in \
    "/Applications/Echooooo.app" \
    "$HOME/Applications/Echooooo.app" \
    "$HOME/Desktop/Echooooo.app" \
    "$HOME/Downloads/Echooooo.app" \
    "$REPO_ROOT/dist/Echooooo.app"; do
    if [[ -e "$candidate" ]]; then
      found+=("$candidate")
    fi
  done
  if command -v mdfind >/dev/null 2>&1; then
    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      [[ "$line" == *"/DerivedData/"* ]] && continue
      [[ "$line" == *"/CoreSimulator/"* ]] && continue
      [[ "$line" == *"/.Trash/"* ]] && continue
      local seen=0
      for existing in "${found[@]:-}"; do
        [[ "$existing" == "$line" ]] && seen=1 && break
      done
      [[ "$seen" -eq 0 ]] && found+=("$line")
    done < <(mdfind 'kMDItemContentType == "com.apple.application-bundle" && kMDItemFSName == "Echooooo.app"c' 2>/dev/null || true)
  fi
  if [[ ${#found[@]} -eq 0 ]]; then
    echo "  (none found)"
    return 0
  fi
  for p in "${found[@]}"; do
    local ver build commit mode tag=""
    ver="$(defaults read "$p/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo '?')"
    build="$(defaults read "$p/Contents/Info.plist" CFBundleVersion 2>/dev/null || echo '?')"
    commit="$(defaults read "$p/Contents/Info.plist" EchoGitCommit 2>/dev/null || echo '-')"
    mode="$(defaults read "$p/Contents/Info.plist" EchoBuildMode 2>/dev/null || echo '-')"
    [[ "$p" == "$CANONICAL_APP" ]] && tag=" [CANONICAL]"
    echo "  - $p  (v${ver} build ${build}, ${commit}, ${mode})${tag}"
  done
}

if [[ "$CHECK_DUPES_ONLY" -eq 1 ]]; then
  echo "Installed Echooooo.app copies (excluding DerivedData/CoreSimulator):"
  list_app_copies
  exit 0
fi

PYTHON_BIN="${ECHOBEAN_PYTHON:-}"
if [[ -z "$PYTHON_BIN" ]]; then
  if [[ -x "$REPO_ROOT/.venv/bin/python" ]]; then
    PYTHON_BIN="$REPO_ROOT/.venv/bin/python"
  elif [[ -x "$HOME/miniforge3/bin/python" ]]; then
    PYTHON_BIN="$HOME/miniforge3/bin/python"
  else
    PYTHON_BIN="python3"
  fi
fi

echo "==> [1/6] Syncing version metadata from VERSION..."
"$PYTHON_BIN" "$REPO_ROOT/scripts/sync_version.py"

if [[ "$STANDALONE" -eq 1 ]]; then
  echo "==> [2/6] Rebuilding standalone backend runtime..."
  bash "$REPO_ROOT/mac-app/build_runtime.sh"
  BUILD_ARGS=(--standalone)
else
  echo "==> [2/6] Using live workspace backend (--no-standalone, avoids stale bundled runtime)..."
  BUILD_ARGS=(--no-standalone)
fi

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/echobean-stage.XXXXXX")"
trap 'rm -rf "$STAGE_DIR"' EXIT
STAGE_APP="$STAGE_DIR/Echooooo.app"

echo "==> [3/6] Building release app bundle into staging directory..."
bash "$REPO_ROOT/mac-app/build_app.sh" "${BUILD_ARGS[@]}" "$STAGE_APP"

echo "==> [4/6] Stopping running Echooooo app and local backend..."
pkill -TERM -f 'Echooooo\.app/Contents/MacOS/EchoBeanMac' 2>/dev/null || true
pkill -TERM -f 'EchoBeanMac$' 2>/dev/null || true
pkill -TERM -f 'python.* -m backend([[:space:]]|$)' 2>/dev/null || true
pkill -TERM -f 'backend-runtime/echobean-backend' 2>/dev/null || true
for _ in 1 2 3 4 5 6 7 8 9 10; do
  if ! pgrep -f 'Echooooo\.app/Contents/MacOS/EchoBeanMac' >/dev/null 2>&1 \
     && ! pgrep -f 'EchoBeanMac$' >/dev/null 2>&1 \
     && ! pgrep -f 'python.* -m backend([[:space:]]|$)' >/dev/null 2>&1 \
     && ! pgrep -f 'backend-runtime/echobean-backend' >/dev/null 2>&1; then
    break
  fi
  sleep 0.3
done
pkill -KILL -f 'Echooooo\.app/Contents/MacOS/EchoBeanMac' 2>/dev/null || true
pkill -KILL -f 'EchoBeanMac$' 2>/dev/null || true
pkill -KILL -f 'python.* -m backend([[:space:]]|$)' 2>/dev/null || true
pkill -KILL -f 'backend-runtime/echobean-backend' 2>/dev/null || true

echo "==> [5/6] Installing to $CANONICAL_APP and removing duplicate copies..."
if [[ -d "$CANONICAL_APP" ]]; then
  echo "    Syncing in place to preserve bundle inode & TCC continuity: $CANONICAL_APP"
  rm -rf "$CANONICAL_APP/Contents/_CodeSignature"
  mkdir -p "$CANONICAL_APP/Contents"
  rsync -a --delete "$STAGE_APP/Contents/" "$CANONICAL_APP/Contents/"
else
  if ! mv "$STAGE_APP" "$CANONICAL_APP"; then
    echo "Error: failed to install into $CANONICAL_APP" >&2
    exit 1
  fi
fi
xattr -d com.apple.FinderInfo "$CANONICAL_APP" 2>/dev/null || true
xattr -dr com.apple.quarantine "$CANONICAL_APP" 2>/dev/null || true
codesign --verify --deep --strict "$CANONICAL_APP"
echo "    Signature diagnostics:"
codesign -dv -r- "$CANONICAL_APP" 2>&1 | grep -E '^(Identifier|Authority|TeamIdentifier|Signature|designated)' | sed 's/^/      /' || true

# Exclude dist/ and Xcode DerivedData/ from Spotlight so build artifacts never pollute search
if [[ -d "$REPO_ROOT/dist" ]]; then
  touch "$REPO_ROOT/dist/.metadata_never_index" 2>/dev/null || true
fi
DD_ROOT="$HOME/Library/Developer/Xcode/DerivedData"
if [[ -d "$DD_ROOT" ]]; then
  touch "$DD_ROOT/.metadata_never_index" 2>/dev/null || true
  # Keep only the newest EchoBean-* DerivedData directory
  dd_idx=0
  while IFS= read -r dd_dir; do
    [[ -z "$dd_dir" || ! -d "$dd_dir" ]] && continue
    dd_idx=$((dd_idx + 1))
    if [[ "$dd_idx" -gt 1 ]]; then
      echo "    Pruning old DerivedData cache: $dd_dir"
      if [[ -x "$LSREGISTER" ]]; then
        find "$dd_dir" -name '*.app' -maxdepth 5 -exec "$LSREGISTER" -u {} \; 2>/dev/null || true
      fi
      rm -rf "$dd_dir"
    fi
  done < <(ls -dt "$DD_ROOT"/EchoBean-* 2>/dev/null || true)
fi

if [[ "$KEEP_DIST" -eq 0 && -d "$REPO_ROOT/dist" ]]; then
  rm -rf "$REPO_ROOT/dist"/Echooooo-*.dmg "$REPO_ROOT/dist"/Echooooo-*.dmg.sha256 "$REPO_ROOT/dist"/Echooooo-*.zip 2>/dev/null || true
fi

DUPE_CANDIDATES=(
  "$HOME/Applications/Echooooo.app"
  "$HOME/Desktop/Echooooo.app"
  "$HOME/Downloads/Echooooo.app"
)
if [[ "$KEEP_DIST" -eq 0 ]]; then
  DUPE_CANDIDATES+=("$REPO_ROOT/dist/Echooooo.app")
fi

for dup in "${DUPE_CANDIDATES[@]}"; do
  if [[ -e "$dup" && "$dup" != "$CANONICAL_APP" ]]; then
    old_ver="$(defaults read "$dup/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo '?')"
    echo "    Removing duplicate: $dup (v${old_ver})"
    if [[ -x "$LSREGISTER" ]]; then
      "$LSREGISTER" -u "$dup" >/dev/null 2>&1 || true
    fi
    rm -rf "$dup"
  fi
done

if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -f "$CANONICAL_APP" >/dev/null 2>&1 || true
fi

INSTALLED_VER="$(defaults read "$CANONICAL_APP/Contents/Info.plist" CFBundleShortVersionString)"
INSTALLED_BUILD="$(defaults read "$CANONICAL_APP/Contents/Info.plist" CFBundleVersion)"
INSTALLED_COMMIT="$(defaults read "$CANONICAL_APP/Contents/Info.plist" EchoGitCommit 2>/dev/null || echo 'unknown')"
echo "    Installed: $CANONICAL_APP (v${INSTALLED_VER}, build ${INSTALLED_BUILD}, ${INSTALLED_COMMIT})"

if [[ "$LAUNCH" -eq 1 ]]; then
  echo "==> [6/6] Launching $CANONICAL_APP and verifying backend health..."
  DURABLE_TMPDIR="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || echo /tmp)"
  if [[ -z "$DURABLE_TMPDIR" || ! -d "$DURABLE_TMPDIR" ]]; then
    DURABLE_TMPDIR="/tmp"
  fi
  env -u TEMP -u TMP TMPDIR="$DURABLE_TMPDIR" open "$CANONICAL_APP"
  HEALTH_OK=0
  for _ in $(seq 1 30); do
    for port in 8765 8766 8767 8768 8769; do
      body="$(curl -sf "http://127.0.0.1:${port}/api/health" 2>/dev/null || true)"
      if [[ -n "$body" ]] && echo "$body" | grep -q '"asr_mode"'; then
        echo "    Echooooo backend healthy on port ${port}: $(echo "$body" | head -c 240)"
        HEALTH_OK=1
        break 2
      fi
    done
    sleep 0.5
  done
  if [[ "$HEALTH_OK" -eq 0 ]]; then
    echo "    Note: backend did not respond on 8765-8769 within 15s (it may still be initializing)."
  fi
else
  echo "==> [6/6] Skipping launch (--no-launch)."
fi

echo ""
echo "Remaining Echooooo.app copies on this Mac:"
list_app_copies
