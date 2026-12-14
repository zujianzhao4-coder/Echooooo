"""4-level video & web clip engine:
1. Share-text URL & metadata parser + short-link redirect & platform detection.
2. yt-dlp subtitles (zero-media) + low-bitrate audio -> local ASR fallback.
3. Dedicated Douyin & Xiaohongshu extractors (HTTP + Playwright system Chrome).
4. Generic web article fallback (clean HTML title/author/paragraphs).
"""

from __future__ import annotations

import html
import json
import os
import re
import subprocess
import tempfile
from html.parser import HTMLParser
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, unquote, urlparse

import httpx

from backend import asr
from backend.config import EchoBeanConfig, get_data_dir, load_config

SUBTITLE_LANGS = "zh-Hans,zh,zh-CN,en"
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


def is_yt_dlp_ready() -> bool:
    return asr.find_binary("yt-dlp", ("/opt/homebrew/bin/yt-dlp",)) is not None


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
    if "youtube.com" in host or "youtu.be" in host:
        return "youtube"
    if "bilibili.com" in host or "b23.tv" in host:
        return "bilibili"
    if "douyin.com" in host or "iesdouyin.com" in host:
        return "douyin"
    if "xiaohongshu.com" in host or "xhslink.com" in host:
        return "xiaohongshu"
    cleaned_source = (source_app or "").strip().lower()
    if cleaned_source and cleaned_source not in _CLIENT_APP_NAMES:
        return cleaned_source
    return "web"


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

    lang_priority = (".zh-hans.", ".zh-cn.", ".zh.", ".zh-tw.", ".en.")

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
    return {
        "title": title,
        "author": author,
        "source_url": webpage_url,
        "duration_sec": round(duration, 2),
        "platform": platform,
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
    """Level 1: Expand known mobile short URLs (v.douyin.com, xhslink.com, b23.tv) via redirects."""
    host = (urlparse(url).hostname or "").lower()
    if not any(host == h or host.endswith(f".{h}") for h in _SHORT_LINK_HOSTS):
        return url
    try:
        with httpx.Client(follow_redirects=True, timeout=10.0, headers=_DEFAULT_HEADERS) as client:
            with client.stream("GET", url) as resp:
                final_url = str(resp.url).strip()
                return final_url or url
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


def _run_ytdlp_extraction(
    target_url: str,
    *,
    yt_dlp: str,
    source_app: str,
    note: str,
    cfg: EchoBeanConfig,
    caption_title: str,
    caption_author: str,
) -> tuple[dict[str, Any] | None, str]:
    """Level 2: Try yt-dlp subtitles first, then bestaudio -> local ASR."""
    cookies_file = _resolve_cookies_file()
    cookie_args = ["--cookies", str(cookies_file)] if cookies_file is not None else []
    meta: dict[str, Any] = {
        "title": caption_title or "未命名视频剪藏",
        "author": caption_author,
        "source_url": target_url,
        "duration_sec": 0.0,
        "platform": detect_platform(target_url, source_app=source_app),
    }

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
) -> bool:
    headers = {
        "User-Agent": _CHROME_UA,
        "Referer": referer,
        "Accept": "*/*",
    }
    for stream_url in stream_urls:
        try:
            with httpx.Client(follow_redirects=True, timeout=60.0, headers=headers) as client:
                with client.stream("GET", stream_url) as resp:
                    if resp.status_code >= 400:
                        continue
                    ctype = (resp.headers.get("content-type") or "").lower()
                    if ctype.startswith("text/html"):
                        continue
                    with dest_path.open("wb") as fh:
                        for chunk in resp.iter_bytes(chunk_size=65536):
                            if chunk:
                                fh.write(chunk)
            if dest_path.is_file() and dest_path.stat().st_size > 1024:
                return True
        except Exception:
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

    images = aw.get("images") or aw.get("image_infos") or []
    image_count = len(images) if isinstance(images, list) else 0
    return {
        "desc": desc,
        "author": author,
        "duration_sec": duration_sec,
        "stream_urls": list(dict.fromkeys(stream_urls)),
        "image_count": image_count,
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

    # Step 1: Fast HTTP fetch first
    try:
        with httpx.Client(follow_redirects=True, timeout=15.0, headers=_DEFAULT_HEADERS) as client:
            resp = client.get(target_url)
            final_page_url = str(resp.url) or target_url
            parsed_note = parse_xiaohongshu_html(resp.text, final_url=final_page_url)
    except ClipError as exc:
        last_error = exc
        # If server explicitly returned /404 or error_code=300031, no need to spin up Chrome
        if "300031" in final_page_url or "/404" in urlparse(final_page_url).path:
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
    body = "\n\n".join(deduped).strip()
    if not body:
        body = (metas.get("og:description") or metas.get("description") or "").strip()

    return {
        "title": title,
        "author": author,
        "body": body,
        "source_url": url,
    }


def _extract_web_article(
    target_url: str,
    *,
    note: str,
    caption_title: str,
    caption_author: str,
) -> dict[str, Any]:
    """Level 4: Generic web article fallback via httpx + HTML article extraction."""
    try:
        with httpx.Client(follow_redirects=True, timeout=15.0, headers=_DEFAULT_HEADERS) as client:
            resp = client.get(target_url)
            resp.raise_for_status()
            final_url = str(resp.url) or target_url
            html_text = resp.text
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
) -> dict[str, Any]:
    """Run 4-level clip extraction pipeline on a URL or raw share copy."""
    payload = extract_share_payload(url)
    cleaned_url = payload["url"] or (url or "").strip()
    eff_caption_title = caption_title or payload["caption_title"]
    eff_caption_author = caption_author or payload["caption_author"]
    if note:
        cleaned_note = clean_share_caption(note)
        if cleaned_note:
            note = cleaned_note

    parsed_url = urlparse(cleaned_url)
    if parsed_url.scheme not in ("http", "https", "file"):
        raise ClipError(f"无效的视频链接格式: {url!r}")

    cfg = cfg or load_config()

    # Level 1: Expand short URLs + detect platform
    expanded_url = _expand_short_url(cleaned_url) if parsed_url.scheme in ("http", "https") else cleaned_url
    platform = detect_platform(expanded_url, source_app=source_app)
    if platform == "web":
        platform = detect_platform(cleaned_url, source_app=source_app)

    # Level 2: yt-dlp subtitles (zero-media) + low-bitrate audio -> ASR
    yt_dlp = asr.find_binary("yt-dlp", ("/opt/homebrew/bin/yt-dlp",))
    ytdlp_err = ""
    if yt_dlp is not None:
        ytdlp_target = cleaned_url if "/404" in urlparse(expanded_url).path else expanded_url
        res, ytdlp_err = _run_ytdlp_extraction(
            ytdlp_target,
            yt_dlp=yt_dlp,
            source_app=source_app,
            note=note,
            cfg=cfg,
            caption_title=eff_caption_title,
            caption_author=eff_caption_author,
        )
        if res is not None:
            return res
    elif platform in ("youtube", "bilibili"):
        raise ClipError("yt-dlp 未安装，请执行 `brew install yt-dlp`。")

    # Level 3: Dedicated Douyin & Xiaohongshu extractors
    if platform == "douyin":
        return _extract_douyin_via_playwright(
            expanded_url,
            note=note,
            cfg=cfg,
            caption_title=eff_caption_title,
            caption_author=eff_caption_author,
            ytdlp_err=ytdlp_err,
        )

    if platform == "xiaohongshu":
        return _extract_xiaohongshu(
            expanded_url,
            canonical_url=cleaned_url,
            note=note,
            cfg=cfg,
            caption_title=eff_caption_title,
            caption_author=eff_caption_author,
        )

    # Level 4: Generic Web Article Fallback
    low_err = ytdlp_err.lower()
    if platform == "web" or "unsupported url" in low_err or "no video formats" in low_err:
        if parsed_url.scheme in ("http", "https"):
            return _extract_web_article(
                expanded_url,
                note=note,
                caption_title=eff_caption_title,
                caption_author=eff_caption_author,
            )

    raise ClipError(_diagnose_ytdlp_error(ytdlp_err, cleaned_url))
