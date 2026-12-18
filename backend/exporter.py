"""Obsidian Vault, Cloud Drive sync, and NotebookLM single-file Markdown exporter."""

from __future__ import annotations

import os
import re
import shutil
import uuid
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any

from backend import storage
from backend.config import EchoBeanConfig, load_config, resolve_gdrive_writable_dirs, resolve_path

MAX_OBSIDIAN_BYTES = 95 * 1024  # Enforce < 100KB rule for Obsidian Markdown files


def safe_slug(text: str, max_len: int = 48) -> str:
    """Sanitize title into a filesystem-safe slug keeping CJK & alphanumerics."""
    cleaned = re.sub(r'[\\/:*?"<>|\s]+', "_", (text or "").strip())
    cleaned = re.sub(r"_+", "_", cleaned).strip("._-")
    if not cleaned:
        return "untitled"
    return cleaned[:max_len].rstrip("._-") or "untitled"


def clip_relpath(task: dict[str, Any]) -> str:
    date_str = task.get("date_str") or storage.parse_date_str(task.get("created_at"))
    slug = safe_slug(task.get("title") or "")
    if slug == "untitled":
        slug = safe_slug(task.get("id") or "clip")
    return f"Clips/{date_str}_{slug}.md"


def _yaml_escape(value: str) -> str:
    escaped = (value or "").replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")
    return f'"{escaped}"'


def _enforce_size_limit(text: str, max_bytes: int = MAX_OBSIDIAN_BYTES) -> str:
    encoded = text.encode("utf-8")
    if len(encoded) <= max_bytes:
        return text
    notice = "\n\n> *[内容过长已截断以保持 Obsidian 单文件 < 100KB，完整内容见 NotebookLM 导出或本地数据库]*\n"
    budget = max_bytes - len(notice.encode("utf-8"))
    truncated = encoded[: max(budget, 0)].decode("utf-8", errors="ignore")
    return truncated.rstrip() + notice


def _write_text_atomic(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.parent / f".{path.name}.{os.getpid()}.{uuid.uuid4().hex[:8]}.tmp"
    try:
        with tmp.open("w", encoding="utf-8") as fh:
            fh.write(content)
            fh.flush()
        os.replace(tmp, path)
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def _mirror_to_sync_dirs(src_path: Path, rel_subpath: str, cfg: EchoBeanConfig) -> list[str]:
    mirrored: list[str] = []
    for raw_dir in cfg.sync_dirs:
        if not raw_dir.strip():
            continue
        base = resolve_path(raw_dir)
        # Resolve read-only GoogleDrive-* root to its writable Drive subfolder if needed
        if base.name.startswith("GoogleDrive-") and not os.access(base, os.W_OK):
            writable = resolve_gdrive_writable_dirs(base)
            if not writable:
                continue
            base = writable[0]
        try:
            dest = base / "EchoBean" / rel_subpath
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src_path, dest)
            mirrored.append(str(dest))
        except OSError:
            # Never crash export if a cloud mount is temporarily offline
            continue
    return mirrored


def build_transcript_markdown(date_str: str, tasks: list[dict[str, Any]]) -> str:
    """Build chronological Markdown of audio transcripts, clips, and highlights for /api/daily."""
    lines: list[str] = []
    audio_tasks = [t for t in tasks if t["kind"] == "audio"]
    clip_tasks = [t for t in tasks if t["kind"] == "clip"]
    highlight_tasks = [t for t in tasks if t["is_highlight"] or t["kind"] == "highlight"]

    lines.append("## 语音转写记录")
    if audio_tasks:
        for t in audio_tasks:
            hhmm = storage.format_hhmm(t.get("created_at")) if t.get("created_at") else "--:--"
            hl_mark = " ⭐高光" if t.get("is_highlight") else ""
            lines.append(f"### {hhmm}{hl_mark} ({t.get('duration_sec', 0)}s)")
            if t.get("highlight_note"):
                lines.append(f"> 备注：{t['highlight_note']}")
            lines.append((t.get("transcript") or "（处理中或无内容）").strip())
            lines.append("")
    else:
        lines.append("_暂无语音记录_")
        lines.append("")

    if highlight_tasks:
        lines.append("## 灵感与高光标记")
        for h in highlight_tasks:
            hhmm = storage.format_hhmm(h.get("created_at")) if h.get("created_at") else "--:--"
            note = (h.get("highlight_note") or h.get("transcript") or "").strip()
            lines.append(f"- `{hhmm}` {note}")
        lines.append("")

    if clip_tasks:
        lines.append("## 视频剪藏")
        for c in clip_tasks:
            rel = clip_relpath(c).removesuffix(".md")
            title = c.get("title") or "未命名视频"
            url = c.get("source_url") or ""
            platform = c.get("platform") or "web"
            lines.append(f"- [[{rel}|{title}]] ({platform}) {url}")
        lines.append("")

    return "\n".join(lines).strip() + "\n"


def export_clip_note(task: dict[str, Any], cfg: EchoBeanConfig | None = None) -> list[str]:
    """Write individual video clip note to Clips/YYYY-MM-DD_<safe_slug>.md and mirror to sync_dirs."""
    cfg = cfg or load_config()
    if not cfg.obsidian_enabled:
        return []
    vault_dir = resolve_path(cfg.obsidian_vault_dir)
    rel = clip_relpath(task)
    dest = vault_dir / rel

    date_str = task.get("date_str") or storage.parse_date_str(task.get("created_at"))
    platform = (task.get("platform") or "web").lower()
    title = task.get("title") or "未命名视频剪藏"
    author = task.get("author") or ""
    source_url = task.get("source_url") or ""
    note = task.get("highlight_note") or ""
    transcript = (task.get("transcript") or "").strip()
    meta = task.get("metadata") or {}
    cover_url = str(meta.get("cover_url") or "").strip()
    publish_date = str(meta.get("publish_date") or "").strip()
    insights = meta.get("insights") if isinstance(meta.get("insights"), dict) else None

    frontmatter = [
        "---",
        f"date: {date_str}",
        f"title: {_yaml_escape(title)}",
        f"source_url: {_yaml_escape(source_url)}",
        f"author: {_yaml_escape(author)}",
        f"platform: {_yaml_escape(platform)}",
    ]
    if cover_url:
        frontmatter.append(f"cover_url: {_yaml_escape(cover_url)}")
    if publish_date:
        frontmatter.append(f"publish_date: {_yaml_escape(publish_date)}")
    frontmatter.extend(
        [
            f"tags: [echobean, clip, {safe_slug(platform, 20)}]",
            "---",
        ]
    )

    body = [
        *frontmatter,
        "",
        f"# {title}",
        "",
        f"- **原始链接**：{source_url}",
        f"- **作者 / 来源**：{author or '未知'} ({platform})",
        f"- **剪藏时间**：{storage._normalize_local_iso(task.get('created_at')) if task.get('created_at') else ''}",
    ]
    if publish_date:
        body.append(f"- **发布日期**：{publish_date}")
    if cover_url:
        body.append(f"- **封面图**：{cover_url}")
    if note:
        body.append(f"- **个人备注**：{note}")

    if insights:
        one_liner = str(insights.get("one_liner") or "").strip()
        key_points = [str(p).strip() for p in (insights.get("key_points") or []) if str(p).strip()]
        golden_quotes = [str(q).strip() for q in (insights.get("golden_quotes") or []) if str(q).strip()]
        action_items = [str(a).strip() for a in (insights.get("action_items") or []) if str(a).strip()]
        if one_liner or key_points or golden_quotes or action_items:
            body.extend(["", "## AI 提炼要点", ""])
            if one_liner:
                body.append(f"> **一句话总结**：{one_liner}")
                body.append("")
            if key_points:
                body.append("### 核心要点")
                for pt in key_points:
                    body.append(f"- {pt}")
                body.append("")
            if golden_quotes:
                body.append("### 金句摘录")
                for quote_line in golden_quotes:
                    body.append(f"> {quote_line}")
                body.append("")
            if action_items:
                body.append("### 行动建议")
                for act in action_items:
                    body.append(f"- [ ] {act}")
                body.append("")

    body.extend(["", "## 字幕 / 转写正文", "", transcript or "_暂无内容_", ""])

    content = _enforce_size_limit("\n".join(body))
    _write_text_atomic(dest, content)

    written = [str(dest)]
    written.extend(_mirror_to_sync_dirs(dest, rel, cfg))
    return written


def export_daily_obsidian(
    date_str: str,
    tasks: list[dict[str, Any]],
    stats: dict[str, Any],
    summary_markdown: str,
    cfg: EchoBeanConfig | None = None,
) -> tuple[str, list[str]]:
    """Write Daily/YYYY-MM-DD.md in Obsidian Vault (plus clip notes) and mirror to sync_dirs."""
    cfg = cfg or load_config()
    if not cfg.obsidian_enabled:
        return "", []
    date_str = storage.parse_date_str(date_str)
    vault_dir = resolve_path(cfg.obsidian_vault_dir)
    rel = f"Daily/{date_str}.md"
    dest = vault_dir / rel

    written_paths: list[str] = []
    # Ensure every clip note exists so [[Clips/...]] wikilinks stay valid
    for t in tasks:
        if t["kind"] == "clip" and t["status"] == "done":
            written_paths.extend(export_clip_note(t, cfg=cfg))

    transcript_md = build_transcript_markdown(date_str, tasks)
    parts = [
        "---",
        f"date: {date_str}",
        "tags: [echobean, daily]",
        f"speech_sec: {stats.get('speech_sec', 0.0)}",
        f"saved_silence_sec: {stats.get('saved_silence_sec', 0.0)}",
        f"clips_count: {stats.get('clips_count', 0)}",
        f"highlights_count: {stats.get('highlights_count', 0)}",
        "---",
        "",
        f"# Echooooo 日报 · {date_str}",
        "",
        summary_markdown.strip() if summary_markdown.strip() else "_尚未生成 AI 总结_",
        "",
        "---",
        "",
        transcript_md.strip(),
        "",
    ]
    content = _enforce_size_limit("\n".join(parts))
    _write_text_atomic(dest, content)

    written_paths.insert(0, str(dest))
    written_paths.extend(_mirror_to_sync_dirs(dest, rel, cfg))

    # Also write compact Sources/YYYY-MM-DD_Sources.md with wikilinks & frontmatter for Obsidian
    src_rel = f"Sources/{date_str}_Sources.md"
    src_dest = vault_dir / src_rel
    source_body = "\n".join(
        [
            "---",
            f"date: {date_str}",
            "tags: [echobean, source]",
            f"daily_note: \"[[Daily/{date_str}]]\"",
            "---",
            "",
            f"# Echooooo 原始信源索引 · {date_str}",
            "",
            f"- 所属日报：[[Daily/{date_str}|{date_str} 日报]]",
            "",
            _format_notebooklm_day_section(date_str, tasks, stats, summary_markdown=None).strip(),
            "",
        ]
    )
    _write_text_atomic(src_dest, _enforce_size_limit(source_body))
    written_paths.append(str(src_dest))
    written_paths.extend(_mirror_to_sync_dirs(src_dest, src_rel, cfg))

    # Deduplicate preserving order
    deduped = list(dict.fromkeys(written_paths))
    return str(dest), deduped


def _format_notebooklm_day_section(
    date_str: str,
    tasks: list[dict[str, Any]],
    stats: dict[str, Any],
    summary_markdown: str | None,
) -> str:
    speech_sec = int(round(float(stats.get("speech_sec", 0) or 0)))
    lines: list[str] = [
        f"# Echooooo 知识源 · {date_str}",
        "",
        f"- 录音：{stats.get('audio_chunks', 0)} 段（共 {speech_sec} 秒） | "
        f"收藏：{stats.get('clips_count', 0)} 条 | 重点：{stats.get('highlights_count', 0)} 条",
        "",
    ]
    if summary_markdown and summary_markdown.strip():
        lines.extend([summary_markdown.strip(), ""])

    audio_tasks = [t for t in tasks if t["kind"] == "audio" and t.get("transcript")]
    if audio_tasks:
        lines.append("### 原始语音转写")
        for t in audio_tasks:
            hhmm = storage.format_hhmm(t.get("created_at")) if t.get("created_at") else "--:--"
            hl = " [高光]" if t.get("is_highlight") else ""
            lines.append(f"- **[{hhmm}{hl}]** {t['transcript'].strip()}")
        lines.append("")

    clip_tasks = [t for t in tasks if t["kind"] == "clip" and (t.get("transcript") or t.get("source_url"))]
    if clip_tasks:
        lines.append("### 视频剪藏全文")
        for c in clip_tasks:
            lines.append(f"#### {c.get('title', '未命名视频')}")
            lines.append(f"- 来源：{c.get('platform', 'web')} | 作者：{c.get('author') or '未知'} | 链接：{c.get('source_url', '')}")
            if c.get("highlight_note"):
                lines.append(f"- 备注：{c['highlight_note']}")
            if c.get("transcript"):
                lines.append("")
                lines.append(c["transcript"].strip())
            lines.append("")

    highlights = [t for t in tasks if t["is_highlight"] or t["kind"] == "highlight"]
    if highlights:
        lines.append("### 高光与灵感记录")
        for h in highlights:
            hhmm = storage.format_hhmm(h.get("created_at")) if h.get("created_at") else "--:--"
            note = (h.get("highlight_note") or h.get("transcript") or "").strip()
            if note:
                lines.append(f"- [{hhmm}] {note}")
        lines.append("")

    return "\n".join(lines).strip() + "\n"


def export_notebooklm(
    date_str: str,
    days: int = 7,
    cfg: EchoBeanConfig | None = None,
) -> tuple[str, list[str]]:
    """Export clean single-file daily and weekly Markdown sources for NotebookLM."""
    cfg = cfg or load_config()
    date_str = storage.parse_date_str(date_str)
    nlm_dir = resolve_path(cfg.notebooklm_dir)
    nlm_dir.mkdir(parents=True, exist_ok=True)

    written: list[str] = []

    # 1. Daily file: EchoBean_YYYY-MM-DD.md
    tasks = storage.list_tasks(date_str=date_str, limit=5000)
    stats = storage.get_daily_stats(date_str, tasks=tasks)
    summary_rec = storage.get_daily_summary(date_str)
    summary_md = summary_rec["summary_markdown"] if summary_rec else ""

    daily_name = f"EchoBean_{date_str}.md"
    daily_path = nlm_dir / daily_name
    daily_content = _format_notebooklm_day_section(date_str, tasks, stats, summary_md)
    _write_text_atomic(daily_path, daily_content)
    written.append(str(daily_path))
    written.extend(_mirror_to_sync_dirs(daily_path, f"NotebookLM_Sources/{daily_name}", cfg))

    # 2. Weekly aggregated file: EchoBean_Week_YYYY-Www.md
    end_dt = datetime.strptime(date_str, "%Y-%m-%d").date()
    iso_year, iso_week, _ = end_dt.isocalendar()
    week_name = f"EchoBean_Week_{iso_year}-W{iso_week:02d}.md"
    week_path = nlm_dir / week_name

    span = max(1, min(int(days), 31))
    day_sections: list[str] = [
        f"# EchoBean 周期知识汇总 ({iso_year}-W{iso_week:02d})",
        "",
        f"> 覆盖日期：{(end_dt - timedelta(days=span - 1)).isoformat()} 至 {end_dt.isoformat()}",
        "",
    ]
    for offset in range(span - 1, -1, -1):
        d_str = (end_dt - timedelta(days=offset)).isoformat()
        d_tasks = storage.list_tasks(date_str=d_str, limit=5000)
        d_summary_rec = storage.get_daily_summary(d_str)
        if not d_tasks and not d_summary_rec:
            continue
        d_stats = storage.get_daily_stats(d_str, tasks=d_tasks)
        d_summary = d_summary_rec["summary_markdown"] if d_summary_rec else ""
        day_sections.append(_format_notebooklm_day_section(d_str, d_tasks, d_stats, d_summary))
        day_sections.append("---")
        day_sections.append("")

    if len(day_sections) <= 4:
        day_sections.append("_该周期内暂无语音或剪藏记录。_\n")

    _write_text_atomic(week_path, "\n".join(day_sections).strip() + "\n")
    written.append(str(week_path))
    written.extend(_mirror_to_sync_dirs(week_path, f"NotebookLM_Sources/{week_name}", cfg))

    return str(nlm_dir), list(dict.fromkeys(written))
