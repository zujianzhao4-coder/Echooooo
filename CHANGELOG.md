# Changelog

All notable changes to **Echooooo** are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

---

## [Unreleased]

### Planned
- Additional open-source hardware presets and expanded multi-language ASR tuning

---

## [1.6.1] - 2026-12-18

### Added
- **Recording Sessions, Optional LLM Polish & Personal Glossary**:
  - Automatic session grouping (`backend/session_service.py`), session chapter summarization (`POST /api/sessions/{id}/summarize`), manual split/merge (`POST /api/sessions/{id}/split`, `POST /api/sessions/merge`), optional LLM transcript polish (`POST /api/segments/{id}/polish`), inline editing (`PATCH /api/segments/{id}/transcript`), and personal glossary management (`/api/glossary`) with alias-expanded search (`GET /api/search`).
- **Feishu / Lark, Apple Voice Memos & Plaud OAuth**:
  - Added Feishu / Lark webhook card push, OpenAPI Docx/Bitable export, and Minutes import (`/api/integrations/feishu/*`).
  - Added incremental Apple Voice Memos sync (`/api/integrations/voice-memos/*`) with `.qta` / `.m4a` support, native `tsrp` transcript reuse, and zero-FDA `Echooooo_VoiceMemo_Inbox.shortcut`.
  - Added Plaud OAuth PKCE browser login and cloud sync (`/api/integrations/plaud/oauth/*`, `/api/integrations/plaud/sync`).
- **Native Ed25519 macOS OTA Updates & WidgetKit Live Activity**:
  - Shipped built-in `EchoUpdater` (`mac-app/EchoBeanMac/Sources/EchoUpdater`) with pinned Ed25519 signature verification and atomic replacement via `scripts/release_mac_update.py` (`latest-mac.json` + `appcast.xml`).
  - Added `EchoBeanWidget` iOS 17+ Dynamic Island & Lock Screen Live Activity (`EchoRecordingLiveActivity`) and macOS Floating Capsule HUD (`FloatingCapsuleHUDView`).

### Fixed
- **Backend & Security Hardening**:
  - Fixed Plaud OAuth local callback server shutdown deadlock, Feishu `/open-apis` URL doubling, Feishu Minutes export `TypeError`, strict `YYYY-MM-DD` path-traversal guards, SSRF validation for webhooks/Playwright/Plaud presigned URLs, cross-origin secret exfiltration checks on LLM/ASR/Plaud overrides, `0600` config file permissions, unauthenticated `/api/health` path redaction, and local Ollama/LM Studio support without an API key.
  - Fixed `storage.py` idempotent clip creation, duplicate glossary canonical conflict detection (HTTP 409), empty `session_ids` filtering, FTS5 `polished_transcript` backfill, and watch-folder file-stat fast path.
  - Fixed `environment.py` / `models_manager.py` deploy and download concurrency races, `voice_memos.py` 200 MB cap and `ZPATH` indexing, `plaud_bridge.py` SQLite descriptor leaks and `SIGTERM` shutdown, and `release_mac_update.py` ZIP symlink extraction guard.
- **macOS, iOS, watchOS & Firmware**:
  - Fixed macOS SSE stream blocking `@MainActor`, URL path encoding, `AppState` high-frequency redraws, settings draft auto-save loops, `VoiceMemo` / `WatchFolder` Codable keys, `ReleaseDownloadSession` task cancellation, dynamic Homebrew `ffmpeg` resolution, and standalone bundle packaging (`shortcuts/` + `docs/flasher/` + full `otool -L` dylib scan).
  - Fixed iOS `verifyHealth` pairing-token enforcement (`token_required` / `auth_ok`), multi-format audio playback caching, Live Activity `.widgetURL` & AI Passport BLE controls/live meter, `SettingsView` bare token pasting, and Apple Watch Digital Crown highlight trigger.
  - Fixed FoloToy AI Passport NimBLE host task stack usage (moved 1.5 KB GATT control buffers off stack + `CONFIG_BT_NIMBLE_HOST_TASK_STACK_SIZE=6144`), BLE-to-offline-flash sample drop loop, fragmented WebSocket RX reassembly, SoftAP HTML apostrophe escaping (`&#39;`), and blank-password preservation across Passport and DIY ESP32 portals.
  - Removed duplicate GitHub Release tag trigger in `build-folotoy-firmware.yml`, added `EchoBeanWidget` provisioning profile support to `build-ios-ipa.yml`, and expanded `scripts/sync_version.py` & `scripts/verify_release_readiness.py` across all manifests, `pyproject.toml`, and firmware/Swift fallbacks.

---

## [1.6.0] - 2026-12-16

### Added
- **Multi-Platform Release, Signing & App Store Compliance Infrastructure**:
  - Established single version truth (`VERSION` = `1.6.0`), `scripts/sync_version.py`, and `scripts/verify_release_readiness.py` enforcing cross-platform version parity, opaque 1024×1024 icons, privacy manifests, export compliance, ATS hygiene, shared Xcode schemes, and zero local-path leaks.
  - Upgraded `mac-app/generate_icon.py` with `--ios-icon` to generate full-bleed opaque RGB 1024×1024 icons (`AppIcon-1024.png`) for both iOS (`EchoBean`) and watchOS (`EchoBeanWatch`), compliant with App Store ITMS-90022/90704.
  - Added Apple Privacy Manifests (`PrivacyInfo.xcprivacy`) across iOS, watchOS, and macOS declaring `NSPrivacyTracking = false` and required reason APIs (`CA92.1`, `35F9.1`, `C617.1`), registered cleanly in `ios/EchoBean.xcodeproj/project.pbxproj`, `ios/project.yml`, and `mac-app/build_app.sh`.
  - Added shared Xcode schemes (`EchoBean.xcscheme`, `EchoBeanWatch.xcscheme`), `ios/Config/Signing.xcconfig.example`, and `ios/ExportOptions-AppStore.plist`.
  - Added macOS Hardened Runtime entitlements (`mac-app/entitlements/EchoBeanMac.entitlements`, `BackendRuntime.entitlements`), inside-out Developer ID signing in `mac-app/build_app.sh` (without deprecated `--deep`), DMG signing + `xcrun notarytool` + `stapler` support in `mac-app/build_dmg.sh`, and `yt_dlp_ready == True` runtime smoke verification in `mac-app/build_runtime.sh`.
  - Added Homebrew Cask formula (`packaging/homebrew/echooooo.rb`), bilingual App Store-ready Privacy Policy (`docs/PRIVACY.md`), SideStore v2 source manifest (`docs/sidestore-source.json`), and upgraded `shortcuts/EchoBean_Share_Guide.md`.
- **Dual-Track CI/CD ($0 SideStore/Ad-Hoc + $99 Commercial Release)**:
  - Upgraded `.github/workflows/build-ios-ipa.yml` to output both `Echooooo-iOS-SideStore-unsigned.ipa` (Watch stripped, 1 free App ID) and `Echooooo-iOS-Watch-unsigned.ipa` (full bundle), plus a conditional `$99` signed archive & TestFlight upload job and race-safe GitHub Release attachment.
  - Pinned `.github/workflows/release-macos.yml` to `macos-15` with optional Developer ID signing & Apple notarization (graceful ad-hoc fallback when secrets are absent).
  - Added `scripts/verify_release_readiness.py` and full portable `pytest -q tests/` execution to `.github/workflows/ci.yml`.

### Changed
- Replaced hardcoded `1.0.0`/`1` version strings in iOS and watchOS `Info.plist` with `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)`, added `ITSAppUsesNonExemptEncryption = false` across all three Apple platforms, added `WKRunsIndependentlyOfCompanionApp = true` for Apple Watch, removed redundant `NSAllowsArbitraryLoads` from iOS ATS while keeping `NSAllowsLocalNetworking = true`, and added macOS Sequoia `NSBonjourServices` (`_echobean._tcp`).

---

## [1.5.0] - 2026-12-15

### Added
- **Apple Watch Companion & Multi-Device Hardware Hub**:
  - Added standalone `EchoBeanWatch` watchOS target (`WatchRecorderManager`, `WatchHomeView`) with wrist-raise recording and automatic relay to iPhone and Mac via `WatchRelayManager`.
  - Upgraded macOS sidebar into an expandable multi-device hub (`SidebarDeviceHubCard`, `HardwareEcosystemView`) supporting multiple ESP32 recorders, FoloToy AI Passport, Plaud, iPhone, and Apple Watch simultaneously.
  - Added FoloToy AI Passport BLE 5.0 phone relay (`PassportBLERelayManager`, `PassportBLECodec`), 5 MB offline flash storage with CRC-scoped chunk IDs, interactive 3-way setup menu, BLUFI/SoftAP/USB-Serial provisioning, and browser-based Web Flasher (`docs/flasher/`).
- **Ask My Echoes & Obsidian Joint Search**:
  - Added Spotlight-style **Ask My Echoes** cross-memory search across local recordings, clipped videos, and Obsidian Vault markdown notes (`AskEchoesSheet`, `AskEchoesMobileView`), plus acoustic activity heatmap (`AcousticHeatmapView`) and calendar month navigation.
  - Updated bilingual READMEs (`README.md`, `README_en.md`) with v1.5.0 Studio screenshots and visual brand identity.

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
