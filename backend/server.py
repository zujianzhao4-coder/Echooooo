"""FastAPI + Bonjour (_echobean._tcp) server for EchoBean."""

from __future__ import annotations

import hmac
import os
import re
import socket
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any
from urllib.parse import quote

from fastapi import Body, Depends, FastAPI, File, Form, HTTPException, Query, Request, UploadFile
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field

from backend import __version__, asr, exporter, google_drive_sync, storage, summarizer, video_clip
from backend.config import (
    EchoBeanConfig,
    detect_cloud_dirs,
    get_data_dir,
    load_config,
    resolve_path,
    update_config,
)

_EXECUTOR: ThreadPoolExecutor | None = None
_EXECUTOR_LOCK = threading.Lock()
_BONJOUR_LOCK = threading.RLock()
_BONJOUR_PROC: subprocess.Popen[bytes] | None = None


def get_server_port() -> int:
    raw = os.environ.get("ECHOBEAN_PORT", "8765").strip()
    try:
        return int(raw)
    except ValueError:
        return 8765


def _is_usable_lan_ipv4(ip: str) -> bool:
    """Return True for usable LAN IPv4 addresses, excluding loopback, link-local, and Clash fake-IP ranges."""
    if not ip:
        return False
    parts = ip.strip().split(".")
    if len(parts) != 4:
        return False
    try:
        nums = [int(p) for p in parts]
    except ValueError:
        return False
    if any(n < 0 or n > 255 for n in nums):
        return False
    first, second = nums[0], nums[1]
    if first == 127:
        return False
    if first == 169 and second == 254:
        return False
    # Clash/Mihomo TUN fake-IP pool (198.18.0.0/15) must not be advertised for phone LAN pairing.
    if first == 198 and second in (18, 19):
        return False
    return True


def detect_lan_ip() -> str:
    """Detect active physical/LAN IPv4 address, avoiding Clash TUN fake-IP interfaces."""
    # 1. Prefer physical macOS LAN interfaces (Wi-Fi en0, Ethernet en1..en3)
    if sys.platform == "darwin":
        for iface in ("en0", "en1", "en2", "en3", "bridge0"):
            try:
                proc = subprocess.run(
                    ["ipconfig", "getifaddr", iface],
                    capture_output=True,
                    text=True,
                    timeout=1.0,
                    check=False,
                )
                candidate = (proc.stdout or "").strip()
                if _is_usable_lan_ipv4(candidate):
                    return candidate
            except Exception:
                continue

    # 2. Check UDP routing to private LAN target first, then public DNS (skipping Clash fake-IP)
    for target in ("192.168.0.1", "10.0.0.1", "8.8.8.8"):
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        try:
            sock.connect((target, 80))
            ip = sock.getsockname()[0]
            if _is_usable_lan_ipv4(ip):
                return ip
        except OSError:
            pass
        finally:
            sock.close()

    # 3. Hostname resolution fallback
    try:
        infos = socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)
        for info in infos:
            ip = info[4][0]
            if _is_usable_lan_ipv4(ip):
                return ip
    except OSError:
        pass
    return "127.0.0.1"


def get_hostname() -> str:
    name = socket.gethostname().strip() or "localhost"
    return name


def get_short_hostname() -> str:
    return get_hostname().split(".")[0] or "Mac"


def build_pairing_url(*, lan_ip: str, port: int, token: str, hostname: str) -> str:
    return (
        f"echobean://pair?host={quote(lan_ip)}&port={port}"
        f"&token={quote(token)}&name={quote(hostname)}"
    )


def start_bonjour(port: int, cfg: EchoBeanConfig | None = None) -> subprocess.Popen[bytes] | None:
    """Register _echobean._tcp via macOS native dns-sd -R subprocess."""
    global _BONJOUR_PROC
    if os.environ.get("ECHOBEAN_DISABLE_BONJOUR", "") == "1":
        return None
    dns_sd = asr.find_binary("dns-sd", ("/usr/bin/dns-sd",))
    if not dns_sd:
        return None

    cfg = cfg or load_config()
    short_host = get_short_hostname()
    hostname = get_hostname()
    token_req = "1" if (cfg.pairing_token or "").strip() else "0"
    service_name = f"EchoBean-{short_host}"

    cmd = [
        dns_sd,
        "-R",
        service_name,
        "_echobean._tcp",
        "local",
        str(port),
        "version=1",
        f"name={hostname}",
        "path=/api/health",
        f"token_required={token_req}",
    ]
    with _BONJOUR_LOCK:
        stop_bonjour()
        try:
            proc = subprocess.Popen(
                cmd,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            _BONJOUR_PROC = proc
            return proc
        except OSError:
            _BONJOUR_PROC = None
            return None


def stop_bonjour() -> None:
    """Terminate active dns-sd Bonjour advertisement subprocess cleanly."""
    global _BONJOUR_PROC
    with _BONJOUR_LOCK:
        proc = _BONJOUR_PROC
        _BONJOUR_PROC = None
        if proc is None:
            return
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2)


def _get_executor() -> ThreadPoolExecutor:
    global _EXECUTOR
    with _EXECUTOR_LOCK:
        if _EXECUTOR is None:
            _EXECUTOR = ThreadPoolExecutor(max_workers=3, thread_name_prefix="echobean-worker")
        return _EXECUTOR


def _shutdown_executor() -> None:
    global _EXECUTOR
    with _EXECUTOR_LOCK:
        if _EXECUTOR is not None:
            _EXECUTOR.shutdown(wait=True, cancel_futures=False)
            _EXECUTOR = None


def _extract_request_token(request: Request) -> str:
    header_token = request.headers.get("X-EchoBean-Token", "").strip()
    if header_token:
        return header_token
    return request.query_params.get("token", "").strip()


def require_token(request: Request) -> None:
    """Enforce optional pairing_token via X-EchoBean-Token header or ?token= query param."""
    cfg = load_config()
    expected = (cfg.pairing_token or "").strip()
    if not expected:
        return
    provided = _extract_request_token(request)
    if not provided or not hmac.compare_digest(provided, expected):
        raise HTTPException(status_code=401, detail="Invalid or missing EchoBean pairing token")


def _refresh_daily_obsidian(date_str: str) -> None:
    cfg = load_config()
    tasks = storage.list_tasks(date_str=date_str, limit=5000)
    stats = storage.get_daily_stats(date_str)
    summary_rec = storage.get_daily_summary(date_str)
    summary_md = summary_rec["summary_markdown"] if summary_rec else ""
    exporter.export_daily_obsidian(date_str, tasks, stats, summary_md, cfg=cfg)


def _process_audio_task(task_id: str, *, engine_override: str | None = None) -> dict[str, Any]:
    task = storage.get_task(task_id)
    if task is None:
        raise RuntimeError(f"Audio task not found: {task_id}")
    storage.update_task(task_id, status="processing", error=None)
    try:
        cfg = load_config()
        res = asr.transcribe_audio(
            task["audio_path"],
            cfg=cfg,
            duration_sec=float(task.get("duration_sec") or 0.0),
            engine_override=engine_override,
        )
        meta_patch: dict[str, Any] = {
            "asr_engine": res["engine"],
            "asr_model": res["model"],
        }
        if res.get("skipped_reason"):
            meta_patch["skipped_reason"] = res["skipped_reason"]
        updated = storage.update_task(
            task_id,
            status="done",
            transcript=res["text"],
            duration_sec=res["duration_sec"],
            metadata=meta_patch,
            error=None,
        )
        assert updated is not None
        _refresh_daily_obsidian(updated["date_str"])
        return updated
    except Exception as exc:
        failed = storage.update_task(task_id, status="error", error=str(exc))
        return failed or task


def _process_clip_task(task_id: str) -> dict[str, Any]:
    task = storage.get_task(task_id)
    if task is None:
        raise RuntimeError(f"Clip task not found: {task_id}")
    storage.update_task(task_id, status="processing", error=None)
    try:
        cfg = load_config()
        res = video_clip.clip_url(
            task["source_url"] or "",
            source_app=task.get("source_app") or "",
            note=task.get("highlight_note") or "",
            cfg=cfg,
        )
        updated = storage.update_task(
            task_id,
            status="done",
            title=res["title"],
            author=res["author"],
            platform=res["platform"],
            source_url=res["source_url"],
            transcript=res["transcript"],
            duration_sec=float(res.get("duration_sec") or 0.0),
            metadata={"track": res.get("track"), "asr_engine": res.get("asr_engine")},
            error=None,
        )
        assert updated is not None
        exporter.export_clip_note(updated, cfg=cfg)
        _refresh_daily_obsidian(updated["date_str"])
        return updated
    except Exception as exc:
        failed = storage.update_task(task_id, status="error", error=str(exc))
        return failed or task


def _parse_bool(raw: str) -> bool:
    return raw.strip().lower() in ("1", "true", "yes", "on")


def _parse_float(raw: str) -> float:
    try:
        return max(0.0, float((raw or "0").strip()))
    except ValueError:
        return 0.0


def _safe_filename_stem(raw: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9_.-]+", "_", raw.strip())
    return cleaned.strip("._") or "chunk"


class ClipRequest(BaseModel):
    url: str
    source_app: str = ""
    note: str = ""
    clipped_at: str = ""
    sync: bool = False


class HighlightRequest(BaseModel):
    timestamp: str = ""
    note: str = ""


class RetranscribeRequest(BaseModel):
    engine: str | None = None


class SummarizeRequest(BaseModel):
    date: str = ""
    provider: str | None = None


class LLMTestRequest(BaseModel):
    provider: str | None = None
    base_url: str | None = None
    model: str | None = None
    api_key: str | None = None


class GDriveSyncRequest(BaseModel):
    date: str = ""
    mode: str | None = None


class NotebookLMExportRequest(BaseModel):
    date: str = ""
    days: int = Field(default=7, ge=1, le=31)


class ConfigPatchRequest(BaseModel):
    obsidian_vault_dir: str | None = None
    notebooklm_dir: str | None = None
    sync_dirs: list[str] | None = None
    gdrive_enabled: bool | None = None
    gdrive_mode: str | None = None
    gdrive_desktop_dir: str | None = None
    gdrive_rclone_remote: str | None = None
    gdrive_remote_folder: str | None = None
    asr_engine: str | None = None
    asr_model: str | None = None
    llm_provider: str | None = None
    llm_base_url: str | None = None
    llm_model: str | None = None
    llm_api_key: str | None = None
    pairing_token: str | None = None


@asynccontextmanager
async def lifespan(_app: FastAPI):
    cfg = load_config()
    storage.init_db()
    _get_executor()
    start_bonjour(get_server_port(), cfg=cfg)
    try:
        yield
    finally:
        stop_bonjour()
        _shutdown_executor()


app = FastAPI(title="EchoBean Backend", version=__version__, lifespan=lifespan)


@app.get("/api/health")
def api_health(request: Request) -> dict[str, Any]:
    cfg = load_config()
    port = get_server_port()
    lan_ip = detect_lan_ip()
    hostname = get_hostname()
    asr_status = asr.get_asr_status(cfg)

    expected_token = (cfg.pairing_token or "").strip()
    provided_token = _extract_request_token(request)
    # Only expose raw pairing_token in pairing_url when no token is set or caller is authenticated
    visible_token = (
        expected_token
        if (not expected_token or hmac.compare_digest(provided_token, expected_token))
        else "***"
    )
    pairing_url = build_pairing_url(
        lan_ip=lan_ip,
        port=port,
        token=visible_token,
        hostname=hostname,
    )
    return {
        "ok": True,
        "service": "echobean-backend",
        "version": __version__,
        "port": port,
        "lan_ip": lan_ip,
        "hostname": hostname,
        "pairing_url": pairing_url,
        "asr_engine": asr_status["asr_engine"],
        "asr_ready": asr_status["asr_ready"],
        "asr_model": asr_status["asr_model"],
        "yt_dlp_ready": video_clip.is_yt_dlp_ready(),
        "ffmpeg_ready": asr_status["ffmpeg_ready"],
        "obsidian_dir": cfg.obsidian_vault_dir,
        "notebooklm_dir": cfg.notebooklm_dir,
        "cloud_dirs_detected": detect_cloud_dirs(),
        "sync_dirs": cfg.sync_dirs,
    }


@app.post("/api/audio/upload", dependencies=[Depends(require_token)])
async def api_audio_upload(
    file: UploadFile = File(...),
    chunk_id: str = Form(...),
    recorded_at: str = Form(""),
    duration_sec: str = Form("0.0"),
    saved_silence_sec: str = Form("0.0"),
    is_highlight: str = Form("false"),
    highlight_note: str = Form(""),
    device_name: str = Form(""),
    sync: int = Query(0),
) -> dict[str, Any]:
    clean_chunk_id = chunk_id.strip()
    if not clean_chunk_id:
        raise HTTPException(status_code=400, detail="chunk_id is required")

    audio_dir = get_data_dir() / "audio"
    audio_dir.mkdir(parents=True, exist_ok=True)
    orig_suffix = Path(file.filename or "audio.m4a").suffix.lower() or ".m4a"
    if orig_suffix not in (".m4a", ".wav", ".aac", ".mp3", ".ogg", ".flac", ".caf", ".aiff"):
        orig_suffix = ".m4a"
    dest_path = audio_dir / f"{_safe_filename_stem(clean_chunk_id)}{orig_suffix}"

    raw_bytes = await file.read()
    if not raw_bytes:
        raise HTTPException(status_code=400, detail="Uploaded audio file is empty")
    if not dest_path.exists():
        dest_path.write_bytes(raw_bytes)

    task, duplicate = storage.create_audio_task(
        chunk_id=clean_chunk_id,
        recorded_at=recorded_at or None,
        audio_path=str(dest_path),
        duration_sec=_parse_float(duration_sec),
        saved_silence_sec=_parse_float(saved_silence_sec),
        is_highlight=_parse_bool(is_highlight),
        highlight_note=highlight_note,
        device_name=device_name,
    )

    if duplicate:
        if sync == 1 and task["status"] in ("queued", "processing"):
            task = _process_audio_task(task["id"])
        return {
            "ok": True,
            "chunk_id": clean_chunk_id,
            "task_id": task["id"],
            "status": task["status"],
            "duplicate": True,
            "transcript": task["transcript"],
        }

    if sync == 1:
        updated = _process_audio_task(task["id"])
        return {
            "ok": updated["status"] == "done",
            "chunk_id": clean_chunk_id,
            "task_id": updated["id"],
            "status": updated["status"],
            "duplicate": False,
            "transcript": updated["transcript"],
            "error": updated.get("error"),
        }

    _get_executor().submit(_process_audio_task, task["id"])
    return {
        "ok": True,
        "chunk_id": clean_chunk_id,
        "task_id": task["id"],
        "status": "queued",
        "duplicate": False,
        "transcript": "",
    }


@app.post("/api/clip", dependencies=[Depends(require_token)])
def api_clip(body: ClipRequest) -> dict[str, Any]:
    url = body.url.strip()
    if not url:
        raise HTTPException(status_code=400, detail="url is required")
    task = storage.create_clip_task(
        url=url,
        source_app=body.source_app,
        note=body.note,
        clipped_at=body.clipped_at or None,
    )
    clip_id = task["metadata"].get("clip_id", task["id"])

    if body.sync:
        updated = _process_clip_task(task["id"])
        return {
            "ok": updated["status"] == "done",
            "task_id": updated["id"],
            "clip_id": clip_id,
            "status": updated["status"],
            "url": updated.get("source_url") or url,
            "title": updated.get("title"),
            "transcript": updated.get("transcript", ""),
            "error": updated.get("error"),
        }

    _get_executor().submit(_process_clip_task, task["id"])
    return {
        "ok": True,
        "task_id": task["id"],
        "clip_id": clip_id,
        "status": "queued",
        "url": url,
    }


@app.post("/api/highlight", dependencies=[Depends(require_token)])
def api_highlight(body: HighlightRequest) -> dict[str, Any]:
    task = storage.create_highlight_task(
        timestamp=body.timestamp or None,
        note=body.note,
    )
    _refresh_daily_obsidian(task["date_str"])
    return {"ok": True, "task_id": task["id"]}


@app.get("/api/tasks", dependencies=[Depends(require_token)])
def api_tasks(
    date: str = Query(""),
    limit: int = Query(50, ge=1, le=500),
) -> dict[str, Any]:
    date_str = storage.parse_date_str(date or None)
    tasks = storage.list_tasks(date_str=date_str, limit=limit)
    return {
        "date": date_str,
        "tasks": [storage.task_to_api_dict(t) for t in tasks],
    }


_AUDIO_MEDIA_TYPES = {
    ".m4a": "audio/mp4",
    ".wav": "audio/wav",
    ".mp3": "audio/mpeg",
    ".aac": "audio/aac",
    ".ogg": "audio/ogg",
    ".flac": "audio/flac",
    ".caf": "audio/x-caf",
    ".aiff": "audio/aiff",
}


def _resolve_segment_audio_path(task: dict[str, Any]) -> Path | None:
    raw = task.get("audio_path")
    if not raw:
        return None
    audio_root = (get_data_dir() / "audio").resolve()
    candidate = Path(raw).resolve()
    try:
        candidate.relative_to(audio_root)
    except ValueError:
        return None
    if not candidate.is_file():
        return None
    return candidate


@app.get("/api/segments/{segment_id}/audio", dependencies=[Depends(require_token)])
def api_segment_audio(segment_id: str) -> FileResponse:
    task = storage.get_task(segment_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    audio_path = _resolve_segment_audio_path(task)
    if audio_path is None:
        raise HTTPException(status_code=404, detail="Audio file not found")
    media_type = _AUDIO_MEDIA_TYPES.get(audio_path.suffix.lower(), "application/octet-stream")
    return FileResponse(path=str(audio_path), media_type=media_type, filename=audio_path.name)


@app.post("/api/segments/{segment_id}/retranscribe", dependencies=[Depends(require_token)])
def api_segment_retranscribe(
    segment_id: str,
    body: RetranscribeRequest | None = Body(default=None),
) -> dict[str, Any]:
    task = storage.get_task(segment_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    if task["kind"] != "audio":
        raise HTTPException(status_code=400, detail="Only audio segments can be retranscribed")
    if _resolve_segment_audio_path(task) is None:
        raise HTTPException(status_code=404, detail="Audio file not found")
    engine_override = (body.engine or "").strip() if body and body.engine else None
    updated = _process_audio_task(segment_id, engine_override=engine_override)
    return {
        "ok": updated["status"] == "done",
        "task": storage.task_to_api_dict(updated),
    }


@app.delete("/api/segments/{segment_id}", dependencies=[Depends(require_token)])
def api_segment_delete(segment_id: str) -> dict[str, Any]:
    task = storage.get_task(segment_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    audio_path = _resolve_segment_audio_path(task)
    deleted = storage.delete_task(segment_id)
    if deleted is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    if audio_path is not None:
        try:
            audio_path.unlink(missing_ok=True)
        except OSError:
            pass
    date_str = deleted["date_str"]
    summary_rec = storage.get_daily_summary(date_str)
    if summary_rec is not None:
        remaining = storage.list_tasks(date_str=date_str, limit=5000)
        if not remaining:
            storage.delete_daily_summary(date_str)
        elif not summary_rec.get("used_llm"):
            stats = storage.get_daily_stats(date_str)
            new_md = summarizer.offline_structured_summary(date_str, remaining, stats)
            new_struct = summarizer.parse_summary_structured(new_md, remaining, stats)
            storage.save_daily_summary(
                date_str=date_str,
                summary_markdown=new_md,
                used_llm=False,
                llm_backend=summary_rec.get("llm_backend") or "offline-structured",
                written_paths=summary_rec.get("written_paths") or [],
                summary_structured=new_struct,
            )
    _refresh_daily_obsidian(date_str)
    return {"ok": True, "deleted_id": segment_id}


@app.get("/api/daily", dependencies=[Depends(require_token)])
def api_daily(date: str = Query("")) -> dict[str, Any]:
    date_str = storage.parse_date_str(date or None)
    cfg = load_config()
    tasks = storage.list_tasks(date_str=date_str, limit=5000)
    stats = storage.get_daily_stats(date_str)
    transcript_md = exporter.build_transcript_markdown(date_str, tasks)
    summary_rec = storage.get_daily_summary(date_str)
    summary_md = summary_rec["summary_markdown"] if summary_rec else ""
    summary_structured = summarizer.parse_summary_structured(summary_md, tasks, stats)

    obsidian_daily_path = str(resolve_path(cfg.obsidian_vault_dir) / "Daily" / f"{date_str}.md")
    notebooklm_daily_path = str(resolve_path(cfg.notebooklm_dir) / f"EchoBean_{date_str}.md")
    return {
        "date": date_str,
        "stats": stats,
        "tasks": [storage.task_to_api_dict(t) for t in tasks],
        "transcript_markdown": transcript_md,
        "summary_markdown": summary_md,
        "summary_structured": summary_structured,
        "obsidian_daily_path": obsidian_daily_path,
        "notebooklm_daily_path": notebooklm_daily_path,
    }


def _maybe_auto_sync_desktop(cfg: EchoBeanConfig, date_str: str) -> list[str]:
    mode = (cfg.gdrive_mode or "auto").strip().lower()
    if not cfg.gdrive_enabled or mode not in ("auto", "desktop"):
        return []
    status = google_drive_sync.get_gdrive_status(cfg)
    if not status["desktop_available"]:
        return []
    res = google_drive_sync.sync_to_google_drive(cfg, date_str=date_str, mode_override="desktop")
    return res.get("synced_files") or []


@app.post("/api/summarize", dependencies=[Depends(require_token)])
def api_summarize(body: SummarizeRequest) -> dict[str, Any]:
    date_str = storage.parse_date_str(body.date or None)
    cfg = load_config()
    tasks = storage.list_tasks(date_str=date_str, limit=5000)
    stats = storage.get_daily_stats(date_str)
    result = summarizer.summarize_day(
        date_str,
        tasks,
        stats,
        cfg=cfg,
        provider_override=body.provider,
    )
    _, written_paths = exporter.export_daily_obsidian(
        date_str,
        tasks,
        stats,
        result["summary_markdown"],
        cfg=cfg,
    )
    written_paths.extend(_maybe_auto_sync_desktop(cfg, date_str))
    written_paths = list(dict.fromkeys(written_paths))
    summary_structured = summarizer.parse_summary_structured(
        result["summary_markdown"], tasks, stats
    )
    storage.save_daily_summary(
        date_str=date_str,
        summary_markdown=result["summary_markdown"],
        used_llm=result["used_llm"],
        llm_backend=result["llm_backend"],
        written_paths=written_paths,
        summary_structured=summary_structured,
    )
    return {
        "ok": True,
        "date": date_str,
        "used_llm": result["used_llm"],
        "llm_backend": result["llm_backend"],
        "llm_error": result.get("llm_error", ""),
        "summary_markdown": result["summary_markdown"],
        "summary_structured": summary_structured,
        "written_paths": written_paths,
    }


@app.post("/api/llm/test", dependencies=[Depends(require_token)])
def api_llm_test(body: LLMTestRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or LLMTestRequest()
    return summarizer.test_llm_connection(
        cfg,
        provider_override=req.provider,
        base_url_override=req.base_url,
        model_override=req.model,
        api_key_override=req.api_key,
    )


@app.get("/api/gdrive/status", dependencies=[Depends(require_token)])
def api_gdrive_status() -> dict[str, Any]:
    cfg = load_config()
    return google_drive_sync.get_gdrive_status(cfg)


@app.post("/api/gdrive/sync", dependencies=[Depends(require_token)])
def api_gdrive_sync(body: GDriveSyncRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or GDriveSyncRequest()
    date_str = storage.parse_date_str(req.date) if req.date.strip() else None
    return google_drive_sync.sync_to_google_drive(
        cfg,
        date_str=date_str,
        mode_override=req.mode,
    )


@app.post("/api/notebooklm/export", dependencies=[Depends(require_token)])
def api_notebooklm_export(body: NotebookLMExportRequest) -> dict[str, Any]:
    date_str = storage.parse_date_str(body.date or None)
    cfg = load_config()
    export_dir, files = exporter.export_notebooklm(date_str, days=body.days, cfg=cfg)
    files.extend(_maybe_auto_sync_desktop(cfg, date_str))
    files = list(dict.fromkeys(files))
    return {
        "ok": True,
        "export_dir": export_dir,
        "files": files,
    }


@app.get("/api/config", dependencies=[Depends(require_token)])
def api_get_config() -> dict[str, Any]:
    cfg = load_config()
    payload = cfg.to_public_dict()
    payload["cloud_dirs_detected"] = detect_cloud_dirs()
    return payload


@app.post("/api/config", dependencies=[Depends(require_token)])
def api_post_config(body: ConfigPatchRequest) -> dict[str, Any]:
    before = load_config()
    patch = body.model_dump(exclude_none=True)
    updated = update_config(patch)
    if updated.pairing_token != before.pairing_token and _BONJOUR_PROC is not None:
        start_bonjour(get_server_port(), cfg=updated)
    payload = updated.to_public_dict()
    payload["cloud_dirs_detected"] = detect_cloud_dirs()
    return payload
