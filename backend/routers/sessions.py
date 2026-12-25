"""Sessions, transcript polishing, grouped search, and personal glossary routes."""

from __future__ import annotations

from typing import Any

from fastapi import APIRouter, Body, HTTPException, Query
from pydantic import BaseModel, Field

router = APIRouter()


class SessionUpdateRequest(BaseModel):
    title: str | None = None
    todo_states: dict[str, bool] | None = None
    date_str: str | None = None


class SessionSummarizeRequest(BaseModel):
    force: bool = False
    date: str | None = None


class SessionPolishRequest(BaseModel):
    force: bool = False
    apply_glossary: bool = True
    save_suggestions: bool = True
    date: str | None = None


class SessionSplitRequest(BaseModel):
    split_task_id: str
    date: str | None = None


class SessionMergeRequest(BaseModel):
    session_ids: list[str]
    title: str = ""
    date: str | None = None


class SegmentPolishRequest(BaseModel):
    apply_glossary: bool = True
    save_suggestions: bool = True


class SegmentTranscriptPatchRequest(BaseModel):
    polished_transcript: str | None = None
    learn_alias: str | None = None
    learn_canonical: str | None = None
    learn_category: str = ""


class GlossaryCreateRequest(BaseModel):
    canonical: str
    aliases: list[str] = Field(default_factory=list)
    category: str = ""
    note: str = ""
    approved: bool = True


class GlossaryUpdateRequest(BaseModel):
    canonical: str | None = None
    aliases: list[str] | None = None
    category: str | None = None
    note: str | None = None
    approved: bool | None = None


@router.get("/api/sessions")
def api_list_sessions(
    date: str = Query(""),
    limit: int = Query(500, ge=1, le=2000),
) -> dict[str, Any]:
    from backend import server as _srv

    items = _srv.storage.list_sessions(date_str=date.strip() or None, limit=limit)
    return {"ok": True, "sessions": items}


@router.get("/api/sessions/{session_id}")
def api_get_session(session_id: str, date: str = Query("")) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    tasks = _srv.session_service.resolve_session_tasks(
        session_id, date_hint=date.strip() or None, gap_minutes=cfg.session_gap_minutes
    )
    rec = _srv.storage.get_session(session_id)
    if rec is None and not tasks:
        raise HTTPException(status_code=404, detail="Session not found")
    return {
        "ok": True,
        "session": rec,
        "tasks": [_srv.storage.task_to_api_dict(t) for t in tasks],
    }


@router.patch("/api/sessions/{session_id}")
def api_update_session(session_id: str, body: SessionUpdateRequest) -> dict[str, Any]:
    from backend import server as _srv

    clean_sid = (session_id or "").strip()
    if not clean_sid:
        raise HTTPException(status_code=400, detail="session_id is required")
    existing = _srv.storage.get_session(clean_sid)
    effective_date = (
        (body.date_str or "").strip()
        or str((existing or {}).get("date_str") or "").strip()
        or _srv.session_service.extract_virtual_session_date(clean_sid)
        or ""
    )
    if not effective_date:
        cfg = _srv.load_config()
        resolved_tasks = _srv.session_service.resolve_session_tasks(clean_sid, gap_minutes=cfg.session_gap_minutes)
        if resolved_tasks:
            effective_date = str(resolved_tasks[0].get("date_str") or "").strip()
    llm_backend = "manual" if (body.title is not None and (not existing or not existing.get("used_llm"))) else None
    updated = _srv.storage.upsert_session(
        clean_sid,
        title=body.title,
        todo_states=body.todo_states,
        date_str=effective_date or None,
        llm_backend=llm_backend,
    )
    if effective_date:
        try:
            _srv._refresh_daily_obsidian(effective_date)
        except Exception:
            pass
    return {"ok": True, "session": updated}


@router.post("/api/sessions/{session_id}/summarize")
def api_summarize_session(
    session_id: str,
    body: SessionSummarizeRequest | None = Body(default=None),
) -> dict[str, Any]:
    from backend import server as _srv

    req = body or SessionSummarizeRequest()
    try:
        res = _srv.session_service.summarize_session(
            session_id,
            cfg=_srv.load_config(),
            force=bool(req.force),
            date_hint=(req.date or "").strip() or None,
        )
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    sync_date = str((res.get("session") or {}).get("date_str") or req.date or "").strip()
    if sync_date:
        try:
            _srv._refresh_daily_obsidian(sync_date)
        except Exception:
            pass
    return res


@router.post("/api/sessions/{session_id}/polish")
def api_polish_session(
    session_id: str,
    body: SessionPolishRequest | None = Body(default=None),
) -> dict[str, Any]:
    from backend import server as _srv

    req = body or SessionPolishRequest()
    try:
        res = _srv.session_service.polish_session(
            session_id,
            cfg=_srv.load_config(),
            force=bool(req.force),
            apply_glossary=bool(req.apply_glossary),
            save_suggestions=bool(req.save_suggestions),
            date_hint=(req.date or "").strip() or None,
        )
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    polished_dates = {
        str(t.get("date_str") or "").strip()
        for t in (res.get("tasks") or [])
        if isinstance(t, dict) and str(t.get("date_str") or "").strip()
    }
    if not polished_dates and (req.date or "").strip():
        polished_dates.add((req.date or "").strip())
    for d in sorted(polished_dates):
        try:
            _srv._refresh_daily_obsidian(d)
        except Exception:
            pass
    return res


@router.post("/api/sessions/{session_id}/split")
def api_split_session(session_id: str, body: SessionSplitRequest) -> dict[str, Any]:
    from backend import server as _srv

    try:
        res = _srv.session_service.split_session_at(
            session_id,
            body.split_task_id,
            date_hint=(body.date or "").strip() or None,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    split_task = _srv.storage.get_task(body.split_task_id)
    sync_date = str((split_task or {}).get("date_str") or body.date or "").strip()
    if sync_date:
        try:
            _srv._refresh_daily_obsidian(sync_date)
        except Exception:
            pass
    return res


@router.post("/api/sessions/merge")
def api_merge_sessions(body: SessionMergeRequest) -> dict[str, Any]:
    from backend import server as _srv

    try:
        res = _srv.session_service.merge_sessions(
            body.session_ids,
            title=body.title or "",
            date_hint=(body.date or "").strip() or None,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    merged_tasks = _srv.storage.list_tasks_by_session(str(res.get("session_id") or ""))
    merged_dates = {str(t.get("date_str") or "").strip() for t in merged_tasks if str(t.get("date_str") or "").strip()}
    if not merged_dates and (body.date or "").strip():
        merged_dates.add((body.date or "").strip())
    for d in sorted(merged_dates):
        try:
            _srv._refresh_daily_obsidian(d)
        except Exception:
            pass
    return res


@router.post("/api/segments/{segment_id}/polish")
def api_polish_segment(
    segment_id: str,
    body: SegmentPolishRequest | None = Body(default=None),
) -> dict[str, Any]:
    from backend import server as _srv

    req = body or SegmentPolishRequest()
    try:
        res = _srv.session_service.polish_segment(
            segment_id,
            cfg=_srv.load_config(),
            apply_glossary=bool(req.apply_glossary),
            save_suggestions=bool(req.save_suggestions),
        )
    except ValueError as exc:
        msg = str(exc)
        code = 404 if "not found" in msg.lower() else 400
        raise HTTPException(status_code=code, detail=msg) from exc
    seg_date = str(((res.get("task") or {}).get("date_str")) or "").strip()
    if seg_date:
        try:
            _srv._refresh_daily_obsidian(seg_date)
        except Exception:
            pass
    return res


@router.patch("/api/segments/{segment_id}/transcript")
def api_patch_segment_transcript(
    segment_id: str,
    body: SegmentTranscriptPatchRequest,
) -> dict[str, Any]:
    from backend import server as _srv

    task = _srv.storage.get_task(segment_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    patch: dict[str, Any] = {}
    if body.polished_transcript is not None:
        patch["polished_transcript"] = body.polished_transcript.strip()
        patch["polish_model"] = "user-edited"
        patch["polished_at"] = _srv.storage.now_iso()
    updated = _srv.storage.update_task_metadata(segment_id, patch) if patch else task
    final_task = updated or task
    if patch:
        try:
            _srv._refresh_daily_obsidian(final_task["date_str"])
        except Exception:
            pass
        _srv.event_bus.publish(
            "task.done",
            {
                "task_id": final_task["id"],
                "date": final_task["date_str"],
                "kind": final_task.get("kind", "audio"),
            },
        )
    learned_term = None
    if body.learn_canonical and body.learn_canonical.strip():
        aliases = [body.learn_alias.strip()] if (body.learn_alias and body.learn_alias.strip()) else []
        learned_term = _srv.storage.upsert_glossary_term(
            body.learn_canonical.strip(),
            aliases=aliases,
            category=body.learn_category or "",
            source="user_edit",
            approved=True,
            bump_hit=True,
        )
    return {
        "ok": True,
        "task": _srv.storage.task_to_api_dict(final_task),
        "learned_term": learned_term,
    }


@router.get("/api/search")
def api_search_grouped(
    q: str = Query(""),
    scope: str = Query("day"),
    date: str = Query(""),
    session_id: str = Query(""),
    days: int = Query(180, ge=1, le=365),
    limit: int = Query(50, ge=1, le=200),
    use_glossary: bool = Query(True),
) -> dict[str, Any]:
    from backend import server as _srv

    return _srv.session_service.search_memories_grouped(
        q,
        scope=scope,
        date_str=date.strip() or None,
        session_id=session_id.strip() or None,
        days=days,
        limit=limit,
        use_glossary=use_glossary,
    )


@router.get("/api/glossary")
def api_list_glossary(
    approved_only: bool = Query(False),
    include_pending: bool = Query(True),
) -> dict[str, Any]:
    from backend import server as _srv

    terms = _srv.storage.list_glossary_terms(approved_only=approved_only, include_pending=include_pending)
    pending_count = sum(1 for t in terms if not t.get("approved"))
    approved_count = sum(1 for t in terms if t.get("approved"))
    return {
        "ok": True,
        "terms": terms,
        "approved_count": approved_count,
        "pending_count": pending_count,
    }


@router.post("/api/glossary")
def api_create_glossary(body: GlossaryCreateRequest) -> dict[str, Any]:
    from backend import server as _srv

    try:
        term = _srv.storage.upsert_glossary_term(
            body.canonical,
            aliases=body.aliases,
            category=body.category,
            note=body.note,
            source="manual",
            approved=body.approved,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return {"ok": True, "term": term}


@router.patch("/api/glossary/{term_id}")
def api_update_glossary(term_id: str, body: GlossaryUpdateRequest) -> dict[str, Any]:
    from backend import server as _srv

    try:
        updated = _srv.storage.update_glossary_term(
            term_id,
            canonical=body.canonical,
            aliases=body.aliases,
            category=body.category,
            note=body.note,
            approved=body.approved,
        )
    except ValueError as exc:
        raise HTTPException(status_code=409, detail=str(exc)) from exc
    if updated is None:
        raise HTTPException(status_code=404, detail="Glossary term not found")
    return {"ok": True, "term": updated}


@router.delete("/api/glossary/{term_id}")
def api_delete_glossary(term_id: str) -> dict[str, Any]:
    from backend import server as _srv

    ok = _srv.storage.delete_glossary_term(term_id)
    if not ok:
        raise HTTPException(status_code=404, detail="Glossary term not found")
    return {"ok": True, "id": term_id}
