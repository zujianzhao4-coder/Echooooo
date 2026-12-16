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
        "device_id": meta.get("device_id") or "",
        "hardware_file_id": meta.get("hardware_file_id") or "",
        "capture_mode": meta.get("capture_mode") or "",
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
