# Security Policy

## Supported Versions

| Version | Supported |
|---|---|
| `1.6.x` | Yes |
| `< 1.6.0` | No |

---

## Local-First Privacy Guarantees

Echooooo is engineered to keep your voice recordings, transcripts, and knowledge notes under your own control:

1. **Local Storage by Default**: Audio captures, SQLite task records, and model weights remain on your local machine (`~/.local/share/echooooo/`, `~/.config/echooooo/`, and `~/.cache/echooooo/models/`, with legacy `~/.local/share/echobean/` compatibility). `config.json` is written atomically with `0600` owner-only permissions.
2. **Offline Local Transcription**: Local transcription (`SenseVoiceSmall` via `sherpa-onnx`, `mlx-whisper`, `whisper-cli`, or `faster-whisper`) performs no outbound audio uploads. Cloud ASR (`asr_mode: "cloud"`) and external LLM APIs are opt-in. Local Ollama / LM Studio endpoints run on loopback without requiring an API key.
3. **Secret Masking & Origin Binding**: `GET /api/config` masks stored credentials (`llm_api_key`, `asr_cloud_api_key`, `plaud_api_key`, `feishu_app_secret`, `feishu_webhook_secret`) as `"***"`. Connection test endpoints never forward stored API keys to an overridden `base_url` whose origin differs from the saved configuration.
4. **LAN Pairing, SSRF & Health Redaction**: Setting `pairing_token` enforces constant-time token verification (`hmac.compare_digest`) across HTTP and WebSocket endpoints via `X-EchoBean-Token`, `X-Device-Token`, `Authorization: Bearer`, or `?token=`. Unauthenticated or cross-origin `GET /api/health` responses redact local directory paths and cloud account paths while reporting `token_required` and `auth_ok`. Outbound webhooks, video/media fetchers, and Playwright requests block loopback, private, link-local, and metadata IP ranges.
5. **Signed macOS OTA Updates**: Built-in `EchoUpdater` verifies SHA-256 digests and pinned Ed25519 signatures over HTTPS before extracting or replacing `Echooooo.app`, and `scripts/release_mac_update.py` rejects symlink escapes when verifying release archives.
6. **Zero Closed-Source Binaries or Hardcoded Credentials**: Proprietary SDK artifacts (`*.framework`, `*.xcframework`, `*.aar`), local Wi-Fi configs (`firmware/**/config.h`), `PartnerConfig.xcconfig`, `.env`, personal emails, and `/Users/<name>` paths are excluded by `.gitignore` and enforced by CI checks.

---

## Reporting a Vulnerability

**Please do NOT open a public GitHub issue for suspected security vulnerabilities, credential leaks, or remote execution bugs.**

Instead, please report them privately:
- Preferred: Open a private advisory via [GitHub Security Advisories](https://github.com/zujianzhao4-coder/Echooooo/security/advisories/new).
- Include:
  1. Affected component (`backend/`, `mac-app/`, `firmware/`, `adapters/`, or `.github/` workflows).
  2. Reproduction steps or proof-of-concept request/payload.
  3. Potential impact and suggested remediation, if known.

### Response Timeline
- **Acknowledgement**: Within **72 hours** of report receipt.
- **Triage & Assessment**: Within **7 days**.
- **Patch & Coordinated Disclosure**: Confirmed vulnerabilities are prioritized for a patch release and credited in [`CHANGELOG.md`](CHANGELOG.md) (unless anonymity is requested).
