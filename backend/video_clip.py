"""Backwards-compatible facade over backend.video_clipper."""

from __future__ import annotations

import subprocess  # noqa: F401 - kept for monkeypatch(video_clip.subprocess, "run", ...)

import httpx  # noqa: F401

from backend import asr  # noqa: F401
from backend.video_clipper import (  # noqa: F401
    SUBTITLE_LANGS,
    ClipError,
    _diagnose_ytdlp_error,
    _expand_short_url,
    _extract_douyin_via_playwright,
    _extract_web_article,
    _extract_xiaohongshu,
    clip_url,
    detect_platform,
    extract_share_payload,
    is_yt_dlp_ready,
    parse_json3,
    parse_srt,
    parse_subtitle_file,
    parse_vtt,
    parse_web_article_html,
    parse_xiaohongshu_html,
)
