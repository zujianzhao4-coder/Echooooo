"""Official Plaud Ecosystem integration for Echooooo:

1. Consumer 1-click OAuth 2.0 PKCE + RFC 7591 DCR + Streamable HTTP MCP client (`https://mcp.plaud.ai/mcp`)
   enabling direct listing, transcript/notes reading, audio download -> local SenseVoice, and `web.plaud.ai/s/...` share clipping.
2. Official Plaud Embedded Partner 2-step auth (`Plaud-AI/plaud-sdk-public`):
   POST /oauth/partner/access-token -> POST /open/partner/users/access-token.
"""

from __future__ import annotations

import base64
import hashlib
import http.server
import json
import os
import re
import secrets
import threading
import time
import urllib.parse
import webbrowser
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

import httpx

from backend import __version__, storage, video_clipper
from backend.config import EchoBeanConfig, get_config_path, load_config

_MAX_PLAUD_AUDIO_BYTES = 200 * 1024 * 1024
_ALLOWED_PLAUD_HOSTS = (
    "plaud.ai",
    "plaud.cn",
)


def _is_allowed_plaud_host(host: str) -> bool:
    clean = (host or "").strip().lower().rstrip(".")
    return any(clean == d or clean.endswith("." + d) for d in _ALLOWED_PLAUD_HOSTS)


def _validate_plaud_service_url(raw_url: str, *, label: str = "Plaud URL") -> str:
    clean = (raw_url or "").strip()
    if not clean:
        raise ValueError(f"{label} 不能为空")
    parsed = urllib.parse.urlparse(clean)
    scheme = (parsed.scheme or "").lower()
    host = (parsed.hostname or "").lower()
    if scheme != "https":
        if os.environ.get("ECHOBEAN_ALLOW_INSECURE_PLAUD_URL", "") != "1":
            raise ValueError(f"{label} 必须使用 https://")
    if parsed.username or parsed.password:
        raise ValueError(f"{label} 不能包含内嵌账号密码")
    if not host:
        raise ValueError(f"{label} 缺少域名")
    if os.environ.get("ECHOBEAN_ALLOW_CUSTOM_PLAUD_HOST", "") != "1" and not _is_allowed_plaud_host(host):
        raise ValueError(f"{label} 必须指向官方 plaud.ai / plaud.cn 域名")
    return clean

DEFAULT_PLAUD_OAUTH_ISSUER = "https://mcp.plaud.ai"
DEFAULT_PLAUD_MCP_URL = "https://mcp.plaud.ai/mcp"
DEFAULT_PLAUD_SCOPES = "files-all file-sources file-notes file-audio"

PLAUD_PARTNER_DOMAINS: dict[str, str] = {
    "us": "https://platform-us.plaud.ai/developer/api",
    "global": "https://platform.plaud.ai/developer/api",
    "eu": "https://platform-eu.plaud.ai/developer/api",
    "cn": "https://platform.plaud.cn/developer/api",
}

_EXT_BY_AUDIO_MIME = {
    "audio/mpeg": "mp3",
    "audio/mp3": "mp3",
    "audio/mp4": "m4a",
    "audio/m4a": "m4a",
    "audio/x-m4a": "m4a",
    "audio/wav": "wav",
    "audio/x-wav": "wav",
    "audio/ogg": "ogg",
    "audio/opus": "opus",
    "audio/aac": "aac",
    "audio/flac": "flac",
}


def get_plaud_oauth_store_path() -> Path:
    """Return isolated path for Plaud OAuth registration & token JSON."""
    env_path = os.environ.get("ECHOBEAN_PLAUD_OAUTH_FILE", "").strip()
    if env_path:
        return Path(env_path).expanduser()
    return get_config_path().parent / "plaud_oauth.json"


def _write_private_json(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    try:
        os.chmod(tmp, 0o600)
    except OSError:
        pass
    tmp.replace(path)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass


def _read_private_json(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def _base64url(raw: bytes) -> str:
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def _pkce_pair() -> tuple[str, str]:
    verifier = _base64url(secrets.token_bytes(32))
    challenge = _base64url(hashlib.sha256(verifier.encode("ascii")).digest())
    return verifier, challenge


def _decode_jwt_claims(token: str) -> dict[str, Any]:
    parts = (token or "").split(".")
    if len(parts) < 2:
        return {}
    padded = parts[1] + "=" * ((4 - len(parts[1]) % 4) % 4)
    try:
        raw = base64.urlsafe_b64decode(padded.encode("ascii"))
        obj = json.loads(raw.decode("utf-8"))
        return obj if isinstance(obj, dict) else {}
    except Exception:
        return {}


def normalize_partner_api_base(raw_base: str) -> str:
    clean = (raw_base or "").strip().rstrip("/")
    if not clean:
        return PLAUD_PARTNER_DOMAINS["global"]
    if not clean.startswith(("http://", "https://")):
        clean = "https://" + clean
    parsed = urllib.parse.urlparse(clean)
    path = parsed.path.rstrip("/")
    if path in ("", "/api"):
        path = "/developer/api"
    normalized = f"{parsed.scheme}://{parsed.netloc}{path}"
    return _validate_plaud_service_url(normalized, label="Plaud Partner API 地址")


def exchange_partner_user_token(
    *,
    client_id: str,
    secret_key: str,
    api_base: str = "",
    user_id: str = "echobean-user",
    expires_in: int = 86400,
    http_client: httpx.Client | None = None,
) -> dict[str, Any]:
    """Execute official Plaud Embedded 2-step Partner authentication:
    1) POST /developer/api/oauth/partner/access-token (Basic client_id:secret_key)
    2) POST /developer/api/open/partner/users/access-token (Bearer partner_token -> user_access_token)
    """
    clean_id = client_id.strip()
    clean_secret = secret_key.strip()
    clean_user = (user_id or "echobean-user").strip() or "echobean-user"
    if not clean_id or not clean_secret:
        return {
            "ok": False,
            "configured": False,
            "error": "尚未配置 PLAUD_CLIENT_ID 或 PLAUD_SECRET_KEY / API Key",
            "setup_guide": "docs/PLAUD_ADAPTER.md",
            "hint": "个人用户可直接使用上方「Plaud 官方账号一键授权同步」或「自动监听文件夹」免资质接入；开发者可填写 Plaud Developer Portal 的 Client ID 与 Secret Key。",
        }

    base = normalize_partner_api_base(api_base)
    basic = base64.b64encode(f"{clean_id}:{clean_secret}".encode("utf-8")).decode("ascii")
    own_client = http_client is None
    client = http_client or httpx.Client(timeout=12.0)
    try:
        r1 = client.post(
            f"{base}/oauth/partner/access-token",
            headers={
                "Authorization": f"Basic {basic}",
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json",
            },
            data={"grant_type": "client_credentials"},
        )
        r1.raise_for_status()
        p1 = r1.json() if r1.content else {}
        partner_token = str(
            p1.get("access_token")
            or (p1.get("data") or {}).get("access_token")
            or ""
        ).strip()
        if not partner_token:
            err = str(p1.get("error_description") or p1.get("message") or p1.get("error") or "Missing partner access_token")
            return {"ok": False, "configured": True, "error": err, "setup_guide": "docs/PLAUD_ADAPTER.md"}

        r2 = client.post(
            f"{base}/open/partner/users/access-token",
            headers={
                "Authorization": f"Bearer {partner_token}",
                "Content-Type": "application/json",
                "Accept": "application/json",
            },
            json={"user_id": clean_user, "expires_in": max(600, min(86400, int(expires_in)))},
        )
        r2.raise_for_status()
        p2 = r2.json() if r2.content else {}
        user_token = str(
            p2.get("access_token")
            or (p2.get("data") or {}).get("access_token")
            or ""
        ).strip()
        if not user_token:
            err = str(p2.get("error_description") or p2.get("message") or p2.get("error") or "Missing user access_token")
            return {"ok": False, "configured": True, "error": err, "setup_guide": "docs/PLAUD_ADAPTER.md"}

        claims = _decode_jwt_claims(user_token)
        return {
            "ok": True,
            "configured": True,
            "partner_access_token": partner_token,
            "access_token": user_token,
            "expires_in": int(p2.get("expires_in") or (p2.get("data") or {}).get("expires_in") or 86400),
            "token_type": str(p2.get("token_type") or "Bearer"),
            "api_base": base,
            "jwt_client_id": claims.get("client_id") or clean_id,
        }
    except httpx.HTTPStatusError as exc:
        body_preview = (exc.response.text or "")[:240]
        return {
            "ok": False,
            "configured": True,
            "error": f"Plaud Partner API HTTP {exc.response.status_code}: {body_preview}",
            "setup_guide": "docs/PLAUD_ADAPTER.md",
        }
    except Exception as exc:
        return {
            "ok": False,
            "configured": True,
            "error": str(exc).strip()[:280],
            "setup_guide": "docs/PLAUD_ADAPTER.md",
        }
    finally:
        if own_client:
            client.close()


# MARK: - Official Plaud OAuth 2.0 PKCE + Streamable HTTP MCP Client

_OAUTH_STATE_LOCK = threading.RLock()
_PENDING_OAUTH_FLOW: dict[str, Any] = {
    "status": "idle",  # idle | awaiting_browser | exchanging | connected | error
    "error": "",
    "auth_url": "",
    "started_at": 0.0,
    "server": None,
    "cancel_event": None,
}


def _issuer_from_mcp_url(mcp_url: str) -> str:
    clean = (mcp_url or DEFAULT_PLAUD_MCP_URL).strip().rstrip("/")
    if clean.endswith("/mcp"):
        return clean[:-4]
    return clean or DEFAULT_PLAUD_OAUTH_ISSUER


def _discover_oauth_metadata(issuer: str, client: httpx.Client) -> dict[str, str]:
    base = _validate_plaud_service_url(issuer.rstrip("/"), label="Plaud OAuth Issuer")
    fallback = {
        "issuer": base + "/",
        "authorization_endpoint": f"{base}/authorize",
        "token_endpoint": f"{base}/token",
        "revocation_endpoint": f"{base}/revoke",
        "registration_endpoint": f"{base}/register",
    }
    try:
        resp = client.get(f"{base}/.well-known/oauth-authorization-server", timeout=8.0)
        if resp.status_code == 200:
            data = resp.json()
            if isinstance(data, dict) and data.get("authorization_endpoint") and data.get("token_endpoint"):
                merged = dict(fallback)
                for key in (
                    "issuer",
                    "authorization_endpoint",
                    "token_endpoint",
                    "revocation_endpoint",
                    "registration_endpoint",
                ):
                    val = data.get(key)
                    if isinstance(val, str) and val.strip():
                        try:
                            merged[key] = _validate_plaud_service_url(val.strip(), label=f"Plaud OAuth {key}")
                        except ValueError:
                            pass
                return merged
    except Exception:
        pass
    return fallback


def _register_dynamic_client(
    registration_endpoint: str,
    redirect_uri: str,
    client: httpx.Client,
) -> dict[str, Any]:
    resp = client.post(
        registration_endpoint,
        json={
            "client_name": "Echooooo",
            "redirect_uris": [redirect_uri],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
            "scope": DEFAULT_PLAUD_SCOPES,
        },
        timeout=10.0,
    )
    resp.raise_for_status()
    data = resp.json()
    if not isinstance(data, dict) or not data.get("client_id"):
        raise RuntimeError("Plaud OAuth 动态注册未返回 client_id")
    return data


def _save_oauth_tokens(
    *,
    issuer: str,
    client_id: str,
    client_secret: str,
    redirect_uri: str,
    token_payload: dict[str, Any],
    user_info: dict[str, Any] | None = None,
) -> dict[str, Any]:
    store_path = get_plaud_oauth_store_path()
    existing = _read_private_json(store_path)
    now = time.time()
    expires_in = int(token_payload.get("expires_in") or 3600)
    record = {
        "issuer": issuer,
        "client_id": client_id,
        "client_secret": client_secret,
        "redirect_uri": redirect_uri,
        "access_token": str(token_payload.get("access_token") or ""),
        "refresh_token": str(token_payload.get("refresh_token") or existing.get("refresh_token") or ""),
        "token_type": str(token_payload.get("token_type") or "Bearer"),
        "scope": str(token_payload.get("scope") or DEFAULT_PLAUD_SCOPES),
        "scopes": str(token_payload.get("scope") or token_payload.get("scopes") or DEFAULT_PLAUD_SCOPES),
        "expires_at": now + expires_in,
        "updated_at": datetime.now().astimezone().isoformat(timespec="seconds"),
        "user": user_info if user_info is not None else existing.get("user"),
    }
    _write_private_json(store_path, record)
    return record


def get_plaud_oauth_status() -> dict[str, Any]:
    store_path = get_plaud_oauth_store_path()
    data = _read_private_json(store_path)
    token = str(data.get("access_token") or "").strip()
    refresh = str(data.get("refresh_token") or "").strip()
    expires_at = float(data.get("expires_at") or 0.0)
    user = data.get("user") if isinstance(data.get("user"), dict) else {}
    with _OAUTH_STATE_LOCK:
        flow_status = str(_PENDING_OAUTH_FLOW.get("status") or "idle")
        flow_error = str(_PENDING_OAUTH_FLOW.get("error") or "")
        auth_url = str(_PENDING_OAUTH_FLOW.get("auth_url") or "")
    connected = bool(token or refresh)
    if connected and flow_status in ("idle", "awaiting_browser"):
        effective_status = "connected"
    else:
        effective_status = flow_status if flow_status != "idle" else ("connected" if connected else "disconnected")
    user_label = str(
        data.get("user_label")
        or user.get("label")
        or user.get("email")
        or user.get("nickname")
        or user.get("user_id")
        or ""
    )
    return {
        "ok": True,
        "connected": connected,
        "flow_status": effective_status,
        "flow_error": flow_error,
        "error": flow_error,
        "auth_url": auth_url if flow_status == "awaiting_browser" else "",
        "user_label": user_label,
        "account_label": user_label,
        "user": user,
        "expires_at": expires_at,
        "expired": bool(connected and expires_at > 0 and time.time() >= expires_at),
        "scopes": str(data.get("scopes") or data.get("scope") or ""),
        "updated_at": str(data.get("updated_at") or ""),
    }


def disconnect_plaud_oauth() -> dict[str, Any]:
    store_path = get_plaud_oauth_store_path()
    data = _read_private_json(store_path)
    token = str(data.get("access_token") or "").strip()
    client_id = str(data.get("client_id") or "").strip()
    issuer = str(data.get("issuer") or DEFAULT_PLAUD_OAUTH_ISSUER).strip()
    if token and client_id:
        try:
            with httpx.Client(timeout=6.0) as client:
                meta = _discover_oauth_metadata(issuer, client)
                rev_url = meta.get("revocation_endpoint") or f"{issuer.rstrip('/')}/revoke"
                client.post(rev_url, data={"token": token, "client_id": client_id})
        except Exception:
            pass
    try:
        store_path.unlink(missing_ok=True)
    except OSError:
        pass
    with _OAUTH_STATE_LOCK:
        cancel_ev = _PENDING_OAUTH_FLOW.get("cancel_event")
        if isinstance(cancel_ev, threading.Event):
            cancel_ev.set()
        _PENDING_OAUTH_FLOW.update(
            {"status": "idle", "error": "", "auth_url": "", "server": None, "cancel_event": None}
        )
    return {"ok": True, "connected": False}


def _refresh_access_token_if_needed(
    cfg: EchoBeanConfig | None = None,
    *,
    force: bool = False,
    http_client: httpx.Client | None = None,
) -> str:
    store_path = get_plaud_oauth_store_path()
    data = _read_private_json(store_path)
    token = str(data.get("access_token") or "").strip()
    refresh_token = str(data.get("refresh_token") or "").strip()
    expires_at = float(data.get("expires_at") or 0.0)
    if not token and not refresh_token:
        raise RuntimeError("尚未登录 Plaud 官方账号")

    claims = _decode_jwt_claims(token)
    jwt_exp = float(claims.get("exp") or 0.0)
    effective_exp = min(expires_at, jwt_exp) if (expires_at > 0 and jwt_exp > 0) else max(expires_at, jwt_exp)
    if not force and token and (effective_exp == 0 or time.time() < effective_exp - 90):
        return token

    if not refresh_token:
        if token and (effective_exp == 0 or time.time() < effective_exp):
            return token
        raise RuntimeError("Plaud 授权已过期，请重新点击「授权登录 Plaud」")

    issuer = str(data.get("issuer") or _issuer_from_mcp_url(cfg.plaud_mcp_url if cfg else DEFAULT_PLAUD_MCP_URL))
    client_id = str(data.get("client_id") or "").strip()
    client_secret = str(data.get("client_secret") or "").strip()
    own_client = http_client is None
    client = http_client or httpx.Client(timeout=12.0)
    try:
        meta = _discover_oauth_metadata(issuer, client)
        form = {
            "grant_type": "refresh_token",
            "refresh_token": refresh_token,
            "client_id": client_id,
        }
        if client_secret:
            form["client_secret"] = client_secret
        resp = client.post(meta["token_endpoint"], data=form)
        if resp.status_code >= 400:
            raise RuntimeError(f"Plaud 授权刷新失败（HTTP {resp.status_code}），请重新连接 Plaud 账号")
        payload = resp.json()
        saved = _save_oauth_tokens(
            issuer=issuer,
            client_id=client_id,
            client_secret=client_secret,
            redirect_uri=str(data.get("redirect_uri") or ""),
            token_payload=payload,
        )
        return str(saved["access_token"])
    finally:
        if own_client:
            client.close()


def start_plaud_oauth_login(
    *,
    cfg: EchoBeanConfig | None = None,
    open_browser: bool = True,
    timeout_sec: int = 240,
) -> dict[str, Any]:
    """Start RFC 7591 DCR + OAuth 2.0 PKCE login in the user's browser for official Plaud MCP."""
    cfg = cfg or load_config()
    mcp_url = _validate_plaud_service_url((cfg.plaud_mcp_url or DEFAULT_PLAUD_MCP_URL).strip(), label="Plaud MCP URL")
    issuer = _issuer_from_mcp_url(mcp_url)

    with _OAUTH_STATE_LOCK:
        old_cancel = _PENDING_OAUTH_FLOW.get("cancel_event")
        if isinstance(old_cancel, threading.Event):
            old_cancel.set()
        _PENDING_OAUTH_FLOW["server"] = None
        _PENDING_OAUTH_FLOW["cancel_event"] = None

    done_event = threading.Event()
    cancel_event = threading.Event()

    class _CallbackHandler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            return

        def do_GET(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlparse(self.path)
            if parsed.path != "/auth/callback":
                self.send_response(404)
                self.end_headers()
                return
            qs = urllib.parse.parse_qs(parsed.query)
            code = (qs.get("code") or [""])[0].strip()
            state_got = (qs.get("state") or [""])[0].strip()
            err = (qs.get("error") or [""])[0].strip()
            err_desc = (qs.get("error_description") or [""])[0].strip()
            expected_state = getattr(self.server, "expected_state", "")

            if err:
                msg = err_desc or err
                with _OAUTH_STATE_LOCK:
                    _PENDING_OAUTH_FLOW.update({"status": "error", "error": f"Plaud 授权未完成：{msg}"})
                html_body = (
                    "<html><meta charset='utf-8'><body style='font-family:-apple-system;padding:48px;text-align:center'>"
                    "<h2>Plaud 授权已取消或失败</h2><p>请回到 Echooooo 重试。</p></body></html>"
                ).encode("utf-8")
                self.send_response(400)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.end_headers()
                self.wfile.write(html_body)
                done_event.set()
                return

            if not code or state_got != expected_state:
                with _OAUTH_STATE_LOCK:
                    _PENDING_OAUTH_FLOW.update({"status": "error", "error": "OAuth 状态校验不匹配，请重新发起授权"})
                self.send_response(400)
                self.end_headers()
                done_event.set()
                return

            setattr(self.server, "auth_code", code)
            html_body = (
                "<html><meta charset='utf-8'><body style='font-family:-apple-system;background:#f8f8f6;color:#14171a;padding:56px;text-align:center'>"
                "<div style='max-width:420px;margin:0 auto;background:#fff;padding:32px;border-radius:18px;box-shadow:0 8px 28px rgba(0,0,0,0.08)'>"
                "<h2 style='color:#0e8a7e;margin-top:0'>✓ Plaud 已连接至 Echooooo</h2>"
                "<p style='color:#5b6470;font-size:14px'>你可以关闭此标签页，返回 Echooooo 查看并同步你的 Plaud 录音。</p>"
                "</div></body></html>"
            ).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(html_body)
            done_event.set()

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _CallbackHandler)
    port = server.server_address[1]
    redirect_uri = f"http://127.0.0.1:{port}/auth/callback"
    verifier, challenge = _pkce_pair()
    state = secrets.token_urlsafe(24)
    setattr(server, "expected_state", state)
    setattr(server, "auth_code", "")

    try:
        with httpx.Client(timeout=12.0) as client:
            meta = _discover_oauth_metadata(issuer, client)
            reg = _register_dynamic_client(meta["registration_endpoint"], redirect_uri, client)
            client_id = str(reg["client_id"])
            client_secret = str(reg.get("client_secret") or "")
    except Exception:
        try:
            server.server_close()
        except Exception:
            pass
        raise

    params = urllib.parse.urlencode(
        {
            "response_type": "code",
            "client_id": client_id,
            "redirect_uri": redirect_uri,
            "code_challenge": challenge,
            "code_challenge_method": "S256",
            "state": state,
            "scope": DEFAULT_PLAUD_SCOPES,
            "resource": mcp_url,
        }
    )
    auth_url = f"{meta['authorization_endpoint']}?{params}"

    with _OAUTH_STATE_LOCK:
        _PENDING_OAUTH_FLOW.update(
            {
                "status": "awaiting_browser",
                "error": "",
                "auth_url": auth_url,
                "started_at": time.time(),
                "server": server,
                "cancel_event": cancel_event,
            }
        )

    def _wait_and_exchange() -> None:
        try:
            server.timeout = 0.5
            deadline = time.monotonic() + max(5, timeout_sec)
            while not done_event.is_set() and not cancel_event.is_set() and time.monotonic() < deadline:
                with _OAUTH_STATE_LOCK:
                    if _PENDING_OAUTH_FLOW.get("status") != "awaiting_browser":
                        break
                server.handle_request()
            if cancel_event.is_set():
                return
            code = str(getattr(server, "auth_code", "") or "")
            if not code:
                with _OAUTH_STATE_LOCK:
                    if _PENDING_OAUTH_FLOW.get("status") == "awaiting_browser":
                        _PENDING_OAUTH_FLOW.update({"status": "error", "error": "Plaud 浏览器授权超时，请重试"})
                return

            with _OAUTH_STATE_LOCK:
                _PENDING_OAUTH_FLOW.update({"status": "exchanging"})

            with httpx.Client(timeout=15.0) as client:
                form = {
                    "grant_type": "authorization_code",
                    "code": code,
                    "redirect_uri": redirect_uri,
                    "client_id": client_id,
                    "code_verifier": verifier,
                    "resource": mcp_url,
                }
                if client_secret:
                    form["client_secret"] = client_secret
                tok_resp = client.post(meta["token_endpoint"], data=form)
                tok_resp.raise_for_status()
                token_payload = tok_resp.json()

                user_info: dict[str, Any] = {}
                try:
                    mcp_client = PlaudMCPClient(
                        mcp_url=mcp_url,
                        access_token=str(token_payload.get("access_token") or ""),
                        http_client=client,
                    )
                    user_info = mcp_client.get_current_user()
                except Exception:
                    user_info = {}

                _save_oauth_tokens(
                    issuer=issuer,
                    client_id=client_id,
                    client_secret=client_secret,
                    redirect_uri=redirect_uri,
                    token_payload=token_payload,
                    user_info=user_info,
                )
            with _OAUTH_STATE_LOCK:
                _PENDING_OAUTH_FLOW.update({"status": "connected", "error": "", "auth_url": ""})
        except Exception as exc:
            with _OAUTH_STATE_LOCK:
                _PENDING_OAUTH_FLOW.update({"status": "error", "error": str(exc)[:240]})
        finally:
            try:
                server.server_close()
            except Exception:
                pass
            with _OAUTH_STATE_LOCK:
                if _PENDING_OAUTH_FLOW.get("server") is server:
                    _PENDING_OAUTH_FLOW["server"] = None
                    _PENDING_OAUTH_FLOW["cancel_event"] = None

    threading.Thread(target=_wait_and_exchange, name="echobean-plaud-oauth", daemon=True).start()
    if open_browser:
        try:
            webbrowser.open(auth_url)
        except Exception:
            pass
    return {"ok": True, "flow_status": "awaiting_browser", "auth_url": auth_url}


def _parse_mcp_http_response(resp: httpx.Response) -> dict[str, Any]:
    ctype = (resp.headers.get("content-type") or "").lower()
    text = resp.text or ""
    if "text/event-stream" in ctype or text.lstrip().startswith(("event:", "data:")):
        last_json: dict[str, Any] | None = None
        for line in text.splitlines():
            if line.startswith("data:"):
                raw_json = line[5:].strip()
                if not raw_json or raw_json == "[DONE]":
                    continue
                try:
                    parsed = json.loads(raw_json)
                    if isinstance(parsed, dict):
                        last_json = parsed
                except json.JSONDecodeError:
                    continue
        if last_json is not None:
            return last_json
        raise RuntimeError("Plaud MCP SSE 响应中未包含有效 JSON 数据")
    data = resp.json()
    if not isinstance(data, dict):
        raise RuntimeError("Plaud MCP 返回了非 JSON 对象")
    return data


def _extract_mcp_tool_json(rpc_response: dict[str, Any]) -> Any:
    if "error" in rpc_response and rpc_response["error"]:
        err = rpc_response["error"]
        msg = err.get("message") if isinstance(err, dict) else str(err)
        raise RuntimeError(f"Plaud MCP 调用失败：{msg}")
    result = rpc_response.get("result")
    if not isinstance(result, dict):
        return result
    if result.get("isError"):
        content = result.get("content") or []
        texts = [c.get("text", "") for c in content if isinstance(c, dict) and c.get("text")]
        raise RuntimeError(" ".join(texts) or "Plaud MCP 工具返回错误")
    if isinstance(result.get("structuredContent"), (dict, list)):
        return result["structuredContent"]
    content = result.get("content") or []
    for block in content:
        if not isinstance(block, dict):
            continue
        if block.get("type") == "text" and isinstance(block.get("text"), str):
            raw = block["text"].strip()
            if raw.startswith(("{", "[")):
                try:
                    return json.loads(raw)
                except json.JSONDecodeError:
                    pass
            return raw
    return result


def _parse_plaud_duration_sec(meta: dict[str, Any]) -> float:
    if meta.get("duration_sec") is not None:
        return max(0.0, float(meta["duration_sec"] or 0.0))
    if meta.get("duration_ms") is not None:
        return max(0.0, float(meta["duration_ms"] or 0.0) / 1000.0)
    raw = meta.get("duration")
    if raw is None:
        return 0.0
    val = float(raw or 0.0)
    # Plaud's official MCP/Portal schemas report `duration` in milliseconds.
    return max(0.0, val / 1000.0 if val >= 1000 else val)


def _parse_plaud_timestamp_iso(meta: dict[str, Any]) -> str:
    start_raw = meta.get("start_time") or meta.get("created_at") or meta.get("edit_time") or ""
    if isinstance(start_raw, (int, float)) and start_raw > 0:
        sec = start_raw / 1000.0 if start_raw > 10**11 else float(start_raw)
        return datetime.fromtimestamp(sec, tz=timezone.utc).astimezone().isoformat(timespec="seconds")
    if isinstance(start_raw, str) and start_raw.strip():
        return start_raw.strip()
    return ""


class PlaudMCPClient:
    """Minimal Streamable HTTP JSON-RPC 2.0 client for Plaud Official MCP (`https://mcp.plaud.ai/mcp`)."""

    def __init__(
        self,
        *,
        mcp_url: str = DEFAULT_PLAUD_MCP_URL,
        access_token: str | None = None,
        http_client: httpx.Client | None = None,
    ) -> None:
        self.mcp_url = (mcp_url or DEFAULT_PLAUD_MCP_URL).strip()
        self._access_token = access_token
        self._external_client = http_client
        self._session_id: str | None = None
        self._initialized = False
        self._req_id = 0

    def _headers(self, token: str) -> dict[str, str]:
        hdrs = {
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        }
        if self._session_id:
            hdrs["Mcp-Session-Id"] = self._session_id
        return hdrs

    def _next_id(self) -> int:
        self._req_id += 1
        return self._req_id

    def _rpc(self, method: str, params: dict[str, Any] | None = None, *, is_notification: bool = False) -> Any:
        token = self._access_token or _refresh_access_token_if_needed()
        body: dict[str, Any] = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            body["params"] = params
        if not is_notification:
            body["id"] = self._next_id()

        own = self._external_client is None
        client = self._external_client or httpx.Client(timeout=25.0)
        try:
            resp = client.post(self.mcp_url, headers=self._headers(token), json=body)
            if resp.status_code == 401 and self._access_token is None:
                token = _refresh_access_token_if_needed(force=True, http_client=client)
                resp = client.post(self.mcp_url, headers=self._headers(token), json=body)
            resp.raise_for_status()
            sid = resp.headers.get("mcp-session-id") or resp.headers.get("Mcp-Session-Id")
            if sid:
                self._session_id = sid.strip()
            if is_notification or resp.status_code == 202 or not resp.content:
                return None
            return _parse_mcp_http_response(resp)
        finally:
            if own:
                client.close()

    def ensure_initialized(self) -> None:
        if self._initialized:
            return
        self._rpc(
            "initialize",
            {
                "protocolVersion": "2025-03-26",
                "capabilities": {},
                "clientInfo": {"name": "Echooooo", "version": __version__},
            },
        )
        try:
            self._rpc("notifications/initialized", {}, is_notification=True)
        except Exception:
            pass
        self._initialized = True

    def call_tool(self, name: str, arguments: dict[str, Any] | None = None) -> Any:
        self.ensure_initialized()
        rpc_res = self._rpc("tools/call", {"name": name, "arguments": arguments or {}})
        return _extract_mcp_tool_json(rpc_res or {})

    def get_current_user(self) -> dict[str, Any]:
        res = self.call_tool("get_current_user", {})
        if isinstance(res, dict):
            user = res.get("user") if isinstance(res.get("user"), dict) else res
            label = str(
                user.get("email")
                or user.get("nickname")
                or user.get("name")
                or user.get("user_id")
                or user.get("id")
                or ""
            )
            return {**user, "label": label}
        return {}

    def list_recordings(self, *, limit: int = 30, cursor: str | None = None) -> dict[str, Any]:
        args: dict[str, Any] = {"limit": max(1, min(100, int(limit)))}
        if cursor:
            args["cursor"] = cursor
        try:
            res = self.call_tool("list_recordings", args)
        except RuntimeError as exc:
            # Handle legacy Portal accounts explicitly redirected to list_files
            if "list_files" in str(exc):
                res = self.call_tool("list_files", {"page": 1, "page_size": max(1, min(50, int(limit)))})
            else:
                raise
        raw_items: list[dict[str, Any]] = []
        next_cursor = ""
        if isinstance(res, dict):
            next_cursor = str(res.get("next_cursor") or res.get("nextCursor") or "")
            for key in ("recordings", "files", "items", "data"):
                val = res.get(key)
                if isinstance(val, list):
                    raw_items = [x for x in val if isinstance(x, dict)]
                    break
        elif isinstance(res, list):
            raw_items = [x for x in res if isinstance(x, dict)]

        normalized: list[dict[str, Any]] = []
        for item in raw_items:
            fid = str(item.get("file_id") or item.get("id") or "").strip()
            if not fid:
                continue
            title = str(item.get("filename") or item.get("title") or item.get("name") or f"Plaud {fid[:8]}").strip()
            dur_sec = _parse_plaud_duration_sec(item)
            recorded_iso = _parse_plaud_timestamp_iso(item)

            chunk_id = f"hw_plaud_cloud_{fid}"
            normalized.append(
                {
                    "file_id": fid,
                    "title": title,
                    "duration_sec": round(dur_sec, 1),
                    "recorded_at": recorded_iso,
                    "serial_number": str(item.get("serial_number") or ""),
                    "has_transcript": bool(item.get("has_transcript")),
                    "already_synced": storage.has_chunk_id(chunk_id),
                }
            )
        return {"items": normalized, "next_cursor": next_cursor}

    def get_recording(self, file_id: str, *, include_downloads: bool = True) -> dict[str, Any]:
        res = self.call_tool(
            "get_recording",
            {"file_id": file_id, "include_downloads": bool(include_downloads)},
        )
        return res if isinstance(res, dict) else {"raw": res}

    def read_content(self, file_id: str, content_id: str | None = None, *, cursor: str | None = None) -> dict[str, Any]:
        args: dict[str, Any] = {"file_id": file_id}
        if content_id:
            args["content_id"] = content_id
        if cursor:
            args["cursor"] = cursor
        res = self.call_tool("read_content", args)
        if isinstance(res, dict):
            return res
        return {"text": str(res or "")}


def _collect_text_from_read_content(client: PlaudMCPClient, file_id: str, content_id: str | None, max_pages: int = 8) -> str:
    chunks: list[str] = []
    cursor: str | None = None
    for _ in range(max_pages):
        res = client.read_content(file_id, content_id, cursor=cursor)
        for key in ("text", "content", "markdown"):
            if isinstance(res.get(key), str) and res[key].strip():
                chunks.append(res[key].strip())
                break
        else:
            items = res.get("items")
            if isinstance(items, list):
                lines: list[str] = []
                for it in items:
                    if isinstance(it, str):
                        lines.append(it)
                    elif isinstance(it, dict):
                        spk = str(it.get("speaker") or "").strip()
                        txt = str(it.get("content") or it.get("text") or "").strip()
                        if txt:
                            lines.append(f"{spk}: {txt}" if spk else txt)
                if lines:
                    chunks.append("\n".join(lines))
        nxt = res.get("next")
        if isinstance(nxt, dict) and nxt.get("cursor"):
            cursor = str(nxt["cursor"])
        elif isinstance(res.get("next_cursor"), str) and res["next_cursor"]:
            cursor = res["next_cursor"]
        else:
            break
    return "\n\n".join(c for c in chunks if c).strip()


def sync_plaud_recordings(
    *,
    ingest_callback: Callable[..., dict[str, Any]],
    cfg: EchoBeanConfig | None = None,
    file_ids: list[str] | None = None,
    limit: int = 10,
    sync: bool = False,
) -> dict[str, Any]:
    """Pull Plaud recordings (audio -> local SenseVoice or transcript -> direct store) idempotently."""
    cfg = cfg or load_config()
    client = PlaudMCPClient(mcp_url=cfg.plaud_mcp_url)
    wanted_ids = [fid.strip() for fid in (file_ids or []) if fid.strip()]
    if not wanted_ids:
        listing = client.list_recordings(limit=limit)
        wanted_ids = [item["file_id"] for item in listing["items"] if not item["already_synced"]]

    ingested: list[dict[str, Any]] = []
    skipped = 0
    errors: list[str] = []

    with httpx.Client(timeout=120.0, follow_redirects=True) as dl_client:
        for fid in wanted_ids:
            chunk_id = f"hw_plaud_cloud_{fid}"
            if storage.has_chunk_id(chunk_id):
                skipped += 1
                continue
            try:
                inv = client.get_recording(fid, include_downloads=True)
                meta = inv.get("metadata") if isinstance(inv.get("metadata"), dict) else inv
                title = str(meta.get("filename") or meta.get("title") or f"Plaud {fid[:8]}").strip()
                dur_sec = _parse_plaud_duration_sec(meta)
                recorded_at = _parse_plaud_timestamp_iso(meta)

                objects = inv.get("objects") if isinstance(inv.get("objects"), list) else []
                audio_obj = next(
                    (
                        o
                        for o in objects
                        if isinstance(o, dict)
                        and str(o.get("object_type") or o.get("type") or "").lower() in ("file-audio", "audio", "audio_transcoded")
                        and o.get("download_url")
                    ),
                    None,
                )
                transcript_obj = next(
                    (
                        o
                        for o in objects
                        if isinstance(o, dict)
                        and str(o.get("object_type") or o.get("type") or "").lower() in ("transcript", "file-notes", "notes", "file-sources")
                    ),
                    None,
                )

                prebuilt_text = ""
                if (not cfg.plaud_prefer_local_asr or audio_obj is None) and transcript_obj is not None:
                    cid = transcript_obj.get("content_id") or transcript_obj.get("object_id")
                    target_fid = str((inv.get("next") or {}).get("file_id") or fid)
                    prebuilt_text = _collect_text_from_read_content(client, target_fid, str(cid) if cid else None)

                raw_audio = b""
                filename = f"{fid}.mp3"
                codec = "mp3"
                if audio_obj and audio_obj.get("download_url"):
                    # Important: validate SSRF & download presigned audio URL WITHOUT forwarding Plaud OAuth credentials
                    dl_url = str(audio_obj["download_url"]).strip()
                    video_clipper.validate_clip_url(dl_url, resolve_dns=True)
                    with dl_client.stream("GET", dl_url) as dl_resp:
                        dl_resp.raise_for_status()
                        clen = str(dl_resp.headers.get("content-length") or "").strip()
                        if clen.isdigit() and int(clen) > _MAX_PLAUD_AUDIO_BYTES:
                            raise RuntimeError("Plaud 音频文件超过安全大小限制 (200 MB)")
                        buf = bytearray()
                        for chunk in dl_resp.iter_bytes():
                            buf.extend(chunk)
                            if len(buf) > _MAX_PLAUD_AUDIO_BYTES:
                                raise RuntimeError("Plaud 音频文件超过安全大小限制 (200 MB)")
                        raw_audio = bytes(buf)
                        mime = str(audio_obj.get("mime_type") or dl_resp.headers.get("content-type") or "").split(";")[0].lower()
                    codec = _EXT_BY_AUDIO_MIME.get(mime, "mp3")
                    filename = f"{re.sub(r'[^A-Za-z0-9._-]+', '_', title)[:40] or fid}.{codec}"

                if raw_audio:
                    res = ingest_callback(
                        raw_bytes=raw_audio,
                        chunk_id=chunk_id,
                        filename=filename,
                        codec=codec,
                        recorded_at=recorded_at,
                        duration_sec=dur_sec,
                        device_type="plaud",
                        vendor="plaud",
                        device_id="plaud-cloud",
                        device_name="Plaud",
                        session_label="Plaud 官方同步",
                        hardware_file_id=f"plaud_{fid}",
                        capture_mode="ambient",
                        transport="cloud",
                        title_override=title,
                        prebuilt_transcript=prebuilt_text if not cfg.plaud_prefer_local_asr else "",
                        prebuilt_asr_engine="plaud_cloud" if (prebuilt_text and not cfg.plaud_prefer_local_asr) else "",
                        sync=sync,
                    )
                    if res.get("duplicate"):
                        skipped += 1
                    else:
                        ingested.append({"task_id": res.get("task_id"), "file_id": fid, "title": title})
                elif prebuilt_text:
                    # Share link or text-only object (no downloadable audio) -> store cleanly as clip/note task
                    task = storage.create_clip_task(
                        url=fid if fid.startswith("http") else f"https://web.plaud.ai/file/{fid}",
                        source_app="plaud",
                        note="",
                        clipped_at=recorded_at or None,
                        title=title,
                        author="Plaud",
                        platform="plaud",
                        chunk_id=chunk_id,
                        metadata_extra={"plaud_file_id": fid, "stage": "done", "progress_pct": 100},
                    )
                    storage.update_task(
                        task["id"],
                        status="done",
                        transcript=prebuilt_text,
                        duration_sec=dur_sec,
                    )
                    ingested.append({"task_id": task["id"], "file_id": fid, "title": title})
                else:
                    skipped += 1
            except Exception as exc:
                errors.append(f"{fid}: {exc}")

    return {
        "ok": True,
        "ingested_count": len(ingested),
        "skipped_count": skipped,
        "tasks": ingested,
        "errors": errors,
    }


def fetch_plaud_share_link(url: str, cfg: EchoBeanConfig | None = None) -> dict[str, Any]:
    """Resolve a `https://web.plaud.ai/s/...` private share link using the user's authorized Plaud OAuth."""
    cfg = cfg or load_config()
    client = PlaudMCPClient(mcp_url=cfg.plaud_mcp_url)
    inv = client.get_recording(url, include_downloads=False)
    meta = inv.get("metadata") if isinstance(inv.get("metadata"), dict) else inv
    title = str(meta.get("filename") or meta.get("title") or "Plaud 分享记录").strip()
    target_fid = str((inv.get("next") or {}).get("file_id") or url)
    objects = inv.get("objects") if isinstance(inv.get("objects"), list) else []
    content_obj = next(
        (
            o
            for o in objects
            if isinstance(o, dict)
            and str(o.get("object_type") or o.get("type") or "").lower() in ("transcript", "file-notes", "notes", "file-sources")
        ),
        objects[0] if objects and isinstance(objects[0], dict) else None,
    )
    cid = (content_obj.get("content_id") or content_obj.get("object_id")) if isinstance(content_obj, dict) else None
    text = _collect_text_from_read_content(client, target_fid, str(cid) if cid else None)
    return {
        "title": title,
        "author": "Plaud",
        "platform": "plaud",
        "source_url": url,
        "transcript": text,
        "track": "plaud_mcp",
    }
