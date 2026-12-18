<div align="center">

<img src="docs/assets/echooooo-logo.png" width="112" height="112" alt="Echooooo Logo" />

# Echooooo

**A local-first voice, wearable hardware, and media memory studio for macOS.**

[简体中文](README.md) · **English**

[![License: MIT](https://img.shields.io/badge/License-MIT-0e8a7e.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/zujianzhao4-coder/Echooooo?color=1e2b58&label=Release)](https://github.com/zujianzhao4-coder/Echooooo/releases/latest)
[![Platform](https://img.shields.io/badge/Platform-macOS%20arm64%20%7C%20iOS%20%7C%20watchOS%20%7C%20ESP32-334155.svg)](#capture-sources--hardware)
[![CI](https://github.com/zujianzhao4-coder/Echooooo/actions/workflows/ci.yml/badge.svg)](https://github.com/zujianzhao4-coder/Echooooo/actions/workflows/ci.yml)

[Preview](#preview) · [Capture & Hardware](#capture-sources--hardware) · [ASR & Sync](#transcription-summaries--sync) · [Quickstart](#installation--quickstart) · [Architecture](#architecture) · [Build from Source](#build-from-source) · [Troubleshooting](#troubleshooting)

</div>

---

**Echooooo** (repository directory: `echo-bean`) is a local-first personal voice and media memory system for macOS. It brings together Mac microphone recordings, iPhone & Apple Watch captures, Apple Voice Memos, open-source ESP32 / FoloToy wearables, Plaud audio sync, and web/video/podcast clips into one desktop workbench — transcribing locally, rolling up multi-segment sessions with an optional glossary, and syncing structured notes to **Obsidian**, **NotebookLM**, **Feishu / Lark**, and **Google Drive**.

All recordings, transcripts, and Markdown notes stay on your own devices by default without requiring cloud accounts.

---

## Preview

<div align="center">
  <img src="docs/assets/preview_records.png" width="96%" alt="Echooooo v1.5.0 Records & Daily Summary Studio" />
</div>

| Devices & Hardware Hub | Knowledge Base Sync | Offline ASR & Privacy Settings |
| :---: | :---: | :---: |
| ![Devices View](docs/assets/preview_devices.png) | ![Sync View](docs/assets/preview_sync.png) | ![Settings View](docs/assets/preview_settings.png) |

---

## Capture Sources & Hardware

| Source / Device | Capabilities & Transport | Docs & Code |
|---|---|---|
| **macOS Desktop Studio** (`Echooooo.app`) | Native SwiftUI + AppKit app for Apple Silicon. Live microphone recording, floating capsule HUD, 34-bar waveform playback, session rollup & chapter digests, optional LLM transcript polish & personal glossary, drag-and-drop audio import (`.m4a`/`.qta`/`.mp3`/`.wav`/`.opus`/`.ogg`/`.aac`/`.flac`), `⌘K` glossary-aware search, `⌘V` URL clipping, 12-week heatmap, **Ask My Echoes (`⌘J`)**, environment preflight deployer, and built-in Ed25519-verified OTA updates (`EchoUpdater`). | [`mac-app/`](mac-app/README.md) |
| **FoloToy AI Passport** (`ESP32-C3` · 0 PSRAM) | Ready-to-flash `Echooooo-AI-Passport-full.bin` ([Browser Web Flasher](docs/flasher/index.html) supported). Streams 120ms IMA-ADPCM frames (`< 40 KB` RAM), includes a **5 MB internal Flash offline buffer**, **BLE 5.0 direct-to-iPhone relay** (continuous recording without Wi-Fi, automatic fallback to offline store), 3-SSID Wi-Fi failover, USB / WeChat BLUFI / SoftAP provisioning, mDNS `_echobean._tcp` discovery, and full CJK UI display. | [`firmware/folotoy-ai-passport/`](firmware/folotoy-ai-passport/README.md) · [`Hardware Guide`](docs/FOLOTOY_AI_PASSPORT.md) |
| **DIY ESP32 Wearables** (5 Board Presets) | PlatformIO firmware supporting ESP32-C3 SuperMini + INMP441, M5Stack Atom Echo, ESP32-S3 + INMP441, Seeed XIAO ESP32S3 Sense, and ESP32 WROOM-32 + INMP441. Features one-click Mac USB serial Wi-Fi provisioning, dual-Wi-Fi failover, and double-click switching between Auto-VAD and Push/Toggle recording. | [`firmware/esp32/`](firmware/esp32/README.md) · [`ESP32 Hardware`](docs/ESP32_HARDWARE.md) |
| **iPhone, Apple Watch & Live Activity** (`ios/`) | Standalone local VAD recording, multi-format playback, highlight tagging, and iOS 17+ Dynamic Island / Lock Screen Live Activity & Widgets (`EchoBeanWidget`). Receives FoloToy AI Passport BLE 5.0 audio streams in the background, syncs Apple Watch recordings via `WatchConnectivity`, auto-syncs over LAN Bonjour (`_echobean._tcp`) with pairing-token checks, and supports mobile Ask My Echoes search. Releases publish both `Echooooo-iOS-SideStore-unsigned.ipa` (1 free App ID) and `Echooooo-iOS-Watch-unsigned.ipa` (full bundle with Watch & Widget). | [`ios/`](ios/README.md) |
| **Apple Voice Memos, Plaud & Watch Folders** | Incremental Apple Voice Memos iCloud sync (`.qta` / `.m4a` audio + native transcript reuse) plus a zero-FDA Shortcut inbox; Plaud OAuth sync, open CLI bridge ([`scripts/plaud_bridge.py`](scripts/plaud_bridge.py)), and zero-credential `WatchFolderService` folder monitoring with SHA-256 deduplication. | [`adapters/plaud/`](adapters/plaud/README.md) · [`Plaud Adapter`](docs/PLAUD_ADAPTER.md) |
| **Video, Podcast & Web Clips / Webhooks** | Supports `echobean://clip`, iOS Shortcuts, and `POST /api/ingest/webhook` for YouTube, Bilibili, Douyin, Xiaohongshu, Xiaoyuzhou / RSS podcasts, and web articles (prefers captions/subtitles and falls back to local audio extraction + ASR). | [`shortcuts/`](shortcuts/EchoBean_Share_Guide.md) · [`API Contract`](docs/API_CONTRACT.md) |

---

## Transcription, Summaries & Sync

| Layer | Local Default (Zero Cost) | Optional BYOK / Cloud Sync |
|---|---|---|
| **Speech Recognition (ASR)** | **SenseVoiceSmall int8** (`~228.5 MB`, one-click in-app download with mirror fallback); also supports **`mlx-whisper`**, **`whisper-cli`** (`whisper.cpp`), and **`faster-whisper`** with `ffmpeg` vocal bandpass normalization and anti-hallucination filtering. | Any OpenAI-compatible `/audio/transcriptions` endpoint, with presets for **SiliconFlow**, **Groq**, and **OpenAI** plus built-in latency/connectivity checks. |
| **Summaries, Sessions & Search** | Deterministic offline structured summary fallback when no LLM key is set; session grouping, personal glossary, and **`⌘J` Ask My Echoes** searching both local transcripts and Obsidian Markdown notes. | Local **Ollama / LM Studio** (no API key required), **DeepSeek**, **OpenAI**, **Volcengine Ark**, **Qwen (DashScope)**, **Moonshot Kimi**, or any OpenAI-compatible `/chat/completions` endpoint. |
| **Knowledge Base Export** | **Obsidian Vault** (`Daily/`, `Clips/`, `Sources/`, capped `< 100 KB` per file) and **NotebookLM** single-file daily/weekly digests. | **Feishu / Lark** (webhook cards, Docx/Bitable export, Minutes sync), **Google Drive** dual-mode sync (Desktop mount or `rclone`), and custom sync folders. |

---

## Installation & Quickstart

### 1. Download Release Artifacts
Download the latest release from [**GitHub Releases**](https://github.com/zujianzhao4-coder/Echooooo/releases/latest):
- **`Echooooo-macOS-arm64.dmg`**: Self-contained Apple Silicon app bundle with embedded Python runtime and `ffmpeg` (no Homebrew or Conda required).
- **`Echooooo-AI-Passport-full.bin`**: Merged `0x0` firmware image for FoloToy AI Passport (flashable via the browser [Web Flasher](docs/flasher/index.html) or `esptool`).
- **`Echooooo-iOS-SideStore-unsigned.ipa`** / **`Echooooo-iOS-Watch-unsigned.ipa`**: Unsigned iOS IPAs — the SideStore build strips Watch/Widget extensions to use only 1 free Apple ID; the full Watch build includes `EchoBeanWatch` and `EchoBeanWidget`. SideStore users can add `https://raw.githubusercontent.com/zujianzhao4-coder/Echooooo/main/docs/sidestore-source.json`.

### 2. First Launch on macOS (Gatekeeper)
Release builds are ad-hoc signed. If macOS warns that the developer cannot be verified:
- Right-click **`Echooooo.app`** in `Applications` and choose **Open** (or allow it under **System Settings → Privacy & Security**), or run:
  ```bash
  xattr -dr com.apple.quarantine /Applications/Echooooo.app
  ```

### 3. Onboarding Steps
1. **Pick a Notes Directory**: Auto-detects `~/Documents/Obsidian Vault/Echooooo` or falls back to `~/Documents/Echooooo`.
2. **Prepare Local ASR**: Download `SenseVoiceSmall int8` (`~228.5 MB`) directly in the wizard, or switch to a cloud ASR key.
3. **Test & Pair Hardware**: Run a quick mic test or plug in an ESP32 / AI Passport over USB to provision Wi-Fi credentials from the desktop prompt.

<details>
<summary>Default Config, Environment Variables & Legacy Paths</summary>

- **Config**: `~/.config/echooooo/config.json` (template: [`config.example.json`](config.example.json))
- **Env overrides**: Copy [`.env.example`](.env.example) to `.env` or export `ECHOBEAN_HOST`, `ECHOBEAN_PORT`, `ECHOBEAN_DATA_DIR`, `ECHOBEAN_MODELS_DIR`, `DEEPSEEK_API_KEY`, etc.
- **SQLite & Audio Cache**: `~/.local/share/echooooo/`
- **Local ASR Models**: `~/.cache/echooooo/models/`
- **Backward Compatibility**: Automatically reads legacy `~/.config/echobean/`, `~/.local/share/echobean/`, `~/.cache/echobean/models/`, `echobean://` URL schemes, and `_echobean._tcp` Bonjour discovery.

</details>

---

## Architecture

```mermaid
flowchart LR
    subgraph L1["Capture Sources"]
        MIC["Mac Mic & Audio Drop"]
        PASSPORT["FoloToy AI Passport (BLE 5.0 / Wi-Fi / 5MB Store)"]
        ESP["DIY ESP32-S3 / C3 / XIAO"]
        IOS["iPhone & Apple Watch"]
        PLAUD["Plaud & Watch Folder"]
        CLIP["Web & Video Clips (echobean://clip)"]
    end

    subgraph L2["Local Mac Backend (FastAPI + Bonjour)"]
        API["Unified Ingest (/api/devices/*, /api/ingest/*, /ws/ingest/stream)"]
        ASR["Offline ASR (SenseVoiceSmall / MLX Whisper) or BYOK"]
        INDEX["Daily Digest & Ask My Echoes Joint Search"]
    end

    subgraph L3["Knowledge Base & Sync"]
        OBS["Obsidian Vault (Daily / Clips / Sources)"]
        NLM["NotebookLM Daily/Weekly Export"]
        GDRV["Google Drive (Desktop + rclone)"]
    end

    MIC --> API
    PASSPORT --> API
    PASSPORT -.->|"BLE 5.0 Relay"| IOS
    ESP --> API
    IOS --> API
    PLAUD --> API
    CLIP --> API
    API --> ASR --> INDEX
    INDEX --> OBS
    INDEX --> NLM
    OBS --> GDRV
    NLM --> GDRV
```

See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md), [`docs/API_CONTRACT.md`](docs/API_CONTRACT.md), and [`docs/ESP32_PROTOCOL.md`](docs/ESP32_PROTOCOL.md) for protocol and endpoint details.

---

## Build from Source

### Prerequisites
- **macOS 14+** (Apple Silicon recommended; Xcode Command Line Tools / Swift 5.10+ for the desktop app). The Python backend also runs on Linux.
- **Python 3.10+** (3.12 recommended) and **`ffmpeg`** (`brew install ffmpeg` or `apt-get install ffmpeg`).
- Optional firmware toolchains: **ESP-IDF v5.5.3** (FoloToy AI Passport) or **PlatformIO** (DIY ESP32).

### 10-Second Backend Quickstart

```bash
git clone https://github.com/zujianzhao4-coder/Echooooo.git echo-bean && cd echo-bean
python3 -m venv .venv && ./.venv/bin/pip install -r backend/requirements.txt
make doctor                                 # Check Python deps, ffmpeg, temp dir, and port
./.venv/bin/python -m backend               # Listens on 0.0.0.0:8765 (use ECHOBEAN_HOST=127.0.0.1 for local-only)
```

Verify the server is up:
```bash
curl -s http://127.0.0.1:8765/api/health
```

### Package the macOS App

```bash
# Build and install a single canonical /Applications/Echooooo.app copy
make install

# Package a standalone DMG (embeds PyInstaller runtime + ffmpeg)
bash mac-app/build_dmg.sh
```

### iOS / watchOS & Embedded Firmware

```bash
# iOS Core and macOS EchoUpdater unit tests
swift test --package-path ios/EchoBeanCore
swift test --package-path mac-app/EchoBeanMac

# Regenerate or open the Xcode project (iPhone + Watch + Widget)
cd ios && xcodegen generate && open EchoBean.xcodeproj

# FoloToy AI Passport firmware (ESP-IDF v5.5.3)
cd firmware/folotoy-ai-passport && idf.py set-target esp32c3 && idf.py build

# DIY ESP32 firmware (PlatformIO, e.g. ESP32-C3 SuperMini + INMP441)
cd firmware/esp32 && pio run -e esp32c3_supermini_inmp441 -t upload
```

### Tests, Release Checks & Hardware Simulator

```bash
# Environment check, full Python test suite, and cross-platform readiness checks
make doctor
make test
make release-check

# Pure-C host unit tests for FoloToy AI Passport firmware (no ESP-IDF required)
cc -std=c11 -Wall -Wextra -Werror -Ifirmware/folotoy-ai-passport/main \
  firmware/folotoy-ai-passport/tests/test_host_logic.c \
  firmware/folotoy-ai-passport/main/echobean_streamer.c \
  firmware/folotoy-ai-passport/main/echobean_provisioning.c \
  firmware/folotoy-ai-passport/main/echobean_blufi.c \
  firmware/folotoy-ai-passport/main/echobean_ble_audio.c \
  firmware/folotoy-ai-passport/main/echobean_offline_store.c \
  firmware/folotoy-ai-passport/main/passport_ui.c \
  -lm -o /tmp/test_host_logic && /tmp/test_host_logic

# Hardware end-to-end simulator without physical boards
python3 scripts/simulate_hardware.py --mode all
python3 scripts/simulate_hardware.py --mode folotoy
```

---

## Troubleshooting

- **Port `8765` already in use**: The backend automatically scans ports `8765–8785`, or you can pick one with `ECHOBEAN_PORT=8770 python -m backend`. Run `make doctor` to inspect port status and dependencies.
- **Missing `ffmpeg` or local ASR model**: Install `ffmpeg` (`brew install ffmpeg` / `apt-get install ffmpeg`), then download `SenseVoiceSmall` from the onboarding wizard or via `POST /api/models/download`.
- **iPhone or ESP32 cannot discover Mac**: Confirm both devices are on the same LAN and port `8765` is allowed by the firewall. If your router blocks mDNS multicast, enter the Mac LAN IP or Tailscale address directly.
- **Local-only mode**: Export `ECHOBEAN_HOST=127.0.0.1` and `ECHOBEAN_DISABLE_BONJOUR=1` before starting the backend. For LAN access with authentication, set `pairing_token` in `config.json` or desktop Settings.
- **Duplicate `Echooooo.app` entries in Spotlight**: Run `make check-dupes` to list copies, or `make install` to keep only `/Applications/Echooooo.app`.

---

## Repository Layout & Licensing

```text
echo-bean/
├── VERSION                     # Single version source of truth (synced via scripts/sync_version.py)
├── Makefile                    # Common developer targets (install / test / sync-version / release-check)
├── mac-app/                    # Native SwiftUI macOS workbench, EchoUpdater OTA engine & DMG scripts
├── backend/                    # FastAPI server, SQLite FTS5, offline ASR, sessions, glossary, Feishu/Plaud/Voice Memos & exporters
├── ios/                        # iPhone + Apple Watch + WidgetKit (Live Activity) & EchoBeanCore SwiftPM package
├── firmware/
│   ├── folotoy-ai-passport/    # ESP32-C3 (0 PSRAM) firmware: BLE 5.0 + 5MB offline store + ADPCM + CJK UI + C tests
│   └── esp32/                  # PlatformIO firmware for 5 DIY ESP32 boards
├── adapters/                   # Plaud open protocol bridge & WatchFolderService
├── packaging/                  # Homebrew Cask formula
├── scripts/                    # Local installer, version sync, release checker, Ed25519 OTA publisher, hardware simulator & Plaud CLI
├── shortcuts/                  # iOS Shortcuts (Clip / Highlight / Voice Memo Inbox) & generator
├── docs/                       # Architecture, API contract, hardware guides, privacy policy, SideStore source & Web Flasher
└── tests/                      # Backend, OTA signing, sessions/glossary & regression tests
```

Released under the [**MIT License**](LICENSE). No closed-source partner SDK binaries (such as `.xcframework` or `.aar` files), API keys, or local user configs are tracked in this repository. See [`CONTRIBUTING.md`](CONTRIBUTING.md), [`CHANGELOG.md`](CHANGELOG.md), and [`SECURITY.md`](SECURITY.md).
