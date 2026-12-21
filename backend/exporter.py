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


def _effective_transcript(task: dict[str, Any]) -> str:
    """Prefer polished transcript (metadata.polished_transcript) over raw ASR transcript."""
    meta = task.get("metadata") or {}
    polished = str(meta.get("polished_transcript") or "").strip()
    if polished:
        return polished
    return str(task.get("transcript") or "").strip()


def _is_exportable_audio(task: dict[str, Any]) -> bool:
    """Return False for failed audio slices with no usable text so they don't spam notes."""
    if task.get("kind") != "audio":
        return False
    if task.get("status") == "error" and not _effective_transcript(task):
        return False
    return True


def _format_duration_human(seconds: float) -> str:
    total = max(0, int(round(float(seconds or 0.0))))
    hours, rem = divmod(total, 3600)
    mins, secs = divmod(rem, 60)
    if hours > 0:
        return f"{hours}h {mins:02d}m"
    if mins > 0:
        return f"{mins}m {secs:02d}s"
    return f"{secs}s"


def meeting_relpath(
    date_str: str,
    start_hhmm: str,
    title: str,
    *,
    part_index: int = 1,
    disambiguator: str = "",
) -> str:
    hhmm_digits = re.sub(r"[^0-9]", "", start_hhmm or "")[:4] or "0000"
    raw_title = (title or "").strip()
    # Avoid redundant `1419_14_19–18_57` when default title already starts with `HH:MM`
    m_range = re.match(r"^(\d{2}):(\d{2})[–\-~](\d{2}):(\d{2})\s*(.*)$", raw_title)
    m_single = re.match(r"^(\d{2}):(\d{2})\s*(.*)$", raw_title)
    if m_range:
        time_tag = f"{m_range.group(1)}{m_range.group(2)}-{m_range.group(3)}{m_range.group(4)}"
        slug = safe_slug(m_range.group(5) or "会议录音", max_len=40)
    elif m_single:
        time_tag = f"{m_single.group(1)}{m_single.group(2)}"
        slug = safe_slug(m_single.group(3) or "语音记录", max_len=40)
    else:
        time_tag = hhmm_digits
        slug = safe_slug(raw_title, max_len=40)
    if slug == "untitled":
        slug = "meeting"
    extra = f"_{safe_slug(disambiguator, max_len=10)}" if disambiguator else ""
    part_suffix = f"_Part{part_index}" if part_index > 1 else ""
    return f"Meetings/{date_str}_{time_tag}_{slug}{extra}{part_suffix}.md"


def _cleanup_stale_meeting_notes(
    vault_dir: Path,
    date_str: str,
    active_relpaths: set[str],
) -> None:
    """Remove obsolete auto-generated Echooooo meeting notes for `date_str` after rename/split/merge."""
    meetings_dir = vault_dir / "Meetings"
    if not meetings_dir.is_dir():
        return
    for candidate in meetings_dir.glob(f"{date_str}_*.md"):
        if not candidate.is_file() or candidate.name.startswith("."):
            continue
        rel = f"Meetings/{candidate.name}"
        if rel in active_relpaths:
            continue
        try:
            head = candidate.read_text(encoding="utf-8", errors="ignore")[:2048]
        except OSError:
            continue
        # Only touch files explicitly generated by Echooooo with session_id frontmatter
        if head.startswith("---") and "\nsession_id:" in head and "echobean" in head:
            try:
                candidate.unlink(missing_ok=True)
            except OSError:
                pass


def _render_meeting_part_files(
    *,
    date_str: str,
    session_id: str,
    title: str,
    start_hhmm: str,
    end_hhmm: str,
    total_duration_sec: float,
    device_label: str,
    exportable_tasks: list[dict[str, Any]],
    failed_count: int,
    session_rec: dict[str, Any] | None,
    base_rel_no_ext: str,
    max_bytes: int = MAX_OBSIDIAN_BYTES,
) -> list[tuple[str, str]]:
    """Render one or more `<100KB` Markdown files for a meeting without truncating any transcript."""
    topics = [str(x).strip() for x in ((session_rec or {}).get("topics") or []) if str(x).strip()]
    tag_list = ["echobean", "meeting"]
    for tp in topics[:4]:
        st = safe_slug(tp, max_len=20)
        if st and st != "untitled" and st not in tag_list:
            tag_list.append(st)

    time_range = f"{start_hhmm}–{end_hhmm}" if start_hhmm != end_hhmm else start_hhmm
    header_lines: list[str] = [
        f"# {title}",
        "",
        f"- **时间**：{date_str} {time_range}（共 {_format_duration_human(total_duration_sec)}，有效转写 {len(exportable_tasks)} 段"
        + (f"，另有 {failed_count} 段静音/识别失败未展开" if failed_count > 0 else "")
        + "）",
        f"- **来源设备**：{device_label or '未知设备'}",
        f"- **所属日报**：[[Daily/{date_str}|{date_str} 日报]]",
    ]

    summary_text = str((session_rec or {}).get("summary") or "").strip()
    if summary_text:
        header_lines.extend(["", "## 会议纪要", "", summary_text])

    chapters = (session_rec or {}).get("chapters") or []
    if isinstance(chapters, list) and chapters:
        header_lines.extend(["", "## 章节要点", ""])
        for ch in chapters:
            if not isinstance(ch, dict):
                continue
            ch_title = str(ch.get("title") or "").strip()
            ch_st = str(ch.get("start_time") or "").strip()
            ch_et = str(ch.get("end_time") or "").strip()
            ch_span = f"（{ch_st}–{ch_et}）" if ch_st and ch_et and ch_st != ch_et else (f"（{ch_st}）" if ch_st else "")
            if ch_title:
                header_lines.append(f"### {ch_title}{ch_span if ch_span and ch_span not in ch_title else ''}")
            for b in ch.get("bullets") or []:
                cb = str(b or "").strip()
                if cb:
                    header_lines.append(f"- {cb}")
            header_lines.append("")

    todos = (session_rec or {}).get("todos") or []
    todo_states = (session_rec or {}).get("todo_states") or {}
    if isinstance(todos, list) and todos:
        header_lines.extend(["", "## 待办事项", ""])
        for idx, item in enumerate(todos):
            if isinstance(item, dict):
                t_text = str(item.get("text") or item.get("title") or "").strip()
                owner = str(item.get("owner") or "").strip()
                due = str(item.get("due") or "").strip()
                done = bool(todo_states.get(t_text, todo_states.get(f"{idx}:{t_text}", item.get("done", False))))
            else:
                t_text = str(item or "").strip()
                owner = ""
                due = ""
                done = bool(todo_states.get(t_text, todo_states.get(f"{idx}:{t_text}", False)))
            if not t_text:
                continue
            suffix_parts = []
            if owner:
                suffix_parts.append(f"@{owner}")
            if due:
                suffix_parts.append(f"截止 {due}")
            suffix = f"（{' · '.join(suffix_parts)}）" if suffix_parts else ""
            box = "x" if done else " "
            header_lines.append(f"- [{box}] {t_text}{suffix}")

    hl_tasks = [t for t in exportable_tasks if t.get("is_highlight") or str(t.get("highlight_note") or "").strip()]
    if hl_tasks:
        header_lines.extend(["", "## 重点标记", ""])
        for h in hl_tasks:
            hhmm = storage.format_hhmm(h.get("created_at")) if h.get("created_at") else "--:--"
            note = str(h.get("highlight_note") or "").strip()
            snippet = _effective_transcript(h).replace("\n", " ")[:120]
            if note and snippet and note != snippet:
                header_lines.append(f"- `{hhmm}` **{note}** — {snippet}")
            else:
                header_lines.append(f"- `{hhmm}` {note or snippet}")

    # Build chronological transcript blocks
    transcript_blocks: list[str] = []
    for t in exportable_tasks:
        txt = _effective_transcript(t)
        if not txt:
            continue
        hhmm = storage.format_hhmm(t.get("created_at")) if t.get("created_at") else "--:--"
        hl_mark = " ⭐" if t.get("is_highlight") else ""
        note = str(t.get("highlight_note") or "").strip()
        block_lines = [f"### {hhmm}{hl_mark} ({round(float(t.get('duration_sec') or 0.0), 1)}s)"]
        if note:
            block_lines.append(f"> 重点备注：{note}")
        block_lines.append(txt)
        transcript_blocks.append("\n".join(block_lines) + "\n")

    def _frontmatter(part_idx: int, total_parts: int) -> str:
        fm = [
            "---",
            f"date: {date_str}",
            f"session_id: {_yaml_escape(session_id)}",
            f"title: {_yaml_escape(title)}",
            f"start_time: {_yaml_escape(start_hhmm)}",
            f"end_time: {_yaml_escape(end_hhmm)}",
            f"duration_sec: {round(float(total_duration_sec), 1)}",
            f"slices_count: {len(exportable_tasks)}",
            f"failed_slices_count: {failed_count}",
            f"device: {_yaml_escape(device_label or '')}",
            f'daily_note: "[[Daily/{date_str}]]"',
            f"tags: [{', '.join(tag_list)}]",
        ]
        if total_parts > 1:
            fm.append(f"part: {part_idx}")
            fm.append(f"total_parts: {total_parts}")
            if part_idx > 1:
                fm.append(f'parent_meeting: "[[{base_rel_no_ext}]]"')
        fm.append("---")
        return "\n".join(fm)

    # Pack blocks into parts that each stay safely below `max_bytes`
    reserve_footer = 512
    parts_blocks: list[list[str]] = [[]]

    part1_prefix = _frontmatter(1, 2) + "\n\n" + "\n".join(header_lines).strip() + "\n\n## 完整转写\n\n"
    partn_prefix_est = _frontmatter(2, 9) + f"\n\n# {title}（第 2 部分）\n\n- **返回主纪要**：[[{base_rel_no_ext}|{title}]] | [[Daily/{date_str}|{date_str} 日报]]\n\n## 完整转写（续）\n\n"

    cur_budget = max(4096, max_bytes - len(part1_prefix.encode("utf-8")) - reserve_footer)
    cur_used = 0
    for blk in transcript_blocks:
        blk_bytes = len((blk + "\n").encode("utf-8"))
        if parts_blocks[-1] and (cur_used + blk_bytes > cur_budget):
            parts_blocks.append([])
            cur_budget = max(4096, max_bytes - len(partn_prefix_est.encode("utf-8")) - reserve_footer)
            cur_used = 0
        parts_blocks[-1].append(blk)
        cur_used += blk_bytes

    total_parts = len(parts_blocks)
    rendered: list[tuple[str, str]] = []
    for idx, blocks in enumerate(parts_blocks, start=1):
        rel = f"{base_rel_no_ext}.md" if idx == 1 else f"{base_rel_no_ext}_Part{idx}.md"
        fm = _frontmatter(idx, total_parts)
        nav_links: list[str] = []
        if idx > 1:
            prev_rel = base_rel_no_ext if idx == 2 else f"{base_rel_no_ext}_Part{idx - 1}"
            nav_links.append(f"← [[{prev_rel}|上一部分（第 {idx - 1} 部分）]]")
        if idx < total_parts:
            next_rel = f"{base_rel_no_ext}_Part{idx + 1}"
            nav_links.append(f"[[{next_rel}|下一部分（第 {idx + 1} 部分）]] →")
        nav_bar = " · ".join(nav_links)

        if idx == 1:
            body_parts = [fm, "", "\n".join(header_lines).strip()]
            if total_parts > 1:
                toc_links = [
                    f"[[{base_rel_no_ext}_Part{p}|第 {p} 部分]]"
                    for p in range(2, total_parts + 1)
                ]
                body_parts.extend(["", f"> 本场会议较长，完整转写已无损拆分为 {total_parts} 个文件：" + " · ".join(toc_links)])
            body_parts.extend(["", "## 完整转写", ""])
            if blocks:
                body_parts.append("\n".join(blocks).strip())
            else:
                body_parts.append("_暂无有效转写正文_")
            if nav_bar:
                body_parts.extend(["", "---", "", nav_bar])
        else:
            body_parts = [
                fm,
                "",
                f"# {title}（第 {idx}/{total_parts} 部分）",
                "",
                f"- **主纪要**：[[{base_rel_no_ext}|{title}]] | **所属日报**：[[Daily/{date_str}|{date_str} 日报]]",
            ]
            if nav_bar:
                body_parts.append(f"- **分卷导航**：{nav_bar}")
            body_parts.extend(["", "## 完整转写（续）", "", "\n".join(blocks).strip()])
            if nav_bar:
                body_parts.extend(["", "---", "", nav_bar])

        rendered.append((rel, "\n".join(body_parts).strip() + "\n"))

    return rendered


def export_session_notes(
    date_str: str,
    tasks: list[dict[str, Any]],
    cfg: EchoBeanConfig | None = None,
) -> tuple[list[dict[str, Any]], list[str]]:
    """Export multi-slice / long / summarized sessions into `Meetings/YYYY-MM-DD_HHMM_<title>.md`."""
    cfg = cfg or load_config()
    if not cfg.obsidian_enabled:
        return [], []

    from backend import session_service

    date_str = storage.parse_date_str(date_str)
    vault_dir = resolve_path(cfg.obsidian_vault_dir)
    audio_groups = session_service.group_tasks_into_sessions(
        tasks,
        gap_minutes=cfg.session_gap_minutes,
    )
    # Chronological ascending for clean daily hub & deterministic naming
    audio_groups.sort(key=lambda g: str(g["tasks"][0].get("created_at") or "") if g["tasks"] else "")

    saved_sessions_map = {
        s["session_id"]: s
        for s in storage.list_sessions(
            date_str=date_str,
            session_ids=[g["session_id"] for g in audio_groups] or None,
            limit=500,
        )
    }

    meetings_meta: list[dict[str, Any]] = []
    written_paths: list[str] = []
    active_relpaths: set[str] = set()
    used_bases: set[str] = set()

    for grp in audio_groups:
        sid = grp["session_id"]
        grp_tasks = grp["tasks"]
        if not grp_tasks:
            continue
        exportable = [t for t in grp_tasks if _is_exportable_audio(t)]
        failed_count = sum(1 for t in grp_tasks if t.get("kind") == "audio" and not _is_exportable_audio(t))
        total_dur = sum(float(t.get("duration_sec") or 0.0) for t in grp_tasks)
        session_rec = saved_sessions_map.get(sid)

        # Promote to independent Meetings/ note when >=2 valid slices, >=2min duration, or has saved session metadata
        should_promote = (len(exportable) >= 2) or (total_dur >= 120.0) or (session_rec is not None)
        if not should_promote:
            continue

        start_hhmm = storage.format_hhmm(grp_tasks[0].get("created_at")) if grp_tasks[0].get("created_at") else "00:00"
        end_hhmm = storage.format_hhmm(grp_tasks[-1].get("created_at")) if grp_tasks[-1].get("created_at") else start_hhmm
        meta0 = grp_tasks[0].get("metadata") or {}
        default_title = str(meta0.get("session_label") or "").strip() or (
            f"{start_hhmm}–{end_hhmm} 会议录音" if start_hhmm != end_hhmm else f"{start_hhmm} 语音记录"
        )
        title = str((session_rec or {}).get("title") or "").strip() or default_title
        device_label = str(grp_tasks[0].get("device_name") or meta0.get("device_type") or "").strip()

        base_rel = meeting_relpath(date_str, start_hhmm, title)
        base_no_ext = base_rel.removesuffix(".md")
        if base_no_ext in used_bases:
            base_rel = meeting_relpath(date_str, start_hhmm, title, disambiguator=sid[-6:])
            base_no_ext = base_rel.removesuffix(".md")
        used_bases.add(base_no_ext)

        part_files = _render_meeting_part_files(
            date_str=date_str,
            session_id=sid,
            title=title,
            start_hhmm=start_hhmm,
            end_hhmm=end_hhmm,
            total_duration_sec=total_dur,
            device_label=device_label,
            exportable_tasks=exportable,
            failed_count=failed_count,
            session_rec=session_rec,
            base_rel_no_ext=base_no_ext,
        )

        part_rels: list[str] = []
        for rel, content in part_files:
            dest = vault_dir / rel
            _write_text_atomic(dest, content)
            active_relpaths.add(rel)
            part_rels.append(rel)
            written_paths.append(str(dest))
            written_paths.extend(_mirror_to_sync_dirs(dest, rel, cfg))

        summary_preview = str((session_rec or {}).get("summary") or "").strip()
        if not summary_preview and exportable:
            first_txt = _effective_transcript(exportable[0]).replace("\n", " ")
            summary_preview = (first_txt[:96] + "…") if len(first_txt) > 96 else first_txt

        meetings_meta.append(
            {
                "session_id": sid,
                "title": title,
                "start_hhmm": start_hhmm,
                "end_hhmm": end_hhmm,
                "duration_sec": total_dur,
                "slices_count": len(exportable),
                "failed_count": failed_count,
                "device": device_label,
                "relpath": part_rels[0],
                "part_relpaths": part_rels,
                "task_ids": {str(t.get("id") or "") for t in grp_tasks},
                "summary_preview": summary_preview,
                "todos": (session_rec or {}).get("todos") or [],
                "todo_states": (session_rec or {}).get("todo_states") or {},
            }
        )

    _cleanup_stale_meeting_notes(vault_dir, date_str, active_relpaths)
    return meetings_meta, written_paths


def build_transcript_markdown(
    date_str: str,
    tasks: list[dict[str, Any]],
    *,
    meetings: list[dict[str, Any]] | None = None,
    inline_meeting_transcripts: bool = True,
) -> str:
    """Build chronological Markdown of meetings, audio transcripts, clips, and highlights for /api/daily."""
    lines: list[str] = []
    all_audio = [t for t in tasks if t["kind"] == "audio"]
    audio_tasks = [t for t in all_audio if _is_exportable_audio(t)]
    failed_audio_count = len(all_audio) - len(audio_tasks)
    clip_tasks = [t for t in tasks if t["kind"] == "clip"]
    highlight_tasks = [t for t in tasks if t["is_highlight"] or t["kind"] == "highlight"]

    promoted_task_ids: set[str] = set()
    if meetings:
        lines.append("## 会议与长录音场次")
        for m in meetings:
            promoted_task_ids.update(m.get("task_ids") or set())
            link_target = str(m["relpath"]).removesuffix(".md")
            span = f"{m['start_hhmm']}–{m['end_hhmm']}" if m["start_hhmm"] != m["end_hhmm"] else m["start_hhmm"]
            dur_label = _format_duration_human(m["duration_sec"])
            part_rels = m.get("part_relpaths") or [m["relpath"]]
            extra_parts = ""
            if len(part_rels) > 1:
                extra_links = [
                    f"[[{pr.removesuffix('.md')}|第 {i} 部分]]"
                    for i, pr in enumerate(part_rels[1:], start=2)
                ]
                extra_parts = " · 续卷：" + " / ".join(extra_links)
            fail_note = f"，跳过 {m['failed_count']} 段失败切片" if m.get("failed_count", 0) > 0 else ""
            lines.append(
                f"- **[[{link_target}|{m['title']}]]**（{span} · {dur_label} · {m['slices_count']} 段{fail_note}）{extra_parts}"
            )
            if m.get("summary_preview"):
                lines.append(f"  > {m['summary_preview']}")
        lines.append("")

    lines.append("## 语音转写记录")
    shown_audio = audio_tasks if inline_meeting_transcripts else [t for t in audio_tasks if str(t.get("id") or "") not in promoted_task_ids]
    if shown_audio:
        for t in shown_audio:
            hhmm = storage.format_hhmm(t.get("created_at")) if t.get("created_at") else "--:--"
            hl_mark = " ⭐高光" if t.get("is_highlight") else ""
            lines.append(f"### {hhmm}{hl_mark} ({t.get('duration_sec', 0)}s)")
            if t.get("highlight_note"):
                lines.append(f"> 备注：{t['highlight_note']}")
            lines.append(_effective_transcript(t) or "（处理中或无内容）")
            lines.append("")
    elif meetings and not inline_meeting_transcripts:
        lines.append("> 当日长录音与会议完整转写已按场次无损归档至上方 `Meetings/` 独立笔记，点击双链即可完整阅读（不受单文件 100KB 截断限制）。")
        lines.append("")
    else:
        lines.append("_暂无语音记录_")
        lines.append("")

    if failed_audio_count > 0:
        lines.append(f"> 注：当日另有 {failed_audio_count} 段因静音或识别失败未产生正文，已自动折叠。")
        lines.append("")

    if highlight_tasks:
        lines.append("## 灵感与高光标记")
        for h in highlight_tasks:
            hhmm = storage.format_hhmm(h.get("created_at")) if h.get("created_at") else "--:--"
            note = (h.get("highlight_note") or _effective_transcript(h) or "").strip()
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
    transcript = _effective_transcript(task)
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
    # Export independent Meetings/ notes for multi-slice, long, or summarized sessions
    meetings, meeting_paths = export_session_notes(date_str, tasks, cfg=cfg)
    written_paths.extend(meeting_paths)

    # Ensure every clip note exists so [[Clips/...]] wikilinks stay valid
    for t in tasks:
        if t["kind"] == "clip" and t["status"] == "done":
            written_paths.extend(export_clip_note(t, cfg=cfg))

    def _compose_daily(inline_meetings: bool) -> str:
        transcript_md = build_transcript_markdown(
            date_str,
            tasks,
            meetings=meetings,
            inline_meeting_transcripts=inline_meetings,
        )
        parts = [
            "---",
            f"date: {date_str}",
            "tags: [echobean, daily]",
            f"speech_sec: {stats.get('speech_sec', 0.0)}",
            f"saved_silence_sec: {stats.get('saved_silence_sec', 0.0)}",
            f"clips_count: {stats.get('clips_count', 0)}",
            f"highlights_count: {stats.get('highlights_count', 0)}",
            f"meetings_count: {len(meetings)}",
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
        return "\n".join(parts)

    raw_daily = _compose_daily(inline_meetings=True)
    if meetings and len(raw_daily.encode("utf-8")) > MAX_OBSIDIAN_BYTES:
        # Avoid mid-sentence truncation on mega-meeting days: keep full transcripts in Meetings/ and link from Daily/
        raw_daily = _compose_daily(inline_meetings=False)
    content = _enforce_size_limit(raw_daily)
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

    audio_tasks = [t for t in tasks if _is_exportable_audio(t) and _effective_transcript(t)]
    if audio_tasks:
        lines.append("### 原始语音转写")
        for t in audio_tasks:
            hhmm = storage.format_hhmm(t.get("created_at")) if t.get("created_at") else "--:--"
            hl = " [高光]" if t.get("is_highlight") else ""
            lines.append(f"- **[{hhmm}{hl}]** {_effective_transcript(t)}")
        lines.append("")

    clip_tasks = [t for t in tasks if t["kind"] == "clip" and (_effective_transcript(t) or t.get("source_url"))]
    if clip_tasks:
        lines.append("### 视频剪藏全文")
        for c in clip_tasks:
            lines.append(f"#### {c.get('title', '未命名视频')}")
            lines.append(f"- 来源：{c.get('platform', 'web')} | 作者：{c.get('author') or '未知'} | 链接：{c.get('source_url', '')}")
            if c.get("highlight_note"):
                lines.append(f"- 备注：{c['highlight_note']}")
            clip_txt = _effective_transcript(c)
            if clip_txt:
                lines.append("")
                lines.append(clip_txt)
            lines.append("")

    highlights = [t for t in tasks if t["is_highlight"] or t["kind"] == "highlight"]
    if highlights:
        lines.append("### 高光与灵感记录")
        for h in highlights:
            hhmm = storage.format_hhmm(h.get("created_at")) if h.get("created_at") else "--:--"
            note = (h.get("highlight_note") or _effective_transcript(h) or "").strip()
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
