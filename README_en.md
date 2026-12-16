<div align="center">

<img src="docs/assets/echooooo-logo.png" width="112" height="112" alt="Echooooo Logo" />

# Echooooo

**A local-first voice, wearable hardware, and media memory studio for macOS.**

[简体中文](README.md) · **English**

[![License: MIT](https://img.shields.io/badge/License-MIT-0e8a7e.svg)](LICENSE)
[![Release](https://img.shields.io/github/v/release/zujianzhao4-coder/Echooooo?color=1e2b58&label=Release)](https://github.com/zujianzhao4-coder/Echooooo/releases/latest)
[![Platform](https://img.shields.io/badge/Platform-macOS%20arm64%20%7C%20iOS%20%7C%20watchOS%20%7C%20ESP32-334155.svg)](#capture-sources--hardware)
[![CI](https://github.com/zujianzhao4-coder/Echooooo/actions/workflows/ci.yml/badge.svg)](https://github.com/zujianzhao4-coder/Echooooo/actions/workflows/ci.yml)

[Preview](#preview) · [Capture & Hardware](#capture-sources--hardware) · [ASR & Sync](#transcription-summaries--sync) · [Quickstart](#installation--quickstart) · [Architecture](#architecture) · [Build from Source](#build-from-source)

</div>

---

**Echooooo** (repository directory: `echo-bean`) is a local-first personal voice and media memory system for macOS. It brings together Mac microphone recordings, iPhone & Apple Watch captures, open-source ESP32 / FoloToy wearables, third-party audio exports, and web/video clips into one desktop studio — transcribing locally at zero subscription cost and syncing structured daily notes to **Obsidian**, **NotebookLM**, and **Google Drive**.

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
| **macOS Desktop Studio** (`Echooooo.app`) | Native SwiftUI + AppKit app for Apple Silicon. Live microphone recording, 34-bar interactive waveform playback, drag-and-drop audio import (`.m4a`/`.mp3`/`.wav`/`.opus`/`.ogg`/`.aac`/`.flac`), `⌘K` search, `⌘V` URL clipping, 12-week activity heatmap, and **Ask My Echoes (`⌘J`)** joint search across voice logs and Obsidian notes. | [`mac-app/`](mac-app/README.md) |
| **FoloToy AI Passport** (`ESP32-C3` · 0 PSRAM) | Ready-to-flash `Echooooo-AI-Passport-full.bin` ([Browser Web Flasher](docs/flasher/index.html) supported). Streams 120ms IMA-ADPCM frames (`< 40 KB` RAM), includes a **5 MB internal Flash offline buffer**, **BLE 5.0 direct-to-iPhone relay** (continuous recording without Wi-Fi, automatic fallback to offline store), 3-SSID Wi-Fi failover, USB / WeChat BLUFI / SoftAP provisioning, mDNS `_echobean._tcp` discovery, and full CJK UI display. | [`firmware/folotoy-ai-passport/`](firmware/folotoy-ai-passport/README.md) · [`Hardware Guide`](docs/FOLOTOY_AI_PASSPORT.md) |
| **DIY ESP32 Wearables** (5 Board Presets) | PlatformIO firmware supporting ESP32-C3 SuperMini + INMP441, M5Stack Atom Echo, ESP32-S3 + INMP441, Seeed XIAO ESP32S3 Sense, and ESP32 WROOM-32 + INMP441. Features one-click Mac USB serial Wi-Fi provisioning, dual-Wi-Fi failover, and double-click switching between Auto-VAD and Push/Toggle recording. | [`firmware/esp32/`](firmware/esp32/README.md) · [`ESP32 Hardware`](docs/ESP32_HARDWARE.md) |
| **iPhone & Apple Watch** (`ios/`) | Standalone local VAD recording, local playback, and highlight tagging. Receives FoloToy AI Passport BLE 5.0 audio streams in the background, syncs Apple Watch recordings via `WatchConnectivity`, imports Plaud / Voice Memos files, auto-syncs over LAN Bonjour (`_echobean._tcp`), and supports mobile Ask My Echoes search. Unsigned `Echooooo-iOS-unsigned.ipa` is published in Releases for sideloading. | [`ios/`](ios/README.md) |
| **Plaud & Watch Folders** | Open Swift protocol bridge ([`scripts/plaud_bridge.py`](scripts/plaud_bridge.py) & [`adapters/plaud/`](adapters/plaud/README.md)) plus zero-credential `WatchFolderService` monitoring local or cloud-synced audio folders with stability checks and SHA-256 deduplication. | [`adapters/plaud/`](adapters/plaud/README.md) · [`Plaud Adapter`](docs/PLAUD_ADAPTER.md) |
| **Video, Web Clips & Webhooks** | Supports `echobean://clip`, iOS Shortcuts, and `POST /api/ingest/webhook` for YouTube, Bilibili, Douyin, Xiaohongshu, and web articles (prefers captions/subtitles and falls back to local audio extraction + ASR). | [`shortcuts/`](shortcuts/EchoBean_Share_Guide.md) · [`API Contract`](docs/API_CONTRACT.md) |

---

## Transcription, Summaries & Sync

| Layer | Local Default (Zero Cost) | Optional BYOK / Cloud Sync |
|---|---|---|
| **Speech Recognition (ASR)** | **SenseVoiceSmall int8** (`~228.5 MB`, one-click in-app download with mirror fallback); also supports **`mlx-whisper`**, **`whisper-cli`** (`whisper.cpp`), and **`faster-whisper`** with `ffmpeg` vocal bandpass normalization and anti-hallucination filtering. | Any OpenAI-compatible `/audio/transcriptions` endpoint, with presets for **SiliconFlow**, **Groq**, and **OpenAI** plus built-in latency/connectivity checks. |
| **Daily Summaries & Search** | Deterministic offline structured summary fallback when no LLM key is set; **`⌘J` Ask My Echoes** searches both local transcripts and your Obsidian Markdown vault. | Presets for **DeepSeek**, **OpenAI**, **Volcengine Ark**, **Qwen (DashScope)**, **Moonshot Kimi**, or any custom `/chat/completions` endpoint. |
| **Knowledge Base Export** | **Obsidian Vault** (`Daily/`, `Clips/`, `Sources/`, capped `< 100 KB` per file) and **NotebookLM** single-file daily/weekly digests. | **Google Drive** dual-mode sync (auto-detected Desktop mount or `rclone` to `Echooooo/`) and custom local sync directories. |

---

## Installation & Quickstart

### 1. Download Release Artifacts
Download the latest release from [**GitHub Releases**](https://github.com/zujianzhao4-coder/Echooooo/releases/latest):
- **`Echooooo-macOS-arm64.dmg`**: Self-contained Apple Silicon app bundle with embedded Python runtime and `ffmpeg` (no Homebrew or Conda required).
- **`Echooooo-AI-Passport-full.bin`**: Merged `0x0` firmware image for FoloToy AI Passport (flashable via the browser [Web Flasher](docs/flasher/index.html) or `esptool`).
- **`Echooooo-iOS-unsigned.ipa`**: Unsigned iOS + Apple Watch companion package for sideloading via AltStore / SideStore / Sideloadly / TrollStore.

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
<summary>Default Config, Data Paths & Legacy Compatibility</summary>

- **Config**: `~/.config/echooooo/config.json` (see [`config.example.json`](config.example.json))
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

### Backend & macOS App

```bash
# 1. Start the local FastAPI backend (default 127.0.0.1:8765 with Bonjour discovery)
python3 -m backend

# 2. Build and launch the development Echooooo.app
bash mac-app/build_app.sh && open dist/Echooooo.app

# 3. Package a standalone DMG (embeds PyInstaller runtime + ffmpeg)
bash mac-app/build_dmg.sh
```

### iOS / watchOS & Embedded Firmware

```bash
# iOS & Apple Watch project generation and Core tests
swift test --package-path ios/EchoBeanCore
cd ios && xcodegen generate && open EchoBean.xcodeproj

# FoloToy AI Passport firmware (ESP-IDF v5.5.3)
cd firmware/folotoy-ai-passport && idf.py set-target esp32c3 && idf.py build

# DIY ESP32 firmware (PlatformIO, e.g. ESP32-C3 SuperMini + INMP441)
cd firmware/esp32 && pio run -e esp32c3_supermini_inmp441 -t upload
```

### Tests & Hardware Simulator

```bash
# Backend E2E test suite
python3 -m pytest -v tests/test_backend_e2e.py

# Hardware end-to-end simulator without physical boards
python3 scripts/simulate_hardware.py --mode all
python3 scripts/simulate_hardware.py --mode folotoy
```

---

## Repository Layout & Licensing

```text
echo-bean/
├── mac-app/                    # Native SwiftUI macOS studio app & DMG packaging scripts
├── backend/                    # FastAPI server, Bonjour, local ASR, daily digests, Ask search & sync
├── ios/                        # iPhone + Apple Watch companion app & EchoBeanCore SwiftPM package
├── firmware/
│   ├── folotoy-ai-passport/    # ESP32-C3 (0 PSRAM) firmware: BLE 5.0 + 5MB offline store + ADPCM + CJK UI
│   └── esp32/                  # PlatformIO firmware for 5 DIY ESP32 boards
├── adapters/                   # Plaud open protocol bridge & WatchFolderService
├── scripts/                    # Hardware simulator & Plaud bridge CLI
├── shortcuts/                  # iOS Shortcuts clipping guide
├── docs/                       # Architecture, API contract, hardware guides & Web Flasher
└── tests/                      # Backend and bridge automated tests
```

Released under the [**MIT License**](LICENSE). No closed-source partner SDK binaries (such as `.xcframework` or `.aar` files), API keys, or local user configs are tracked in this repository. See [`CONTRIBUTING.md`](CONTRIBUTING.md), [`CHANGELOG.md`](CHANGELOG.md), and [`SECURITY.md`](SECURITY.md).
