# Changelog

All notable changes to **Echooooo** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [Unreleased]

### Planned
- Additional open-source hardware presets and expanded multi-language ASR tuning

---

## [1.0.0] - 2026-12-14

### Added
- **Echooooo Consumer Desktop Redesign (`mac-app`)**:
  - Native SwiftUI + AppKit split-view workbench (`Echooooo.app`) organized around four core views: **记录 (Records)**, **设备 (Devices)**, **同步 (Sync)**, and **设置 (Settings)**, plus a compact Menu Bar popover.
  - Native macOS microphone recording (`AVAudioEngine`) with real-time level visualization, global drag-and-drop audio import (`.m4a`, `.mp3`, `.wav`, `.opus`, `.ogg`, `.aac`, `.flac`), `⌘K` search, and `⌘V` quick link clipping.
  - **3-Step Welcome Wizard (`OnboardingSheet`)**: auto-detects Obsidian Vault (`Obsidian Vault / Echooooo`) or `Documents / Echooooo`, provides one-click ~228 MB local SenseVoiceSmall model download (or cloud key fallback), and guides a 3-second microphone test recording.
- **Self-Contained macOS `.dmg` Packaging**:
  - Added `mac-app/build_runtime.sh`, standalone `mac-app/build_app.sh --standalone`, and `mac-app/build_dmg.sh` to bundle a PyInstaller backend runtime and standalone `ffmpeg` into `dist/Echooooo-macOS-arm64.dmg` with zero Homebrew runtime dependencies.
  - Added `/api/models/status` and `/api/models/download` with mirror fallback and live atomic download progress.
- **FoloToy AI Passport Support (`ESP32-C3` · 0 PSRAM)**:
  - Native ESP-IDF component and example firmware in `firmware/folotoy-ai-passport/` using `< 40 KB` internal SRAM via 120ms (`960 B`) 4:1 headerless IMA-ADPCM frames over `WS /ws/ingest/stream`.
  - Added `ES8311` audio codec + `CW2017` fuel gauge + `ST7789P3` status callback + `GPIO0` 3-key hardware highlight/flush bindings.
- **ESP32-S3 / XIAO Sense & BLE Omi Hardware Bus**:
  - PlatformIO / Arduino IDE reference firmware (`firmware/esp32/`) supporting `esp32s3_inmp441`, `xiao_esp32s3_sense`, and `esp32_inmp441` with on-device RMS VAD, hardware highlight button, and `(session_id, seq)` idempotent retries.
  - Added unified hardware device registry (`/api/devices/register`, `/api/devices/{device_id}/heartbeat`, `/api/devices`), `/api/ingest/audio`, `/ws/ingest/stream`, and `/api/ingest/webhook`.
- **Plaud Dual-Track Adapter & Watch Folder**:
  - **Track A**: Open Swift protocol abstraction (`adapters/plaud/HardwareCaptureAdapter.swift`), `plaud_bridge.py`, Partner OAuth proxy (`POST /api/integrations/plaud/token`), and `safe_to_delete` full-file sync (`POST /api/ingest/file`).
  - **Track B**: Zero-credential `WatchFolderService` (`adapters/watch_folder/watcher.py`) with stability checks and SHA-256 content deduplication.
- **Local ¥0 ASR, AI Digest & Multi-End Knowledge Base**:
  - Pluggable ASR layer led by local **SenseVoiceSmall** (`sherpa-onnx` int8) with 80Hz–7800Hz bandpass + `dynaudnorm` enhancement and 3-layer anti-hallucination filtering, plus `mlx-whisper`, `whisper-cli`, `faster-whisper`, and OpenAI-compatible cloud presets (SiliconFlow / Groq / OpenAI).
  - DeepSeek structured daily summaries (`dsh` / API / offline fallback) exporting to **Obsidian Vault** (`Daily/`, `Clips/`, `Sources/` under 100 KB), **NotebookLM** single-file daily/weekly digests, and **Google Drive** dual-mode sync (Desktop + `rclone`).
  - Dual-track video & web clipping (`echobean://clip`) supporting YouTube, Bilibili, Douyin, Xiaohongshu image-text notes, and generic web articles.
  - Optional 0-capability iPhone Companion App (`ios/`) with Bonjour `_echobean._tcp` discovery and offline `SyncQueueStore`.
- **Open-Source Infrastructure**:
  - Added GitHub Actions CI (`hygiene-and-privacy`, `python-tests`, `macos-tests`), tagged `release-macos.yml` DMG builder, issue templates, `CONTRIBUTING.md`, and `SECURITY.md`.
