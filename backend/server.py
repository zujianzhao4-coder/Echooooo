"""FastAPI + Bonjour (_echobean._tcp) server for EchoBean."""

from __future__ import annotations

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
from urllib.parse import quote

from fastapi import Body, Depends, FastAPI, File, Form, HTTPException, Query, Request, UploadFile, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse
from pydantic import BaseModel, Field

from backend import __version__, asr, exporter, google_drive_sync, storage, summarizer, transcriber, video_clip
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
        failed = storage.update_task(task_id, status="error", error=str(exc))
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
    asr_mode: str | None = None
    asr_cloud_preset: str | None = None
    asr_cloud_base_url: str | None = None
    asr_cloud_model: str | None = None
    asr_cloud_api_key: str | None = None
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


_SUPPORTED_CODECS = ("m4a", "wav", "opus", "pcm16", "aac", "mp3", "ogg", "flac", "caf", "aiff")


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
    device_id: str = "",
    device_name: str = "",
    session_id: str = "",
    session_label: str = "",
    seq: int | None = None,
    force_transcribe: bool = False,
    sync: bool = False,
) -> dict[str, Any]:
    """Shared ingestion pipeline for iOS /api/audio/upload, ESP32 /api/ingest/audio, and WS stream."""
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
    if clean_codec not in _SUPPORTED_CODECS:
        raise HTTPException(status_code=400, detail=f"Unsupported audio codec: {clean_codec}")

    audio_dir = get_data_dir() / "audio"
    audio_dir.mkdir(parents=True, exist_ok=True)
    stem = _safe_filename_stem(clean_chunk_id)

    if clean_codec in ("pcm16", "opus"):
        dest_path = audio_dir / f"{stem}.wav"
        if not dest_path.exists():
            with tempfile.TemporaryDirectory(prefix="echobean_ingest_") as tmpdir:
                tmp_in = Path(tmpdir) / f"in.{clean_codec if clean_codec != 'pcm16' else 'pcm'}"
                tmp_in.write_bytes(raw_bytes)
                if clean_codec == "pcm16":
                    transcriber.convert_pcm16_to_wav16k(
                        tmp_in,
                        dest_path,
                        sample_rate=sample_rate,
                        channels=channels,
                    )
                else:
                    transcriber.convert_to_wav16k(tmp_in, dest_path)
    else:
        orig_suffix = Path(filename or f"audio.{clean_codec}").suffix.lower() or f".{clean_codec}"
        if orig_suffix not in (".m4a", ".wav", ".aac", ".mp3", ".ogg", ".flac", ".caf", ".aiff"):
            orig_suffix = f".{clean_codec}"
        dest_path = audio_dir / f"{stem}{orig_suffix}"
        if not dest_path.exists():
            dest_path.write_bytes(raw_bytes)

    effective_device_name = device_name.strip() or (
        f"{device_type}:{device_id}" if device_id.strip() else device_type
    )
    meta_extra: dict[str, Any] = {
        "device_type": device_type,
        "device_id": device_id or None,
        "session_id": session_id or None,
        "session_label": session_label or None,
        "seq": seq,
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
            "device_type": device_type,
            "device_id": device_id,
            "session_id": session_id,
            "session_label": session_label,
            "seq": seq,
            "codec": clean_codec,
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
            "device_type": device_type,
            "device_id": device_id,
            "session_id": session_id,
            "session_label": session_label,
            "seq": seq,
            "codec": clean_codec,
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
        "device_type": device_type,
        "device_id": device_id,
        "session_id": session_id,
        "session_label": session_label,
        "seq": seq,
        "codec": clean_codec,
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
    raw_bytes = await file.read()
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
    force_transcribe: str = Form("false"),
    sync: int = Query(0),
) -> dict[str, Any]:
    raw_bytes = await file.read()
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
        force_transcribe=_parse_bool(force_transcribe),
        sync=(sync == 1),
    )


@app.websocket("/ws/ingest/esp32")
async def ws_ingest_esp32(websocket: WebSocket) -> None:
    """Lightweight streaming WebSocket endpoint for ESP32 PCM16/Opus audio ingestion."""
    cfg = load_config()
    expected = (cfg.pairing_token or "").strip()
    if expected:
        provided = _extract_token_from_headers_and_query(websocket.headers, websocket.query_params)
        if not provided or not hmac.compare_digest(provided, expected):
            await websocket.close(code=4401)
            return

    await websocket.accept()
    device_type = "esp32"
    device_id = "esp32-ws"
    session_id = f"ws_{uuid.uuid4().hex[:8]}"
    codec = "pcm16"
    sample_rate = 16000
    channels = 1
    chunk_sec = 15.0
    sync_mode = True
    seq = 0
    buf = bytearray()

    def _flush_buffer(reason: str) -> dict[str, Any] | None:
        nonlocal seq, buf
        if not buf:
            return None
        payload = bytes(buf)
        buf.clear()
        seq += 1
        chunk_id = f"{device_type}_{device_id}_{session_id}_seq{seq}"
        res = _ingest_audio_bytes(
            raw_bytes=payload,
            chunk_id=chunk_id,
            filename=f"ws_chunk.{codec}",
            codec=codec,
            sample_rate=sample_rate,
            channels=channels,
            device_type=device_type,
            device_id=device_id,
            session_id=session_id,
            seq=seq,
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
                mtype = str(ctrl.get("type") or "").strip().lower()
                if mtype == "start":
                    device_type = str(ctrl.get("device_type") or device_type).strip().lower() or "esp32"
                    device_id = str(ctrl.get("device_id") or device_id).strip() or "esp32-ws"
                    session_id = str(ctrl.get("session_id") or session_id).strip() or session_id
                    codec = str(ctrl.get("codec") or codec).strip().lower() or "pcm16"
                    sample_rate = max(8000, min(48000, int(ctrl.get("sample_rate") or sample_rate)))
                    channels = max(1, min(2, int(ctrl.get("channels") or channels)))
                    chunk_sec = max(1.0, min(300.0, float(ctrl.get("chunk_sec") or chunk_sec)))
                    sync_mode = bool(ctrl.get("sync", sync_mode))
                    await websocket.send_json({"ok": True, "event": "ready", "session_id": session_id})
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
    except WebSocketDisconnect:
        pass
    finally:
        if buf:
            try:
                _flush_buffer("disconnect")
            except Exception:
                pass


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
    payload = updated.to_public_dict()
    payload["cloud_dirs_detected"] = detect_cloud_dirs()
    return payload
