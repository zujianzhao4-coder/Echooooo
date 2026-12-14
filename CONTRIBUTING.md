# Contributing to Echooooo

Thank you for helping make **Echooooo** better! Echooooo is a local-first personal voice and video knowledge base built around open hardware, zero-cost local speech recognition, and transparent knowledge exports.

Before opening a pull request, please review our [Architecture Overview](docs/ARCHITECTURE.md), [API Contract](docs/API_CONTRACT.md), and [Security Policy](SECURITY.md).

---

## Development Setup

### Prerequisites
- **macOS 14+ (Apple Silicon recommended)** for native Mac app builds (`CommandLineTools` or Xcode 15+, Swift 5.10+)
- **Python 3.12+** (project `.venv/` or `~/miniforge3/bin/python`)
- **ffmpeg** (`brew install ffmpeg` on macOS, `apt-get install ffmpeg` on Ubuntu)
- *(Optional)* **PlatformIO** or **ESP-IDF v5.2+** for ESP32 / FoloToy AI Passport firmware builds

### 1. Python Backend & Dependencies

```bash
python3 -m venv .venv
source .venv/bin/activate
python -m pip install --upgrade pip
pip install fastapi uvicorn httpx numpy sherpa-onnx onnxruntime \
  pydantic python-multipart websockets yt-dlp pytest pillow
```

Start the local FastAPI backend (listens on `127.0.0.1:8765` with Bonjour `_echobean._tcp` discovery):

```bash
python -m backend
```

### 2. Native macOS App (`Echooooo.app`) & iOS Core Package

```bash
# Build EchoooooMac SwiftPM target
swift build --package-path mac-app/EchoBeanMac

# Run EchoBeanCore unit tests (VAD, URL scheme parsing, offline queue)
swift test --package-path ios/EchoBeanCore

# Assemble development .app bundle
bash mac-app/build_app.sh && open dist/Echooooo.app

# Assemble full standalone DMG (bundles PyInstaller runtime + ffmpeg)
bash mac-app/build_dmg.sh
```

### 3. Hardware End-to-End Simulator

Verify ESP32 PCM16 chunk ingestion, FoloToy AI Passport 120ms IMA-ADPCM WebSocket streaming, Plaud `safe_to_delete` acknowledgement, and Watch Folder SHA-256 deduplication without physical boards:

```bash
# Start backend in another terminal, then run:
python3 scripts/simulate_hardware.py --mode all
python3 scripts/simulate_hardware.py --mode folotoy
```

---

## Testing & Verification

Run the automated test suite and syntax checks locally before pushing:

```bash
# Backend end-to-end tests
python -m pytest -v tests/test_backend_e2e.py

# Swift core unit tests
swift test --package-path ios/EchoBeanCore

# Python bytecode check
python -m compileall -q backend adapters scripts tests

# JSON config schema sanity check
python -m json.tool config.example.json >/dev/null
```

If you are developing on Linux where macOS `say` / `dns-sd` are unavailable, CI runs the portable subset automatically (see [`.github/workflows/ci.yml`](.github/workflows/ci.yml)).

---

## Branch & Pull Request Guidelines

1. **Branch naming**: Use descriptive topic branches (e.g., `feat/folotoy-oled-status`, `fix/watch-folder-retry`, `docs/esp32-wiring`).
2. **Commit messages**: Follow concise [Conventional Commits](https://www.conventionalcommits.org/) style matching existing history:
   - `feat(mac-app): ...`
   - `fix(backend): ...`
   - `docs: ...`
   - `ci: ...`
3. **Keep PRs focused**: Keep diffs surgical and modular. Update relevant `docs/` files when changing API endpoints, config keys, or hardware protocols.
4. **Describe verification**: Include exact commands and observed results in your PR description.

---

## Coding Standards

- **Product-first UX**: Keep user-facing UI strings clear and jargon-free; isolate low-level engineering details (`PCM`, `ADPCM`, `WebSocket`, `rclone`, ports) inside Developer / Advanced settings.
- **Python**: Python 3.12 type annotations (`from __future__ import annotations`), atomic temp-file writes for persistent files, and thread-safe state updates.
- **Swift**: Prefer SwiftPM modularity (`Package.swift`), `Observation`/`Combine` main-actor safety, and zero paid entitlements for `ios/`.
- **Backward Compatibility**: Preserve existing `echobean://` URL schemes, `_echobean._tcp` Bonjour discovery, and legacy `~/.config/echobean` / `~/.local/share/echobean` data paths alongside `Echooooo` defaults.

---

## Strict Privacy, Security & Third-Party Licensing Rules

1. **Zero secrets or personal data in Git**: Never commit API keys (`sk-...`, `DEEPSEEK_API_KEY`, `PLAUD_API_KEY`), `pairing_token`, Wi-Fi passwords (`firmware/**/config.h`, `sdkconfig`), `.env`, personal emails, or machine-specific `/Users/<name>` paths.
2. **Zero closed-source vendor binaries**: Under the MIT license, proprietary SDK binaries (`*.framework`, `*.xcframework`, `*.aar`) must **never** be committed to this repository. Keep vendor integrations behind open adapter interfaces (see [`docs/PLAUD_ADAPTER.md`](docs/PLAUD_ADAPTER.md)).
3. **CI enforcement**: Pull requests must pass the `hygiene-and-privacy` workflow job before merging.
