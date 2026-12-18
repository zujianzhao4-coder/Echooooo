"""Background Watch Folder scanner for zero-credential audio ingestion (Track B)."""

from __future__ import annotations

import hashlib
import threading
import time
from datetime import datetime
from pathlib import Path
from typing import Any, Callable

from backend import storage
from backend.config import resolve_path

SUPPORTED_AUDIO_EXTENSIONS = (".m4a", ".qta", ".mp3", ".wav", ".opus", ".ogg", ".aac", ".flac", ".caf", ".aiff")
_IGNORED_SUFFIXES = (".tmp", ".part", ".crdownload", ".download", ".waveform")


def _safe_mtime(path: Path) -> float:
    try:
        return path.stat().st_mtime
    except OSError:
        return 0.0


def compute_file_sha256(file_path: Path) -> str:
    """Compute SHA-256 hex digest of a file in streaming 64KB chunks."""
    digest = hashlib.sha256()
    with file_path.open("rb") as fh:
        while True:
            chunk = fh.read(65536)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def _mtime_to_local_iso(mtime: float) -> str:
    return datetime.fromtimestamp(mtime).astimezone().isoformat(timespec="seconds")


class WatchFolderService:
    """Thread-safe daemon poller + on-demand scanner for exported hardware/desktop audio folders."""

    def __init__(
        self,
        *,
        folders: list[str] | None = None,
        poll_sec: int = 5,
        enabled: bool = True,
        ingest_callback: Callable[..., dict[str, Any]] | None = None,
        is_seen_callback: Callable[[str, str], bool] | None = None,
        mark_seen_callback: Callable[..., None] | None = None,
        min_file_age_sec: float = 0.8,
    ) -> None:
        self._state_lock = threading.RLock()
        self._scan_lock = threading.Lock()
        self._stop_event = threading.Event()
        self._thread: threading.Thread | None = None

        self._enabled = bool(enabled)
        self._folders = self._normalize_folders(folders or [])
        self._poll_sec = max(2, min(300, int(poll_sec or 5)))
        self._min_file_age_sec = max(0.0, float(min_file_age_sec))

        self._ingest_callback = ingest_callback
        self._is_seen_callback = is_seen_callback
        self._mark_seen_callback = mark_seen_callback

        self._last_scan_at: str | None = None
        self._processed_count: int = 0
        self._recent_files: list[dict[str, Any]] = []
        self._last_error: str | None = None
        self._pending_sizes: dict[str, tuple[int, int]] = {}
        self._seen_file_sigs: dict[str, tuple[int, int]] = {}
        self._has_pending_files: bool = False

    @staticmethod
    def _normalize_folders(folders: list[str]) -> list[str]:
        return list(dict.fromkeys(str(f).strip() for f in folders if str(f).strip()))

    def configure(
        self,
        *,
        enabled: bool | None = None,
        folders: list[str] | None = None,
        poll_sec: int | None = None,
        ingest_callback: Callable[..., dict[str, Any]] | None = None,
    ) -> None:
        with self._state_lock:
            if enabled is not None:
                self._enabled = bool(enabled)
            if folders is not None:
                self._folders = self._normalize_folders(folders)
            if poll_sec is not None:
                self._poll_sec = max(2, min(300, int(poll_sec)))
            if ingest_callback is not None:
                self._ingest_callback = ingest_callback

    def start(self) -> None:
        with self._state_lock:
            if not self._enabled:
                return
            if self._thread is not None and self._thread.is_alive():
                return
            self._stop_event.clear()
            self._thread = threading.Thread(
                target=self._run_loop,
                name="echobean-watch-folder",
                daemon=True,
            )
            self._thread.start()

    def stop(self, timeout: float = 3.0) -> None:
        with self._state_lock:
            self._stop_event.set()
            thread = self._thread
            self._thread = None
        if thread is not None and thread.is_alive():
            thread.join(timeout=timeout)

    def reload(
        self,
        *,
        enabled: bool | None = None,
        folders: list[str] | None = None,
        poll_sec: int | None = None,
    ) -> None:
        self.stop()
        self.configure(enabled=enabled, folders=folders, poll_sec=poll_sec)
        if self._enabled:
            self.start()

    def _run_loop(self) -> None:
        # Short initial delay lets server lifespan finish binding before first disk scan.
        if self._stop_event.wait(timeout=0.25):
            return
        while not self._stop_event.is_set():
            with self._state_lock:
                should_scan = self._enabled and bool(self._folders)
                poll_interval = self._poll_sec
            if should_scan:
                try:
                    self.scan_now(sync=False, skip_stability_check=False)
                except Exception as exc:
                    with self._state_lock:
                        self._last_error = str(exc)
            with self._state_lock:
                has_pending = self._has_pending_files
            wait_sec = min(poll_interval, 0.25) if has_pending else poll_interval
            if self._stop_event.wait(timeout=wait_sec):
                break

    def _is_already_seen(self, sha256: str, chunk_id: str) -> bool:
        if self._is_seen_callback is not None:
            return bool(self._is_seen_callback(sha256, chunk_id))
        return storage.is_watch_file_seen(sha256) or storage.has_chunk_id(chunk_id)

    def _mark_seen(
        self,
        *,
        sha256: str,
        file_path: str,
        file_size: int,
        mtime_ns: int,
        chunk_id: str,
        task_id: str,
    ) -> None:
        if self._mark_seen_callback is not None:
            self._mark_seen_callback(
                file_sha256=sha256,
                file_path=file_path,
                file_size=file_size,
                mtime_ns=mtime_ns,
                chunk_id=chunk_id,
                task_id=task_id,
            )
            return
        storage.mark_watch_file_seen(
            file_sha256=sha256,
            file_path=file_path,
            file_size=file_size,
            mtime_ns=mtime_ns,
            chunk_id=chunk_id,
            task_id=task_id,
        )

    def _collect_candidate_files(self, folders: list[str]) -> list[tuple[Path, Path]]:
        candidates: list[tuple[Path, Path]] = []
        seen_resolved: set[str] = set()
        for raw_folder in folders:
            folder_path = resolve_path(raw_folder)
            try:
                if not folder_path.is_dir():
                    continue
                for item in folder_path.rglob("*"):
                    if not item.is_file():
                        continue
                    try:
                        rel_parts = item.relative_to(folder_path).parts
                    except ValueError:
                        rel_parts = (item.name,)
                    if any(part.startswith(".") for part in rel_parts):
                        continue
                    low_name = item.name.lower()
                    if low_name.endswith(_IGNORED_SUFFIXES):
                        continue
                    if item.suffix.lower() not in SUPPORTED_AUDIO_EXTENSIONS:
                        continue
                    resolved_key = str(item.resolve())
                    if resolved_key in seen_resolved:
                        continue
                    seen_resolved.add(resolved_key)
                    candidates.append((folder_path, item))
            except OSError:
                continue
        candidates.sort(key=lambda pair: (_safe_mtime(pair[1]), str(pair[1])))
        return candidates

    def scan_now(
        self,
        *,
        sync: bool = False,
        skip_stability_check: bool = True,
    ) -> dict[str, Any]:
        """Scan configured watch folders once, deduplicating by SHA-256 and chunk_id."""
        with self._scan_lock:
            with self._state_lock:
                folders = list(self._folders)
                ingest_cb = self._ingest_callback

            if ingest_cb is None:
                raise RuntimeError("WatchFolderService ingest_callback is not configured")

            scanned_files = 0
            ingested_count = 0
            skipped_count = 0
            ingested_tasks: list[dict[str, Any]] = []
            errors: list[str] = []

            seen_candidates: set[str] = set()
            for folder_path, file_path in self._collect_candidate_files(folders):
                try:
                    st = file_path.stat()
                except OSError as exc:
                    errors.append(f"{file_path.name}: {exc}")
                    continue

                if st.st_size <= 0:
                    skipped_count += 1
                    continue

                file_key = str(file_path)
                seen_candidates.add(file_key)
                if not skip_stability_check:
                    sig = (st.st_size, st.st_mtime_ns)
                    prev = self._pending_sizes.get(file_key)
                    if prev is not None:
                        if prev != sig:
                            self._pending_sizes[file_key] = sig
                            skipped_count += 1
                            continue
                    elif (time.time() - st.st_mtime) < self._min_file_age_sec:
                        self._pending_sizes[file_key] = sig
                        skipped_count += 1
                        continue
                self._pending_sizes.pop(file_key, None)

                scanned_files += 1
                try:
                    file_sig = (st.st_size, st.st_mtime_ns)
                    if self._seen_file_sigs.get(file_key) == file_sig or (
                        self._is_seen_callback is None
                        and storage.is_watch_file_stat_seen(file_key, st.st_size, st.st_mtime_ns)
                    ):
                        self._seen_file_sigs[file_key] = file_sig
                        skipped_count += 1
                        continue

                    if st.st_size > 200 * 1024 * 1024:
                        errors.append(f"{file_path.name}: 文件超过 200 MB 安全上限，已跳过")
                        continue

                    sha256 = compute_file_sha256(file_path)
                    chunk_id = f"watch_{sha256[:24]}"
                    if self._is_already_seen(sha256, chunk_id):
                        self._seen_file_sigs[file_key] = file_sig
                        skipped_count += 1
                        continue

                    raw_bytes = file_path.read_bytes()
                    if not raw_bytes:
                        skipped_count += 1
                        continue

                    recorded_at = _mtime_to_local_iso(st.st_mtime)
                    res = ingest_cb(
                        raw_bytes=raw_bytes,
                        chunk_id=chunk_id,
                        filename=file_path.name,
                        recorded_at=recorded_at,
                        device_type="watch_folder",
                        device_id="watch-folder",
                        device_name=f"WatchFolder ({folder_path.name})",
                        transport="folder",
                        sync=sync,
                    )
                    task_id = str(res.get("task_id") or "")
                    self._mark_seen(
                        sha256=sha256,
                        file_path=file_key,
                        file_size=st.st_size,
                        mtime_ns=st.st_mtime_ns,
                        chunk_id=chunk_id,
                        task_id=task_id,
                    )
                    self._seen_file_sigs[file_key] = file_sig

                    if res.get("duplicate"):
                        skipped_count += 1
                    else:
                        ingested_count += 1
                        record = {
                            "task_id": task_id,
                            "chunk_id": chunk_id,
                            "sha256": sha256,
                            "file_name": file_path.name,
                            "file_path": file_key,
                            "status": res.get("status", "queued"),
                            "transcript": res.get("transcript", ""),
                            "recorded_at": recorded_at,
                            "ingested_at": storage.now_iso(),
                            "error": res.get("error"),
                        }
                        ingested_tasks.append(record)
                        with self._state_lock:
                            self._processed_count += 1
                            self._recent_files.insert(0, record)
                            self._recent_files = self._recent_files[:20]
                except Exception as exc:
                    errors.append(f"{file_path.name}: {exc}")

            for stale_key in [k for k in self._pending_sizes if k not in seen_candidates]:
                self._pending_sizes.pop(stale_key, None)

            with self._state_lock:
                self._last_scan_at = storage.now_iso()
                self._last_error = "; ".join(errors[:5]) if errors else None
                self._has_pending_files = bool(self._pending_sizes)

            return {
                "scanned_files": scanned_files,
                "ingested_count": ingested_count,
                "skipped_count": skipped_count,
                "ingested_tasks": ingested_tasks,
            }

    def get_status(self) -> dict[str, Any]:
        with self._state_lock:
            running = bool(self._thread is not None and self._thread.is_alive())
            return {
                "enabled": self._enabled,
                "running": running,
                "folders": list(self._folders),
                "poll_sec": self._poll_sec,
                "processed_count": self._processed_count,
                "last_scan_at": self._last_scan_at,
                "last_error": self._last_error,
                "recent_files": list(self._recent_files),
            }
