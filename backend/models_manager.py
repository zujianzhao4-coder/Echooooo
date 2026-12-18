"""Model readiness status and atomic mirror download manager for EchoBean."""

from __future__ import annotations

import os
import sys
import threading
from pathlib import Path
from typing import Any

import httpx

from backend import event_bus, transcriber

DEFAULT_SENSEVOICE_TOTAL_BYTES = 239549735
DEFAULT_SENSEVOICE_SIZE_MB = 228.5
SENSEVOICE_FILES: tuple[str, ...] = ("tokens.txt", "model.int8.onnx")
_EXPECTED_FILE_SIZES: dict[str, int] = {
    "tokens.txt": 315894,
    "model.int8.onnx": 239233841,
}
SENSEVOICE_MIRRORS: tuple[str, ...] = (
    "https://hf-mirror.com/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/{filename}",
    "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/main/{filename}",
)

_STATE_LOCK = threading.RLock()
_DOWNLOAD_THREAD: threading.Thread | None = None
_DOWNLOAD_DONE_EVENT = threading.Event()
_DOWNLOAD_DONE_EVENT.set()
_STATE: dict[str, Any] = {
    "sensevoice_dir": "",
    "downloading": False,
    "progress_pct": 0.0,
    "downloaded_bytes": 0,
    "total_bytes": DEFAULT_SENSEVOICE_TOTAL_BYTES,
    "current_file": "",
    "source_url": "",
    "error": "",
}


def _reset_state_locked(sensevoice_dir: str) -> None:
    _STATE["sensevoice_dir"] = sensevoice_dir
    _STATE["downloading"] = False
    _STATE["progress_pct"] = 0.0
    _STATE["downloaded_bytes"] = 0
    _STATE["total_bytes"] = DEFAULT_SENSEVOICE_TOTAL_BYTES
    _STATE["current_file"] = ""
    _STATE["source_url"] = ""
    _STATE["error"] = ""


def get_runtime_mode() -> str:
    """Return 'bundled' when running in frozen/standalone app mode, else 'source'."""
    if getattr(sys, "frozen", False) or os.environ.get("ECHOBEAN_RUNTIME_MODE", "").strip().lower() == "bundled":
        return "bundled"
    return "source"


def _inspect_sensevoice_disk(sensevoice_dir: Path) -> tuple[bool, int]:
    """Return (ready, total_bytes) for SenseVoice model files on disk."""
    tokens_path = sensevoice_dir / "tokens.txt"
    model_int8 = sensevoice_dir / "model.int8.onnx"
    model_fp32 = sensevoice_dir / "model.onnx"
    model_path = model_int8 if model_int8.is_file() else (model_fp32 if model_fp32.is_file() else None)
    if model_path is None or not tokens_path.is_file():
        return False, 0
    try:
        model_size = model_path.stat().st_size
        tokens_size = tokens_path.stat().st_size
    except OSError:
        return False, 0
    if model_size <= 0 or tokens_size <= 0:
        return False, 0
    return True, model_size + tokens_size


def _format_size_mb(total_bytes: int) -> float:
    raw_mb = total_bytes / (1024.0 * 1024.0)
    return round(raw_mb, 1) if raw_mb >= 0.1 else round(raw_mb, 4)


def get_models_status() -> dict[str, Any]:
    """Return live model readiness, disk size, runtime mode, and download progress."""
    models_dir = transcriber._cache_models_dir()
    sensevoice_dir = models_dir / "sensevoice-small"
    ready, disk_bytes = _inspect_sensevoice_disk(sensevoice_dir)
    ffmpeg_ready = bool(transcriber.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",)))
    runtime_mode = get_runtime_mode()
    model_size_mb = _format_size_mb(disk_bytes) if (ready and disk_bytes > 0) else DEFAULT_SENSEVOICE_SIZE_MB

    with _STATE_LOCK:
        if _STATE["sensevoice_dir"] != str(sensevoice_dir) and not _STATE["downloading"]:
            _reset_state_locked(str(sensevoice_dir))

        downloading = bool(_STATE["downloading"])
        progress_pct = float(_STATE["progress_pct"])
        downloaded_bytes = int(_STATE["downloaded_bytes"])
        total_bytes = int(_STATE["total_bytes"])
        current_file = str(_STATE["current_file"])
        source_url = str(_STATE["source_url"])
        error = str(_STATE["error"])

        if ready and not downloading and not error and downloaded_bytes == 0:
            progress_pct = 100.0
            downloaded_bytes = disk_bytes
            total_bytes = disk_bytes

    return {
        "ok": True,
        "models_dir": str(models_dir),
        "sensevoice_ready": ready,
        "sensevoice_dir": str(sensevoice_dir),
        "model_size_mb": model_size_mb,
        "downloading": downloading,
        "progress_pct": progress_pct,
        "downloaded_bytes": downloaded_bytes,
        "total_bytes": total_bytes,
        "current_file": current_file,
        "source_url": source_url,
        "error": error,
        "ffmpeg_ready": ffmpeg_ready,
        "runtime_mode": runtime_mode,
    }


def _download_single_file(
    filename: str,
    tmp_path: Path,
    *,
    expected_sizes: dict[str, int],
    completed_bytes: int,
) -> int:
    last_exc: Exception | None = None
    for template in SENSEVOICE_MIRRORS:
        url = template.format(filename=filename)
        with _STATE_LOCK:
            _STATE["current_file"] = filename
            _STATE["source_url"] = url
        tmp_path.unlink(missing_ok=True)
        try:
            with httpx.stream("GET", url, timeout=30.0, follow_redirects=True) as resp:
                resp.raise_for_status()
                raw_len = (resp.headers.get("content-length") or "").strip()
                if raw_len.isdigit() and int(raw_len) > 0:
                    expected_sizes[filename] = int(raw_len)
                file_downloaded = 0
                last_sse_bucket = -1
                with tmp_path.open("wb") as fh:
                    for chunk in resp.iter_bytes(chunk_size=65536):
                        if not chunk:
                            continue
                        fh.write(chunk)
                        file_downloaded += len(chunk)
                        with _STATE_LOCK:
                            expected_sizes[filename] = max(expected_sizes.get(filename, 0), file_downloaded)
                            est_total = max(1, sum(expected_sizes.values()))
                            cur_dl = completed_bytes + file_downloaded
                            effective_total = max(est_total, cur_dl)
                            _STATE["downloaded_bytes"] = cur_dl
                            _STATE["total_bytes"] = effective_total
                            pct = round(
                                min(99.9, (cur_dl / effective_total) * 100.0),
                                1,
                            )
                            _STATE["progress_pct"] = pct
                        bucket = int(pct) // 5
                        if bucket > last_sse_bucket:
                            last_sse_bucket = bucket
                            try:
                                event_bus.publish(
                                    "environment.deploy.progress",
                                    {
                                        "target": "sensevoice_model",
                                        "method": "mirror_download",
                                        "status": "deploying",
                                        "progress_pct": int(round(pct)),
                                        "message": f"正在下载 {filename} ({pct:.1f}%)",
                                    },
                                )
                            except Exception:
                                pass
            if not tmp_path.is_file() or tmp_path.stat().st_size <= 0:
                raise RuntimeError(f"Downloaded empty file for {filename}")
            expected_sizes[filename] = file_downloaded
            return file_downloaded
        except Exception as exc:
            tmp_path.unlink(missing_ok=True)
            last_exc = exc
            continue
    raise RuntimeError(f"Failed to download {filename}: {last_exc}")


def _run_download(sensevoice_dir: Path) -> None:
    sensevoice_dir.mkdir(parents=True, exist_ok=True)
    staged: list[tuple[Path, Path]] = []
    expected_sizes = dict(_EXPECTED_FILE_SIZES)
    completed_bytes = 0
    try:
        for filename in SENSEVOICE_FILES:
            dest_path = sensevoice_dir / filename
            tmp_path = sensevoice_dir / f"{filename}.tmp"
            staged.append((tmp_path, dest_path))
            written = _download_single_file(
                filename,
                tmp_path,
                expected_sizes=expected_sizes,
                completed_bytes=completed_bytes,
            )
            completed_bytes += written

        for tmp_path, dest_path in staged:
            tmp_path.replace(dest_path)

        with transcriber._SENSEVOICE_LOCK:
            transcriber._SENSEVOICE_CACHE.clear()

        with _STATE_LOCK:
            _STATE["downloading"] = False
            _STATE["progress_pct"] = 100.0
            _STATE["downloaded_bytes"] = completed_bytes
            _STATE["total_bytes"] = completed_bytes
            _STATE["current_file"] = ""
            _STATE["error"] = ""
        try:
            event_bus.publish(
                "environment.deploy.done",
                {
                    "target": "sensevoice_model",
                    "method": "mirror_download",
                    "status": "ready",
                    "progress_pct": 100,
                    "message": "SenseVoiceSmall 离线语音模型已就绪",
                },
            )
        except Exception:
            pass
    except Exception as exc:
        for tmp_path, _ in staged:
            tmp_path.unlink(missing_ok=True)
        err_msg = str(exc).strip().replace("\n", " ")[:300] or exc.__class__.__name__
        with _STATE_LOCK:
            _STATE["downloading"] = False
            _STATE["current_file"] = ""
            _STATE["error"] = err_msg
        try:
            event_bus.publish(
                "environment.deploy.error",
                {
                    "target": "sensevoice_model",
                    "method": "mirror_download",
                    "status": "error",
                    "progress_pct": 0,
                    "error": err_msg,
                },
            )
        except Exception:
            pass
    finally:
        with _STATE_LOCK:
            _STATE["downloading"] = False
            _DOWNLOAD_DONE_EVENT.set()


def start_sensevoice_download(*, force: bool = False, sync: bool = False) -> dict[str, Any]:
    """Start (or execute synchronously) SenseVoiceSmall mirror download into models cache."""
    global _DOWNLOAD_THREAD
    models_dir = transcriber._cache_models_dir()
    sensevoice_dir = models_dir / "sensevoice-small"
    ready, _ = _inspect_sensevoice_disk(sensevoice_dir)

    if ready and not force:
        return {
            "ok": True,
            "already_ready": True,
            "started": False,
            "status": get_models_status(),
        }

    thread_to_join: threading.Thread | None = None
    wait_event: threading.Event | None = None
    with _STATE_LOCK:
        active_download = bool(_STATE["downloading"]) and (
            not _DOWNLOAD_DONE_EVENT.is_set()
            or (_DOWNLOAD_THREAD is not None and _DOWNLOAD_THREAD.is_alive())
        )
        if active_download:
            if not sync:
                return {
                    "ok": True,
                    "already_ready": False,
                    "started": False,
                    "status": get_models_status(),
                }
            thread_to_join = _DOWNLOAD_THREAD
            wait_event = _DOWNLOAD_DONE_EVENT
        else:
            _DOWNLOAD_DONE_EVENT.clear()
            _STATE["sensevoice_dir"] = str(sensevoice_dir)
            _STATE["downloading"] = True
            _STATE["progress_pct"] = 0.0
            _STATE["downloaded_bytes"] = 0
            _STATE["total_bytes"] = DEFAULT_SENSEVOICE_TOTAL_BYTES
            _STATE["current_file"] = SENSEVOICE_FILES[0]
            _STATE["source_url"] = ""
            _STATE["error"] = ""

            if not sync:
                snapshot = get_models_status()
                t = threading.Thread(
                    target=_run_download,
                    args=(sensevoice_dir,),
                    name="echobean-sensevoice-download",
                    daemon=True,
                )
                _DOWNLOAD_THREAD = t
                t.start()
                return {
                    "ok": True,
                    "already_ready": False,
                    "started": True,
                    "status": snapshot,
                }

    if thread_to_join is not None or wait_event is not None:
        if thread_to_join is not None and thread_to_join.is_alive():
            thread_to_join.join(timeout=600)
        elif wait_event is not None:
            wait_event.wait(timeout=600)
        status = get_models_status()
        res: dict[str, Any] = {
            "ok": bool(status["sensevoice_ready"] and not status["error"]),
            "already_ready": False,
            "started": False,
            "status": status,
        }
        if status["error"]:
            res["error"] = status["error"]
        return res

    _run_download(sensevoice_dir)
    status = get_models_status()
    res = {
        "ok": bool(status["sensevoice_ready"] and not status["error"]),
        "already_ready": False,
        "started": True,
        "status": status,
    }
    if status["error"]:
        res["error"] = status["error"]
    return res
