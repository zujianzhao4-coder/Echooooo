"""FastAPI + Bonjour (_echobean._tcp) server for EchoBean."""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import re
import socket
import subprocess
import sys
import tempfile
import threading
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from pathlib import Path
from typing import Any
from urllib.parse import quote, urlparse

import httpx
from fastapi import Body, Depends, FastAPI, File, Form, HTTPException, Query, Request, UploadFile, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field

from adapters.watch_folder.watcher import WatchFolderService
from backend import __version__, asr, exporter, google_drive_sync, models_manager, storage, summarizer, transcriber, video_clip
from backend.config import (
    SECRET_MASK,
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
_WATCH_SERVICE_LOCK = threading.RLock()
_WATCH_SERVICE: WatchFolderService | None = None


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


def _extract_token_from_headers_and_query(headers: Any, query_params: Any) -> str:
    for hdr in ("X-EchoBean-Token", "X-Device-Token"):
        val = (headers.get(hdr, "") or "").strip()
        if val:
            return val
    auth = (headers.get("Authorization", "") or "").strip()
    if auth.lower().startswith("bearer "):
        bearer_tok = auth[7:].strip()
        if bearer_tok:
            return bearer_tok
    return (query_params.get("token", "") or "").strip()


def _extract_request_token(request: Request) -> str:
    return _extract_token_from_headers_and_query(request.headers, request.query_params)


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


def _process_audio_task(
    task_id: str,
    *,
    engine_override: str | None = None,
    force_transcribe: bool | None = None,
) -> dict[str, Any]:
    task = storage.get_task(task_id)
    if task is None:
        raise RuntimeError(f"Audio task not found: {task_id}")
    storage.update_task(task_id, status="processing", error=None)
    try:
        cfg = load_config()
        meta = task.get("metadata") or {}
        eff_force = bool(meta.get("force_transcribe", False)) if force_transcribe is None else bool(force_transcribe)
        res = asr.transcribe_audio(
            task["audio_path"],
            cfg=cfg,
            duration_sec=float(task.get("duration_sec") or 0.0),
            engine_override=engine_override,
            force_transcribe=eff_force,
        )
        meta_patch: dict[str, Any] = {
            "asr_engine": res["engine"],
            "asr_model": res["model"],
            "force_transcribe": eff_force,
            "skipped_reason": res.get("skipped_reason"),
        }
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
        failed = storage.update_task(task_id, status="error", error=_sanitize_error_message(exc))
        return failed or task


def _process_clip_task(task_id: str) -> dict[str, Any]:
    task = storage.get_task(task_id)
    if task is None:
        raise RuntimeError(f"Clip task not found: {task_id}")
    storage.update_task(task_id, status="processing", error=None)
    try:
        cfg = load_config()
        meta = task.get("metadata") or {}
        res = video_clip.clip_url(
            meta.get("raw_share_text") or task["source_url"] or "",
            source_app=task.get("source_app") or "",
            note=task.get("highlight_note") or "",
            cfg=cfg,
            caption_title=str(meta.get("caption_title") or ""),
            caption_author=str(meta.get("caption_author") or ""),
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
            highlight_note=str(res.get("note") if res.get("note") is not None else (task.get("highlight_note") or "")),
            metadata={"track": res.get("track"), "asr_engine": res.get("asr_engine")},
            error=None,
        )
        assert updated is not None
        exporter.export_clip_note(updated, cfg=cfg)
        _refresh_daily_obsidian(updated["date_str"])
        return updated
    except Exception as exc:
        failed = storage.update_task(task_id, status="error", error=_sanitize_error_message(exc))
        return failed or task


def _sanitize_error_message(err: Any, max_len: int = 240) -> str:
    """Return a concise user-facing error message without raw internal stack traces."""
    raw = str(err or "").strip()
    if not raw:
        return "处理失败"
    lines = [line.strip() for line in raw.splitlines() if line.strip()]
    cleaned_lines: list[str] = []
    skip_tb = False
    for line in lines:
        if line.lower().startswith("traceback (most recent call last):"):
            skip_tb = True
            continue
        if skip_tb:
            if line.startswith(('File "', "File '")) or line.startswith("^") or line.startswith("~"):
                continue
            skip_tb = False
        if re.match(r'^File ["\'].*["\'], line \d+, in ', line):
            continue
        cleaned_lines.append(line)
    msg = " ".join(cleaned_lines) if cleaned_lines else lines[-1]
    msg = re.sub(r"\s+", " ", msg).strip()
    return msg[:max_len]


def _parse_bool(raw: str) -> bool:
    return raw.strip().lower() in ("1", "true", "yes", "on")


def _parse_float(raw: str) -> float:
    try:
        return max(0.0, float((raw or "0").strip()))
    except ValueError:
        return 0.0


def _parse_opt_int(raw: Any) -> int | None:
    if raw is None:
        return None
    text = str(raw).strip()
    if not text:
        return None
    try:
        return int(text)
    except ValueError:
        return None


def _client_ip_from_request(request: Request | None) -> str:
    if request is None or request.client is None:
        return ""
    host = (request.client.host or "").strip()
    if not host or host == "testclient":
        return ""
    return host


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


class ASRTestRequest(BaseModel):
    mode: str | None = None
    engine: str | None = None
    preset: str | None = None
    base_url: str | None = None
    model: str | None = None
    api_key: str | None = None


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
    obsidian_enabled: bool | None = None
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
    asr_language: str | None = None
    asr_mode: str | None = None
    asr_cloud_preset: str | None = None
    asr_cloud_base_url: str | None = None
    asr_cloud_model: str | None = None
    asr_cloud_api_key: str | None = None
    audio_input_device: str | None = None
    llm_provider: str | None = None
    llm_base_url: str | None = None
    llm_model: str | None = None
    llm_api_key: str | None = None
    pairing_token: str | None = None
    watch_folder_enabled: bool | None = None
    watch_folders: list[str] | None = None
    watch_folder_poll_sec: int | None = None
    plaud_client_id: str | None = None
    plaud_api_key: str | None = None
    plaud_api_base: str | None = None


class DeviceRegisterRequest(BaseModel):
    device_id: str
    vendor: str = "generic"
    device_name: str = ""
    firmware_version: str = ""
    battery_pct: int | None = None
    storage_free_mb: float | None = None
    transport: str = "wifi"
    ip_address: str = ""
    metadata: dict[str, Any] | None = None


class DeviceHeartbeatRequest(BaseModel):
    battery_pct: int | None = None
    storage_free_mb: float | None = None
    firmware_version: str | None = None
    ip_address: str | None = None
    transport: str | None = None
    vendor: str | None = None
    device_name: str | None = None
    metadata: dict[str, Any] | None = None


class WebhookIngestRequest(BaseModel):
    audio_url: str = ""
    url: str = ""
    text: str = ""
    title: str = ""
    source_app: str = "webhook"
    device_id: str = "webhook"
    note: str = ""
    recorded_at: str = ""
    sync: bool = False


class PlaudTokenRequest(BaseModel):
    client_id: str | None = None
    api_key: str | None = None
    api_base: str | None = None


class WatchFolderScanRequest(BaseModel):
    sync: bool = False


class WatchFolderConfigRequest(BaseModel):
    enabled: bool | None = None
    folders: list[str] | None = None
    poll_sec: int | None = None


class ModelDownloadRequest(BaseModel):
    force: bool = False
    sync: bool = False


def get_watch_folder_service() -> WatchFolderService:
    global _WATCH_SERVICE
    with _WATCH_SERVICE_LOCK:
        if _WATCH_SERVICE is None:
            cfg = load_config()
            _WATCH_SERVICE = WatchFolderService(
                folders=cfg.watch_folders,
                poll_sec=cfg.watch_folder_poll_sec,
                enabled=cfg.watch_folder_enabled,
                ingest_callback=_ingest_audio_bytes,
            )
        return _WATCH_SERVICE


def _init_watch_folder_service(cfg: EchoBeanConfig) -> WatchFolderService:
    global _WATCH_SERVICE
    with _WATCH_SERVICE_LOCK:
        if _WATCH_SERVICE is not None:
            _WATCH_SERVICE.stop()
        svc = WatchFolderService(
            folders=cfg.watch_folders,
            poll_sec=cfg.watch_folder_poll_sec,
            enabled=cfg.watch_folder_enabled,
            ingest_callback=_ingest_audio_bytes,
        )
        _WATCH_SERVICE = svc
        if cfg.watch_folder_enabled:
            svc.start()
        return svc


def _stop_watch_folder_service() -> None:
    global _WATCH_SERVICE
    with _WATCH_SERVICE_LOCK:
        if _WATCH_SERVICE is not None:
            _WATCH_SERVICE.stop()
            _WATCH_SERVICE = None


def _reload_watch_folder_service(cfg: EchoBeanConfig) -> WatchFolderService:
    svc = get_watch_folder_service()
    svc.reload(
        enabled=cfg.watch_folder_enabled,
        folders=cfg.watch_folders,
        poll_sec=cfg.watch_folder_poll_sec,
    )
    return svc


@asynccontextmanager
async def lifespan(_app: FastAPI):
    cfg = load_config()
    storage.init_db()
    _get_executor()
    start_bonjour(get_server_port(), cfg=cfg)
    _init_watch_folder_service(cfg)
    try:
        yield
    finally:
        _stop_watch_folder_service()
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
        "asr_mode": asr_status.get("asr_mode", cfg.asr_mode),
        "asr_engine": asr_status["asr_engine"],
        "asr_ready": asr_status["asr_ready"],
        "asr_model": asr_status["asr_model"],
        "asr_cloud_preset": asr_status.get("asr_cloud_preset", cfg.asr_cloud_preset),
        "yt_dlp_ready": video_clip.is_yt_dlp_ready(),
        "ffmpeg_ready": asr_status["ffmpeg_ready"],
        "obsidian_dir": cfg.obsidian_vault_dir,
        "notebooklm_dir": cfg.notebooklm_dir,
        "cloud_dirs_detected": detect_cloud_dirs(),
        "sync_dirs": cfg.sync_dirs,
    }


_SUPPORTED_CODECS = ("m4a", "wav", "opus", "pcm16", "adpcm", "aac", "mp3", "ogg", "flac", "caf", "aiff")
_MAX_WEBHOOK_AUDIO_BYTES = 150 * 1024 * 1024


def _ingest_audio_bytes(
    *,
    raw_bytes: bytes,
    chunk_id: str,
    filename: str = "audio.m4a",
    codec: str = "",
    sample_rate: int = 16000,
    channels: int = 1,
    recorded_at: str = "",
    duration_sec: float = 0.0,
    saved_silence_sec: float = 0.0,
    is_highlight: bool = False,
    highlight_note: str = "",
    device_type: str = "ios",
    vendor: str | None = None,
    device_id: str = "",
    device_name: str = "",
    session_id: str = "",
    session_label: str = "",
    seq: int | None = None,
    hardware_file_id: str = "",
    capture_mode: str = "",
    battery_pct: int | None = None,
    firmware_version: str = "",
    transport: str = "",
    ip_address: str = "",
    record_device: bool = True,
    force_transcribe: bool = False,
    sync: bool = False,
) -> dict[str, Any]:
    """Shared ingestion pipeline for iOS, ESP32/Omi, Plaud, Watch Folder, and WS streams."""
    clean_chunk_id = chunk_id.strip()
    if not clean_chunk_id:
        raise HTTPException(status_code=400, detail="chunk_id is required")
    if not raw_bytes:
        raise HTTPException(status_code=400, detail="Uploaded audio payload is empty")

    clean_codec = codec.strip().lower()
    if not clean_codec:
        ext = Path(filename or "audio.m4a").suffix.lower().lstrip(".")
        clean_codec = ext if ext in _SUPPORTED_CODECS else "m4a"
    if clean_codec == "pcm":
        clean_codec = "pcm16"
    elif clean_codec in ("ima_adpcm", "ima-adpcm"):
        clean_codec = "adpcm"
    if clean_codec not in _SUPPORTED_CODECS:
        raise HTTPException(status_code=400, detail=f"Unsupported audio codec: {clean_codec}")

    audio_dir = get_data_dir() / "audio"
    audio_dir.mkdir(parents=True, exist_ok=True)
    stem = _safe_filename_stem(clean_chunk_id)

    if clean_codec in ("pcm16", "opus", "adpcm"):
        dest_path = audio_dir / f"{stem}.wav"
        if not dest_path.exists():
            with tempfile.TemporaryDirectory(prefix="echobean_ingest_") as tmpdir:
                tmp_ext = "pcm" if clean_codec == "pcm16" else clean_codec
                tmp_in = Path(tmpdir) / f"in.{tmp_ext}"
                tmp_out = Path(tmpdir) / "out.wav"
                tmp_in.write_bytes(raw_bytes)
                if clean_codec == "pcm16":
                    transcriber.convert_pcm16_to_wav16k(
                        tmp_in,
                        tmp_out,
                        sample_rate=sample_rate,
                        channels=channels,
                    )
                elif clean_codec == "adpcm":
                    transcriber.convert_adpcm_to_wav16k(
                        tmp_in,
                        tmp_out,
                        sample_rate=sample_rate,
                        channels=channels,
                    )
                else:
                    transcriber.convert_to_wav16k(tmp_in, tmp_out)
                if not tmp_out.is_file() or tmp_out.stat().st_size <= 0:
                    raise RuntimeError("Audio conversion produced empty WAV output")
                tmp_dest = audio_dir / f"{stem}.wav.tmp.{uuid.uuid4().hex[:6]}"
                try:
                    tmp_dest.write_bytes(tmp_out.read_bytes())
                    tmp_dest.replace(dest_path)
                finally:
                    tmp_dest.unlink(missing_ok=True)
    else:
        orig_suffix = Path(filename or f"audio.{clean_codec}").suffix.lower() or f".{clean_codec}"
        if orig_suffix not in (".m4a", ".wav", ".aac", ".mp3", ".ogg", ".flac", ".caf", ".aiff"):
            orig_suffix = f".{clean_codec}"
        dest_path = audio_dir / f"{stem}{orig_suffix}"
        if not dest_path.exists():
            tmp_dest = audio_dir / f"{stem}{orig_suffix}.tmp.{uuid.uuid4().hex[:6]}"
            try:
                tmp_dest.write_bytes(raw_bytes)
                tmp_dest.replace(dest_path)
            finally:
                tmp_dest.unlink(missing_ok=True)

    effective_device_name = device_name.strip() or (
        f"{device_type}:{device_id}" if device_id.strip() else device_type
    )
    meta_extra: dict[str, Any] = {
        "device_type": device_type,
        "device_id": device_id or None,
        "session_id": session_id or None,
        "session_label": session_label or None,
        "seq": seq,
        "hardware_file_id": hardware_file_id.strip() or None,
        "capture_mode": capture_mode.strip() or None,
        "transport": transport.strip() or None,
        "codec": clean_codec,
        "sample_rate": sample_rate,
        "channels": channels,
        "force_transcribe": force_transcribe,
    }
    task, duplicate = storage.create_audio_task(
        chunk_id=clean_chunk_id,
        recorded_at=recorded_at or None,
        audio_path=str(dest_path),
        duration_sec=duration_sec,
        saved_silence_sec=saved_silence_sec,
        is_highlight=is_highlight,
        highlight_note=highlight_note,
        device_name=effective_device_name,
        metadata_extra=meta_extra,
    )
    audio_saved = bool(dest_path.is_file() and dest_path.stat().st_size > 0)

    clean_dev_id = device_id.strip()
    if record_device and clean_dev_id:
        eff_vendor = vendor if vendor is not None else device_type
        storage.record_device_ingest(
            clean_dev_id,
            vendor=eff_vendor,
            device_name=device_name.strip() or None,
            transport=transport.strip() or None,
            firmware_version=firmware_version.strip() or None,
            battery_pct=battery_pct,
            ip_address=ip_address.strip() or None,
            increment_chunks=not duplicate,
        )

    if duplicate:
        if sync and task["status"] in ("queued", "processing"):
            task = _process_audio_task(task["id"], force_transcribe=force_transcribe)
        return {
            "ok": True,
            "chunk_id": clean_chunk_id,
            "task_id": task["id"],
            "status": task["status"],
            "duplicate": True,
            "transcript": task["transcript"],
            "is_highlight": bool(task["is_highlight"]),
            "highlight_note": task["highlight_note"],
            "device_type": device_type,
            "device_id": device_id,
            "session_id": session_id,
            "session_label": session_label,
            "seq": seq,
            "codec": clean_codec,
            "audio_saved": audio_saved,
        }

    if sync:
        updated = _process_audio_task(task["id"], force_transcribe=force_transcribe)
        return {
            "ok": updated["status"] == "done",
            "chunk_id": clean_chunk_id,
            "task_id": updated["id"],
            "status": updated["status"],
            "duplicate": False,
            "transcript": updated["transcript"],
            "is_highlight": bool(updated["is_highlight"]),
            "highlight_note": updated["highlight_note"],
            "device_type": device_type,
            "device_id": device_id,
            "session_id": session_id,
            "session_label": session_label,
            "seq": seq,
            "codec": clean_codec,
            "audio_saved": audio_saved,
            "error": updated.get("error"),
        }

    _get_executor().submit(_process_audio_task, task["id"], force_transcribe=force_transcribe)
    return {
        "ok": True,
        "chunk_id": clean_chunk_id,
        "task_id": task["id"],
        "status": "queued",
        "duplicate": False,
        "transcript": "",
        "is_highlight": bool(is_highlight),
        "highlight_note": highlight_note,
        "device_type": device_type,
        "device_id": device_id,
        "session_id": session_id,
        "session_label": session_label,
        "seq": seq,
        "codec": clean_codec,
        "audio_saved": audio_saved,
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
    session_id: str = Form(""),
    session_label: str = Form(""),
    force_transcribe: str = Form("false"),
    sync: int = Query(0),
) -> dict[str, Any]:
    try:
        raw_bytes = await file.read()
    finally:
        await file.close()
    return _ingest_audio_bytes(
        raw_bytes=raw_bytes,
        chunk_id=chunk_id,
        filename=file.filename or "audio.m4a",
        recorded_at=recorded_at,
        duration_sec=_parse_float(duration_sec),
        saved_silence_sec=_parse_float(saved_silence_sec),
        is_highlight=_parse_bool(is_highlight),
        highlight_note=highlight_note,
        device_type="ios",
        device_name=device_name,
        session_id=session_id.strip(),
        session_label=session_label.strip(),
        force_transcribe=_parse_bool(force_transcribe),
        sync=(sync == 1),
    )


@app.post("/api/ingest/audio", dependencies=[Depends(require_token)])
async def api_ingest_audio(
    request: Request,
    file: UploadFile = File(...),
    device_type: str = Form("esp32"),
    device_id: str = Form(""),
    session_id: str = Form(""),
    session_label: str = Form(""),
    seq: str = Form(""),
    chunk_id: str = Form(""),
    codec: str = Form("m4a"),
    sample_rate: str = Form("16000"),
    channels: str = Form("1"),
    recorded_at: str = Form(""),
    duration_sec: str = Form("0.0"),
    saved_silence_sec: str = Form("0.0"),
    is_highlight: str = Form("false"),
    highlight_note: str = Form(""),
    device_name: str = Form(""),
    battery_pct: str = Form(""),
    firmware_version: str = Form(""),
    transport: str = Form(""),
    force_transcribe: str = Form("false"),
    sync: int = Query(0),
) -> dict[str, Any]:
    try:
        raw_bytes = await file.read()
    finally:
        await file.close()
    clean_type = re.sub(r"[^a-z0-9_-]+", "", device_type.strip().lower()) or "custom"
    clean_dev = device_id.strip()
    clean_sess = session_id.strip()
    parsed_seq: int | None = None
    if seq.strip():
        try:
            parsed_seq = int(seq.strip())
        except ValueError:
            raise HTTPException(status_code=400, detail="seq must be an integer")

    effective_chunk_id = chunk_id.strip()
    if not effective_chunk_id:
        if clean_sess and parsed_seq is not None:
            effective_chunk_id = f"{clean_type}_{clean_dev or 'node'}_{clean_sess}_seq{parsed_seq}"
        else:
            effective_chunk_id = f"{clean_type}_{clean_dev or 'node'}_{uuid.uuid4().hex[:12]}"

    try:
        sr = max(8000, min(48000, int(sample_rate.strip() or "16000")))
    except ValueError:
        sr = 16000
    try:
        ch = max(1, min(2, int(channels.strip() or "1")))
    except ValueError:
        ch = 1

    return _ingest_audio_bytes(
        raw_bytes=raw_bytes,
        chunk_id=effective_chunk_id,
        filename=file.filename or f"ingest.{codec.strip().lower() or 'wav'}",
        codec=codec,
        sample_rate=sr,
        channels=ch,
        recorded_at=recorded_at,
        duration_sec=_parse_float(duration_sec),
        saved_silence_sec=_parse_float(saved_silence_sec),
        is_highlight=_parse_bool(is_highlight),
        highlight_note=highlight_note,
        device_type=clean_type,
        device_id=clean_dev,
        device_name=device_name,
        session_id=clean_sess,
        session_label=session_label.strip(),
        seq=parsed_seq,
        battery_pct=_parse_opt_int(battery_pct),
        firmware_version=firmware_version.strip(),
        transport=transport.strip(),
        ip_address=_client_ip_from_request(request),
        force_transcribe=_parse_bool(force_transcribe),
        sync=(sync == 1),
    )


@app.post("/api/ingest/file", dependencies=[Depends(require_token)])
async def api_ingest_file(
    request: Request,
    file: UploadFile = File(...),
    hardware_file_id: str = Form(""),
    device_id: str = Form(""),
    vendor: str = Form("plaud"),
    device_name: str = Form(""),
    recorded_at: str = Form(""),
    capture_mode: str = Form("ambient"),
    is_highlight: str = Form("false"),
    highlight_note: str = Form(""),
    transport: str = Form("wifi"),
    firmware_version: str = Form(""),
    battery_pct: str = Form(""),
    codec: str = Form(""),
    sync: int = Query(0),
) -> dict[str, Any]:
    try:
        raw_bytes = await file.read()
    finally:
        await file.close()
    clean_vendor = re.sub(r"[^a-z0-9_-]+", "", vendor.strip().lower()) or "plaud"
    clean_dev = device_id.strip()
    clean_hw_id = hardware_file_id.strip()
    raw_mode = capture_mode.strip().lower()
    clean_mode = "call" if raw_mode == "call" else "ambient"

    if clean_hw_id:
        effective_chunk_id = f"hw_{clean_vendor}_{clean_dev or 'node'}_{clean_hw_id}"
    else:
        effective_chunk_id = f"hw_{clean_vendor}_{clean_dev or 'node'}_{uuid.uuid4().hex[:12]}"

    inferred_codec = codec.strip().lower()
    orig_filename = file.filename or ""
    if not inferred_codec and not Path(orig_filename).suffix:
        ctype = (file.content_type or "").split(";")[0].strip().lower()
        inferred_codec = _AUDIO_EXT_BY_CONTENT_TYPE.get(ctype, "")

    try:
        res = _ingest_audio_bytes(
            raw_bytes=raw_bytes,
            chunk_id=effective_chunk_id,
            filename=orig_filename or f"recording.{inferred_codec or 'm4a'}",
            codec=inferred_codec,
            recorded_at=recorded_at,
            is_highlight=_parse_bool(is_highlight),
            highlight_note=highlight_note,
            device_type=clean_vendor,
            device_id=clean_dev,
            device_name=device_name,
            hardware_file_id=clean_hw_id,
            capture_mode=clean_mode,
            battery_pct=_parse_opt_int(battery_pct),
            firmware_version=firmware_version.strip(),
            transport=transport.strip() or "wifi",
            ip_address=_client_ip_from_request(request),
            sync=(sync == 1),
        )
    except HTTPException:
        raise
    except Exception as exc:
        return {
            "ok": False,
            "segment_id": "",
            "task_id": "",
            "hardware_file_id": clean_hw_id,
            "duplicate": False,
            "status": "error",
            "capture_mode": clean_mode,
            "safe_to_delete": False,
            "transcript": "",
            "error": _sanitize_error_message(exc),
        }

    safe_to_delete = bool(res.get("audio_saved"))
    raw_err = res.get("error")
    return {
        "ok": bool(res.get("ok", True)) and safe_to_delete,
        "segment_id": res["task_id"],
        "task_id": res["task_id"],
        "hardware_file_id": clean_hw_id,
        "duplicate": bool(res["duplicate"]),
        "status": res["status"],
        "capture_mode": clean_mode,
        "safe_to_delete": safe_to_delete,
        "transcript": res.get("transcript", ""),
        "error": _sanitize_error_message(raw_err) if raw_err else None,
    }


_AUDIO_EXT_BY_CONTENT_TYPE = {
    "audio/wav": "wav",
    "audio/x-wav": "wav",
    "audio/wave": "wav",
    "audio/mp4": "m4a",
    "audio/m4a": "m4a",
    "audio/x-m4a": "m4a",
    "audio/mpeg": "mp3",
    "audio/mp3": "mp3",
    "audio/aac": "aac",
    "audio/ogg": "ogg",
    "audio/opus": "opus",
    "audio/flac": "flac",
    "audio/x-caf": "caf",
    "audio/aiff": "aiff",
}


@app.post("/api/ingest/webhook", dependencies=[Depends(require_token)])
def api_ingest_webhook(request: Request, body: WebhookIngestRequest) -> dict[str, Any]:
    clean_audio_url = body.audio_url.strip()
    clean_text = body.text.strip()
    clean_url = body.url.strip()
    clean_source = body.source_app.strip() or "webhook"
    clean_dev = body.device_id.strip()

    if clean_audio_url:
        parsed = urlparse(clean_audio_url)
        if parsed.scheme.lower() not in ("http", "https") or not parsed.netloc:
            raise HTTPException(status_code=400, detail="audio_url must be a valid http(s) URL")
        try:
            resp = httpx.get(clean_audio_url, timeout=30.0, follow_redirects=True)
            resp.raise_for_status()
        except httpx.HTTPError as exc:
            raise HTTPException(status_code=502, detail=f"Failed to download audio_url: {exc}") from exc

        content_len_hdr = (resp.headers.get("content-length") or "").strip()
        if content_len_hdr.isdigit() and int(content_len_hdr) > _MAX_WEBHOOK_AUDIO_BYTES:
            raise HTTPException(status_code=413, detail="audio_url payload exceeds size limit")
        raw_bytes = resp.content
        if not raw_bytes:
            raise HTTPException(status_code=400, detail="Downloaded audio_url payload is empty")
        if len(raw_bytes) > _MAX_WEBHOOK_AUDIO_BYTES:
            raise HTTPException(status_code=413, detail="audio_url payload exceeds size limit")

        url_path = Path(parsed.path or "")
        ext = url_path.suffix.lower().lstrip(".")
        if ext not in _SUPPORTED_CODECS:
            ctype = (resp.headers.get("content-type") or "").split(";")[0].strip().lower()
            ext = _AUDIO_EXT_BY_CONTENT_TYPE.get(ctype, "m4a")
        filename = url_path.name if url_path.suffix else f"webhook.{ext}"
        res = _ingest_audio_bytes(
            raw_bytes=raw_bytes,
            chunk_id=f"wh_{uuid.uuid4().hex[:12]}",
            filename=filename,
            codec=ext,
            recorded_at=body.recorded_at,
            highlight_note=body.note,
            device_type="generic",
            device_id=clean_dev,
            device_name=body.title.strip() or clean_dev or clean_source,
            ip_address=_client_ip_from_request(request),
            record_device=bool(clean_dev and clean_dev != "webhook"),
            sync=body.sync,
        )
        return {**res, "kind": "audio"}

    if clean_text:
        task = storage.create_webhook_note_task(
            title=body.title,
            transcript=clean_text,
            source_app=clean_source,
            url=clean_url,
            note=body.note,
            device_id=clean_dev,
            recorded_at=body.recorded_at or None,
        )
        cfg = load_config()
        exporter.export_clip_note(task, cfg=cfg)
        _refresh_daily_obsidian(task["date_str"])
        return {
            "ok": True,
            "task_id": task["id"],
            "kind": task["kind"],
            "status": task["status"],
            "title": task["title"],
            "transcript": task["transcript"],
        }

    if clean_url:
        share_payload = video_clip.extract_share_payload(clean_url)
        cleaned_url = share_payload["url"] or clean_url
        detected_platform = video_clip.detect_platform(cleaned_url, source_app=clean_source)
        task = storage.create_clip_task(
            url=cleaned_url,
            source_app=clean_source,
            note=body.note,
            clipped_at=body.recorded_at or None,
            title=body.title.strip() or share_payload["caption_title"],
            author=share_payload["caption_author"],
            platform=detected_platform,
            metadata_extra={
                "raw_share_text": clean_url,
                "caption_title": body.title.strip() or share_payload["caption_title"],
                "caption_author": share_payload["caption_author"],
                "device_id": clean_dev or None,
            },
        )
        if body.sync:
            updated = _process_clip_task(task["id"])
            return {
                "ok": updated["status"] == "done",
                "task_id": updated["id"],
                "kind": "clip",
                "status": updated["status"],
                "url": updated.get("source_url") or cleaned_url,
                "title": updated.get("title"),
                "transcript": updated.get("transcript", ""),
                "error": updated.get("error"),
            }
        _get_executor().submit(_process_clip_task, task["id"])
        return {
            "ok": True,
            "task_id": task["id"],
            "kind": "clip",
            "status": "queued",
            "url": cleaned_url,
            "title": task.get("title"),
        }

    raise HTTPException(status_code=400, detail="One of audio_url, text, or url is required")


async def _handle_ws_ingest(
    websocket: WebSocket,
    *,
    default_device_type: str = "esp32",
    default_device_id: str = "esp32-ws",
) -> None:
    """Shared streaming WebSocket handler for /ws/ingest/esp32 and /ws/ingest/stream."""
    cfg = load_config()
    expected = (cfg.pairing_token or "").strip()
    if expected:
        provided = _extract_token_from_headers_and_query(websocket.headers, websocket.query_params)
        if not provided or not hmac.compare_digest(provided, expected):
            await websocket.close(code=4401)
            return

    await websocket.accept()
    ws_client_ip = (
        websocket.client.host
        if (websocket.client and websocket.client.host not in ("", "testclient"))
        else ""
    )
    device_type = default_device_type
    vendor = default_device_type if default_device_type != "generic" else ""
    device_id = default_device_id
    device_name = ""
    firmware_version = ""
    battery_pct: int | None = None
    transport = "wifi"
    session_id = f"ws_{uuid.uuid4().hex[:8]}"
    session_label = ""
    codec = "pcm16"
    sample_rate = 16000
    channels = 1
    chunk_sec = 15.0
    sync_mode = True
    seq = 0
    buf = bytearray()
    pending_highlight = False
    pending_highlight_note = ""

    def _flush_buffer(reason: str) -> dict[str, Any] | None:
        nonlocal seq, buf, pending_highlight, pending_highlight_note
        if not buf:
            return None
        payload = bytes(buf)
        buf.clear()
        is_hl = pending_highlight
        hl_note = pending_highlight_note
        pending_highlight = False
        pending_highlight_note = ""
        seq += 1
        chunk_id = f"{device_type}_{device_id}_{session_id}_seq{seq}"
        eff_vendor = vendor or (device_type if device_type != "generic" else None)
        res = _ingest_audio_bytes(
            raw_bytes=payload,
            chunk_id=chunk_id,
            filename=f"ws_chunk.{codec}",
            codec=codec,
            sample_rate=sample_rate,
            channels=channels,
            is_highlight=is_hl,
            highlight_note=hl_note,
            device_type=device_type,
            vendor=eff_vendor,
            device_id=device_id,
            device_name=device_name,
            session_id=session_id,
            session_label=session_label,
            seq=seq,
            battery_pct=battery_pct,
            firmware_version=firmware_version,
            transport=transport,
            ip_address=ws_client_ip,
            sync=sync_mode,
        )
        res["event"] = "chunk_committed"
        res["reason"] = reason
        return res

    try:
        while True:
            msg = await websocket.receive()
            if msg.get("type") == "websocket.disconnect":
                break
            if "text" in msg and msg["text"] is not None:
                try:
                    ctrl = json.loads(msg["text"])
                except json.JSONDecodeError:
                    await websocket.send_json({"ok": False, "error": "Invalid JSON control frame"})
                    continue
                if not isinstance(ctrl, dict):
                    await websocket.send_json({"ok": False, "error": "Control frame must be a JSON object"})
                    continue
                mtype = str(ctrl.get("type") or "").strip().lower()
                if mtype == "start":
                    raw_vendor = str(ctrl.get("vendor") or "").strip().lower()
                    device_type = (
                        str(ctrl.get("device_type") or raw_vendor or device_type).strip().lower()
                        or default_device_type
                    )
                    if raw_vendor:
                        vendor = raw_vendor
                    elif device_type and device_type != "generic":
                        vendor = device_type
                    raw_dev_id = str(ctrl.get("device_id") or "").strip()
                    device_id = raw_dev_id or device_id or default_device_id
                    device_name = str(ctrl.get("device_name") or device_name).strip()
                    firmware_version = str(ctrl.get("firmware_version") or firmware_version).strip()
                    if "battery_pct" in ctrl:
                        battery_pct = _parse_opt_int(ctrl.get("battery_pct"))
                    transport = str(ctrl.get("transport") or transport).strip() or "wifi"
                    session_id = str(ctrl.get("session_id") or session_id).strip() or session_id
                    session_label = str(ctrl.get("session_label") or session_label).strip()
                    codec = str(ctrl.get("codec") or codec).strip().lower() or "pcm16"
                    parsed_sr = _parse_opt_int(ctrl.get("sample_rate"))
                    if parsed_sr is not None:
                        sample_rate = max(8000, min(48000, parsed_sr))
                    parsed_ch = _parse_opt_int(ctrl.get("channels"))
                    if parsed_ch is not None:
                        channels = max(1, min(2, parsed_ch))
                    if ctrl.get("chunk_sec") is not None:
                        parsed_chunk_sec = _parse_float(str(ctrl.get("chunk_sec")))
                        if parsed_chunk_sec > 0:
                            chunk_sec = max(1.0, min(300.0, parsed_chunk_sec))
                    sync_mode = bool(ctrl.get("sync", sync_mode))
                    if raw_dev_id:
                        eff_vendor = vendor or (device_type if device_type != "generic" else None)
                        storage.touch_device_heartbeat(
                            device_id,
                            vendor=eff_vendor,
                            device_name=device_name or None,
                            firmware_version=firmware_version or None,
                            battery_pct=battery_pct,
                            transport=transport,
                            ip_address=ws_client_ip or None,
                        )
                    await websocket.send_json({"ok": True, "event": "ready", "session_id": session_id})
                elif mtype == "highlight":
                    note = str(ctrl.get("note") or "").strip()
                    if buf:
                        pending_highlight = True
                        if note:
                            if pending_highlight_note and note not in pending_highlight_note:
                                pending_highlight_note = f"{pending_highlight_note}; {note}"
                            else:
                                pending_highlight_note = note
                        await websocket.send_json({"ok": True, "event": "highlight_recorded", "note": note})
                    else:
                        hl_task = storage.create_highlight_task(timestamp=None, note=note)
                        _refresh_daily_obsidian(hl_task["date_str"])
                        await websocket.send_json(
                            {
                                "ok": True,
                                "event": "highlight_recorded",
                                "note": note,
                                "task_id": hl_task["id"],
                            }
                        )
                elif mtype in ("ping", "heartbeat"):
                    if device_id:
                        eff_vendor = vendor or (device_type if device_type != "generic" else None)
                        storage.touch_device_heartbeat(
                            device_id,
                            vendor=eff_vendor,
                            device_name=device_name or None,
                            firmware_version=firmware_version or None,
                            battery_pct=battery_pct,
                            transport=transport,
                            ip_address=ws_client_ip or None,
                        )
                    await websocket.send_json({"ok": True, "event": "pong"})
                elif mtype in ("flush", "commit"):
                    out = _flush_buffer("flush")
                    await websocket.send_json(out or {"ok": True, "event": "empty"})
                elif mtype == "stop":
                    out = _flush_buffer("stop")
                    await websocket.send_json(out or {"ok": True, "event": "stopped"})
                    break
            elif "bytes" in msg and msg["bytes"] is not None:
                buf.extend(msg["bytes"])
                if codec == "pcm16":
                    max_bytes = int(chunk_sec * sample_rate * channels * 2)
                    if len(buf) >= max_bytes:
                        out = _flush_buffer("chunk_sec")
                        if out:
                            await websocket.send_json(out)
                elif codec in ("adpcm", "ima_adpcm", "ima-adpcm"):
                    max_bytes = max(1, int(chunk_sec * sample_rate * channels / 2))
                    if len(buf) >= max_bytes:
                        out = _flush_buffer("chunk_sec")
                        if out:
                            await websocket.send_json(out)
    except WebSocketDisconnect:
        pass
    finally:
        if buf:
            try:
                _flush_buffer("disconnect")
            except Exception:
                pass


@app.websocket("/ws/ingest/esp32")
async def ws_ingest_esp32(websocket: WebSocket) -> None:
    """Lightweight streaming WebSocket endpoint for ESP32 audio ingestion."""
    await _handle_ws_ingest(websocket, default_device_type="esp32", default_device_id="esp32-ws")


@app.websocket("/ws/ingest/stream")
async def ws_ingest_stream(websocket: WebSocket) -> None:
    """Unified hardware streaming WebSocket endpoint (ESP32 / Omi / ADPCM / Opus / PCM16)."""
    await _handle_ws_ingest(websocket, default_device_type="generic", default_device_id="stream-ws")


@app.post("/api/clip", dependencies=[Depends(require_token)])
def api_clip(body: ClipRequest) -> dict[str, Any]:
    raw_input = body.url.strip()
    if not raw_input:
        raise HTTPException(status_code=400, detail="url is required")
    share_payload = video_clip.extract_share_payload(raw_input)
    cleaned_url = share_payload["url"] or raw_input
    detected_platform = video_clip.detect_platform(cleaned_url, source_app=body.source_app)
    task = storage.create_clip_task(
        url=cleaned_url,
        source_app=body.source_app,
        note=body.note,
        clipped_at=body.clipped_at or None,
        title=share_payload["caption_title"],
        author=share_payload["caption_author"],
        platform=detected_platform,
        metadata_extra={
            "raw_share_text": raw_input,
            "caption_title": share_payload["caption_title"],
            "caption_author": share_payload["caption_author"],
        },
    )
    clip_id = task["metadata"].get("clip_id", task["id"])

    if body.sync:
        updated = _process_clip_task(task["id"])
        return {
            "ok": updated["status"] == "done",
            "task_id": updated["id"],
            "clip_id": clip_id,
            "status": updated["status"],
            "url": updated.get("source_url") or cleaned_url,
            "title": updated.get("title"),
            "author": updated.get("author"),
            "platform": updated.get("platform"),
            "track": (updated.get("metadata") or {}).get("track"),
            "transcript": updated.get("transcript", ""),
            "error": updated.get("error"),
        }

    _get_executor().submit(_process_clip_task, task["id"])
    return {
        "ok": True,
        "task_id": task["id"],
        "clip_id": clip_id,
        "status": "queued",
        "url": cleaned_url,
        "title": task.get("title"),
        "author": task.get("author"),
        "platform": task.get("platform"),
    }


@app.post("/api/clip/{task_id}/retry", dependencies=[Depends(require_token)])
def api_clip_retry(task_id: str) -> dict[str, Any]:
    task = storage.get_task(task_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Clip task not found")
    if task["kind"] != "clip":
        raise HTTPException(status_code=400, detail="Only clip tasks can be retried")
    updated = _process_clip_task(task_id)
    return {
        "ok": updated["status"] == "done",
        "task_id": updated["id"],
        "status": updated["status"],
        "task": storage.task_to_api_dict(updated),
        "error": updated.get("error"),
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
    ".opus": "audio/opus",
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
    if task["kind"] == "clip":
        updated = _process_clip_task(segment_id)
        return {
            "ok": updated["status"] == "done",
            "task": storage.task_to_api_dict(updated),
        }
    if task["kind"] != "audio":
        raise HTTPException(status_code=400, detail="Only audio or clip segments can be retranscribed")
    if _resolve_segment_audio_path(task) is None:
        raise HTTPException(status_code=404, detail="Audio file not found")
    engine_override = (body.engine or "").strip() if body and body.engine else None
    updated = _process_audio_task(segment_id, engine_override=engine_override, force_transcribe=True)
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


@app.post("/api/asr/test", dependencies=[Depends(require_token)])
def api_asr_test(body: ASRTestRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or ASRTestRequest()
    return transcriber.test_asr_connection(
        cfg,
        mode_override=req.mode,
        engine_override=req.engine,
        preset_override=req.preset,
        base_url_override=req.base_url,
        model_override=req.model,
        api_key_override=req.api_key,
    )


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
    if any(k in patch for k in ("watch_folder_enabled", "watch_folders", "watch_folder_poll_sec")):
        _reload_watch_folder_service(updated)
    payload = updated.to_public_dict()
    payload["cloud_dirs_detected"] = detect_cloud_dirs()
    return payload


@app.post("/api/devices/register", dependencies=[Depends(require_token)])
def api_devices_register(request: Request, body: DeviceRegisterRequest) -> dict[str, Any]:
    clean_id = body.device_id.strip()
    if not clean_id:
        raise HTTPException(status_code=400, detail="device_id is required")
    device = storage.upsert_device(
        clean_id,
        vendor=body.vendor,
        device_name=body.device_name,
        firmware_version=body.firmware_version,
        battery_pct=body.battery_pct,
        storage_free_mb=body.storage_free_mb,
        transport=body.transport,
        ip_address=body.ip_address.strip() or _client_ip_from_request(request),
        metadata=body.metadata,
    )
    return {"ok": True, "device": device}


@app.post("/api/devices/{device_id}/heartbeat", dependencies=[Depends(require_token)])
def api_device_heartbeat(
    request: Request,
    device_id: str,
    body: DeviceHeartbeatRequest | None = Body(default=None),
) -> dict[str, Any]:
    clean_id = device_id.strip()
    if not clean_id:
        raise HTTPException(status_code=400, detail="device_id is required")
    req = body or DeviceHeartbeatRequest()
    eff_ip = (req.ip_address or "").strip() or (_client_ip_from_request(request) or None)
    device = storage.touch_device_heartbeat(
        clean_id,
        battery_pct=req.battery_pct,
        storage_free_mb=req.storage_free_mb,
        firmware_version=req.firmware_version,
        ip_address=eff_ip,
        transport=req.transport,
        vendor=req.vendor,
        device_name=req.device_name,
        metadata=req.metadata,
    )
    return {"ok": True, "device": device}


@app.get("/api/devices", dependencies=[Depends(require_token)])
def api_devices(online_window_sec: int = Query(180, ge=1, le=86400)) -> dict[str, Any]:
    devices = storage.list_devices(online_window_sec=online_window_sec)
    online_count = sum(1 for d in devices if d["online"])
    return {
        "ok": True,
        "devices": devices,
        "online_count": online_count,
    }


@app.post("/api/integrations/plaud/token", dependencies=[Depends(require_token)])
def api_plaud_token(body: PlaudTokenRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or PlaudTokenRequest()
    client_id = (
        (req.client_id or "").strip()
        or (cfg.plaud_client_id or "").strip()
        or os.environ.get("PLAUD_CLIENT_ID", "").strip()
    )
    req_key = (req.api_key or "").strip()
    if req_key == SECRET_MASK:
        req_key = ""
    api_key = (
        req_key
        or (cfg.plaud_api_key or "").strip()
        or os.environ.get("PLAUD_API_KEY", "").strip()
    )
    api_base = (
        (req.api_base or "").strip()
        or (cfg.plaud_api_base or "").strip()
        or os.environ.get("PLAUD_API_BASE", "").strip()
        or "https://platform.plaud.cn/api"
    ).rstrip("/")

    if not client_id or not api_key:
        return {
            "ok": False,
            "configured": False,
            "error": "尚未配置 PLAUD_CLIENT_ID 或 PLAUD_API_KEY",
            "setup_guide": "docs/PLAUD_ADAPTER.md",
            "hint": "个人用户可直接使用右侧「自动监听文件夹」免资质接入 Plaud 导出音频；开发者请在设置或环境变量填入 Plaud Partner 凭证。",
        }

    token_url = f"{api_base}/oauth/token"
    try:
        resp = httpx.post(
            token_url,
            json={
                "client_id": client_id,
                "client_secret": api_key,
                "grant_type": "client_credentials",
            },
            headers={
                "X-API-Key": api_key,
                "Accept": "application/json",
            },
            timeout=10.0,
        )
        resp.raise_for_status()
        payload = resp.json() if resp.content else {}
        if not isinstance(payload, dict):
            raise ValueError("Invalid JSON token response from Plaud API")
        nested = payload.get("data") if isinstance(payload.get("data"), dict) else {}
        access_token = str(payload.get("access_token") or nested.get("access_token") or "").strip()
        expires_in = payload.get("expires_in") or nested.get("expires_in") or 7200
        if not access_token:
            err_msg = str(payload.get("error_description") or payload.get("message") or payload.get("error") or "Missing access_token")
            return {
                "ok": False,
                "configured": True,
                "error": err_msg,
                "setup_guide": "docs/PLAUD_ADAPTER.md",
            }
        return {
            "ok": True,
            "configured": True,
            "access_token": access_token,
            "expires_in": int(expires_in),
            "token_type": str(payload.get("token_type") or nested.get("token_type") or "Bearer"),
        }
    except Exception as exc:
        return {
            "ok": False,
            "configured": True,
            "error": str(exc).strip()[:300],
            "setup_guide": "docs/PLAUD_ADAPTER.md",
        }


@app.get("/api/watch-folder/status", dependencies=[Depends(require_token)])
def api_watch_folder_status() -> dict[str, Any]:
    svc = get_watch_folder_service()
    return {"ok": True, **svc.get_status()}


@app.post("/api/watch-folder/scan", dependencies=[Depends(require_token)])
def api_watch_folder_scan(
    body: WatchFolderScanRequest | None = Body(default=None),
    sync: int = Query(0),
) -> dict[str, Any]:
    svc = get_watch_folder_service()
    eff_sync = (sync == 1) or bool(body.sync if body else False)
    res = svc.scan_now(sync=eff_sync, skip_stability_check=True)
    return {
        "ok": True,
        "scanned_files": res["scanned_files"],
        "ingested_count": res["ingested_count"],
        "skipped_count": res["skipped_count"],
        "ingested_tasks": res["ingested_tasks"],
        "status": svc.get_status(),
    }


@app.put("/api/watch-folder/config", dependencies=[Depends(require_token)])
def api_watch_folder_config(body: WatchFolderConfigRequest) -> dict[str, Any]:
    patch: dict[str, Any] = {}
    if body.enabled is not None:
        patch["watch_folder_enabled"] = body.enabled
    if body.folders is not None:
        patch["watch_folders"] = body.folders
    if body.poll_sec is not None:
        patch["watch_folder_poll_sec"] = body.poll_sec
    updated = update_config(patch)
    svc = _reload_watch_folder_service(updated)
    return {"ok": True, **svc.get_status()}


@app.get("/api/models/status", dependencies=[Depends(require_token)])
def api_models_status() -> dict[str, Any]:
    return models_manager.get_models_status()


@app.post("/api/models/download", dependencies=[Depends(require_token)])
def api_models_download(
    body: ModelDownloadRequest | None = Body(default=None),
    sync: int = Query(0),
) -> dict[str, Any]:
    req = body or ModelDownloadRequest()
    eff_sync = (sync == 1) or bool(req.sync)
    return models_manager.start_sensevoice_download(force=bool(req.force), sync=eff_sync)
