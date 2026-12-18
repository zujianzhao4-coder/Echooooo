# Plaud Dual-Track Capture Adapter

EchoBean supports **Plaud Note / NotePin** and generic hardware recorders via a clean dual-track integration architecture that keeps proprietary vendor SDK binaries completely outside this repository.

> **Security & Compliance Rule**: Never commit closed-source `.framework`, `.xcframework`, `.aar`, or real Partner API credentials into Git.

---

## Track A: Plaud Partner SDK / Wi-Fi Fast Transfer (Enterprise / Developer)

1. **Swift Protocol Contract**: [`HardwareCaptureAdapter.swift`](HardwareCaptureAdapter.swift) defines the vendor-neutral Swift protocol (`scan`, `bind`, `listFiles`, `pullViaWiFi`, `ackCleanup`) along with `HardwareDeviceDescriptor`, `HardwareAudioFile`, and `TransferReceipt`.
2. **Partner Credentials**: Copy [`PartnerConfig.xcconfig.example`](PartnerConfig.xcconfig.example) to a gitignored `PartnerConfig.xcconfig` (or configure `plaud_client_id` / `plaud_api_key` in EchoBean Settings or `PLAUD_CLIENT_ID` / `PLAUD_API_KEY` env vars).
3. **Token Exchange**: EchoBean exposes `POST /api/integrations/plaud/token` to exchange Partner credentials cleanly (or return an actionable setup guide when credentials are unconfigured).
4. **Idempotent Full-File Sync & Safe Cleanup**:
   - Upload pulled files via `POST /api/ingest/file` with `hardware_file_id`, `device_id`, `vendor=plaud`, and `capture_mode` (`ambient` | `call`).
   - EchoBean returns `"safe_to_delete": true` **only after** the audio file is durably written to disk and committed to SQLite.
   - [`plaud_bridge.py`](plaud_bridge.py) is the Track A manifest/folder uploader that emits cleanup acknowledgement receipts (`--cleanup-out`). For continuous directory watching, Plaud cloud token pulling (`--mode plaud-api`), or Omi/wearable webhook relaying (`--mode webhook-relay`), use the standalone CLI at [`scripts/plaud_bridge.py`](../../scripts/plaud_bridge.py) (documented in [`docs/PLAUD_ADAPTER.md`](../../docs/PLAUD_ADAPTER.md)).

Example CLI usage:

```bash
python -m adapters.plaud.plaud_bridge \
  --server http://127.0.0.1:8765 \
  --source-dir ~/Downloads/PlaudExports \
  --capture-mode ambient \
  --sync \
  --cleanup-out ./cleanup_receipts.json
```

---

## Track B: Personal Zero-Credential Watch Folder

Individual users without Plaud Partner API credentials can export audio files (`.m4a`, `.mp3`, `.wav`, `.opus`, `.ogg`) from Plaud Desktop / mobile share / voice recorder into any local or iCloud/Drive folder monitored by [`adapters/watch_folder/watcher.py`](../watch_folder/watcher.py):

- Configure monitored folders via `PUT /api/watch-folder/config` or `POST /api/config`.
- Trigger immediate ingestion via `POST /api/watch-folder/scan` or let background polling ingest stabilized files automatically.
- Deduplication uses content **SHA-256** (`watch_<sha256[:24]>`) + SQLite `watch_folder_seen` tracking so exported files are never transcribed twice.
