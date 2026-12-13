"""SQLite persistence layer for EchoBean tasks, idempotency, and daily summaries."""

from __future__ import annotations

import json
import re
import sqlite3
import threading
import uuid
from datetime import datetime
from pathlib import Path
from typing import Any

from backend.config import get_data_dir

_DB_LOCK = threading.RLock()
_TRAILING_Z_RE = re.compile(r"[zZ]$")


def now_iso() -> str:
    """Return local timezone-aware ISO-8601 timestamp."""
    return datetime.now().astimezone().isoformat(timespec="seconds")


def _parse_iso_to_local(iso_ts: str | None) -> datetime | None:
    if not iso_ts:
        return None
    raw = iso_ts.strip()
    if not raw:
        return None
    try:
        normalized = _TRAILING_Z_RE.sub("+00:00", raw)
        dt = datetime.fromisoformat(normalized)
        return dt.astimezone()
    except ValueError:
        return None


def _normalize_local_iso(iso_ts: str | None) -> str:
    """Parse an ISO-8601 timestamp (including UTC 'Z') and normalize to local timezone ISO-8601."""
    dt = _parse_iso_to_local(iso_ts)
    if dt is not None:
        return dt.isoformat(timespec="seconds")
    return now_iso()


def parse_date_str(iso_ts: str | None) -> str:
    """Extract YYYY-MM-DD in local time from an ISO-8601 timestamp, or today."""
    if not iso_ts:
        return datetime.now().astimezone().strftime("%Y-%m-%d")
    raw = iso_ts.strip()
    if len(raw) == 10 and raw[4] == "-" and raw[7] == "-":
        return raw
    dt = _parse_iso_to_local(raw)
    if dt is not None:
        return dt.strftime("%Y-%m-%d")
    if len(raw) >= 10 and raw[4] == "-" and raw[7] == "-":
        return raw[:10]
    return datetime.now().astimezone().strftime("%Y-%m-%d")


def format_hhmm(iso_ts: str | None) -> str:
    """Extract HH:MM in local time for task display titles."""
    dt = _parse_iso_to_local(iso_ts)
    if dt is not None:
        return dt.strftime("%H:%M")
    return datetime.now().astimezone().strftime("%H:%M")


def get_db_path() -> Path:
    return get_data_dir() / "echobean.db"


def _connect() -> sqlite3.Connection:
    conn = sqlite3.connect(str(get_db_path()), check_same_thread=False)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA foreign_keys=ON;")
    return conn


def init_db() -> None:
    """Initialize SQLite schema if missing."""
    with _DB_LOCK:
        with _connect() as conn:
            conn.executescript(
                """
                CREATE TABLE IF NOT EXISTS tasks (
                    id TEXT PRIMARY KEY,
                    kind TEXT NOT NULL,
                    status TEXT NOT NULL,
                    chunk_id TEXT UNIQUE,
                    title TEXT NOT NULL,
                    source_url TEXT,
                    source_app TEXT,
                    author TEXT,
                    platform TEXT,
                    transcript TEXT NOT NULL DEFAULT '',
                    audio_path TEXT,
                    duration_sec REAL NOT NULL DEFAULT 0.0,
                    saved_silence_sec REAL NOT NULL DEFAULT 0.0,
                    is_highlight INTEGER NOT NULL DEFAULT 0,
                    highlight_note TEXT NOT NULL DEFAULT '',
                    device_name TEXT NOT NULL DEFAULT '',
                    date_str TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    metadata_json TEXT NOT NULL DEFAULT '{}',
                    error TEXT
                );
                CREATE INDEX IF NOT EXISTS idx_tasks_date ON tasks(date_str, created_at);
                CREATE INDEX IF NOT EXISTS idx_tasks_chunk ON tasks(chunk_id);

                CREATE TABLE IF NOT EXISTS daily_summaries (
                    date_str TEXT PRIMARY KEY,
                    summary_markdown TEXT NOT NULL,
                    used_llm INTEGER NOT NULL DEFAULT 0,
                    llm_backend TEXT NOT NULL,
                    written_paths_json TEXT NOT NULL DEFAULT '[]',
                    summary_structured_json TEXT NOT NULL DEFAULT '{}',
                    updated_at TEXT NOT NULL
                );
                """
            )
            cols = {
                row["name"]
                for row in conn.execute("PRAGMA table_info(daily_summaries)").fetchall()
            }
            if "summary_structured_json" not in cols:
                conn.execute(
                    "ALTER TABLE daily_summaries ADD COLUMN summary_structured_json TEXT NOT NULL DEFAULT '{}'"
                )


def _row_to_task(row: sqlite3.Row) -> dict[str, Any]:
    meta: dict[str, Any]
    try:
        meta = json.loads(row["metadata_json"] or "{}")
    except json.JSONDecodeError:
        meta = {}
    return {
        "id": row["id"],
        "kind": row["kind"],
        "status": row["status"],
        "chunk_id": row["chunk_id"],
        "title": row["title"],
        "source_url": row["source_url"],
        "source_app": row["source_app"],
        "author": row["author"],
        "platform": row["platform"],
        "transcript": row["transcript"] or "",
        "audio_path": row["audio_path"],
        "duration_sec": float(row["duration_sec"] or 0.0),
        "saved_silence_sec": float(row["saved_silence_sec"] or 0.0),
        "is_highlight": bool(row["is_highlight"]),
        "highlight_note": row["highlight_note"] or "",
        "device_name": row["device_name"] or "",
        "date_str": row["date_str"],
        "created_at": row["created_at"],
        "updated_at": row["updated_at"],
        "metadata": meta,
        "error": row["error"],
    }


def task_to_api_dict(task: dict[str, Any]) -> dict[str, Any]:
    """Return task dictionary matching docs/API_CONTRACT.md GET /api/tasks."""
    audio_path = task.get("audio_path")
    has_audio = bool(audio_path and Path(audio_path).is_file())
    meta = task.get("metadata") or {}
    return {
        "id": task["id"],
        "kind": task["kind"],
        "status": task["status"],
        "title": task["title"],
        "local_hhmm": format_hhmm(task.get("created_at")),
        "source_url": task["source_url"],
        "author": task["author"],
        "platform": task.get("platform"),
        "transcript": task["transcript"],
        "duration_sec": task["duration_sec"],
        "saved_silence_sec": task["saved_silence_sec"],
        "is_highlight": task["is_highlight"],
        "highlight_note": task["highlight_note"],
        "has_audio": has_audio,
        "audio_url": f"/api/segments/{task['id']}/audio" if has_audio else None,
        "asr_engine": meta.get("asr_engine"),
        "session_id": meta.get("session_id") or "",
        "session_label": meta.get("session_label") or "",
        "device_type": meta.get("device_type") or (task.get("device_name") or ""),
        "created_at": _normalize_local_iso(task.get("created_at")),
        "error": task["error"],
    }


def create_audio_task(
    *,
    chunk_id: str,
    recorded_at: str | None,
    audio_path: str,
    duration_sec: float,
    saved_silence_sec: float,
    is_highlight: bool,
    highlight_note: str,
    device_name: str,
    metadata_extra: dict[str, Any] | None = None,
) -> tuple[dict[str, Any], bool]:
    """Insert an audio chunk task or return existing one if chunk_id already exists."""
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            existing = conn.execute(
                "SELECT * FROM tasks WHERE chunk_id = ?", (chunk_id,)
            ).fetchone()
            if existing is not None:
                return _row_to_task(existing), True

            ts = _normalize_local_iso(recorded_at)
            date_str = parse_date_str(ts)
            task_id = f"audio_{uuid.uuid4().hex[:12]}"
            title = f"语音切片 {format_hhmm(ts)}"
            now = now_iso()
            meta: dict[str, Any] = {"device_name": device_name}
            if metadata_extra:
                meta.update({k: v for k, v in metadata_extra.items() if v is not None})
            conn.execute(
                """
                INSERT INTO tasks (
                    id, kind, status, chunk_id, title, source_url, source_app,
                    author, platform, transcript, audio_path, duration_sec,
                    saved_silence_sec, is_highlight, highlight_note, device_name,
                    date_str, created_at, updated_at, metadata_json, error
                ) VALUES (?, 'audio', 'queued', ?, ?, NULL, NULL, NULL, NULL, '', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)
                """,
                (
                    task_id,
                    chunk_id,
                    title,
                    audio_path,
                    float(duration_sec),
                    float(saved_silence_sec),
                    1 if is_highlight else 0,
                    highlight_note or "",
                    device_name or "",
                    date_str,
                    ts,
                    now,
                    json.dumps(meta, ensure_ascii=False),
                ),
            )
            row = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            return _row_to_task(row), False


def create_clip_task(
    *,
    url: str,
    source_app: str,
    note: str,
    clipped_at: str | None,
    title: str = "",
    author: str = "",
    platform: str = "",
    metadata_extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Create a queued video/web clip task."""
    init_db()
    with _DB_LOCK:
        ts = _normalize_local_iso(clipped_at)
        date_str = parse_date_str(ts)
        task_id = f"clip_{uuid.uuid4().hex[:12]}"
        clip_id = uuid.uuid4().hex[:12]
        now = now_iso()
        meta: dict[str, Any] = {"clip_id": clip_id, "note": note or ""}
        if metadata_extra:
            meta.update({k: v for k, v in metadata_extra.items() if v is not None})
        eff_title = (title or "").strip() or f"视频剪藏 {format_hhmm(ts)}"
        eff_author = (author or "").strip() or None
        eff_platform = (platform or "").strip() or source_app or "web"
        with _connect() as conn:
            conn.execute(
                """
                INSERT INTO tasks (
                    id, kind, status, chunk_id, title, source_url, source_app,
                    author, platform, transcript, audio_path, duration_sec,
                    saved_silence_sec, is_highlight, highlight_note, device_name,
                    date_str, created_at, updated_at, metadata_json, error
                ) VALUES (?, 'clip', 'queued', NULL, ?, ?, ?, ?, ?, '', NULL, 0.0, 0.0, 0, ?, '', ?, ?, ?, ?, NULL)
                """,
                (
                    task_id,
                    eff_title,
                    url,
                    source_app or "",
                    eff_author,
                    eff_platform,
                    note or "",
                    date_str,
                    ts,
                    now,
                    json.dumps(meta, ensure_ascii=False),
                ),
            )
            row = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            return _row_to_task(row)


def create_highlight_task(*, timestamp: str | None, note: str) -> dict[str, Any]:
    """Create an immediate highlight marker task."""
    init_db()
    with _DB_LOCK:
        ts = _normalize_local_iso(timestamp)
        date_str = parse_date_str(ts)
        task_id = f"hl_{uuid.uuid4().hex[:12]}"
        now = now_iso()
        title = f"高光标记 {format_hhmm(ts)}"
        with _connect() as conn:
            conn.execute(
                """
                INSERT INTO tasks (
                    id, kind, status, chunk_id, title, source_url, source_app,
                    author, platform, transcript, audio_path, duration_sec,
                    saved_silence_sec, is_highlight, highlight_note, device_name,
                    date_str, created_at, updated_at, metadata_json, error
                ) VALUES (?, 'highlight', 'done', NULL, ?, NULL, NULL, NULL, NULL, ?, NULL, 0.0, 0.0, 1, ?, '', ?, ?, ?, '{}', NULL)
                """,
                (task_id, title, note or "", note or "", date_str, ts, now),
            )
            row = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            return _row_to_task(row)


def update_task(task_id: str, **fields: Any) -> dict[str, Any] | None:
    """Update task columns and optionally merge metadata dict."""
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            existing = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            if existing is None:
                return None
            metadata_patch = fields.pop("metadata", None)
            if metadata_patch is not None:
                try:
                    cur_meta = json.loads(existing["metadata_json"] or "{}")
                except json.JSONDecodeError:
                    cur_meta = {}
                cur_meta.update(metadata_patch)
                fields["metadata_json"] = json.dumps(cur_meta, ensure_ascii=False)

            fields["updated_at"] = now_iso()
            allowed = {
                "status",
                "title",
                "source_url",
                "author",
                "platform",
                "transcript",
                "duration_sec",
                "saved_silence_sec",
                "is_highlight",
                "highlight_note",
                "metadata_json",
                "updated_at",
                "error",
            }
            assignments = []
            values = []
            for k, v in fields.items():
                if k in allowed:
                    assignments.append(f"{k} = ?")
                    values.append(v)
            if assignments:
                values.append(task_id)
                conn.execute(
                    f"UPDATE tasks SET {', '.join(assignments)} WHERE id = ?",
                    values,
                )
            row = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            return _row_to_task(row) if row is not None else None


def get_task(task_id: str) -> dict[str, Any] | None:
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            row = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            return _row_to_task(row) if row is not None else None


def delete_task(task_id: str) -> dict[str, Any] | None:
    """Delete task row from SQLite and return the deleted task dict if it existed."""
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            row = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            if row is None:
                return None
            conn.execute("DELETE FROM tasks WHERE id = ?", (task_id,))
            return _row_to_task(row)


def list_tasks(date_str: str | None = None, limit: int = 50) -> list[dict[str, Any]]:
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            if date_str:
                rows = conn.execute(
                    "SELECT * FROM tasks WHERE date_str = ? ORDER BY created_at ASC LIMIT ?",
                    (date_str, int(limit)),
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT * FROM tasks ORDER BY created_at DESC LIMIT ?",
                    (int(limit),),
                ).fetchall()
            return [_row_to_task(r) for r in rows]


def get_daily_stats(date_str: str) -> dict[str, Any]:
    tasks = list_tasks(date_str=date_str, limit=5000)
    audio_tasks = [t for t in tasks if t["kind"] == "audio"]
    clip_tasks = [t for t in tasks if t["kind"] == "clip"]
    highlights_count = sum(1 for t in tasks if t["is_highlight"] or t["kind"] == "highlight")
    speech_sec = round(sum(t["duration_sec"] for t in audio_tasks), 2)
    saved_silence_sec = round(sum(t["saved_silence_sec"] for t in audio_tasks), 2)
    return {
        "audio_chunks": len(audio_tasks),
        "speech_sec": speech_sec,
        "saved_silence_sec": saved_silence_sec,
        "clips_count": len(clip_tasks),
        "highlights_count": highlights_count,
    }


def save_daily_summary(
    *,
    date_str: str,
    summary_markdown: str,
    used_llm: bool,
    llm_backend: str,
    written_paths: list[str],
    summary_structured: dict[str, Any] | None = None,
) -> None:
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            conn.execute(
                """
                INSERT INTO daily_summaries (
                    date_str, summary_markdown, used_llm, llm_backend, written_paths_json, summary_structured_json, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(date_str) DO UPDATE SET
                    summary_markdown = excluded.summary_markdown,
                    used_llm = excluded.used_llm,
                    llm_backend = excluded.llm_backend,
                    written_paths_json = excluded.written_paths_json,
                    summary_structured_json = excluded.summary_structured_json,
                    updated_at = excluded.updated_at
                """,
                (
                    date_str,
                    summary_markdown,
                    1 if used_llm else 0,
                    llm_backend,
                    json.dumps(written_paths, ensure_ascii=False),
                    json.dumps(summary_structured or {}, ensure_ascii=False),
                    now_iso(),
                ),
            )


def get_daily_summary(date_str: str) -> dict[str, Any] | None:
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            row = conn.execute(
                "SELECT * FROM daily_summaries WHERE date_str = ?", (date_str,)
            ).fetchone()
            if row is None:
                return None
            try:
                paths = json.loads(row["written_paths_json"] or "[]")
            except json.JSONDecodeError:
                paths = []
            try:
                structured = json.loads(row["summary_structured_json"] or "{}")
            except (json.JSONDecodeError, KeyError, IndexError):
                structured = {}
            return {
                "date": row["date_str"],
                "summary_markdown": row["summary_markdown"],
                "used_llm": bool(row["used_llm"]),
                "llm_backend": row["llm_backend"],
                "written_paths": paths,
                "summary_structured": structured if isinstance(structured, dict) else {},
                "updated_at": row["updated_at"],
            }


def delete_daily_summary(date_str: str) -> None:
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            conn.execute("DELETE FROM daily_summaries WHERE date_str = ?", (date_str,))
