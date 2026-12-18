#!/usr/bin/env python3
"""Echooooo Open-Source Plaud & Wearable Recorder Bridge.

Supports three real-world ingestion modes into Echooooo's local ¥0 SenseVoice + Obsidian
pipeline (POST /api/ingest/file):

  1. watch         Continuously watch one or more local directories (Plaud Web/App export
                   folder, iCloud Plaud folder, OpenPlod BLE dump, or Sony/iFlytek USB
                   recorder mount) with SQLite/JSON SHA-256 deduplication.
  2. plaud-api     Pull raw recordings from Plaud Cloud API using a user-supplied
                   PLAUD_ACCESS_TOKEN (or --plaud-token) and route audio directly into
                   Echooooo's local SenseVoice ASR (bypassing paid cloud transcription).
  3. webhook-relay Lightweight local HTTP bridge that accepts wearable webhook pushes
                   (Omi / Friend / OpenGlass / custom ESP32 HTTP audio POSTs) and forwards
                   them cleanly to Echooooo /api/ingest/file.

Pure Python stdlib compatible; automatically uses `httpx` when installed and falls back
gracefully to `urllib.request`. Zero hardcoded credentials or user-specific paths.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import hashlib
import hmac
import http.server
import io
import ipaddress
import json
import mimetypes
import os
import re
import signal
import socket
import sqlite3
import struct
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timezone
from email.parser import BytesParser
from email.policy import default as email_default_policy
from pathlib import Path
from typing import Any, Callable

try:
    import httpx  # type: ignore
except ImportError:  # pragma: no cover - stdlib fallback path
    httpx = None  # type: ignore[assignment]


SUPPORTED_AUDIO_EXTENSIONS = (
    ".mp3",
    ".m4a",
    ".qta",
    ".wav",
    ".opus",
    ".ogg",
    ".flac",
    ".aac",
    ".caf",
    ".aiff",
)
IGNORED_TEMP_SUFFIXES = (".tmp", ".part", ".crdownload", ".download")

CONTENT_TYPE_TO_EXT = {
    "audio/wav": ".wav",
    "audio/x-wav": ".wav",
    "audio/wave": ".wav",
    "audio/mpeg": ".mp3",
    "audio/mp3": ".mp3",
    "audio/mp4": ".m4a",
    "audio/m4a": ".m4a",
    "audio/x-m4a": ".m4a",
    "audio/ogg": ".ogg",
    "audio/opus": ".opus",
    "audio/flac": ".flac",
    "audio/aac": ".aac",
    "audio/x-caf": ".caf",
    "audio/aiff": ".aiff",
    "audio/pcm": ".pcm",
    "audio/l16": ".pcm",
}

DEFAULT_STATE_PATH = Path.home() / ".config" / "echooooo" / "plaud_bridge_state.db"


@dataclass
class HttpResponse:
    """Minimal transport-agnostic HTTP response."""

    status_code: int
    body: bytes
    headers: dict[str, str] = field(default_factory=dict)

    def json(self) -> Any:
        return json.loads(self.body.decode("utf-8"))

    def text(self) -> str:
        return self.body.decode("utf-8", errors="replace")


HttpTransport = Callable[
    [str, str, dict[str, str], bytes | None, float],
    HttpResponse,
]


def default_http_transport(
    method: str,
    url: str,
    headers: dict[str, str],
    body: bytes | None,
    timeout: float,
) -> HttpResponse:
    """Execute an HTTP request via httpx if available, else stdlib urllib.request."""
    if httpx is not None:
        with httpx.Client(timeout=timeout, follow_redirects=True) as client:
            resp = client.request(method=method, url=url, headers=headers, content=body)
            return HttpResponse(
                status_code=resp.status_code,
                body=resp.content,
                headers={k.lower(): v for k, v in resp.headers.items()},
            )

    req = urllib.request.Request(url=url, data=body, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return HttpResponse(
                status_code=int(getattr(resp, "status", 200)),
                body=resp.read(),
                headers={k.lower(): v for k, v in resp.headers.items()},
            )
    except urllib.error.HTTPError as exc:
        err_body = exc.read() if exc.fp is not None else b""
        return HttpResponse(
            status_code=int(exc.code),
            body=err_body,
            headers={k.lower(): v for k, v in (exc.headers.items() if exc.headers else [])},
        )


def compute_bytes_sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def compute_file_sha256(file_path: Path) -> str:
    digest = hashlib.sha256()
    with file_path.open("rb") as fh:
        while True:
            chunk = fh.read(65536)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def file_mtime_iso(path: Path) -> str:
    return datetime.fromtimestamp(path.stat().st_mtime).astimezone().isoformat(timespec="seconds")


def sanitize_vendor(vendor: str, default: str = "plaud") -> str:
    cleaned = re.sub(r"[^a-z0-9_-]+", "", (vendor or "").strip().lower())
    return cleaned or default


def sanitize_filename(name: str, fallback: str = "recording.mp3") -> str:
    base = Path(name or "").name.strip()
    base = re.sub(r"[^\w.\-() \u4e00-\u9fff]+", "_", base).strip(" ._")
    return base or fallback


def wrap_pcm16_as_wav(
    pcm_bytes: bytes,
    *,
    sample_rate: int = 16000,
    channels: int = 1,
    bits_per_sample: int = 16,
) -> bytes:
    """Wrap raw signed little-endian PCM bytes in a standard RIFF WAVE header."""
    sr = max(8000, min(96000, int(sample_rate or 16000)))
    ch = max(1, min(2, int(channels or 1)))
    bps = 16 if bits_per_sample != 8 else 8
    byte_rate = sr * ch * (bps // 8)
    block_align = ch * (bps // 8)
    data_size = len(pcm_bytes)
    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        36 + data_size,
        b"WAVE",
        b"fmt ",
        16,
        1,  # PCM
        ch,
        sr,
        byte_rate,
        block_align,
        bps,
        b"data",
        data_size,
    )
    return header + pcm_bytes


def looks_like_audio_container(data: bytes) -> bool:
    """Return True if bytes begin with a known audio container magic signature."""
    if len(data) < 12:
        return False
    if data[:4] == b"RIFF" and data[8:12] == b"WAVE":
        return True
    if data[:4] == b"fLaC" or data[:4] == b"OggS" or data[:4] == b"FORM" or data[:4] == b"caff":
        return True
    if data[:3] == b"ID3" or (data[0] == 0xFF and (data[1] & 0xE0) == 0xE0):
        return True
    if data[4:8] == b"ftyp":  # MP4 / M4A
        return True
    return False


def encode_multipart_form_data(
    fields: dict[str, str],
    file_field: tuple[str, str, bytes, str],
) -> tuple[bytes, str]:
    """Encode multipart/form-data payload using pure stdlib."""
    boundary = f"----EchoooooBridge{uuid.uuid4().hex}"
    buf = io.BytesIO()
    for key, value in fields.items():
        buf.write(f"--{boundary}\r\n".encode("utf-8"))
        buf.write(f'Content-Disposition: form-data; name="{key}"\r\n\r\n'.encode("utf-8"))
        buf.write(str(value).encode("utf-8"))
        buf.write(b"\r\n")

    field_name, filename, file_bytes, content_type = file_field
    safe_name = filename.replace('"', "_")
    buf.write(f"--{boundary}\r\n".encode("utf-8"))
    buf.write(
        f'Content-Disposition: form-data; name="{field_name}"; filename="{safe_name}"\r\n'.encode("utf-8")
    )
    buf.write(f"Content-Type: {content_type}\r\n\r\n".encode("utf-8"))
    buf.write(file_bytes)
    buf.write(f"\r\n--{boundary}--\r\n".encode("utf-8"))
    return buf.getvalue(), f"multipart/form-data; boundary={boundary}"


# ---------------------------------------------------------------------------
# Deduplication Store (SQLite or JSON)
# ---------------------------------------------------------------------------


class DedupStore:
    """Thread-safe persistent deduplication registry keyed by SHA-256 & optional remote ID."""

    def __init__(self, state_path: Path | None = None) -> None:
        self.path = (state_path or DEFAULT_STATE_PATH).expanduser()
        self._lock = threading.RLock()
        self._is_json = self.path.suffix.lower() == ".json"
        self._json_data: dict[str, Any] = {"by_sha256": {}, "by_remote_id": {}}
        self.path.parent.mkdir(parents=True, exist_ok=True)
        if self._is_json:
            self._load_json()
        else:
            self._init_sqlite()

    def _init_sqlite(self) -> None:
        with contextlib.closing(sqlite3.connect(self.path)) as conn:
            with conn:
                conn.execute(
                    """
                    CREATE TABLE IF NOT EXISTS synced_files (
                        sha256 TEXT PRIMARY KEY,
                        remote_id TEXT,
                        hardware_file_id TEXT,
                        vendor TEXT,
                        source_ref TEXT,
                        task_id TEXT,
                        uploaded_at TEXT
                    )
                    """
                )
                conn.execute(
                    "CREATE INDEX IF NOT EXISTS idx_synced_remote_id ON synced_files (remote_id)"
                )

    def _load_json(self) -> None:
        if self.path.is_file():
            try:
                raw = json.loads(self.path.read_text(encoding="utf-8"))
                if isinstance(raw, dict):
                    self._json_data = {
                        "by_sha256": dict(raw.get("by_sha256") or {}),
                        "by_remote_id": dict(raw.get("by_remote_id") or {}),
                    }
            except (OSError, ValueError):
                self._json_data = {"by_sha256": {}, "by_remote_id": {}}

    def _save_json(self) -> None:
        tmp = self.path.with_suffix(self.path.suffix + ".tmp")
        tmp.write_text(
            json.dumps(self._json_data, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        tmp.replace(self.path)

    def has_sha256(self, sha256: str) -> bool:
        if not sha256:
            return False
        with self._lock:
            if self._is_json:
                return sha256 in self._json_data["by_sha256"]
            with contextlib.closing(sqlite3.connect(self.path)) as conn:
                row = conn.execute(
                    "SELECT 1 FROM synced_files WHERE sha256 = ? LIMIT 1",
                    (sha256,),
                ).fetchone()
                return row is not None

    def has_remote_id(self, remote_id: str) -> bool:
        if not remote_id:
            return False
        with self._lock:
            if self._is_json:
                return remote_id in self._json_data["by_remote_id"]
            with contextlib.closing(sqlite3.connect(self.path)) as conn:
                row = conn.execute(
                    "SELECT 1 FROM synced_files WHERE remote_id = ? LIMIT 1",
                    (remote_id,),
                ).fetchone()
                return row is not None

    def mark_synced(
        self,
        *,
        sha256: str,
        remote_id: str = "",
        hardware_file_id: str = "",
        vendor: str = "plaud",
        source_ref: str = "",
        task_id: str = "",
    ) -> None:
        now = utc_now_iso()
        record = {
            "sha256": sha256,
            "remote_id": remote_id,
            "hardware_file_id": hardware_file_id,
            "vendor": vendor,
            "source_ref": source_ref,
            "task_id": task_id,
            "uploaded_at": now,
        }
        with self._lock:
            if self._is_json:
                self._json_data["by_sha256"][sha256] = record
                if remote_id:
                    self._json_data["by_remote_id"][remote_id] = sha256
                self._save_json()
                return
            with contextlib.closing(sqlite3.connect(self.path)) as conn:
                with conn:
                    conn.execute(
                        """
                        INSERT OR REPLACE INTO synced_files
                            (sha256, remote_id, hardware_file_id, vendor, source_ref, task_id, uploaded_at)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """,
                        (sha256, remote_id or None, hardware_file_id, vendor, source_ref, task_id, now),
                    )

    def count(self) -> int:
        with self._lock:
            if self._is_json:
                return len(self._json_data["by_sha256"])
            with contextlib.closing(sqlite3.connect(self.path)) as conn:
                row = conn.execute("SELECT COUNT(*) FROM synced_files").fetchone()
                return int(row[0]) if row else 0


# ---------------------------------------------------------------------------
# Echooooo /api/ingest/file Upload Client
# ---------------------------------------------------------------------------


class EchoooooIngestClient:
    """Uploads audio recordings directly into Echooooo POST /api/ingest/file."""

    def __init__(
        self,
        server_url: str = "http://127.0.0.1:8765",
        *,
        token: str = "",
        timeout: float = 120.0,
        transport: HttpTransport | None = None,
    ) -> None:
        self.server_url = server_url.rstrip("/")
        self.token = token.strip()
        self.timeout = float(timeout)
        self.transport: HttpTransport = transport or default_http_transport

    def upload_audio_bytes(
        self,
        *,
        audio_bytes: bytes,
        filename: str,
        hardware_file_id: str,
        vendor: str = "plaud",
        device_id: str = "plaud-bridge",
        device_name: str = "Plaud Bridge",
        recorded_at: str = "",
        capture_mode: str = "ambient",
        is_highlight: bool = False,
        highlight_note: str = "",
        transport_name: str = "watch",
        codec: str = "",
        sync: bool = False,
    ) -> dict[str, Any]:
        if not audio_bytes:
            raise ValueError("Refusing to upload empty audio payload")

        clean_vendor = sanitize_vendor(vendor, default="plaud")
        clean_mode = "call" if str(capture_mode).strip().lower() == "call" else "ambient"
        safe_filename = sanitize_filename(filename, fallback=f"recording.{codec or 'mp3'}")
        inferred_codec = codec.strip().lower() or Path(safe_filename).suffix.lstrip(".").lower()
        guessed_mime, _ = mimetypes.guess_type(safe_filename)
        content_type = guessed_mime or "application/octet-stream"

        fields = {
            "hardware_file_id": hardware_file_id.strip(),
            "device_id": device_id.strip() or f"{clean_vendor}-bridge",
            "vendor": clean_vendor,
            "device_name": device_name.strip() or f"{clean_vendor.title()} Bridge",
            "recorded_at": recorded_at.strip() or utc_now_iso(),
            "capture_mode": clean_mode,
            "is_highlight": "true" if is_highlight else "false",
            "highlight_note": highlight_note.strip(),
            "transport": transport_name.strip() or "watch",
            "codec": inferred_codec,
        }
        body, multipart_ct = encode_multipart_form_data(
            fields,
            ("file", safe_filename, audio_bytes, content_type),
        )
        headers = {
            "Content-Type": multipart_ct,
            "Accept": "application/json",
        }
        if self.token:
            headers["X-EchoBean-Token"] = self.token

        qs = urllib.parse.urlencode({"sync": 1 if sync else 0})
        url = f"{self.server_url}/api/ingest/file?{qs}"
        resp = self.transport("POST", url, headers, body, self.timeout)
        if resp.status_code < 200 or resp.status_code >= 300:
            raise RuntimeError(
                f"Echooooo upload failed (HTTP {resp.status_code}): {resp.text()[:300]}"
            )

        payload = resp.json()
        if not isinstance(payload, dict) or not payload.get("safe_to_delete"):
            raise RuntimeError(
                f"Echooooo did not confirm safe_to_delete for {hardware_file_id}: {payload}"
            )
        return payload


# ---------------------------------------------------------------------------
# Mode 1: Watch Folder Bridge
# ---------------------------------------------------------------------------


class WatchBridge:
    """Watches one or more folders and uploads new audio files with SHA-256 dedup."""

    def __init__(
        self,
        *,
        dirs: list[Path],
        ingest_client: EchoooooIngestClient,
        store: DedupStore,
        vendor: str = "plaud",
        device_id: str = "",
        device_name: str = "",
        capture_mode: str = "ambient",
        sync: bool = False,
        min_file_age_sec: float = 1.0,
    ) -> None:
        self.dirs = [d.expanduser() for d in dirs]
        self.ingest_client = ingest_client
        self.store = store
        self.vendor = sanitize_vendor(vendor, default="plaud")
        self.device_id = device_id.strip() or f"{self.vendor}-watch-bridge"
        self.device_name = device_name.strip() or f"{self.vendor.title()} Watch Bridge"
        self.capture_mode = "call" if capture_mode == "call" else "ambient"
        self.sync = bool(sync)
        self.min_file_age_sec = max(0.0, float(min_file_age_sec))
        self._pending_sigs: dict[str, tuple[int, int]] = {}

    def discover_files(self) -> list[Path]:
        found: list[Path] = []
        seen: set[str] = set()
        for root in self.dirs:
            if not root.is_dir():
                continue
            for item in sorted(root.rglob("*")):
                if not item.is_file():
                    continue
                try:
                    rel_parts = item.relative_to(root).parts
                except ValueError:
                    rel_parts = (item.name,)
                if any(part.startswith(".") for part in rel_parts):
                    continue
                lower_name = item.name.lower()
                if lower_name.endswith(IGNORED_TEMP_SUFFIXES):
                    continue
                if item.suffix.lower() not in SUPPORTED_AUDIO_EXTENSIONS:
                    continue
                key = str(item.resolve())
                if key in seen:
                    continue
                seen.add(key)
                found.append(item)
        def _safe_mtime(path: Path) -> float:
            try:
                return path.stat().st_mtime
            except OSError:
                return 0.0

        found.sort(key=lambda p: (_safe_mtime(p), str(p)))
        return found

    def scan_once(
        self,
        *,
        dry_run: bool = False,
        skip_stability_check: bool = True,
    ) -> dict[str, Any]:
        candidates = self.discover_files()
        uploaded: list[dict[str, Any]] = []
        skipped = 0
        errors: list[dict[str, str]] = []
        seen_paths: set[str] = set()

        for path in candidates:
            try:
                st = path.stat()
            except OSError as exc:
                errors.append({"file": str(path), "error": str(exc)})
                continue

            if st.st_size <= 0:
                skipped += 1
                continue

            key = str(path)
            seen_paths.add(key)
            if not skip_stability_check:
                sig = (st.st_size, st.st_mtime_ns)
                prev = self._pending_sigs.get(key)
                if prev is not None:
                    if prev != sig:
                        self._pending_sigs[key] = sig
                        skipped += 1
                        continue
                elif (time.time() - st.st_mtime) < self.min_file_age_sec:
                    self._pending_sigs[key] = sig
                    skipped += 1
                    continue
            self._pending_sigs.pop(key, None)

            sha256 = compute_file_sha256(path)
            if self.store.has_sha256(sha256):
                skipped += 1
                continue

            hw_id = f"{self.vendor}_{sha256[:16]}"
            recorded_at = file_mtime_iso(path)

            if dry_run:
                uploaded.append(
                    {
                        "dry_run": True,
                        "file": str(path),
                        "sha256": sha256,
                        "hardware_file_id": hw_id,
                        "vendor": self.vendor,
                        "recorded_at": recorded_at,
                    }
                )
                continue

            try:
                raw_bytes = path.read_bytes()
                resp = self.ingest_client.upload_audio_bytes(
                    audio_bytes=raw_bytes,
                    filename=path.name,
                    hardware_file_id=hw_id,
                    vendor=self.vendor,
                    device_id=self.device_id,
                    device_name=self.device_name,
                    recorded_at=recorded_at,
                    capture_mode=self.capture_mode,
                    transport_name="watch",
                    sync=self.sync,
                )
                self.store.mark_synced(
                    sha256=sha256,
                    hardware_file_id=hw_id,
                    vendor=self.vendor,
                    source_ref=str(path),
                    task_id=str(resp.get("task_id") or ""),
                )
                uploaded.append(
                    {
                        "file": str(path),
                        "sha256": sha256,
                        "hardware_file_id": hw_id,
                        "task_id": resp.get("task_id"),
                        "duplicate": bool(resp.get("duplicate", False)),
                        "status": resp.get("status"),
                        "safe_to_delete": bool(resp.get("safe_to_delete")),
                    }
                )
            except Exception as exc:
                errors.append({"file": str(path), "error": str(exc)})

        for stale in [k for k in self._pending_sigs if k not in seen_paths]:
            self._pending_sigs.pop(stale, None)

        return {
            "ok": len(errors) == 0,
            "mode": "watch",
            "scanned": len(candidates),
            "uploaded_count": len(uploaded),
            "skipped_count": skipped,
            "error_count": len(errors),
            "uploaded": uploaded,
            "errors": errors,
        }


# ---------------------------------------------------------------------------
# Mode 2: Plaud Cloud API Pull -> Echooooo Local ¥0 SenseVoice Pipeline
# ---------------------------------------------------------------------------


def parse_timestamp_iso(raw_ts: Any) -> str:
    """Normalize Plaud timestamps (epoch ms, epoch s, or ISO string) into ISO-8601."""
    if raw_ts is None or raw_ts == "":
        return utc_now_iso()
    if isinstance(raw_ts, (int, float)):
        val = float(raw_ts)
        if val > 1e11:  # epoch milliseconds
            val /= 1000.0
        return datetime.fromtimestamp(val, tz=timezone.utc).astimezone().isoformat(timespec="seconds")
    text = str(raw_ts).strip()
    if re.fullmatch(r"\d+(\.\d+)?", text):
        return parse_timestamp_iso(float(text))
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(text)
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.astimezone().isoformat(timespec="seconds")
    except ValueError:
        return utc_now_iso()


def extract_plaud_recording_list(payload: Any) -> list[dict[str, Any]]:
    """Extract recording items across known Plaud API response envelopes."""
    if isinstance(payload, list):
        return [x for x in payload if isinstance(x, dict)]
    if not isinstance(payload, dict):
        return []
    for key in ("data_file_list", "files", "recordings", "items", "list"):
        candidate = payload.get(key)
        if isinstance(candidate, list):
            return [x for x in candidate if isinstance(x, dict)]
    data = payload.get("data")
    if isinstance(data, list):
        return [x for x in data if isinstance(x, dict)]
    if isinstance(data, dict):
        for key in ("data_file_list", "files", "recordings", "items", "list"):
            candidate = data.get(key)
            if isinstance(candidate, list):
                return [x for x in candidate if isinstance(x, dict)]
    return []


def extract_plaud_download_url(payload: Any) -> str:
    """Extract a signed/temporary audio download URL from a Plaud API payload."""
    if not isinstance(payload, dict):
        return ""
    for key in ("temp_url", "download_url", "audio_url", "file_url", "mp3_url", "url"):
        val = payload.get(key)
        if isinstance(val, str) and val.strip().startswith(("http://", "https://")):
            return val.strip()
    data = payload.get("data")
    if isinstance(data, str) and data.strip().startswith(("http://", "https://")):
        return data.strip()
    if isinstance(data, dict):
        return extract_plaud_download_url(data)
    return ""


@dataclass
class PlaudRecordingItem:
    remote_id: str
    filename: str
    recorded_at: str
    capture_mode: str
    download_url: str
    duration_sec: float = 0.0
    is_highlight: bool = False
    raw: dict[str, Any] = field(default_factory=dict)


def normalize_plaud_item(raw: dict[str, Any]) -> PlaudRecordingItem | None:
    """Normalize a raw Plaud API recording object."""
    remote_id = str(
        raw.get("id") or raw.get("file_id") or raw.get("fileId") or raw.get("uuid") or ""
    ).strip()
    if not remote_id:
        return None

    raw_name = str(
        raw.get("filename")
        or raw.get("file_name")
        or raw.get("title")
        or raw.get("name")
        or f"plaud_{remote_id}"
    ).strip()
    ext = Path(raw_name).suffix.lower()
    if ext not in SUPPORTED_AUDIO_EXTENSIONS:
        fmt = str(raw.get("format") or raw.get("file_type") or raw.get("ext") or "mp3").lstrip(".").lower()
        if f".{fmt}" not in SUPPORTED_AUDIO_EXTENSIONS:
            fmt = "mp3"
        raw_name = f"{raw_name}.{fmt}"
    filename = sanitize_filename(raw_name, fallback=f"plaud_{remote_id}.mp3")

    recorded_at = parse_timestamp_iso(
        raw.get("start_time")
        or raw.get("recorded_at")
        or raw.get("create_time")
        or raw.get("created_at")
    )

    scene = str(raw.get("scene") or raw.get("recording_type") or raw.get("capture_mode") or "").lower()
    is_call = bool(raw.get("is_call")) or ("call" in scene) or (raw.get("mode") == 1)
    capture_mode = "call" if is_call else "ambient"

    dur_raw = raw.get("duration") or raw.get("duration_sec") or 0
    try:
        dur = float(dur_raw)
        if dur > 86400:  # likely milliseconds
            dur /= 1000.0
    except (TypeError, ValueError):
        dur = 0.0

    return PlaudRecordingItem(
        remote_id=remote_id,
        filename=filename,
        recorded_at=recorded_at,
        capture_mode=capture_mode,
        download_url=extract_plaud_download_url(raw),
        duration_sec=dur,
        is_highlight=bool(raw.get("is_star") or raw.get("is_highlight") or raw.get("starred")),
        raw=raw,
    )


class PlaudCloudBridge:
    """Pulls raw Plaud recordings from cloud API and routes them to local Echooooo ASR."""

    def __init__(
        self,
        *,
        access_token: str,
        ingest_client: EchoooooIngestClient,
        store: DedupStore,
        api_base: str = "https://api.plaud.ai",
        list_path: str = "/file/simple/web",
        temp_url_path_template: str = "/file/temp-url/{file_id}",
        device_id: str = "plaud-cloud-bridge",
        device_name: str = "Plaud Cloud Bridge",
        sync: bool = False,
        save_audio_dir: Path | None = None,
        timeout: float = 60.0,
        transport: HttpTransport | None = None,
    ) -> None:
        self.access_token = access_token.strip()
        self.ingest_client = ingest_client
        self.store = store
        self.api_base = api_base.rstrip("/")
        self.list_path = "/" + list_path.lstrip("/")
        self.temp_url_path_template = "/" + temp_url_path_template.lstrip("/")
        self.device_id = device_id.strip() or "plaud-cloud-bridge"
        self.device_name = device_name.strip() or "Plaud Cloud Bridge"
        self.sync = bool(sync)
        self.save_audio_dir = save_audio_dir.expanduser() if save_audio_dir else None
        self.timeout = float(timeout)
        self.transport: HttpTransport = transport or default_http_transport

    def _auth_headers(self) -> dict[str, str]:
        headers = {"Accept": "application/json"}
        if self.access_token:
            tok = self.access_token
            if not tok.lower().startswith("bearer "):
                tok = f"bearer {tok}"
            headers["Authorization"] = tok
        return headers

    def list_recordings(
        self,
        *,
        limit: int = 50,
        page_size: int = 20,
        since_iso: str = "",
    ) -> list[PlaudRecordingItem]:
        """Fetch paginated recording metadata from Plaud API."""
        since_dt: datetime | None = None
        if since_iso.strip():
            since_dt = datetime.fromisoformat(parse_timestamp_iso(since_iso))

        results: list[PlaudRecordingItem] = []
        skip = 0
        per_page = max(1, min(100, int(page_size)))
        max_items = max(1, int(limit))

        while len(results) < max_items:
            qs = urllib.parse.urlencode(
                {
                    "skip": skip,
                    "limit": min(per_page, max_items - len(results)),
                    "is_trash": 2,
                    "sort_by": "start_time",
                    "is_desc": "true",
                }
            )
            url = f"{self.api_base}{self.list_path}?{qs}"
            resp = self.transport("GET", url, self._auth_headers(), None, self.timeout)
            if resp.status_code < 200 or resp.status_code >= 300:
                raise RuntimeError(
                    f"Plaud list API error (HTTP {resp.status_code}): {resp.text()[:300]}"
                )
            raw_items = extract_plaud_recording_list(resp.json())
            if not raw_items:
                break

            reached_older = False
            for raw in raw_items:
                item = normalize_plaud_item(raw)
                if item is None:
                    continue
                if since_dt is not None:
                    item_dt = datetime.fromisoformat(item.recorded_at)
                    if item_dt < since_dt:
                        reached_older = True
                        continue
                results.append(item)
                if len(results) >= max_items:
                    break

            if reached_older or len(raw_items) < min(per_page, max_items):
                break
            skip += len(raw_items)

        return results

    def resolve_download_url(self, item: PlaudRecordingItem) -> str:
        """Resolve an audio download URL (inline or via Plaud temp-url endpoint)."""
        if item.download_url:
            return item.download_url
        path = self.temp_url_path_template.format(file_id=urllib.parse.quote(item.remote_id, safe=""))
        url = f"{self.api_base}{path}"
        resp = self.transport("GET", url, self._auth_headers(), None, self.timeout)
        if resp.status_code < 200 or resp.status_code >= 300:
            raise RuntimeError(
                f"Plaud temp-url error for {item.remote_id} (HTTP {resp.status_code}): {resp.text()[:240]}"
            )
        resolved = extract_plaud_download_url(resp.json())
        if not resolved:
            raise RuntimeError(f"Plaud temp-url response missing URL for {item.remote_id}")
        return resolved

    def download_audio(self, url: str) -> bytes:
        # Signed S3/OSS URLs reject extraneous Authorization headers; only attach auth on exact same origin.
        headers: dict[str, str] = {}
        p_url = urllib.parse.urlsplit(url)
        p_base = urllib.parse.urlsplit(self.api_base)
        if (
            (p_url.scheme or "").lower() == (p_base.scheme or "").lower()
            and (p_url.netloc or "").lower() == (p_base.netloc or "").lower()
        ):
            headers = self._auth_headers()
        resp = self.transport("GET", url, headers, None, max(self.timeout, 120.0))
        if resp.status_code < 200 or resp.status_code >= 300:
            raise RuntimeError(f"Audio download failed (HTTP {resp.status_code}) from {url}")
        if not resp.body:
            raise RuntimeError(f"Downloaded empty audio payload from {url}")
        return resp.body

    def pull_once(
        self,
        *,
        limit: int = 20,
        since_iso: str = "",
        dry_run: bool = False,
    ) -> dict[str, Any]:
        if not self.access_token:
            raise ValueError(
                "Missing Plaud access token. Set PLAUD_ACCESS_TOKEN env var or pass --plaud-token."
            )
        items = self.list_recordings(limit=limit, since_iso=since_iso)
        synced: list[dict[str, Any]] = []
        skipped = 0
        errors: list[dict[str, str]] = []

        for item in items:
            if self.store.has_remote_id(item.remote_id):
                skipped += 1
                continue

            if dry_run:
                synced.append(
                    {
                        "dry_run": True,
                        "remote_id": item.remote_id,
                        "filename": item.filename,
                        "recorded_at": item.recorded_at,
                        "capture_mode": item.capture_mode,
                        "has_inline_url": bool(item.download_url),
                    }
                )
                continue

            try:
                dl_url = self.resolve_download_url(item)
                audio_bytes = self.download_audio(dl_url)
                sha256 = compute_bytes_sha256(audio_bytes)
                hw_id = f"plaud_{item.remote_id}"

                if self.store.has_sha256(sha256):
                    self.store.mark_synced(
                        sha256=sha256,
                        remote_id=item.remote_id,
                        hardware_file_id=hw_id,
                        vendor="plaud",
                        source_ref=item.filename,
                        task_id="dedup_sha256",
                    )
                    skipped += 1
                    continue

                if self.save_audio_dir is not None:
                    self.save_audio_dir.mkdir(parents=True, exist_ok=True)
                    archive_path = self.save_audio_dir / sanitize_filename(
                        f"{item.remote_id}_{item.filename}"
                    )
                    archive_path.write_bytes(audio_bytes)

                resp = self.ingest_client.upload_audio_bytes(
                    audio_bytes=audio_bytes,
                    filename=item.filename,
                    hardware_file_id=hw_id,
                    vendor="plaud",
                    device_id=self.device_id,
                    device_name=self.device_name,
                    recorded_at=item.recorded_at,
                    capture_mode=item.capture_mode,
                    is_highlight=item.is_highlight,
                    highlight_note="Plaud starred" if item.is_highlight else "",
                    transport_name="cloud_bridge",
                    sync=self.sync,
                )
                self.store.mark_synced(
                    sha256=sha256,
                    remote_id=item.remote_id,
                    hardware_file_id=hw_id,
                    vendor="plaud",
                    source_ref=item.filename,
                    task_id=str(resp.get("task_id") or ""),
                )
                synced.append(
                    {
                        "remote_id": item.remote_id,
                        "filename": item.filename,
                        "sha256": sha256,
                        "task_id": resp.get("task_id"),
                        "duplicate": bool(resp.get("duplicate", False)),
                        "status": resp.get("status"),
                        "safe_to_delete": bool(resp.get("safe_to_delete")),
                    }
                )
            except Exception as exc:
                errors.append({"remote_id": item.remote_id, "error": str(exc)})

        return {
            "ok": len(errors) == 0,
            "mode": "plaud-api",
            "fetched": len(items),
            "uploaded_count": len(synced),
            "skipped_count": skipped,
            "error_count": len(errors),
            "uploaded": synced,
            "errors": errors,
        }


# ---------------------------------------------------------------------------
# Mode 3: Wearable Webhook Relay (Omi / Friend / OpenGlass / ESP32 HTTP)
# ---------------------------------------------------------------------------


def parse_multipart_body(content_type: str, body: bytes) -> tuple[dict[str, str], tuple[str, bytes, str] | None]:
    """Parse multipart/form-data request body via stdlib email.parser (no cgi module)."""
    raw_msg = (
        f"Content-Type: {content_type}\r\nMIME-Version: 1.0\r\n\r\n".encode("utf-8") + body
    )
    msg = BytesParser(policy=email_default_policy).parsebytes(raw_msg)
    fields: dict[str, str] = {}
    file_part: tuple[str, bytes, str] | None = None

    if not msg.is_multipart():
        return fields, file_part

    for part in msg.iter_parts():
        disp = part.get_content_disposition()
        if disp != "form-data":
            continue
        name = part.get_param("name", header="content-disposition") or ""
        filename = part.get_filename()
        payload = part.get_payload(decode=True) or b""
        if filename is not None or name in ("file", "audio"):
            if file_part is None:
                part_ct = part.get_content_type() or "application/octet-stream"
                file_part = (filename or "webhook_audio.wav", payload, part_ct)
        elif name:
            fields[name] = payload.decode("utf-8", errors="replace")
    return fields, file_part


def create_webhook_relay_server(
    *,
    bind: str = "127.0.0.1",
    port: int = 8789,
    ingest_client: EchoooooIngestClient,
    store: DedupStore,
    default_vendor: str = "omi",
    relay_token: str = "",
    sync: bool = False,
    dry_run: bool = False,
    download_transport: HttpTransport | None = None,
) -> http.server.ThreadingHTTPServer:
    """Create a ThreadingHTTPServer that relays wearable webhooks into Echooooo."""
    clean_default_vendor = sanitize_vendor(default_vendor, default="omi")
    clean_relay_token = relay_token.strip()
    fetcher: HttpTransport = download_transport or default_http_transport

    class WebhookRelayHandler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            sys.stderr.write(f"[webhook-relay] {self.address_string()} - {format % args}\n")

        def _send_json(self, status: int, payload: dict[str, Any]) -> None:
            raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(raw)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(raw)

        def _check_auth(self, query: dict[str, list[str]]) -> bool:
            if not clean_relay_token:
                return True
            for hdr in ("X-Relay-Token", "X-EchoBean-Token"):
                val = (self.headers.get(hdr) or "").strip()
                if val and hmac.compare_digest(val, clean_relay_token):
                    return True
            auth = (self.headers.get("Authorization") or "").strip()
            if auth.lower().startswith("bearer ") and hmac.compare_digest(auth[7:].strip(), clean_relay_token):
                return True
            qtok = (query.get("token") or [""])[0].strip()
            return bool(qtok) and hmac.compare_digest(qtok, clean_relay_token)

        def do_GET(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            if parsed.path in ("/", "/health"):
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "mode": "webhook-relay",
                        "target": ingest_client.server_url,
                        "default_vendor": clean_default_vendor,
                        "synced_count": store.count(),
                    },
                )
                return
            self._send_json(404, {"ok": False, "error": "not_found"})

        def do_POST(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            query = urllib.parse.parse_qs(parsed.query)
            if not self._check_auth(query):
                self._send_json(401, {"ok": False, "error": "unauthorized"})
                return

            path_parts = [p for p in parsed.path.strip("/").split("/") if p]
            if not path_parts or path_parts[0] != "webhook":
                self._send_json(404, {"ok": False, "error": "use POST /webhook or POST /webhook/<vendor>"})
                return

            path_vendor = path_parts[1] if len(path_parts) >= 2 else ""
            try:
                content_length = int(self.headers.get("Content-Length") or 0)
            except (TypeError, ValueError):
                content_length = 0
            if content_length <= 0 or content_length > 100 * 1024 * 1024:
                self._send_json(400, {"ok": False, "error": "invalid_content_length"})
                return
            raw_body = self.rfile.read(content_length)
            raw_ct = (self.headers.get("Content-Type") or "application/octet-stream").strip()
            mime = raw_ct.split(";")[0].strip().lower()

            vendor = sanitize_vendor(
                (query.get("vendor") or [path_vendor])[0] or clean_default_vendor,
                default=clean_default_vendor,
            )
            device_id = (query.get("device_id") or query.get("uid") or [f"{vendor}-wearable"])[0].strip()
            device_name = (query.get("device_name") or [f"{vendor.title()} Wearable"])[0].strip()
            recorded_at = (query.get("recorded_at") or [""])[0].strip()
            capture_mode = (query.get("capture_mode") or ["ambient"])[0].strip().lower()
            is_highlight = (query.get("is_highlight") or ["false"])[0].strip().lower() in ("1", "true", "yes")
            highlight_note = (query.get("highlight_note") or [""])[0].strip()
            codec = (query.get("codec") or [""])[0].strip().lower()
            sample_rate_q = (query.get("sample_rate") or [""])[0].strip()
            channels_q = (query.get("channels") or ["1"])[0].strip()
            filename = (query.get("filename") or [""])[0].strip()
            audio_bytes = b""

            try:
                if mime == "multipart/form-data":
                    fields, file_part = parse_multipart_body(raw_ct, raw_body)
                    if file_part is None:
                        self._send_json(400, {"ok": False, "error": "missing_multipart_file"})
                        return
                    filename, audio_bytes, part_mime = file_part
                    vendor = sanitize_vendor(fields.get("vendor") or vendor, default=vendor)
                    device_id = fields.get("device_id") or fields.get("uid") or device_id
                    device_name = fields.get("device_name") or device_name
                    recorded_at = fields.get("recorded_at") or recorded_at
                    capture_mode = fields.get("capture_mode") or capture_mode
                    is_highlight = (
                        fields.get("is_highlight", "").lower() in ("1", "true", "yes")
                        or is_highlight
                    )
                    highlight_note = fields.get("highlight_note") or highlight_note
                    codec = fields.get("codec") or codec
                    mime = part_mime.lower()
                elif mime == "application/json":
                    data = json.loads(raw_body.decode("utf-8"))
                    if not isinstance(data, dict):
                        self._send_json(400, {"ok": False, "error": "json_body_must_be_object"})
                        return
                    vendor = sanitize_vendor(str(data.get("vendor") or vendor), default=vendor)
                    device_id = str(data.get("device_id") or data.get("uid") or device_id).strip()
                    device_name = str(data.get("device_name") or device_name).strip()
                    recorded_at = str(data.get("recorded_at") or recorded_at).strip()
                    capture_mode = str(data.get("capture_mode") or capture_mode).strip().lower()
                    is_highlight = bool(data.get("is_highlight", is_highlight))
                    highlight_note = str(data.get("highlight_note") or highlight_note).strip()
                    codec = str(data.get("codec") or codec).strip().lower()
                    filename = str(data.get("filename") or filename).strip()
                    if data.get("sample_rate"):
                        sample_rate_q = str(data["sample_rate"])
                    if data.get("channels"):
                        channels_q = str(data["channels"])

                    if data.get("audio_base64"):
                        audio_bytes = base64.b64decode(str(data["audio_base64"]))
                    elif data.get("audio_url"):
                        dl_url = str(data["audio_url"]).strip()
                        parsed_dl = urllib.parse.urlsplit(dl_url)
                        dl_host = (parsed_dl.hostname or "").lower().rstrip(".")
                        if parsed_dl.scheme.lower() not in ("http", "https") or not dl_host:
                            self._send_json(400, {"ok": False, "error": "invalid_audio_url_scheme"})
                            return
                        if os.environ.get("ECHOBEAN_ALLOW_LOCALHOST_WEBHOOK", "") != "1":
                            if dl_host in ("localhost", "localhost.localdomain", "metadata.google.internal") or dl_host.endswith(".local"):
                                self._send_json(400, {"ok": False, "error": "blocked_audio_url_host"})
                                return
                            try:
                                ip_obj = ipaddress.ip_address(dl_host)
                            except ValueError:
                                ip_obj = None
                            if ip_obj is not None and (
                                ip_obj.is_private
                                or ip_obj.is_loopback
                                or ip_obj.is_link_local
                                or ip_obj.is_reserved
                                or ip_obj.is_multicast
                                or ip_obj.is_unspecified
                            ):
                                self._send_json(400, {"ok": False, "error": "blocked_audio_url_ip"})
                                return
                            if ip_obj is None:
                                try:
                                    for info in socket.getaddrinfo(dl_host, parsed_dl.port or 443, type=socket.SOCK_STREAM):
                                        if info[4]:
                                            r_ip = ipaddress.ip_address(info[4][0])
                                            if (
                                                r_ip.is_private
                                                or r_ip.is_loopback
                                                or r_ip.is_link_local
                                                or r_ip.is_reserved
                                                or r_ip.is_multicast
                                                or r_ip.is_unspecified
                                            ):
                                                self._send_json(400, {"ok": False, "error": "blocked_audio_url_ip"})
                                                return
                                except socket.gaierror:
                                    pass
                        dl_resp = fetcher("GET", dl_url, {}, None, 60.0)
                        if dl_resp.status_code < 200 or dl_resp.status_code >= 300:
                            self._send_json(502, {"ok": False, "error": f"audio_url_fetch_http_{dl_resp.status_code}"})
                            return
                        if len(dl_resp.body) > 100 * 1024 * 1024:
                            self._send_json(413, {"ok": False, "error": "audio_url_too_large"})
                            return
                        audio_bytes = dl_resp.body
                        if not filename:
                            filename = Path(parsed_dl.path).name
                    else:
                        self._send_json(400, {"ok": False, "error": "json_requires_audio_base64_or_audio_url"})
                        return
                else:
                    # Raw binary audio push (e.g., Omi audio bytes webhook)
                    audio_bytes = raw_body
            except Exception as exc:
                self._send_json(400, {"ok": False, "error": f"payload_parse_error: {exc}"})
                return

            if not audio_bytes:
                self._send_json(400, {"ok": False, "error": "empty_audio"})
                return

            # Wrap raw PCM16 pushes (such as Omi ?sample_rate=16000 raw bytes) into standard WAV
            is_raw_pcm = (
                codec in ("pcm", "pcm16", "l16")
                or mime in ("audio/pcm", "audio/l16")
                or (bool(sample_rate_q) and not looks_like_audio_container(audio_bytes))
            )
            if is_raw_pcm:
                sr = int(sample_rate_q) if sample_rate_q.isdigit() else 16000
                ch = int(channels_q) if channels_q.isdigit() else 1
                audio_bytes = wrap_pcm16_as_wav(audio_bytes, sample_rate=sr, channels=ch)
                codec = "wav"
                if not filename or Path(filename).suffix.lower() not in SUPPORTED_AUDIO_EXTENSIONS:
                    filename = f"{vendor}_{int(time.time())}.wav"
            else:
                ext = Path(filename).suffix.lower() if filename else ""
                if ext not in SUPPORTED_AUDIO_EXTENSIONS:
                    guessed_ext = CONTENT_TYPE_TO_EXT.get(mime, f".{codec}" if codec else ".wav")
                    if guessed_ext not in SUPPORTED_AUDIO_EXTENSIONS:
                        guessed_ext = ".wav"
                    filename = f"{vendor}_{int(time.time())}{guessed_ext}"

            sha256 = compute_bytes_sha256(audio_bytes)
            hw_id = f"{vendor}_wh_{sha256[:16]}"
            if store.has_sha256(sha256):
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "duplicate": True,
                        "hardware_file_id": hw_id,
                        "sha256": sha256,
                        "safe_to_delete": True,
                    },
                )
                return

            if dry_run:
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "dry_run": True,
                        "vendor": vendor,
                        "device_id": device_id,
                        "filename": filename,
                        "bytes": len(audio_bytes),
                        "sha256": sha256,
                        "hardware_file_id": hw_id,
                    },
                )
                return

            try:
                res = ingest_client.upload_audio_bytes(
                    audio_bytes=audio_bytes,
                    filename=filename,
                    hardware_file_id=hw_id,
                    vendor=vendor,
                    device_id=device_id,
                    device_name=device_name,
                    recorded_at=recorded_at,
                    capture_mode=capture_mode,
                    is_highlight=is_highlight,
                    highlight_note=highlight_note,
                    transport_name="webhook",
                    codec=codec,
                    sync=sync,
                )
                store.mark_synced(
                    sha256=sha256,
                    hardware_file_id=hw_id,
                    vendor=vendor,
                    source_ref=f"webhook:{vendor}:{filename}",
                    task_id=str(res.get("task_id") or ""),
                )
                self._send_json(200, res)
            except Exception as exc:
                self._send_json(502, {"ok": False, "error": str(exc)})

    return http.server.ThreadingHTTPServer((bind, int(port)), WebhookRelayHandler)


# ---------------------------------------------------------------------------
# CLI Entrypoint
# ---------------------------------------------------------------------------


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="plaud_bridge.py",
        description=(
            "Echooooo open-source bridge for Plaud Note / NotePin, OpenPlod BLE dumps, "
            "Sony/iFlytek USB recorders, and Omi/Friend/OpenGlass wearable webhooks."
        ),
    )
    parser.add_argument(
        "--mode",
        choices=("watch", "plaud-api", "webhook-relay"),
        required=True,
        help="Bridge mode: watch | plaud-api | webhook-relay",
    )
    parser.add_argument(
        "--server",
        default=os.environ.get("ECHOBEAN_SERVER", "http://127.0.0.1:8765"),
        help="Echooooo backend base URL (default: http://127.0.0.1:8765)",
    )
    parser.add_argument(
        "--token",
        default=os.environ.get("ECHOBEAN_TOKEN", ""),
        help="Optional Echooooo pairing token (X-EchoBean-Token)",
    )
    parser.add_argument(
        "--state-file",
        type=Path,
        default=DEFAULT_STATE_PATH,
        help="SQLite (.db) or JSON (.json) deduplication state path",
    )
    parser.add_argument(
        "--vendor",
        default="plaud",
        help="Vendor tag for watch/webhook mode (e.g. plaud, sony, iflytek, omi, wearable)",
    )
    parser.add_argument("--device-id", default="", help="Override device_id sent to Echooooo")
    parser.add_argument("--device-name", default="", help="Override device_name sent to Echooooo")
    parser.add_argument(
        "--capture-mode",
        choices=("ambient", "call"),
        default="ambient",
        help="Default capture_mode tag (ambient | call)",
    )
    parser.add_argument(
        "--sync",
        action="store_true",
        help="Pass sync=1 to wait for local SenseVoice ASR completion before returning",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Discover/parse items and print plan without uploading or mutating dedup state",
    )
    parser.add_argument(
        "--once",
        action="store_true",
        help="Run one scan/pull pass and exit (watch & plaud-api modes)",
    )
    parser.add_argument(
        "--poll-sec",
        type=float,
        default=10.0,
        help="Polling interval in seconds for continuous watch / plaud-api modes (default: 10)",
    )

    # Watch mode options
    parser.add_argument(
        "--dir",
        dest="dirs",
        action="append",
        default=[],
        help="Directory to watch (repeatable, required in --mode watch)",
    )

    # Plaud Cloud API mode options
    parser.add_argument(
        "--plaud-api-base",
        default=os.environ.get("PLAUD_API_BASE", "https://api.plaud.ai"),
        help="Plaud API base URL (env: PLAUD_API_BASE, default: https://api.plaud.ai)",
    )
    parser.add_argument(
        "--plaud-token",
        default=os.environ.get("PLAUD_ACCESS_TOKEN", ""),
        help="User-supplied Plaud access token (env: PLAUD_ACCESS_TOKEN)",
    )
    parser.add_argument(
        "--plaud-list-path",
        default=os.environ.get("PLAUD_LIST_PATH", "/file/simple/web"),
        help="Plaud recordings list endpoint path (default: /file/simple/web)",
    )
    parser.add_argument(
        "--limit",
        type=int,
        default=20,
        help="Maximum recordings to pull per pass in plaud-api mode (default: 20)",
    )
    parser.add_argument(
        "--since",
        default="",
        help="Optional ISO date/time lower bound for plaud-api mode (e.g. 2026-01-01)",
    )
    parser.add_argument(
        "--save-audio-dir",
        type=Path,
        default=None,
        help="Optional directory to keep a local archive copy of downloaded Plaud audio",
    )

    # Webhook relay mode options
    parser.add_argument(
        "--bind",
        default="127.0.0.1",
        help="Bind host for --mode webhook-relay (default: 127.0.0.1)",
    )
    parser.add_argument(
        "--port",
        type=int,
        default=8789,
        help="Listen port for --mode webhook-relay (default: 8789)",
    )
    parser.add_argument(
        "--relay-token",
        default=os.environ.get("ECHOBEAN_RELAY_TOKEN", ""),
        help="Optional shared secret required by webhook-relay callers",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    store = DedupStore(args.state_file)
    ingest_client = EchoooooIngestClient(args.server, token=args.token)
    stop_event = threading.Event()

    def _handle_signal(_signum: int, _frame: Any) -> None:
        stop_event.set()

    if threading.current_thread() is threading.main_thread():
        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                signal.signal(sig, _handle_signal)
            except (ValueError, OSError):
                pass

    if args.mode == "watch":
        if not args.dirs:
            parser.error("--mode watch requires at least one --dir <path>")
        bridge = WatchBridge(
            dirs=[Path(d) for d in args.dirs],
            ingest_client=ingest_client,
            store=store,
            vendor=args.vendor,
            device_id=args.device_id,
            device_name=args.device_name,
            capture_mode=args.capture_mode,
            sync=args.sync,
        )
        if args.once or args.dry_run:
            summary = bridge.scan_once(dry_run=args.dry_run, skip_stability_check=True)
            print(json.dumps(summary, ensure_ascii=False, indent=2))
            return 0 if summary["ok"] else 1

        poll = max(1.0, float(args.poll_sec))
        while not stop_event.is_set():
            summary = bridge.scan_once(dry_run=False, skip_stability_check=False)
            if summary["uploaded_count"] > 0 or summary["error_count"] > 0:
                print(json.dumps(summary, ensure_ascii=False), flush=True)
            stop_event.wait(timeout=poll)
        return 0

    if args.mode == "plaud-api":
        if not args.plaud_token.strip():
            parser.error(
                "--mode plaud-api requires --plaud-token or PLAUD_ACCESS_TOKEN environment variable"
            )
        bridge = PlaudCloudBridge(
            access_token=args.plaud_token,
            ingest_client=ingest_client,
            store=store,
            api_base=args.plaud_api_base,
            list_path=args.plaud_list_path,
            device_id=args.device_id or "plaud-cloud-bridge",
            device_name=args.device_name or "Plaud Cloud Bridge",
            sync=args.sync,
            save_audio_dir=args.save_audio_dir,
        )
        if args.once or args.dry_run:
            summary = bridge.pull_once(
                limit=args.limit,
                since_iso=args.since,
                dry_run=args.dry_run,
            )
            print(json.dumps(summary, ensure_ascii=False, indent=2))
            return 0 if summary["ok"] else 1

        poll = max(5.0, float(args.poll_sec))
        while not stop_event.is_set():
            summary = bridge.pull_once(limit=args.limit, since_iso=args.since, dry_run=False)
            if summary["uploaded_count"] > 0 or summary["error_count"] > 0:
                print(json.dumps(summary, ensure_ascii=False), flush=True)
            stop_event.wait(timeout=poll)
        return 0

    if args.mode == "webhook-relay":
        vendor = args.vendor if args.vendor != "plaud" else "omi"
        server = create_webhook_relay_server(
            bind=args.bind,
            port=args.port,
            ingest_client=ingest_client,
            store=store,
            default_vendor=vendor,
            relay_token=args.relay_token,
            sync=args.sync,
            dry_run=args.dry_run,
        )
        print(
            json.dumps(
                {
                    "ok": True,
                    "mode": "webhook-relay",
                    "listening": f"http://{args.bind}:{args.port}/webhook",
                    "target": ingest_client.server_url,
                    "default_vendor": vendor,
                    "dry_run": args.dry_run,
                },
                ensure_ascii=False,
            ),
            flush=True,
        )
        def _watch_stop() -> None:
            stop_event.wait()
            server.shutdown()

        threading.Thread(target=_watch_stop, daemon=True).start()
        try:
            server.serve_forever(poll_interval=0.5)
        except KeyboardInterrupt:
            pass
        finally:
            stop_event.set()
            server.server_close()
        return 0

    return 2


if __name__ == "__main__":
    sys.exit(main())
