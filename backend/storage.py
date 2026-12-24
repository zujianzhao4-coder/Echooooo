"""SQLite persistence layer for EchoBean tasks, idempotency, and daily summaries."""

from __future__ import annotations

import contextlib
import json
import re
import sqlite3
import threading
import uuid
from collections.abc import Iterator
from datetime import datetime
from pathlib import Path
from typing import Any

from backend.config import get_data_dir

_DB_LOCK = threading.RLock()
_INITIALIZED_DBS: set[str] = set()
_FTS5_AVAILABLE: dict[str, bool] = {}
_TRAILING_Z_RE = re.compile(r"[zZ]$")
_FTS_TOKEN_RE = re.compile(r"[A-Za-z0-9_\u4e00-\u9fff]+")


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


_STRICT_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


def _is_valid_ymd(candidate: str) -> bool:
    if not _STRICT_DATE_RE.fullmatch(candidate):
        return False
    try:
        datetime.strptime(candidate, "%Y-%m-%d")
        return True
    except ValueError:
        return False


def parse_date_str(iso_ts: str | None) -> str:
    """Extract YYYY-MM-DD in local time from an ISO-8601 timestamp, or today."""
    if not iso_ts:
        return datetime.now().astimezone().strftime("%Y-%m-%d")
    raw = iso_ts.strip()
    if _is_valid_ymd(raw):
        return raw
    dt = _parse_iso_to_local(raw)
    if dt is not None:
        return dt.strftime("%Y-%m-%d")
    if len(raw) >= 10 and _is_valid_ymd(raw[:10]):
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


def _db_key(db_path: Path | None = None) -> str:
    target = db_path or get_db_path()
    try:
        return str(target.resolve())
    except OSError:
        return str(target)


@contextlib.contextmanager
def _connect(
    db_path: Path | None = None,
    *,
    isolation_level: str | None = "",
) -> Iterator[sqlite3.Connection]:
    target = db_path or get_db_path()
    target.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(
        str(target),
        timeout=30.0,
        isolation_level=isolation_level,
        check_same_thread=False,
    )
    conn.row_factory = sqlite3.Row
    try:
        conn.execute("PRAGMA busy_timeout=10000;")
        conn.execute("PRAGMA journal_mode=WAL;")
        conn.execute("PRAGMA foreign_keys=ON;")
        yield conn
        if conn.in_transaction:
            conn.commit()
    except BaseException:
        if conn.in_transaction:
            try:
                conn.rollback()
            except sqlite3.Error:
                pass
        raise
    finally:
        conn.close()


def _sync_task_fts_row(conn: sqlite3.Connection, row: sqlite3.Row | dict[str, Any], db_key: str) -> None:
    if not _FTS5_AVAILABLE.get(db_key, False):
        return
    try:
        task_id = str(row["id"])
        transcript_text = str(row["transcript"] or "")
        try:
            meta_raw = row["metadata_json"] if "metadata_json" in row.keys() else "{}"  # type: ignore[union-attr]
        except Exception:
            meta_raw = "{}"
        if isinstance(meta_raw, str) and meta_raw:
            try:
                meta_obj = json.loads(meta_raw)
                polished = str(meta_obj.get("polished_transcript") or "").strip() if isinstance(meta_obj, dict) else ""
                if polished and polished != transcript_text.strip():
                    transcript_text = f"{transcript_text}\n{polished}".strip()
            except json.JSONDecodeError:
                pass
        conn.execute("DELETE FROM tasks_fts WHERE task_id = ?", (task_id,))
        conn.execute(
            "INSERT INTO tasks_fts (task_id, title, transcript, platform, source_url) VALUES (?, ?, ?, ?, ?)",
            (
                task_id,
                str(row["title"] or ""),
                transcript_text,
                str(row["platform"] or ""),
                str(row["source_url"] or ""),
            ),
        )
    except sqlite3.OperationalError as exc:
        msg = str(exc).lower()
        if "no such table" in msg or "no such module" in msg:
            _FTS5_AVAILABLE[db_key] = False


def _delete_task_fts_row(conn: sqlite3.Connection, task_id: str, db_key: str) -> None:
    if not _FTS5_AVAILABLE.get(db_key, False):
        return
    try:
        conn.execute("DELETE FROM tasks_fts WHERE task_id = ?", (task_id,))
    except sqlite3.OperationalError as exc:
        msg = str(exc).lower()
        if "no such table" in msg or "no such module" in msg:
            _FTS5_AVAILABLE[db_key] = False


def reset_init_cache() -> None:
    with _DB_LOCK:
        _INITIALIZED_DBS.clear()
        _FTS5_AVAILABLE.clear()


def init_db(db_path: Path | None = None) -> None:
    """Initialize SQLite schema once per DB path (including FTS5 & daily_todo_states)."""
    target = db_path or get_db_path()
    key = _db_key(target)
    with _DB_LOCK:
        if key in _INITIALIZED_DBS and target.is_file():
            return
        with _connect(target) as conn:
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

                CREATE TABLE IF NOT EXISTS daily_todo_states (
                    date_str TEXT NOT NULL,
                    todo_key TEXT NOT NULL,
                    completed INTEGER NOT NULL DEFAULT 0,
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY (date_str, todo_key)
                );

                CREATE TABLE IF NOT EXISTS devices (
                    device_id TEXT PRIMARY KEY,
                    vendor TEXT NOT NULL,
                    device_name TEXT NOT NULL,
                    firmware_version TEXT NOT NULL DEFAULT '',
                    battery_pct INTEGER,
                    storage_free_mb REAL,
                    transport TEXT NOT NULL DEFAULT 'wifi',
                    ip_address TEXT NOT NULL DEFAULT '',
                    chunks_ingested INTEGER NOT NULL DEFAULT 0,
                    last_seen_at TEXT NOT NULL,
                    last_sync_at TEXT,
                    metadata_json TEXT NOT NULL DEFAULT '{}'
                );
                CREATE INDEX IF NOT EXISTS idx_devices_last_seen ON devices(last_seen_at);

                CREATE TABLE IF NOT EXISTS watch_folder_seen (
                    file_sha256 TEXT PRIMARY KEY,
                    file_path TEXT NOT NULL,
                    file_size INTEGER NOT NULL DEFAULT 0,
                    mtime_ns INTEGER NOT NULL DEFAULT 0,
                    chunk_id TEXT NOT NULL,
                    task_id TEXT NOT NULL DEFAULT '',
                    processed_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_watch_seen_chunk ON watch_folder_seen(chunk_id);

                CREATE TABLE IF NOT EXISTS sessions (
                    session_id TEXT PRIMARY KEY,
                    title TEXT NOT NULL DEFAULT '',
                    summary TEXT NOT NULL DEFAULT '',
                    chapters_json TEXT NOT NULL DEFAULT '[]',
                    topics_json TEXT NOT NULL DEFAULT '[]',
                    todos_json TEXT NOT NULL DEFAULT '[]',
                    todo_states_json TEXT NOT NULL DEFAULT '{}',
                    used_llm INTEGER NOT NULL DEFAULT 0,
                    llm_backend TEXT NOT NULL DEFAULT '',
                    date_str TEXT NOT NULL DEFAULT '',
                    updated_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_sessions_date ON sessions(date_str, updated_at);

                CREATE TABLE IF NOT EXISTS glossary_terms (
                    id TEXT PRIMARY KEY,
                    canonical TEXT NOT NULL UNIQUE,
                    aliases_json TEXT NOT NULL DEFAULT '[]',
                    category TEXT NOT NULL DEFAULT '',
                    note TEXT NOT NULL DEFAULT '',
                    source TEXT NOT NULL DEFAULT 'manual',
                    approved INTEGER NOT NULL DEFAULT 1,
                    hit_count INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_glossary_approved ON glossary_terms(approved, canonical);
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

            try:
                conn.execute(
                    """
                    CREATE VIRTUAL TABLE IF NOT EXISTS tasks_fts USING fts5(
                        task_id UNINDEXED,
                        title,
                        transcript,
                        platform,
                        source_url,
                        tokenize='unicode61'
                    )
                    """
                )
                _FTS5_AVAILABLE[key] = True
                missing_rows = conn.execute(
                    """
                    SELECT t.id, t.title, t.transcript, t.platform, t.source_url, t.metadata_json
                    FROM tasks t
                    LEFT JOIN tasks_fts f ON f.task_id = t.id
                    WHERE f.task_id IS NULL
                    """
                ).fetchall()
                for row in missing_rows:
                    _sync_task_fts_row(conn, row, key)
            except sqlite3.OperationalError:
                _FTS5_AVAILABLE[key] = False

        _INITIALIZED_DBS.add(key)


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
    status = str(task["status"] or "")
    raw_pct = meta.get("progress_pct")
    if isinstance(raw_pct, (int, float)):
        progress_pct = max(0, min(100, int(raw_pct)))
    elif status == "done":
        progress_pct = 100
    else:
        progress_pct = 0
    stage = str(meta.get("stage") or ("done" if status == "done" else ("error" if status == "error" else status)))
    stage_label = str(meta.get("stage_label") or "")
    insights = meta.get("insights") if isinstance(meta.get("insights"), dict) else None
    tags = meta.get("tags") if isinstance(meta.get("tags"), list) else []
    is_hl = bool(task["is_highlight"])
    raw_seq = meta.get("seq")
    seq_val: int | None = None
    if isinstance(raw_seq, int) and not isinstance(raw_seq, bool):
        seq_val = raw_seq
    elif isinstance(raw_seq, str) and raw_seq.strip().lstrip("-").isdigit():
        seq_val = int(raw_seq.strip())
    polish_diff_terms = meta.get("polish_diff_terms") if isinstance(meta.get("polish_diff_terms"), list) else []
    return {
        "id": task["id"],
        "kind": task["kind"],
        "status": status,
        "title": task["title"],
        "local_hhmm": format_hhmm(task.get("created_at")),
        "source_url": task["source_url"],
        "author": task["author"],
        "platform": task.get("platform"),
        "transcript": task["transcript"],
        "polished_transcript": str(meta.get("polished_transcript") or ""),
        "polish_model": str(meta.get("polish_model") or ""),
        "polished_at": str(meta.get("polished_at") or ""),
        "polish_diff_terms": polish_diff_terms,
        "duration_sec": task["duration_sec"],
        "saved_silence_sec": task["saved_silence_sec"],
        "is_highlight": is_hl,
        "highlighted": is_hl,
        "highlight_note": task["highlight_note"],
        "has_audio": has_audio,
        "audio_url": f"/api/segments/{task['id']}/audio" if has_audio else None,
        "asr_engine": meta.get("asr_engine"),
        "session_id": meta.get("session_id") or "",
        "session_label": meta.get("session_label") or "",
        "seq": seq_val,
        "device_type": meta.get("device_type") or (task.get("device_name") or ""),
        "device_id": meta.get("device_id") or "",
        "hardware_file_id": meta.get("hardware_file_id") or "",
        "capture_mode": meta.get("capture_mode") or "",
        "stage": stage,
        "stage_label": stage_label,
        "progress_pct": progress_pct,
        "cover_url": str(meta.get("cover_url") or ""),
        "publish_date": str(meta.get("publish_date") or ""),
        "description": str(meta.get("description") or ""),
        "clip_error_code": str(meta.get("clip_error_code") or ""),
        "text_quality": str(meta.get("text_quality") or ""),
        "track": str(meta.get("track") or ""),
        "webview_request_id": str(meta.get("webview_request_id") or ""),
        "webview_url": str(meta.get("webview_url") or ""),
        "tags": tags,
        "insights": insights,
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
    title_override: str = "",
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
            clean_title = (title_override or "").strip()
            if not clean_title and isinstance(metadata_extra, dict):
                clean_title = str(metadata_extra.get("title_override") or "").strip()
            title = clean_title or f"语音切片 {format_hhmm(ts)}"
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
            if row is not None:
                _sync_task_fts_row(conn, row, _db_key())
            return _row_to_task(row), False


def create_clip_task(
    *,
    url: str,
    source_app: str,
    note: str,
    clipped_at: str | None = None,
    title: str = "",
    author: str = "",
    platform: str = "",
    chunk_id: str | None = None,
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
        eff_chunk_id = (chunk_id or "").strip() or None
        with _connect() as conn:
            if eff_chunk_id is not None:
                existing = conn.execute(
                    "SELECT * FROM tasks WHERE chunk_id = ?", (eff_chunk_id,)
                ).fetchone()
                if existing is not None:
                    return _row_to_task(existing)
            conn.execute(
                """
                INSERT INTO tasks (
                    id, kind, status, chunk_id, title, source_url, source_app,
                    author, platform, transcript, audio_path, duration_sec,
                    saved_silence_sec, is_highlight, highlight_note, device_name,
                    date_str, created_at, updated_at, metadata_json, error
                ) VALUES (?, 'clip', 'queued', ?, ?, ?, ?, ?, ?, '', NULL, 0.0, 0.0, 0, ?, '', ?, ?, ?, ?, NULL)
                """,
                (
                    task_id,
                    eff_chunk_id,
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
            if row is not None:
                _sync_task_fts_row(conn, row, _db_key())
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
            if row is not None:
                _sync_task_fts_row(conn, row, _db_key())
            return _row_to_task(row)


def create_simulated_audio_task(
    *,
    device_id: str,
    device_name: str,
    vendor: str,
    transcript: str,
    duration_sec: float = 6.0,
    source_app: str = "hardware_sim",
    recorded_at: str | None = None,
    metadata_extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Insert a completed simulated hardware audio task without needing Whisper/ASR."""
    init_db()
    with _DB_LOCK:
        ts = _normalize_local_iso(recorded_at)
        date_str = parse_date_str(ts)
        task_id = f"audio_{uuid.uuid4().hex[:12]}"
        chunk_id = f"sim_{device_id}_{uuid.uuid4().hex[:10]}"
        title = f"硬件自检 {format_hhmm(ts)}"
        now = now_iso()
        clean_vendor = _normalize_vendor(vendor, device_id)
        clean_source = (source_app or clean_vendor or "hardware_sim").strip() or "hardware_sim"
        meta: dict[str, Any] = {
            "simulated": True,
            "vendor": clean_vendor,
            "device_type": clean_vendor,
            "device_id": device_id,
            "device_name": device_name,
            "asr_engine": "hardware-sim",
        }
        if metadata_extra:
            meta.update({k: v for k, v in metadata_extra.items() if v is not None})
        with _connect() as conn:
            conn.execute(
                """
                INSERT INTO tasks (
                    id, kind, status, chunk_id, title, source_url, source_app,
                    author, platform, transcript, audio_path, duration_sec,
                    saved_silence_sec, is_highlight, highlight_note, device_name,
                    date_str, created_at, updated_at, metadata_json, error
                ) VALUES (?, 'audio', 'done', ?, ?, NULL, ?, NULL, ?, ?, NULL, ?, 0.0, 0, '', ?, ?, ?, ?, ?, NULL)
                """,
                (
                    task_id,
                    chunk_id,
                    title,
                    clean_source,
                    clean_vendor,
                    transcript,
                    float(duration_sec),
                    device_name or device_id,
                    date_str,
                    ts,
                    now,
                    json.dumps(meta, ensure_ascii=False),
                ),
            )
            row = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            if row is not None:
                _sync_task_fts_row(conn, row, _db_key())
            return _row_to_task(row)


def update_task(task_id: str, *, db_path: Path | None = None, **fields: Any) -> dict[str, Any] | None:
    """Update task columns and optionally merge metadata dict."""
    init_db(db_path)
    key = _db_key(db_path)
    with _DB_LOCK:
        with _connect(db_path) as conn:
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
            if row is not None:
                _sync_task_fts_row(conn, row, key)
            return _row_to_task(row) if row is not None else None


def update_task_metadata(task_id: str, patch: dict[str, Any]) -> dict[str, Any] | None:
    """Merge a metadata dictionary patch into a task atomically."""
    if not isinstance(patch, dict):
        return get_task(task_id)
    return update_task(task_id, metadata=patch)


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
            _delete_task_fts_row(conn, task_id, _db_key())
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


def get_daily_stats(
    date_str: str,
    *,
    tasks: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    eff_tasks = tasks if tasks is not None else list_tasks(date_str=date_str, limit=5000)
    audio_tasks = [t for t in eff_tasks if t["kind"] == "audio"]
    clip_tasks = [t for t in eff_tasks if t["kind"] == "clip"]
    highlights_count = sum(1 for t in eff_tasks if t["is_highlight"] or t["kind"] == "highlight")
    speech_sec = round(sum(t["duration_sec"] for t in audio_tasks), 2)
    saved_silence_sec = round(sum(t["saved_silence_sec"] for t in audio_tasks), 2)
    return {
        "audio_chunks": len(audio_tasks),
        "speech_sec": speech_sec,
        "saved_silence_sec": saved_silence_sec,
        "clips_count": len(clip_tasks),
        "highlights_count": highlights_count,
    }


def list_tasks_since(start_str: str, limit: int = 3000) -> list[dict[str, Any]]:
    """Return tasks on or after start_str (YYYY-MM-DD), newest first."""
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            rows = conn.execute(
                """
                SELECT * FROM tasks
                WHERE date_str >= ?
                ORDER BY date_str DESC, created_at DESC
                LIMIT ?
                """,
                (start_str, int(limit)),
            ).fetchall()
            return [_row_to_task(r) for r in rows]


def list_tasks_by_statuses(
    statuses: tuple[str, ...] | list[str],
    *,
    db_path: Path | None = None,
) -> list[dict[str, Any]]:
    """Return all tasks whose status is in the provided list."""
    clean = [s.strip() for s in statuses if s and s.strip()]
    if not clean:
        return []
    init_db(db_path)
    placeholders = ", ".join("?" for _ in clean)
    with _DB_LOCK:
        with _connect(db_path) as conn:
            rows = conn.execute(
                f"SELECT * FROM tasks WHERE status IN ({placeholders}) ORDER BY created_at ASC",
                clean,
            ).fetchall()
            return [_row_to_task(r) for r in rows]


def list_daily_summaries_since(start_str: str, limit: int = 400) -> list[dict[str, Any]]:
    """Return daily summary records on or after start_str (YYYY-MM-DD), newest first."""
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            rows = conn.execute(
                """
                SELECT date_str, summary_markdown, updated_at
                FROM daily_summaries
                WHERE date_str >= ?
                ORDER BY date_str DESC
                LIMIT ?
                """,
                (start_str, int(limit)),
            ).fetchall()
            return [
                {
                    "date_str": str(r["date_str"]),
                    "summary_markdown": str(r["summary_markdown"] or ""),
                    "updated_at": str(r["updated_at"] or ""),
                }
                for r in rows
            ]


def get_activity_aggregates(start_str: str, end_str: str) -> dict[str, dict[str, Any]]:
    """Aggregate per-day counts, speech_sec, highlights, and clips over [start_str, end_str]."""
    init_db()
    by_date: dict[str, dict[str, Any]] = {}
    with _DB_LOCK:
        with _connect() as conn:
            rows = conn.execute(
                """
                SELECT
                    date_str,
                    COUNT(*) AS total_count,
                    COALESCE(SUM(CASE WHEN kind = 'audio' THEN duration_sec ELSE 0.0 END), 0.0) AS speech_sec,
                    COALESCE(SUM(CASE WHEN is_highlight = 1 OR kind = 'highlight' THEN 1 ELSE 0 END), 0) AS highlights,
                    COALESCE(SUM(CASE WHEN kind = 'clip' THEN 1 ELSE 0 END), 0) AS clips
                FROM tasks
                WHERE date_str >= ? AND date_str <= ?
                GROUP BY date_str
                """,
                (start_str, end_str),
            ).fetchall()
            for r in rows:
                by_date[str(r["date_str"])] = {
                    "count": int(r["total_count"] or 0),
                    "speech_sec": round(float(r["speech_sec"] or 0.0), 2),
                    "highlights": int(r["highlights"] or 0),
                    "clips": int(r["clips"] or 0),
                }
    return by_date


_MAX_SEARCH_QUERY_CHARS = 512
_MAX_SEARCH_TOKEN_CHARS = 64


def _sanitize_search_query(query: str) -> str:
    """Strip NUL/control characters and clamp query length to prevent SQLite LIKE/FTS5 errors."""
    raw = (query or "").replace("\x00", " ")
    cleaned = "".join(ch if ord(ch) >= 32 else " " for ch in raw).strip()
    return cleaned[:_MAX_SEARCH_QUERY_CHARS]


def _escape_like_pattern(term: str) -> str:
    escaped = term.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
    return f"%{escaped}%"


def _build_fts_match_expr(query: str) -> str:
    clean = _sanitize_search_query(query)
    tokens = _FTS_TOKEN_RE.findall(clean)
    if not tokens:
        return ""
    escaped: list[str] = []
    for tok in tokens[:12]:
        safe_tok = tok.replace('"', "")[:_MAX_SEARCH_TOKEN_CHARS]
        if safe_tok:
            escaped.append(f'"{safe_tok}"')
    if not escaped:
        return ""
    return " OR ".join(escaped)


def search_tasks_fts(
    query: str,
    limit: int = 30,
    *,
    date_from: str | None = None,
) -> list[dict[str, Any]]:
    """Search tasks using SQLite FTS5 (BM25 ranked) with safe ESCAPE-guarded LIKE fallback."""
    clean_q = _sanitize_search_query(query)
    if not clean_q:
        return []
    init_db()
    key = _db_key()
    eff_limit = max(1, min(200, int(limit)))
    results: list[dict[str, Any]] = []
    seen_ids: set[str] = set()

    with _DB_LOCK:
        with _connect() as conn:
            if _FTS5_AVAILABLE.get(key, False):
                fts_expr = _build_fts_match_expr(clean_q)
                if fts_expr:
                    try:
                        if date_from:
                            rows = conn.execute(
                                """
                                SELECT t.*
                                FROM tasks_fts f
                                JOIN tasks t ON t.id = f.task_id
                                WHERE tasks_fts MATCH ? AND t.date_str >= ?
                                ORDER BY bm25(tasks_fts), t.created_at DESC
                                LIMIT ?
                                """,
                                (fts_expr, date_from, eff_limit),
                            ).fetchall()
                        else:
                            rows = conn.execute(
                                """
                                SELECT t.*
                                FROM tasks_fts f
                                JOIN tasks t ON t.id = f.task_id
                                WHERE tasks_fts MATCH ?
                                ORDER BY bm25(tasks_fts), t.created_at DESC
                                LIMIT ?
                                """,
                                (fts_expr, eff_limit),
                            ).fetchall()
                        for r in rows:
                            tid = str(r["id"])
                            if tid not in seen_ids:
                                seen_ids.add(tid)
                                results.append(_row_to_task(r))
                    except sqlite3.OperationalError:
                        pass

            if len(results) < eff_limit:
                extracted_terms = [
                    t[:_MAX_SEARCH_TOKEN_CHARS]
                    for t in _FTS_TOKEN_RE.findall(clean_q)
                    if len(t) >= 2
                ]
                terms = extracted_terms[:6] if extracted_terms else [clean_q[:_MAX_SEARCH_TOKEN_CHARS]]
                clauses = []
                params: list[Any] = []
                for term in terms:
                    like_pat = _escape_like_pattern(term)
                    clauses.append(
                        "(title LIKE ? ESCAPE '\\' OR transcript LIKE ? ESCAPE '\\' "
                        "OR highlight_note LIKE ? ESCAPE '\\' OR COALESCE(platform, '') LIKE ? ESCAPE '\\' "
                        "OR COALESCE(source_url, '') LIKE ? ESCAPE '\\')"
                    )
                    params.extend([like_pat, like_pat, like_pat, like_pat, like_pat])
                where_sql = "(" + " OR ".join(clauses) + ")"
                if date_from:
                    where_sql = f"date_str >= ? AND {where_sql}"
                    params.insert(0, date_from)
                params.append(eff_limit)
                try:
                    rows = conn.execute(
                        f"SELECT * FROM tasks WHERE {where_sql} ORDER BY created_at DESC LIMIT ?",
                        params,
                    ).fetchall()
                except sqlite3.OperationalError:
                    rows = []
                for r in rows:
                    tid = str(r["id"])
                    if tid not in seen_ids:
                        seen_ids.add(tid)
                        results.append(_row_to_task(r))
                        if len(results) >= eff_limit:
                            break

    return results[:eff_limit]


def get_todo_states(date_str: str) -> dict[str, bool]:
    """Return persisted {todo_key: completed} map for a given YYYY-MM-DD date."""
    clean_date = parse_date_str(date_str)
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            rows = conn.execute(
                "SELECT todo_key, completed FROM daily_todo_states WHERE date_str = ?",
                (clean_date,),
            ).fetchall()
            return {str(r["todo_key"]): bool(r["completed"]) for r in rows}


def set_todo_states(date_str: str, updates: dict[str, bool]) -> dict[str, bool]:
    """Persist one or more todo checkbox states for a date and return the full map."""
    clean_date = parse_date_str(date_str)
    init_db()
    now = now_iso()
    with _DB_LOCK:
        with _connect() as conn:
            for key, completed in (updates or {}).items():
                clean_key = str(key or "").strip()
                if not clean_key:
                    continue
                conn.execute(
                    """
                    INSERT INTO daily_todo_states (date_str, todo_key, completed, updated_at)
                    VALUES (?, ?, ?, ?)
                    ON CONFLICT(date_str, todo_key) DO UPDATE SET
                        completed = excluded.completed,
                        updated_at = excluded.updated_at
                    """,
                    (clean_date, clean_key, 1 if completed else 0, now),
                )
            rows = conn.execute(
                "SELECT todo_key, completed FROM daily_todo_states WHERE date_str = ?",
                (clean_date,),
            ).fetchall()
            return {str(r["todo_key"]): bool(r["completed"]) for r in rows}


def vacuum_db(db_path: Path | None = None) -> None:
    """Compact SQLite database and truncate WAL file safely."""
    init_db(db_path)
    with _DB_LOCK:
        with _connect(db_path, isolation_level=None) as conn:
            conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
            conn.execute("VACUUM;")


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


def create_webhook_note_task(
    *,
    title: str,
    transcript: str,
    source_app: str = "webhook",
    url: str = "",
    note: str = "",
    device_id: str = "",
    recorded_at: str | None = None,
    metadata_extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Create an immediate done clip/note task from an external webhook text payload."""
    init_db()
    with _DB_LOCK:
        ts = _normalize_local_iso(recorded_at)
        date_str = parse_date_str(ts)
        task_id = f"clip_{uuid.uuid4().hex[:12]}"
        now = now_iso()
        clean_source = (source_app or "webhook").strip() or "webhook"
        eff_title = (title or "").strip() or f"外部推送笔记 {format_hhmm(ts)}"
        meta: dict[str, Any] = {
            "clip_id": uuid.uuid4().hex[:12],
            "note": note or "",
            "device_type": clean_source,
            "device_id": device_id or "",
        }
        if metadata_extra:
            meta.update({k: v for k, v in metadata_extra.items() if v is not None})
        with _connect() as conn:
            conn.execute(
                """
                INSERT INTO tasks (
                    id, kind, status, chunk_id, title, source_url, source_app,
                    author, platform, transcript, audio_path, duration_sec,
                    saved_silence_sec, is_highlight, highlight_note, device_name,
                    date_str, created_at, updated_at, metadata_json, error
                ) VALUES (?, 'clip', 'done', NULL, ?, ?, ?, NULL, ?, ?, NULL, 0.0, 0.0, 0, ?, ?, ?, ?, ?, ?, NULL)
                """,
                (
                    task_id,
                    eff_title,
                    url.strip() or None,
                    clean_source,
                    clean_source,
                    transcript,
                    note or "",
                    device_id or clean_source,
                    date_str,
                    ts,
                    now,
                    json.dumps(meta, ensure_ascii=False),
                ),
            )
            row = conn.execute("SELECT * FROM tasks WHERE id = ?", (task_id,)).fetchone()
            if row is not None:
                _sync_task_fts_row(conn, row, _db_key())
            return _row_to_task(row)


def has_chunk_id(chunk_id: str) -> bool:
    """Return True if a task with this chunk_id already exists in SQLite."""
    clean = chunk_id.strip()
    if not clean:
        return False
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            row = conn.execute("SELECT 1 FROM tasks WHERE chunk_id = ?", (clean,)).fetchone()
            return row is not None


def is_watch_file_seen(file_sha256: str) -> bool:
    """Return True if a watch-folder file SHA-256 has already been processed."""
    clean = file_sha256.strip().lower()
    if not clean:
        return False
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            row = conn.execute(
                "SELECT 1 FROM watch_folder_seen WHERE file_sha256 = ?",
                (clean,),
            ).fetchone()
            return row is not None


def is_watch_file_stat_seen(file_path: str, file_size: int, mtime_ns: int) -> bool:
    """Fast-path check whether an unchanged file (path, size, mtime_ns) is already seen."""
    clean_path = (file_path or "").strip()
    if not clean_path or file_size <= 0:
        return False
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            row = conn.execute(
                "SELECT 1 FROM watch_folder_seen WHERE file_path = ? AND file_size = ? AND mtime_ns = ? LIMIT 1",
                (clean_path, int(file_size), int(mtime_ns)),
            ).fetchone()
            return row is not None


def mark_watch_file_seen(
    *,
    file_sha256: str,
    file_path: str,
    file_size: int,
    mtime_ns: int,
    chunk_id: str,
    task_id: str = "",
) -> None:
    """Record a processed watch-folder file SHA-256 so it is never re-ingested."""
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            conn.execute(
                """
                INSERT INTO watch_folder_seen (
                    file_sha256, file_path, file_size, mtime_ns, chunk_id, task_id, processed_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(file_sha256) DO UPDATE SET
                    file_path = excluded.file_path,
                    file_size = excluded.file_size,
                    mtime_ns = excluded.mtime_ns,
                    chunk_id = excluded.chunk_id,
                    task_id = CASE WHEN excluded.task_id != '' THEN excluded.task_id ELSE watch_folder_seen.task_id END,
                    processed_at = excluded.processed_at
                """,
                (
                    file_sha256.strip().lower(),
                    file_path,
                    int(file_size),
                    int(mtime_ns),
                    chunk_id,
                    task_id,
                    now_iso(),
                ),
            )


def count_watch_folder_seen() -> int:
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            row = conn.execute("SELECT COUNT(*) AS cnt FROM watch_folder_seen").fetchone()
            return int(row["cnt"]) if row is not None else 0


_VALID_VENDORS = ("esp32", "omi", "plaud", "folotoy", "watch_folder", "ios", "generic")
_VALID_TRANSPORTS = ("wifi", "ble_relay", "usb", "folder")


def _normalize_vendor(vendor: str | None, device_id: str = "") -> str:
    raw = (vendor or "").strip().lower()
    if raw:
        clean = re.sub(r"[^a-z0-9_-]+", "", raw)
        aliases = {"custom": "generic", "other": "generic", "unknown": "generic", "watch": "watch_folder"}
        clean = aliases.get(clean, clean)
        if clean in _VALID_VENDORS:
            return clean
        if "esp32" in clean:
            return "esp32"
        if "plaud" in clean:
            return "plaud"
        if "omi" in clean:
            return "omi"
        if "folotoy" in clean or "passport" in clean:
            return "folotoy"
        return clean or "generic"
    dev_low = device_id.strip().lower()
    if "plaud" in dev_low:
        return "plaud"
    if "esp32" in dev_low:
        return "esp32"
    if "omi" in dev_low:
        return "omi"
    if "folotoy" in dev_low or "passport" in dev_low:
        return "folotoy"
    if "watch" in dev_low:
        return "watch_folder"
    if "iphone" in dev_low or "ios" in dev_low:
        return "ios"
    return "generic"


def _normalize_transport(transport: str | None, vendor: str = "generic") -> str:
    raw = (transport or "").strip().lower()
    if raw:
        clean = re.sub(r"[^a-z0-9_-]+", "", raw)
        aliases = {"ble": "ble_relay", "watch_folder": "folder"}
        clean = aliases.get(clean, clean)
        if clean in _VALID_TRANSPORTS:
            return clean
        return clean or ("folder" if vendor == "watch_folder" else "wifi")
    if vendor == "watch_folder":
        return "folder"
    if vendor == "omi":
        return "ble_relay"
    return "wifi"


def _is_device_online(last_seen_at: str | None, online_window_sec: int = 180) -> bool:
    dt = _parse_iso_to_local(last_seen_at)
    if dt is None:
        return False
    delta_sec = (datetime.now().astimezone() - dt).total_seconds()
    return delta_sec <= max(1, int(online_window_sec))


def _row_to_device(row: sqlite3.Row, *, online_window_sec: int = 180) -> dict[str, Any]:
    try:
        meta = json.loads(row["metadata_json"] or "{}")
    except json.JSONDecodeError:
        meta = {}
    last_seen = _normalize_local_iso(row["last_seen_at"])
    last_sync = _normalize_local_iso(row["last_sync_at"]) if row["last_sync_at"] else None
    return {
        "device_id": row["device_id"],
        "vendor": row["vendor"],
        "device_name": row["device_name"],
        "firmware_version": row["firmware_version"] or "",
        "battery_pct": row["battery_pct"],
        "storage_free_mb": float(row["storage_free_mb"]) if row["storage_free_mb"] is not None else None,
        "transport": row["transport"],
        "ip_address": row["ip_address"] or "",
        "chunks_ingested": int(row["chunks_ingested"] or 0),
        "last_seen_at": last_seen,
        "last_sync_at": last_sync,
        "online": _is_device_online(last_seen, online_window_sec=online_window_sec),
        "metadata": meta if isinstance(meta, dict) else {},
    }


def upsert_device(
    device_id: str,
    *,
    vendor: str | None = None,
    device_name: str | None = None,
    firmware_version: str | None = None,
    battery_pct: int | None = None,
    storage_free_mb: float | None = None,
    transport: str | None = None,
    ip_address: str | None = None,
    last_seen_at: str | None = None,
    last_sync_at: str | None = None,
    metadata: dict[str, Any] | None = None,
    online_window_sec: int = 180,
) -> dict[str, Any]:
    """Register or update a hardware device record."""
    clean_id = device_id.strip()
    if not clean_id:
        raise ValueError("device_id is required")
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            existing = conn.execute(
                "SELECT * FROM devices WHERE device_id = ?", (clean_id,)
            ).fetchone()
            eff_seen = _normalize_local_iso(last_seen_at) if last_seen_at else now_iso()
            eff_sync = _normalize_local_iso(last_sync_at) if last_sync_at else None
            eff_batt = max(0, min(100, int(battery_pct))) if battery_pct is not None else None
            eff_storage = max(0.0, float(storage_free_mb)) if storage_free_mb is not None else None

            if existing is None:
                eff_vendor = _normalize_vendor(vendor, clean_id)
                eff_name = (device_name or "").strip() or clean_id
                eff_fw = (firmware_version or "").strip()
                eff_transport = _normalize_transport(transport, eff_vendor)
                eff_ip = (ip_address or "").strip()
                eff_meta = dict(metadata) if isinstance(metadata, dict) else {}
                conn.execute(
                    """
                    INSERT INTO devices (
                        device_id, vendor, device_name, firmware_version, battery_pct,
                        storage_free_mb, transport, ip_address, chunks_ingested,
                        last_seen_at, last_sync_at, metadata_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?)
                    """,
                    (
                        clean_id,
                        eff_vendor,
                        eff_name,
                        eff_fw,
                        eff_batt,
                        eff_storage,
                        eff_transport,
                        eff_ip,
                        eff_seen,
                        eff_sync,
                        json.dumps(eff_meta, ensure_ascii=False),
                    ),
                )
            else:
                eff_vendor = _normalize_vendor(vendor, clean_id) if (vendor and vendor.strip()) else existing["vendor"]
                eff_name = (device_name or "").strip() or existing["device_name"]
                eff_fw = (
                    firmware_version.strip()
                    if firmware_version is not None and firmware_version.strip()
                    else existing["firmware_version"]
                )
                eff_transport = (
                    _normalize_transport(transport, eff_vendor)
                    if (transport and transport.strip())
                    else existing["transport"]
                )
                eff_ip = (
                    ip_address.strip()
                    if ip_address is not None and ip_address.strip()
                    else existing["ip_address"]
                )
                if eff_batt is None:
                    eff_batt = existing["battery_pct"]
                if eff_storage is None:
                    eff_storage = existing["storage_free_mb"]
                if eff_sync is None:
                    eff_sync = existing["last_sync_at"]
                try:
                    cur_meta = json.loads(existing["metadata_json"] or "{}")
                    if not isinstance(cur_meta, dict):
                        cur_meta = {}
                except json.JSONDecodeError:
                    cur_meta = {}
                if isinstance(metadata, dict):
                    cur_meta.update(metadata)
                conn.execute(
                    """
                    UPDATE devices SET
                        vendor = ?,
                        device_name = ?,
                        firmware_version = ?,
                        battery_pct = ?,
                        storage_free_mb = ?,
                        transport = ?,
                        ip_address = ?,
                        last_seen_at = ?,
                        last_sync_at = ?,
                        metadata_json = ?
                    WHERE device_id = ?
                    """,
                    (
                        eff_vendor,
                        eff_name,
                        eff_fw,
                        eff_batt,
                        eff_storage,
                        eff_transport,
                        eff_ip,
                        eff_seen,
                        eff_sync,
                        json.dumps(cur_meta, ensure_ascii=False),
                        clean_id,
                    ),
                )
            row = conn.execute("SELECT * FROM devices WHERE device_id = ?", (clean_id,)).fetchone()
            return _row_to_device(row, online_window_sec=online_window_sec)


def touch_device_heartbeat(
    device_id: str,
    *,
    battery_pct: int | None = None,
    storage_free_mb: float | None = None,
    firmware_version: str | None = None,
    ip_address: str | None = None,
    transport: str | None = None,
    vendor: str | None = None,
    device_name: str | None = None,
    metadata: dict[str, Any] | None = None,
    online_window_sec: int = 180,
) -> dict[str, Any]:
    """Update device heartbeat metrics & last_seen_at (auto-upserts if unseen)."""
    return upsert_device(
        device_id,
        vendor=vendor,
        device_name=device_name,
        firmware_version=firmware_version,
        battery_pct=battery_pct,
        storage_free_mb=storage_free_mb,
        transport=transport,
        ip_address=ip_address,
        last_seen_at=now_iso(),
        metadata=metadata,
        online_window_sec=online_window_sec,
    )


def record_device_ingest(
    device_id: str,
    *,
    vendor: str | None = None,
    device_name: str | None = None,
    transport: str | None = None,
    firmware_version: str | None = None,
    battery_pct: int | None = None,
    storage_free_mb: float | None = None,
    ip_address: str | None = None,
    increment_chunks: bool = True,
    online_window_sec: int = 180,
) -> dict[str, Any]:
    """Update device card on audio ingestion (auto-upserts, bumps chunks_ingested & last_sync_at)."""
    clean_id = device_id.strip()
    if not clean_id:
        raise ValueError("device_id is required")
    now = now_iso()
    upsert_device(
        clean_id,
        vendor=vendor,
        device_name=device_name,
        firmware_version=firmware_version,
        battery_pct=battery_pct,
        storage_free_mb=storage_free_mb,
        transport=transport,
        ip_address=ip_address,
        last_seen_at=now,
        last_sync_at=now,
        online_window_sec=online_window_sec,
    )
    with _DB_LOCK:
        with _connect() as conn:
            if increment_chunks:
                conn.execute(
                    "UPDATE devices SET chunks_ingested = chunks_ingested + 1, last_seen_at = ?, last_sync_at = ? WHERE device_id = ?",
                    (now, now, clean_id),
                )
            row = conn.execute("SELECT * FROM devices WHERE device_id = ?", (clean_id,)).fetchone()
            return _row_to_device(row, online_window_sec=online_window_sec)


def get_device(device_id: str, *, online_window_sec: int = 180) -> dict[str, Any] | None:
    clean_id = device_id.strip()
    if not clean_id:
        return None
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            row = conn.execute("SELECT * FROM devices WHERE device_id = ?", (clean_id,)).fetchone()
            return _row_to_device(row, online_window_sec=online_window_sec) if row is not None else None


def list_devices(*, online_window_sec: int = 180) -> list[dict[str, Any]]:
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            rows = conn.execute(
                "SELECT * FROM devices ORDER BY last_seen_at DESC, device_id ASC"
            ).fetchall()
            return [_row_to_device(r, online_window_sec=online_window_sec) for r in rows]


# ---------------------------------------------------------------------------
# Sessions & Meeting Rollup Persistence
# ---------------------------------------------------------------------------


def _row_to_session(row: sqlite3.Row) -> dict[str, Any]:
    def _loads_list(raw: Any) -> list[Any]:
        try:
            v = json.loads(raw or "[]")
            return v if isinstance(v, list) else []
        except (json.JSONDecodeError, TypeError):
            return []

    def _loads_dict(raw: Any) -> dict[str, Any]:
        try:
            v = json.loads(raw or "{}")
            return v if isinstance(v, dict) else {}
        except (json.JSONDecodeError, TypeError):
            return {}

    return {
        "session_id": str(row["session_id"]),
        "title": str(row["title"] or ""),
        "summary": str(row["summary"] or ""),
        "chapters": _loads_list(row["chapters_json"]),
        "topics": [str(x) for x in _loads_list(row["topics_json"]) if str(x).strip()],
        "todos": _loads_list(row["todos_json"]),
        "todo_states": {str(k): bool(v) for k, v in _loads_dict(row["todo_states_json"]).items()},
        "used_llm": bool(row["used_llm"]),
        "llm_backend": str(row["llm_backend"] or ""),
        "date_str": str(row["date_str"] or ""),
        "updated_at": str(row["updated_at"] or ""),
    }


def get_session(session_id: str) -> dict[str, Any] | None:
    clean_id = (session_id or "").strip()
    if not clean_id:
        return None
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            row = conn.execute(
                "SELECT * FROM sessions WHERE session_id = ?", (clean_id,)
            ).fetchone()
            return _row_to_session(row) if row is not None else None


def list_sessions(
    *,
    date_str: str | None = None,
    session_ids: list[str] | None = None,
    limit: int = 500,
) -> list[dict[str, Any]]:
    init_db()
    eff_limit = max(1, min(2000, int(limit)))
    with _DB_LOCK:
        with _connect() as conn:
            clauses: list[str] = []
            params: list[Any] = []
            if date_str:
                clauses.append("date_str = ?")
                params.append(parse_date_str(date_str))
            if session_ids is not None:
                clean_ids = [s.strip() for s in session_ids if s and s.strip()]
                if not clean_ids and not date_str:
                    return []
                if clean_ids:
                    placeholders = ",".join("?" for _ in clean_ids)
                    clauses.append(f"session_id IN ({placeholders})")
                    params.extend(clean_ids)
            where_sql = f"WHERE {' OR '.join(clauses)}" if clauses else ""
            params.append(eff_limit)
            rows = conn.execute(
                f"SELECT * FROM sessions {where_sql} ORDER BY updated_at DESC LIMIT ?",
                params,
            ).fetchall()
            return [_row_to_session(r) for r in rows]


def upsert_session(
    session_id: str,
    *,
    title: str | None = None,
    summary: str | None = None,
    chapters: list[dict[str, Any]] | None = None,
    topics: list[str] | None = None,
    todos: list[dict[str, Any]] | None = None,
    todo_states: dict[str, bool] | None = None,
    used_llm: bool | None = None,
    llm_backend: str | None = None,
    date_str: str | None = None,
) -> dict[str, Any]:
    clean_id = (session_id or "").strip()
    if not clean_id:
        raise ValueError("session_id is required")
    init_db()
    now = now_iso()
    with _DB_LOCK:
        with _connect() as conn:
            cur_row = conn.execute(
                "SELECT * FROM sessions WHERE session_id = ?", (clean_id,)
            ).fetchone()
            cur = _row_to_session(cur_row) if cur_row is not None else {}
            eff_title = title.strip() if title is not None else str(cur.get("title") or "")
            eff_summary = summary.strip() if summary is not None else str(cur.get("summary") or "")
            eff_chapters = chapters if chapters is not None else list(cur.get("chapters") or [])
            eff_topics = topics if topics is not None else list(cur.get("topics") or [])
            eff_todos = todos if todos is not None else list(cur.get("todos") or [])
            eff_todo_states = dict(cur.get("todo_states") or {})
            if todo_states is not None:
                for k, v in todo_states.items():
                    ck = str(k or "").strip()
                    if ck:
                        eff_todo_states[ck] = bool(v)
            eff_used_llm = bool(used_llm) if used_llm is not None else bool(cur.get("used_llm") or False)
            eff_backend = llm_backend.strip() if llm_backend is not None else str(cur.get("llm_backend") or "")
            eff_date = parse_date_str(date_str) if date_str else str(cur.get("date_str") or "")
            conn.execute(
                """
                INSERT INTO sessions (
                    session_id, title, summary, chapters_json, topics_json, todos_json,
                    todo_states_json, used_llm, llm_backend, date_str, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_id) DO UPDATE SET
                    title = excluded.title,
                    summary = excluded.summary,
                    chapters_json = excluded.chapters_json,
                    topics_json = excluded.topics_json,
                    todos_json = excluded.todos_json,
                    todo_states_json = excluded.todo_states_json,
                    used_llm = excluded.used_llm,
                    llm_backend = excluded.llm_backend,
                    date_str = excluded.date_str,
                    updated_at = excluded.updated_at
                """,
                (
                    clean_id,
                    eff_title,
                    eff_summary,
                    json.dumps(eff_chapters, ensure_ascii=False),
                    json.dumps(eff_topics, ensure_ascii=False),
                    json.dumps(eff_todos, ensure_ascii=False),
                    json.dumps(eff_todo_states, ensure_ascii=False),
                    1 if eff_used_llm else 0,
                    eff_backend,
                    eff_date,
                    now,
                ),
            )
            row = conn.execute(
                "SELECT * FROM sessions WHERE session_id = ?", (clean_id,)
            ).fetchone()
            return _row_to_session(row)


def delete_session(session_id: str) -> None:
    clean_id = (session_id or "").strip()
    if not clean_id:
        return
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            conn.execute("DELETE FROM sessions WHERE session_id = ?", (clean_id,))


def list_tasks_by_session(session_id: str) -> list[dict[str, Any]]:
    """Return all tasks belonging to a session ordered by seq (then created_at)."""
    clean_id = (session_id or "").strip()
    if not clean_id:
        return []
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            rows = conn.execute(
                """
                SELECT * FROM tasks
                WHERE json_extract(metadata_json, '$.session_id') = ?
                ORDER BY
                    CASE
                        WHEN json_extract(metadata_json, '$.seq') IS NULL THEN 1
                        ELSE 0
                    END ASC,
                    CAST(json_extract(metadata_json, '$.seq') AS INTEGER) ASC,
                    created_at ASC
                """,
                (clean_id,),
            ).fetchall()
            return [_row_to_task(r) for r in rows]


def assign_tasks_session(
    task_ids: list[str],
    new_session_id: str,
    *,
    session_label: str | None = None,
) -> list[dict[str, Any]]:
    """Reassign a list of tasks to a new session_id (used by split/merge)."""
    clean_sid = (new_session_id or "").strip()
    if not clean_sid:
        raise ValueError("new_session_id is required")
    updated_list: list[dict[str, Any]] = []
    patch: dict[str, Any] = {"session_id": clean_sid}
    if session_label is not None:
        patch["session_label"] = session_label.strip() or None
    for tid in task_ids:
        clean_tid = (tid or "").strip()
        if not clean_tid:
            continue
        res = update_task_metadata(clean_tid, dict(patch))
        if res is not None:
            updated_list.append(res)
    return updated_list


# ---------------------------------------------------------------------------
# Personal Vocabulary / Glossary (Daily Learning)
# ---------------------------------------------------------------------------


def _row_to_glossary(row: sqlite3.Row) -> dict[str, Any]:
    try:
        aliases_raw = json.loads(row["aliases_json"] or "[]")
        aliases = [str(a).strip() for a in aliases_raw if str(a).strip()] if isinstance(aliases_raw, list) else []
    except (json.JSONDecodeError, TypeError):
        aliases = []
    return {
        "id": str(row["id"]),
        "canonical": str(row["canonical"]),
        "aliases": aliases,
        "category": str(row["category"] or ""),
        "note": str(row["note"] or ""),
        "source": str(row["source"] or "manual"),
        "approved": bool(row["approved"]),
        "hit_count": int(row["hit_count"] or 0),
        "created_at": str(row["created_at"] or ""),
        "updated_at": str(row["updated_at"] or ""),
    }


def _dedupe_aliases(canonical: str, aliases: list[str] | None) -> list[str]:
    if not aliases:
        return []
    canon_low = canonical.strip().lower()
    seen: set[str] = {canon_low} if canon_low else set()
    out: list[str] = []
    for a in aliases:
        ca = str(a or "").strip()
        if not ca:
            continue
        low = ca.lower()
        if low in seen:
            continue
        seen.add(low)
        out.append(ca)
    return out[:30]


def list_glossary_terms(
    *,
    approved_only: bool = False,
    include_pending: bool = True,
) -> list[dict[str, Any]]:
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            if approved_only or not include_pending:
                rows = conn.execute(
                    "SELECT * FROM glossary_terms WHERE approved = 1 ORDER BY hit_count DESC, updated_at DESC"
                ).fetchall()
            else:
                rows = conn.execute(
                    "SELECT * FROM glossary_terms ORDER BY approved ASC, hit_count DESC, updated_at DESC"
                ).fetchall()
            return [_row_to_glossary(r) for r in rows]


def get_glossary_term(term_id: str) -> dict[str, Any] | None:
    clean_id = (term_id or "").strip()
    if not clean_id:
        return None
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            row = conn.execute("SELECT * FROM glossary_terms WHERE id = ?", (clean_id,)).fetchone()
            return _row_to_glossary(row) if row is not None else None


def upsert_glossary_term(
    canonical: str,
    *,
    aliases: list[str] | None = None,
    category: str = "",
    note: str = "",
    source: str = "manual",
    approved: bool = True,
    bump_hit: bool = False,
) -> dict[str, Any]:
    clean_canon = (canonical or "").strip()
    if not clean_canon:
        raise ValueError("canonical term is required")
    init_db()
    now = now_iso()
    with _DB_LOCK:
        with _connect() as conn:
            existing_row = conn.execute(
                "SELECT * FROM glossary_terms WHERE lower(canonical) = lower(?)",
                (clean_canon,),
            ).fetchone()
            if existing_row is not None:
                existing = _row_to_glossary(existing_row)
                merged_aliases = _dedupe_aliases(
                    existing["canonical"],
                    existing["aliases"] + (aliases or []),
                )
                eff_cat = category.strip() or existing["category"]
                eff_note = note.strip() or existing["note"]
                # Never downgrade an already-approved term to pending
                eff_approved = True if (existing["approved"] or approved) else False
                eff_hits = existing["hit_count"] + (1 if bump_hit else 0)
                conn.execute(
                    """
                    UPDATE glossary_terms
                    SET aliases_json = ?, category = ?, note = ?, approved = ?, hit_count = ?, updated_at = ?
                    WHERE id = ?
                    """,
                    (
                        json.dumps(merged_aliases, ensure_ascii=False),
                        eff_cat,
                        eff_note,
                        1 if eff_approved else 0,
                        eff_hits,
                        now,
                        existing["id"],
                    ),
                )
                row = conn.execute(
                    "SELECT * FROM glossary_terms WHERE id = ?", (existing["id"],)
                ).fetchone()
                return _row_to_glossary(row)

            term_id = f"gl_{uuid.uuid4().hex[:10]}"
            clean_aliases = _dedupe_aliases(clean_canon, aliases)
            conn.execute(
                """
                INSERT INTO glossary_terms (
                    id, canonical, aliases_json, category, note, source, approved, hit_count, created_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    term_id,
                    clean_canon,
                    json.dumps(clean_aliases, ensure_ascii=False),
                    category.strip(),
                    note.strip(),
                    source.strip() or "manual",
                    1 if approved else 0,
                    1 if bump_hit else 0,
                    now,
                    now,
                ),
            )
            row = conn.execute("SELECT * FROM glossary_terms WHERE id = ?", (term_id,)).fetchone()
            return _row_to_glossary(row)


def update_glossary_term(
    term_id: str,
    *,
    canonical: str | None = None,
    aliases: list[str] | None = None,
    category: str | None = None,
    note: str | None = None,
    approved: bool | None = None,
) -> dict[str, Any] | None:
    clean_id = (term_id or "").strip()
    if not clean_id:
        return None
    init_db()
    now = now_iso()
    with _DB_LOCK:
        with _connect() as conn:
            cur_row = conn.execute("SELECT * FROM glossary_terms WHERE id = ?", (clean_id,)).fetchone()
            if cur_row is None:
                return None
            cur = _row_to_glossary(cur_row)
            eff_canon = canonical.strip() if canonical is not None and canonical.strip() else cur["canonical"]
            conflict = conn.execute(
                "SELECT id FROM glossary_terms WHERE lower(canonical) = lower(?) AND id != ?",
                (eff_canon, clean_id),
            ).fetchone()
            if conflict is not None:
                raise ValueError(f"术语 {eff_canon!r} 已存在")
            eff_aliases = _dedupe_aliases(eff_canon, aliases) if aliases is not None else cur["aliases"]
            eff_cat = category.strip() if category is not None else cur["category"]
            eff_note = note.strip() if note is not None else cur["note"]
            eff_approved = bool(approved) if approved is not None else cur["approved"]
            conn.execute(
                """
                UPDATE glossary_terms
                SET canonical = ?, aliases_json = ?, category = ?, note = ?, approved = ?, updated_at = ?
                WHERE id = ?
                """,
                (
                    eff_canon,
                    json.dumps(eff_aliases, ensure_ascii=False),
                    eff_cat,
                    eff_note,
                    1 if eff_approved else 0,
                    now,
                    clean_id,
                ),
            )
            row = conn.execute("SELECT * FROM glossary_terms WHERE id = ?", (clean_id,)).fetchone()
            return _row_to_glossary(row) if row is not None else None


def delete_glossary_term(term_id: str) -> bool:
    clean_id = (term_id or "").strip()
    if not clean_id:
        return False
    init_db()
    with _DB_LOCK:
        with _connect() as conn:
            cur = conn.execute("DELETE FROM glossary_terms WHERE id = ?", (clean_id,))
            return cur.rowcount > 0


def get_glossary_prompt_terms(limit: int = 50) -> list[str]:
    """Return approved canonical terms for ASR initial_prompt injection."""
    terms = list_glossary_terms(approved_only=True)
    return [t["canonical"] for t in terms[: max(1, min(120, int(limit)))] if t.get("canonical")]
