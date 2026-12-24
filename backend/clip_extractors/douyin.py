"""Zero-config Douyin extractor.

Tier 0a: mobile Safari UA + plain HTTP request to the public SSR share page
``https://www.iesdouyin.com/share/{video|note|slides}/{aweme_id}/``.  The page
embeds ``window._ROUTER_DATA`` JSON; replacing ``/playwm/`` with ``/play/`` in
``video.play_addr.url_list`` yields a watermark-free stream without any login.

Tier 1: when Douyin answers with an Argus challenge page (no ``_ROUTER_DATA``),
hand off to the native Mac WKWebView through :mod:`webview_bridge`.

Only httpx + stdlib are used.
"""

from __future__ import annotations

import json
import re
import threading
import time
from pathlib import Path
from typing import Any, Callable
from urllib.parse import parse_qs, urljoin, urlparse

import httpx

from backend.clip_extractors.base import (
    ClipErrorCode,
    ClipMetaResult,
    StructuredClipError,
    TTLCache,
    TokenBucket,
    extract_balanced_json_object,
)

DOUYIN_MOBILE_UA = (
    "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) "
    "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"
)
DOUYIN_MOBILE_HEADERS: dict[str, str] = {
    "User-Agent": DOUYIN_MOBILE_UA,
    "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
    "Referer": "https://www.douyin.com/",
}

DOUYIN_PAGE_KINDS: tuple[str, ...] = ("video", "note", "slides")
SHARE_BASE_TEMPLATE = "https://www.iesdouyin.com/share/{kind}/{aweme_id}/"
THROTTLE_COOLDOWN_SEC = 30.0
CACHE_TTL_SEC = 600.0

_AWEME_ID_MIN_LEN = 10
_AWEME_ID_MAX_LEN = 25
_PATH_ID_RE = re.compile(
    rf"/(?:share/)?(video|note|slides)/(\d{{{_AWEME_ID_MIN_LEN},{_AWEME_ID_MAX_LEN}}})(?:/|$)",
    re.IGNORECASE,
)
_NUMERIC_ID_RE = re.compile(rf"^\d{{{_AWEME_ID_MIN_LEN},{_AWEME_ID_MAX_LEN}}}$")
_HASHTAG_RE = re.compile(r"#([^\s#]{1,40})")
_TRAILING_HASHTAGS_RE = re.compile(r"(?:\s*#[^\s#]+)+\s*$")
_NOT_FOUND_MARKERS = (
    "SYSTEM_ITEM_NOT_EXIST",
    "SYSTEM_ITEM_NOT_EXIST_REASON",
    "已删除",
    "作品已删除",
    "视频已删除",
    "私密",
    "仅自己可见",
    "不可见",
    "已下架",
    "不存在",
    "已失效",
    "审核中",
    "无法查看",
)
_SHORT_HOST_SUFFIX = "v.douyin.com"

_RATE_LIMITER = TokenBucket(rate=1.0, burst=6.0)
_PARSE_CACHE = TTLCache(default_ttl_sec=CACHE_TTL_SEC)
_COOLDOWN_LOCK = threading.Lock()
_COOLDOWN_UNTIL = 0.0


# ---------------------------------------------------------------------------
# State helpers (tests may reset/inject)
# ---------------------------------------------------------------------------


def reset_douyin_state(*, reset_limiter: bool = True) -> None:
    """Clear parse cache and limiter/cooldown state (used by tests and diagnostics)."""
    global _COOLDOWN_UNTIL
    _PARSE_CACHE.clear()
    with _COOLDOWN_LOCK:
        _COOLDOWN_UNTIL = 0.0
    if reset_limiter:
        _RATE_LIMITER.reset()


def _trigger_cooldown(seconds: float | None = None) -> None:
    global _COOLDOWN_UNTIL
    duration = THROTTLE_COOLDOWN_SEC if seconds is None else float(seconds)
    with _COOLDOWN_LOCK:
        _COOLDOWN_UNTIL = max(_COOLDOWN_UNTIL, time.monotonic() + max(0.0, duration))


def _cooldown_remaining() -> float:
    with _COOLDOWN_LOCK:
        return max(0.0, _COOLDOWN_UNTIL - time.monotonic())


def _clear_cooldown() -> None:
    global _COOLDOWN_UNTIL
    with _COOLDOWN_LOCK:
        _COOLDOWN_UNTIL = 0.0


def _emit_progress(
    progress_cb: Callable[[str, str, int, dict[str, Any] | None], None] | None,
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


# ---------------------------------------------------------------------------
# URL / ID parsing & short-link resolution
# ---------------------------------------------------------------------------


def _canonical_share_url(kind: str | None, aweme_id: str) -> str:
    eff_kind = (kind or "video").lower()
    if eff_kind not in DOUYIN_PAGE_KINDS:
        eff_kind = "video"
    return f"https://www.iesdouyin.com/share/{eff_kind}/{aweme_id}/"


def parse_douyin_aweme_id(url: str) -> tuple[str | None, str | None]:
    """Extract ``(kind, aweme_id)`` from a Douyin URL without network access."""
    raw = (url or "").strip()
    if not raw:
        return None, None
    parsed = urlparse(raw)
    host = (parsed.hostname or "").lower().rstrip(".")
    if "douyin.com" not in host:
        return None, None

    kind: str | None = None
    aweme_id: str | None = None
    match = _PATH_ID_RE.search(parsed.path or "")
    if match:
        kind = match.group(1).lower()
        aweme_id = match.group(2)
    if not aweme_id:
        qs = parse_qs(parsed.query or "")
        for key in ("modal_id", "aweme_id", "awemeId", "vid"):
            values = qs.get(key) or []
            for value in values:
                candidate = str(value).strip()
                if _NUMERIC_ID_RE.match(candidate):
                    aweme_id = candidate
                    break
            if aweme_id:
                break
    if not aweme_id:
        return None, None
    return kind, aweme_id


def _is_douyin_short_host(host: str) -> bool:
    clean = (host or "").lower().rstrip(".")
    return clean == _SHORT_HOST_SUFFIX or clean.endswith("." + _SHORT_HOST_SUFFIX)


def _safe_url_for_log(url: str) -> str:
    """Remove credentials, query and fragment before a URL enters diagnostic detail."""
    raw = str(url or "").strip()
    if not raw:
        return ""
    try:
        parsed = urlparse(raw)
        host = parsed.hostname or ""
        if parsed.port:
            host = f"{host}:{parsed.port}"
        path = parsed.path or ""
        return f"{parsed.scheme}://{host}{path}"[:180]
    except Exception:
        return raw.split("?", 1)[0].split("#", 1)[0][:180]


def resolve_douyin_short_url(url: str, *, timeout: float = 10.0) -> str:
    """Follow a ``v.douyin.com`` short link hop-by-hop with SSRF validation.

    Stops as soon as the redirect target reveals ``share/{kind}/{id}`` (or a
    numeric video path) and returns the canonical share URL without ever
    requesting the desktop ``www.douyin.com`` page.
    """
    from backend import video_clipper as _vc

    current = (url or "").strip()
    _vc.validate_clip_url(current, resolve_dns=True)
    host = (urlparse(current).hostname or "").lower().rstrip(".")
    if not _is_douyin_short_host(host):
        kind, aweme_id = parse_douyin_aweme_id(current)
        return _canonical_share_url(kind, aweme_id) if aweme_id else current

    try:
        with httpx.Client(follow_redirects=False, timeout=timeout, headers=DOUYIN_MOBILE_HEADERS) as client:
            for _ in range(_vc._MAX_REDIRECT_HOPS + 1):
                _vc.validate_clip_url(current, resolve_dns=True)
                with client.stream("GET", current) as resp:
                    status = int(getattr(resp, "status_code", 200))
                    resp_headers = getattr(resp, "headers", None) or {}
                    location = (
                        str(resp_headers.get("location") or "").strip()
                        if hasattr(resp_headers, "get")
                        else ""
                    )
                    if status in _vc._REDIRECT_STATUS_CODES and location:
                        next_url = urljoin(current, location)
                        # SSRF validation on every hop; ClipError propagates to caller.
                        _vc.validate_clip_url(next_url, resolve_dns=True)
                        kind, aweme_id = parse_douyin_aweme_id(next_url)
                        if aweme_id:
                            return _canonical_share_url(kind, aweme_id)
                        current = next_url
                        continue
                    final_url = str(getattr(resp, "url", "") or current).strip() or current
                    kind, aweme_id = parse_douyin_aweme_id(final_url)
                    if aweme_id:
                        return _canonical_share_url(kind, aweme_id)
                    return final_url
    except _vc.ClipError:
        raise
    except httpx.HTTPError as exc:
        raise StructuredClipError(
            ClipErrorCode.NETWORK,
            detail=f"douyin short link network error: {type(exc).__name__} {_safe_url_for_log(current)}",
        ) from exc

    raise StructuredClipError(
        ClipErrorCode.EXTRACT_FAILED,
        detail=f"douyin short link exceeded redirect limit without aweme id: {_safe_url_for_log(url)}",
    )


def _resolve_target(url: str) -> tuple[str | None, str]:
    kind, aweme_id = parse_douyin_aweme_id(url)
    if aweme_id:
        return kind, aweme_id
    expanded = resolve_douyin_short_url(url)
    kind, aweme_id = parse_douyin_aweme_id(expanded)
    if aweme_id:
        return kind, aweme_id
    raise StructuredClipError(
        ClipErrorCode.EXTRACT_FAILED,
        detail=f"cannot resolve douyin aweme id from url: {_safe_url_for_log(url)}",
    )


# ---------------------------------------------------------------------------
# SSR page fetch + _ROUTER_DATA parsing
# ---------------------------------------------------------------------------


def _safe_validate_media_url(url: str) -> bool:
    raw = (url or "").strip()
    if not raw.startswith(("http://", "https://")):
        return False
    try:
        from backend import video_clipper as _vc

        _vc.validate_clip_url(raw, resolve_dns=False)
        return True
    except Exception:
        return False


def _filter_reason_text(video_info_res: dict[str, Any]) -> str:
    parts: list[str] = []
    filter_list = video_info_res.get("filter_list")
    if isinstance(filter_list, list):
        for entry in filter_list:
            if isinstance(entry, dict):
                for value in entry.values():
                    if isinstance(value, (str, int, float)) and str(value).strip():
                        parts.append(str(value).strip())
            elif entry is not None:
                parts.append(str(entry))
    for key in ("detail_msg", "status_msg", "message", "notice", "filter_reason"):
        value = video_info_res.get(key)
        if isinstance(value, (str, int, float)) and str(value).strip():
            parts.append(str(value).strip())
    return " | ".join(parts)


def _is_not_found_reason(reason: str) -> bool:
    low = (reason or "").upper()
    return any(marker.upper() in low for marker in _NOT_FOUND_MARKERS)


def _watermark_free_play_candidates(raw_url: str) -> list[str]:
    raw = (raw_url or "").strip()
    if not raw:
        return []
    out: list[str] = []
    if "/playwm/" in raw:
        out.append(raw.replace("/playwm/", "/play/"))
    out.append(raw)
    return out


def _collect_play_candidates(play_addr: Any, target: list[str]) -> None:
    if not isinstance(play_addr, dict):
        return
    url_list = play_addr.get("url_list")
    if not isinstance(url_list, list):
        return
    for raw_url in url_list:
        if not isinstance(raw_url, str):
            continue
        for candidate in _watermark_free_play_candidates(raw_url):
            if _safe_validate_media_url(candidate):
                target.append(candidate)


def _pick_first_url_from_cover(value: Any) -> str:
    if isinstance(value, str):
        return value.strip() if _safe_validate_media_url(value) else ""
    if not isinstance(value, dict):
        return ""
    for key in ("url_list",):
        urls = value.get(key)
        if isinstance(urls, list):
            for u in urls:
                if isinstance(u, str) and _safe_validate_media_url(u):
                    return u.strip()
    for key in ("url", "origin_url", "display_image"):
        u = value.get(key)
        if isinstance(u, str) and _safe_validate_media_url(u):
            return u.strip()
    return ""


def _extract_image_urls(item: dict[str, Any]) -> tuple[list[str], int]:
    urls: list[str] = []
    raw_images = item.get("images")
    if isinstance(raw_images, list):
        for entry in raw_images:
            if isinstance(entry, str):
                if _safe_validate_media_url(entry):
                    urls.append(entry.strip())
            elif isinstance(entry, dict):
                found = _pick_first_url_from_cover(entry)
                if not found:
                    for key in ("origin_url", "url_list", "download_url_list", "url"):
                        found = _pick_first_url_from_cover(entry.get(key))
                        if found:
                            break
                if found:
                    urls.append(found)
    raw_infos = item.get("image_infos")
    if isinstance(raw_infos, list):
        for entry in raw_infos:
            if isinstance(entry, dict):
                found = _pick_first_url_from_cover(entry)
                if found:
                    urls.append(found)
    deduped = list(dict.fromkeys(urls))
    count = 0
    if isinstance(raw_images, list):
        count = len(raw_images)
    if not count and isinstance(raw_infos, list):
        count = len(raw_infos)
    return deduped, count


def _parse_aweme_item(item: dict[str, Any], expected_aweme_id: str = "") -> dict[str, Any]:
    aweme_id = str(
        item.get("aweme_id") or item.get("awemeId") or item.get("group_id_str") or ""
    ).strip()
    if expected_aweme_id and aweme_id and aweme_id != str(expected_aweme_id):
        raise StructuredClipError(
            ClipErrorCode.EXTRACT_FAILED,
            detail=f"douyin aweme_id mismatch: expected={expected_aweme_id} actual={aweme_id}",
        )
    if not aweme_id and expected_aweme_id:
        aweme_id = str(expected_aweme_id).strip()

    desc = str(item.get("desc") or item.get("description") or "").strip()
    author_obj = item.get("author")
    author = ""
    if isinstance(author_obj, dict):
        author = str(author_obj.get("nickname") or author_obj.get("unique_id") or "").strip()

    video = item.get("video")
    video = video if isinstance(video, dict) else {}

    duration_raw = video.get("duration")
    if duration_raw is None:
        duration_raw = item.get("duration")
    duration_sec = 0.0
    try:
        dur_val = float(duration_raw or 0.0)
        if dur_val > 0:
            duration_sec = round(dur_val / 1000.0, 2)
    except (TypeError, ValueError):
        duration_sec = 0.0

    try:
        aweme_type = int(item.get("aweme_type") or item.get("awemeType") or 0)
    except (TypeError, ValueError):
        aweme_type = 0

    stream_urls: list[str] = []
    _collect_play_candidates(video.get("play_addr"), stream_urls)
    bit_rates = video.get("bit_rate")
    if isinstance(bit_rates, list):
        valid_brs = [br for br in bit_rates if isinstance(br, dict)]
        valid_brs.sort(key=lambda br: int(br.get("bit_rate") or 0))
        for br in valid_brs:
            _collect_play_candidates(br.get("play_addr"), stream_urls)
    stream_urls = list(dict.fromkeys(stream_urls))

    music = item.get("music")
    music_url = ""
    if isinstance(music, dict):
        music_url = _pick_first_url_from_cover(music.get("play_url"))

    image_urls, image_count = _extract_image_urls(item)

    cover_url = ""
    for key in ("origin_cover", "cover", "dynamic_cover", "ai_dynamic_cover"):
        cover_url = _pick_first_url_from_cover(video.get(key))
        if cover_url:
            break
    if not cover_url and image_urls:
        cover_url = image_urls[0]

    try:
        from backend import video_clipper as _vc

        publish_date = _vc._normalize_publish_date(item.get("create_time"))
    except Exception:
        publish_date = ""

    tags = list(dict.fromkeys(_HASHTAG_RE.findall(desc)))[:10]
    is_image_note = aweme_type == 68 or (image_count > 0 and not stream_urls)

    return {
        "aweme_id": aweme_id,
        "desc": desc,
        "author": author,
        "duration_sec": duration_sec,
        "aweme_type": aweme_type,
        "stream_urls": stream_urls,
        "music_url": music_url,
        "image_count": image_count,
        "image_urls": image_urls,
        "cover_url": cover_url,
        "publish_date": publish_date,
        "tags": tags,
        "is_image_note": is_image_note,
    }


def parse_douyin_router_data(router_data: Any, expected_aweme_id: str = "") -> dict[str, Any]:
    """Parse a ``window._ROUTER_DATA`` object (from SSR HTML or native WebView callback)."""
    if isinstance(router_data, str):
        try:
            router_data = json.loads(router_data)
        except json.JSONDecodeError as exc:
            raise StructuredClipError(
                ClipErrorCode.THROTTLED,
                detail=f"router_data string is not valid JSON: {exc}",
            ) from exc
    if not isinstance(router_data, dict):
        raise StructuredClipError(
            ClipErrorCode.THROTTLED,
            detail=f"router_data is not an object: {type(router_data).__name__}",
        )

    not_found_reasons: list[str] = []
    has_filtered_items = False
    video_info_res_list: list[dict[str, Any]] = []

    loader_data = router_data.get("loaderData")
    if isinstance(loader_data, dict):
        for value in loader_data.values():
            if not isinstance(value, dict):
                continue
            vir = value.get("videoInfoRes")
            if isinstance(vir, dict):
                video_info_res_list.append(vir)
            elif "item_list" in value or "filter_list" in value:
                video_info_res_list.append(value)
    if isinstance(router_data.get("videoInfoRes"), dict):
        video_info_res_list.append(router_data["videoInfoRes"])

    for vir in video_info_res_list:
        item_list = vir.get("item_list")
        if isinstance(item_list, list) and item_list:
            items = [it for it in item_list if isinstance(it, dict)]
            if not items:
                continue
            chosen = items[0]
            if expected_aweme_id:
                for item in items:
                    item_id = str(item.get("aweme_id") or "").strip()
                    if item_id == str(expected_aweme_id):
                        chosen = item
                        break
            return _parse_aweme_item(chosen, expected_aweme_id)
        filter_list = vir.get("filter_list")
        if isinstance(filter_list, list) and filter_list:
            # 与 Swift WebExtractor 一致：filter_list 非空且 item_list 为空即判定内容不存在。
            has_filtered_items = True
            not_found_reasons.append(_filter_reason_text(vir) or "filter_list non-empty")
            continue
        reason = _filter_reason_text(vir)
        if reason and _is_not_found_reason(reason):
            not_found_reasons.append(reason)

    # Direct aweme_detail shape (native WebView fallback / legacy API capture).
    for key in ("aweme_detail", "awemeDetail"):
        detail = router_data.get(key)
        if isinstance(detail, dict):
            return _parse_aweme_item(detail, expected_aweme_id)

    if isinstance(router_data.get("item_list"), list) and router_data["item_list"]:
        ordered_list = [it for it in router_data["item_list"] if isinstance(it, dict)]
        if ordered_list:
            return _parse_aweme_item(ordered_list[0], expected_aweme_id)

    if has_filtered_items or not_found_reasons:
        raise StructuredClipError(
            ClipErrorCode.NOT_FOUND,
            detail=f"douyin filter_list: {'; '.join(not_found_reasons)[:300]}" if not_found_reasons else "douyin filter_list non-empty",
        )
    raise StructuredClipError(
        ClipErrorCode.THROTTLED,
        detail="router_data has no videoInfoRes item_list",
    )


def parse_douyin_share_html(html_text: str, expected_aweme_id: str = "") -> dict[str, Any]:
    """Extract and parse ``window._ROUTER_DATA`` from an SSR share page."""
    text = html_text or ""
    if not text.strip():
        raise StructuredClipError(ClipErrorCode.THROTTLED, detail="empty share page")
    marker = "window._ROUTER_DATA"
    idx = text.find(marker)
    if idx < 0:
        # Challenge / Argus pages have no _ROUTER_DATA; normal pages also include
        # `nonce="argus-csp-token"` so presence of that token alone is NOT a signal.
        has_argus = "argus-csp-token" in text
        raise StructuredClipError(
            ClipErrorCode.THROTTLED,
            detail=f"share page missing _ROUTER_DATA (len={len(text)}, argus={has_argus})",
        )
    eq_idx = text.find("=", idx + len(marker))
    brace_idx = text.find("{", eq_idx if eq_idx >= 0 else idx)
    raw_json = extract_balanced_json_object(text, brace_idx) if brace_idx >= 0 else None
    if not raw_json:
        raise StructuredClipError(
            ClipErrorCode.THROTTLED,
            detail="share page _ROUTER_DATA JSON block could not be balanced",
        )
    try:
        router_data = json.loads(raw_json)
    except json.JSONDecodeError as exc:
        raise StructuredClipError(
            ClipErrorCode.THROTTLED,
            detail=f"share page _ROUTER_DATA JSON invalid: {exc}",
        ) from exc
    return parse_douyin_router_data(router_data, expected_aweme_id)


def _fetch_share_page(kind: str, aweme_id: str) -> str:
    from backend import video_clipper as _vc

    page_url = SHARE_BASE_TEMPLATE.format(kind=kind, aweme_id=aweme_id)
    _vc.validate_clip_url(page_url, resolve_dns=True)
    if not _RATE_LIMITER.acquire():
        _trigger_cooldown()
        raise StructuredClipError(
            ClipErrorCode.THROTTLED,
            detail="douyin rate limiter wait exhausted",
        )
    try:
        _final_url, _ctype, text, _status = _vc._safe_http_get(
            page_url,
            timeout=15.0,
            headers=DOUYIN_MOBILE_HEADERS,
        )
        return text
    except _vc.ClipError as exc:
        raise StructuredClipError(
            ClipErrorCode.EXTRACT_FAILED,
            detail=f"share page blocked by SSRF guard: {type(exc).__name__} {_safe_url_for_log(page_url)}",
        ) from exc
    except httpx.HTTPStatusError as exc:
        status_code = getattr(getattr(exc, "response", None), "status_code", 0) or 0
        if status_code in (403, 429):
            _trigger_cooldown()
            raise StructuredClipError(
                ClipErrorCode.THROTTLED,
                detail=f"share page HTTP {status_code}",
            ) from exc
        if status_code == 404:
            raise StructuredClipError(ClipErrorCode.NOT_FOUND, detail="share page HTTP 404") from exc
        raise StructuredClipError(
            ClipErrorCode.NETWORK,
            detail=f"share page HTTP {status_code}",
        ) from exc
    except httpx.HTTPError as exc:
        raise StructuredClipError(
            ClipErrorCode.NETWORK,
            detail=f"share page network error: {type(exc).__name__} {_safe_url_for_log(page_url)}",
        ) from exc
    except Exception as exc:
        raise StructuredClipError(
            ClipErrorCode.NETWORK,
            detail=f"share page fetch error: {type(exc).__name__} {_safe_url_for_log(page_url)}",
        ) from exc


def _tier0_attempt(
    aweme_id: str,
    kind_hint: str | None,
    progress_cb: Callable[[str, str, int, dict[str, Any] | None], None] | None = None,
) -> tuple[dict[str, Any] | None, bool, StructuredClipError | None]:
    """Try SSR share pages for the detected kind first, then remaining kinds."""
    ordered: list[str] = []
    if kind_hint and kind_hint in DOUYIN_PAGE_KINDS:
        ordered.append(kind_hint)
    for kind in DOUYIN_PAGE_KINDS:
        if kind not in ordered:
            ordered.append(kind)

    throttled_any = False
    last_error: StructuredClipError | None = None
    for idx, kind in enumerate(ordered):
        try:
            _emit_progress(
                progress_cb,
                "fetching_metadata",
                "正在通过移动端分享页读取作品信息…",
                25 + min(idx, 3) * 3,
            )
            html = _fetch_share_page(kind, aweme_id)
            parsed = parse_douyin_share_html(html, aweme_id)
            return parsed, False, None
        except StructuredClipError as exc:
            if exc.code == ClipErrorCode.NOT_FOUND.value:
                # Trust an explicit not-found only from the preferred kind; a
                # secondary kind may legitimately not contain the same media type.
                if kind == ordered[0]:
                    raise
                last_error = exc
                continue
            last_error = exc
            if exc.code == ClipErrorCode.THROTTLED.value:
                throttled_any = True
                _trigger_cooldown()
                # 视频被挑战时最多再用 note 探测一次，不再无意义地打 slides；
                # note 同样命中 Argus 挑战时立即停止并进入冷却。
                if kind == "note":
                    break
                if kind == "video" and any(k == "note" for k in ordered[idx + 1 :]):
                    continue
                break
            # NETWORK / EXTRACT_FAILED: try other kinds too (e.g. /note may differ).
            continue
    return None, throttled_any, last_error


# ---------------------------------------------------------------------------
# Tier 1: native WKWebView bridge
# ---------------------------------------------------------------------------


def _result_from_webview_payload(
    res: dict[str, Any],
    aweme_id: str,
) -> dict[str, Any]:
    router_data = res.get("router_data")
    if router_data:
        return parse_douyin_router_data(router_data, aweme_id)
    html_text = res.get("html")
    if isinstance(html_text, str) and html_text.strip():
        return parse_douyin_share_html(html_text, aweme_id)

    media_urls = [
        str(u).strip()
        for u in (res.get("media_urls") or [])
        if isinstance(u, str) and _safe_validate_media_url(u)
    ]
    page_text = str(res.get("page_text") or "").strip()
    page_title = str(res.get("page_title") or "").strip()
    if media_urls or page_text:
        desc = page_text or page_title
        return {
            "aweme_id": aweme_id,
            "desc": desc,
            "author": "",
            "duration_sec": 0.0,
            "aweme_type": 0,
            "stream_urls": list(dict.fromkeys(media_urls)),
            "music_url": "",
            "image_count": 0,
            "image_urls": [],
            "cover_url": "",
            "publish_date": "",
            "tags": [],
            "is_image_note": not bool(media_urls),
        }
    raise StructuredClipError(
        ClipErrorCode.THROTTLED,
        detail="webview returned ok without router_data/html/media payload",
    )


def _tier1_via_webview(
    aweme_id: str,
    kind_hint: str | None,
    *,
    task_id: str,
    status_callback: Callable[..., None] | None = None,
) -> tuple[dict[str, Any] | None, dict[str, Any]]:
    """Ask the Mac native window for the page. Returns (parsed_or_none, bridge_result).

    ``(None, result)`` means no client was online (no ack within the probe window)
    and the caller should back off and retry Tier 0a once.
    """
    from backend.clip_extractors import webview_bridge

    page_kind = kind_hint if kind_hint in DOUYIN_PAGE_KINDS else "video"
    request_url = SHARE_BASE_TEMPLATE.format(kind=page_kind, aweme_id=aweme_id)
    res = webview_bridge.request_webview(
        task_id=task_id or f"clip_douyin_{aweme_id}",
        url=request_url,
        platform="douyin",
        mode="silent",
        ua="mobile",
        timeout_sec=webview_bridge.get_result_timeout_sec(),
        hint="throttled",
        status_callback=status_callback,
    )
    outcome = str(res.get("outcome") or "")
    if outcome == "no_client":
        return None, res
    if outcome == "ok":
        return _result_from_webview_payload(res, aweme_id), res
    if outcome == "cancelled":
        raise StructuredClipError(
            ClipErrorCode.EXTRACT_FAILED,
            detail="webview confirmation was cancelled by the user",
        )
    if outcome == "failed":
        error_code = str(res.get("error_code") or "").strip()
        valid_codes = {c.value for c in ClipErrorCode}
        code = error_code if error_code in valid_codes else ClipErrorCode.EXTRACT_FAILED.value
        raise StructuredClipError(code, detail=f"webview failed: {error_code or 'unknown'}")
    if outcome == "timed_out":
        if str(res.get("phase") or "") == "awaiting_user":
            raise StructuredClipError(
                ClipErrorCode.NEEDS_HUMAN_TIMEOUT,
                detail="webview needs_human confirmation timed out",
            )
        raise StructuredClipError(
            ClipErrorCode.THROTTLED,
            detail="webview did not return a result before timeout",
        )
    raise StructuredClipError(
        ClipErrorCode.EXTRACT_FAILED,
        detail=f"unexpected webview outcome: {outcome}",
    )


# ---------------------------------------------------------------------------
# Result construction
# ---------------------------------------------------------------------------


def _derive_title(parsed: dict[str, Any], caption_title: str) -> str:
    provided = (caption_title or "").strip()
    if provided:
        return provided[:120]
    desc = str(parsed.get("desc") or "").strip()
    first_line = desc.splitlines()[0].strip() if desc else ""
    cleaned = _TRAILING_HASHTAGS_RE.sub("", first_line).strip()
    if cleaned:
        return cleaned[:120]
    author = str(parsed.get("author") or "").strip()
    if author:
        return f"{author}的抖音作品"
    return "抖音剪藏"


def _format_note_text(parsed: dict[str, Any]) -> str:
    parts: list[str] = []
    desc = str(parsed.get("desc") or "").strip()
    if desc:
        parts.append(desc)
    author = str(parsed.get("author") or "").strip()
    if author:
        parts.append(f"【作者】{author}")
    image_count = int(parsed.get("image_count") or 0)
    if image_count > 0:
        parts.append(f"附图：{image_count} 张")
    if not parts:
        parts.append(str(parsed.get("desc") or "抖音图文笔记"))
    return "\n\n".join(parts).strip() or "抖音图文笔记"


def _base_result_fields(
    parsed: dict[str, Any],
    *,
    title: str,
    author: str,
    source_url: str,
    note: str,
) -> dict[str, Any]:
    return {
        "title": title,
        "author": author,
        "platform": "douyin",
        "source_url": source_url,
        "cover_url": str(parsed.get("cover_url") or ""),
        "publish_date": str(parsed.get("publish_date") or ""),
        "description": str(parsed.get("desc") or "")[:1000],
        "tags": list(parsed.get("tags") or []),
        "note": note,
    }


def _build_clip_result(
    parsed: dict[str, Any],
    *,
    aweme_id: str,
    note: str,
    cfg: Any,
    caption_title: str,
    caption_author: str,
    progress_cb: Callable[[str, str, int, dict[str, Any] | None], None] | None,
) -> ClipMetaResult:
    desc = str(parsed.get("desc") or "").strip()
    author = str(parsed.get("author") or caption_author or "").strip()
    title = _derive_title(parsed, caption_title)
    image_count = int(parsed.get("image_count") or 0)
    is_image_note = bool(parsed.get("is_image_note")) or int(parsed.get("aweme_type") or 0) == 68 or (
        image_count > 0 and not (parsed.get("stream_urls") or [])
    )
    source_url = f"https://www.douyin.com/{'note' if is_image_note else 'video'}/{aweme_id}"
    base = _base_result_fields(
        parsed,
        title=title,
        author=author,
        source_url=source_url,
        note=note,
    )

    if is_image_note:
        text = _format_note_text(parsed)
        return ClipMetaResult(
            **base,
            duration_sec=float(parsed.get("duration_sec") or 0.0),
            status="done",
            transcript=text,
            track="douyin-note-text",
            text_quality="full",
            image_count=image_count,
        )

    stream_urls = list(parsed.get("stream_urls") or [])
    duration_sec = float(parsed.get("duration_sec") or 0.0)
    if not stream_urls:
        if desc:
            return ClipMetaResult(
                **base,
                duration_sec=duration_sec,
                status="done",
                transcript=desc,
                track="douyin-caption-only",
                text_quality="caption_only",
                image_count=image_count,
            )
        raise StructuredClipError(
            ClipErrorCode.NO_MEDIA,
            detail="douyin item has no stream urls and empty desc",
        )

    with _temporary_clip_dir() as tmpdir_str:
        mp4_path = Path(tmpdir_str) / "douyin_video.mp4"
        _emit_progress(progress_cb, "extracting_audio", "正在下载无水印视频流…", 50)
        from backend import video_clipper as _vc

        ok = _vc._download_media_candidates(
            stream_urls,
            mp4_path,
            referer="https://www.douyin.com/",
        )
        if not ok:
            raise StructuredClipError(
                ClipErrorCode.EXTRACT_FAILED,
                detail=f"douyin media download failed ({len(stream_urls)} candidates)",
            )

        _emit_progress(progress_cb, "transcribing", "正在本地语音转写…", 70)
        asr_res: dict[str, Any] = {}
        spoken = ""
        try:
            from backend import asr as _asr

            asr_res = _asr.transcribe_audio(
                mp4_path,
                cfg=cfg,
                duration_sec=duration_sec,
            ) or {}
            spoken = str(asr_res.get("text") or "").strip()
        except Exception as exc:
            if not desc:
                raise StructuredClipError(
                    ClipErrorCode.EXTRACT_FAILED,
                    detail=f"douyin ASR failed: {exc}",
                ) from exc
            asr_res = {}
            spoken = ""

        if not spoken:
            if desc:
                return ClipMetaResult(
                    **base,
                    duration_sec=duration_sec,
                    status="done",
                    transcript=desc,
                    track="douyin-caption-only",
                    text_quality="caption_only",
                    image_count=image_count,
                )
            raise StructuredClipError(
                ClipErrorCode.NO_MEDIA,
                detail="douyin ASR returned empty and desc is empty",
            )

        transcript = _vc._combine_caption_and_speech(desc, spoken) if desc else spoken
        eff_duration = float(asr_res.get("duration_sec") or duration_sec or 0.0)
        return ClipMetaResult(
            **base,
            duration_sec=eff_duration,
            status="done",
            transcript=transcript,
            track="douyin-asr",
            asr_engine=asr_res.get("engine"),
            asr_model=asr_res.get("model"),
            text_quality="full",
            image_count=image_count,
        )


class _temporary_clip_dir:
    """Thin context manager over config.temporary_directory (keeps imports lazy)."""

    def __init__(self, prefix: str = "echobean_douyin_") -> None:
        self.prefix = prefix
        self._cm: Any = None

    def __enter__(self) -> str:
        from backend.config import temporary_directory

        self._cm = temporary_directory(prefix=self.prefix)
        return self._cm.__enter__()

    def __exit__(self, *exc_info: Any) -> Any:
        if self._cm is not None:
            return self._cm.__exit__(*exc_info)
        return False


# ---------------------------------------------------------------------------
# Public entrypoint
# ---------------------------------------------------------------------------


def extract_douyin_url(
    url: str,
    *,
    cleaned_url: str = "",
    note: str = "",
    cfg: Any = None,
    caption_title: str = "",
    caption_author: str = "",
    progress_cb: Callable[[str, str, int, dict[str, Any] | None], None] | None = None,
    task_id: str = "",
    webview_status_callback: Callable[..., None] | None = None,
) -> dict[str, Any]:
    """Extract Douyin video / image note content with zero login configuration."""
    _emit_progress(progress_cb, "resolving_url", "正在识别抖音作品…", 15)
    kind_hint, aweme_id = _resolve_target(url)

    parsed: dict[str, Any] | None = _PARSE_CACHE.get(aweme_id)
    throttled_any = False
    last_error: StructuredClipError | None = None

    if parsed is None:
        if _cooldown_remaining() <= 0:
            parsed, throttled_any, last_error = _tier0_attempt(aweme_id, kind_hint, progress_cb)
            if parsed is not None:
                _PARSE_CACHE.set(aweme_id, parsed)
        else:
            throttled_any = True

        if parsed is None and throttled_any:
            # Tier 1: delegate to native hidden WKWebView via SSE bridge.
            _emit_progress(
                progress_cb,
                "fetching_metadata",
                "正在通过本地窗口完成访问验证…",
                35,
            )
            parsed, bridge_res = _tier1_via_webview(
                aweme_id,
                kind_hint,
                task_id=task_id,
                status_callback=webview_status_callback,
            )
            if parsed is not None:
                _PARSE_CACHE.set(aweme_id, parsed)
            else:
                # No Mac App online (8s ack probe elapsed): back off then retry Tier 0a once.
                from backend.clip_extractors import webview_bridge

                backoff = webview_bridge.get_no_client_backoff_sec()
                if backoff > 0:
                    time.sleep(backoff)
                _clear_cooldown()
                parsed, throttled_retry, retry_error = _tier0_attempt(aweme_id, kind_hint, progress_cb)
                if parsed is not None:
                    _PARSE_CACHE.set(aweme_id, parsed)
                elif throttled_retry:
                    _trigger_cooldown()
                    raise StructuredClipError(
                        ClipErrorCode.THROTTLED,
                        detail=f"douyin throttled again after no-client retry (request_id={bridge_res.get('request_id')})",
                    )
                elif retry_error is not None:
                    raise retry_error
                else:
                    raise StructuredClipError(
                        ClipErrorCode.THROTTLED,
                        detail="douyin no content after no-client retry",
                    )
        elif parsed is None:
            if last_error is not None:
                raise last_error
            raise StructuredClipError(
                ClipErrorCode.THROTTLED,
                detail="douyin extraction failed without explicit error",
            )

    if parsed is None:  # pragma: no cover - defensive
        raise StructuredClipError(ClipErrorCode.EXTRACT_FAILED, detail="douyin parsed payload is None")

    preview_title = _derive_title(parsed, caption_title)
    preview_cover = str(parsed.get("cover_url") or "")
    _emit_progress(
        progress_cb,
        "fetching_metadata",
        f"已识别：{preview_title[:40]}",
        45,
        {"title": preview_title, "cover_url": preview_cover},
    )
    result = _build_clip_result(
        parsed,
        aweme_id=aweme_id,
        note=note,
        cfg=cfg,
        caption_title=caption_title,
        caption_author=caption_author,
        progress_cb=progress_cb,
    )
    return result.to_dict()
