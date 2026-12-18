#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

RAW_OUTPUT="${1:-${ECHOBEAN_RUNTIME_OUTPUT:-$REPO_ROOT/dist/backend-runtime}}"
mkdir -p "$(dirname "$RAW_OUTPUT")"
OUTPUT_PARENT="$(cd "$(dirname "$RAW_OUTPUT")" && pwd)"
OUTPUT_DIR="$OUTPUT_PARENT/$(basename "$RAW_OUTPUT")"

# Resolve base Python interpreter without polluting conda/system packages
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

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

VENV_DIR="$TMP_DIR/venv"
PYI_DIST="$TMP_DIR/pyi_dist"
PYI_WORK="$TMP_DIR/pyi_work"
PYI_SPEC="$TMP_DIR/pyi_spec"
SMOKE_DATA="$TMP_DIR/smoke_data"
mkdir -p "$PYI_DIST" "$PYI_WORK" "$PYI_SPEC" "$SMOKE_DATA"

echo "==> [1/5] Creating isolated build venv via $PYTHON_BIN..."
export UV_HTTP_TIMEOUT="${UV_HTTP_TIMEOUT:-300}"
export PIP_DEFAULT_TIMEOUT="${PIP_DEFAULT_TIMEOUT:-300}"

REQ_FILE="$REPO_ROOT/backend/requirements.txt"
RUNTIME_REQ_FILE="$TMP_DIR/runtime-requirements.txt"
if [[ -f "$REQ_FILE" ]]; then
  grep -Ev '^[[:space:]]*(pytest|pillow)([[:space:]=<>!~]|$)' "$REQ_FILE" > "$RUNTIME_REQ_FILE" || true
fi
FALLBACK_DEPS=(
  fastapi
  uvicorn
  httpx
  numpy
  sherpa_onnx
  onnxruntime
  pydantic
  python-multipart
  websockets
  yt-dlp
)

if command -v uv >/dev/null 2>&1; then
  uv venv --python "$PYTHON_BIN" "$VENV_DIR"
  echo "==> [2/5] Installing PyInstaller, imageio-ffmpeg, and backend deps into isolated venv..."
  if [[ -s "$RUNTIME_REQ_FILE" ]]; then
    echo "    Using dependency manifest (runtime-only): $REQ_FILE"
    uv pip install --python "$VENV_DIR/bin/python" pyinstaller imageio-ffmpeg -r "$RUNTIME_REQ_FILE"
  else
    uv pip install --python "$VENV_DIR/bin/python" pyinstaller imageio-ffmpeg "${FALLBACK_DEPS[@]}"
  fi
else
  "$PYTHON_BIN" -m venv "$VENV_DIR"
  echo "==> [2/5] Installing PyInstaller, imageio-ffmpeg, and backend deps into isolated venv..."
  "$VENV_DIR/bin/python" -m pip install --upgrade pip
  if [[ -s "$RUNTIME_REQ_FILE" ]]; then
    echo "    Using dependency manifest (runtime-only): $REQ_FILE"
    "$VENV_DIR/bin/python" -m pip install pyinstaller imageio-ffmpeg -r "$RUNTIME_REQ_FILE"
  else
    "$VENV_DIR/bin/python" -m pip install pyinstaller imageio-ffmpeg "${FALLBACK_DEPS[@]}"
  fi
fi

echo "==> [3/5] Bundling echobean-backend with PyInstaller (--onedir)..."
"$VENV_DIR/bin/pyinstaller" \
  --onedir \
  --name echobean-backend \
  --noconfirm \
  --clean \
  --distpath "$PYI_DIST" \
  --workpath "$PYI_WORK" \
  --specpath "$PYI_SPEC" \
  --paths "$REPO_ROOT" \
  --collect-all sherpa_onnx \
  --collect-all onnxruntime \
  --collect-submodules backend \
  --collect-submodules yt_dlp \
  --hidden-import adapters.watch_folder.watcher \
  --hidden-import backend.server \
  --hidden-import backend.event_bus \
  --hidden-import backend.diagnostics \
  --hidden-import backend.environment \
  --hidden-import backend.memory_ai \
  --hidden-import uvicorn.logging \
  --hidden-import uvicorn.loops.auto \
  --hidden-import uvicorn.loops.asyncio \
  --hidden-import uvicorn.protocols.http.auto \
  --hidden-import uvicorn.protocols.http.h11_impl \
  --hidden-import uvicorn.protocols.websockets.auto \
  --hidden-import uvicorn.protocols.websockets.websockets_impl \
  --hidden-import uvicorn.lifespan.on \
  --hidden-import uvicorn.lifespan.off \
  --hidden-import yt_dlp \
  "$REPO_ROOT/backend/__main__.py"

BUILT_RUNTIME="$PYI_DIST/echobean-backend"
if [[ ! -x "$BUILT_RUNTIME/echobean-backend" ]]; then
  echo "Error: PyInstaller output executable missing at $BUILT_RUNTIME/echobean-backend" >&2
  exit 1
fi

echo "==> [4/5] Assembling standalone runtime and embedded ffmpeg at $OUTPUT_DIR..."
rm -rf "$OUTPUT_DIR"
mkdir -p "$(dirname "$OUTPUT_DIR")"
cp -R "$BUILT_RUNTIME" "$OUTPUT_DIR"
mkdir -p "$OUTPUT_DIR/bin"

FFMPEG_SRC="$("$VENV_DIR/bin/python" -c 'import imageio_ffmpeg; print(imageio_ffmpeg.get_ffmpeg_exe())')"
if [[ -z "$FFMPEG_SRC" || ! -f "$FFMPEG_SRC" ]]; then
  echo "Error: failed to locate imageio-ffmpeg binary." >&2
  exit 1
fi
cp "$FFMPEG_SRC" "$OUTPUT_DIR/bin/ffmpeg"
chmod +x "$OUTPUT_DIR/bin/ffmpeg"
chmod +x "$OUTPUT_DIR/echobean-backend"

echo "==> [5/5] Verifying dylib independence & smoke-testing echobean-backend..."
OTOOL_FFMPEG="$(otool -L "$OUTPUT_DIR/bin/ffmpeg")"
echo "$OTOOL_FFMPEG"
if echo "$OTOOL_FFMPEG" | grep -qE '/opt/homebrew|/usr/local/Cellar|/usr/local/opt'; then
  echo "Error: bundled ffmpeg depends on Homebrew dylibs!" >&2
  exit 1
fi

OTOOL_EXEC="$(otool -L "$OUTPUT_DIR/echobean-backend")"
if echo "$OTOOL_EXEC" | grep -qE '/opt/homebrew|/usr/local/Cellar|/usr/local/opt'; then
  echo "Error: echobean-backend executable depends on Homebrew dylibs!" >&2
  echo "$OTOOL_EXEC" >&2
  exit 1
fi

LEAKED_LIBS=()
while IFS= read -r -d '' libfile; do
  if otool -L "$libfile" 2>/dev/null | grep -qE '/opt/homebrew|/usr/local/Cellar|/usr/local/opt'; then
    LEAKED_LIBS+=("$libfile")
  fi
done < <(find "$OUTPUT_DIR" -type f \( -name '*.dylib' -o -name '*.so' \) -print0)
if [[ ${#LEAKED_LIBS[@]} -gt 0 ]]; then
  echo "Error: bundled native libraries depend on Homebrew dylibs:" >&2
  printf '  - %s\n' "${LEAKED_LIBS[@]}" >&2
  exit 1
fi

# Pick a free TCP port for isolated smoke launch
SMOKE_PORT="$("$VENV_DIR/bin/python" -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')"

env -i \
  HOME="$TMP_DIR" \
  PATH="$OUTPUT_DIR/bin:/usr/bin:/bin" \
  LANG="en_US.UTF-8" \
  LC_ALL="en_US.UTF-8" \
  PYTHONUNBUFFERED="1" \
  ECHOBEAN_HOST="127.0.0.1" \
  ECHOBEAN_PORT="$SMOKE_PORT" \
  ECHOBEAN_DATA_DIR="$SMOKE_DATA" \
  ECHOBEAN_DISABLE_BONJOUR="1" \
  ECHOBEAN_DISABLE_LOCAL_LLM_PROBE="1" \
  ECHOBEAN_RUNTIME_MODE="bundled" \
  ECHOBEAN_BUNDLED_BIN_DIR="$OUTPUT_DIR/bin" \
  "$OUTPUT_DIR/echobean-backend" >"$TMP_DIR/smoke.log" 2>&1 &
SMOKE_PID=$!

cleanup_smoke() {
  if kill -0 "$SMOKE_PID" 2>/dev/null; then
    kill -TERM "$SMOKE_PID" 2>/dev/null || true
    wait "$SMOKE_PID" 2>/dev/null || true
  fi
}
trap 'cleanup_smoke; rm -rf "$TMP_DIR"' EXIT

READY=0
for _ in $(seq 1 60); do
  if ! kill -0 "$SMOKE_PID" 2>/dev/null; then
    echo "Error: echobean-backend exited prematurely during smoke check:" >&2
    cat "$TMP_DIR/smoke.log" >&2 || true
    exit 1
  fi
  if curl -fsS --noproxy '*' --max-time 3 "http://127.0.0.1:$SMOKE_PORT/api/health" >"$TMP_DIR/health.json" 2>/dev/null; then
    READY=1
    break
  fi
  sleep 0.5
done

if [[ "$READY" -ne 1 ]]; then
  echo "Error: echobean-backend failed to answer /api/health within 30s:" >&2
  cat "$TMP_DIR/smoke.log" >&2 || true
  exit 1
fi

"$VENV_DIR/bin/python" - "$TMP_DIR/health.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data.get("service") == "echobean-backend", f"Unexpected service: {data}"
assert data.get("ffmpeg_ready") is True, f"Bundled ffmpeg not detected: {data}"
assert data.get("yt_dlp_ready") is True, f"Bundled yt_dlp not detected: {data}"
print("Smoke health OK:", json.dumps({
    "service": data.get("service"),
    "version": data.get("version"),
    "ffmpeg_ready": data.get("ffmpeg_ready"),
    "yt_dlp_ready": data.get("yt_dlp_ready"),
    "yt_dlp_mode": data.get("yt_dlp_mode"),
    "asr_engine": data.get("asr_engine"),
}, ensure_ascii=False))
PY

cleanup_smoke
echo "Done! Self-contained runtime ready at: $OUTPUT_DIR ($(du -sh "$OUTPUT_DIR" | awk '{print $1}'))"
