"""4-level video & web clip engine:
1. Share-text URL & metadata parser + short-link redirect & platform detection.
2. yt-dlp subtitles (zero-media) + low-bitrate audio -> local ASR fallback.
3. Dedicated Douyin & Xiaohongshu extractors (HTTP + Playwright system Chrome).
4. Generic web article fallback (clean HTML title/author/paragraphs).
"""

from __future__ import annotations

import html
import importlib.util
import ipaddress
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET
from datetime import datetime
from html.parser import HTMLParser
from pathlib import Path
from typing import Any, Callable
from urllib.parse import parse_qs, unquote, urljoin, urlparse

import httpx

from backend import asr
from backend.config import EchoBeanConfig, get_data_dir, load_config

SUBTITLE_LANGS = "zh-Hans,zh,zh-CN,ai-zh,zh-Hant,zh-TW,zh-HK,en"
_MAX_DIRECT_MEDIA_BYTES = 150 * 1024 * 1024
_DIRECT_MEDIA_EXTS = (".mp3", ".m4a", ".wav", ".mp4", ".aac", ".opus", ".ogg", ".webm")
_PODCAST_HOSTS = (
    "xiaoyuzhoufm.com",
    "podcasts.apple.com",
    "overcast.fm",
    "pocketcasts.com",
    "castbox.fm",
    "anchor.fm",
    "buzzsprout.com",
    "transistor.fm",
    "simplecast.com",
    "megaphone.fm",
    "fireside.fm",
    "ximalaya.com",
    "podbean.com",
    "spreaker.com",
)
_PODCAST_FEED_SUFFIXES = (".rss", ".xml", "/feed", "/feed/", "/rss", "/rss/")
PLATFORM_LABELS: dict[str, str] = {
    "youtube": "YouTube",
    "bilibili": "Bilibili",
    "douyin": "抖音",
    "xiaohongshu": "小红书",
    "podcast": "播客",
    "plaud": "Plaud",
    "feishu": "飞书",
    "direct_media": "直链音视频",
    "web": "网页文章",
}
ProgressCallback = Callable[[str, str, int, dict[str, Any] | None], None]
_TIMESTAMP_RE = re.compile(r"\d{2}:\d{2}(?::\d{2})?[.,]\d{3}\s*-->\s*\d{2}:\d{2}(?::\d{2})?[.,]\d{3}")
_TAG_RE = re.compile(r"<[^>]+>")

_URL_RE = re.compile(
    r"https?://[^\s<>\"'\u3000\uff0c\u3002\uff1b\uff1a\uff01\uff1f\u3001\u300a\u300b\u300c\u300d\u3010\u3011]+"
)
_FILE_URL_RE = re.compile(r"file://[^\s<>\"']+")
_TRAILING_URL_PUNCT = ".,;:!?)'\"}>，。；：！？、）】》」』~"
_AUTHOR_TAG_RE = re.compile(r"【([^【】]{1,80}?)的作品】")
_DOUYIN_PREFIX_RE = re.compile(r"^\s*[\d.]+\s*复制打开抖音[，,\s]*(?:看看)?")
_DOUYIN_NOISE_TAIL_RE = re.compile(r"(?:^|\s+)[A-Za-z0-9]{2,8}:/\s*.*$")
_DOUYIN_CODE_TAIL_RE = re.compile(
    r"(?:^|\s+)[A-Za-z0-9]{1,4}@[A-Za-z0-9.]{1,10}(?:\s+\d{1,2}/\d{1,2})?(?:\s+:[0-9a-zA-Z]{1,6})?(?:\s+[A-Za-z0-9]{2,8}:/.*)?\s*$"
)
_DOUYIN_ELLIPSIS_TAG_RE = re.compile(r"\s*#[^\s#]{1,40}(?:\.\.\.|…)\s*$")
_XHS_EMOJI_TOKEN_RE = re.compile(r"[😆📕🔥✨💡]+\s*[A-Za-z0-9]{4,}\s*[😆📕🔥✨💡]+")
_XHS_COPY_TAIL_RE = re.compile(r"复制(?:本条信息|此链接|口令)[，,\s]*(?:打开)?【?(?:小红书|抖音|Dou音|哔哩哔哩).*$")
_SHORT_LINK_HOSTS = ("v.douyin.com", "xhslink.com", "b23.tv")

_CHROME_UA = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)
_DEFAULT_HEADERS = {
    "User-Agent": _CHROME_UA,
    "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
}

_YTDLP_NOISE_PATTERNS = (
    "please report this issue",
    "github.com/yt-dlp",
    "yt-dlp --verbose",
    "confirm you are on the latest version",
    "be sure to call yt-dlp",
    "type/issue",
    "traceback (most recent call last)",
)


class ClipError(RuntimeError):
    """Actionable error raised when clipping a URL fails."""


def _has_yt_dlp_module() -> bool:
    if "yt_dlp" in sys.modules:
        return sys.modules["yt_dlp"] is not None
    try:
        return importlib.util.find_spec("yt_dlp") is not None
    except (ValueError, ImportError):
        return False


def get_yt_dlp_mode() -> str:
    """Return active yt-dlp execution mode: 'cli', 'python', or 'none'."""
    if asr.find_binary("yt-dlp", ("/opt/homebrew/bin/yt-dlp",)) is not None:
        return "cli"
    if _has_yt_dlp_module():
        return "python"
    return "none"


def is_yt_dlp_ready() -> bool:
    return get_yt_dlp_mode() in ("cli", "python")


_MAX_REDIRECT_HOPS = 8
_REDIRECT_STATUS_CODES = frozenset({301, 302, 303, 307, 308})
_MAX_HTML_BYTES = 10 * 1024 * 1024
_NON_CANONICAL_IPV4_RE = re.compile(r"^[0-9a-fxX.]+$")
_CGNAT_NET = ipaddress.IPv4Network("100.64.0.0/10")
_TEREDO_NET = ipaddress.IPv6Network("2001::/32")
_DNS_BLOCKED_V4_NETS = (
    ipaddress.IPv4Network("0.0.0.0/8"),
    ipaddress.IPv4Network("10.0.0.0/8"),
    ipaddress.IPv4Network("100.64.0.0/10"),
    ipaddress.IPv4Network("127.0.0.0/8"),
    ipaddress.IPv4Network("169.254.0.0/16"),
    ipaddress.IPv4Network("172.16.0.0/12"),
    ipaddress.IPv4Network("192.168.0.0/16"),
    ipaddress.IPv4Network("224.0.0.0/4"),
    ipaddress.IPv4Network("240.0.0.0/4"),
)
_DNS_BLOCKED_V6_NETS = (
    ipaddress.IPv6Network("::/128"),
    ipaddress.IPv6Network("::1/128"),
    ipaddress.IPv6Network("fc00::/7"),
    ipaddress.IPv6Network("fe80::/10"),
    ipaddress.IPv6Network("ff00::/8"),
)


def _is_clash_fake_ip(ip_obj: ipaddress.IPv4Address | ipaddress.IPv6Address) -> bool:
    if isinstance(ip_obj, ipaddress.IPv4Address):
        packed = int(ip_obj)
        first = (packed >> 24) & 0xFF
        second = (packed >> 16) & 0xFF
        return first == 198 and second in (18, 19)
    return False


def _parse_ip_literal(host: str) -> ipaddress.IPv4Address | ipaddress.IPv6Address | None:
    """Parse canonical IPv4/IPv6 as well as octal, hex, decimal, and short-form IPv4 literals."""
    clean = (host or "").strip().lower().rstrip(".")
    if not clean:
        return None
    if clean.startswith("[") and clean.endswith("]"):
        clean = clean[1:-1]
    # Strip IPv6 zone index (e.g. fe80::1%en0)
    if "%" in clean:
        clean = clean.split("%", 1)[0]
    try:
        return ipaddress.ip_address(clean)
    except ValueError:
        pass

    # Detect non-canonical IPv4 literals (0177.0.0.1, 0x7f000001, 2130706433, 127.1, 0)
    if _NON_CANONICAL_IPV4_RE.match(clean):
        parts = clean.split(".")
        if 1 <= len(parts) <= 4 and all(p for p in parts):
            parsed_parts: list[int] = []
            valid = True
            for part in parts:
                try:
                    if part.startswith(("0x", "0X")):
                        val = int(part, 16)
                    elif len(part) > 1 and part.startswith("0"):
                        val = int(part, 8)
                    else:
                        val = int(part, 10)
                except ValueError:
                    valid = False
                    break
                if val < 0:
                    valid = False
                    break
                parsed_parts.append(val)
            if valid:
                n = len(parsed_parts)
                ipv4_int: int | None = None
                if n == 1 and parsed_parts[0] <= 0xFFFFFFFF:
                    ipv4_int = parsed_parts[0]
                elif n == 2 and parsed_parts[0] <= 0xFF and parsed_parts[1] <= 0xFFFFFF:
                    ipv4_int = (parsed_parts[0] << 24) | parsed_parts[1]
                elif n == 3 and parsed_parts[0] <= 0xFF and parsed_parts[1] <= 0xFF and parsed_parts[2] <= 0xFFFF:
                    ipv4_int = (parsed_parts[0] << 24) | (parsed_parts[1] << 16) | parsed_parts[2]
                elif n == 4 and all(p <= 0xFF for p in parsed_parts):
                    ipv4_int = (
                        (parsed_parts[0] << 24)
                        | (parsed_parts[1] << 16)
                        | (parsed_parts[2] << 8)
                        | parsed_parts[3]
                    )
                if ipv4_int is not None:
                    return ipaddress.IPv4Address(ipv4_int)
        try:
            packed = socket.inet_aton(clean)
            return ipaddress.IPv4Address(packed)
        except OSError:
            pass
    return None


def _is_blocked_ip(
    ip_obj: ipaddress.IPv4Address | ipaddress.IPv6Address,
    *,
    allow_clash_fake_ip: bool = False,
) -> bool:
    if isinstance(ip_obj, ipaddress.IPv6Address):
        if ip_obj.ipv4_mapped is not None:
            return _is_blocked_ip(ip_obj.ipv4_mapped, allow_clash_fake_ip=allow_clash_fake_ip)
        if ip_obj.sixtofour is not None and _is_blocked_ip(ip_obj.sixtofour, allow_clash_fake_ip=allow_clash_fake_ip):
            return True
        if allow_clash_fake_ip:
            # DNS resolution for public hosts behind proxy/ISP DNS may include dummy Teredo AAAA (e.g. 2001::1);
            # block only actual local/private/link-local/multicast/unspecified IPv6 ranges.
            if ip_obj in _TEREDO_NET:
                return False
            return any(ip_obj in net for net in _DNS_BLOCKED_V6_NETS)
        if ip_obj.teredo is not None:
            server_ip, client_ip = ip_obj.teredo
            if _is_blocked_ip(server_ip, allow_clash_fake_ip=False) or _is_blocked_ip(
                client_ip, allow_clash_fake_ip=False
            ):
                return True
    if allow_clash_fake_ip:
        if _is_clash_fake_ip(ip_obj):
            return False
        if isinstance(ip_obj, ipaddress.IPv4Address):
            return any(ip_obj in net for net in _DNS_BLOCKED_V4_NETS)
    if isinstance(ip_obj, ipaddress.IPv4Address) and ip_obj in _CGNAT_NET:
        return True
    return bool(
        (not ip_obj.is_global)
        or ip_obj.is_private
        or ip_obj.is_loopback
        or ip_obj.is_link_local
        or ip_obj.is_reserved
        or ip_obj.is_multicast
        or ip_obj.is_unspecified
    )


def validate_clip_url(url: str, *, resolve_dns: bool = False) -> None:
    """Reject file:// schemes and private/loopback/metadata/non-canonical-IP SSRF targets."""
    raw = (url or "").strip()
    if any(ord(ch) < 32 for ch in raw):
        raise ClipError("链接包含非法控制字符，已拦截。")
    parsed = urlparse(raw)
    scheme = (parsed.scheme or "").lower()
    if scheme == "file":
        raise ClipError("出于安全限制，不支持本地 file:// 路径剪藏。")
    if scheme not in ("http", "https"):
        raise ClipError(f"无效的视频链接格式（仅支持 http/https）: {url!r}")

    host = (parsed.hostname or "").strip().lower().rstrip(".")
    if not host:
        raise ClipError(f"链接缺少有效域名: {url!r}")

    if os.environ.get("ECHOBEAN_ALLOW_PRIVATE_CLIP_URLS", "") == "1":
        return

    if host in (
        "localhost",
        "ip6-localhost",
        "ip6-loopback",
        "metadata.google.internal",
        "metadata.goog",
        "instance-data",
    ) or host.endswith((".localhost", ".local", ".internal", ".localdomain", ".home.arpa")):
        raise ClipError(f"出于安全限制，拒绝访问本机或内网地址: {host}")

    ip_obj = _parse_ip_literal(host)
    if ip_obj is not None:
        if _is_blocked_ip(ip_obj, allow_clash_fake_ip=False):
            raise ClipError(f"出于安全限制，拒绝访问私有/回环网络地址: {host}")
        return

    if resolve_dns:
        try:
            infos = socket.getaddrinfo(host, None)
            for info in infos:
                raw_ip = info[4][0]
                resolved_ip = _parse_ip_literal(raw_ip)
                if resolved_ip is None:
                    continue
                if _is_blocked_ip(resolved_ip, allow_clash_fake_ip=True):
                    raise ClipError(f"出于安全限制，目标域名解析到内网地址，已拦截: {host}")
        except ClipError:
            raise
        except OSError:
            pass


_REAL_HTTPX_CLIENT = httpx.Client


def _safe_http_get(
    url: str,
    *,
    timeout: float = 15.0,
    headers: dict[str, str] | None = None,
    max_hops: int = _MAX_REDIRECT_HOPS,
    max_bytes: int = _MAX_HTML_BYTES,
) -> tuple[str, str, str, int]:
    """Fetch an HTTP(S) text resource while validating every redirect hop against SSRF."""
    current_url = (url or "").strip()
    validate_clip_url(current_url, resolve_dns=True)
    req_headers = headers if headers is not None else _DEFAULT_HEADERS
    with httpx.Client(follow_redirects=False, timeout=timeout, headers=req_headers) as client:
        use_stream = isinstance(client, _REAL_HTTPX_CLIENT)
        for _ in range(max_hops + 1):
            if use_stream:
                with client.stream("GET", current_url) as resp:
                    status = int(getattr(resp, "status_code", 200))
                    resp_headers = getattr(resp, "headers", None) or {}
                    location = str(resp_headers.get("location") or "").strip() if hasattr(resp_headers, "get") else ""
                    if status in _REDIRECT_STATUS_CODES and location:
                        next_url = urljoin(current_url, location)
                        validate_clip_url(next_url, resolve_dns=True)
                        current_url = next_url
                        continue
                    final_url = str(getattr(resp, "url", "") or current_url).strip() or current_url
                    validate_clip_url(final_url, resolve_dns=True)
                    if hasattr(resp, "raise_for_status"):
                        resp.raise_for_status()
                    ctype = str(resp_headers.get("content-type") or "").lower() if hasattr(resp_headers, "get") else ""
                    clen = str(resp_headers.get("content-length") or "").strip() if hasattr(resp_headers, "get") else ""
                    if clen.isdigit() and int(clen) > max_bytes:
                        raise ClipError(f"目标页面体积超过安全上限 ({max_bytes // (1024 * 1024)} MB)")
                    raw_buf = bytearray()
                    for chunk in resp.iter_bytes():
                        remaining = max_bytes - len(raw_buf)
                        if remaining <= 0:
                            break
                        raw_buf.extend(chunk[:remaining])
                        if len(raw_buf) >= max_bytes:
                            break
                    encoding = getattr(resp, "encoding", None) or "utf-8"
                    text = bytes(raw_buf).decode(encoding, errors="replace")
                    return final_url, ctype, text, status
            else:
                resp = client.get(current_url)
                status = int(getattr(resp, "status_code", 200))
                resp_headers = getattr(resp, "headers", None) or {}
                location = str(resp_headers.get("location") or "").strip() if hasattr(resp_headers, "get") else ""
                if status in _REDIRECT_STATUS_CODES and location:
                    next_url = urljoin(current_url, location)
                    validate_clip_url(next_url, resolve_dns=True)
                    current_url = next_url
                    continue
                final_url = str(getattr(resp, "url", "") or current_url).strip() or current_url
                validate_clip_url(final_url, resolve_dns=True)
                if hasattr(resp, "raise_for_status"):
                    resp.raise_for_status()
                ctype = str(resp_headers.get("content-type") or "").lower() if hasattr(resp_headers, "get") else ""
                clen = str(resp_headers.get("content-length") or "").strip() if hasattr(resp_headers, "get") else ""
                if clen.isdigit() and int(clen) > max_bytes:
                    raise ClipError(f"目标页面体积超过安全上限 ({max_bytes // (1024 * 1024)} MB)")
                text = str(getattr(resp, "text", "") or "")
                if len(text.encode("utf-8", errors="ignore")) > max_bytes:
                    text = text[:max_bytes]
                return final_url, ctype, text, status
    raise ClipError(f"链接重定向次数过多（超过 {max_hops} 次）: {url}")


def _host_matches(host: str, domains: tuple[str, ...]) -> bool:
    clean = (host or "").strip().lower().rstrip(".")
    return any(clean == d or clean.endswith("." + d) for d in domains)


def is_direct_media_url(url: str) -> bool:
    parsed = urlparse((url or "").strip())
    if (parsed.scheme or "").lower() not in ("http", "https"):
        return False
    path_low = unquote(parsed.path or "").lower()
    return any(path_low.endswith(ext) for ext in _DIRECT_MEDIA_EXTS)


def is_podcast_url(url: str) -> bool:
    parsed = urlparse((url or "").strip())
    if (parsed.scheme or "").lower() not in ("http", "https"):
        return False
    host = (parsed.hostname or "").lower()
    if _host_matches(host, _PODCAST_HOSTS):
        return True
    path_low = (parsed.path or "").lower()
    return any(path_low.endswith(suf) for suf in _PODCAST_FEED_SUFFIXES)


_CLIENT_APP_NAMES = (
    "",
    "unknown",
    "web",
    "safari",
    "shortcuts",
    "mac_app",
    "mac",
    "ios",
    "iphone",
    "ipad",
    "android",
    "echobean",
    "clipboard",
)


def detect_platform(url: str, source_app: str = "") -> str:
    host = (urlparse(url).hostname or "").lower()
    if _host_matches(host, ("youtube.com", "youtu.be")):
        return "youtube"
    if _host_matches(host, ("bilibili.com", "b23.tv")):
        return "bilibili"
    if _host_matches(host, ("douyin.com", "iesdouyin.com")):
        return "douyin"
    if _host_matches(host, ("xiaohongshu.com", "xhslink.com")):
        return "xiaohongshu"
    if _host_matches(host, ("plaud.ai",)):
        return "plaud"
    if _host_matches(host, ("feishu.cn", "larksuite.com", "larkoffice.com")):
        return "feishu"
    if is_podcast_url(url):
        return "podcast"
    if is_direct_media_url(url):
        return "direct_media"
    cleaned_source = (source_app or "").strip().lower()
    if cleaned_source and cleaned_source not in _CLIENT_APP_NAMES:
        return cleaned_source
    return "web"


def preview_url(raw_text: str, source_app: str = "") -> dict[str, Any]:
    """Fast lightweight URL classification without downloading media."""
    payload = extract_share_payload(raw_text)
    cleaned_url = payload["url"] or (raw_text or "").strip()
    suggested_title = payload["caption_title"]
    suggested_author = payload["caption_author"]
    if not cleaned_url:
        return {
            "ok": True,
            "url": "",
            "platform": "web",
            "platform_label": PLATFORM_LABELS["web"],
            "supported": False,
            "suggested_title": suggested_title,
            "suggested_author": suggested_author,
            "error": "未检测到有效链接",
        }

    try:
        validate_clip_url(cleaned_url, resolve_dns=False)
    except ClipError as exc:
        return {
            "ok": True,
            "url": cleaned_url,
            "platform": "unsupported",
            "platform_label": "受限链接",
            "supported": False,
            "suggested_title": suggested_title,
            "suggested_author": suggested_author,
            "error": str(exc),
        }

    platform = detect_platform(cleaned_url, source_app=source_app)
    label = PLATFORM_LABELS.get(platform, platform.capitalize() if platform else "网页")
    if not suggested_title:
        parsed = urlparse(cleaned_url)
        stem = unquote(Path(parsed.path or "").stem).strip()
        if platform == "direct_media" and stem:
            suggested_title = stem[:120]
        else:
            suggested_title = f"{label} 剪藏"

    return {
        "ok": True,
        "url": cleaned_url,
        "platform": platform,
        "platform_label": label,
        "supported": True,
        "suggested_title": suggested_title,
        "suggested_author": suggested_author,
        "error": "",
    }


def clean_share_caption(raw: str) -> str:
    """Strip Douyin/Xiaohongshu boilerplate prefixes and trailing share-code tokens from a caption."""
    cleaned = _DOUYIN_PREFIX_RE.sub("", raw or "")
    cleaned = _DOUYIN_NOISE_TAIL_RE.sub("", cleaned)
    cleaned = _DOUYIN_CODE_TAIL_RE.sub("", cleaned)
    cleaned = _XHS_COPY_TAIL_RE.sub("", cleaned)
    cleaned = _XHS_EMOJI_TOKEN_RE.sub(" ", cleaned)
    cleaned = _DOUYIN_ELLIPSIS_TAG_RE.sub("", cleaned)
    cleaned = re.sub(r"^\s*[\d.]{1,8}\s+(?=【)", "", cleaned)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    cleaned = re.sub(r"(?:\s+#(?:\s*(?:\.\.\.|…))?)+\s*$", "", cleaned).strip()
    cleaned = cleaned.strip(" \t\r\n,，;；:：、")
    if cleaned.startswith("【") and cleaned.endswith("】") and cleaned.count("【") == 1 and cleaned.count("】") == 1:
        inner = cleaned[1:-1].strip()
        inner = re.sub(r"\s*[-·|]\s*(?:小红书|抖音|哔哩哔哩)\s*$", "", inner).strip()
        cleaned = inner
    return cleaned


def extract_share_payload(raw_text: str) -> dict[str, str]:
    """Extract first clean URL, caption_title, and caption_author from mixed share copy."""
    text = (raw_text or "").strip()
    if not text:
        return {"url": "", "caption_title": "", "caption_author": ""}

    match = _URL_RE.search(text) or _FILE_URL_RE.search(text)
    extracted_url = match.group(0).rstrip(_TRAILING_URL_PUNCT) if match else ""

    author_match = _AUTHOR_TAG_RE.search(text)
    caption_author = author_match.group(1).strip() if author_match else ""

    # Remove URL & author tag, then strip platform-specific copy-paste boilerplate
    remaining = text
    if match:
        remaining = f"{text[:match.start()]} {text[match.end():]}"
    if author_match:
        remaining = remaining.replace(author_match.group(0), " ")
    remaining = clean_share_caption(remaining)

    return {
        "url": extracted_url,
        "caption_title": remaining,
        "caption_author": caption_author,
    }


def _clean_caption_lines(raw_lines: list[str]) -> str:
    """Clean and deduplicate repeated/rolling caption lines."""
    deduped: list[str] = []
    for raw in raw_lines:
        line = html.unescape(_TAG_RE.sub("", raw)).strip()
        line = re.sub(r"\s+", " ", line)
        if not line:
            continue
        if deduped:
            prev = deduped[-1]
            if line == prev:
                continue
            if len(line) > len(prev) and line.startswith(prev):
                deduped[-1] = line
                continue
            if len(prev) > len(line) and prev.endswith(line):
                continue
        deduped.append(line)
    return "\n".join(deduped).strip()


def parse_vtt(content: str) -> str:
    """Parse WebVTT subtitle text cleanly."""
    lines: list[str] = []
    skip_block = False
    for raw_line in content.splitlines():
        stripped = raw_line.strip()
        if not stripped:
            skip_block = False
            continue
        if stripped.startswith(("WEBVTT", "Kind:", "Language:")):
            continue
        if stripped.startswith(("NOTE", "STYLE", "REGION")):
            skip_block = True
            continue
        if skip_block:
            continue
        if _TIMESTAMP_RE.search(stripped):
            continue
        if stripped.isdigit():
            continue
        lines.append(stripped)
    return _clean_caption_lines(lines)


def parse_srt(content: str) -> str:
    """Parse SRT subtitle text cleanly."""
    lines: list[str] = []
    for raw_line in content.splitlines():
        stripped = raw_line.strip()
        if not stripped:
            continue
        if stripped.isdigit():
            continue
        if _TIMESTAMP_RE.search(stripped):
            continue
        lines.append(stripped)
    return _clean_caption_lines(lines)


def parse_json3(content: str) -> str:
    """Parse YouTube JSON3 subtitle format cleanly."""
    try:
        payload = json.loads(content)
    except json.JSONDecodeError:
        return ""
    lines: list[str] = []
    for event in payload.get("events", []):
        segs = event.get("segs") or []
        text = "".join(str(seg.get("utf8", "")) for seg in segs).replace("\n", " ").strip()
        if text:
            lines.append(text)
    return _clean_caption_lines(lines)


def parse_subtitle_file(path: Path) -> str:
    """Parse a .vtt, .srt, or .json3 file into clean transcript text."""
    raw = path.read_text(encoding="utf-8", errors="replace")
    suffix = path.suffix.lower()
    if suffix == ".vtt":
        return parse_vtt(raw)
    if suffix == ".srt":
        return parse_srt(raw)
    if suffix == ".json3":
        return parse_json3(raw)
    return ""


def _pick_best_subtitle_file(tmpdir: Path) -> Path | None:
    sub_files = [
        p for p in tmpdir.iterdir()
        if p.is_file() and p.suffix.lower() in (".vtt", ".srt", ".json3")
    ]
    if not sub_files:
        return None

    lang_priority = (".zh-hans.", ".zh-cn.", ".ai-zh.", ".zh.", ".zh-hant.", ".zh-tw.", ".zh-hk.", ".en.")

    def _rank(p: Path) -> tuple[int, int]:
        name = p.name.lower()
        lang_rank = len(lang_priority)
        for idx, token in enumerate(lang_priority):
            if token in name:
                lang_rank = idx
                break
        ext_rank = {".vtt": 0, ".srt": 1, ".json3": 2}.get(p.suffix.lower(), 3)
        return (lang_rank, ext_rank)

    sub_files.sort(key=_rank)
    return sub_files[0]


def _resolve_cookies_file() -> Path | None:
    env_path = os.environ.get("ECHOBEAN_COOKIES_FILE", "").strip()
    candidates: list[Path] = []
    if env_path:
        candidates.append(Path(env_path).expanduser())
    candidates.append(Path.home() / ".config" / "echooooo" / "cookies.txt")
    candidates.append(Path.home() / ".config" / "echobean" / "cookies.txt")
    candidates.append(get_data_dir() / "cookies.txt")
    for p in candidates:
        if p.is_file():
            return p
    return None


def _diagnose_ytdlp_error(stderr: str, url: str) -> str:
    """Translate raw yt-dlp stderr into concise Chinese user-facing messages without traceback noise."""
    cleaned_lines = [
        line.strip()
        for line in (stderr or "").splitlines()
        if line.strip() and not any(noise in line.lower() for noise in _YTDLP_NOISE_PATTERNS)
    ]
    cleaned_text = "\n".join(cleaned_lines)
    low = cleaned_text.lower()

    if any(k in low for k in ("sign in", "cookies", "login", "logged-in", "authentication")):
        return (
            f"该链接需要登录态或 Cookies 才能访问 ({url})。"
            "请确认平台公开访问权限，或在 ~/.config/echobean/cookies.txt 配置有效 Cookies。"
        )
    if "http error 403" in low or "403 forbidden" in low:
        return f"平台拒绝访问 (HTTP 403 Forbidden): {url}，可能需要有效会话或受地区限制。"
    if "http error 404" in low or "video unavailable" in low or "not available" in low:
        return f"视频或页面不存在/已下架: {url}"
    if "no video formats" in low:
        return f"未检测到可下载的视频流（可能是图文笔记或受限页面）: {url}"
    if "unsupported url" in low:
        return f"暂不支持该链接的视频解析: {url}"
    if any(k in low for k in ("timed out", "connection", "name resolution", "network")):
        return f"网络连接超时或无法访问目标站点: {url}"

    tail = cleaned_lines[-1] if cleaned_lines else "未知解析错误"
    tail = re.sub(r"^ERROR:\s*(?:\[[^\]]+\]\s*)?", "", tail, flags=re.IGNORECASE).strip()
    return f"视频解析失败: {tail[:200]}"


def _normalize_publish_date(raw: Any) -> str:
    text = str(raw or "").strip()
    if not text:
        return ""
    if len(text) == 8 and text.isdigit():
        return f"{text[:4]}-{text[4:6]}-{text[6:8]}"
    m = re.search(r"(\d{4}-\d{2}-\d{2})", text)
    if m:
        return m.group(1)
    if text.isdigit() and len(text) in (10, 13):
        try:
            ts = int(text)
            if len(text) == 13:
                ts = ts // 1000
            return datetime.fromtimestamp(ts).astimezone().strftime("%Y-%m-%d")
        except (OSError, ValueError, OverflowError):
            return ""
    return text[:32]


def _extract_meta(
    info: dict[str, Any],
    url: str,
    source_app: str,
    *,
    caption_title: str = "",
    caption_author: str = "",
) -> dict[str, Any]:
    title = str(info.get("title") or info.get("fulltitle") or caption_title or "未命名视频剪藏").strip()
    author = str(
        info.get("uploader")
        or info.get("channel")
        or info.get("creator")
        or info.get("uploader_id")
        or caption_author
        or ""
    ).strip()
    webpage_url = str(info.get("webpage_url") or url).strip()
    duration = float(info.get("duration") or 0.0)
    platform = detect_platform(webpage_url, source_app=source_app)
    cover_url = str(info.get("thumbnail") or "").strip()
    if not cover_url and isinstance(info.get("thumbnails"), list):
        for thumb in reversed(info["thumbnails"]):
            if isinstance(thumb, dict) and str(thumb.get("url") or "").startswith(("http://", "https://")):
                cover_url = str(thumb["url"]).strip()
                break
    publish_date = _normalize_publish_date(
        info.get("upload_date") or info.get("release_date") or info.get("timestamp")
    )
    description = str(info.get("description") or "").strip()[:1000]
    raw_tags = info.get("tags") or info.get("categories") or []
    tags = (
        [str(t).strip() for t in raw_tags if str(t).strip()][:12]
        if isinstance(raw_tags, list)
        else []
    )
    return {
        "title": title,
        "author": author,
        "source_url": webpage_url,
        "duration_sec": round(duration, 2),
        "platform": platform,
        "cover_url": cover_url,
        "publish_date": publish_date,
        "description": description,
        "tags": tags,
    }


def _parse_json_output(stdout: str) -> dict[str, Any]:
    for line in reversed(stdout.splitlines()):
        line = line.strip()
        if line.startswith("{") and line.endswith("}"):
            try:
                parsed = json.loads(line)
                if isinstance(parsed, dict):
                    return parsed
            except json.JSONDecodeError:
                continue
    return {}


def _expand_short_url(url: str) -> str:
    """Level 1: Expand known mobile short URLs (v.douyin.com, xhslink.com, b23.tv) with hop-by-hop SSRF validation."""
    host = (urlparse(url).hostname or "").lower().rstrip(".")
    if not any(host == h or host.endswith(f".{h}") for h in _SHORT_LINK_HOSTS):
        return url
    current_url = url
    try:
        validate_clip_url(current_url, resolve_dns=True)
        with httpx.Client(follow_redirects=False, timeout=10.0, headers=_DEFAULT_HEADERS) as client:
            for _ in range(_MAX_REDIRECT_HOPS + 1):
                with client.stream("GET", current_url) as resp:
                    status = int(getattr(resp, "status_code", 200))
                    resp_headers = getattr(resp, "headers", None) or {}
                    location = str(resp_headers.get("location") or "").strip() if hasattr(resp_headers, "get") else ""
                    if status in _REDIRECT_STATUS_CODES and location:
                        next_url = urljoin(current_url, location)
                        validate_clip_url(next_url, resolve_dns=True)
                        current_url = next_url
                        continue
                    final_url = str(getattr(resp, "url", "") or current_url).strip()
                    if final_url:
                        validate_clip_url(final_url, resolve_dns=True)
                        return final_url
                    return current_url
        return current_url
    except ClipError:
        raise
    except Exception:
        return url


def _is_ytdlp_fatal_without_audio(stderr: str) -> bool:
    low = (stderr or "").lower()
    return any(
        token in low
        for token in (
            "unsupported url",
            "no video formats",
            "fresh cookies",
            "sign in",
            "cookies",
            "login",
            "http error 404",
            "http error 403",
        )
    )


def _emit_progress(
    progress_cb: ProgressCallback | None,
    stage: str,
    stage_label: str,
    progress_pct: int,
    extra: dict[str, Any] | None = None,
) -> None:
    if progress_cb is None:
        return
    try:
        progress_cb(stage, stage_label, int(progress_pct), extra)
    except Exception:
        pass


def _run_ytdlp_extraction(
    target_url: str,
    *,
    yt_dlp: str,
    source_app: str,
    note: str,
    cfg: EchoBeanConfig,
    caption_title: str,
    caption_author: str,
    progress_cb: ProgressCallback | None = None,
) -> tuple[dict[str, Any] | None, str]:
    """Level 2A: Try yt-dlp CLI subtitles first, then bestaudio -> local ASR."""
    cookies_file = _resolve_cookies_file()
    cookie_args = ["--cookies", str(cookies_file)] if cookies_file is not None else []
    meta: dict[str, Any] = {
        "title": caption_title or "未命名视频剪藏",
        "author": caption_author,
        "source_url": target_url,
        "duration_sec": 0.0,
        "platform": detect_platform(target_url, source_app=source_app),
        "cover_url": "",
        "publish_date": "",
        "description": "",
        "tags": [],
    }

    _emit_progress(progress_cb, "fetching_metadata", "正在获取视频信息与字幕…", 25)

    with tempfile.TemporaryDirectory(prefix="echobean_clip_") as tmpdir_str:
        tmpdir = Path(tmpdir_str)

        # Track 1: Zero-media subtitle fetch
        track1_cmd = [
            yt_dlp,
            *cookie_args,
            "--dump-single-json",
            "--write-subs",
            "--write-auto-subs",
            "--sub-langs",
            SUBTITLE_LANGS,
            "--skip-download",
            "--no-warnings",
            "-o",
            str(tmpdir / "%(id)s.%(ext)s"),
            target_url,
        ]
        try:
            proc1 = subprocess.run(
                track1_cmd,
                capture_output=True,
                text=True,
                timeout=90,
                check=False,
            )
        except subprocess.TimeoutExpired:
            return None, f"Track 1 获取视频元数据超时: {target_url}"
        except OSError as exc:
            return None, f"yt-dlp CLI 不可执行: {exc}"

        if proc1.returncode == 0 and proc1.stdout:
            info = _parse_json_output(proc1.stdout)
            if info:
                meta = _extract_meta(
                    info,
                    target_url,
                    source_app,
                    caption_title=caption_title,
                    caption_author=caption_author,
                )
                _emit_progress(
                    progress_cb,
                    "fetching_metadata",
                    f"已识别：{meta['title'][:40]}",
                    32,
                    {"title": meta["title"], "cover_url": meta.get("cover_url", "")},
                )

        best_sub = _pick_best_subtitle_file(tmpdir)
        if best_sub is not None:
            transcript = parse_subtitle_file(best_sub)
            if transcript:
                return (
                    {
                        **meta,
                        "status": "done",
                        "transcript": transcript,
                        "track": "subtitles",
                        "subtitle_file": best_sub.name,
                        "note": note,
                    },
                    "",
                )

        if proc1.returncode != 0 and _is_ytdlp_fatal_without_audio(proc1.stderr or proc1.stdout):
            return None, (proc1.stderr or proc1.stdout or "").strip()

        # Track 2: Audio-only low-bitrate fallback + local ASR
        _emit_progress(progress_cb, "extracting_audio", "未命中现成字幕，正在提取音频流…", 45)
        ffmpeg_bin = asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
        ffmpeg_args = ["--ffmpeg-location", str(Path(ffmpeg_bin).parent)] if ffmpeg_bin else []
        track2_cmd = [
            yt_dlp,
            *cookie_args,
            *ffmpeg_args,
            "-f",
            "bestaudio",
            "-x",
            "--audio-format",
            "m4a",
            "--audio-quality",
            "9",
            "--write-info-json",
            "--no-warnings",
            "-o",
            str(tmpdir / "audio.%(ext)s"),
            target_url,
        ]
        try:
            proc2 = subprocess.run(
                track2_cmd,
                capture_output=True,
                text=True,
                timeout=240,
                check=False,
            )
        except subprocess.TimeoutExpired:
            return None, f"Track 2 音频下载超时: {target_url}"
        except OSError as exc:
            return None, f"yt-dlp CLI 不可执行: {exc}"

        if proc2.returncode != 0:
            return None, (proc2.stderr or proc1.stderr or proc2.stdout or "").strip()

        for info_file in tmpdir.glob("*.info.json"):
            try:
                info = json.loads(info_file.read_text(encoding="utf-8"))
                if isinstance(info, dict):
                    meta = _extract_meta(
                        info,
                        target_url,
                        source_app,
                        caption_title=caption_title,
                        caption_author=caption_author,
                    )
                break
            except (OSError, json.JSONDecodeError):
                pass

        audio_candidates = [
            p for p in tmpdir.iterdir()
            if p.is_file() and p.suffix.lower() in (".m4a", ".mp3", ".wav", ".aac", ".opus", ".ogg", ".webm")
        ]
        if not audio_candidates:
            return None, f"未找到下载的音频文件，无法执行本地转写: {target_url}"

        _emit_progress(progress_cb, "transcribing", "正在本地语音转写…", 70)
        asr_res = asr.transcribe_audio(
            audio_candidates[0],
            cfg=cfg,
            duration_sec=float(meta.get("duration_sec") or 0.0),
        )
        transcript = asr_res.get("text", "").strip()
        if not meta.get("duration_sec") and asr_res.get("duration_sec"):
            meta["duration_sec"] = asr_res["duration_sec"]

        return (
            {
                **meta,
                "status": "done",
                "transcript": transcript,
                "track": "audio-asr",
                "asr_engine": asr_res.get("engine"),
                "asr_model": asr_res.get("model"),
                "note": note,
            },
            "",
        )


def _run_ytdlp_python_extraction(
    target_url: str,
    *,
    source_app: str,
    note: str,
    cfg: EchoBeanConfig,
    caption_title: str,
    caption_author: str,
    progress_cb: ProgressCallback | None = None,
) -> tuple[dict[str, Any] | None, str]:
    """Level 2B: In-process yt_dlp.YoutubeDL fallback when CLI binary is absent (e.g. bundled .app)."""
    try:
        import yt_dlp  # type: ignore
    except ImportError:
        return None, "yt_dlp Python module is not installed"

    cookies_file = _resolve_cookies_file()
    ffmpeg_bin = asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    meta: dict[str, Any] = {
        "title": caption_title or "未命名视频剪藏",
        "author": caption_author,
        "source_url": target_url,
        "duration_sec": 0.0,
        "platform": detect_platform(target_url, source_app=source_app),
        "cover_url": "",
        "publish_date": "",
        "description": "",
        "tags": [],
    }
    sub_langs = [s.strip() for s in SUBTITLE_LANGS.split(",") if s.strip()]
    err1 = ""

    _emit_progress(progress_cb, "fetching_metadata", "正在通过内置引擎获取视频信息与字幕…", 25)

    with tempfile.TemporaryDirectory(prefix="echobean_clip_py_") as tmpdir_str:
        tmpdir = Path(tmpdir_str)

        # Track 1: In-process subtitles + metadata
        ydl_opts_1: dict[str, Any] = {
            "skip_download": True,
            "writesubtitles": True,
            "writeautomaticsub": True,
            "subtitleslangs": sub_langs,
            "outtmpl": str(tmpdir / "%(id)s.%(ext)s"),
            "quiet": True,
            "no_warnings": True,
            "noplaylist": True,
        }
        if cookies_file is not None:
            ydl_opts_1["cookiefile"] = str(cookies_file)
        if ffmpeg_bin:
            ydl_opts_1["ffmpeg_location"] = str(Path(ffmpeg_bin).parent)

        try:
            with yt_dlp.YoutubeDL(ydl_opts_1) as ydl:
                info = ydl.extract_info(target_url, download=True)
            if isinstance(info, dict):
                meta = _extract_meta(
                    info,
                    target_url,
                    source_app,
                    caption_title=caption_title,
                    caption_author=caption_author,
                )
                _emit_progress(
                    progress_cb,
                    "fetching_metadata",
                    f"已识别：{meta['title'][:40]}",
                    32,
                    {"title": meta["title"], "cover_url": meta.get("cover_url", "")},
                )
        except Exception as exc:
            err1 = str(exc)

        best_sub = _pick_best_subtitle_file(tmpdir)
        if best_sub is not None:
            transcript = parse_subtitle_file(best_sub)
            if transcript:
                return (
                    {
                        **meta,
                        "status": "done",
                        "transcript": transcript,
                        "track": "subtitles",
                        "subtitle_file": best_sub.name,
                        "note": note,
                    },
                    "",
                )

        if err1 and _is_ytdlp_fatal_without_audio(err1):
            return None, err1

        # Track 2: In-process bestaudio download -> local ASR
        _emit_progress(progress_cb, "extracting_audio", "未命中现成字幕，正在提取音频流…", 45)
        ydl_opts_2: dict[str, Any] = {
            "format": "bestaudio/best",
            "outtmpl": str(tmpdir / "audio.%(ext)s"),
            "writeinfojson": True,
            "quiet": True,
            "no_warnings": True,
            "noplaylist": True,
        }
        if cookies_file is not None:
            ydl_opts_2["cookiefile"] = str(cookies_file)
        if ffmpeg_bin:
            ydl_opts_2["ffmpeg_location"] = str(Path(ffmpeg_bin).parent)
            ydl_opts_2["postprocessors"] = [
                {
                    "key": "FFmpegExtractAudio",
                    "preferredcodec": "m4a",
                    "preferredquality": "9",
                }
            ]

        try:
            with yt_dlp.YoutubeDL(ydl_opts_2) as ydl:
                info2 = ydl.extract_info(target_url, download=True)
            if isinstance(info2, dict):
                meta = _extract_meta(
                    info2,
                    target_url,
                    source_app,
                    caption_title=caption_title,
                    caption_author=caption_author,
                )
        except Exception as exc:
            return None, str(exc) or err1

        audio_candidates = [
            p for p in tmpdir.iterdir()
            if p.is_file() and p.suffix.lower() in _DIRECT_MEDIA_EXTS
        ]
        if not audio_candidates:
            return None, err1 or f"未找到下载的音频文件，无法执行本地转写: {target_url}"

        _emit_progress(progress_cb, "transcribing", "正在本地语音转写…", 70)
        asr_res = asr.transcribe_audio(
            audio_candidates[0],
            cfg=cfg,
            duration_sec=float(meta.get("duration_sec") or 0.0),
        )
        transcript = asr_res.get("text", "").strip()
        if not meta.get("duration_sec") and asr_res.get("duration_sec"):
            meta["duration_sec"] = asr_res["duration_sec"]

        return (
            {
                **meta,
                "status": "done",
                "transcript": transcript,
                "track": "audio-asr",
                "asr_engine": asr_res.get("engine"),
                "asr_model": asr_res.get("model"),
                "note": note,
            },
            "",
        )


def _download_media_candidates(
    stream_urls: list[str],
    dest_path: Path,
    *,
    referer: str,
    max_bytes: int = _MAX_DIRECT_MEDIA_BYTES,
) -> bool:
    headers = {
        "User-Agent": _CHROME_UA,
        "Referer": referer,
        "Accept": "*/*",
    }
    for stream_url in stream_urls:
        try:
            validate_clip_url(stream_url, resolve_dns=True)
        except ClipError:
            continue
        try:
            current_url = stream_url
            with httpx.Client(follow_redirects=False, timeout=60.0, headers=headers) as client:
                for _ in range(_MAX_REDIRECT_HOPS + 1):
                    with client.stream("GET", current_url) as resp:
                        status = int(getattr(resp, "status_code", 200))
                        resp_headers = getattr(resp, "headers", None) or {}
                        location = str(resp_headers.get("location") or "").strip() if hasattr(resp_headers, "get") else ""
                        if status in _REDIRECT_STATUS_CODES and location:
                            next_url = urljoin(current_url, location)
                            validate_clip_url(next_url, resolve_dns=True)
                            current_url = next_url
                            continue
                        if status >= 400:
                            break
                        final_stream_url = str(getattr(resp, "url", "") or current_url).strip() or current_url
                        validate_clip_url(final_stream_url, resolve_dns=True)
                        ctype = str(resp_headers.get("content-type") or "").lower() if hasattr(resp_headers, "get") else ""
                        if ctype.startswith("text/html"):
                            break
                        clen = str(resp_headers.get("content-length") or "").strip() if hasattr(resp_headers, "get") else ""
                        if clen.isdigit() and int(clen) > max_bytes:
                            break
                        written = 0
                        with dest_path.open("wb") as fh:
                            for chunk in resp.iter_bytes(chunk_size=65536):
                                if not chunk:
                                    continue
                                written += len(chunk)
                                if written > max_bytes:
                                    dest_path.unlink(missing_ok=True)
                                    written = 0
                                    break
                                fh.write(chunk)
                        break
            if dest_path.is_file() and dest_path.stat().st_size > 256:
                return True
        except Exception:
            dest_path.unlink(missing_ok=True)
            continue
    return False


def _launch_chrome_page(playwright_obj: Any) -> tuple[Any, Any, Any]:
    """Launch headless system Chrome with zh-CN locale."""
    try:
        browser = playwright_obj.chromium.launch(channel="chrome", headless=True)
    except Exception:
        browser = playwright_obj.chromium.launch(headless=True)
    context = browser.new_context(locale="zh-CN", user_agent=_CHROME_UA)
    page = context.new_page()
    return browser, context, page


def _combine_caption_and_speech(caption: str, spoken: str) -> str:
    clean_cap = (caption or "").strip()
    clean_spoken = (spoken or "").strip()
    if clean_cap and clean_spoken:
        return f"【分享文案】{clean_cap}\n\n【口播转写】\n{clean_spoken}"
    return clean_spoken or clean_cap


def _extract_douyin_aweme_fields(payload: Any) -> dict[str, Any]:
    """Extract desc, author, duration_sec, video play URLs, and images from Douyin aweme/detail JSON."""
    if not isinstance(payload, dict):
        return {}
    aw = payload.get("aweme_detail")
    if not isinstance(aw, dict):
        return {}

    desc = str(aw.get("desc") or "").strip()
    author_obj = aw.get("author") or {}
    author = str(author_obj.get("nickname") or "").strip() if isinstance(author_obj, dict) else ""

    video = aw.get("video") or {}
    duration_sec = 0.0
    stream_urls: list[str] = []
    if isinstance(video, dict):
        dur_ms = video.get("duration") or 0
        try:
            duration_sec = round(float(dur_ms) / 1000.0, 2) if float(dur_ms) > 0 else 0.0
        except (TypeError, ValueError):
            duration_sec = 0.0
        play_addr = video.get("play_addr") or {}
        if isinstance(play_addr, dict):
            for u in play_addr.get("url_list") or []:
                if isinstance(u, str) and u.strip().startswith(("http://", "https://")):
                    stream_urls.append(u.strip())
        # Prefer lower-bitrate streams if primary play_addr fails
        bit_rates = video.get("bit_rate") or []
        if isinstance(bit_rates, list):
            for br in sorted(
                [b for b in bit_rates if isinstance(b, dict)],
                key=lambda b: int(b.get("bit_rate") or 0),
            ):
                b_play = br.get("play_addr") or {}
                if isinstance(b_play, dict):
                    for u in b_play.get("url_list") or []:
                        if isinstance(u, str) and u.strip().startswith(("http://", "https://")):
                            stream_urls.append(u.strip())

    cover_url = ""
    if isinstance(video, dict):
        for cover_key in ("origin_cover", "cover", "dynamic_cover"):
            cov = video.get(cover_key)
            if isinstance(cov, dict):
                for u in cov.get("url_list") or []:
                    if isinstance(u, str) and u.strip().startswith(("http://", "https://")):
                        cover_url = u.strip()
                        break
            if cover_url:
                break

    publish_date = _normalize_publish_date(aw.get("create_time"))
    tags = re.findall(r"#([^\s#]{1,30})", desc)[:10]

    images = aw.get("images") or aw.get("image_infos") or []
    image_count = len(images) if isinstance(images, list) else 0
    return {
        "desc": desc,
        "author": author,
        "duration_sec": duration_sec,
        "stream_urls": list(dict.fromkeys(stream_urls)),
        "image_count": image_count,
        "cover_url": cover_url,
        "publish_date": publish_date,
        "tags": tags,
    }


def _normalize_douyin_url(url: str) -> str:
    """Convert modal_id=... discover URLs into canonical /video/<id> URLs."""
    parsed = urlparse(url)
    host = (parsed.hostname or "").lower()
    if "douyin.com" in host:
        qs = parse_qs(parsed.query)
        modal_ids = qs.get("modal_id") or []
        if modal_ids and modal_ids[0].strip().isdigit():
            return f"https://www.douyin.com/video/{modal_ids[0].strip()}"
    return url


def _extract_douyin_via_playwright(
    target_url: str,
    *,
    note: str,
    cfg: EchoBeanConfig,
    caption_title: str,
    caption_author: str,
    ytdlp_err: str = "",
) -> dict[str, Any]:
    """Level 3A: Headless Chrome extraction (aweme/detail API + media network capture + DOM) for Douyin."""
    try:
        from playwright.sync_api import sync_playwright  # type: ignore
    except ImportError as exc:
        raise ClipError(
            "当前环境未安装 Playwright，无法进行抖音无头浏览器提取。请安装 playwright 或提供有效 Cookies。"
        ) from exc

    normalized_target = _normalize_douyin_url(target_url)
    validate_clip_url(normalized_target, resolve_dns=True)
    page_data: dict[str, Any] = {}
    detail_infos: list[dict[str, Any]] = []
    captured_media_urls: list[str] = []

    try:
        with sync_playwright() as p:
            browser, context, page = _launch_chrome_page(p)
            try:
                def _on_response(resp: Any) -> None:
                    try:
                        r_url = str(resp.url or "")
                        if "/aweme/v1/web/aweme/detail" in r_url and resp.status == 200:
                            parsed = _extract_douyin_aweme_fields(resp.json())
                            if parsed:
                                detail_infos.append(parsed)
                            return
                        ctype = (resp.headers.get("content-type") or "").lower()
                        if (
                            ("video/" in ctype or "audio/" in ctype or "douyinvod.com" in r_url or "aweme/v1/play" in r_url)
                            and "uuu_265.mp4" not in r_url
                            and r_url.startswith(("http://", "https://"))
                            and resp.status in (200, 206)
                        ):
                            captured_media_urls.append(r_url)
                    except Exception:
                        pass

                def _ssrf_route_guard(route: Any) -> None:
                    req_url = str(getattr(route.request, "url", "") or "")
                    if req_url.startswith(("http://", "https://")):
                        try:
                            validate_clip_url(req_url, resolve_dns=True)
                        except ClipError:
                            route.abort("blockedbyclient")
                            return
                    route.continue_()

                context.route("**/*", _ssrf_route_guard)
                page.on("response", _on_response)
                page.goto(normalized_target, wait_until="domcontentloaded", timeout=22000)
                for _ in range(10):
                    if detail_infos and any(d.get("stream_urls") for d in detail_infos):
                        page.wait_for_timeout(400)
                        break
                    page.wait_for_timeout(500)

                page_data = page.evaluate(
                    """() => {
                        const title = document.title || '';
                        const infoEl = document.querySelector('[data-e2e="detail-video-info"]')
                            || document.querySelector('h1');
                        const info = infoEl ? (infoEl.innerText || '') : '';
                        const authorEl = document.querySelector('[data-e2e="user-info-nickname"]');
                        const author = authorEl ? (authorEl.innerText || '') : '';
                        const srcs = [];
                        document.querySelectorAll('video, video source').forEach(el => {
                            if (el.src) srcs.push(el.src);
                            if (el.currentSrc) srcs.push(el.currentSrc);
                        });
                        return {url: location.href, title, info, author, srcs};
                    }"""
                )
            finally:
                context.close()
                browser.close()
    except ClipError:
        raise
    except Exception as exc:
        cookie_hint = "（或配置浏览器 Cookies）" if "cookie" in ytdlp_err.lower() or "sign in" in ytdlp_err.lower() else ""
        raise ClipError(f"抖音浏览器提取失败{cookie_hint}: {exc}") from exc

    best_detail = next((d for d in detail_infos if d.get("stream_urls") or d.get("desc")), detail_infos[0] if detail_infos else {})
    api_srcs = best_detail.get("stream_urls") or []
    dom_srcs = page_data.get("srcs") or []

    # Priority: aweme/detail play_addr MP4 -> DOM non-blob URLs -> captured DASH/network media URLs
    valid_srcs = list(
        dict.fromkeys(
            s.strip()
            for s in ([*api_srcs, *dom_srcs, *captured_media_urls])
            if isinstance(s, str)
            and s.strip().startswith(("http://", "https://"))
            and "uuu_265.mp4" not in s
        )
    )

    doc_title = re.sub(r"\s*-\s*抖音\s*$", "", str(page_data.get("title") or "")).strip()
    detail_desc = str(best_detail.get("desc") or "").strip()
    info_first_line = str(page_data.get("info") or "").splitlines()[0].strip() if page_data.get("info") else ""
    if caption_title:
        final_title = caption_title
    elif detail_desc:
        final_title = detail_desc.splitlines()[0].strip()[:120]
    elif doc_title:
        final_title = doc_title
    elif info_first_line:
        final_title = info_first_line
    else:
        final_title = "抖音剪藏"

    final_author = str(best_detail.get("author") or page_data.get("author") or "").strip() or caption_author
    final_url = str(page_data.get("url") or normalized_target).strip() or normalized_target
    share_caption = detail_desc or caption_title or info_first_line or doc_title

    # Handle Douyin image-text notes (douyin.com/note/...) cleanly without requiring video stream
    if not valid_srcs and best_detail.get("image_count") and detail_desc:
        note_text = f"【图文笔记】\n{detail_desc}\n\n附图：{best_detail['image_count']} 张"
        return {
            "title": final_title,
            "author": final_author,
            "source_url": final_url,
            "duration_sec": 0.0,
            "platform": "douyin",
            "status": "done",
            "transcript": note_text,
            "track": "douyin-note-text",
            "cover_url": str(best_detail.get("cover_url") or ""),
            "publish_date": str(best_detail.get("publish_date") or ""),
            "description": detail_desc[:1000],
            "tags": best_detail.get("tags") or [],
            "note": note,
        }

    if not valid_srcs:
        raise ClipError(
            "抖音页面需要登录验证或 Cookies，或视频暂不可访问，未提取到可用视频流。可在卡片点击「重试」。"
        )

    with tempfile.TemporaryDirectory(prefix="echobean_douyin_") as tmpdir_str:
        mp4_path = Path(tmpdir_str) / "douyin_video.mp4"
        ok = _download_media_candidates(valid_srcs, mp4_path, referer="https://www.douyin.com/")
        if not ok:
            raise ClipError("抖音视频流下载失败（可能已过期或被防盗链拦截），请点击「重试」。")

        asr_res = asr.transcribe_audio(mp4_path, cfg=cfg)
        spoken = (asr_res.get("text") or "").strip()
        transcript = _combine_caption_and_speech(share_caption, spoken)

        return {
            "title": final_title,
            "author": final_author,
            "source_url": final_url,
            "duration_sec": float(asr_res.get("duration_sec") or best_detail.get("duration_sec") or 0.0),
            "platform": "douyin",
            "status": "done",
            "transcript": transcript,
            "track": "douyin-browser-asr",
            "asr_engine": asr_res.get("engine"),
            "asr_model": asr_res.get("model"),
            "cover_url": str(best_detail.get("cover_url") or ""),
            "publish_date": str(best_detail.get("publish_date") or ""),
            "description": share_caption[:1000],
            "tags": best_detail.get("tags") or [],
            "note": note,
        }


def _extract_balanced_json_object(text: str, start_idx: int) -> str | None:
    """Extract balanced {...} JSON object from text starting at '{'."""
    if start_idx < 0 or start_idx >= len(text) or text[start_idx] != "{":
        return None
    depth = 0
    in_str = False
    escape = False
    for idx in range(start_idx, len(text)):
        ch = text[idx]
        if in_str:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_str = False
            continue
        if ch == '"':
            in_str = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[start_idx : idx + 1]
    return None


def _extract_meta_tags(html_text: str) -> dict[str, str]:
    """Parse meta og:/name= tags and <title> via stdlib HTMLParser."""

    class _MetaParser(HTMLParser):
        def __init__(self) -> None:
            super().__init__()
            self.in_title = False
            self.title_parts: list[str] = []
            self.metas: dict[str, str] = {}

        def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
            t = tag.lower()
            if t == "title":
                self.in_title = True
                return
            if t == "meta":
                attr_map = {k.lower(): (v or "") for k, v in attrs}
                key = (attr_map.get("property") or attr_map.get("name") or "").strip().lower()
                content = attr_map.get("content", "").strip()
                if key and content and key not in self.metas:
                    self.metas[key] = html.unescape(content)

        def handle_endtag(self, tag: str) -> None:
            if tag.lower() == "title":
                self.in_title = False

        def handle_data(self, data: str) -> None:
            if self.in_title:
                self.title_parts.append(data)

    parser = _MetaParser()
    parser.feed(html_text)
    metas = dict(parser.metas)
    raw_title = html.unescape("".join(parser.title_parts)).strip()
    if raw_title:
        metas["__title__"] = re.sub(r"\s+", " ", raw_title)
    return metas


def _extract_xhs_dom_fields(html_text: str) -> dict[str, Any]:
    """Extract #detail-title, #detail-desc, .username, and <video> src from Xiaohongshu HTML."""

    class _XhsDomParser(HTMLParser):
        def __init__(self) -> None:
            super().__init__()
            self.capture_field: str | None = None
            self.capture_depth = 0
            self.fields: dict[str, list[str]] = {"title": [], "desc": [], "author": []}
            self.video_srcs: list[str] = []

        def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
            attr_map = {k.lower(): (v or "") for k, v in attrs}
            if tag.lower() in ("video", "source"):
                src = attr_map.get("src", "").strip()
                if src.startswith(("http://", "https://")):
                    self.video_srcs.append(src)
            if self.capture_field is not None:
                self.capture_depth += 1
                return
            el_id = attr_map.get("id", "")
            classes = set(attr_map.get("class", "").split())
            if el_id == "detail-title":
                self.capture_field = "title"
                self.capture_depth = 1
            elif el_id == "detail-desc":
                self.capture_field = "desc"
                self.capture_depth = 1
            elif "username" in classes:
                self.capture_field = "author"
                self.capture_depth = 1

        def handle_endtag(self, tag: str) -> None:
            if self.capture_field is not None:
                self.capture_depth -= 1
                if self.capture_depth <= 0:
                    self.capture_field = None
                    self.capture_depth = 0

        def handle_data(self, data: str) -> None:
            if self.capture_field is not None:
                self.fields[self.capture_field].append(data)

    parser = _XhsDomParser()
    parser.feed(html_text)
    return {
        "title": html.unescape("".join(parser.fields["title"])).strip(),
        "desc": html.unescape("".join(parser.fields["desc"])).strip(),
        "author": html.unescape("".join(parser.fields["author"])).strip(),
        "video_srcs": list(dict.fromkeys(parser.video_srcs)),
    }


def _collect_xhs_video_urls(note_obj: dict[str, Any]) -> list[str]:
    urls: list[str] = []
    video = note_obj.get("video") or {}
    if not isinstance(video, dict):
        return urls
    stream = (video.get("media") or {}).get("stream") or {}
    if isinstance(stream, dict):
        for codec_key in ("h264", "h265", "av1"):
            items = stream.get(codec_key) or []
            if isinstance(items, list):
                for item in items:
                    if not isinstance(item, dict):
                        continue
                    master = str(item.get("masterUrl") or "").strip()
                    if master.startswith(("http://", "https://")):
                        urls.append(master)
                    for b_url in item.get("backupUrls") or []:
                        if isinstance(b_url, str) and b_url.strip().startswith(("http://", "https://")):
                            urls.append(b_url.strip())
    origin_key = str((video.get("consumer") or {}).get("originVideoKey") or "").strip()
    if origin_key:
        urls.append(f"https://sns-video-bd.xhscdn.com/{origin_key.lstrip('/')}")
    return list(dict.fromkeys(urls))


def parse_xiaohongshu_html(html_text: str, final_url: str = "") -> dict[str, Any]:
    """Parse Xiaohongshu note metadata, text, images, and video streams from HTML or error state."""
    note_title = ""
    note_desc = ""
    note_author = ""
    cover_url = ""
    publish_date = ""
    tags: list[str] = []
    image_count = 0
    video_urls: list[str] = []

    # 1. Try window.__INITIAL_STATE__ -> note.noteDetailMap
    state_match = re.search(r"window\.__INITIAL_STATE__\s*=\s*", html_text)
    if state_match:
        brace_idx = html_text.find("{", state_match.end())
        raw_json = _extract_balanced_json_object(html_text, brace_idx)
        if raw_json:
            normalized_json = re.sub(r":\s*undefined\b", ":null", raw_json)
            try:
                state = json.loads(normalized_json)
            except json.JSONDecodeError:
                state = {}
            if isinstance(state, dict):
                detail_map = (state.get("note") or {}).get("noteDetailMap") or {}
                if isinstance(detail_map, dict):
                    for entry in detail_map.values():
                        if not isinstance(entry, dict):
                            continue
                        note_obj = entry.get("note") if isinstance(entry.get("note"), dict) else entry
                        if not isinstance(note_obj, dict):
                            continue
                        cand_title = str(note_obj.get("title") or "").strip()
                        cand_desc = str(note_obj.get("desc") or "").strip()
                        cand_imgs = note_obj.get("imageList") or []
                        cand_tags = [
                            str(t.get("name")).strip()
                            for t in (note_obj.get("tagList") or [])
                            if isinstance(t, dict) and t.get("name")
                        ]
                        cand_videos = _collect_xhs_video_urls(note_obj)
                        if cand_title or cand_desc or cand_imgs or cand_videos:
                            note_title = cand_title
                            note_desc = cand_desc
                            user_obj = note_obj.get("user") or {}
                            if isinstance(user_obj, dict):
                                note_author = str(user_obj.get("nickname") or "").strip()
                            tags = cand_tags
                            image_count = len(cand_imgs) if isinstance(cand_imgs, list) else 0
                            if isinstance(cand_imgs, list) and cand_imgs:
                                first_img = cand_imgs[0]
                                if isinstance(first_img, dict):
                                    cover_url = str(
                                        first_img.get("urlDefault")
                                        or first_img.get("urlPre")
                                        or first_img.get("url")
                                        or ""
                                    ).strip()
                            publish_date = _normalize_publish_date(note_obj.get("time"))
                            video_urls = cand_videos
                            break

    # 2. DOM & <meta> fallback
    dom = _extract_xhs_dom_fields(html_text)
    metas = _extract_meta_tags(html_text)
    if not note_title:
        og_title = re.sub(r"\s*[-·|]\s*小红书\s*$", "", metas.get("og:title") or "").strip()
        page_title = re.sub(r"\s*[-·|]\s*小红书\s*$", "", metas.get("__title__") or "").strip()
        if page_title in ("小红书", "小红书 - 你的生活兴趣社区", "404"):
            page_title = ""
        note_title = dom["title"] or og_title or page_title
    if not note_desc:
        note_desc = dom["desc"] or metas.get("og:description") or metas.get("description") or ""
    if not note_author:
        note_author = dom["author"]
    if not video_urls and dom["video_srcs"]:
        video_urls = dom["video_srcs"]
    if not cover_url:
        cover_url = str(metas.get("og:image") or "").strip()

    # 3. Check for 404 / error_code=300031 / login gate when no note content was recovered
    parsed_final = urlparse(final_url or "")
    qs = parse_qs(parsed_final.query)
    err_code = (qs.get("error_code") or [""])[0]
    err_msg = unquote((qs.get("error_msg") or [""])[0])
    has_note_content = bool(note_title or note_desc or image_count or video_urls)

    if (
        not has_note_content
        or "/404" in parsed_final.path
        or err_code == "300031"
        or "当前笔记暂时无法浏览" in html_text
        or "当前笔记暂时无法浏览" in err_msg
    ):
        if "/404" in parsed_final.path or err_code == "300031" or "当前笔记暂时无法浏览" in (html_text + err_msg):
            raise ClipError(
                "小红书笔记暂时无法浏览（常见原因：链接缺少 xsec_token 访问令牌，或笔记已设为私密/下架）。"
                "请从小红书 App 复制完整分享短链（xhslink.com/...）后粘贴，或在卡片点击「重试」。"
            )
        if any(k in html_text for k in ("扫码登录", "请登录后查看", "登录后查看更多")):
            raise ClipError(
                "小红书页面需要登录验证才能查看。请使用包含完整 xsec_token 的分享短链（xhslink.com/...），"
                "或配置 Cookies 后在卡片点击「重试」。"
            )
        raise ClipError("未能从该小红书页面提取到正文或视频内容，请确认链接完整有效后点击「重试」。")

    return {
        "title": note_title or "小红书笔记",
        "desc": note_desc,
        "author": note_author,
        "tags": tags,
        "image_count": image_count,
        "video_urls": video_urls,
        "cover_url": cover_url,
        "publish_date": publish_date,
        "final_url": final_url,
    }


def _format_xhs_note_text(parsed: dict[str, Any]) -> str:
    parts: list[str] = []
    if parsed.get("title"):
        parts.append(f"【标题】{parsed['title']}")
    if parsed.get("author"):
        parts.append(f"【作者】{parsed['author']}")
    if parsed.get("desc"):
        parts.append(parsed["desc"])
    if parsed.get("tags"):
        parts.append("标签：" + " ".join(f"#{t}" for t in parsed["tags"]))
    if parsed.get("image_count"):
        parts.append(f"附图：{parsed['image_count']} 张")
    return "\n\n".join(parts).strip()


def _extract_xiaohongshu(
    target_url: str,
    *,
    canonical_url: str,
    note: str,
    cfg: EchoBeanConfig,
    caption_title: str,
    caption_author: str,
) -> dict[str, Any]:
    """Level 3B: Xiaohongshu HTTP + Playwright fallback supporting both video ASR and image-text notes."""
    parsed_note: dict[str, Any] | None = None
    last_error: ClipError | None = None
    final_page_url = target_url

    # Step 1: Fast HTTP fetch first (with hop-by-hop SSRF validation)
    validate_clip_url(target_url, resolve_dns=True)
    try:
        final_page_url, _ctype, body_text, _status = _safe_http_get(target_url, timeout=15.0)
        parsed_note = parse_xiaohongshu_html(body_text, final_url=final_page_url)
    except ClipError as exc:
        last_error = exc
        # Propagate SSRF rejections or explicit /404 / error_code=300031 without launching Chrome
        if (
            "出于安全限制" in str(exc)
            or "300031" in final_page_url
            or "/404" in urlparse(final_page_url).path
        ):
            raise exc
    except Exception:
        pass

    # Step 2: Playwright headless Chrome fallback when HTTP missed JS-rendered content
    if parsed_note is None:
        try:
            from playwright.sync_api import sync_playwright  # type: ignore

            with sync_playwright() as p:
                browser, context, page = _launch_chrome_page(p)
                try:
                    page.goto(target_url, wait_until="domcontentloaded", timeout=20000)
                    page.wait_for_timeout(3000)
                    final_page_url = page.url or target_url
                    html_text = page.content()
                finally:
                    context.close()
                    browser.close()
            parsed_note = parse_xiaohongshu_html(html_text, final_url=final_page_url)
        except ClipError as exc:
            raise exc
        except ImportError:
            if last_error is not None:
                raise last_error
            raise ClipError("未能获取小红书笔记内容，且未安装 Playwright。")
        except Exception as exc:
            if last_error is not None:
                raise last_error
            raise ClipError(f"小红书页面解析失败: {exc}") from exc

    final_title = (parsed_note.get("title") or caption_title or "小红书笔记").strip()
    final_author = (parsed_note.get("author") or caption_author or "").strip()
    out_url = canonical_url if "/404" in urlparse(final_page_url).path else (final_page_url or canonical_url)
    video_urls = parsed_note.get("video_urls") or []

    if video_urls:
        with tempfile.TemporaryDirectory(prefix="echobean_xhs_") as tmpdir_str:
            mp4_path = Path(tmpdir_str) / "xhs_video.mp4"
            if _download_media_candidates(video_urls, mp4_path, referer="https://www.xiaohongshu.com/"):
                asr_res = asr.transcribe_audio(mp4_path, cfg=cfg)
                spoken = (asr_res.get("text") or "").strip()
                note_caption = _format_xhs_note_text(parsed_note)
                transcript = _combine_caption_and_speech(note_caption, spoken)
                return {
                    "title": final_title,
                    "author": final_author,
                    "source_url": out_url,
                    "duration_sec": float(asr_res.get("duration_sec") or 0.0),
                    "platform": "xiaohongshu",
                    "status": "done",
                    "transcript": transcript,
                    "track": "xhs-video-asr",
                    "asr_engine": asr_res.get("engine"),
                    "asr_model": asr_res.get("model"),
                    "cover_url": str(parsed_note.get("cover_url") or ""),
                    "publish_date": str(parsed_note.get("publish_date") or ""),
                    "description": str(parsed_note.get("desc") or "")[:1000],
                    "tags": parsed_note.get("tags") or [],
                    "note": note,
                }

    # Image-text note (no video stream): return clean structured text
    note_text = _format_xhs_note_text(parsed_note)
    return {
        "title": final_title,
        "author": final_author,
        "source_url": out_url,
        "duration_sec": 0.0,
        "platform": "xiaohongshu",
        "status": "done",
        "transcript": note_text,
        "track": "note-text",
        "cover_url": str(parsed_note.get("cover_url") or ""),
        "publish_date": str(parsed_note.get("publish_date") or ""),
        "description": str(parsed_note.get("desc") or "")[:1000],
        "tags": parsed_note.get("tags") or [],
        "note": note,
    }


def parse_web_article_html(html_text: str, url: str = "") -> dict[str, str]:
    """Extract clean title, author, and readable article paragraphs from HTML."""
    metas = _extract_meta_tags(html_text)

    class _ArticleParser(HTMLParser):
        def __init__(self) -> None:
            super().__init__()
            self.skip_depth = 0
            self.in_main_depth = 0
            self.in_block = False
            self.cur_parts: list[str] = []
            self.main_blocks: list[str] = []
            self.body_blocks: list[str] = []

        def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
            t = tag.lower()
            if t in ("script", "style", "noscript", "svg", "nav", "footer", "aside"):
                self.skip_depth += 1
                return
            if self.skip_depth > 0:
                return
            if t in ("article", "main"):
                self.in_main_depth += 1
            if t in ("p", "h1", "h2", "h3", "li", "blockquote"):
                self.in_block = True
                self.cur_parts = []

        def handle_endtag(self, tag: str) -> None:
            t = tag.lower()
            if t in ("script", "style", "noscript", "svg", "nav", "footer", "aside"):
                if self.skip_depth > 0:
                    self.skip_depth -= 1
                return
            if self.skip_depth > 0:
                return
            if t in ("p", "h1", "h2", "h3", "li", "blockquote") and self.in_block:
                text = re.sub(r"\s+", " ", html.unescape("".join(self.cur_parts))).strip()
                self.in_block = False
                self.cur_parts = []
                if len(text) >= 2:
                    if self.in_main_depth > 0:
                        self.main_blocks.append(text)
                    self.body_blocks.append(text)
            if t in ("article", "main") and self.in_main_depth > 0:
                self.in_main_depth -= 1

        def handle_data(self, data: str) -> None:
            if self.skip_depth == 0 and self.in_block:
                self.cur_parts.append(data)

    parser = _ArticleParser()
    parser.feed(html_text)
    raw_blocks = parser.main_blocks if parser.main_blocks else parser.body_blocks

    _CHROME_FOOTER_NOISE = ("行吟信息科技", "沪ICP备", "公网安备", "增值电信业务经营许可证", "违法不良信息举报")
    deduped: list[str] = []
    for block in raw_blocks:
        if any(noise in block for noise in _CHROME_FOOTER_NOISE):
            continue
        if not deduped or deduped[-1] != block:
            deduped.append(block)

    title = (metas.get("og:title") or metas.get("__title__") or "网页剪藏").strip()
    author = (metas.get("author") or metas.get("article:author") or "").strip()
    cover_url = (metas.get("og:image") or metas.get("twitter:image") or "").strip()
    publish_date = _normalize_publish_date(
        metas.get("article:published_time") or metas.get("date") or metas.get("pubdate")
    )
    description = (metas.get("og:description") or metas.get("description") or "").strip()[:1000]
    raw_kw = metas.get("keywords") or ""
    tags = [k.strip() for k in re.split(r"[,，;；]+", raw_kw) if k.strip()][:10]
    body = "\n\n".join(deduped).strip()
    if not body:
        body = description

    return {
        "title": title,
        "author": author,
        "body": body,
        "source_url": url,
        "cover_url": cover_url,
        "publish_date": publish_date,
        "description": description,
        "tags": tags,
    }


def _strip_xml_ns(tag: str) -> str:
    if "}" in tag:
        return tag.split("}", 1)[1].lower()
    return tag.lower()


def parse_podcast_rss(xml_text: str, source_url: str = "") -> dict[str, Any] | None:
    """Parse RSS/Atom podcast XML and return first episode metadata + audio enclosure URL."""
    try:
        root = ET.fromstring(xml_text.strip())
    except ET.ParseError:
        return None

    channel = root.find("channel")
    if channel is None:
        for elem in root.iter():
            if _strip_xml_ns(elem.tag) == "channel":
                channel = elem
                break
    container = channel if channel is not None else root

    channel_title = ""
    channel_author = ""
    channel_cover = ""
    channel_tags: list[str] = []
    for child in list(container):
        t = _strip_xml_ns(child.tag)
        txt = (child.text or "").strip()
        if t == "title" and txt and not channel_title:
            channel_title = txt
        elif t in ("author", "creator") and txt and not channel_author:
            channel_author = txt
        elif t == "image":
            href = (child.attrib.get("href") or "").strip()
            if href and not channel_cover:
                channel_cover = href
            else:
                url_el = child.find("url")
                if url_el is not None and (url_el.text or "").strip() and not channel_cover:
                    channel_cover = (url_el.text or "").strip()
        elif t == "category":
            cat_txt = (child.attrib.get("text") or txt or "").strip()
            if cat_txt and cat_txt not in channel_tags:
                channel_tags.append(cat_txt)

    items = [el for el in list(container) if _strip_xml_ns(el.tag) in ("item", "entry")]
    for item in items:
        audio_url = ""
        title = ""
        author = ""
        desc = ""
        pub_date = ""
        cover = ""
        for child in list(item):
            t = _strip_xml_ns(child.tag)
            txt = (child.text or "").strip()
            if t == "title" and txt and not title:
                title = txt
            elif t in ("author", "creator") and txt and not author:
                author = txt
            elif t in ("description", "summary") and txt and not desc:
                desc = html.unescape(_TAG_RE.sub(" ", txt))
                desc = re.sub(r"\s+", " ", desc).strip()
            elif t in ("pubdate", "published", "updated") and txt and not pub_date:
                pub_date = _normalize_publish_date(txt)
            elif t == "image" and not cover:
                cover = (child.attrib.get("href") or "").strip()
            elif t == "enclosure":
                enc_url = (child.attrib.get("url") or "").strip()
                enc_type = (child.attrib.get("type") or "").lower()
                if enc_url and (
                    enc_type.startswith("audio/")
                    or is_direct_media_url(enc_url)
                    or not enc_type
                ):
                    audio_url = urljoin(source_url, enc_url)
            elif t == "link" and not audio_url:
                rel = (child.attrib.get("rel") or "").lower()
                href = (child.attrib.get("href") or "").strip()
                ltype = (child.attrib.get("type") or "").lower()
                if rel == "enclosure" and href and (ltype.startswith("audio/") or is_direct_media_url(href)):
                    audio_url = urljoin(source_url, href)
        if audio_url:
            return {
                "title": title or channel_title or "播客单集",
                "author": author or channel_author,
                "audio_url": audio_url,
                "cover_url": cover or channel_cover,
                "publish_date": pub_date,
                "description": desc[:1000],
                "tags": channel_tags[:8],
                "source_url": source_url,
            }
    return None


def parse_podcast_html(html_text: str, source_url: str = "") -> dict[str, Any] | None:
    """Extract audio URL, title, author, and cover from podcast HTML (Xiaoyuzhou / Apple / og:audio)."""
    metas = _extract_meta_tags(html_text)
    audio_url = (metas.get("og:audio:secure_url") or metas.get("og:audio") or "").strip()
    title = (metas.get("og:title") or metas.get("__title__") or "").strip()
    author = (metas.get("author") or metas.get("og:site_name") or "").strip()
    cover_url = (metas.get("og:image") or metas.get("twitter:image") or "").strip()
    description = (metas.get("og:description") or metas.get("description") or "").strip()
    publish_date = _normalize_publish_date(metas.get("article:published_time"))

    # Inspect Xiaoyuzhou __NEXT_DATA__ or JSON-LD if audio_url not yet found
    if not audio_url:
        next_match = re.search(
            r'<script[^>]+id=["\']__NEXT_DATA__["\'][^>]*>(.*?)</script>',
            html_text,
            flags=re.IGNORECASE | re.DOTALL,
        )
        if next_match:
            try:
                nd = json.loads(next_match.group(1))
                ep = ((nd.get("props") or {}).get("pageProps") or {}).get("episode") or {}
                if isinstance(ep, dict):
                    enc = ep.get("enclosure") or {}
                    media_src = ((ep.get("media") or {}).get("source") or {})
                    audio_url = str(
                        (enc.get("url") if isinstance(enc, dict) else "")
                        or (media_src.get("url") if isinstance(media_src, dict) else "")
                        or ""
                    ).strip()
                    if not title:
                        title = str(ep.get("title") or "").strip()
                    if not description:
                        description = str(ep.get("description") or ep.get("shownotes") or "").strip()
                    if not cover_url:
                        img = ep.get("image") or {}
                        if isinstance(img, dict):
                            cover_url = str(img.get("picUrl") or img.get("largePicUrl") or "").strip()
                    if not author:
                        pod = ep.get("podcast") or {}
                        if isinstance(pod, dict):
                            author = str(pod.get("title") or pod.get("author") or "").strip()
                    if not publish_date:
                        publish_date = _normalize_publish_date(ep.get("pubDate"))
            except (json.JSONDecodeError, AttributeError):
                pass

    if not audio_url:
        audio_tag = re.search(
            r'<(?:audio|source)\b[^>]*\bsrc=["\']([^"\']+)["\']',
            html_text,
            flags=re.IGNORECASE,
        )
        if audio_tag:
            audio_url = audio_tag.group(1).strip()

    if not audio_url:
        return None

    return {
        "title": title or "播客单集",
        "author": author,
        "audio_url": urljoin(source_url, audio_url),
        "cover_url": cover_url,
        "publish_date": publish_date,
        "description": description[:1000],
        "tags": ["podcast"],
        "source_url": source_url,
    }


def _extract_direct_media(
    target_url: str,
    *,
    note: str,
    cfg: EchoBeanConfig,
    caption_title: str,
    caption_author: str,
    progress_cb: ProgressCallback | None = None,
) -> dict[str, Any]:
    """Direct media URL fast path (.mp3/.m4a/.wav/.mp4/.aac/.opus/.ogg/.webm) -> ASR."""
    validate_clip_url(target_url, resolve_dns=True)
    parsed = urlparse(target_url)
    ext = Path(unquote(parsed.path or "")).suffix.lower()
    if ext not in _DIRECT_MEDIA_EXTS:
        ext = ".m4a"
    raw_stem = unquote(Path(parsed.path or "").stem).strip()
    title = caption_title or raw_stem or "直链音频剪藏"

    _emit_progress(progress_cb, "extracting_audio", "正在下载直链音视频…", 45, {"title": title})
    with tempfile.TemporaryDirectory(prefix="echobean_direct_") as tmpdir_str:
        dest_path = Path(tmpdir_str) / f"media{ext}"
        ok = _download_media_candidates([target_url], dest_path, referer=target_url)
        if not ok:
            raise ClipError(f"直链音视频下载失败（链接不可达、非媒体类型或超过体积限制）: {target_url}")

        _emit_progress(progress_cb, "transcribing", "正在本地语音转写…", 70)
        asr_res = asr.transcribe_audio(dest_path, cfg=cfg)
        transcript = (asr_res.get("text") or "").strip()
        return {
            "title": title,
            "author": caption_author,
            "source_url": target_url,
            "duration_sec": float(asr_res.get("duration_sec") or 0.0),
            "platform": "direct_media",
            "status": "done",
            "transcript": transcript,
            "track": "direct-media-asr",
            "asr_engine": asr_res.get("engine"),
            "asr_model": asr_res.get("model"),
            "cover_url": "",
            "publish_date": "",
            "description": "",
            "tags": ["audio"],
            "note": note,
        }


def _extract_podcast(
    target_url: str,
    *,
    note: str,
    cfg: EchoBeanConfig,
    caption_title: str,
    caption_author: str,
    progress_cb: ProgressCallback | None = None,
) -> dict[str, Any] | None:
    """Podcast fast path: RSS XML enclosure or HTML og:audio / __NEXT_DATA__ -> download -> ASR."""
    validate_clip_url(target_url, resolve_dns=True)
    _emit_progress(progress_cb, "fetching_metadata", "正在解析播客单集与音频地址…", 25)
    try:
        final_url, ctype, body_text, _status = _safe_http_get(target_url, timeout=15.0)
    except ClipError:
        raise
    except Exception as exc:
        raise ClipError(f"播客页面抓取失败: {exc}") from exc

    parsed_pod: dict[str, Any] | None = None
    stripped_head = body_text.lstrip()[:256].lower()
    if (
        "xml" in ctype
        or "rss" in ctype
        or stripped_head.startswith("<?xml")
        or "<rss" in stripped_head
        or "<feed" in stripped_head
    ):
        parsed_pod = parse_podcast_rss(body_text, source_url=final_url)
    if parsed_pod is None:
        parsed_pod = parse_podcast_html(body_text, source_url=final_url)
    if parsed_pod is None or not parsed_pod.get("audio_url"):
        return None

    audio_url = str(parsed_pod["audio_url"]).strip()
    validate_clip_url(audio_url, resolve_dns=True)
    title = caption_title or str(parsed_pod.get("title") or "播客单集").strip()
    author = str(parsed_pod.get("author") or caption_author or "").strip()
    cover_url = str(parsed_pod.get("cover_url") or "").strip()

    _emit_progress(
        progress_cb,
        "extracting_audio",
        f"正在下载播客音频：{title[:32]}…",
        45,
        {"title": title, "cover_url": cover_url},
    )
    ext = Path(unquote(urlparse(audio_url).path or "")).suffix.lower()
    if ext not in _DIRECT_MEDIA_EXTS:
        ext = ".mp3"
    with tempfile.TemporaryDirectory(prefix="echobean_podcast_") as tmpdir_str:
        audio_path = Path(tmpdir_str) / f"episode{ext}"
        ok = _download_media_candidates([audio_url], audio_path, referer=final_url)
        if not ok:
            raise ClipError(f"播客音频下载失败: {audio_url}")

        _emit_progress(progress_cb, "transcribing", "正在本地语音转写播客音频…", 70)
        asr_res = asr.transcribe_audio(audio_path, cfg=cfg)
        spoken = (asr_res.get("text") or "").strip()
        desc = str(parsed_pod.get("description") or "").strip()
        transcript = spoken or desc
        return {
            "title": title,
            "author": author,
            "source_url": final_url,
            "duration_sec": float(asr_res.get("duration_sec") or 0.0),
            "platform": "podcast",
            "status": "done",
            "transcript": transcript,
            "track": "podcast-asr",
            "asr_engine": asr_res.get("engine"),
            "asr_model": asr_res.get("model"),
            "cover_url": cover_url,
            "publish_date": str(parsed_pod.get("publish_date") or ""),
            "description": desc,
            "tags": parsed_pod.get("tags") or ["podcast"],
            "note": note,
        }


def _extract_web_article(
    target_url: str,
    *,
    note: str,
    caption_title: str,
    caption_author: str,
) -> dict[str, Any]:
    """Level 4: Generic web article fallback via safe redirect-checked httpx + HTML extraction."""
    try:
        final_url, _ctype, html_text, _status = _safe_http_get(target_url, timeout=15.0)
    except ClipError:
        raise
    except Exception as exc:
        raise ClipError(f"网页抓取失败: {exc}") from exc

    parsed = parse_web_article_html(html_text, url=final_url)
    if not parsed["body"]:
        raise ClipError(f"未能从网页提取到可读正文内容: {final_url}")

    return {
        "title": parsed["title"] or caption_title or "网页剪藏",
        "author": parsed["author"] or caption_author,
        "source_url": final_url,
        "duration_sec": 0.0,
        "platform": detect_platform(final_url),
        "status": "done",
        "transcript": parsed["body"],
        "track": "web-article",
        "cover_url": str(parsed.get("cover_url") or ""),
        "publish_date": str(parsed.get("publish_date") or ""),
        "description": str(parsed.get("description") or ""),
        "tags": parsed.get("tags") or [],
        "note": note,
    }


def clip_url(
    url: str,
    *,
    source_app: str = "",
    note: str = "",
    cfg: EchoBeanConfig | None = None,
    caption_title: str = "",
    caption_author: str = "",
    progress_cb: ProgressCallback | None = None,
) -> dict[str, Any]:
    """Run multi-level clip extraction pipeline on a URL or raw share copy."""
    payload = extract_share_payload(url)
    cleaned_url = payload["url"] or (url or "").strip()
    eff_caption_title = caption_title or payload["caption_title"]
    eff_caption_author = caption_author or payload["caption_author"]
    if note:
        cleaned_note = clean_share_caption(note)
        if cleaned_note:
            note = cleaned_note

    validate_clip_url(cleaned_url, resolve_dns=True)
    cfg = cfg or load_config()

    # Level 1: Expand short URLs + detect platform
    _emit_progress(progress_cb, "resolving_url", "正在解析链接与平台…", 10)
    expanded_url = _expand_short_url(cleaned_url)
    validate_clip_url(expanded_url, resolve_dns=True)
    platform = detect_platform(expanded_url, source_app=source_app)
    if platform == "web":
        platform = detect_platform(cleaned_url, source_app=source_app)

    # Fast Path P: Plaud shared link (https://web.plaud.ai/s/...)
    if platform == "plaud":
        _emit_progress(progress_cb, "fetching_metadata", "正在通过 Plaud 授权读取分享内容…", 45)
        try:
            from backend import plaud_integration

            plaud_res = plaud_integration.fetch_plaud_share_link(expanded_url, cfg=cfg)
        except Exception as exc:
            raise ClipError(f"Plaud 分享链接拉取失败: {exc}") from exc
        transcript_text = str(plaud_res.get("transcript") or "").strip()
        return {
            "title": str(plaud_res.get("title") or eff_caption_title or "Plaud 记录").strip(),
            "author": str(plaud_res.get("author") or eff_caption_author or "Plaud").strip(),
            "source_url": expanded_url,
            "duration_sec": float(plaud_res.get("duration_sec") or 0.0),
            "platform": "plaud",
            "status": "done",
            "transcript": transcript_text,
            "track": "plaud-share",
            "asr_engine": None,
            "asr_model": None,
            "cover_url": "",
            "publish_date": "",
            "description": transcript_text[:500],
            "tags": ["plaud"],
            "note": note,
        }

    # Fast Path F: Feishu / Lark Minutes, Docx, Wiki
    if platform == "feishu":
        _emit_progress(progress_cb, "fetching_metadata", "正在拉取飞书妙记 / 云文档…", 45)
        try:
            from backend import feishu_integration

            fs_res = feishu_integration.fetch_feishu_url_content(expanded_url, cfg=cfg)
        except Exception as exc:
            raise ClipError(f"飞书链接拉取失败: {exc}") from exc
        transcript_text = str(fs_res.get("transcript") or "").strip()
        return {
            "title": str(fs_res.get("title") or eff_caption_title or "飞书内容").strip(),
            "author": str(fs_res.get("author") or eff_caption_author or "飞书").strip(),
            "source_url": expanded_url,
            "duration_sec": float(fs_res.get("duration_sec") or 0.0),
            "platform": "feishu",
            "status": "done",
            "transcript": transcript_text,
            "track": str((fs_res.get("metadata") or {}).get("via") or "feishu-api"),
            "asr_engine": None,
            "asr_model": None,
            "cover_url": "",
            "publish_date": "",
            "description": transcript_text[:500],
            "tags": ["feishu"],
            "note": note,
        }

    # Fast Path A: Direct media file URL (.mp3/.m4a/.wav/.mp4/...) -> ASR
    if platform == "direct_media" or is_direct_media_url(expanded_url):
        return _extract_direct_media(
            expanded_url,
            note=note,
            cfg=cfg,
            caption_title=eff_caption_title,
            caption_author=eff_caption_author,
            progress_cb=progress_cb,
        )

    # Fast Path B: Podcast RSS feed or episode web page (Xiaoyuzhou / Apple / og:audio)
    if platform == "podcast":
        pod_res = _extract_podcast(
            expanded_url,
            note=note,
            cfg=cfg,
            caption_title=eff_caption_title,
            caption_author=eff_caption_author,
            progress_cb=progress_cb,
        )
        if pod_res is not None:
            return pod_res

    # Level 2: yt-dlp (CLI binary OR in-process Python module fallback) subtitles + audio -> ASR
    yt_dlp_bin = asr.find_binary("yt-dlp", ("/opt/homebrew/bin/yt-dlp",))
    ytdlp_err = ""
    ytdlp_target = cleaned_url if "/404" in urlparse(expanded_url).path else expanded_url

    if yt_dlp_bin is not None:
        res, ytdlp_err = _run_ytdlp_extraction(
            ytdlp_target,
            yt_dlp=yt_dlp_bin,
            source_app=source_app,
            note=note,
            cfg=cfg,
            caption_title=eff_caption_title,
            caption_author=eff_caption_author,
            progress_cb=progress_cb,
        )
        if res is not None:
            return res
        if "不可执行" in ytdlp_err and _has_yt_dlp_module():
            res, ytdlp_err = _run_ytdlp_python_extraction(
                ytdlp_target,
                source_app=source_app,
                note=note,
                cfg=cfg,
                caption_title=eff_caption_title,
                caption_author=eff_caption_author,
                progress_cb=progress_cb,
            )
            if res is not None:
                return res
    elif _has_yt_dlp_module():
        res, ytdlp_err = _run_ytdlp_python_extraction(
            ytdlp_target,
            source_app=source_app,
            note=note,
            cfg=cfg,
            caption_title=eff_caption_title,
            caption_author=eff_caption_author,
            progress_cb=progress_cb,
        )
        if res is not None:
            return res
    elif platform in ("youtube", "bilibili"):
        raise ClipError("yt-dlp 未安装（CLI 与内置 Python 模块均不可用），请执行 `brew install yt-dlp` 或 `pip install yt-dlp`。")

    # Level 3: Dedicated Douyin & Xiaohongshu extractors
    if platform == "douyin":
        _emit_progress(progress_cb, "extracting_audio", "正在使用抖音专用解析器提取内容…", 45)
        return _extract_douyin_via_playwright(
            expanded_url,
            note=note,
            cfg=cfg,
            caption_title=eff_caption_title,
            caption_author=eff_caption_author,
            ytdlp_err=ytdlp_err,
        )

    if platform == "xiaohongshu":
        _emit_progress(progress_cb, "fetching_metadata", "正在解析小红书笔记内容…", 40)
        return _extract_xiaohongshu(
            expanded_url,
            canonical_url=cleaned_url,
            note=note,
            cfg=cfg,
            caption_title=eff_caption_title,
            caption_author=eff_caption_author,
        )

    # Level 4: Generic Web Article Fallback (also check og:audio for generic podcast blogs)
    low_err = ytdlp_err.lower()
    if platform in ("web", "podcast") or "unsupported url" in low_err or "no video formats" in low_err:
        _emit_progress(progress_cb, "fetching_metadata", "正在提取网页正文内容…", 50)
        return _extract_web_article(
            expanded_url,
            note=note,
            caption_title=eff_caption_title,
            caption_author=eff_caption_author,
        )

    raise ClipError(_diagnose_ytdlp_error(ytdlp_err, cleaned_url))
