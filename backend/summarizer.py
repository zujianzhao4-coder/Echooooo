"""Daily AI summarizer supporting DeepSeek (dsh / openai_compat) and deterministic offline fallback."""

from __future__ import annotations

import os
import re
import subprocess
import time
from dataclasses import replace
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

import httpx

from backend import storage
from backend.asr import find_binary
from backend.config import EchoBeanConfig, get_data_dir, load_config

_TODO_KEYWORDS = (
    "记得",
    "需要",
    "待办",
    "安排",
    "评审",
    "开会",
    "会议",
    "导出",
    "跟进",
    "确认",
    "完成",
    "提交",
    "准备",
    "汇报",
    "周报",
    "todo",
    "action",
)

_TOPIC_KEYWORDS = [
    ("产品评审", ("产品", "评审", "需求", "上线", "迭代")),
    ("知识库", ("知识库", "obsidian", "notebooklm", "笔记", "整理", "周报")),
    ("AI工程", ("ai", "大模型", "deepseek", "whisper", "语音", "转写", "模型")),
    ("会议纪要", ("开会", "会议", "讨论", "同步", "对齐")),
    ("视频剪藏", ("视频", "youtube", "bilibili", "抖音", "小红书", "播客")),
    ("灵感记录", ("灵感", "想法", "高光", "思考", "创意")),
]


_CJK_CHAR_RE = re.compile(r"[\u4e00-\u9fff]")
_NON_ALNUM_CJK_RE = re.compile(r"[\W_]+")
_LEADING_TIME_STAR_RE = re.compile(r"^(?:(?:\d{2}:\d{2}|--:--)\s+)?(?:⭐\s*)?")
_CJK_NOISE_FILLERS = frozenset(
    {"嗯", "嗯嗯", "啊", "啊啊", "哦", "哦哦", "呃", "呃呃", "额", "哈哈", "呵", "呵呵", "咳", "喂", "哎", "唉", "嘛", "呢", "吧"}
)


def _is_trivial_noise_transcript(text: str) -> bool:
    """Return True for empty text, punctuation-only fragments, or tiny ASR noise artifacts."""
    cleaned = (text or "").strip()
    if not cleaned:
        return True
    stripped_alnum = _NON_ALNUM_CJK_RE.sub("", cleaned)
    if not stripped_alnum:
        return True
    if not _CJK_CHAR_RE.search(stripped_alnum):
        return len(stripped_alnum) <= 4
    if len(stripped_alnum) <= 1:
        return True
    return stripped_alnum in _CJK_NOISE_FILLERS


def _format_daily_overview(stats: dict[str, Any]) -> str:
    """Format daily counts into concise plain language without hardware/VAD jargon."""
    audio_chunks = int(stats.get("audio_chunks", 0) or 0)
    speech_sec = float(stats.get("speech_sec", 0) or 0)
    clips_count = int(stats.get("clips_count", 0) or 0)
    highlights_count = int(stats.get("highlights_count", 0) or 0)

    parts: list[str] = []
    if audio_chunks > 0:
        parts.append(f"录音 {audio_chunks} 段（共 {int(round(speech_sec))} 秒）")
    if clips_count > 0:
        parts.append(f"收藏 {clips_count} 条")
    if highlights_count > 0:
        parts.append(f"重点 {highlights_count} 条")
    if not parts:
        return "暂无录音或收藏记录。"
    return "｜".join(parts)


def _extract_time_label(created_at: str) -> str:
    if not created_at or not created_at.strip():
        return "--:--"
    return storage.format_hhmm(created_at)


def _extract_todos(audio_tasks: list[dict[str, Any]], highlights: list[dict[str, Any]]) -> list[str]:
    todos: list[str] = []
    seen: set[str] = set()
    sources = [t.get("transcript", "") for t in audio_tasks] + [
        h.get("highlight_note", "") for h in highlights
    ]
    for raw in sources:
        if not raw:
            continue
        for sent in re.split(r"[。！？!\?\n；;]+", raw):
            s = sent.strip()
            if len(s) < 4:
                continue
            low = s.lower()
            if any(k in low for k in _TODO_KEYWORDS):
                if s not in seen:
                    seen.add(s)
                    todos.append(s)
    return todos[:10]


def _extract_tags(tasks: list[dict[str, Any]]) -> list[str]:
    combined = " ".join(
        f"{t.get('title', '')} {t.get('transcript', '')} {t.get('highlight_note', '')} {t.get('platform', '')}"
        for t in tasks
    ).lower()
    tags = ["#echobean"]
    for label, keywords in _TOPIC_KEYWORDS:
        if any(k in combined for k in keywords):
            tags.append(f"#{label}")
    return tags


def offline_structured_summary(
    date_str: str,
    tasks: list[dict[str, Any]],
    stats: dict[str, Any],
) -> str:
    """Deterministically generate a clean, readable Markdown daily summary."""
    audio_tasks = [t for t in tasks if t["kind"] == "audio"]
    clip_tasks = [t for t in tasks if t["kind"] == "clip"]
    highlight_tasks = [t for t in tasks if t["is_highlight"] or t["kind"] == "highlight"]

    lines: list[str] = [f"## {date_str} Echooooo 每日总结", ""]
    lines.append(_format_daily_overview(stats))
    lines.append("")

    # 1. 核心对话与待办
    lines.append("### 核心对话与待办")
    todos = _extract_todos(audio_tasks, highlight_tasks)
    if todos:
        lines.append("**待办与行动项：**")
        for item in todos:
            lines.append(f"- [ ] {item}")
        lines.append("")
    meaningful_audio = [
        t for t in audio_tasks
        if not _is_trivial_noise_transcript(t.get("transcript") or "")
    ]
    if meaningful_audio:
        lines.append("**对话要点：**")
        for t in meaningful_audio:
            hhmm = _extract_time_label(t.get("created_at", ""))
            text = (t.get("transcript") or "").strip()
            snippet = text if len(text) <= 220 else text[:217] + "..."
            prefix = "⭐ " if t.get("is_highlight") else ""
            lines.append(f"- `{hhmm}` {prefix}{snippet}")
    elif not todos:
        lines.append("- 今日暂无有效语音对话记录。")
    lines.append("")

    # 2. 视频知识卡片
    lines.append("### 视频知识卡片")
    if clip_tasks:
        for c in clip_tasks:
            title = c.get("title") or "未命名视频"
            url = c.get("source_url") or ""
            author = c.get("author") or "未知作者"
            platform = c.get("platform") or "web"
            transcript = (c.get("transcript") or "").strip()
            excerpt = transcript.replace("\n", " ")
            if len(excerpt) > 180:
                excerpt = excerpt[:177] + "..."
            link_md = f"[{title}]({url})" if url else title
            lines.append(f"- **{link_md}**（{platform} · {author}）")
            if excerpt:
                lines.append(f"  - 摘要：{excerpt}")
            if c.get("highlight_note"):
                lines.append(f"  - 备注：{c['highlight_note']}")
    else:
        lines.append("- 今日暂无视频剪藏。")
    lines.append("")

    # 3. 个人灵感与高光打标
    lines.append("### 个人灵感与高光打标")
    highlight_lines: list[str] = []
    for h in highlight_tasks:
        hhmm = _extract_time_label(h.get("created_at", ""))
        note = (h.get("highlight_note") or "").strip()
        raw_transcript = (h.get("transcript") or "").strip()
        transcript = "" if _is_trivial_noise_transcript(raw_transcript) else raw_transcript
        if h.get("kind") == "highlight" and not note and not transcript:
            continue
        content = note if note and note == transcript else (
            f"{note} — {transcript}".strip(" —") if note and transcript else (note or transcript or "高光打标")
        )
        highlight_lines.append(f"- `{hhmm}` {content}")
    if highlight_lines:
        lines.extend(highlight_lines)
    else:
        lines.append("- 今日暂无高光打标。")
    lines.append("")

    # 4. 知识主题标签
    lines.append("### 知识主题标签")
    lines.append(" ".join(_extract_tags(tasks)))
    lines.append("")
    return "\n".join(lines).strip() + "\n"


_CHECKBOX_RE = re.compile(r"^\s*[-*]\s*\[([ xX])\]\s*(.+?)\s*$")
_BULLET_RE = re.compile(r"^\s*(?:[-*]|\d+\.)\s+(.+?)\s*$")
_MD_LINK_RE = re.compile(r"\[([^\]]+)\]\(([^)]+)\)")


def _strip_md_inline(text: str) -> str:
    cleaned = re.sub(r"\*\*([^*]+)\*\*", r"\1", text)
    cleaned = re.sub(r"`([^`]+)`", r"\1", cleaned)
    return cleaned.strip()


def parse_summary_structured(
    summary_markdown: str,
    tasks: list[dict[str, Any]],
    stats: dict[str, Any],
) -> dict[str, Any]:
    """Parse summary_markdown + tasks + stats into the structured summary contract."""
    audio_tasks = [t for t in tasks if t.get("kind") == "audio"]
    clip_tasks = [t for t in tasks if t.get("kind") == "clip"]
    highlight_tasks = [t for t in tasks if t.get("is_highlight") or t.get("kind") == "highlight"]

    preamble_lines: list[str] = []
    sections: dict[str, list[str]] = {}
    current_section: str | None = None

    for raw_line in (summary_markdown or "").splitlines():
        stripped = raw_line.strip()
        if stripped.startswith("### "):
            current_section = stripped[4:].strip()
            sections.setdefault(current_section, [])
            continue
        if current_section is None:
            if stripped and not stripped.startswith("## "):
                preamble_lines.append(stripped)
        else:
            sections[current_section].append(raw_line)

    # 1. Overview
    overview = ""
    for line in preamble_lines:
        clean_line = _strip_md_inline(re.sub(r"^\s*[-*]\s+", "", line))
        if clean_line:
            overview = clean_line
            break
    if not overview or "省电跳过静音" in overview or "VAD" in overview:
        overview = _format_daily_overview(stats)

    # Helper to find matching section lines
    def _section_lines(*keywords: str) -> list[str]:
        matched: list[str] = []
        for heading, lines in sections.items():
            if any(k in heading for k in keywords):
                matched.extend(lines)
        return matched

    # 2. Key points & Todos
    todos: list[dict[str, Any]] = []
    seen_todos: set[str] = set()
    key_points: list[str] = []

    core_lines = _section_lines("核心对话", "待办", "要点")
    for raw_line in summary_markdown.splitlines() if summary_markdown else []:
        cb = _CHECKBOX_RE.match(raw_line)
        if cb:
            todo_text = _strip_md_inline(cb.group(2))
            if todo_text and todo_text not in seen_todos:
                seen_todos.add(todo_text)
                todos.append({"text": todo_text, "done": cb.group(1).lower() == "x"})

    for raw_line in core_lines:
        if _CHECKBOX_RE.match(raw_line):
            continue
        bm = _BULLET_RE.match(raw_line)
        if bm:
            pt = _strip_md_inline(bm.group(1))
            if (
                pt
                and "今日暂无" not in pt
                and "暂无语音" not in pt
                and not pt.endswith((":", "："))
                and not _is_trivial_noise_transcript(_LEADING_TIME_STAR_RE.sub("", pt))
            ):
                key_points.append(pt)

    if not todos:
        for item in _extract_todos(audio_tasks, highlight_tasks):
            if item not in seen_todos:
                seen_todos.add(item)
                todos.append({"text": item, "done": False})

    if not key_points:
        for t in audio_tasks:
            text = (t.get("transcript") or "").strip()
            if _is_trivial_noise_transcript(text):
                continue
            hhmm = _extract_time_label(t.get("created_at", ""))
            snippet = text if len(text) <= 220 else text[:217] + "..."
            key_points.append(f"{hhmm} {snippet}")

    # 3. Video cards
    clip_lines = _section_lines("视频", "剪藏")
    takeaway_by_url: dict[str, str] = {}
    takeaway_by_title: dict[str, str] = {}
    last_url = ""
    last_title = ""
    for raw_line in clip_lines:
        stripped = raw_line.strip()
        if not stripped or "今日暂无" in stripped:
            continue
        link_m = _MD_LINK_RE.search(stripped)
        if link_m and not raw_line.startswith("  "):
            last_title = link_m.group(1).strip()
            last_url = link_m.group(2).strip()
        elif raw_line.startswith("  ") and ("摘要：" in stripped or "总结：" in stripped):
            val = re.sub(r"^[-*]\s*(?:摘要|总结)：\s*", "", stripped).strip()
            if last_url:
                takeaway_by_url[last_url] = val
            if last_title:
                takeaway_by_title[last_title] = val

    video_cards: list[dict[str, str]] = []
    for c in clip_tasks:
        title = c.get("title") or "未命名视频"
        url = c.get("source_url") or ""
        author = c.get("author") or "未知作者"
        platform = c.get("platform") or "web"
        fallback_takeaway = (c.get("highlight_note") or c.get("transcript") or "").strip().replace("\n", " ")
        if len(fallback_takeaway) > 180:
            fallback_takeaway = fallback_takeaway[:177] + "..."
        takeaway = (
            takeaway_by_url.get(url)
            or takeaway_by_title.get(title)
            or fallback_takeaway
        )
        video_cards.append(
            {
                "title": title,
                "author": author,
                "platform": platform,
                "url": url,
                "takeaway": takeaway,
            }
        )

    # 4. Highlights
    highlights: list[dict[str, str]] = []
    for h in highlight_tasks:
        highlights.append(
            {
                "time": _extract_time_label(h.get("created_at", "")),
                "note": (h.get("highlight_note") or "").strip(),
                "transcript": (h.get("transcript") or "").strip(),
            }
        )
    if not highlights:
        for raw_line in _section_lines("高光", "灵感"):
            bm = _BULLET_RE.match(raw_line)
            if bm:
                item = _strip_md_inline(bm.group(1))
                if item and "今日暂无" not in item:
                    m_time = re.match(r"^(\d{2}:\d{2})\s+(.+)$", item)
                    if m_time:
                        highlights.append({"time": m_time.group(1), "note": m_time.group(2).strip(), "transcript": ""})
                    else:
                        highlights.append({"time": "--:--", "note": item, "transcript": ""})

    # 5. Tags
    tag_lines = _section_lines("标签")
    tags = re.findall(r"#[^\s#]+", " ".join(tag_lines)) if tag_lines else []
    if not tags:
        tags = _extract_tags(tasks)
    tags = list(dict.fromkeys(tags))

    return {
        "overview": overview,
        "key_points": key_points,
        "todos": todos,
        "video_cards": video_cards,
        "highlights": highlights,
        "tags": tags,
    }


def _build_llm_prompt(date_str: str, tasks: list[dict[str, Any]], stats: dict[str, Any]) -> str:
    sections: list[str] = [
        f"请为 {date_str} 的 Echooooo 记录生成一份结构化中文每日知识总结（Markdown 格式）。",
        "重要要求：请直接输出最终 Markdown 文本本身，不要尝试写入文件或调用任何工具，也不要附带开场白或解释。",
        f"今日记录：{_format_daily_overview(stats)}",
        "",
        "请严格包含以下 4 个小节标题（使用 ###）：",
        "1. ### 核心对话与待办（提炼关键讨论结论与可执行待办 `- [ ] ...`）",
        "2. ### 视频知识卡片（保留视频标题、作者和原始 URL 链接）",
        "3. ### 个人灵感与高光打标",
        "4. ### 知识主题标签（如 `#标签1 #标签2`）",
        "",
        "原始记录如下：",
    ]
    for t in tasks:
        hhmm = _extract_time_label(t.get("created_at", ""))
        kind = t.get("kind")
        if kind == "audio":
            transcript = (t.get("transcript") or "").strip()
            note = (t.get("highlight_note") or "").strip()
            if _is_trivial_noise_transcript(transcript):
                if note:
                    sections.append(f"- [高光 {hhmm}] {note}")
                continue
            hl = " [高光]" if t.get("is_highlight") else ""
            note_str = f" (备注: {note})" if note else ""
            sections.append(f"- [语音 {hhmm}{hl}{note_str}] {transcript}")
        elif kind == "clip":
            sections.append(
                f"- [视频 {hhmm}] 标题: {t.get('title', '')} | 作者: {t.get('author', '')} | "
                f"链接: {t.get('source_url', '')} | 备注: {t.get('highlight_note', '')}\n"
                f"  内容: {(t.get('transcript') or '')[:1500]}"
            )
        elif kind == "highlight":
            note = (t.get("highlight_note") or t.get("transcript") or "").strip()
            if not note:
                continue
            sections.append(f"- [高光 {hhmm}] {note}")
    return "\n".join(sections)


_DSH_APP_BIN = "/Applications/DeepSeek Harness.app/Contents/Resources/runtime/cli/bin/dsh"


def _find_dsh_binary() -> str | None:
    return find_binary(
        "dsh",
        (
            str(Path.home() / ".local" / "bin" / "dsh"),
            _DSH_APP_BIN,
        ),
    )


def _resolve_openai_api_key(cfg: EchoBeanConfig) -> str:
    return (cfg.llm_api_key or "").strip() or os.environ.get("DEEPSEEK_API_KEY", "").strip()


def _format_error(exc: Exception, max_len: int = 220) -> str:
    msg = str(exc).strip().replace("\n", " ")
    if not msg:
        msg = exc.__class__.__name__
    return msg[:max_len]


def _is_local_llm_url(base_url: str) -> bool:
    host = (urlparse((base_url or "").strip()).hostname or "").lower()
    return host in ("127.0.0.1", "localhost", "::1")


def _same_url_origin(a: str, b: str) -> bool:
    pa = urlparse((a or "").strip())
    pb = urlparse((b or "").strip())
    return (pa.scheme or "").lower() == (pb.scheme or "").lower() and (pa.netloc or "").lower() == (pb.netloc or "").lower()


def _call_openai_compat(prompt: str, cfg: EchoBeanConfig) -> str:
    base_url = (cfg.llm_base_url or "https://api.deepseek.com/v1").rstrip("/")
    api_key = _resolve_openai_api_key(cfg)
    if not api_key:
        if _is_local_llm_url(base_url):
            api_key = "local-llm"
        else:
            raise ValueError("llm_api_key and DEEPSEEK_API_KEY are empty")
    model = (cfg.llm_model or "deepseek-chat").strip()
    url = f"{base_url}/chat/completions"
    payload = {
        "model": model,
        "messages": [
            {
                "role": "system",
                "content": "你是 Echooooo 的个人知识库整理助手，擅长把语音转写和视频剪藏提炼为清晰、准确的中文 Markdown 笔记。",
            },
            {"role": "user", "content": prompt},
        ],
        "temperature": 0.3,
    }
    headers = {
        "Authorization": f"Bearer {api_key}",
        "Content-Type": "application/json",
    }
    resp = httpx.post(url, json=payload, headers=headers, timeout=45.0)
    resp.raise_for_status()
    data = resp.json()
    choices = data.get("choices") or []
    if not choices:
        raise ValueError("Empty choices from OpenAI-compatible API")
    content = choices[0].get("message", {}).get("content", "").strip()
    if not content:
        raise ValueError("Empty content from OpenAI-compatible API")
    return content + "\n"


def _build_dsh_env() -> dict[str, str]:
    env = os.environ.copy()
    env["LANG"] = "en_US.UTF-8"
    env["LC_ALL"] = "en_US.UTF-8"
    extra_bins = ["/opt/homebrew/bin", str(Path.home() / ".local" / "bin")]
    current_parts = [p for p in env.get("PATH", "").split(os.pathsep) if p]
    for b in reversed(extra_bins):
        if b not in current_parts:
            current_parts.insert(0, b)
    env["PATH"] = os.pathsep.join(current_parts)
    return env


def _call_dsh_headless(prompt: str) -> str:
    dsh_bin = _find_dsh_binary()
    if not dsh_bin:
        raise FileNotFoundError("dsh CLI not found")
    proc = subprocess.run(
        [
            dsh_bin,
            "headless",
            "--permission-mode",
            "read-only",
            "--approval-policy",
            "never",
            prompt,
        ],
        stdin=subprocess.DEVNULL,
        cwd=str(get_data_dir()),
        env=_build_dsh_env(),
        capture_output=True,
        text=True,
        timeout=45,
        check=False,
    )
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()[-300:]
        raise RuntimeError(f"dsh headless failed (code {proc.returncode}): {err}")
    out = (proc.stdout or "").strip()
    if not out:
        raise ValueError("dsh headless returned empty output")
    return out + "\n"


def summarize_day(
    date_str: str,
    tasks: list[dict[str, Any]],
    stats: dict[str, Any],
    *,
    cfg: EchoBeanConfig | None = None,
    provider_override: str | None = None,
) -> dict[str, Any]:
    """Generate daily summary via configured LLM or resilient offline structured fallback."""
    cfg = cfg or load_config()
    provider = (provider_override or cfg.llm_provider or "auto").strip().lower()
    prompt = _build_llm_prompt(date_str, tasks, stats)

    if provider == "offline":
        return {
            "used_llm": False,
            "llm_backend": "offline-structured",
            "llm_error": "",
            "summary_markdown": offline_structured_summary(date_str, tasks, stats),
        }

    if provider == "openai_compat":
        try:
            md = _call_openai_compat(prompt, cfg)
            return {
                "used_llm": True,
                "llm_backend": f"openai_compat:{cfg.llm_model}",
                "llm_error": "",
                "summary_markdown": md,
            }
        except Exception as exc:
            return {
                "used_llm": False,
                "llm_backend": "offline-structured",
                "llm_error": f"openai_compat: {_format_error(exc)}",
                "summary_markdown": offline_structured_summary(date_str, tasks, stats),
            }

    if provider == "dsh":
        try:
            md = _call_dsh_headless(prompt)
            return {
                "used_llm": True,
                "llm_backend": "dsh",
                "llm_error": "",
                "summary_markdown": md,
            }
        except Exception as exc:
            return {
                "used_llm": False,
                "llm_backend": "offline-structured",
                "llm_error": f"dsh: {_format_error(exc)}",
                "summary_markdown": offline_structured_summary(date_str, tasks, stats),
            }

    # auto mode: openai_compat (if api_key or local LLM configured) -> detected local LLM -> dsh -> offline-structured
    errors: list[str] = []
    if _resolve_openai_api_key(cfg) or _is_local_llm_url(cfg.llm_base_url):
        try:
            md = _call_openai_compat(prompt, cfg)
            return {
                "used_llm": True,
                "llm_backend": f"openai_compat:{cfg.llm_model}",
                "llm_error": "",
                "summary_markdown": md,
            }
        except Exception as exc:
            errors.append(f"openai_compat: {_format_error(exc)}")
    else:
        try:
            from backend import diagnostics as _diagnostics

            local_cands = _diagnostics.detect_local_llm_candidates()
            for cand in local_cands:
                c_url = str(cand.get("base_url") or "").strip().rstrip("/")
                c_model = str(cand.get("default_model") or "").strip()
                if c_url and c_model:
                    local_cfg = replace(cfg, llm_base_url=c_url, llm_model=c_model, llm_api_key="local-llm")
                    md = _call_openai_compat(prompt, local_cfg)
                    return {
                        "used_llm": True,
                        "llm_backend": f"local_llm:{c_model}",
                        "llm_error": "",
                        "summary_markdown": md,
                    }
        except Exception as exc:
            errors.append(f"local_llm: {_format_error(exc)}")

    if os.environ.get("ECHOBEAN_DISABLE_DSH", "") != "1":
        dsh_bin = _find_dsh_binary()
        if dsh_bin:
            try:
                md = _call_dsh_headless(prompt)
                return {
                    "used_llm": True,
                    "llm_backend": "dsh",
                    "llm_error": "",
                    "summary_markdown": md,
                }
            except Exception as exc:
                errors.append(f"dsh: {_format_error(exc)}")
        elif not errors:
            errors.append("dsh: dsh CLI not found")

    return {
        "used_llm": False,
        "llm_backend": "offline-structured",
        "llm_error": "; ".join(errors),
        "summary_markdown": offline_structured_summary(date_str, tasks, stats),
    }


def test_llm_connection(
    cfg: EchoBeanConfig,
    provider_override: str | None = None,
    *,
    base_url_override: str | None = None,
    model_override: str | None = None,
    api_key_override: str | None = None,
) -> dict[str, Any]:
    """Test configured or overridden LLM connectivity and measure latency."""
    saved_base_url = (cfg.llm_base_url or "https://api.deepseek.com/v1").strip().rstrip("/")
    override_base = (base_url_override or "").strip().rstrip("/")
    target_base_url = override_base or saved_base_url
    explicit_key = (
        api_key_override.strip()
        if (api_key_override is not None and api_key_override.strip() and api_key_override.strip() != "***")
        else ""
    )
    if explicit_key:
        effective_api_key = explicit_key
    elif override_base and not _same_url_origin(override_base, saved_base_url):
        # Never forward a stored API key to a different caller-supplied host
        effective_api_key = ""
    else:
        effective_api_key = cfg.llm_api_key

    effective_cfg = replace(
        cfg,
        llm_base_url=target_base_url,
        llm_model=(model_override or "").strip() or cfg.llm_model,
        llm_api_key=effective_api_key,
    )
    provider = (provider_override or effective_cfg.llm_provider or "auto").strip().lower()
    test_prompt = "请只回复：连接正常"
    t0 = time.monotonic()

    def _latency() -> int:
        return max(0, int((time.monotonic() - t0) * 1000))

    if provider == "offline":
        return {
            "ok": True,
            "llm_backend": "offline-structured",
            "reply": "离线结构化总结模式可用",
            "latency_ms": _latency(),
            "error": "",
        }

    if provider == "openai_compat":
        backend_name = f"openai_compat:{effective_cfg.llm_model}"
        try:
            reply = _call_openai_compat(test_prompt, effective_cfg).strip()
            return {
                "ok": True,
                "llm_backend": backend_name,
                "reply": reply,
                "latency_ms": _latency(),
                "error": "",
            }
        except Exception as exc:
            return {
                "ok": False,
                "llm_backend": backend_name,
                "reply": "",
                "latency_ms": _latency(),
                "error": _format_error(exc, max_len=300),
            }

    if provider == "dsh":
        try:
            reply = _call_dsh_headless(test_prompt).strip()
            return {
                "ok": True,
                "llm_backend": "dsh",
                "reply": reply,
                "latency_ms": _latency(),
                "error": "",
            }
        except Exception as exc:
            return {
                "ok": False,
                "llm_backend": "dsh",
                "reply": "",
                "latency_ms": _latency(),
                "error": _format_error(exc, max_len=300),
            }

    # auto mode
    errors: list[str] = []
    if _resolve_openai_api_key(effective_cfg) or _is_local_llm_url(effective_cfg.llm_base_url):
        backend_name = f"openai_compat:{effective_cfg.llm_model}"
        try:
            reply = _call_openai_compat(test_prompt, effective_cfg).strip()
            return {
                "ok": True,
                "llm_backend": backend_name,
                "reply": reply,
                "latency_ms": _latency(),
                "error": "",
            }
        except Exception as exc:
            errors.append(f"openai_compat: {_format_error(exc)}")

    if os.environ.get("ECHOBEAN_DISABLE_DSH", "") != "1":
        if _find_dsh_binary():
            try:
                reply = _call_dsh_headless(test_prompt).strip()
                return {
                    "ok": True,
                    "llm_backend": "dsh",
                    "reply": reply,
                    "latency_ms": _latency(),
                    "error": "",
                }
            except Exception as exc:
                errors.append(f"dsh: {_format_error(exc)}")
        else:
            errors.append("dsh: dsh CLI not found")

    return {
        "ok": False,
        "llm_backend": "offline-structured",
        "reply": "",
        "latency_ms": _latency(),
        "error": "; ".join(errors) if errors else "未配置 API Key 且 dsh 不可用",
    }
