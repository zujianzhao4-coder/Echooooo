# Echooooo Shared API & Discovery Contract

## 1. Bonjour Service Discovery
- **Service Type**: `_echobean._tcp` (domain `local.`)
- **Default Port**: `8765` (override via `ECHOBEAN_PORT`)
- **TXT Record**:
  - `version=1`
  - `name=<Mac Hostname>`
  - `path=/api/health`
  - `token_required=0|1`

## 2. Pairing & URL Schemes (`echobean://`)
- **Pairing URL (QR Code & Manual)**:
  `echobean://pair?host=<lan_ip>&port=<port>&token=<token>&name=<encoded_mac_name>`
- **Video / Web Clip URL (Share Sheet / Shortcuts / Clipboard)**:
  `echobean://clip?url=<percent_encoded_url>&note=<optional_encoded_note>&source=<optional_source>`
- **Quick Highlight**:
  `echobean://highlight?note=<optional_encoded_note>`
- **Recording & Workspace Controls** (iOS Widgets / Live Activity / Control Center / Shortcuts):
  - `echobean://record?source=<source>` (start/open recording; `_inspect` suffix opens tab without auto-starting mic)
  - `echobean://pause` (toggle pause/resume)
  - `echobean://stop` (stop active iPhone or AI Passport BLE recording)
  - `echobean://ask?q=<optional_encoded_query>` (open Ask My Echoes)
  - `echobean://today` (open today's summary & records)

## 3. Authentication
- Optional local pairing / device token via any of:
  - Header `X-EchoBean-Token: <token>`
  - Header `X-Device-Token: <token>`
  - Header `Authorization: Bearer <token>`
  - Query parameter `?token=<token>`
- If `pairing_token` is empty in server config (or `token_required=0`), requests on LAN/loopback are accepted without token. When set, iOS, Mac UI, ESP32 firmware, and hardware bridges must supply a valid token.

---

## 4. Core Health & Configuration Endpoints (`http://<host>:<port>`)

### `GET /api/health` (and `OPTIONS /api/health` browser preflight)
Returns server & engine readiness (exposes `Access-Control-Allow-Origin: *` and `Access-Control-Allow-Private-Network: true` so the local Web Flasher can detect a running desktop workbench on `127.0.0.1:8765`):
```json
{
  "ok": true,
  "service": "echobean-backend",
  "version": "1.6.1",
  "port": 8765,
  "lan_ip": "192.168.x.x",
  "hostname": "MacBookPro.local",
  "token_required": false,
  "auth_ok": true,
  "pairing_url": "echobean://pair?host=192.168.x.x&port=8765&token=...&name=...",
  "tailscale_ip": null,
  "tailscale_dns_name": null,
  "tailscale_https_url": null,
  "tailscale_pairing_url": null,
  "asr_mode": "local",
  "asr_engine": "sensevoice",
  "asr_ready": true,
  "asr_model": "sensevoice-small",
  "asr_cloud_preset": "siliconflow",
  "yt_dlp_ready": true,
  "yt_dlp_mode": "cli",
  "ffmpeg_ready": true,
  "runtime_mode": "bundled",
  "stuck_tasks_count": 0,
  "local_llm_detected": false,
  "local_llm_provider": null,
  "obsidian_dir": "~/Documents/Obsidian Vault/Echooooo",
  "notebooklm_dir": "~/Documents/Echooooo/NotebookLM",
  "cloud_dirs_detected": [],
  "sync_dirs": [],
  "bonjour_service": "_echobean._tcp.local.",
  "mdns_hostname": "MacBookPro.local",
  "auto_summarize_enabled": true,
  "auto_summarize_debounce_sec": 45,
  "auto_summarize_status": {
    "enabled": true,
    "debounce_sec": 45,
    "pending_dates": [],
    "running": false,
    "last_triggered_at": null,
    "last_date": null,
    "last_error": ""
  }
}
```
When `pairing_token` is configured and the request is unauthenticated or originates from a non-loopback `Origin`, `obsidian_dir`, `notebooklm_dir`, `cloud_dirs_detected`, and `sync_dirs` are redacted (`""` / `[]`), `pairing_url` masks `token=***`, and `token_required: true, auth_ok: false` signals clients to prompt for credentials.

### `GET /api/events` (Server-Sent Events)
Real-time SSE stream (`text/event-stream`, `Cache-Control: no-cache`, `X-Accel-Buffering: no`) emitting 15s `event: ping` heartbeats and live workspace events:
- `connected`: initial connection confirmation
- `task.created`: new audio, clip, highlight, or webhook task enqueued
- `task.stage`: live processing pipeline stage updates (`resolving_url` 10% -> `fetching_metadata` 25% -> `extracting_audio` 45% -> `transcribing` 70% -> `generating_insights` 88% -> `exporting` 95%)
- `task.done`: completed task payload (`task`)
- `task.error`: sanitized failure payload (`task_id`, `error`, `task`)
- `summary.ready`: daily summary generated & exported (`date`, `used_llm`, `llm_backend`)
- `device.heartbeat`: hardware registration, heartbeat, or audio sync event
- `environment.deploy.progress`: live local environment deployment/download progress (`target`, `method`, `status`, `progress_pct`, `message`)
- `environment.deploy.done`: component deployment finished (`target`, `method`, `status`, `progress_pct`, `message`)
- `environment.deploy.error`: component deployment failed (`target`, `method`, `status`, `error`)

### `GET /api/diagnostics` & `POST /api/diagnostics/repair`
Zero-friction self-diagnostics and one-click maintenance:
- `GET /api/diagnostics`: returns `status` (`"ok"` | `"degraded"` | `"action_needed"`), `version`, `yt_dlp_mode` (`"cli"` | `"python"` | `"none"`), `stuck_tasks_count`, `local_llm_candidates` (Ollama `11434` / LM Studio `1234`), `local_llm_detected`, and structured `checks: [{code, severity, title, detail, repair_action}]` covering `yt_dlp_mode`, `ffmpeg`, `asr_model`, `llm`, `local_llm`, `stuck_tasks`, and `disk`.
- `POST /api/diagnostics/repair`: body `{"action": "all|recover_stuck_tasks|vacuum_db|clean_temp|detect_local_llm|download_asr_model|deploy_ffmpeg|deploy_yt_dlp"}` executes repair action(s) and returns updated `diagnostics`.

### `GET /api/config` & `POST /api/config`
Config file path: `~/.config/echooooo/config.json` (runtime data `~/.local/share/echooooo/`, model cache `~/.cache/echooooo/models/`; legacy `~/.config/echobean`, `~/.local/share/echobean`, `~/.cache/echobean/models` paths remain backward-compatible).

Fields:
- `obsidian_enabled` (bool, default `true`)
- `obsidian_vault_dir` (default `~/Documents/Obsidian Vault/Echooooo`)
- `notebooklm_dir` (default `~/Documents/Echooooo/NotebookLM`)
- `sync_dirs` (list of strings, e.g. detected writable Google Drive or custom sync folders)
- `gdrive_enabled` (bool, default `true`)
- `gdrive_mode` (`auto` | `desktop` | `rclone` | `disabled`)
- `gdrive_desktop_dir` (string, auto-detected or custom writable Drive folder)
- `gdrive_rclone_remote` (string, e.g. `"gdrive-main:"`)
- `gdrive_remote_folder` (string, default `"Echooooo"`)
- `asr_engine` (`auto` | `sensevoice` | `mlx-whisper` | `whisper-cli` | `faster-whisper`)
- `asr_model` (path or model name)
- `asr_language` (`zh-en` | `zh` | `en`, default `"zh-en"`)
- `recognition_language` (`auto` | `zh` | `en` | `ja` | `ko`, default `"auto"`)
- `asr_mode` (`local` | `cloud`)
- `asr_cloud_preset` (`siliconflow` | `groq` | `openai` | `custom`)
- `asr_cloud_base_url`, `asr_cloud_model`, `asr_cloud_api_key` (masked as `"***"` on GET if set)
- `audio_input_device` (string, preferred Mac microphone name or empty for system default)
- `llm_provider` (`auto` | `dsh` | `openai_compat` | `offline`)
- `llm_base_url`, `llm_model`, `llm_api_key` (masked as `"***"` on GET if set)
- `pairing_token` (string)
- `watch_folder_enabled` (bool, default `true`)
- `watch_folders` (list of folder path strings, default `[]`)
- `watch_folder_poll_sec` (int, default `5`, valid range `2..300`)
- `plaud_client_id` (string, default `""`)
- `plaud_api_key` (string, default `""`, masked as `"***"` on GET if set)
- `plaud_api_base` (string, default `"https://platform.plaud.ai/developer/api"`)
- `plaud_user_id` (string, default `"echobean-user"`), `plaud_mcp_url` (string, default `"https://mcp.plaud.ai/mcp"`), `plaud_auto_sync_enabled` (bool, default `false`), `plaud_prefer_local_asr` (bool, default `false`)
- `voice_memos_enabled` (bool, default `false`), `voice_memos_dir` (string), `voice_memos_since_ts` (float), `voice_memos_prefer_apple_transcript` (bool, default `true`), `voice_memos_poll_sec` (int, default `15`)
- `feishu_enabled` (bool, default `false`), `feishu_webhook_url` (string), `feishu_webhook_secret` (string, masked `"***"`), `feishu_auto_push_daily` (bool), `feishu_app_id` (string), `feishu_app_secret` (string, masked `"***"`), `feishu_domain` (`"feishu"` | `"lark"` | custom URL), `feishu_bitable_app_token` (string), `feishu_bitable_table_id` (string), `feishu_doc_folder_token` (string), `feishu_use_lark_cli` (bool, default `true`), `generic_webhook_url` (string)
- `auto_summarize_enabled` (bool, default `true`)
- `auto_summarize_debounce_sec` (int, default `45`, valid range `1..1800`)
- `auto_polish_after_transcribe` (bool, default `false`)
- `session_gap_minutes` (int, default `15`, valid range `1..240`)
- `glossary_enabled` (bool, default `true`)

### `GET /api/models/status`
Returns local SenseVoice model readiness, on-disk size, download progress, and runtime packaging metadata (used by bundled `.app`/`.dmg` first-launch model setup):
```json
{
  "ok": true,
  "models_dir": "~/.cache/echooooo/models",
  "sensevoice_ready": true,
  "sensevoice_dir": "~/.cache/echooooo/models/sensevoice-small",
  "model_size_mb": 228.4,
  "downloading": false,
  "progress_pct": 100.0,
  "downloaded_bytes": 239494144,
  "total_bytes": 239494144,
  "current_file": "",
  "source_url": "https://...",
  "error": null,
  "ffmpeg_ready": true,
  "runtime_mode": "bundled"
}
```

### `POST /api/models/download` (`application/json`, optional body)
Triggers or awaits local SenseVoiceSmall model download:
Request:
```json
{
  "force": false,
  "sync": false
}
```
Response (`200`):
```json
{
  "ok": true,
  "already_ready": false,
  "started": true,
  "status": {
    "ok": true,
    "models_dir": "~/.cache/echooooo/models",
    "sensevoice_ready": false,
    "sensevoice_dir": "~/.cache/echooooo/models/sensevoice-small",
    "model_size_mb": 0.0,
    "downloading": true,
    "progress_pct": 12.5,
    "downloaded_bytes": 29936768,
    "total_bytes": 239494144,
    "current_file": "model.int8.onnx",
    "source_url": "https://...",
    "error": null,
    "ffmpeg_ready": true,
    "runtime_mode": "bundled"
  }
}
```

### `GET /api/environment/preflight` (alias: `GET /api/environment/status`)
Returns unified local environment dependency detection, host package-manager probes (`brew`, `uv`, `pip`), and deployable action specs (`EnvironmentProvider` / `register_environment_deployer` registry in `backend/environment.py`) covering `python_runtime`, `sensevoice_model`, `ffmpeg`, `yt_dlp`, `local_llm`, `rclone`, `obsidian_vault`, plus any registered custom hooks:
```json
{
  "ok": true,
  "version": "1.6.0",
  "runtime_mode": "bundled",
  "platform": "darwin-arm64",
  "overall_status": "ready",
  "missing_required_count": 0,
  "package_managers": {"brew": true, "uv": false, "pip": false, "runtime_mode": "bundled", "platform": "darwin-arm64"},
  "items": [
    {
      "id": "sensevoice_model",
      "name": "SenseVoiceSmall 离线语音模型",
      "category": "asr",
      "required": true,
      "status": "ready",
      "detail": "...",
      "path": "~/.cache/echooooo/models/sensevoice-small",
      "version": "int8-2024-07-17",
      "deploy_methods": [
        {
          "method": "mirror_download",
          "label": "一键镜像下载 (~228.5 MB)",
          "description": "...",
          "automated": true,
          "action_type": "in_app_download",
          "command": "",
          "download_url": "https://hf-mirror.com/...",
          "mirror_urls": ["https://hf-mirror.com/...", "https://huggingface.co/..."],
          "size_mb": 228.5
        }
      ],
      "recommended_method": "mirror_download",
      "deploy_state": {"deploying": false, "progress_pct": 100.0, "method": "", "message": "", "error": ""}
    }
  ],
  "checked_at": "2026-12-18T15:30:00+08:00"
}
```
Supported `action_type` values on `DeployMethodSpec` (`DeployActionSpec`): `in_app_download` | `auto_deploy` | `create_dir` | `open_external` | `custom_hook`.

### `POST /api/environment/deploy/{component_id}` (aliases: `POST /api/environment/deploy`, `POST /api/environment/providers/{component_id}/deploy`)
Triggers in-app deployment for a registered `EnvironmentProvider` (`python_runtime`, `sensevoice_model`, `ffmpeg`, `yt_dlp`, `local_llm`, `rclone`, `obsidian_vault`, or custom registered providers via `register_environment_provider()` / `register_environment_deployer()` / `CallableEnvironmentProvider`):
- Request body: `{"method": "auto", "force": false, "sync": false}` (for `POST /api/environment/deploy`, also include `"target": "<component_id>"`).
- Response (`200`): `{"ok": true, "target": "ffmpeg", "method": "auto", "started": true, "environment": { ... }}`.
- Live progress streams over `GET /api/events` (`environment.deploy.progress`, `environment.deploy.done`, `environment.deploy.error`) and can also be queried via `GET /api/environment/jobs` or `GET /api/environment/jobs/{component_id}`.

### `POST /api/environment/deploy-missing`
One-click batch deployment for all missing automated dependencies (required by default; pass `include_optional: true` or explicit `targets: [...]` to expand scope):
- Request body: `{"include_optional": false, "targets": null, "force": false, "sync": false}` (optional `?sync=1`).
- Response (`200`): `{"ok": true, "started": true, "targets": ["sensevoice_model", "ffmpeg"], "skipped": [], "results": {}, "environment": { ... }}`.
- On macOS, pre-boot & native OS checks (`backend_runtime`, `microphone_permission`, and pre-boot `ffmpeg`) are additionally handled via the Swift `EnvironmentDeploymentProviding` protocol (`EnvironmentPreflightService.registerProvider(...)`) before the Python backend boots.

---

## 5. Hardware Device Registry

### `POST /api/devices/register` (`application/json`)
Registers or refreshes a hardware capture device:
```json
{
  "device_id": "esp32-s3-desk01",
  "vendor": "esp32",
  "device_name": "Echooooo Desk Node",
  "firmware_version": "1.0.0",
  "battery_pct": 88,
  "storage_free_mb": 120.5,
  "transport": "wifi",
  "ip_address": "192.168.1.42",
  "metadata": {}
}
```
Supported `vendor` values: `esp32` | `plaud` | `omi` | `watch_folder` (optional fields: `firmware_version`, `battery_pct`, `storage_free_mb`, `transport`, `ip_address`, `metadata` — e.g. for FoloToy AI Passport: `{"board": "folotoy-ai-passport", "codec": "es8311", "psram_kb": 0}`).

Response (`200`):
```json
{
  "ok": true,
  "device": {
    "device_id": "esp32-s3-desk01",
    "vendor": "esp32",
    "device_name": "Echooooo Desk Node",
    "firmware_version": "1.0.0",
    "battery_pct": 88,
    "storage_free_mb": 120.5,
    "transport": "wifi",
    "ip_address": "192.168.1.42",
    "chunks_ingested": 0,
    "last_seen_at": "2026-12-14T14:00:00+08:00",
    "last_sync_at": null,
    "online": true
  }
}
```

### `POST /api/devices/{device_id}/heartbeat` (`application/json`)
Request (all fields optional):
```json
{
  "battery_pct": 87,
  "storage_free_mb": 120.0,
  "firmware_version": "1.0.0",
  "device_name": "Echooooo Desk Node",
  "vendor": "esp32",
  "transport": "wifi",
  "ip_address": "192.168.1.42"
}
```
Response (`200`): `{"ok": true, "device": { ... }}`

### `GET /api/devices`
Response (`200`):
```json
{
  "ok": true,
  "online_count": 1,
  "devices": [
    {
      "device_id": "esp32-s3-desk01",
      "vendor": "esp32",
      "device_name": "Echooooo Desk Node",
      "firmware_version": "1.0.0",
      "battery_pct": 87,
      "storage_free_mb": 120.0,
      "transport": "wifi",
      "ip_address": "192.168.1.42",
      "chunks_ingested": 12,
      "last_seen_at": "2026-12-14T14:05:00+08:00",
      "last_sync_at": "2026-12-14T14:04:45+08:00",
      "online": true
    }
  ]
}
```

### `GET /api/hardware/events?limit=30`
Returns recent hardware ingestion, heartbeat, simulation, and auto-summary events (newest first) along with `auto_summarize` status.

### `POST /api/devices/simulate` (`application/json`, optional)
Injects a simulated hardware recording & device check into SQLite and Obsidian to verify the end-to-end pipeline without physical hardware.

---

## 6. Audio & Hardware Ingestion Endpoints

### `POST /api/audio/upload` (`multipart/form-data`)
iOS companion upload endpoint:
- `file`: binary `.m4a` / `.wav` / `.aac`
- `chunk_id`: string (UUID, idempotent key)
- `recorded_at`: ISO-8601 timestamp string
- `duration_sec`: float string (e.g. `"12.4"`)
- `saved_silence_sec`: float string (e.g. `"48.0"`)
- `is_highlight`: `"true"` | `"false"`
- `highlight_note`: string (optional)
- `device_name`: string (optional)
- `session_id`: string (optional, session grouping ID)
- `session_label`: string (optional, human-readable session label)
- `force_transcribe`: `"true"` | `"false"` (optional; bypasses pre-enhancement low-energy silence gate for manual recordings)
- Query param `?sync=1` (optional, default `0` for background queue; if `1`, awaits ASR completion before returning)

Response (`200`):
```json
{
  "ok": true,
  "chunk_id": "...",
  "task_id": "...",
  "status": "queued",
  "duplicate": false,
  "transcript": ""
}
```

### `POST /api/ingest/audio` (`multipart/form-data`)
Unified chunk/streaming audio ingestion endpoint for ESP32, Omi, and custom hardware:
- `file`: binary audio payload (`pcm16` raw s16le, `opus`, `adpcm`, `wav`, `m4a`, etc.)
- `device_type`: `"esp32"` | `"omi"` | `"ios"` | `"mac"` | `"custom"` (default `"esp32"`)
- `device_id`: hardware identifier string
- `device_name`: friendly name (optional)
- `session_id`: recording session identifier (optional)
- `session_label`: human-readable session label (optional)
- `seq`: integer sequence string (combined with `session_id` for idempotent retry)
- `chunk_id`: explicit idempotent key (optional; synthesized from `device_type`+`device_id`+`session_id`+`seq` if omitted)
- `codec`: `"pcm16"` | `"opus"` | `"adpcm"` | `"wav"` | `"m4a"` (default `"m4a"`)
- `sample_rate`: integer string (`8000`–`48000`, default `"16000"`)
- `channels`: `"1"` | `"2"` (default `"1"`)
- `recorded_at`: ISO-8601 timestamp (optional)
- `duration_sec`: float string (optional)
- `saved_silence_sec`: float string (optional)
- `is_highlight`: `"true"` | `"false"` (default `"false"`)
- `highlight_note`: string (optional)
- `force_transcribe`: `"true"` | `"false"` (optional)
- Query param `?sync=1` (optional, default `0`)

Response (`200`):
```json
{
  "ok": true,
  "chunk_id": "esp32_sim-esp32-s3-01_s01_seq1",
  "task_id": "audio_...",
  "status": "done",
  "duplicate": false,
  "transcript": "...",
  "device_type": "esp32",
  "device_id": "sim-esp32-s3-01",
  "session_id": "s01",
  "session_label": "",
  "seq": 1,
  "codec": "pcm16"
}
```

### `WS /ws/ingest/stream` (alias `WS /ws/ingest/esp32`)
Streaming WebSocket audio ingestion (ideal for 0-PSRAM MCUs such as FoloToy AI Passport streaming small 120ms frames):
- Auth via header `X-Device-Token` / `X-EchoBean-Token` / `Authorization: Bearer ...` or query `?token=...`.
- Text control frames:
  - `{"type": "start", "device_type": "esp32", "device_id": "...", "session_id": "...", "codec": "adpcm", "sample_rate": 16000, "channels": 1, "chunk_sec": 15, "sync": true}` (supported `codec`: `"pcm16"` | `"adpcm"` | `"opus"`, where `"adpcm"` is headerless 4-bit IMA-ADPCM `low_nibble_first`) -> server replies `{"ok": true, "event": "ready", "session_id": "..."}`.
  - `{"type": "highlight", "note": "passport_up_key"}` -> marks the active streaming buffer `is_highlight=true` with `highlight_note` and replies `{"ok": true, "event": "highlight_recorded", "note": "passport_up_key", "session_id": "..."}`.
  - `{"type": "flush"}` / `{"type": "commit"}` -> immediately commits current buffer to ASR and replies `{"ok": true, "event": "chunk_committed", "task_id": "...", "seq": 1, "status": "done", "codec": "adpcm", "is_highlight": true, "transcript": "..."}`.
  - `{"type": "stop"}` -> flushes any buffered audio, responds `chunk_committed` or `{"ok": true, "event": "stopped"}`, and closes the session.
- Binary frames: small audio frames (`<= 4KB`, e.g., `960B` per 120ms 4:1 IMA-ADPCM frame @ 16kHz mono) accumulated server-side up to `chunk_sec` and automatically committed to the ASR pipeline.

### `POST /api/ingest/file` (`multipart/form-data`, optional `?sync=1`)
Full-file hardware sync endpoint with `safe_to_delete` acknowledgement (used by Plaud SDK bridge and portable recorders):
- `file`: full audio file (`.m4a` / `.wav` / `.mp3` / `.opus` / `.aac`)
- `hardware_file_id`: unique hardware file identifier (idempotent key)
- `device_id`: hardware device ID
- `vendor`: vendor identifier (default `"plaud"`)
- `device_name`: friendly device name
- `recorded_at`: ISO-8601 timestamp string
- `capture_mode`: `"ambient"` | `"call"`
- `is_highlight`: `"true"` | `"false"`
- `highlight_note`: string (optional)

Response (`200`):
```json
{
  "ok": true,
  "segment_id": "audio_abc123def456",
  "task_id": "audio_abc123def456",
  "hardware_file_id": "plaud_hw_001",
  "duplicate": false,
  "status": "done",
  "capture_mode": "call",
  "safe_to_delete": true,
  "transcript": "...",
  "error": null
}
```

For local recorder cleanup, only `safe_to_delete: true` acknowledges durable storage. A missing or false acknowledgement, even on an otherwise successful or duplicate response, must not delete the source. On the legacy `/api/ingest/audio` fallback, the equivalent field is `audio_saved`. ASR completion is independent of storage acknowledgement.

### `POST /api/ingest/webhook` (`application/json`)
Generic webhook ingestion for external automation, audio URLs, video links, or text notes:
Request (fields optional depending on source payload):
```json
{
  "audio_url": "https://example.com/audio.m4a",
  "url": "https://www.youtube.com/watch?v=...",
  "text": "Optional direct note or transcript snippet",
  "title": "External Webhook Note",
  "source_app": "webhook",
  "device_id": "external-bridge-01",
  "note": "",
  "recorded_at": "2026-12-14T14:15:00+08:00",
  "sync": false
}
```
Response (`200`):
```json
{
  "ok": true,
  "task_id": "...",
  "kind": "audio|clip|highlight",
  "status": "queued|done"
}
```

---

## 7. Integrations & Watch Folder Endpoints

### `POST /api/integrations/plaud/token` (`application/json`, optional body)
Partner token proxy for `Plaud-AI/plaud-sdk-public` integrations:
Request (all fields optional; falls back to `plaud_client_id`, `plaud_api_key`, `plaud_api_base` in config):
```json
{
  "client_id": "...",
  "api_key": "...",
  "api_base": "https://platform.plaud.cn/api"
}
```
Response (`200`, when unconfigured):
```json
{
  "ok": false,
  "configured": false,
  "error": "Plaud partner credentials not configured",
  "setup_guide": "docs/PLAUD_ADAPTER.md",
  "hint": "..."
}
```
Response (`200`, on success):
```json
{
  "ok": true,
  "configured": true,
  "access_token": "...",
  "expires_in": 3600
}
```

### `GET /api/watch-folder/status`
Returns Watch Folder monitor state and recent ingested files:
```json
{
  "ok": true,
  "enabled": true,
  "running": true,
  "folders": ["~/Documents/PlaudExports"],
  "poll_sec": 5,
  "processed_count": 3,
  "last_scan_at": "2026-12-14T14:20:00+08:00",
  "last_error": "",
  "recent_files": [
    {
      "filename": "meeting.m4a",
      "path": "~/Documents/PlaudExports/meeting.m4a",
      "task_id": "audio_...",
      "status": "done",
      "ingested_at": "2026-12-14T14:19:58+08:00"
    }
  ]
}
```

### `PUT /api/watch-folder/config` (`application/json`)
Request (partial update supported):
```json
{
  "enabled": true,
  "folders": ["~/Documents/PlaudExports"],
  "poll_sec": 5
}
```
Response (`200`): Updated status object (same schema as `GET /api/watch-folder/status` with `"ok": true`).

### `POST /api/watch-folder/scan` (`application/json`, optional body)
Triggers an immediate scan across configured folders with SHA-256 deduplication:
Request (optional): `{"sync": true}`
Response (`200`):
```json
{
  "ok": true,
  "scanned_files": 1,
  "ingested_count": 1,
  "skipped_count": 0,
  "ingested_tasks": [],
  "status": { ... }
}
```

---

## 8. Video Clip, Highlight, Tasks, Daily Summary & Sync Endpoints

### `POST /api/clip/preview` (`application/json`)
Lightweight URL classification & safety validation without downloading media (supports YouTube, Bilibili, Douyin, Xiaohongshu, Podcast RSS/Xiaoyuzhou/Apple Podcasts, Direct Media `.mp3`/`.m4a`/`.wav`/`.mp4`/`.aac`/`.opus`/`.ogg`/`.webm`, and Web Articles; rejects `file://` and private/loopback SSRF targets):
Request: `{"text": "分享文案或链接", "source_app": ""}` (or `{"url": "..."}`)
Response (`200`):
```json
{
  "ok": true,
  "url": "https://www.xiaoyuzhoufm.com/episode/...",
  "platform": "podcast",
  "platform_label": "播客",
  "supported": true,
  "suggested_title": "...",
  "suggested_author": "",
  "error": ""
}
```

### `POST /api/clip` (`application/json`)
Request:
```json
{
  "url": "https://www.youtube.com/watch?v=...",
  "source_app": "youtube",
  "note": "",
  "clipped_at": "2026-12-12T15:00:00+08:00",
  "sync": false
}
```
Response (`200`):
```json
{
  "ok": true,
  "task_id": "...",
  "clip_id": "...",
  "status": "queued",
  "url": "..."
}
```

### `POST /api/highlight` (`application/json`)
Request: `{"timestamp": "ISO-8601", "note": "重要灵感"}`
Response (`200`): `{"ok": true, "task_id": "..."}`

### `GET /api/tasks?date=YYYY-MM-DD&limit=50`
Response (`200`):
```json
{
  "date": "2026-12-14",
  "tasks": [
    {
      "id": "audio_abc123",
      "kind": "audio",
      "status": "done",
      "title": "语音切片 00:13",
      "local_hhmm": "00:13",
      "source_url": null,
      "author": null,
      "platform": null,
      "transcript": "...",
      "duration_sec": 18.5,
      "saved_silence_sec": 42.0,
      "is_highlight": false,
      "highlighted": false,
      "highlight_note": "",
      "has_audio": true,
      "audio_url": "/api/segments/audio_abc123/audio",
      "asr_engine": "sensevoice",
      "session_id": "",
      "session_label": "",
      "device_type": "ios",
      "stage": "done",
      "stage_label": "已完成",
      "progress_pct": 100,
      "cover_url": "",
      "publish_date": "",
      "description": "",
      "tags": [],
      "insights": {
        "one_liner": "...",
        "key_points": ["..."],
        "golden_quotes": ["..."],
        "action_items": ["..."],
        "tags": ["..."],
        "flashcards": [{"front": "...", "back": "..."}],
        "generated_at": "2026-12-14T00:13:02+08:00",
        "mode": "local",
        "model": "local-extractive"
      },
      "created_at": "2026-12-14T00:13:00+08:00",
      "error": null
    }
  ]
}
```

### `GET /api/segments/{segment_id}/audio`
Streams the recorded `.m4a`/`.wav` audio file (`200`, `audio/mp4` or `audio/wav`) for native playback in Mac and iOS apps.

### `POST /api/segments/{segment_id}/retranscribe` (`application/json`, optional)
Request: `{"engine": "auto|sensevoice|mlx-whisper|whisper-cli"}` (optional; for `audio` segments, always runs with `force_transcribe=true`; for `clip` segments, retries the clip extraction pipeline)
Response (`200`): `{"ok": true, "task": { ... }}`

### `POST /api/clip/{task_id}/retry`
Retries an existing `clip` task (alias for clip retry via `/retranscribe`).
Response (`200`): `{"ok": true, "task_id": "...", "status": "done|error", "task": { ... }, "error": null}`

### `DELETE /api/segments/{segment_id}`
Deletes segment record, local audio file, and any orphan exported clip Markdown note, then refreshes Obsidian export.
Response (`200`): `{"ok": true, "deleted_id": "..."}`

### `POST /api/segments/{segment_id}/insights` (`application/json`, optional)
Generates (or returns cached) structured AI insights & active-recall flashcards for a recording or video/podcast clip (uses configured/local LLM JSON mode or deterministic offline fallback):
Request (optional): `{"force": false}`
Response (`200`): `{"ok": true, "task_id": "...", "insights": { ... }, "task": { ... }}`

### `POST /api/segments/{segment_id}/chat` (`application/json`)
Multi-turn follow-up Q&A anchored to a specific segment and its related historical memories:
Request: `{"question": "...", "history": [{"role": "user|assistant", "content": "..."}]}`
Response (`200`): `{"ok": true, "task_id": "...", "question": "...", "answer": "...", "mode": "llm|local", "model": "...", "suggested_followups": ["..."], "related_ids": ["..."]}`

### `GET /api/segments/{segment_id}/related?limit=5`
Finds topically related past recordings and clips (excluding self) using lexical/tag/platform overlap:
Response (`200`): `{"ok": true, "task_id": "...", "related": [{"task_id": "...", "date": "...", "title": "...", "kind": "...", "platform": "...", "snippet": "...", "score": 3.5, "shared_terms": ["..."]}]}`

### `POST /api/segments/{segment_id}/highlight` (`application/json`)
Persists highlight / star toggle (and optional note) for a segment:
Request: `{"highlighted": true, "note": "可选备注"}`
Response (`200`): `{"ok": true, "task_id": "...", "highlighted": true, "is_highlight": true, "task": { ... }}`

### `PATCH /api/daily/{date}/todos` (`application/json`)
Persists checkbox completion states for daily summary action items:
Request: `{"todo_key": "整理产品评审纪要", "completed": true}` or `{"states": {"待办A": true, "待办B": false}}`
Response (`200`): `{"ok": true, "date": "2026-12-14", "todo_states": {"整理产品评审纪要": true}}`

### `GET /api/activity?days=84`
Returns daily recording/clip/highlight counts, speech duration, intensity `level` (`0..4`), and consecutive `streak_days` for the activity heatmap.

### `POST /api/ask` (`application/json`)
Cross-source memory Q&A over SQLite FTS5 voice/clip memories, daily summaries, and mtime-cached Obsidian Vault Markdown notes:
Request: `{"question": "...", "days": 90, "limit": 8, "include_obsidian": true, "history": [], "task_id": null, "session_id": null}`
Response (`200`): `{"ok": true, "question": "...", "answer": "...", "mode": "llm|local", "citations": [...], "suggested_followups": ["..."], "obsidian_matched": 1, "obsidian_scanned": 12}`

### `GET /api/daily?date=YYYY-MM-DD`
Response (`200`):
```json
{
  "date": "2026-12-14",
  "stats": {
    "audio_chunks": 3,
    "speech_sec": 54.0,
    "saved_silence_sec": 128.0,
    "clips_count": 1,
    "highlights_count": 1
  },
  "tasks": [],
  "transcript_markdown": "...",
  "summary_markdown": "...",
  "summary_structured": {
    "overview": "...",
    "key_points": ["..."],
    "todos": [{"text": "...", "done": false}],
    "video_cards": [{"title": "...", "author": "...", "platform": "...", "url": "...", "takeaway": "..."}],
    "highlights": [{"time": "00:13", "note": "...", "transcript": "..."}],
    "tags": ["#echobean"]
  },
  "todo_states": {"...": true},
  "obsidian_daily_path": "...",
  "notebooklm_daily_path": "..."
}
```

### `POST /api/summarize` (`application/json`)
Request: `{"date": "YYYY-MM-DD", "provider": "auto|dsh|openai_compat|offline"}` (provider optional)
Response (`200`):
```json
{
  "ok": true,
  "date": "2026-12-14",
  "used_llm": true,
  "llm_backend": "dsh",
  "llm_error": "",
  "summary_markdown": "...",
  "summary_structured": {
    "overview": "...",
    "key_points": ["..."],
    "todos": [{"text": "...", "done": false}],
    "video_cards": [],
    "highlights": [],
    "tags": []
  },
  "written_paths": ["..."]
}
```

### `POST /api/asr/test` & `POST /api/llm/test` (`application/json`)
Tests configured or override ASR / LLM backends and returns latency + diagnostics.

### `GET /api/gdrive/status` & `POST /api/gdrive/sync`
Returns Google Drive Desktop / `rclone` status (`desktop_dirs` like `~/Library/CloudStorage/GoogleDrive-.../我的云端硬盘`) and syncs `Daily/` + `NotebookLM/` to cloud `Echooooo/`.

### `POST /api/notebooklm/export` (`application/json`)
Request: `{"date": "YYYY-MM-DD", "days": 7}`
Response (`200`):
```json
{
  "ok": true,
  "export_dir": "...",
  "files": ["..."]
}
```

---

## 9. Sessions, Transcript Polish, Personal Glossary & Grouped Search (v1.6.1+)

- `GET /api/sessions?date=YYYY-MM-DD`: Lists persisted recording sessions for a date.
- `GET /api/sessions/{session_id}`: Fetches a single session record and its segments.
- `PATCH /api/sessions/{session_id}`: Updates session title or persists checkbox states (`todo_states`).
- `POST /api/sessions/{session_id}/summarize`: Generates (or refreshes with `{"force": true}`) chaptered AI session summaries, topics, and action items.
- `POST /api/sessions/{session_id}/polish`: Batch-polishes segments within a session via LLM.
- `POST /api/sessions/{session_id}/split`: Splits a session starting from a given `task_id` into a new session.
- `POST /api/sessions/merge`: Merges multiple `session_ids` chronologically and renumbers segment `seq`.
- `POST /api/segments/{segment_id}/polish`: Runs optional LLM transcript polish (preserving raw `transcript` and saving `polished_transcript` + suggested glossary terms).
- `PATCH /api/segments/{segment_id}/transcript`: Saves user-edited `polished_transcript`, refreshes Obsidian exports, broadcasts SSE `task.done`, and optionally teaches a glossary alias.
- `GET /api/glossary`, `POST /api/glossary`, `PATCH /api/glossary/{term_id}`, `DELETE /api/glossary/{term_id}`: CRUD for personal terminology & pronunciation aliases (duplicate canonical names return HTTP `409`).
- `GET /api/search?q=...&scope=day|all&date=YYYY-MM-DD`: Glossary-expanded search returning session-grouped matches and boundary snippets.

---

## 10. Third-Party Ecosystem Integrations (v1.6.1+)

### Plaud OAuth & Cloud Sync
- `POST /api/integrations/plaud/token` & `POST /api/integrations/plaud/partner-token`: Exchanges Partner credentials for an access token.
- `GET /api/integrations/plaud/oauth/status`: Returns OAuth connection status and granted scopes.
- `POST /api/integrations/plaud/oauth/start`: Starts local loopback PKCE OAuth authorization flow and returns `authorize_url`.
- `POST /api/integrations/plaud/oauth/disconnect`: Clears stored Plaud OAuth tokens.
- `GET /api/integrations/plaud/recordings`: Lists recent Plaud cloud recordings.
- `POST /api/integrations/plaud/sync`: Pulls Plaud recordings/transcripts into Echooooo (with SSRF validation and 200 MB streaming cap).

### Apple Voice Memos
- `GET /api/integrations/voice-memos/status`: Reports permission/directory status, iCloud/local `.qta`/`.m4a` discovery, and inbox shortcut readiness.
- `GET /api/integrations/voice-memos/list?limit=50`: Lists detected Voice Memos with duration, timestamp, and Apple native transcript availability.
- `POST /api/integrations/voice-memos/sync`: Triggers incremental scan/import of Voice Memo files (optional specific `file_paths`).

### Feishu / Lark
- `GET /api/integrations/feishu/status`: Reports Webhook, OpenAPI app, and `lark-cli` availability.
- `POST /api/integrations/feishu/test`: Validates webhook URL (SSRF-checked) and sends a test card / checks OpenAPI credentials.
- `POST /api/integrations/feishu/push-daily`: Pushes a `YYYY-MM-DD` daily summary card to Feishu/Lark webhook.
- `POST /api/integrations/feishu/export-doc`: Exports a `YYYY-MM-DD` daily summary to a Feishu Docx document.
- `POST /api/integrations/feishu/export-bitable`: Appends daily summary / action items to a Feishu Bitable table.
- `GET /api/integrations/feishu/minutes` & `POST /api/integrations/feishu/sync-minute`: Lists and imports Feishu Minutes transcripts into Echooooo.
