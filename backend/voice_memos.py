"""Apple Voice Memos (iPhone / Apple Watch / Mac via iCloud) bridge for Echooooo."""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import sqlite3
import struct
import threading
import time
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable
from urllib.parse import quote as url_quote

from backend import storage
from backend.config import EchoBeanConfig, load_config, resolve_path, temporary_directory

_MAX_VOICE_MEMO_BYTES = 200 * 1024 * 1024

COREDATA_EPOCH_OFFSET = 978307200.0
VOICE_MEMOS_AUDIO_EXTENSIONS = (".m4a", ".qta", ".mp4", ".caf", ".aac", ".wav", ".mp3")
_IGNORED_FILES_RE = re.compile(r"(?:-track\d+\.waveform$|\.tmp$|\.part$|\.crdownload$)", re.IGNORECASE)
_CONTAINER_BOXES = frozenset({b"moov", b"trak", b"mdia", b"minf", b"stbl", b"udta", b"meta", b"ilst", b"----"})
_MAX_TSRP_SCAN_BYTES = 16 * 1024 * 1024
_MAX_JSON_PAYLOAD_BYTES = 2 * 1024 * 1024


def default_voice_memos_dirs() -> list[Path]:
    """Return standard macOS Apple Voice Memos library directories in priority order."""
    env_dir = os.environ.get("ECHOBEAN_VOICE_MEMOS_DIR", "").strip()
    if env_dir:
        return [Path(env_dir).expanduser()]
    home = Path.home()
    return [
        home / "Library" / "Group Containers" / "group.com.apple.VoiceMemos.shared" / "Recordings",
        home / "Library" / "Application Support" / "com.apple.voicememos" / "Recordings",
    ]


def resolve_voice_memos_dir(cfg: EchoBeanConfig | None = None) -> Path:
    """Resolve active Apple Voice Memos Recordings directory."""
    env_dir = os.environ.get("ECHOBEAN_VOICE_MEMOS_DIR", "").strip()
    if env_dir:
        return Path(env_dir).expanduser()
    if cfg and (cfg.voice_memos_dir or "").strip():
        return resolve_path(cfg.voice_memos_dir)
    candidates = default_voice_memos_dirs()
    for cand in candidates:
        try:
            if cand.exists():
                return cand
        except PermissionError:
            return cand
        except OSError:
            continue
    return candidates[0]


def _epoch_to_local_iso(epoch_sec: float) -> str:
    return datetime.fromtimestamp(epoch_sec, tz=timezone.utc).astimezone().isoformat(timespec="seconds")


def _clean_title_candidate(raw: Any, fallback: str) -> str:
    if isinstance(raw, bytes):
        text = raw.decode("utf-8", errors="ignore").strip()
    else:
        text = str(raw or "").strip()
    if not text:
        return fallback
    # Ignore pure ISO timestamp strings stored in ZCUSTOMLABEL when a nicer fallback exists
    if re.fullmatch(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z?", text):
        return fallback
    return text[:120]


def _join_attributed_runs(attributed: Any) -> str:
    """Extract clean readable text from Apple Voice Memos `tsrp` JSON `attributedString`."""
    if isinstance(attributed, str):
        return re.sub(r"\s+", " ", attributed).strip()
    if isinstance(attributed, dict):
        # Apple Foundation.AttributedString Codable schema: {"runs": ["text", attrIdx, ...], "attributeTable": [...]}
        if "runs" in attributed:
            return _join_attributed_runs(attributed.get("runs"))
        if isinstance(attributed.get("string"), str):
            return re.sub(r"\s+", " ", attributed["string"]).strip()
        return ""
    if not isinstance(attributed, list):
        return ""
    tokens: list[str] = []
    for item in attributed:
        if isinstance(item, str):
            val = item
        elif isinstance(item, dict) and isinstance(item.get("string"), str):
            val = item["string"]
        else:
            continue
        if not val:
            continue
        if not tokens:
            tokens.append(val)
            continue
        prev = tokens[-1]
        # Preserve space between ASCII word characters; avoid spurious spaces between CJK glyphs
        if (
            prev
            and val
            and prev[-1].isascii()
            and val[0].isascii()
            and prev[-1].isalnum()
            and val[0].isalnum()
        ):
            tokens.append(" " + val)
        else:
            tokens.append(val)
    merged = "".join(tokens)
    return re.sub(r"[ \t]+", " ", merged).strip()


def _parse_tsrp_payload(raw_payload: bytes) -> str:
    """Decode a JSON payload extracted from an Apple `tsrp` MP4 atom."""
    start = raw_payload.find(b"{")
    if start < 0:
        return ""
    trimmed = raw_payload[start : start + _MAX_JSON_PAYLOAD_BYTES]
    text = trimmed.decode("utf-8", errors="ignore")
    # Try direct decode first, else walk brace depth for trailing padding bytes
    try:
        obj = json.loads(text)
    except json.JSONDecodeError:
        depth = 0
        in_str = False
        esc = False
        end_idx = -1
        for i, ch in enumerate(text):
            if esc:
                esc = False
                continue
            if ch == "\\" and in_str:
                esc = True
                continue
            if ch == '"':
                in_str = not in_str
                continue
            if not in_str:
                if ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                    if depth == 0:
                        end_idx = i + 1
                        break
        if end_idx <= 0:
            return ""
        try:
            obj = json.loads(text[:end_idx])
        except json.JSONDecodeError:
            return ""
    if not isinstance(obj, dict):
        return ""
    return _join_attributed_runs(obj.get("attributedString"))


def _scan_mp4_boxes(buf: memoryview, start: int, end: int, depth: int = 0) -> bytes | None:
    if depth > 8:
        return None
    pos = start
    while pos + 8 <= end:
        size32 = struct.unpack_from(">I", buf, pos)[0]
        box_type = bytes(buf[pos + 4 : pos + 8])
        hdr_len = 8
        if size32 == 1:
            if pos + 16 > end:
                break
            box_size = struct.unpack_from(">Q", buf, pos + 8)[0]
            hdr_len = 16
        elif size32 == 0:
            box_size = end - pos
        else:
            box_size = size32
        if box_size < hdr_len or pos + box_size > end:
            break
        payload_start = pos + hdr_len
        payload_end = pos + box_size
        if box_type == b"tsrp":
            return bytes(buf[payload_start:payload_end])
        if box_type in _CONTAINER_BOXES:
            inner_start = payload_start + 4 if box_type == b"meta" and payload_start + 4 <= payload_end else payload_start
            found = _scan_mp4_boxes(buf, inner_start, payload_end, depth + 1)
            if found is not None:
                return found
        pos = payload_end
    return None


def _read_moov_box_bytes(audio_path: Path, file_size: int) -> bytes | None:
    """Seek across top-level MP4/QuickTime boxes in O(boxes) without loading mdat audio bytes."""
    max_moov_bytes = 32 * 1024 * 1024
    try:
        with audio_path.open("rb") as fh:
            pos = 0
            for _ in range(128):
                if pos + 8 > file_size:
                    break
                fh.seek(pos)
                hdr = fh.read(8)
                if len(hdr) < 8:
                    break
                size32, box_type = struct.unpack(">I4s", hdr)
                hdr_len = 8
                if size32 == 1:
                    ext = fh.read(8)
                    if len(ext) < 8:
                        break
                    box_size = struct.unpack(">Q", ext)[0]
                    hdr_len = 16
                elif size32 == 0:
                    box_size = file_size - pos
                else:
                    box_size = size32
                if box_size < hdr_len or pos + box_size > file_size:
                    break
                if box_type == b"moov":
                    if box_size > max_moov_bytes:
                        return None
                    fh.seek(pos)
                    return fh.read(box_size)
                pos += box_size
    except OSError:
        return None
    return None


def extract_apple_tsrp_transcript(audio_path: Path) -> str:
    """Extract Apple on-device `tsrp` JSON transcript embedded in `.m4a` or `.qta` files."""
    try:
        size = audio_path.stat().st_size
    except OSError:
        return ""
    if size <= 0:
        return ""

    moov_bytes = _read_moov_box_bytes(audio_path, size)
    if moov_bytes:
        raw_atom = _scan_mp4_boxes(memoryview(moov_bytes), 0, len(moov_bytes))
        if raw_atom:
            parsed = _parse_tsrp_payload(raw_atom)
            if parsed:
                return parsed
        idx = moov_bytes.find(b"tsrp")
        while idx >= 0:
            parsed = _parse_tsrp_payload(moov_bytes[idx + 4 : idx + 4 + _MAX_JSON_PAYLOAD_BYTES])
            if parsed:
                return parsed
            idx = moov_bytes.find(b"tsrp", idx + 4)

    # Fallback when file structure has unaligned metadata near head/tail
    try:
        if size <= _MAX_TSRP_SCAN_BYTES:
            data = audio_path.read_bytes()
        else:
            tail_len = 8 * 1024 * 1024
            with audio_path.open("rb") as fh:
                fh.seek(max(0, size - tail_len))
                data = fh.read(tail_len)
    except OSError:
        return ""

    idx = data.find(b"tsrp")
    while idx >= 0:
        snippet = data[idx + 4 : idx + 4 + _MAX_JSON_PAYLOAD_BYTES]
        parsed = _parse_tsrp_payload(snippet)
        if parsed:
            return parsed
        idx = data.find(b"tsrp", idx + 4)
    return ""


@dataclass(frozen=True)
class VoiceMemoEntry:
    unique_id: str
    hardware_file_id: str
    chunk_id: str
    file_path: Path
    filename: str
    title: str
    recorded_at: str
    recorded_epoch: float
    duration_sec: float
    file_size: int
    file_ext: str
    folder_name: str
    has_apple_transcript: bool
    apple_transcript: str
    already_synced: bool

    def to_public_dict(self) -> dict[str, Any]:
        return {
            "unique_id": self.unique_id,
            "hardware_file_id": self.hardware_file_id,
            "filename": self.filename,
            "title": self.title,
            "recorded_at": self.recorded_at,
            "recorded_epoch": self.recorded_epoch,
            "duration_sec": round(self.duration_sec, 1),
            "file_size": self.file_size,
            "file_ext": self.file_ext,
            "folder_name": self.folder_name,
            "has_apple_transcript": self.has_apple_transcript,
            "apple_transcript_preview": self.apple_transcript[:160] if self.apple_transcript else "",
            "already_synced": self.already_synced,
        }


def _file_quick_id(file_path: Path) -> str:
    digest = hashlib.sha256()
    try:
        with file_path.open("rb") as fh:
            digest.update(fh.read(65536))
            st = os.fstat(fh.fileno())
            digest.update(str(st.st_size).encode("ascii"))
    except OSError:
        digest.update(file_path.name.encode("utf-8", errors="ignore"))
    return digest.hexdigest()[:20]


def _read_cloud_recordings_db(db_path: Path) -> dict[str, dict[str, Any]]:
    """Copy CloudRecordings.db (+WAL/SHM) to a temp dir and read recording metadata safely."""
    meta_by_rel: dict[str, dict[str, Any]] = {}
    if not db_path.is_file():
        return meta_by_rel
    with temporary_directory(prefix="echobean_vm_db_") as tmpdir:
        tmp_db = Path(tmpdir) / "CloudRecordings.db"
        shutil.copy2(db_path, tmp_db)
        for suffix in ("-wal", "-shm"):
            sidecar = Path(f"{db_path}{suffix}")
            if sidecar.is_file():
                shutil.copy2(sidecar, Path(f"{tmp_db}{suffix}"))
        db_uri = f"file:{url_quote(str(tmp_db), safe='/:')}?mode=ro"
        conn = sqlite3.connect(db_uri, uri=True)
        conn.row_factory = sqlite3.Row
        try:
            folder_names: dict[int, str] = {}
            try:
                for frow in conn.execute("SELECT Z_PK, ZENCRYPTEDNAME FROM ZFOLDER"):
                    pk = frow["Z_PK"]
                    name = _clean_title_candidate(frow["ZENCRYPTEDNAME"], "")
                    if pk is not None and name:
                        folder_names[int(pk)] = name
            except sqlite3.Error:
                pass

            rows = conn.execute(
                """
                SELECT ZUNIQUEID, ZPATH, ZDATE, ZDURATION, ZCUSTOMLABEL, ZENCRYPTEDTITLE, ZFOLDER
                FROM ZCLOUDRECORDING
                WHERE ZPATH IS NOT NULL
                ORDER BY ZDATE DESC
                """
            ).fetchall()
            for row in rows:
                rel_path = str(row["ZPATH"] or "").strip()
                if not rel_path:
                    continue
                raw_date = row["ZDATE"]
                epoch = float(raw_date) + COREDATA_EPOCH_OFFSET if raw_date is not None else 0.0
                dur = float(row["ZDURATION"] or 0.0)
                fallback_title = Path(rel_path).stem
                title = _clean_title_candidate(row["ZENCRYPTEDTITLE"], "")
                if not title:
                    title = _clean_title_candidate(row["ZCUSTOMLABEL"], fallback_title)
                folder_pk = row["ZFOLDER"]
                folder_name = folder_names.get(int(folder_pk), "") if folder_pk is not None else ""
                entry_meta = {
                    "unique_id": str(row["ZUNIQUEID"] or "").strip(),
                    "epoch": epoch,
                    "duration_sec": max(0.0, dur),
                    "title": title or fallback_title,
                    "folder_name": folder_name,
                }
                meta_by_rel[rel_path] = entry_meta
                base_name = Path(rel_path).name
                if base_name and base_name not in meta_by_rel:
                    meta_by_rel[base_name] = entry_meta
        finally:
            conn.close()
    return meta_by_rel


def probe_voice_memos_access(cfg: EchoBeanConfig | None = None) -> dict[str, Any]:
    """Check whether Echooooo can read Apple Voice Memos directory and CloudRecordings.db."""
    cfg = cfg or load_config()
    root = resolve_voice_memos_dir(cfg)
    exists = False
    readable = False
    permission_denied = False
    db_present = False
    audio_count = 0
    error = ""

    try:
        exists = root.is_dir()
    except PermissionError as exc:
        permission_denied = True
        error = f"macOS 隐私权限暂未授权读取语音备忘录目录：{exc}"
    except OSError as exc:
        error = str(exc)

    if exists:
        try:
            with os.scandir(root) as it:
                entries = list(it)
            readable = True
            for entry in entries:
                name = entry.name
                if name == "CloudRecordings.db":
                    db_present = True
                if name.startswith(".") or _IGNORED_FILES_RE.search(name):
                    continue
                if entry.is_file() and Path(name).suffix.lower() in VOICE_MEMOS_AUDIO_EXTENSIONS:
                    audio_count += 1
        except PermissionError:
            permission_denied = True
            error = "需要授予 Echooooo 访问「语音备忘录」目录的权限（在弹窗中选择该目录或开启完全磁盘访问权限）。"
        except OSError as exc:
            error = str(exc)

    hint = ""
    if permission_denied:
        hint = "点击「授权语音备忘录目录」选择默认位置，或在系统设置 → 隐私与安全性 → 完全磁盘访问权限中勾选 Echooooo。"
    elif not exists:
        hint = "当前 Mac 未检测到本地语音备忘录缓存；请先在 Mac「语音备忘录」打开一次以开启 iCloud 同步，或使用 iPhone 快捷指令分享音频。"

    return {
        "ok": readable,
        "available": exists and readable,
        "exists": exists,
        "readable": readable,
        "permission_denied": permission_denied,
        "folder": str(root),
        "db_present": db_present,
        "audio_count": audio_count,
        "error": error,
        "hint": hint,
    }


def list_voice_memos(
    cfg: EchoBeanConfig | None = None,
    *,
    limit: int = 40,
    since_epoch: float = 0.0,
    include_transcripts: bool = False,
) -> dict[str, Any]:
    """List recent Apple Voice Memos with deduplication & optional `tsrp` transcript preview."""
    cfg = cfg or load_config()
    probe = probe_voice_memos_access(cfg)
    if not probe["readable"]:
        return {**probe, "items": [], "total_count": 0}

    root = Path(probe["folder"])
    db_meta: dict[str, dict[str, Any]] = {}
    if probe["db_present"]:
        try:
            db_meta = _read_cloud_recordings_db(root / "CloudRecordings.db")
        except Exception:
            db_meta = {}

    records: list[tuple[float, Path, dict[str, Any] | None]] = []
    try:
        for item in root.iterdir():
            if not item.is_file():
                continue
            name = item.name
            if name.startswith(".") or _IGNORED_FILES_RE.search(name):
                continue
            if item.suffix.lower() not in VOICE_MEMOS_AUDIO_EXTENSIONS:
                continue
            try:
                st = item.stat()
            except OSError:
                continue
            if st.st_size <= 0:
                continue
            meta = db_meta.get(name)
            rec_epoch = float(meta["epoch"]) if meta and meta["epoch"] > 0 else float(st.st_mtime)
            if since_epoch > 0 and rec_epoch <= since_epoch:
                continue
            records.append((rec_epoch, item, meta))
    except PermissionError:
        return {
            **probe,
            "ok": False,
            "readable": False,
            "permission_denied": True,
            "items": [],
            "total_count": 0,
        }

    records.sort(key=lambda row: row[0], reverse=True)
    total_count = len(records)
    sliced = records[: max(1, min(200, int(limit)))]

    items: list[dict[str, Any]] = []
    for rec_epoch, file_path, meta in sliced:
        try:
            fsize = file_path.stat().st_size
        except OSError:
            continue
        unique_id = (meta.get("unique_id") if meta else "") or _file_quick_id(file_path)
        hw_id = f"apple_vm_{unique_id}"
        chunk_id = f"hw_apple_voicememos_mac_{hw_id}"
        title = (meta.get("title") if meta else "") or file_path.stem
        duration = float(meta.get("duration_sec") or 0.0) if meta else 0.0
        folder_name = str(meta.get("folder_name") or "") if meta else ""

        tsrp_text = ""
        has_tsrp = False
        if include_transcripts:
            tsrp_text = extract_apple_tsrp_transcript(file_path)
            has_tsrp = bool(tsrp_text)

        entry = VoiceMemoEntry(
            unique_id=unique_id,
            hardware_file_id=hw_id,
            chunk_id=chunk_id,
            file_path=file_path,
            filename=file_path.name,
            title=title,
            recorded_at=_epoch_to_local_iso(rec_epoch),
            recorded_epoch=rec_epoch,
            duration_sec=duration,
            file_size=fsize,
            file_ext=file_path.suffix.lower().lstrip("."),
            folder_name=folder_name,
            has_apple_transcript=has_tsrp,
            apple_transcript=tsrp_text,
            already_synced=storage.has_chunk_id(chunk_id),
        )
        items.append(entry.to_public_dict())

    return {
        **probe,
        "items": items,
        "total_count": total_count,
    }


def sync_voice_memos(
    *,
    ingest_callback: Callable[..., dict[str, Any]],
    cfg: EchoBeanConfig | None = None,
    unique_ids: list[str] | None = None,
    limit: int = 10,
    since_epoch: float = 0.0,
    sync: bool = False,
) -> dict[str, Any]:
    """Import selected or new Apple Voice Memos into Echooooo idempotently."""
    cfg = cfg or load_config()
    listing = list_voice_memos(
        cfg,
        limit=200 if unique_ids else max(1, min(50, limit)),
        since_epoch=0.0 if unique_ids else since_epoch,
        include_transcripts=False,
    )
    if not listing["readable"]:
        return {
            "ok": False,
            "ingested_count": 0,
            "skipped_count": 0,
            "tasks": [],
            "error": listing.get("error") or "无法读取语音备忘录目录",
        }

    root = Path(listing["folder"])
    wanted_ids = {u.strip() for u in (unique_ids or []) if u.strip()}
    candidates = listing["items"]
    if wanted_ids:
        candidates = [item for item in candidates if item["unique_id"] in wanted_ids or item["hardware_file_id"] in wanted_ids]
    else:
        candidates = candidates[: max(1, min(50, limit))]

    ingested_tasks: list[dict[str, Any]] = []
    skipped_count = 0
    errors: list[str] = []

    for item in candidates:
        if item["already_synced"]:
            skipped_count += 1
            continue
        file_path = root / item["filename"]
        if not file_path.is_file():
            continue
        try:
            st_size = file_path.stat().st_size
            if st_size > _MAX_VOICE_MEMO_BYTES:
                errors.append(f"{item['filename']}: 文件超过 200 MB 安全上限，已跳过")
                continue
            raw_bytes = file_path.read_bytes()
        except OSError as exc:
            errors.append(f"{item['filename']}: {exc}")
            continue
        if not raw_bytes:
            skipped_count += 1
            continue

        apple_transcript = ""
        if cfg.voice_memos_prefer_apple_transcript:
            apple_transcript = extract_apple_tsrp_transcript(file_path)

        chunk_id = f"hw_apple_voicememos_mac_{item['hardware_file_id']}"
        try:
            res = ingest_callback(
                raw_bytes=raw_bytes,
                chunk_id=chunk_id,
                filename=item["filename"],
                codec=item["file_ext"],
                recorded_at=item["recorded_at"],
                duration_sec=float(item.get("duration_sec") or 0.0),
                is_highlight=False,
                highlight_note="",
                device_type="apple_voicememos",
                vendor="apple_voicememos",
                device_id="apple-voice-memos",
                device_name="Apple 语音备忘录",
                session_label=item.get("folder_name") or "iPhone / Watch · 语音备忘录",
                hardware_file_id=item["hardware_file_id"],
                capture_mode="ambient",
                transport="icloud",
                title_override=item["title"],
                prebuilt_transcript=apple_transcript,
                prebuilt_asr_engine="apple_tsrp" if apple_transcript else "",
                sync=sync,
            )
            if res.get("duplicate"):
                skipped_count += 1
            else:
                ingested_tasks.append(
                    {
                        "task_id": res.get("task_id"),
                        "title": item["title"],
                        "used_apple_transcript": bool(apple_transcript),
                    }
                )
        except Exception as exc:
            errors.append(f"{item['filename']}: {exc}")

    return {
        "ok": True,
        "ingested_count": len(ingested_tasks),
        "skipped_count": skipped_count,
        "tasks": ingested_tasks,
        "errors": errors,
    }


class VoiceMemosSyncService:
    """Background incremental poller for Apple Voice Memos synced via iCloud."""

    def __init__(
        self,
        *,
        enabled: bool = False,
        poll_sec: int = 15,
        since_epoch: float = 0.0,
        ingest_callback: Callable[..., dict[str, Any]] | None = None,
        on_ingested_callback: Callable[[int], None] | None = None,
    ) -> None:
        self._lock = threading.RLock()
        self._stop_event = threading.Event()
        self._thread: threading.Thread | None = None
        self._enabled = bool(enabled)
        self._poll_sec = max(5, min(600, int(poll_sec or 15)))
        self._since_epoch = max(0.0, float(since_epoch or 0.0))
        self._ingest_callback = ingest_callback
        self._on_ingested_callback = on_ingested_callback
        self._last_scan_at: str | None = None
        self._last_error: str = ""
        self._synced_count: int = 0

    def configure(
        self,
        *,
        enabled: bool | None = None,
        poll_sec: int | None = None,
        since_epoch: float | None = None,
    ) -> None:
        with self._lock:
            if enabled is not None:
                self._enabled = bool(enabled)
            if poll_sec is not None:
                self._poll_sec = max(5, min(600, int(poll_sec)))
            if since_epoch is not None:
                self._since_epoch = max(0.0, float(since_epoch))

    def start(self) -> None:
        with self._lock:
            if not self._enabled:
                return
            if self._thread is not None and self._thread.is_alive():
                return
            self._stop_event.clear()
            self._thread = threading.Thread(
                target=self._run_loop,
                name="echobean-voice-memos",
                daemon=True,
            )
            self._thread.start()

    def stop(self, timeout: float = 2.0) -> None:
        with self._lock:
            self._stop_event.set()
            t = self._thread
            self._thread = None
        if t is not None and t.is_alive():
            t.join(timeout=timeout)

    def reload(self, *, enabled: bool, poll_sec: int, since_epoch: float) -> None:
        self.stop()
        self.configure(enabled=enabled, poll_sec=poll_sec, since_epoch=since_epoch)
        if enabled:
            self.start()

    def get_status(self, *, probe: bool = False) -> dict[str, Any]:
        cfg = load_config()
        has_explicit_dir = bool(
            (cfg.voice_memos_dir or "").strip()
            or os.environ.get("ECHOBEAN_VOICE_MEMOS_DIR", "").strip()
        )
        should_probe = bool(probe or self._enabled or cfg.voice_memos_enabled or has_explicit_dir)
        if should_probe:
            probe_data = probe_voice_memos_access(cfg)
            probe_data["probed"] = True
        else:
            default_folder = default_voice_memos_dirs()[0]
            probe_data = {
                "ok": False,
                "available": False,
                "exists": False,
                "readable": False,
                "permission_denied": False,
                "folder": str(default_folder),
                "db_present": False,
                "audio_count": 0,
                "error": "",
                "hint": "语音备忘录同步未开启；启用或点击探测目录时再按需检查系统权限。",
                "probed": False,
            }
        with self._lock:
            return {
                **probe_data,
                "enabled": self._enabled,
                "running": bool(self._thread is not None and self._thread.is_alive()),
                "poll_sec": self._poll_sec,
                "since_epoch": self._since_epoch,
                "last_scan_at": self._last_scan_at,
                "synced_count": self._synced_count,
                "last_error": self._last_error or probe_data.get("error") or "",
            }

    def _run_loop(self) -> None:
        if self._stop_event.wait(timeout=1.0):
            return
        while not self._stop_event.is_set():
            with self._lock:
                enabled = self._enabled
                poll_sec = self._poll_sec
                since_epoch = self._since_epoch
                ingest_cb = self._ingest_callback
                notify_cb = self._on_ingested_callback
            if enabled and ingest_cb is not None:
                try:
                    cfg = load_config()
                    effective_since = since_epoch if since_epoch > 0 else (time.time() - 86400.0)
                    res = sync_voice_memos(
                        ingest_callback=ingest_cb,
                        cfg=cfg,
                        limit=20,
                        since_epoch=effective_since,
                        sync=False,
                    )
                    with self._lock:
                        self._last_scan_at = datetime.now().astimezone().isoformat(timespec="seconds")
                        self._last_error = "" if res.get("ok") else str(res.get("error") or "")
                        self._synced_count += int(res.get("ingested_count") or 0)
                    if res.get("ingested_count", 0) > 0 and notify_cb is not None:
                        notify_cb(int(res["ingested_count"]))
                except Exception as exc:
                    with self._lock:
                        self._last_error = str(exc)
            if self._stop_event.wait(timeout=poll_sec):
                break
