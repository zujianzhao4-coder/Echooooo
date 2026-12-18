"""Feishu / Lark & Generic Webhook integration for Echooooo.

Supports zero-setup outbound Custom Bot Webhook interactive cards (with optional
HMAC-SHA256 signing), Feishu OpenAPI (Minutes transcript import, Docx read/export,
Bitable record sync), optional authenticated local `lark-cli` fallback, and
generic JSON Webhook delivery.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import ipaddress
import json
import logging
import os
import re
import shutil
import socket
import subprocess
import threading
import time
from datetime import date, datetime
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

import httpx

from backend import exporter, memory_ai, storage
from backend.config import EchoBeanConfig, load_config, resolve_path

logger = logging.getLogger(__name__)

_FEISHU_HOSTS_SUFFIXES = (".feishu.cn", ".larksuite.com", ".larkoffice.com")
_FEISHU_API_HOSTS = {"open.feishu.cn", "open.larksuite.com"}
_FEISHU_TOKEN_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{2,80}$")
_FEISHU_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
_FEISHU_URL_RE = re.compile(
    r"https?://(?:[a-zA-Z0-9-]+\.)*(?:feishu\.cn|larksuite\.com|larkoffice\.com)/"
    r"(minutes|docx|wiki)/([A-Za-z0-9][A-Za-z0-9_-]{5,63})",
    re.IGNORECASE,
)

_TOKEN_CACHE_LOCK = threading.Lock()
_TOKEN_CACHE: dict[tuple[str, str], tuple[str, float]] = {}


def _find_lark_cli_binary() -> str | None:
    if os.environ.get("ECHOBEAN_DISABLE_LARK_CLI", "").strip() == "1":
        return None
    found = shutil.which("lark-cli")
    if found:
        return found
    home_candidate = Path.home() / ".npm-global" / "bin" / "lark-cli"
    if home_candidate.is_file() and os.access(home_candidate, os.X_OK):
        return str(home_candidate)
    return None


def _is_disallowed_webhook_ip(ip_obj: ipaddress.IPv4Address | ipaddress.IPv6Address) -> bool:
    if isinstance(ip_obj, ipaddress.IPv6Address) and ip_obj.ipv4_mapped is not None:
        return _is_disallowed_webhook_ip(ip_obj.ipv4_mapped)
    return bool(
        (not ip_obj.is_global)
        or ip_obj.is_private
        or ip_obj.is_loopback
        or ip_obj.is_link_local
        or ip_obj.is_multicast
        or ip_obj.is_reserved
        or ip_obj.is_unspecified
    )


def _validate_strict_date_str(date_str: str | None) -> str:
    raw = (date_str or "").strip()
    if not raw:
        return date.today().isoformat()
    if not _FEISHU_DATE_RE.fullmatch(raw):
        raise ValueError(f"日期格式无效（应为 YYYY-MM-DD）: {raw}")
    try:
        datetime.strptime(raw, "%Y-%m-%d")
    except ValueError as exc:
        raise ValueError(f"日期无效: {raw}") from exc
    return raw


def _validate_feishu_identifier(value: str, label: str) -> str:
    clean = (value or "").strip()
    if not _FEISHU_TOKEN_RE.fullmatch(clean):
        raise ValueError(f"{label} 格式无效")
    return clean


def validate_webhook_url(raw_url: str, *, require_feishu_host: bool = False) -> str:
    url = (raw_url or "").strip()
    if not url:
        raise ValueError("Webhook URL 不能为空")
    parsed = urlparse(url)
    if parsed.scheme not in ("https", "http"):
        raise ValueError("Webhook URL 必须以 https:// 或 http:// 开头")
    if parsed.username or parsed.password:
        raise ValueError("Webhook URL 不能包含内嵌账号密码")
    host = (parsed.hostname or "").lower().rstrip(".")
    if not host:
        raise ValueError("Webhook URL 缺少域名")
    allow_localhost = os.environ.get("ECHOBEAN_ALLOW_LOCALHOST_WEBHOOK", "") == "1"
    if host.startswith("169.254.") or host in ("metadata.google.internal", "0.0.0.0"):
        raise ValueError("Webhook URL 不允许访问内网元数据地址")
    if not allow_localhost:
        if parsed.scheme != "https":
            raise ValueError("外部 Webhook 请使用 https://")
        if host in ("localhost", "localhost.localdomain") or host.endswith(".local"):
            raise ValueError("Webhook URL 不允许访问本机或局域网保留地址")
        try:
            ip_obj = ipaddress.ip_address(host)
        except ValueError:
            ip_obj = None
        if ip_obj is not None and _is_disallowed_webhook_ip(ip_obj):
            raise ValueError("Webhook URL 不允许访问内网或回环地址")
        if ip_obj is None:
            try:
                infos = socket.getaddrinfo(host, parsed.port or 443, type=socket.SOCK_STREAM)
                for info in infos:
                    sockaddr = info[4]
                    if sockaddr:
                        resolved_ip = ipaddress.ip_address(sockaddr[0])
                        if _is_disallowed_webhook_ip(resolved_ip):
                            raise ValueError("Webhook URL 解析到受限的内网或回环地址")
            except socket.gaierror:
                pass
    if require_feishu_host:
        is_feishu = host in _FEISHU_API_HOSTS or any(host.endswith(suf) for suf in _FEISHU_HOSTS_SUFFIXES)
        if not is_feishu:
            raise ValueError("飞书 Webhook URL 必须指向 open.feishu.cn 或 open.larksuite.com")
    return url


def compute_feishu_webhook_sign(timestamp: int, secret: str) -> str:
    """Compute Feishu Custom Bot HMAC-SHA256 signature (`timestamp\\nsecret`)."""
    string_to_sign = f"{int(timestamp)}\n{secret}"
    hmac_code = hmac.new(string_to_sign.encode("utf-8"), msg=b"", digestmod=hashlib.sha256).digest()
    return base64.b64encode(hmac_code).decode("utf-8")


def _markdown_to_lark_md(text: str, *, max_chars: int = 3400) -> str:
    lines: list[str] = []
    for raw in (text or "").splitlines():
        line = raw.rstrip()
        stripped = line.strip()
        if stripped.startswith("#"):
            heading = stripped.lstrip("#").strip()
            if heading:
                lines.append(f"**{heading}**")
            continue
        lines.append(line)
    out = "\n".join(lines).strip()
    if len(out) > max_chars:
        out = out[: max_chars - 24].rstrip() + "\n\n...（完整内容见 Obsidian / Echooooo）"
    return out


def _format_duration_cn(seconds: float) -> str:
    sec = max(0, int(round(seconds or 0)))
    if sec < 60:
        return f"{sec} 秒"
    mins, rem = divmod(sec, 60)
    if mins < 60:
        return f"{mins} 分 {rem} 秒" if rem else f"{mins} 分钟"
    hours, rem_m = divmod(mins, 60)
    return f"{hours} 小时 {rem_m} 分"


def build_daily_summary_card(
    date_str: str,
    summary: dict[str, Any] | None,
    tasks: list[dict[str, Any]],
) -> dict[str, Any]:
    """Build a Feishu Interactive Card for an Echooooo daily memory summary."""
    total_count = len(tasks)
    speech_sec = sum(float(t.get("duration_sec") or 0.0) for t in tasks if t.get("kind") != "clip")
    highlight_count = sum(1 for t in tasks if t.get("is_highlight") or t.get("kind") == "highlight")
    clip_count = sum(1 for t in tasks if t.get("kind") == "clip")

    stats_md = (
        f"**今日记录**：{total_count} 条   ·   "
        f"**语音时长**：{_format_duration_cn(speech_sec)}   ·   "
        f"**高光标记**：{highlight_count}   ·   "
        f"**网页/妙记剪藏**：{clip_count}"
    )

    body_md = ""
    if summary and (summary.get("summary_markdown") or "").strip():
        body_md = _markdown_to_lark_md(str(summary["summary_markdown"]))
    elif tasks:
        bullets: list[str] = []
        for item in tasks[:6]:
            title = (item.get("title") or "未命名记录").strip()
            meta = item.get("metadata") if isinstance(item.get("metadata"), dict) else {}
            one_liner = ((meta.get("insights") or {}).get("one_liner") or "").strip() if isinstance(meta, dict) else ""
            snippet = one_liner or (item.get("highlight_note") or item.get("transcript") or "").strip().replace("\n", " ")[:90]
            prefix = "★ " if item.get("is_highlight") else "• "
            bullets.append(f"{prefix}**{title}**" + (f"：{snippet}" if snippet else ""))
        body_md = "\n".join(bullets)
    else:
        body_md = "当日暂无已归档语音或剪藏记录。"

    elements: list[dict[str, Any]] = [
        {"tag": "div", "text": {"tag": "lark_md", "content": stats_md}},
        {"tag": "hr"},
        {"tag": "div", "text": {"tag": "lark_md", "content": body_md}},
    ]

    highlights = [t for t in tasks if t.get("is_highlight") or t.get("kind") == "highlight"][:4]
    if highlights and summary and (summary.get("summary_markdown") or "").strip():
        hl_lines = []
        for hl in highlights:
            title = (hl.get("title") or "高光切片").strip()
            note = (hl.get("highlight_note") or hl.get("transcript") or "").strip().replace("\n", " ")[:80]
            hl_lines.append(f"★ **{title}**" + (f" — {note}" if note else ""))
        elements.append({"tag": "hr"})
        elements.append({"tag": "div", "text": {"tag": "lark_md", "content": "**高光时刻**\n" + "\n".join(hl_lines)}})

    elements.append(
        {
            "tag": "note",
            "elements": [{"tag": "plain_text", "content": "由 Echooooo 本地音频与记忆工作台生成"}],
        }
    )

    return {
        "msg_type": "interactive",
        "card": {
            "config": {"wide_screen_mode": True},
            "header": {
                "template": "wathet",
                "title": {"tag": "plain_text", "content": f"Echooooo 每日记忆简报 · {date_str}"},
            },
            "elements": elements,
        },
    }


def send_feishu_webhook_card(
    webhook_url: str,
    card_payload: dict[str, Any],
    *,
    secret: str = "",
    timeout: float = 12.0,
) -> dict[str, Any]:
    clean_url = validate_webhook_url(webhook_url, require_feishu_host=True)
    payload = dict(card_payload)
    clean_secret = (secret or "").strip()
    if clean_secret:
        ts = int(time.time())
        payload["timestamp"] = str(ts)
        payload["sign"] = compute_feishu_webhook_sign(ts, clean_secret)

    with httpx.Client(timeout=timeout) as client:
        resp = client.post(clean_url, json=payload, headers={"Content-Type": "application/json"})
        resp.raise_for_status()
        data = resp.json() if resp.content else {}

    code = data.get("code", data.get("StatusCode", 0))
    if code not in (0, None):
        msg = data.get("msg") or data.get("StatusMessage") or f"飞书返回错误码 {code}"
        raise RuntimeError(f"飞书 Webhook 推送失败: {msg}")
    return {"ok": True, "response": data}


def send_generic_webhook(
    webhook_url: str,
    payload: dict[str, Any],
    *,
    timeout: float = 12.0,
) -> dict[str, Any]:
    clean_url = validate_webhook_url(webhook_url, require_feishu_host=False)
    with httpx.Client(timeout=timeout) as client:
        resp = client.post(clean_url, json=payload, headers={"Content-Type": "application/json"})
        resp.raise_for_status()
    return {"ok": True, "status_code": resp.status_code}


def send_feishu_test_message(
    cfg: EchoBeanConfig | None = None,
    *,
    webhook_url: str = "",
    secret: str = "",
) -> dict[str, Any]:
    cfg = cfg or load_config()
    eff_url = (webhook_url or cfg.feishu_webhook_url or "").strip()
    eff_secret = (secret or cfg.feishu_webhook_secret or "").strip()
    card = {
        "msg_type": "interactive",
        "card": {
            "config": {"wide_screen_mode": True},
            "header": {
                "template": "turquoise",
                "title": {"tag": "plain_text", "content": "Echooooo 飞书机器人已连通"},
            },
            "elements": [
                {
                    "tag": "div",
                    "text": {
                        "tag": "lark_md",
                        "content": "每日复盘总结、语音高光与外部链接剪藏现可一键推送到当前群聊。",
                    },
                },
                {
                    "tag": "note",
                    "elements": [
                        {
                            "tag": "plain_text",
                            "content": f"测试时间：{datetime.now().astimezone().strftime('%Y-%m-%d %H:%M:%S')}",
                        }
                    ],
                },
            ],
        },
    }
    return send_feishu_webhook_card(eff_url, card, secret=eff_secret)


def push_daily_to_feishu_webhook(
    date_str: str | None = None,
    cfg: EchoBeanConfig | None = None,
    *,
    webhook_url: str = "",
    secret: str = "",
    include_generic: bool = True,
) -> dict[str, Any]:
    cfg = cfg or load_config()
    target_date = _validate_strict_date_str(date_str)
    summary = storage.get_daily_summary(target_date)
    tasks = storage.list_tasks(date_str=target_date, limit=120)

    eff_url = (webhook_url or cfg.feishu_webhook_url or "").strip()
    eff_secret = (secret or cfg.feishu_webhook_secret or "").strip()
    pushed_targets: list[str] = []

    if eff_url:
        card = build_daily_summary_card(target_date, summary, tasks)
        send_feishu_webhook_card(eff_url, card, secret=eff_secret)
        pushed_targets.append("feishu_webhook")

    generic_url = (cfg.generic_webhook_url or "").strip() if include_generic else ""
    if generic_url:
        send_generic_webhook(
            generic_url,
            {
                "event": "echooooo.daily_summary",
                "date": target_date,
                "task_count": len(tasks),
                "summary_markdown": (summary or {}).get("summary_markdown") or "",
                "highlights": [
                    {
                        "id": t.get("id"),
                        "title": t.get("title"),
                        "note": t.get("highlight_note") or "",
                        "transcript": (t.get("transcript") or "")[:400],
                    }
                    for t in tasks
                    if t.get("is_highlight") or t.get("kind") == "highlight"
                ][:10],
            },
        )
        pushed_targets.append("generic_webhook")

    if not pushed_targets:
        raise ValueError("请先填写飞书群机器人 Webhook 或通用 Webhook URL")

    return {
        "ok": True,
        "date": target_date,
        "task_count": len(tasks),
        "targets": pushed_targets,
    }


def _feishu_api_base(domain: str) -> str:
    clean = (domain or "feishu").strip()
    low = clean.lower()
    if low.startswith("http://") or low.startswith("https://"):
        parsed = urlparse(clean)
        scheme = (parsed.scheme or "").lower()
        host = (parsed.hostname or "").lower().rstrip(".")
        allow_custom = os.environ.get("ECHOBEAN_ALLOW_CUSTOM_FEISHU_DOMAIN", "") == "1"
        if not allow_custom:
            if scheme != "https" or host not in _FEISHU_API_HOSTS:
                raise ValueError("飞书 OpenAPI 域名仅支持 https://open.feishu.cn 或 https://open.larksuite.com")
        path = (parsed.path or "").rstrip("/")
        if not path.endswith("/open-apis"):
            path = f"{path}/open-apis" if path else "/open-apis"
        return f"{scheme}://{parsed.netloc}{path}"
    if low in ("lark", "larksuite", "intl"):
        return "https://open.larksuite.com/open-apis"
    return "https://open.feishu.cn/open-apis"


def _feishu_web_origin(domain: str) -> str:
    clean = (domain or "feishu").strip().lower()
    if "lark" in clean:
        return "https://www.larksuite.com"
    return "https://www.feishu.cn"


class FeishuOpenAPIClient:
    """Thin authenticated client for Feishu / Lark OpenAPI v3/v1/docx/minutes/bitable."""

    def __init__(
        self,
        app_id: str,
        app_secret: str,
        domain: str = "feishu",
        timeout: float = 20.0,
    ) -> None:
        self.app_id = (app_id or "").strip()
        self.app_secret = (app_secret or "").strip()
        self.domain = (domain or "feishu").strip()
        self.base_url = _feishu_api_base(self.domain)
        self.timeout = timeout
        if not self.app_id or not self.app_secret:
            raise ValueError("请先配置飞书自建应用的 App ID 和 App Secret")

    def get_tenant_access_token(self, *, force_refresh: bool = False) -> str:
        cache_key = (self.base_url, self.app_id)
        now = time.time()
        if not force_refresh:
            with _TOKEN_CACHE_LOCK:
                cached = _TOKEN_CACHE.get(cache_key)
                if cached and cached[1] > now + 60:
                    return cached[0]

        with httpx.Client(timeout=self.timeout) as client:
            resp = client.post(
                f"{self.base_url}/auth/v3/tenant_access_token/internal",
                json={"app_id": self.app_id, "app_secret": self.app_secret},
            )
            resp.raise_for_status()
            data = resp.json()

        if data.get("code", 0) != 0:
            raise RuntimeError(f"飞书鉴权失败: {data.get('msg') or data.get('code')}")
        token = str(data.get("tenant_access_token") or "")
        if not token:
            raise RuntimeError("飞书未返回 tenant_access_token")
        expire_sec = float(data.get("expire") or 7200)
        with _TOKEN_CACHE_LOCK:
            _TOKEN_CACHE[cache_key] = (token, now + expire_sec)
        return token

    def _request(
        self,
        method: str,
        path: str,
        *,
        params: dict[str, Any] | None = None,
        json_body: dict[str, Any] | None = None,
    ) -> Any:
        token = self.get_tenant_access_token()
        url = f"{self.base_url}/{path.lstrip('/')}"
        headers = {"Authorization": f"Bearer {token}"}
        with httpx.Client(timeout=self.timeout) as client:
            resp = client.request(method.upper(), url, headers=headers, params=params, json=json_body)
            if resp.status_code == 401:
                token = self.get_tenant_access_token(force_refresh=True)
                headers["Authorization"] = f"Bearer {token}"
                resp = client.request(method.upper(), url, headers=headers, params=params, json=json_body)
            resp.raise_for_status()
        content_type = (resp.headers.get("content-type") or "").lower()
        if "json" not in content_type and not resp.text.lstrip().startswith("{"):
            return resp.text
        data = resp.json()
        if isinstance(data, dict) and data.get("code", 0) != 0:
            raise RuntimeError(f"飞书 API 错误 ({data.get('code')}): {data.get('msg') or '未知错误'}")
        return data.get("data", data) if isinstance(data, dict) else data

    def get_minute_info(self, minute_token: str) -> dict[str, Any]:
        res = self._request("GET", f"/minutes/v1/minutes/{minute_token}")
        if isinstance(res, dict) and isinstance(res.get("minute"), dict):
            return res["minute"]
        return res if isinstance(res, dict) else {}

    def get_minute_transcript(self, minute_token: str) -> str:
        res = self._request("GET", f"/minutes/v1/minutes/{minute_token}/transcript")
        return _format_minute_transcript_payload(res)

    def get_docx_content(self, document_id: str) -> dict[str, Any]:
        meta = self._request("GET", f"/docx/v1/documents/{document_id}")
        raw = self._request("GET", f"/docx/v1/documents/{document_id}/raw_content")
        doc = meta.get("document") if isinstance(meta, dict) and isinstance(meta.get("document"), dict) else (meta or {})
        title = str(doc.get("title") or f"飞书文档 {document_id[:8]}").strip()
        content = str(raw.get("content") if isinstance(raw, dict) else raw or "").strip()
        return {"title": title, "content": content, "document_id": document_id}

    def resolve_wiki_node(self, wiki_token: str) -> dict[str, Any]:
        res = self._request("GET", "/wiki/v2/spaces/get_node", params={"token": wiki_token})
        node = res.get("node") if isinstance(res, dict) and isinstance(res.get("node"), dict) else (res or {})
        return node if isinstance(node, dict) else {}

    def create_docx_from_markdown(
        self,
        *,
        title: str,
        markdown_text: str,
        folder_token: str = "",
    ) -> dict[str, Any]:
        body: dict[str, Any] = {"title": title}
        if folder_token.strip():
            body["folder_token"] = folder_token.strip()
        created = self._request("POST", "/docx/v1/documents", json_body=body)
        doc = created.get("document") if isinstance(created, dict) and isinstance(created.get("document"), dict) else created
        doc_id = str((doc or {}).get("document_id") or "").strip()
        if not doc_id:
            raise RuntimeError("创建飞书云文档失败：未返回 document_id")

        blocks: list[dict[str, Any]] = []
        for raw in (markdown_text or "").splitlines():
            line = raw.strip()
            if not line:
                continue
            if line.startswith("#"):
                heading = line.lstrip("#").strip()
                blocks.append(
                    {
                        "block_type": 4,
                        "heading2": {"elements": [{"text_run": {"content": heading[:400]}}]},
                    }
                )
            else:
                blocks.append(
                    {
                        "block_type": 2,
                        "text": {"elements": [{"text_run": {"content": line[:1800]}}]},
                    }
                )
        for i in range(0, min(len(blocks), 150), 40):
            batch = blocks[i : i + 40]
            self._request(
                "POST",
                f"/docx/v1/documents/{doc_id}/blocks/{doc_id}/children",
                json_body={"children": batch},
            )
        return {
            "ok": True,
            "document_id": doc_id,
            "title": title,
            "url": f"{_feishu_web_origin(self.domain)}/docx/{doc_id}",
        }

    def append_bitable_record(
        self,
        *,
        app_token: str,
        table_id: str,
        fields: dict[str, Any],
    ) -> dict[str, Any]:
        safe_app = _validate_feishu_identifier(app_token, "多维表格 App Token")
        safe_table = _validate_feishu_identifier(table_id, "多维表格 Table ID")
        res = self._request(
            "POST",
            f"/bitable/v1/apps/{safe_app}/tables/{safe_table}/records",
            json_body={"fields": fields},
        )
        record = res.get("record") if isinstance(res, dict) and isinstance(res.get("record"), dict) else res
        return {
            "ok": True,
            "record_id": str((record or {}).get("record_id") or ""),
            "url": f"{_feishu_web_origin(self.domain)}/base/{safe_app}",
        }


def _format_minute_transcript_payload(payload: Any) -> str:
    if isinstance(payload, str):
        return payload.strip()
    if not isinstance(payload, dict):
        return ""
    if isinstance(payload.get("transcript"), str) and payload["transcript"].strip():
        return payload["transcript"].strip()
    paragraphs = payload.get("paragraphs") or payload.get("sentences") or []
    if isinstance(paragraphs, list):
        lines: list[str] = []
        for p in paragraphs:
            if not isinstance(p, dict):
                continue
            speaker = str(p.get("speaker_name") or p.get("speaker") or "").strip()
            text = str(p.get("text") or p.get("content") or "").strip()
            if not text and isinstance(p.get("sentences"), list):
                text = "".join(str(s.get("text") or "") for s in p["sentences"] if isinstance(s, dict)).strip()
            if not text:
                continue
            lines.append(f"{speaker}：{text}" if speaker else text)
        return "\n".join(lines).strip()
    return json.dumps(payload, ensure_ascii=False)


def parse_feishu_url(url: str) -> dict[str, str]:
    match = _FEISHU_URL_RE.search((url or "").strip())
    if not match:
        return {}
    raw_kind = match.group(1).lower()
    token = match.group(2)
    domain = "lark" if "larksuite.com" in url.lower() or "larkoffice.com" in url.lower() else "feishu"
    return {"kind": raw_kind, "token": token, "domain": domain}


def detect_lark_cli_status(*, verify_auth: bool = False) -> dict[str, Any]:
    binary = _find_lark_cli_binary()
    if not binary:
        return {"installed": False, "authenticated": False, "binary": ""}
    if not verify_auth:
        return {"installed": True, "authenticated": False, "binary": binary}
    try:
        proc = subprocess.run(
            [binary, "auth", "status", "--verify"],
            capture_output=True,
            text=True,
            timeout=4,
            check=False,
        )
        out = (proc.stdout or "") + "\n" + (proc.stderr or "")
        authed = proc.returncode == 0 and ("valid" in out.lower() or "logged in" in out.lower() or "ok" in out.lower() or "user" in out.lower())
        return {
            "installed": True,
            "authenticated": authed,
            "binary": binary,
            "detail": out.strip()[:240],
        }
    except Exception as exc:
        return {"installed": True, "authenticated": False, "binary": binary, "detail": str(exc)}


def _run_lark_cli_json(args: list[str], *, timeout: float = 15.0) -> Any:
    binary = _find_lark_cli_binary()
    if not binary:
        raise RuntimeError("未检测到本机 lark-cli")
    proc = subprocess.run(
        [binary, *args],
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise RuntimeError(f"lark-cli 执行失败: {err[:240]}")
    raw = (proc.stdout or "").strip()
    if not raw:
        return {}
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return {"raw_text": raw}


def lark_cli_list_minutes(query: str = "", count: int = 12) -> list[dict[str, Any]]:
    args = ["minutes", "+search"]
    if query.strip():
        args.extend(["--query", query.strip()])
    args.extend(["--count", str(max(1, min(30, int(count)))), "--format", "json"])
    try:
        data = _run_lark_cli_json(args, timeout=12.0)
    except Exception:
        return []
    if isinstance(data, list):
        items = data
    elif isinstance(data, dict):
        items = data.get("minutes") or data.get("items") or []
    else:
        items = []
    results: list[dict[str, Any]] = []
    for item in items:
        if not isinstance(item, dict):
            continue
        token = str(item.get("token") or item.get("minute_token") or "").strip()
        if not token:
            continue
        url = str(item.get("url") or f"https://www.feishu.cn/minutes/{token}").strip()
        results.append(
            {
                "minute_token": token,
                "title": str(item.get("title") or item.get("topic") or f"飞书妙记 {token[:8]}").strip(),
                "url": url,
                "duration_sec": float(item.get("duration") or item.get("duration_sec") or 0.0),
                "create_time": str(item.get("create_time") or ""),
                "already_synced": storage.has_chunk_id(f"clip_feishu_minute_{token}"),
            }
        )
    return results


def fetch_feishu_url_content(url: str, cfg: EchoBeanConfig | None = None) -> dict[str, Any]:
    """Fetch a Feishu Minutes / Docx / Wiki URL via OpenAPI or optional local `lark-cli`."""
    cfg = cfg or load_config()
    parsed = parse_feishu_url(url)
    if not parsed:
        raise ValueError("无法识别的飞书链接（支持 feishu.cn / larksuite.com 下的 minutes、docx、wiki 链接）")
    kind = parsed["kind"]
    token = _validate_feishu_identifier(parsed["token"], "飞书文档/妙记 Token")
    domain = cfg.feishu_domain or parsed["domain"]

    if cfg.feishu_app_id.strip() and cfg.feishu_app_secret.strip():
        client = FeishuOpenAPIClient(cfg.feishu_app_id, cfg.feishu_app_secret, domain=domain)
        if kind == "minutes":
            info = client.get_minute_info(token)
            transcript = client.get_minute_transcript(token)
            title = str(info.get("title") or f"飞书妙记 {token[:8]}").strip()
            dur_ms = float(info.get("duration") or 0.0)
            dur_sec = max(0.0, dur_ms / 1000.0)
            if not transcript:
                transcript = f"飞书妙记《{title}》（暂未返回转写正文，请确认应用已开通 minutes:minutes.transcript:export 权限）。"
            return {
                "title": title,
                "author": "飞书妙记",
                "transcript": transcript,
                "platform": "feishu",
                "duration_sec": dur_sec,
                "metadata": {"feishu_kind": "minutes", "feishu_token": token, "via": "openapi"},
            }
        if kind == "wiki":
            node = client.resolve_wiki_node(token)
            obj_type = str(node.get("obj_type") or "").lower()
            obj_token = str(node.get("obj_token") or "").strip()
            if obj_type == "docx" and obj_token:
                doc = client.get_docx_content(_validate_feishu_identifier(obj_token, "飞书云文档 ID"))
                return {
                    "title": str(node.get("title") or doc["title"]).strip(),
                    "author": "飞书知识库",
                    "transcript": doc["content"],
                    "platform": "feishu",
                    "duration_sec": 0.0,
                    "metadata": {"feishu_kind": "wiki", "feishu_token": token, "via": "openapi"},
                }
            raise RuntimeError(f"暂不支持导入飞书知识库节点类型：{obj_type or 'unknown'}（目前仅支持云文档 docx）")
        if kind == "docx":
            doc = client.get_docx_content(token)
            return {
                "title": doc["title"],
                "author": "飞书云文档",
                "transcript": doc["content"],
                "platform": "feishu",
                "duration_sec": 0.0,
                "metadata": {"feishu_kind": "docx", "feishu_token": token, "via": "openapi"},
            }

    if cfg.feishu_use_lark_cli and _find_lark_cli_binary():
        canonical_url = f"{_feishu_web_origin(parsed['domain'])}/{kind}/{token}"
        if kind == "minutes":
            res = _run_lark_cli_json(["minutes", "+detail", token, "--transcript", "--format", "json"], timeout=18.0)
            title = str(res.get("title") or f"飞书妙记 {token[:8]}").strip() if isinstance(res, dict) else f"飞书妙记 {token[:8]}"
            transcript = _format_minute_transcript_payload(res) if isinstance(res, dict) else str(res)
            if isinstance(res, dict) and res.get("raw_text") and not transcript:
                transcript = str(res["raw_text"])
            return {
                "title": title,
                "author": "飞书妙记",
                "transcript": transcript,
                "platform": "feishu",
                "duration_sec": float(res.get("duration") or 0.0) if isinstance(res, dict) else 0.0,
                "metadata": {"feishu_kind": "minutes", "feishu_token": token, "via": "lark-cli"},
            }
        if kind in ("docx", "wiki"):
            res = _run_lark_cli_json(["docs", "+fetch", "--doc", canonical_url, "--format", "json"], timeout=18.0)
            title = str(res.get("title") or f"飞书文档 {token[:8]}").strip() if isinstance(res, dict) else f"飞书文档 {token[:8]}"
            content = str(res.get("content") or res.get("markdown") or res.get("raw_text") or "").strip() if isinstance(res, dict) else str(res)
            return {
                "title": title,
                "author": "飞书云文档",
                "transcript": content,
                "platform": "feishu",
                "duration_sec": 0.0,
                "metadata": {"feishu_kind": kind, "feishu_token": token, "via": "lark-cli"},
            }

    raise RuntimeError(
        "尚未配置飞书 App ID / App Secret，且本机未启用已登录的 lark-cli；"
        "请前往「同步与导出 -> 飞书」填写自建应用凭证，或仅使用群机器人 Webhook 推送。"
    )


def sync_feishu_minute(
    url_or_token: str,
    cfg: EchoBeanConfig | None = None,
) -> dict[str, Any]:
    """Import a Feishu Minute directly into Echooooo tasks + AI insights + Obsidian."""
    cfg = cfg or load_config()
    raw = (url_or_token or "").strip()
    if not raw:
        raise ValueError("请提供飞书妙记链接或 minute_token")
    parsed = parse_feishu_url(raw)
    if parsed:
        token = parsed["token"]
        source_url = raw
    else:
        token = raw
        source_url = f"{_feishu_web_origin(cfg.feishu_domain)}/minutes/{token}"

    chunk_id = f"clip_feishu_minute_{token}"
    if storage.has_chunk_id(chunk_id):
        return {"ok": True, "duplicate": True, "minute_token": token}

    fetched = fetch_feishu_url_content(source_url, cfg=cfg)
    task = storage.create_clip_task(
        url=source_url,
        source_app="feishu",
        note="",
        clipped_at=None,
        title=fetched["title"],
        author=fetched.get("author") or "飞书妙记",
        platform="feishu",
        chunk_id=chunk_id,
        metadata_extra={**fetched.get("metadata", {}), "stage": "done", "progress_pct": 100},
    )
    updated = storage.update_task(
        task["id"],
        status="done",
        title=fetched["title"],
        author=fetched.get("author") or "飞书妙记",
        platform="feishu",
        transcript=fetched["transcript"],
        duration_sec=float(fetched.get("duration_sec") or 0.0),
    ) or task
    try:
        insights = memory_ai.generate_segment_insights(updated, cfg=cfg, force=False)
        updated = storage.update_task(task["id"], metadata={"insights": insights}) or updated
    except Exception:
        pass
    try:
        exporter.export_clip_note(updated, cfg=cfg)
        tasks_day = storage.list_tasks(date_str=updated["date_str"], limit=200)
        stats_day = storage.get_daily_stats(updated["date_str"], tasks=tasks_day)
        summary_rec = storage.get_daily_summary(updated["date_str"])
        exporter.export_daily_obsidian(
            date_str=updated["date_str"],
            tasks=tasks_day,
            stats=stats_day,
            summary_markdown=str((summary_rec or {}).get("summary_markdown") or ""),
            cfg=cfg,
        )
    except Exception as exc:
        logger.warning("Failed to refresh Obsidian export after syncing Feishu minute %s: %s", token, exc)
    return {"ok": True, "duplicate": False, "task": updated, "minute_token": token}


def export_daily_to_feishu_doc(
    date_str: str | None = None,
    cfg: EchoBeanConfig | None = None,
) -> dict[str, Any]:
    cfg = cfg or load_config()
    target_date = _validate_strict_date_str(date_str)
    summary = storage.get_daily_summary(target_date)
    tasks = storage.list_tasks(date_str=target_date, limit=120)
    md = (summary or {}).get("summary_markdown") or ""
    if not md.strip():
        daily_dir = (resolve_path(cfg.obsidian_vault_dir) / "Daily").resolve()
        daily_file = (daily_dir / f"{target_date}.md").resolve()
        if daily_file.is_relative_to(daily_dir) and daily_file.is_file():
            md = daily_file.read_text(encoding="utf-8")
        else:
            md = exporter.build_transcript_markdown(target_date, tasks)
    client = FeishuOpenAPIClient(cfg.feishu_app_id, cfg.feishu_app_secret, domain=cfg.feishu_domain)
    return client.create_docx_from_markdown(
        title=f"Echooooo 记忆日历 · {target_date}",
        markdown_text=md,
        folder_token=cfg.feishu_doc_folder_token,
    )


def export_daily_to_feishu_bitable(
    date_str: str | None = None,
    cfg: EchoBeanConfig | None = None,
) -> dict[str, Any]:
    cfg = cfg or load_config()
    if not cfg.feishu_bitable_app_token.strip() or not cfg.feishu_bitable_table_id.strip():
        raise ValueError("请先配置飞书多维表格 App Token 和 Table ID")
    target_date = _validate_strict_date_str(date_str)
    summary = storage.get_daily_summary(target_date)
    tasks = storage.list_tasks(date_str=target_date, limit=120)
    speech_sec = sum(float(t.get("duration_sec") or 0.0) for t in tasks if t.get("kind") != "clip")
    highlights = sum(1 for t in tasks if t.get("is_highlight") or t.get("kind") == "highlight")
    clips = sum(1 for t in tasks if t.get("kind") == "clip")
    md_preview = ((summary or {}).get("summary_markdown") or "").strip()[:1800]
    if not md_preview and tasks:
        md_preview = "\n".join(f"• {t.get('title') or '记录'}" for t in tasks[:12])
    client = FeishuOpenAPIClient(cfg.feishu_app_id, cfg.feishu_app_secret, domain=cfg.feishu_domain)
    return client.append_bitable_record(
        app_token=cfg.feishu_bitable_app_token,
        table_id=cfg.feishu_bitable_table_id,
        fields={
            "日期": target_date,
            "记录数": len(tasks),
            "语音分钟": round(speech_sec / 60.0, 1),
            "高光数": highlights,
            "剪藏数": clips,
            "每日总结": md_preview,
        },
    )


def get_feishu_status(cfg: EchoBeanConfig | None = None, *, verify_lark_cli: bool = False) -> dict[str, Any]:
    cfg = cfg or load_config()
    lark_cli = detect_lark_cli_status(verify_auth=verify_lark_cli)
    webhook_ok = bool((cfg.feishu_webhook_url or "").strip())
    openapi_ok = bool((cfg.feishu_app_id or "").strip() and (cfg.feishu_app_secret or "").strip())
    bitable_ok = bool((cfg.feishu_bitable_app_token or "").strip() and (cfg.feishu_bitable_table_id or "").strip())
    return {
        "enabled": bool(cfg.feishu_enabled),
        "webhook_configured": webhook_ok,
        "generic_webhook_configured": bool((cfg.generic_webhook_url or "").strip()),
        "openapi_configured": openapi_ok,
        "bitable_configured": bitable_ok,
        "auto_push_daily": bool(cfg.feishu_auto_push_daily),
        "domain": cfg.feishu_domain,
        "use_lark_cli": bool(cfg.feishu_use_lark_cli),
        "lark_cli": lark_cli,
    }
