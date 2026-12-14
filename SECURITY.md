# Security Policy

## Supported Versions

| Version | Supported |
|---|---|
| `1.0.x` | Yes |
| `< 1.0.0` | No |

---

## Local-First Privacy Guarantees

Echooooo is engineered to keep your voice recordings, transcripts, and knowledge notes under your own control:

1. **Local Storage by Default**: Audio captures, SQLite task records, and model weights remain on your local machine (`~/.local/share/echooooo/`, `~/.config/echooooo/`, and `~/.cache/echooooo/models/`, with legacy `~/.local/share/echobean/`, `~/.config/echobean/`, and `~/.cache/echobean/models/` compatibility).
2. **Offline ¥0 Transcription**: Local transcription (`SenseVoiceSmall` via `sherpa-onnx`, `mlx-whisper`, `whisper-cli`, or `faster-whisper`) performs zero outbound network audio uploads. Cloud ASR (`asr_mode: "cloud"`) and LLM summarization (`openai_compat`) are strictly opt-in.
3. **Secret Masking in APIs**: `GET /api/config` masks stored credentials (`llm_api_key`, `asr_cloud_api_key`, `plaud_api_key`) as `"***"` and preserves existing secrets when `"***"` is echoed back in `POST /api/config`.
4. **LAN Pairing & Device Auth**: Setting `pairing_token` enforces constant-time token verification (`hmac.compare_digest`) across HTTP and WebSocket endpoints via `X-EchoBean-Token`, `X-Device-Token`, `Authorization: Bearer`, or `?token=`, and hides the token from unauthenticated `/api/health` responses.
5. **Zero Closed-Source Binaries or Hardcoded Credentials**: Proprietary SDK artifacts (`*.framework`, `*.xcframework`, `*.aar`), local Wi-Fi configs (`firmware/**/config.h`), `PartnerConfig.xcconfig`, `.env`, personal emails, and `/Users/<name>` paths are strictly excluded by `.gitignore` and CI privacy checks.

---

## Reporting a Vulnerability

**Please do NOT open a public GitHub issue for suspected security vulnerabilities, credential leaks, or remote execution bugs.**

Instead, please report them privately:
- Preferred: Open a private advisory via [GitHub Security Advisories](https://github.com/your-org/Echooooo/security/advisories/new).
- Include:
  1. Affected component (`backend/`, `mac-app/`, `firmware/`, `adapters/`, or `.github/` workflows).
  2. Reproduction steps or proof-of-concept request/payload.
  3. Potential impact and suggested remediation, if known.

### Response Timeline
- **Acknowledgement**: Within **72 hours** of report receipt.
- **Triage & Assessment**: Within **7 days**.
- **Patch & Coordinated Disclosure**: Confirmed vulnerabilities are prioritized for a patch release and credited in [`CHANGELOG.md`](CHANGELOG.md) (unless anonymity is requested).
