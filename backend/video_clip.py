"""Dual-track video clip engine: zero-media subtitle extraction with audio-only ASR fallback."""

from __future__ import annotations

import html
import json
import re
import subprocess
import tempfile
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

from backend import asr
from backend.config import EchoBeanConfig, load_config

SUBTITLE_LANGS = "zh-Hans,zh,zh-CN,en"
_TIMESTAMP_RE = re.compile(r"\d{2}:\d{2}(?::\d{2})?[.,]\d{3}\s*-->\s*\d{2}:\d{2}(?::\d{2})?[.,]\d{3}")
_TAG_RE = re.compile(r"<[^>]+>")


class ClipError(RuntimeError):
    """Actionable error raised when clipping a URL fails."""


def is_yt_dlp_ready() -> bool:
    return asr.find_binary("yt-dlp", ("/opt/homebrew/bin/yt-dlp",)) is not None


def detect_platform(url: str, source_app: str = "") -> str:
    if source_app and source_app.strip().lower() not in ("", "unknown", "web", "safari", "shortcuts"):
        return source_app.strip().lower()
    host = (urlparse(url).hostname or "").lower()
    if "youtube.com" in host or "youtu.be" in host:
        return "youtube"
    if "bilibili.com" in host or "b23.tv" in host:
        return "bilibili"
    if "douyin.com" in host or "iesdouyin.com" in host:
        return "douyin"
    if "xiaohongshu.com" in host or "xhslink.com" in host:
        return "xiaohongshu"
    return "web"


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
            # Handle YouTube rolling auto-captions where next cue extends previous line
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


def _diagnose_ytdlp_error(stderr: str, url: str) -> str:
    low = stderr.lower()
    if any(k in low for k in ("sign in", "cookies", "login", "logged-in", "authentication")):
        return f"该链接需要登录态或 Cookies 才能访问 ({url})。请先确认平台公开访问权限或配置浏览器 Cookies。"
    if "http error 403" in low or "403 forbidden" in low:
        return f"平台拒绝访问 (HTTP 403 Forbidden): {url}，可能需要有效会话或受地区限制。"
    if "http error 404" in low or "video unavailable" in low or "not available" in low:
        return f"视频不存在或已下架: {url}"
    if "unsupported url" in low:
        return f"yt-dlp 暂不支持该链接格式: {url}"
    if any(k in low for k in ("timed out", "connection", "name resolution", "network")):
        return f"网络连接超时或无法访问目标站点: {url}"
    tail = stderr.strip().splitlines()[-1] if stderr.strip() else "unknown error"
    return f"视频解析失败: {tail}"


def _extract_meta(info: dict[str, Any], url: str, source_app: str) -> dict[str, Any]:
    title = str(info.get("title") or info.get("fulltitle") or "未命名视频剪藏").strip()
    author = str(
        info.get("uploader")
        or info.get("channel")
        or info.get("creator")
        or info.get("uploader_id")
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


def clip_url(
    url: str,
    *,
    source_app: str = "",
    note: str = "",
    cfg: EchoBeanConfig | None = None,
) -> dict[str, Any]:
    """Run dual-track video clip: Track 1 subtitles, Track 2 low-bitrate audio + local ASR."""
    cleaned_url = (url or "").strip()
    parsed_url = urlparse(cleaned_url)
    if parsed_url.scheme not in ("http", "https", "file"):
        raise ClipError(f"无效的视频链接格式: {url!r}")

    yt_dlp = asr.find_binary("yt-dlp", ("/opt/homebrew/bin/yt-dlp",))
    if not yt_dlp:
        raise ClipError("yt-dlp 未安装，请执行 `brew install yt-dlp`。")

    cfg = cfg or load_config()
    meta: dict[str, Any] = {
        "title": "未命名视频剪藏",
        "author": "",
        "source_url": cleaned_url,
        "duration_sec": 0.0,
        "platform": detect_platform(cleaned_url, source_app=source_app),
    }

    with tempfile.TemporaryDirectory(prefix="echobean_clip_") as tmpdir_str:
        tmpdir = Path(tmpdir_str)

        # Track 1: Zero-media subtitle fetch
        track1_cmd = [
            yt_dlp,
            "--dump-single-json",
            "--write-subs",
            "--write-auto-subs",
            "--sub-langs",
            SUBTITLE_LANGS,
            "--skip-download",
            "--no-warnings",
            "-o",
            str(tmpdir / "%(id)s.%(ext)s"),
            cleaned_url,
        ]
        try:
            proc1 = subprocess.run(
                track1_cmd,
                capture_output=True,
                text=True,
                timeout=90,
                check=False,
            )
        except subprocess.TimeoutExpired as exc:
            raise ClipError(f"Track 1 获取视频元数据超时: {cleaned_url}") from exc

        if proc1.returncode == 0 and proc1.stdout:
            info = _parse_json_output(proc1.stdout)
            if info:
                meta = _extract_meta(info, cleaned_url, source_app)

        best_sub = _pick_best_subtitle_file(tmpdir)
        if best_sub is not None:
            transcript = parse_subtitle_file(best_sub)
            if transcript:
                return {
                    **meta,
                    "transcript": transcript,
                    "track": "subtitles",
                    "subtitle_file": best_sub.name,
                    "note": note,
                }

        # Track 2: Audio-only low-bitrate fallback + local ¥0 ASR
        track2_cmd = [
            yt_dlp,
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
            cleaned_url,
        ]
        try:
            proc2 = subprocess.run(
                track2_cmd,
                capture_output=True,
                text=True,
                timeout=240,
                check=False,
            )
        except subprocess.TimeoutExpired as exc:
            raise ClipError(f"Track 2 音频下载超时: {cleaned_url}") from exc

        if proc2.returncode != 0:
            err_msg = _diagnose_ytdlp_error(proc2.stderr or proc1.stderr or proc2.stdout, cleaned_url)
            raise ClipError(err_msg)

        for info_file in tmpdir.glob("*.info.json"):
            try:
                info = json.loads(info_file.read_text(encoding="utf-8"))
                if isinstance(info, dict):
                    meta = _extract_meta(info, cleaned_url, source_app)
                break
            except (OSError, json.JSONDecodeError):
                pass

        audio_candidates = [
            p for p in tmpdir.iterdir()
            if p.is_file() and p.suffix.lower() in (".m4a", ".mp3", ".wav", ".aac", ".opus", ".ogg", ".webm")
        ]
        if not audio_candidates:
            raise ClipError(f"未找到下载的音频文件，无法执行本地转写: {cleaned_url}")

        asr_res = asr.transcribe_audio(
            audio_candidates[0],
            cfg=cfg,
            duration_sec=float(meta.get("duration_sec") or 0.0),
        )
        transcript = asr_res.get("text", "").strip()
        if not meta.get("duration_sec") and asr_res.get("duration_sec"):
            meta["duration_sec"] = asr_res["duration_sec"]

        return {
            **meta,
            "transcript": transcript,
            "track": "audio-asr",
            "asr_engine": asr_res.get("engine"),
            "asr_model": asr_res.get("model"),
            "note": note,
        }
