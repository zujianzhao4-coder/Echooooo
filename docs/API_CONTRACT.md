# EchoBean (录音豆) Shared API & Discovery Contract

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

## 3. Authentication
- Optional local pairing token via header `X-EchoBean-Token: <token>` (or query `?token=...`).
- If `pairing_token` is empty in server config (or `token_required=0`), requests on LAN/loopback are accepted without token. If set, both iOS and Mac UI pass `X-EchoBean-Token`.

## 4. Backend REST Endpoints (`http://<host>:<port>`)

### `GET /api/health`
Returns server & engine readiness:
```json
{
  "ok": true,
  "service": "echobean-backend",
  "version": "1.0.0",
  "port": 8765,
  "lan_ip": "192.168.x.x",
  "hostname": "MacBookPro.local",
  "pairing_url": "echobean://pair?host=192.168.x.x&port=8765&token=...&name=...",
  "asr_engine": "whisper-cli",
  "asr_ready": true,
  "asr_model": "ggml-small.bin",
  "yt_dlp_ready": true,
  "ffmpeg_ready": true,
  "obsidian_dir": "~/Documents/Obsidian Vault/EchoBean",
  "notebooklm_dir": "~/Workspace/echo-bean/data/NotebookLM_Sources",
  "cloud_dirs_detected": [],
  "sync_dirs": []
}
```

### `POST /api/audio/upload` (`multipart/form-data`)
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
      "highlight_note": "",
      "has_audio": true,
      "audio_url": "/api/segments/audio_abc123/audio",
      "asr_engine": "sensevoice",
      "session_id": "",
      "session_label": "",
      "device_type": "ios",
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
Deletes segment record and local audio file, refreshes Obsidian export.
Response (`200`): `{"ok": true, "deleted_id": "..."}`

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

### `POST /api/llm/test` (`application/json`)
Request (all fields optional; falls back to saved config):
`{"provider": "auto|dsh|openai_compat|offline", "base_url": "...", "model": "...", "api_key": "..."}`
Response (`200`):
```json
{
  "ok": true,
  "llm_backend": "dsh",
  "reply": "连接正常",
  "latency_ms": 2840,
  "error": ""
}
```

### `GET /api/gdrive/status`
Response (`200`):
```json
{
  "desktop_available": true,
  "desktop_dirs": ["/Users/.../Library/CloudStorage/GoogleDrive-.../我的云端硬盘"],
  "rclone_available": true,
  "rclone_remotes": ["gdrive-main:"],
  "active_mode": "both",
  "remote_folder": "EchoBean",
  "setup_hint": ""
}
```

### `POST /api/gdrive/sync` (`application/json`)
Request: `{"date": "YYYY-MM-DD", "mode": "auto|desktop|rclone"}` (optional)
Response (`200`):
```json
{
  "ok": true,
  "mode": "desktop+rclone",
  "synced_files": ["..."],
  "errors": []
}
```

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

### `GET /api/config` & `POST /api/config`
Fields:
- `obsidian_vault_dir` (default `$HOME/Documents/Obsidian Vault/EchoBean`)
- `sync_dirs` (list of strings, e.g. detected writable `GoogleDrive-*/我的云端硬盘` or custom folders)
- `notebooklm_dir` (default `$HOME/Documents/EchoBean/NotebookLM_Sources`)
- `gdrive_enabled` (bool, default `true`)
- `gdrive_mode` (`auto` | `desktop` | `rclone` | `disabled`)
- `gdrive_desktop_dir` (string, auto-detected or custom writable Drive folder)
- `gdrive_rclone_remote` (string, e.g. `"gdrive-main:"`)
- `gdrive_remote_folder` (string, default `"EchoBean"`)
- `asr_engine` (`auto` | `sensevoice` | `mlx-whisper` | `whisper-cli` | `faster-whisper`)
- `asr_model` (path or model name)
- `llm_provider` (`auto` | `dsh` | `openai_compat` | `offline`)
- `llm_base_url`, `llm_model`, `llm_api_key` (masked as `"***"` on GET if set)
- `pairing_token`
