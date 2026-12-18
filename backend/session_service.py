"""Session rollup, LLM transcript polishing, personal glossary learning, and grouped search."""

from __future__ import annotations

import math
import re
import uuid
from collections import defaultdict
from datetime import datetime, timedelta
from typing import Any

from backend import memory_ai, storage, summarizer
from backend.config import EchoBeanConfig, load_config

_BOUNDARY_OVERLAP_CHARS = 28
_FILLER_RE = re.compile(r"(?:(?:这个|那个|就是|嗯|啊|呃|额|唉)\s*){3,}")
_ASCII_WORD_RE = re.compile(r"^[A-Za-z0-9_.\-+]+$")
_VIRTUAL_SESSION_DATE_RE = re.compile(r"^auto_(\d{4}-\d{2}-\d{2})_")


def extract_virtual_session_date(session_id: str) -> str | None:
    """Extract YYYY-MM-DD from virtual session IDs like `auto_2026-12-18_<suffix>`."""
    m = _VIRTUAL_SESSION_DATE_RE.match((session_id or "").strip())
    if not m:
        return None
    cand = m.group(1)
    return cand if storage._is_valid_ymd(cand) else None


def _parse_iso(ts: str | None) -> datetime | None:
    if not ts:
        return None
    return storage._parse_iso_to_local(ts)


def _task_seq(task: dict[str, Any]) -> int | None:
    meta = task.get("metadata") or {}
    raw = meta.get("seq")
    if isinstance(raw, int) and not isinstance(raw, bool):
        return raw
    if isinstance(raw, str) and raw.strip().lstrip("-").isdigit():
        return int(raw.strip())
    return None


def _task_device_key(task: dict[str, Any]) -> str:
    meta = task.get("metadata") or {}
    return str(meta.get("device_type") or task.get("device_name") or "").strip().lower()


def _task_sort_key(task: dict[str, Any]) -> tuple[int, int, str, str]:
    seq = _task_seq(task)
    return (
        0 if seq is not None else 1,
        seq if seq is not None else 0,
        str(task.get("created_at") or ""),
        str(task.get("id") or ""),
    )


def _task_display_text(task: dict[str, Any], *, prefer_polished: bool = False) -> str:
    meta = task.get("metadata") or {}
    raw = str(task.get("transcript") or "").strip()
    if prefer_polished:
        pol = str(meta.get("polished_transcript") or "").strip()
        if pol:
            return pol
    return raw


def group_tasks_into_sessions(
    tasks: list[dict[str, Any]],
    *,
    gap_minutes: int = 15,
) -> list[dict[str, Any]]:
    """Group audio tasks into chronological sessions.

    Priority 1: non-empty `metadata.session_id`.
    Priority 2: sessionless audio tasks from the same device whose gap from the
    previous task's end is <= `gap_minutes` are clustered into a virtual session
    (`auto_<date>_<n>`).
    Single-task groups are still returned so callers can decide whether to wrap them.
    """
    eff_gap = max(2, min(180, int(gap_minutes))) * 60.0
    explicit_buckets: dict[str, list[dict[str, Any]]] = defaultdict(list)
    sessionless: list[dict[str, Any]] = []

    for t in tasks:
        if t.get("kind") != "audio":
            continue
        meta = t.get("metadata") or {}
        sid = str(meta.get("session_id") or "").strip()
        if sid:
            explicit_buckets[sid].append(t)
        else:
            sessionless.append(t)

    groups: list[dict[str, Any]] = []
    for sid, items in explicit_buckets.items():
        ordered = sorted(items, key=_task_sort_key)
        groups.append({"session_id": sid, "is_virtual": False, "tasks": ordered})

    # Cluster sessionless audio tasks chronologically per device so interleaved devices don't split sessions
    sessionless_sorted = sorted(
        sessionless,
        key=lambda t: (str(t.get("created_at") or ""), str(t.get("id") or "")),
    )
    virtual_clusters: list[list[dict[str, Any]]] = []
    latest_cluster_by_dev: dict[str, list[dict[str, Any]]] = {}
    for t in sessionless_sorted:
        dev_key = _task_device_key(t)
        prev_cluster = latest_cluster_by_dev.get(dev_key)
        if prev_cluster is not None:
            prev = prev_cluster[-1]
            t_cur = _parse_iso(t.get("created_at"))
            t_prev = _parse_iso(prev.get("created_at"))
            if t_cur is not None and t_prev is not None:
                prev_end = t_prev + timedelta(seconds=float(prev.get("duration_sec") or 0.0))
                gap_sec = (t_cur - prev_end).total_seconds()
                if -60.0 <= gap_sec <= eff_gap:
                    prev_cluster.append(t)
                    continue
        new_cluster = [t]
        virtual_clusters.append(new_cluster)
        latest_cluster_by_dev[dev_key] = new_cluster

    for cluster in virtual_clusters:
        first = cluster[0]
        if len(cluster) == 1:
            vid = f"single_{first['id']}"
        else:
            raw_id = str(first["id"])
            id_suffix = raw_id[6:] if raw_id.startswith("audio_") else raw_id
            vid = f"auto_{first.get('date_str') or 'day'}_{id_suffix[:12]}"
        groups.append({"session_id": vid, "is_virtual": True, "tasks": cluster})

    groups.sort(
        key=lambda g: str(g["tasks"][0].get("created_at") or "") if g["tasks"] else "",
        reverse=True,
    )
    return groups


def resolve_session_tasks(session_id: str, *, date_hint: str | None = None, gap_minutes: int = 15) -> list[dict[str, Any]]:
    """Resolve ordered tasks for either an explicit session_id or an `auto_...` virtual session."""
    clean_id = (session_id or "").strip()
    if not clean_id:
        return []
    direct = storage.list_tasks_by_session(clean_id)
    if direct:
        return direct
    if clean_id.startswith("auto_") or clean_id.startswith("single_"):
        effective_date = (date_hint or "").strip() or extract_virtual_session_date(clean_id)
        if effective_date:
            pool = storage.list_tasks(date_str=effective_date, limit=5000)
            for g in group_tasks_into_sessions(pool, gap_minutes=gap_minutes):
                if g["session_id"] == clean_id:
                    return g["tasks"]
            if date_hint:
                return []
        start_str = (datetime.now().astimezone().date() - timedelta(days=90)).strftime("%Y-%m-%d")
        pool = storage.list_tasks_since(start_str, limit=3000)
        for g in group_tasks_into_sessions(pool, gap_minutes=gap_minutes):
            if g["session_id"] == clean_id:
                return g["tasks"]
    return []


# ---------------------------------------------------------------------------
# Glossary helpers & deterministic replacement
# ---------------------------------------------------------------------------


def format_glossary_for_prompt(terms: list[dict[str, Any]], *, limit: int = 60) -> str:
    if not terms:
        return ""
    lines: list[str] = []
    for t in terms[:limit]:
        canon = str(t.get("canonical") or "").strip()
        if not canon:
            continue
        aliases = [str(a).strip() for a in (t.get("aliases") or []) if str(a).strip()]
        cat = str(t.get("category") or "").strip()
        note = str(t.get("note") or "").strip()
        parts = [canon]
        if aliases:
            parts.append(f"常见误写/谐音: {', '.join(aliases[:6])}")
        if cat:
            parts.append(f"[{cat}]")
        if note:
            parts.append(note[:40])
        lines.append("- " + " | ".join(parts))
    return "\n".join(lines)


def apply_glossary_replacements(
    text: str,
    terms: list[dict[str, Any]],
) -> tuple[str, list[dict[str, str]]]:
    """Deterministically replace known approved glossary aliases in text."""
    if not text or not terms:
        return text, []
    pairs: list[tuple[str, str]] = []
    for t in terms:
        canon = str(t.get("canonical") or "").strip()
        if not canon:
            continue
        for alias in t.get("aliases") or []:
            ca = str(alias or "").strip()
            if ca and ca.lower() != canon.lower():
                pairs.append((ca, canon))
    # Replace longest aliases first to avoid partial shadowing
    pairs.sort(key=lambda p: len(p[0]), reverse=True)

    out = text
    applied: list[dict[str, str]] = []
    seen_applied: set[tuple[str, str]] = set()
    for alias, canon in pairs:
        escaped = re.escape(alias)
        if _ASCII_WORD_RE.match(alias):
            pat = re.compile(rf"(?<![A-Za-z0-9_]){escaped}(?![A-Za-z0-9_])", flags=re.IGNORECASE)
        else:
            pat = re.compile(escaped)
        new_out, count = pat.subn(lambda _m, rep=canon: rep, out)
        if count > 0:
            out = new_out
            key = (alias.lower(), canon.lower())
            if key not in seen_applied:
                seen_applied.add(key)
                applied.append({"alias": alias, "canonical": canon, "reason": "个人词库替换"})
    return out, applied


def _normalize_learned_terms(raw_terms: Any) -> list[dict[str, str]]:
    if not isinstance(raw_terms, list):
        return []
    out: list[dict[str, str]] = []
    seen: set[tuple[str, str]] = set()
    for item in raw_terms:
        if not isinstance(item, dict):
            continue
        canon = str(item.get("canonical") or item.get("correct") or item.get("to") or "").strip()
        alias = str(item.get("alias") or item.get("wrong") or item.get("from") or "").strip()
        if not canon or len(canon) > 60:
            continue
        if alias and (alias.lower() == canon.lower() or len(alias) > 60):
            continue
        key = (canon.lower(), alias.lower())
        if key in seen:
            continue
        seen.add(key)
        out.append(
            {
                "canonical": canon,
                "alias": alias,
                "category": str(item.get("category") or "").strip()[:24],
                "reason": str(item.get("reason") or "").strip()[:80],
            }
        )
    return out[:20]


def _save_learned_term_suggestions(learned_terms: list[dict[str, str]]) -> list[dict[str, Any]]:
    saved: list[dict[str, Any]] = []
    existing_approved = {
        t["canonical"].lower() for t in storage.list_glossary_terms(approved_only=True)
    }
    for item in learned_terms:
        canon = item["canonical"]
        alias = item["alias"]
        if not canon or not alias:
            continue
        # If canonical is already approved, only upsert if it brings a new alias
        if canon.lower() in existing_approved:
            rec = storage.upsert_glossary_term(
                canon,
                aliases=[alias],
                category=item.get("category") or "",
                source="llm_learned",
                approved=True,
                bump_hit=True,
            )
            saved.append(rec)
        else:
            rec = storage.upsert_glossary_term(
                canon,
                aliases=[alias],
                category=item.get("category") or "",
                note=item.get("reason") or "",
                source="llm_learned",
                approved=False,
                bump_hit=False,
            )
            saved.append(rec)
    return saved


# ---------------------------------------------------------------------------
# LLM Transcript Polishing ("先转录，可选 LLM 完善")
# ---------------------------------------------------------------------------


def polish_transcript_text(
    transcript: str,
    *,
    prev_context: str = "",
    next_context: str = "",
    glossary_terms: list[dict[str, Any]] | None = None,
    cfg: EchoBeanConfig | None = None,
) -> dict[str, Any]:
    """Polish a single transcript using optional glossary + LLM (never modifies input)."""
    raw = (transcript or "").strip()
    if not raw:
        return {
            "polished": "",
            "used_llm": False,
            "model": "",
            "applied_terms": [],
            "learned_terms": [],
        }
    cfg = cfg or load_config()
    terms = glossary_terms if glossary_terms is not None else (
        storage.list_glossary_terms(approved_only=True) if cfg.glossary_enabled else []
    )
    pre_text, applied = apply_glossary_replacements(raw, terms)

    glossary_block = format_glossary_for_prompt(terms)
    sys_prompt = (
        "你是语音转写精修助手。请把用户的口语 ASR 原文整理为清晰、自然、忠实原意的书面/半书面中文。\n"
        "严格要求：\n"
        "1. 绝对不要编造原文没说过的信息，不要删减实质观点、数字、人名或结论。\n"
        "2. 去除明显无意义的口癖和结巴重复（如连续的「嗯、呃、这个这个这个、对对对」）。\n"
        "3. 修正标点符号，以及明显的语音同音错字/英文专有名词误写（例如 giub→GitHub、语数→宇树、in touchuch→in touch）。\n"
        "4. 只输出合法 JSON 对象，字段如下：\n"
        '   {"polished": "精修后的文本", "learned_terms": [{"canonical": "正确写法", "alias": "原文误写", "category": "技术/品牌/人名/产品", "reason": "简短原因"}]}\n'
        "5. learned_terms 只放你**有把握**且值得记住的专有名词纠错（普通口癖或标点不要放进去）。"
    )
    user_parts: list[str] = []
    if glossary_block:
        user_parts.append(f"【用户个人词库（优先采用）】\n{glossary_block}")
    if prev_context.strip():
        user_parts.append(f"【前文参考（仅用于衔接语义，不要重复输出）】\n{prev_context.strip()[-120:]}")
    user_parts.append(f"【待精修原文】\n{pre_text}")
    if next_context.strip():
        user_parts.append(f"【后文参考（仅用于衔接语义，不要重复输出）】\n{next_context.strip()[:120]}")

    llm_res = memory_ai._call_chat_llm(
        [
            {"role": "system", "content": sys_prompt},
            {"role": "user", "content": "\n\n".join(user_parts)},
        ],
        cfg,
        json_mode=True,
        temperature=0.15,
        timeout=45.0,
    )
    if llm_res is not None:
        content, model_name = llm_res
        parsed = memory_ai._parse_json_object_from_text(content)
        if parsed and isinstance(parsed.get("polished"), str) and parsed["polished"].strip():
            polished = parsed["polished"].strip()
            learned = _normalize_learned_terms(parsed.get("learned_terms"))
            return {
                "polished": polished,
                "used_llm": True,
                "model": model_name,
                "applied_terms": applied,
                "learned_terms": learned,
            }

    # Offline fallback: glossary replacements + light repeated-filler trimming
    offline_text = _FILLER_RE.sub("", pre_text).strip()
    offline_text = re.sub(r"\s{2,}", " ", offline_text)
    return {
        "polished": offline_text or pre_text,
        "used_llm": False,
        "model": "offline-glossary" if applied else "offline",
        "applied_terms": applied,
        "learned_terms": [],
    }


def polish_segment(
    task_id: str,
    *,
    cfg: EchoBeanConfig | None = None,
    apply_glossary: bool = True,
    save_suggestions: bool = True,
) -> dict[str, Any]:
    task = storage.get_task(task_id)
    if task is None:
        raise ValueError("Segment not found")
    cfg = cfg or load_config()
    raw = str(task.get("transcript") or "").strip()
    if not raw:
        raise ValueError("Segment has no transcript yet")

    meta = task.get("metadata") or {}
    sid = str(meta.get("session_id") or "").strip()
    prev_ctx = ""
    next_ctx = ""
    if sid:
        siblings = storage.list_tasks_by_session(sid)
        for i, sib in enumerate(siblings):
            if sib["id"] == task["id"]:
                if i > 0:
                    prev_ctx = _task_display_text(siblings[i - 1], prefer_polished=True)
                if i + 1 < len(siblings):
                    next_ctx = _task_display_text(siblings[i + 1], prefer_polished=False)
                break

    terms = storage.list_glossary_terms(approved_only=True) if (apply_glossary and cfg.glossary_enabled) else []
    res = polish_transcript_text(
        raw,
        prev_context=prev_ctx,
        next_context=next_ctx,
        glossary_terms=terms,
        cfg=cfg,
    )
    now = storage.now_iso()
    updated = storage.update_task_metadata(
        task["id"],
        {
            "polished_transcript": res["polished"],
            "polish_model": res["model"],
            "polished_at": now,
            "polish_diff_terms": res["learned_terms"] or res["applied_terms"],
        },
    ) or task

    saved_terms: list[dict[str, Any]] = []
    if save_suggestions and res["learned_terms"]:
        saved_terms = _save_learned_term_suggestions(res["learned_terms"])

    return {
        "ok": True,
        "task": storage.task_to_api_dict(updated),
        "used_llm": res["used_llm"],
        "model": res["model"],
        "applied_terms": res["applied_terms"],
        "learned_terms": res["learned_terms"],
        "saved_glossary_terms": saved_terms,
    }


def polish_session(
    session_id: str,
    *,
    cfg: EchoBeanConfig | None = None,
    force: bool = False,
    apply_glossary: bool = True,
    save_suggestions: bool = True,
    date_hint: str | None = None,
) -> dict[str, Any]:
    cfg = cfg or load_config()
    tasks = resolve_session_tasks(session_id, date_hint=date_hint, gap_minutes=cfg.session_gap_minutes)
    if not tasks:
        raise ValueError("Session not found or empty")

    terms = storage.list_glossary_terms(approved_only=True) if (apply_glossary and cfg.glossary_enabled) else []
    polished_count = 0
    skipped_count = 0
    used_llm_any = False
    last_model = ""
    all_learned: list[dict[str, str]] = []
    updated_tasks: list[dict[str, Any]] = []
    prev_ctx = ""

    for idx, t in enumerate(tasks):
        raw = str(t.get("transcript") or "").strip()
        meta = t.get("metadata") or {}
        existing_pol = str(meta.get("polished_transcript") or "").strip()
        if not raw or summarizer._is_trivial_noise_transcript(raw):
            skipped_count += 1
            updated_tasks.append(storage.task_to_api_dict(t))
            continue
        if existing_pol and not force:
            skipped_count += 1
            prev_ctx = existing_pol
            updated_tasks.append(storage.task_to_api_dict(t))
            continue

        next_ctx = _task_display_text(tasks[idx + 1], prefer_polished=False) if idx + 1 < len(tasks) else ""
        res = polish_transcript_text(
            raw,
            prev_context=prev_ctx,
            next_context=next_ctx,
            glossary_terms=terms,
            cfg=cfg,
        )
        now = storage.now_iso()
        upd = storage.update_task_metadata(
            t["id"],
            {
                "polished_transcript": res["polished"],
                "polish_model": res["model"],
                "polished_at": now,
                "polish_diff_terms": res["learned_terms"] or res["applied_terms"],
            },
        ) or t
        updated_tasks.append(storage.task_to_api_dict(upd))
        prev_ctx = res["polished"]
        polished_count += 1
        if res["used_llm"]:
            used_llm_any = True
        if res["model"]:
            last_model = res["model"]
        all_learned.extend(res["learned_terms"])

    deduped_learned = _normalize_learned_terms(all_learned)
    saved_terms: list[dict[str, Any]] = []
    if save_suggestions and deduped_learned:
        saved_terms = _save_learned_term_suggestions(deduped_learned)

    return {
        "ok": True,
        "session_id": session_id,
        "total_count": len(tasks),
        "polished_count": polished_count,
        "skipped_count": skipped_count,
        "used_llm": used_llm_any,
        "model": last_model,
        "learned_terms": deduped_learned,
        "saved_glossary_terms": saved_terms,
        "tasks": updated_tasks,
    }


# ---------------------------------------------------------------------------
# Session-level AI Summary & Chapters (with offline fallback)
# ---------------------------------------------------------------------------


def _offline_session_summary(session_id: str, tasks: list[dict[str, Any]]) -> dict[str, Any]:
    non_empty = [t for t in tasks if _task_display_text(t, prefer_polished=True)]
    first_t = storage.format_hhmm(tasks[0].get("created_at")) if tasks else "--:--"
    last_t = storage.format_hhmm(tasks[-1].get("created_at")) if tasks else "--:--"
    meta0 = (tasks[0].get("metadata") or {}) if tasks else {}
    label = str(meta0.get("session_label") or "").strip()
    title = label or (f"{first_t}–{last_t} 会议录音" if first_t != last_t else f"{first_t} 录音")

    # Build up to 3 rough chronological chapters
    chapters: list[dict[str, Any]] = []
    if non_empty:
        bucket_count = 1 if len(non_empty) <= 3 else (2 if len(non_empty) <= 8 else 3)
        chunk_size = max(1, (len(non_empty) + bucket_count - 1) // bucket_count)
        for bi in range(bucket_count):
            sub = non_empty[bi * chunk_size : (bi + 1) * chunk_size]
            if not sub:
                continue
            st = storage.format_hhmm(sub[0].get("created_at"))
            et = storage.format_hhmm(sub[-1].get("created_at"))
            sample = _task_display_text(sub[0], prefer_polished=True).replace("\n", " ")
            bullets = []
            for s in sub[:3]:
                txt = _task_display_text(s, prefer_polished=True).replace("\n", " ")
                if txt:
                    bullets.append(txt[:72] + ("…" if len(txt) > 72 else ""))
            chapters.append(
                {
                    "title": f"片段 {bi + 1}（{st}–{et}）" if st != et else f"片段 {bi + 1}（{st}）",
                    "start_task_id": sub[0]["id"],
                    "end_task_id": sub[-1]["id"],
                    "start_time": st,
                    "end_time": et,
                    "slice_count": len(sub),
                    "bullets": bullets or [sample[:72]],
                }
            )

    combined = " ".join(_task_display_text(t, prefer_polished=True) for t in non_empty[:20])
    topics: list[str] = []
    low = combined.lower()
    for topic_name, kws in summarizer._TOPIC_KEYWORDS:
        if any(k in low for k in kws):
            topics.append(topic_name)
    if not topics:
        topics = ["语音记录"]

    summary_text = ""
    if non_empty:
        lead = _task_display_text(non_empty[0], prefer_polished=True).replace("\n", " ")
        summary_text = lead[:110] + ("…" if len(lead) > 110 else "")
    else:
        summary_text = f"共 {len(tasks)} 个切片，尚无有效转写文本。"

    return {
        "title": title,
        "summary": summary_text,
        "topics": topics[:4],
        "chapters": chapters,
        "todos": [],
        "learned_terms": [],
    }


def summarize_session(
    session_id: str,
    *,
    cfg: EchoBeanConfig | None = None,
    force: bool = False,
    date_hint: str | None = None,
) -> dict[str, Any]:
    cfg = cfg or load_config()
    tasks = resolve_session_tasks(session_id, date_hint=date_hint, gap_minutes=cfg.session_gap_minutes)
    if not tasks:
        raise ValueError("Session not found or empty")

    existing = storage.get_session(session_id)
    if existing and not force and existing.get("summary") and existing.get("used_llm"):
        return {"ok": True, "session": existing, "cached": True, "learned_terms": []}

    date_str = str(tasks[0].get("date_str") or storage.parse_date_str(None))
    terms = storage.list_glossary_terms(approved_only=True) if cfg.glossary_enabled else []
    glossary_block = format_glossary_for_prompt(terms)

    # Prepare condensed slice digest within context budget (~18k chars)
    slice_lines: list[str] = []
    total_chars = 0
    for idx, t in enumerate(tasks):
        txt = _task_display_text(t, prefer_polished=True).replace("\n", " ")
        if not txt or summarizer._is_trivial_noise_transcript(txt):
            continue
        hhmm = storage.format_hhmm(t.get("created_at"))
        star = " [重点]" if t.get("is_highlight") else ""
        line = f"[{idx}|{t['id']}|{hhmm}{star}] {txt}"
        if total_chars + len(line) > 18000:
            slice_lines.append(f"...（其余 {len(tasks) - idx} 片因长度省略）")
            break
        slice_lines.append(line)
        total_chars += len(line)

    used_llm = False
    llm_backend = "offline"
    result_obj: dict[str, Any] | None = None

    if slice_lines:
        sys_prompt = (
            "你是会议纪要整理助手。请根据按时间顺序排列的录音切片，为**这一场会议/录音**输出结构化 JSON。\n"
            "要求：\n"
            "- 标题简洁具体（10–22 字，直接说聊了什么，不要空话）。\n"
            "- summary 用 1–2 句话概括核心结论或对齐事项（不超过 120 字）。\n"
            "- topics 给 2–4 个简短议题标签（不带 # 号）。\n"
            "- chapters 按讨论话题切分为 1–6 个连续章节，每章包含：\n"
            '  {"title": "章节名", "start_index": 0, "end_index": 3, "bullets": ["要点1", "要点2"]}\n'
            "- todos 提取明确待办（0–6 条），格式：[{\"text\": \"待办内容\", \"done\": false}]。\n"
            "- learned_terms 提取明显的专有名词/英文错写对照（0–10 条），格式：[{\"canonical\": \"GitHub\", \"alias\": \"giub\", \"category\": \"技术\", \"reason\": \"同音误写\"}]。\n"
            "- 只输出合法 JSON，不要附加 Markdown 解释。"
        )
        user_parts: list[str] = []
        if glossary_block:
            user_parts.append(f"【用户个人词库】\n{glossary_block}")
        user_parts.append("【本场切片（格式：[序号|task_id|时间] 文本）】\n" + "\n".join(slice_lines))
        llm_res = memory_ai._call_chat_llm(
            [
                {"role": "system", "content": sys_prompt},
                {"role": "user", "content": "\n\n".join(user_parts)},
            ],
            cfg,
            json_mode=True,
            temperature=0.2,
            timeout=60.0,
        )
        if llm_res is not None:
            content, model_name = llm_res
            parsed = memory_ai._parse_json_object_from_text(content)
            if parsed and str(parsed.get("title") or "").strip():
                used_llm = True
                llm_backend = model_name
                result_obj = parsed

    if result_obj is None:
        result_obj = _offline_session_summary(session_id, tasks)
        chapters = result_obj["chapters"]
    else:
        chapters = []
        raw_chapters = result_obj.get("chapters") if isinstance(result_obj.get("chapters"), list) else []
        for ch in raw_chapters[:8]:
            if not isinstance(ch, dict):
                continue
            ch_title = str(ch.get("title") or "").strip()
            if not ch_title:
                continue
            si = ch.get("start_index")
            ei = ch.get("end_index")
            s_idx = 0
            if isinstance(si, (int, float)) and not isinstance(si, bool) and math.isfinite(float(si)):
                s_idx = max(0, min(len(tasks) - 1, int(si)))
            e_idx = s_idx
            if isinstance(ei, (int, float)) and not isinstance(ei, bool) and math.isfinite(float(ei)):
                e_idx = max(s_idx, min(len(tasks) - 1, int(ei)))
            bullets = [
                str(b).strip()
                for b in (ch.get("bullets") or [])
                if str(b).strip()
            ][:5]
            chapters.append(
                {
                    "title": ch_title[:48],
                    "start_task_id": tasks[s_idx]["id"],
                    "end_task_id": tasks[e_idx]["id"],
                    "start_time": storage.format_hhmm(tasks[s_idx].get("created_at")),
                    "end_time": storage.format_hhmm(tasks[e_idx].get("created_at")),
                    "slice_count": e_idx - s_idx + 1,
                    "bullets": bullets,
                }
            )
        if not chapters:
            chapters = _offline_session_summary(session_id, tasks)["chapters"]

    topics = [
        str(x).strip().lstrip("#")[:20]
        for x in (result_obj.get("topics") or [])
        if str(x).strip()
    ][:5]
    raw_todos = result_obj.get("todos") if isinstance(result_obj.get("todos"), list) else []
    existing_states = (existing or {}).get("todo_states") or {}
    todos: list[dict[str, Any]] = []
    for td in raw_todos[:10]:
        if isinstance(td, dict):
            txt = str(td.get("text") or "").strip()
            if txt:
                todos.append({"text": txt[:160], "done": bool(existing_states.get(txt, td.get("done", False)))})
        elif isinstance(td, str) and td.strip():
            txt = td.strip()
            todos.append({"text": txt[:160], "done": bool(existing_states.get(txt, False))})

    # Respect manually edited title if caller did not force
    new_title = str(result_obj.get("title") or "").strip()[:60]
    if existing and existing.get("title") and not force and existing.get("llm_backend") == "manual":
        new_title = str(existing["title"])

    learned = _normalize_learned_terms(result_obj.get("learned_terms"))
    saved_terms = _save_learned_term_suggestions(learned) if learned else []

    saved_session = storage.upsert_session(
        session_id,
        title=new_title,
        summary=str(result_obj.get("summary") or "").strip()[:300],
        chapters=chapters,
        topics=topics,
        todos=todos,
        used_llm=used_llm,
        llm_backend=llm_backend,
        date_str=date_str,
    )
    return {
        "ok": True,
        "session": saved_session,
        "cached": False,
        "learned_terms": learned,
        "saved_glossary_terms": saved_terms,
    }


# ---------------------------------------------------------------------------
# Split & Merge Sessions
# ---------------------------------------------------------------------------


def split_session_at(session_id: str, split_task_id: str, *, date_hint: str | None = None) -> dict[str, Any]:
    cfg = load_config()
    tasks = resolve_session_tasks(session_id, date_hint=date_hint, gap_minutes=cfg.session_gap_minutes)
    if len(tasks) < 2:
        raise ValueError("Session must contain at least 2 segments to split")
    split_idx = next((i for i, t in enumerate(tasks) if t["id"] == split_task_id), -1)
    if split_idx <= 0:
        raise ValueError("split_task_id must be a non-first segment in the session")

    first_half = tasks[:split_idx]
    second_half = tasks[split_idx:]
    new_sid = f"split_{uuid.uuid4().hex[:8]}"

    # Ensure first half also has an explicit session_id if it was virtual
    first_sid = session_id if not session_id.startswith("auto_") else f"sess_{uuid.uuid4().hex[:8]}"
    storage.assign_tasks_session([t["id"] for t in first_half], first_sid)
    storage.assign_tasks_session([t["id"] for t in second_half], new_sid)

    storage.delete_session(session_id)
    if first_sid != session_id:
        storage.delete_session(first_sid)

    return {
        "ok": True,
        "first_session_id": first_sid,
        "second_session_id": new_sid,
        "first_count": len(first_half),
        "second_count": len(second_half),
    }


def merge_sessions(
    session_ids: list[str],
    *,
    title: str = "",
    date_hint: str | None = None,
) -> dict[str, Any]:
    clean_ids = []
    seen: set[str] = set()
    for s in session_ids:
        cs = (s or "").strip()
        if cs and cs not in seen:
            seen.add(cs)
            clean_ids.append(cs)
    if len(clean_ids) < 2:
        raise ValueError("At least 2 session_ids are required to merge")

    cfg = load_config()
    all_tasks: list[dict[str, Any]] = []
    for sid in clean_ids:
        all_tasks.extend(resolve_session_tasks(sid, date_hint=date_hint, gap_minutes=cfg.session_gap_minutes))
    if not all_tasks:
        raise ValueError("No tasks found in the specified sessions")

    target_sid = clean_ids[0]
    if target_sid.startswith("auto_") or target_sid.startswith("single_"):
        target_sid = f"merged_{uuid.uuid4().hex[:8]}"

    # Dedupe tasks by id and sort chronologically so merged slices never interleave by stale seq
    uniq_tasks: dict[str, dict[str, Any]] = {t["id"]: t for t in all_tasks}
    ordered_merged = sorted(
        uniq_tasks.values(),
        key=lambda t: (str(t.get("created_at") or ""), str(t.get("id") or "")),
    )
    storage.assign_tasks_session([t["id"] for t in ordered_merged], target_sid)
    for new_seq, t in enumerate(ordered_merged, start=1):
        storage.update_task_metadata(t["id"], {"seq": new_seq})
    for sid in clean_ids:
        storage.delete_session(sid)

    if title.strip():
        first_date = str(ordered_merged[0].get("date_str") or "")
        storage.upsert_session(target_sid, title=title.strip(), llm_backend="manual", date_str=first_date)

    return {
        "ok": True,
        "session_id": target_sid,
        "merged_count": len(uniq_tasks),
    }


# ---------------------------------------------------------------------------
# Session-grouped Search (Glossary expansion + Cross-chunk boundary)
# ---------------------------------------------------------------------------


def _expand_query_terms(query: str, *, use_glossary: bool) -> list[tuple[str, str | None]]:
    """Return list of (term, via_alias_label_or_None)."""
    clean = (query or "").strip()
    if not clean:
        return []
    out: list[tuple[str, str | None]] = [(clean, None)]
    seen: set[str] = {clean.lower()}
    if not use_glossary:
        return out
    low_q = clean.lower()
    for term in storage.list_glossary_terms(approved_only=True):
        canon = str(term.get("canonical") or "").strip()
        aliases = [str(a).strip() for a in (term.get("aliases") or []) if str(a).strip()]
        if not canon:
            continue
        if canon.lower() == low_q or low_q in canon.lower():
            for a in aliases:
                if a.lower() not in seen:
                    seen.add(a.lower())
                    out.append((a, f"{canon} → {a}"))
        elif any(a.lower() == low_q for a in aliases):
            if canon.lower() not in seen:
                seen.add(canon.lower())
                out.append((canon, f"{clean} → {canon}"))
    return out[:16]


def _make_snippet(text: str, pos: int, length: int, radius: int = 34) -> str:
    clean = text.replace("\n", " ")
    start = max(0, pos - radius)
    end = min(len(clean), pos + length + radius)
    prefix = "…" if start > 0 else ""
    suffix = "…" if end < len(clean) else ""
    return f"{prefix}{clean[start:end].strip()}{suffix}"


def search_memories_grouped(
    query: str,
    *,
    scope: str = "day",
    date_str: str | None = None,
    session_id: str | None = None,
    days: int = 180,
    limit: int = 50,
    use_glossary: bool = True,
) -> dict[str, Any]:
    clean_q = (query or "").strip()
    if not clean_q:
        return {"query": "", "scope": scope, "total_hits": 0, "expanded_terms": [], "groups": []}

    cfg = load_config()
    eff_scope = (scope or "day").strip().lower()
    if session_id and session_id.strip():
        pool = resolve_session_tasks(session_id.strip(), date_hint=date_str, gap_minutes=cfg.session_gap_minutes)
    elif eff_scope == "day":
        target_date = storage.parse_date_str(date_str or None)
        pool = storage.list_tasks(date_str=target_date, limit=5000)
    else:
        clamped_days = max(1, min(365, int(days)))
        start_str = (datetime.now().astimezone().date() - timedelta(days=clamped_days - 1)).strftime("%Y-%m-%d")
        pool = storage.list_tasks_since(start_str, limit=5000)

    expanded = _expand_query_terms(clean_q, use_glossary=use_glossary and cfg.glossary_enabled)
    audio_groups = group_tasks_into_sessions(pool, gap_minutes=cfg.session_gap_minutes)
    non_audio = [t for t in pool if t.get("kind") != "audio"]

    saved_sessions = {
        s["session_id"]: s
        for s in storage.list_sessions(session_ids=[g["session_id"] for g in audio_groups], limit=1000)
    }

    result_groups: list[dict[str, Any]] = []
    total_hits = 0

    for g in audio_groups:
        sid = g["session_id"]
        items = g["tasks"]
        n = max(1, len(items))
        matches: list[dict[str, Any]] = []
        seen_task_ids: set[str] = set()

        for idx, t in enumerate(items):
            meta = t.get("metadata") or {}
            polished = str(meta.get("polished_transcript") or "").strip()
            raw = str(t.get("transcript") or "").strip()
            note = str(t.get("highlight_note") or "").strip()
            title = str(t.get("title") or "").strip()
            # Search polished first (cleaner snippet), then raw, note, title
            haystacks = [
                (polished, "polished"),
                (raw, "raw"),
                (note, "note"),
                (title, "title"),
            ]
            hit_found = None
            for hay, field_name in haystacks:
                if not hay:
                    continue
                low_hay = hay.lower()
                for term, via in expanded:
                    pos = low_hay.find(term.lower())
                    if pos >= 0:
                        hit_found = (hay, pos, term, via, field_name)
                        break
                if hit_found:
                    break
            if hit_found:
                hay, pos, term, via, field_name = hit_found
                seen_task_ids.add(t["id"])
                matches.append(
                    {
                        "task_id": t["id"],
                        "local_hhmm": storage.format_hhmm(t.get("created_at")),
                        "date_str": str(t.get("date_str") or ""),
                        "snippet": _make_snippet(hay, pos, len(term)),
                        "matched_term": term,
                        "via_alias": via,
                        "source_field": field_name,
                        "is_boundary": False,
                        "seq": _task_seq(t),
                        "position_ratio": round(idx / max(1, n - 1), 4) if n > 1 else 0.0,
                    }
                )

            # Cross-chunk boundary stitch check with next slice
            if idx + 1 < len(items):
                nxt = items[idx + 1]
                tail = raw[-_BOUNDARY_OVERLAP_CHARS:] if raw else ""
                nxt_raw = str(nxt.get("transcript") or "").strip()
                head = nxt_raw[:_BOUNDARY_OVERLAP_CHARS] if nxt_raw else ""
                bridge = tail + head
                if tail and head:
                    low_bridge = bridge.lower()
                    for term, via in expanded:
                        pos = low_bridge.find(term.lower())
                        # True boundary hit spans across the seam
                        if pos >= 0 and pos < len(tail) and pos + len(term) > len(tail):
                            if t["id"] not in seen_task_ids:
                                matches.append(
                                    {
                                        "task_id": t["id"],
                                        "local_hhmm": storage.format_hhmm(t.get("created_at")),
                                        "date_str": str(t.get("date_str") or ""),
                                        "snippet": f"…{tail} | {head}…",
                                        "matched_term": term,
                                        "via_alias": via,
                                        "source_field": "boundary",
                                        "is_boundary": True,
                                        "seq": _task_seq(t),
                                        "position_ratio": round((idx + 0.5) / max(1, n - 1), 4) if n > 1 else 0.5,
                                    }
                                )
                            break

        if matches:
            total_hits += len(matches)
            s_rec = saved_sessions.get(sid) or {}
            first_t = items[0]
            result_groups.append(
                {
                    "session_id": sid,
                    "is_single": len(items) == 1,
                    "title": s_rec.get("title") or (
                        f"{storage.format_hhmm(first_t.get('created_at'))}–{storage.format_hhmm(items[-1].get('created_at'))} 录音"
                        if len(items) > 1
                        else str(first_t.get("title") or "")
                    ),
                    "date_str": str(first_t.get("date_str") or ""),
                    "start_time": storage.format_hhmm(first_t.get("created_at")),
                    "end_time": storage.format_hhmm(items[-1].get("created_at")),
                    "slice_count": len(items),
                    "hit_count": len(matches),
                    "matches": matches[:20],
                    "_sort_ts": str(items[-1].get("created_at") or ""),
                }
            )

    # Also include matching non-audio items (clips/highlights)
    for t in non_audio:
        hay = " ".join(
            str(x or "")
            for x in (t.get("title"), t.get("transcript"), t.get("highlight_note"), t.get("author"))
        )
        low_hay = hay.lower()
        for term, via in expanded:
            pos = low_hay.find(term.lower())
            if pos >= 0:
                total_hits += 1
                result_groups.append(
                    {
                        "session_id": f"single_{t['id']}",
                        "is_single": True,
                        "title": str(t.get("title") or ""),
                        "date_str": str(t.get("date_str") or ""),
                        "start_time": storage.format_hhmm(t.get("created_at")),
                        "end_time": storage.format_hhmm(t.get("created_at")),
                        "slice_count": 1,
                        "hit_count": 1,
                        "matches": [
                            {
                                "task_id": t["id"],
                                "local_hhmm": storage.format_hhmm(t.get("created_at")),
                                "date_str": str(t.get("date_str") or ""),
                                "snippet": _make_snippet(hay, pos, len(term)),
                                "matched_term": term,
                                "via_alias": via,
                                "source_field": "clip",
                                "is_boundary": False,
                                "seq": None,
                                "position_ratio": 0.0,
                            }
                        ],
                        "_sort_ts": str(t.get("created_at") or ""),
                    }
                )
                break

    result_groups.sort(key=lambda g: (g.get("_sort_ts") or "", g.get("hit_count") or 0), reverse=True)
    for g in result_groups:
        g.pop("_sort_ts", None)

    return {
        "query": clean_q,
        "scope": eff_scope,
        "total_hits": total_hits,
        "expanded_terms": [
            {"term": term, "via_alias": via} for term, via in expanded if via is not None
        ],
        "groups": result_groups[: max(1, min(200, int(limit)))],
    }
