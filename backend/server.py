"""FastAPI + Bonjour (_echobean._tcp) server for EchoBean."""

from __future__ import annotations

import asyncio
import hashlib
import hmac
import json
import logging
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import uuid
from collections import deque
from concurrent.futures import ThreadPoolExecutor
from contextlib import asynccontextmanager
from datetime import date, datetime, timedelta
from logging.handlers import RotatingFileHandler
from pathlib import Path
from typing import Any
from urllib.parse import parse_qsl, quote, urlencode, urljoin, urlparse, urlsplit, urlunsplit

import httpx
from fastapi import Body, Depends, FastAPI, File, Form, HTTPException, Query, Request, Response, UploadFile, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse, JSONResponse, StreamingResponse
from pydantic import BaseModel, Field

from adapters.watch_folder.watcher import WatchFolderService
from backend import (
    __version__,
    asr,
    diagnostics,
    environment,
    event_bus,
    exporter,
    feishu_integration,
    google_drive_sync,
    memory_ai,
    models_manager,
    plaud_integration,
    session_service,
    storage,
    summarizer,
    transcriber,
    video_clip,
    voice_memos,
)
from backend.clip_extractors import ClipErrorCode, StructuredClipError, clip_error_message, webview_bridge
from backend.config import (
    SECRET_MASK,
    EchoBeanConfig,
    detect_cloud_dirs,
    ensure_writable_tempdir,
    get_data_dir,
    load_config,
    resolve_path,
    temporary_directory,
    update_config,
)

_EXECUTOR: ThreadPoolExecutor | None = None
_EXECUTOR_LOCK = threading.Lock()
_BONJOUR_LOCK = threading.RLock()
_BONJOUR_PROC: subprocess.Popen[bytes] | None = None
_WATCH_SERVICE_LOCK = threading.RLock()
_WATCH_SERVICE: WatchFolderService | None = None
_VOICE_MEMOS_LOCK = threading.RLock()
_VOICE_MEMOS_SERVICE: voice_memos.VoiceMemosSyncService | None = None

_BACKEND_LOGGER_LOCK = threading.RLock()
_BACKEND_LOG_MAX_BYTES = 5 * 1024 * 1024
_BACKEND_LOG_BACKUP_COUNT = 2
_SENSITIVE_QUERY_HINTS = ("token", "sign", "sig", "key", "secret", "auth", "session", "ticket")
_WEBVIEW_CALLBACK_MAX_BODY_BYTES = 8 * 1024 * 1024
_WEBVIEW_CALLBACK_PATH_RE = re.compile(r"^/api/clip/[^/]+/webview_(?:ack|result)/?$")
_WEBVIEW_LOCAL_HOSTS = ("127.0.0.1", "::1", "localhost", "testclient", "")


def _resolve_backend_log_path() -> Path:
    env_dir = os.environ.get("ECHOBEAN_LOG_DIR", "").strip()
    base = Path(env_dir).expanduser() if env_dir else (Path.home() / "Library" / "Logs" / "Echooooo")
    return base / "backend.log"


def _get_backend_logger() -> logging.Logger:
    """Return a rotating backend file logger (5 MB x 2 files) without hardcoded user paths."""
    logger = logging.getLogger("echobean.backend")
    logger.setLevel(logging.INFO)
    logger.propagate = False
    log_path = _resolve_backend_log_path()
    key = str(log_path)
    with _BACKEND_LOGGER_LOCK:
        if getattr(logger, "_echobean_log_path", "") == key and logger.handlers:
            return logger
        for existing in list(logger.handlers):
            logger.removeHandler(existing)
            try:
                existing.close()
            except Exception:
                pass
        try:
            log_path.parent.mkdir(parents=True, exist_ok=True)
            handler = RotatingFileHandler(
                log_path,
                maxBytes=_BACKEND_LOG_MAX_BYTES,
                backupCount=_BACKEND_LOG_BACKUP_COUNT,
                encoding="utf-8",
            )
            handler.setLevel(logging.INFO)
            handler.setFormatter(
                logging.Formatter("%(asctime)s [%(levelname)s] %(name)s: %(message)s")
            )
            logger.addHandler(handler)
            logger._echobean_log_path = key  # type: ignore[attr-defined]
        except Exception:
            logger._echobean_log_path = ""  # type: ignore[attr-defined]
    return logger


def _redact_url_for_log(url: str) -> str:
    """Strip signature/token-like query values before writing a URL to diagnostics logs."""
    raw = str(url or "").strip()
    if not raw:
        return ""
    try:
        parts = urlsplit(raw)
        if not parts.query:
            return raw
        redacted_pairs: list[tuple[str, str]] = []
        for key, value in parse_qsl(parts.query, keep_blank_values=True):
            low_key = key.lower()
            if any(hint in low_key for hint in _SENSITIVE_QUERY_HINTS):
                redacted_pairs.append((key, "***"))
            else:
                redacted_pairs.append((key, str(value)[:60]))
        return urlunsplit((parts.scheme, parts.netloc, parts.path, urlencode(redacted_pairs), ""))
    except Exception:
        return raw[:180]

_HARDWARE_EVENTS_LOCK = threading.RLock()
_HARDWARE_EVENTS: deque[dict[str, Any]] = deque(maxlen=60)

_TASK_RUN_LOCKS_GUARD = threading.Lock()
_TASK_RUN_LOCKS: dict[str, threading.Lock] = {}
_SUBMITTED_TASK_IDS: set[str] = set()

_DAILY_EXPORT_LOCKS_GUARD = threading.Lock()
_DAILY_EXPORT_LOCKS: dict[str, threading.Lock] = {}

_LAN_IP_CACHE_TTL_SEC = 30.0
_LAN_IP_CACHE_LOCK = threading.RLock()
_LAN_IP_CACHE: dict[str, Any] = {"key": None, "ts": 0.0, "ip": "127.0.0.1"}

_TAILSCALE_CACHE_TTL_SEC = 30.0
_TAILSCALE_CACHE_LOCK = threading.RLock()
_TAILSCALE_CACHE: dict[str, Any] = {
    "key": None,
    "ts": 0.0,
    "info": {"tailscale_ip": None, "tailscale_dns_name": None, "tailscale_https_url": None},
}


def _get_task_run_lock(task_id: str) -> threading.Lock:
    with _TASK_RUN_LOCKS_GUARD:
        lock = _TASK_RUN_LOCKS.get(task_id)
        if lock is None:
            if len(_TASK_RUN_LOCKS) > 512:
                # Prune unlocked entries that are not queued/submitted to keep dict bounded
                for key in list(_TASK_RUN_LOCKS.keys()):
                    cand = _TASK_RUN_LOCKS.get(key)
                    if cand is not None and not cand.locked() and key not in _SUBMITTED_TASK_IDS:
                        _TASK_RUN_LOCKS.pop(key, None)
            lock = threading.Lock()
            _TASK_RUN_LOCKS[task_id] = lock
        return lock


def _get_active_running_task_ids() -> set[str]:
    """Return task IDs queued in the executor or currently executing inside a worker lock."""
    with _TASK_RUN_LOCKS_GUARD:
        active = {key for key, lock in _TASK_RUN_LOCKS.items() if lock.locked()}
        active.update(_SUBMITTED_TASK_IDS)
        return active


def _get_daily_export_lock(date_str: str) -> threading.Lock:
    clean_date = storage.parse_date_str(date_str or None)
    with _DAILY_EXPORT_LOCKS_GUARD:
        lock = _DAILY_EXPORT_LOCKS.get(clean_date)
        if lock is None:
            if len(_DAILY_EXPORT_LOCKS) > 128:
                for key in list(_DAILY_EXPORT_LOCKS.keys()):
                    cand = _DAILY_EXPORT_LOCKS.get(key)
                    if cand is not None and not cand.locked():
                        _DAILY_EXPORT_LOCKS.pop(key, None)
            lock = threading.Lock()
            _DAILY_EXPORT_LOCKS[clean_date] = lock
        return lock


def clear_tailscale_cache() -> None:
    with _TAILSCALE_CACHE_LOCK:
        _TAILSCALE_CACHE["key"] = None
        _TAILSCALE_CACHE["ts"] = 0.0
        _TAILSCALE_CACHE["info"] = {
            "tailscale_ip": None,
            "tailscale_dns_name": None,
            "tailscale_https_url": None,
        }


def clear_lan_ip_cache() -> None:
    with _LAN_IP_CACHE_LOCK:
        _LAN_IP_CACHE["key"] = None
        _LAN_IP_CACHE["ts"] = 0.0
        _LAN_IP_CACHE["ip"] = "127.0.0.1"
    clear_tailscale_cache()

_AUTO_SUMMARIZE_LOCK = threading.RLock()
_AUTO_SUMMARIZE_TIMERS: dict[str, threading.Timer] = {}
_AUTO_SUMMARIZE_GENERATIONS: dict[str, int] = {}
_AUTO_SUMMARIZE_DEFERRALS: dict[str, int] = {}
_AUTO_SUMMARIZE_DATE_LOCKS: dict[str, threading.Lock] = {}
_AUTO_SUMMARIZE_RUNNING_DATES: set[str] = set()
_AUTO_SUMMARIZE_LAST_TRIGGERED_AT: str | None = None
_AUTO_SUMMARIZE_LAST_DATE: str | None = None
_AUTO_SUMMARIZE_LAST_ERROR: str = ""
_AUTO_SUMMARIZE_SHUTTING_DOWN = False


def _record_hardware_event(
    kind: str,
    summary: str,
    *,
    device_id: str = "",
    device_name: str = "",
    status: str = "ok",
) -> dict[str, Any]:
    entry = {
        "id": f"evt_{uuid.uuid4().hex[:10]}",
        "timestamp": datetime.now().astimezone().isoformat(timespec="seconds"),
        "kind": kind,
        "device_id": device_id,
        "device_name": device_name,
        "summary": summary,
        "status": status,
    }
    with _HARDWARE_EVENTS_LOCK:
        _HARDWARE_EVENTS.append(entry)
    return entry


def _get_auto_summarize_status() -> dict[str, Any]:
    cfg = load_config()
    with _AUTO_SUMMARIZE_LOCK:
        return {
            "enabled": cfg.auto_summarize_enabled,
            "debounce_sec": cfg.auto_summarize_debounce_sec,
            "pending_dates": sorted(_AUTO_SUMMARIZE_TIMERS.keys()),
            "running": bool(_AUTO_SUMMARIZE_RUNNING_DATES),
            "last_triggered_at": _AUTO_SUMMARIZE_LAST_TRIGGERED_AT,
            "last_date": _AUTO_SUMMARIZE_LAST_DATE,
            "last_error": _AUTO_SUMMARIZE_LAST_ERROR,
        }


def _cancel_pending_auto_summarize_timers() -> None:
    with _AUTO_SUMMARIZE_LOCK:
        timers = list(_AUTO_SUMMARIZE_TIMERS.values())
        _AUTO_SUMMARIZE_TIMERS.clear()
        _AUTO_SUMMARIZE_DEFERRALS.clear()
        for date_key in list(_AUTO_SUMMARIZE_GENERATIONS.keys()):
            _AUTO_SUMMARIZE_GENERATIONS[date_key] = _AUTO_SUMMARIZE_GENERATIONS[date_key] + 1
        for timer in timers:
            timer.cancel()


def _stop_auto_summarize_timers() -> None:
    global _AUTO_SUMMARIZE_SHUTTING_DOWN
    with _AUTO_SUMMARIZE_LOCK:
        _AUTO_SUMMARIZE_SHUTTING_DOWN = True
        timers = list(_AUTO_SUMMARIZE_TIMERS.values())
        _AUTO_SUMMARIZE_TIMERS.clear()
        _AUTO_SUMMARIZE_DEFERRALS.clear()
        for date_key in list(_AUTO_SUMMARIZE_GENERATIONS.keys()):
            _AUTO_SUMMARIZE_GENERATIONS[date_key] = _AUTO_SUMMARIZE_GENERATIONS[date_key] + 1
        for timer in timers:
            timer.cancel()


def _reset_auto_summarize_state() -> None:
    global _AUTO_SUMMARIZE_SHUTTING_DOWN
    global _AUTO_SUMMARIZE_LAST_TRIGGERED_AT
    global _AUTO_SUMMARIZE_LAST_DATE
    global _AUTO_SUMMARIZE_LAST_ERROR
    with _AUTO_SUMMARIZE_LOCK:
        timers = list(_AUTO_SUMMARIZE_TIMERS.values())
        _AUTO_SUMMARIZE_TIMERS.clear()
        _AUTO_SUMMARIZE_DEFERRALS.clear()
        _AUTO_SUMMARIZE_GENERATIONS.clear()
        _AUTO_SUMMARIZE_RUNNING_DATES.clear()
        for timer in timers:
            timer.cancel()
        _AUTO_SUMMARIZE_SHUTTING_DOWN = False
        _AUTO_SUMMARIZE_LAST_TRIGGERED_AT = None
        _AUTO_SUMMARIZE_LAST_DATE = None
        _AUTO_SUMMARIZE_LAST_ERROR = ""
    with _HARDWARE_EVENTS_LOCK:
        _HARDWARE_EVENTS.clear()


def _schedule_auto_summarize(date_str: str) -> bool:
    if os.environ.get("ECHOBEAN_DISABLE_AUTO_SUMMARIZE", "") == "1":
        return False
    cfg = load_config()
    if not cfg.auto_summarize_enabled:
        return False
    clean_date = storage.parse_date_str(date_str or None)
    delay_sec = max(1, min(1800, int(cfg.auto_summarize_debounce_sec)))
    with _AUTO_SUMMARIZE_LOCK:
        if _AUTO_SUMMARIZE_SHUTTING_DOWN:
            return False
        old = _AUTO_SUMMARIZE_TIMERS.pop(clean_date, None)
        if old is not None:
            old.cancel()
        _AUTO_SUMMARIZE_DEFERRALS[clean_date] = 0
        gen = _AUTO_SUMMARIZE_GENERATIONS.get(clean_date, 0) + 1
        _AUTO_SUMMARIZE_GENERATIONS[clean_date] = gen
        timer = threading.Timer(
            float(delay_sec),
            _auto_summarize_timer_fire,
            args=(clean_date, gen),
        )
        timer.daemon = True
        _AUTO_SUMMARIZE_TIMERS[clean_date] = timer
        timer.start()
    return True


def _auto_summarize_timer_fire(date_str: str, generation: int | None = None) -> None:
    global _AUTO_SUMMARIZE_LAST_TRIGGERED_AT
    global _AUTO_SUMMARIZE_LAST_DATE
    global _AUTO_SUMMARIZE_LAST_ERROR

    clean_date = storage.parse_date_str(date_str or None)
    with _AUTO_SUMMARIZE_LOCK:
        if _AUTO_SUMMARIZE_SHUTTING_DOWN:
            return
        if generation is not None and _AUTO_SUMMARIZE_GENERATIONS.get(clean_date) != generation:
            return
        _AUTO_SUMMARIZE_TIMERS.pop(clean_date, None)

    if os.environ.get("ECHOBEAN_DISABLE_AUTO_SUMMARIZE", "") == "1":
        return
    cfg = load_config()
    if not cfg.auto_summarize_enabled:
        return

    tasks = storage.list_tasks(date_str=clean_date, limit=5000)
    active_statuses = {"queued", "processing", "pending", "running"}
    has_pending = any(
        (t.get("status") or "").strip().lower() in active_statuses
        for t in tasks
    )
    if has_pending:
        with _AUTO_SUMMARIZE_LOCK:
            if _AUTO_SUMMARIZE_SHUTTING_DOWN:
                return
            if generation is not None and _AUTO_SUMMARIZE_GENERATIONS.get(clean_date) != generation:
                return
            deferrals = _AUTO_SUMMARIZE_DEFERRALS.get(clean_date, 0)
            if deferrals < 30:
                _AUTO_SUMMARIZE_DEFERRALS[clean_date] = deferrals + 1
                defer_delay = max(1, min(int(cfg.auto_summarize_debounce_sec), 5))
                next_gen = _AUTO_SUMMARIZE_GENERATIONS.get(clean_date, 0) + 1
                _AUTO_SUMMARIZE_GENERATIONS[clean_date] = next_gen
                timer = threading.Timer(
                    float(defer_delay),
                    _auto_summarize_timer_fire,
                    args=(clean_date, next_gen),
                )
                timer.daemon = True
                _AUTO_SUMMARIZE_TIMERS[clean_date] = timer
                timer.start()
                return
            _AUTO_SUMMARIZE_DEFERRALS.pop(clean_date, None)
    else:
        with _AUTO_SUMMARIZE_LOCK:
            _AUTO_SUMMARIZE_DEFERRALS.pop(clean_date, None)

    with _AUTO_SUMMARIZE_LOCK:
        if _AUTO_SUMMARIZE_SHUTTING_DOWN:
            return
        if generation is not None and _AUTO_SUMMARIZE_GENERATIONS.get(clean_date) != generation:
            return
        date_lock = _AUTO_SUMMARIZE_DATE_LOCKS.setdefault(clean_date, threading.Lock())

    with date_lock:
        with _AUTO_SUMMARIZE_LOCK:
            if _AUTO_SUMMARIZE_SHUTTING_DOWN:
                return
            if generation is not None and _AUTO_SUMMARIZE_GENERATIONS.get(clean_date) != generation:
                return
            _AUTO_SUMMARIZE_RUNNING_DATES.add(clean_date)

        triggered_at = storage.now_iso()
        err_msg = ""
        summary_res: dict[str, Any] | None = None
        try:
            summary_res = _run_daily_summary_pipeline(clean_date)
            err_msg = str(summary_res.get("llm_error") or "")
        except Exception as exc:
            err_msg = _sanitize_error_message(exc)
        finally:
            with _AUTO_SUMMARIZE_LOCK:
                _AUTO_SUMMARIZE_RUNNING_DATES.discard(clean_date)
                _AUTO_SUMMARIZE_LAST_TRIGGERED_AT = triggered_at
                _AUTO_SUMMARIZE_LAST_DATE = clean_date
                _AUTO_SUMMARIZE_LAST_ERROR = err_msg

        if summary_res is not None:
            backend_name = summary_res.get("llm_backend") or "offline"
            _record_hardware_event(
                "auto_summary",
                f"自动汇总 {clean_date} 日报并同步 Obsidian ({backend_name})",
                status="ok",
            )
        else:
            _record_hardware_event(
                "auto_summary",
                f"自动汇总 {clean_date} 失败：{err_msg}",
                status="error",
            )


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
    """Detect active physical/LAN IPv4 address (30s TTL cached), avoiding Clash TUN fake-IP interfaces."""
    cache_key = (
        sys.platform,
        id(subprocess.run),
        id(socket.socket),
        id(socket.getaddrinfo),
    )
    now = time.monotonic()
    with _LAN_IP_CACHE_LOCK:
        if (
            _LAN_IP_CACHE["key"] == cache_key
            and (now - float(_LAN_IP_CACHE["ts"])) < _LAN_IP_CACHE_TTL_SEC
        ):
            return str(_LAN_IP_CACHE["ip"])

    detected = "127.0.0.1"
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
                    detected = candidate
                    break
            except Exception:
                continue

    # 2. Check UDP routing to private LAN target first, then public DNS (skipping Clash fake-IP)
    if detected == "127.0.0.1":
        for target in ("192.168.0.1", "10.0.0.1", "8.8.8.8"):
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                sock.connect((target, 80))
                ip = sock.getsockname()[0]
                if _is_usable_lan_ipv4(ip):
                    detected = ip
                    break
            except OSError:
                pass
            finally:
                sock.close()

    # 3. Hostname resolution fallback
    if detected == "127.0.0.1":
        try:
            infos = socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET)
            for info in infos:
                ip = info[4][0]
                if _is_usable_lan_ipv4(ip):
                    detected = ip
                    break
        except OSError:
            pass

    with _LAN_IP_CACHE_LOCK:
        _LAN_IP_CACHE["key"] = cache_key
        _LAN_IP_CACHE["ts"] = time.monotonic()
        _LAN_IP_CACHE["ip"] = detected
    return detected


def get_hostname() -> str:
    name = socket.gethostname().strip() or "localhost"
    return name


def get_short_hostname() -> str:
    return get_hostname().split(".")[0] or "Mac"


def _is_tailscale_ipv4(ip: str) -> bool:
    """Return True for Tailscale CGNAT IPv4 addresses in 100.64.0.0/10."""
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
    return nums[0] == 100 and 64 <= nums[1] <= 127


def _find_tailscale_cli() -> str | None:
    found = shutil.which("tailscale")
    if found:
        return found
    for candidate in (
        "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
        "/opt/homebrew/bin/tailscale",
        "/usr/local/bin/tailscale",
    ):
        if Path(candidate).is_file() and os.access(candidate, os.X_OK):
            return candidate
    return None


def _detect_tailscale_serve_https(ts_bin: str, dns_name: str, port: int) -> str | None:
    """Return https://<dns_name> if tailscale serve/funnel proxies our backend port."""
    if not dns_name:
        return None
    try:
        proc = subprocess.run(
            [ts_bin, "serve", "status", "--json"],
            capture_output=True,
            text=True,
            timeout=1.0,
            check=False,
        )
        if proc.returncode != 0 or not (proc.stdout or "").strip():
            return None
        data = json.loads(proc.stdout)
    except Exception:
        return None
    if not isinstance(data, dict):
        return None
    web = data.get("Web")
    if not isinstance(web, dict):
        return None
    target_tokens = (f":{port}", f"127.0.0.1:{port}", f"localhost:{port}")
    for host_port_key, site_cfg in web.items():
        if not isinstance(host_port_key, str) or not isinstance(site_cfg, dict):
            continue
        host_part = host_port_key.split(":", 1)[0].rstrip(".").lower()
        if host_part != dns_name.lower():
            continue
        handlers = site_cfg.get("Handlers")
        if not isinstance(handlers, dict):
            continue
        for handler in handlers.values():
            if not isinstance(handler, dict):
                continue
            proxy = str(handler.get("Proxy") or "")
            if any(tok in proxy for tok in target_tokens):
                return f"https://{dns_name}"
    return None


def _detect_tailscale_utun_ipv4() -> str | None:
    """Inspect utun*/tailscale* network interfaces for 100.64.0.0/10 IPv4 as a CLI-free fallback."""
    if sys.platform == "darwin":
        cmd = ["ifconfig"]
    elif sys.platform.startswith("linux"):
        cmd = ["ip", "-4", "addr", "show"]
    else:
        return None
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=1.0, check=False)
        output = proc.stdout or ""
    except Exception:
        return None

    current_iface = ""
    for line in output.splitlines():
        if sys.platform == "darwin":
            if line and not line[0].isspace() and ":" in line:
                current_iface = line.split(":", 1)[0].strip().lower()
                continue
            if current_iface.startswith(("utun", "tailscale")):
                m = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)\b", line)
                if m and _is_tailscale_ipv4(m.group(1)):
                    return m.group(1)
        else:
            iface_match = re.match(r"^\d+:\s+([^:@\s]+)", line)
            if iface_match:
                current_iface = iface_match.group(1).strip().lower()
            if current_iface.startswith(("tailscale", "utun")):
                m = re.search(r"\binet\s+(\d+\.\d+\.\d+\.\d+)(?:/\d+)?\b", line)
                if m and _is_tailscale_ipv4(m.group(1)):
                    return m.group(1)
    return None


def detect_tailscale_info(port: int | None = None) -> dict[str, str | None]:
    """Detect active Tailscale IPv4, MagicDNS hostname, and optional HTTPS Serve URL (30s TTL cached)."""
    eff_port = port if (port and port > 0) else get_server_port()
    cache_key = (
        sys.platform,
        eff_port,
        id(subprocess.run),
        id(shutil.which),
        id(_find_tailscale_cli),
    )
    now = time.monotonic()
    with _TAILSCALE_CACHE_LOCK:
        if (
            _TAILSCALE_CACHE["key"] == cache_key
            and (now - float(_TAILSCALE_CACHE["ts"])) < _TAILSCALE_CACHE_TTL_SEC
        ):
            return dict(_TAILSCALE_CACHE["info"])

    ts_ip: str | None = None
    dns_name: str | None = None
    https_url: str | None = None
    explicitly_stopped = False

    ts_bin = _find_tailscale_cli()
    if ts_bin:
        try:
            proc = subprocess.run(
                [ts_bin, "status", "--json"],
                capture_output=True,
                text=True,
                timeout=1.2,
                check=False,
            )
            if proc.returncode == 0 and (proc.stdout or "").strip():
                data = json.loads(proc.stdout)
                if isinstance(data, dict):
                    backend_state = str(data.get("BackendState") or "")
                    if backend_state in ("Stopped", "NeedsLogin", "NoState"):
                        explicitly_stopped = True
                    elif backend_state in ("Running", ""):
                        self_node = data.get("Self")
                        if isinstance(self_node, dict):
                            for cand in self_node.get("TailscaleIPs") or []:
                                if isinstance(cand, str) and _is_tailscale_ipv4(cand):
                                    ts_ip = cand.strip()
                                    break
                            raw_dns = str(self_node.get("DNSName") or "").strip().rstrip(".")
                            if raw_dns and "." in raw_dns:
                                dns_name = raw_dns
                        if dns_name and ts_ip:
                            https_url = _detect_tailscale_serve_https(ts_bin, dns_name, eff_port)
        except Exception:
            pass

    if ts_ip is None and not explicitly_stopped:
        ts_ip = _detect_tailscale_utun_ipv4()

    info: dict[str, str | None] = {
        "tailscale_ip": ts_ip,
        "tailscale_dns_name": dns_name,
        "tailscale_https_url": https_url,
    }
    with _TAILSCALE_CACHE_LOCK:
        _TAILSCALE_CACHE["key"] = cache_key
        _TAILSCALE_CACHE["ts"] = time.monotonic()
        _TAILSCALE_CACHE["info"] = dict(info)
    return info


def detect_tailscale_ip() -> str | None:
    """Return active Tailscale 100.64.0.0/10 IPv4 address if connected, else None."""
    return detect_tailscale_info().get("tailscale_ip")


def build_pairing_url(*, lan_ip: str, port: int, token: str, hostname: str) -> str:
    return (
        f"echobean://pair?host={quote(lan_ip)}&port={port}"
        f"&token={quote(token)}&name={quote(hostname)}"
    )


def build_tailscale_pairing_url(
    *,
    tailscale_info: dict[str, str | None],
    port: int,
    token: str,
    hostname: str,
) -> str | None:
    https_url = (tailscale_info.get("tailscale_https_url") or "").strip()
    if https_url:
        return (
            f"echobean://pair?host={quote(https_url, safe='')}"
            f"&token={quote(token)}&name={quote(hostname)}"
        )
    dns_name = (tailscale_info.get("tailscale_dns_name") or "").strip()
    if dns_name:
        return build_pairing_url(lan_ip=dns_name, port=port, token=token, hostname=hostname)
    ts_ip = (tailscale_info.get("tailscale_ip") or "").strip()
    if ts_ip:
        return build_pairing_url(lan_ip=ts_ip, port=port, token=token, hostname=hostname)
    return None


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


def _submit_task(task_id: str, fn: Any, *args: Any, **kwargs: Any) -> Any:
    """Submit a task to the worker executor while marking it active in _SUBMITTED_TASK_IDS."""
    with _TASK_RUN_LOCKS_GUARD:
        _SUBMITTED_TASK_IDS.add(task_id)

    def _runner() -> Any:
        try:
            return fn(*args, **kwargs)
        finally:
            with _TASK_RUN_LOCKS_GUARD:
                _SUBMITTED_TASK_IDS.discard(task_id)

    try:
        return _get_executor().submit(_runner)
    except Exception:
        with _TASK_RUN_LOCKS_GUARD:
            _SUBMITTED_TASK_IDS.discard(task_id)
        raise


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


async def require_webview_callback_guard(request: Request) -> None:
    """Limit WebView callback body size and block remote callers when no token is configured."""
    content_length = (request.headers.get("content-length") or "").strip()
    if content_length.isdigit() and int(content_length) > _WEBVIEW_CALLBACK_MAX_BODY_BYTES:
        raise HTTPException(status_code=413, detail="Request body too large")
    body = await request.body()
    if len(body) > _WEBVIEW_CALLBACK_MAX_BODY_BYTES:
        raise HTTPException(status_code=413, detail="Request body too large")
    cfg = load_config()
    if not (cfg.pairing_token or "").strip():
        host = ((request.client.host if request.client else "") or "").strip().lower()
        if host not in _WEBVIEW_LOCAL_HOSTS:
            raise HTTPException(
                status_code=403,
                detail="WebView callbacks require a local connection when pairing token is unset",
            )


def _refresh_daily_obsidian(date_str: str) -> None:
    clean_date = storage.parse_date_str(date_str or None)
    with _get_daily_export_lock(clean_date):
        cfg = load_config()
        tasks = storage.list_tasks(date_str=clean_date, limit=5000)
        stats = storage.get_daily_stats(clean_date, tasks=tasks)
        summary_rec = storage.get_daily_summary(clean_date)
        summary_md = summary_rec["summary_markdown"] if summary_rec else ""
        exporter.export_daily_obsidian(clean_date, tasks, stats, summary_md, cfg=cfg)


def _emit_task_stage(
    task_id: str,
    kind: str,
    stage: str,
    stage_label: str,
    progress_pct: int,
    *,
    extra: dict[str, Any] | None = None,
) -> None:
    meta_patch: dict[str, Any] = {
        "stage": stage,
        "stage_label": stage_label,
        "progress_pct": max(0, min(100, int(progress_pct))),
    }
    if extra:
        if extra.get("cover_url"):
            meta_patch["cover_url"] = str(extra["cover_url"])
    update_fields: dict[str, Any] = {"metadata": meta_patch}
    if extra and extra.get("title"):
        update_fields["title"] = str(extra["title"])
    updated = storage.update_task(task_id, **update_fields)
    if updated is None:
        return
    event_bus.publish(
        "task.stage",
        {
            "task_id": task_id,
            "kind": kind,
            "status": "done" if stage == "done" else ("error" if stage == "error" else "processing"),
            "stage": stage,
            "stage_label": stage_label,
            "progress_pct": meta_patch["progress_pct"],
            **(extra or {}),
        },
    )


def _process_audio_task(
    task_id: str,
    *,
    engine_override: str | None = None,
    force_transcribe: bool | None = None,
    allow_rerun: bool = False,
) -> dict[str, Any] | None:
    try:
        with _get_task_run_lock(task_id):
            task = storage.get_task(task_id)
            if task is None:
                return None
            if not allow_rerun and task.get("status") == "done":
                return task
            started = storage.update_task(
                task_id,
                status="processing",
                error=None,
                metadata={"stage": "transcribing", "stage_label": "正在本地语音转写…", "progress_pct": 40},
            )
            if started is None:
                return None
            event_bus.publish(
                "task.stage",
                {
                    "task_id": task_id,
                    "kind": "audio",
                    "status": "processing",
                    "stage": "transcribing",
                    "stage_label": "正在本地语音转写…",
                    "progress_pct": 40,
                },
            )
            try:
                cfg = load_config()
                meta = task.get("metadata") or {}
                eff_force = bool(meta.get("force_transcribe", False)) if force_transcribe is None else bool(force_transcribe)
                prebuilt_text = str(meta.get("prebuilt_transcript") or "").strip()
                if prebuilt_text and not eff_force:
                    prebuilt_engine = str(meta.get("prebuilt_asr_engine") or "prebuilt").strip() or "prebuilt"
                    res = {
                        "text": prebuilt_text,
                        "engine": prebuilt_engine,
                        "model": prebuilt_engine,
                        "duration_sec": float(task.get("duration_sec") or 0.0),
                        "skipped_reason": None,
                    }
                else:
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
                transcript_text = (res.get("text") or "").strip()
                if transcript_text and not summarizer._is_trivial_noise_transcript(transcript_text):
                    if getattr(cfg, "auto_polish_after_transcribe", False):
                        _emit_task_stage(task_id, "audio", "polishing", "正在用 AI 完善转写文本…", 78)
                        try:
                            pol_res = session_service.polish_transcript_text(transcript_text, cfg=cfg)
                            if pol_res.get("polished"):
                                meta_patch["polished_transcript"] = pol_res["polished"]
                                meta_patch["polish_model"] = pol_res.get("model") or ""
                                meta_patch["polished_at"] = storage.now_iso()
                                meta_patch["polish_diff_terms"] = pol_res.get("learned_terms") or pol_res.get("applied_terms") or []
                            if pol_res.get("learned_terms"):
                                session_service._save_learned_term_suggestions(pol_res["learned_terms"])
                        except Exception:
                            pass
                    _emit_task_stage(task_id, "audio", "generating_insights", "正在提炼语音要点…", 85)
                    try:
                        draft_task = {**task, "transcript": transcript_text, "metadata": {**meta, **meta_patch}}
                        meta_patch["insights"] = memory_ai.generate_segment_insights(draft_task, cfg)
                    except Exception:
                        pass

                if storage.get_task(task_id) is None:
                    # Task was deleted while transcription/polishing was in flight; exit cleanly.
                    return None
                _emit_task_stage(task_id, "audio", "exporting", "正在同步写入 Obsidian…", 95)
                if storage.get_task(task_id) is None:
                    # Task was deleted right before finalizing; exit cleanly without ghost events.
                    return None
                meta_patch.update({"stage": "done", "stage_label": "已完成", "progress_pct": 100})
                updated = storage.update_task(
                    task_id,
                    status="done",
                    transcript=res["text"],
                    duration_sec=res["duration_sec"],
                    metadata=meta_patch,
                    error=None,
                )
                if updated is None or storage.get_task(task_id) is None:
                    # Task was deleted while transcription was in flight; exit cleanly without ghost events.
                    return None
                _refresh_daily_obsidian(updated["date_str"])
                if storage.get_task(task_id) is None:
                    # Task was deleted while Obsidian export was in flight; re-sync daily note and suppress ghost task.done.
                    _refresh_daily_obsidian(updated["date_str"])
                    return None
                event_bus.publish(
                    "task.done",
                    {
                        "task_id": task_id,
                        "kind": "audio",
                        "status": "done",
                        "stage": "done",
                        "progress_pct": 100,
                        "title": str(updated.get("title") or ""),
                        "task": storage.task_to_api_dict(updated),
                    },
                )
                if updated["status"] == "done" and (updated.get("transcript") or "").strip():
                    _schedule_auto_summarize(updated["date_str"])
                return updated
            except Exception as exc:
                err_msg = _sanitize_error_message(exc)
                if storage.get_task(task_id) is None:
                    return None
                failed = storage.update_task(
                    task_id,
                    status="error",
                    error=err_msg,
                    metadata={"stage": "error", "stage_label": "处理失败", "progress_pct": 0},
                )
                if failed is None:
                    return None
                event_bus.publish(
                    "task.error",
                    {
                        "task_id": task_id,
                        "kind": "audio",
                        "status": "error",
                        "error": err_msg,
                        "task": storage.task_to_api_dict(failed),
                    },
                )
                return failed
    finally:
        with _TASK_RUN_LOCKS_GUARD:
            _SUBMITTED_TASK_IDS.discard(task_id)


def _process_clip_task(
    task_id: str,
    *,
    allow_rerun: bool = False,
) -> dict[str, Any] | None:
    try:
        with _get_task_run_lock(task_id):
            task = storage.get_task(task_id)
            if task is None:
                return None
            if not allow_rerun and task.get("status") == "done":
                return task
            started = storage.update_task(
                task_id,
                status="processing",
                error=None,
                metadata={
                    "stage": "resolving_url",
                    "stage_label": "正在解析链接…",
                    "progress_pct": 10,
                    "clip_error_code": "",
                    "webview_request_id": "",
                    "webview_url": "",
                },
            )
            if started is None:
                return None
            event_bus.publish(
                "task.stage",
                {
                    "task_id": task_id,
                    "kind": "clip",
                    "status": "processing",
                    "stage": "resolving_url",
                    "stage_label": "正在解析链接…",
                    "progress_pct": 10,
                },
            )
            try:
                cfg = load_config()
                meta = task.get("metadata") or {}

                def _progress_cb(
                    stage: str,
                    stage_label: str,
                    progress_pct: int,
                    extra: dict[str, Any] | None = None,
                ) -> None:
                    _emit_task_stage(task_id, "clip", stage, stage_label, progress_pct, extra=extra)

                res = video_clip.clip_url(
                    task.get("source_url") or meta.get("raw_share_text") or "",
                    source_app=task.get("source_app") or "",
                    note=task.get("highlight_note") or "",
                    cfg=cfg,
                    caption_title=str(meta.get("caption_title") or ""),
                    caption_author=str(meta.get("caption_author") or ""),
                    progress_cb=_progress_cb,
                    task_id=task_id,
                )
                clip_meta: dict[str, Any] = {
                    "track": res.get("track"),
                    "text_quality": str(res.get("text_quality") or ""),
                    "asr_engine": res.get("asr_engine"),
                    "asr_model": res.get("asr_model"),
                    "cover_url": str(res.get("cover_url") or ""),
                    "publish_date": str(res.get("publish_date") or ""),
                    "description": str(res.get("description") or ""),
                    "tags": res.get("tags") if isinstance(res.get("tags"), list) else [],
                    "clip_error_code": "",
                    "webview_request_id": "",
                    "webview_url": "",
                }
                if (res.get("transcript") or "").strip():
                    _emit_task_stage(task_id, "clip", "generating_insights", "正在提炼核心要点与闪卡…", 88)
                    try:
                        draft_task = {
                            **task,
                            "title": res["title"],
                            "author": res["author"],
                            "platform": res["platform"],
                            "source_url": res["source_url"],
                            "transcript": res["transcript"],
                            "highlight_note": str(
                                res.get("note") if res.get("note") is not None else (task.get("highlight_note") or "")
                            ),
                            "metadata": {**meta, **clip_meta},
                        }
                        clip_meta["insights"] = memory_ai.generate_segment_insights(draft_task, cfg)
                    except Exception:
                        pass

                _emit_task_stage(task_id, "clip", "exporting", "正在写入 Obsidian 剪藏笔记…", 95)
                clip_meta.update({"stage": "done", "stage_label": "已完成", "progress_pct": 100})
                updated = storage.update_task(
                    task_id,
                    status="done",
                    title=res["title"],
                    author=res["author"],
                    platform=res["platform"],
                    source_url=res["source_url"],
                    transcript=res["transcript"],
                    duration_sec=float(res.get("duration_sec") or 0.0),
                    highlight_note=str(
                        res.get("note") if res.get("note") is not None else (task.get("highlight_note") or "")
                    ),
                    metadata=clip_meta,
                    error=None,
                )
                if updated is None:
                    # Task was deleted while extraction was in flight; skip orphan Obsidian export & ghost events.
                    return None
                exported_clip_paths = exporter.export_clip_note(updated, cfg=cfg)
                if storage.get_task(task_id) is None:
                    # Task was deleted while Obsidian clip export was in flight; clean up newly written file.
                    cleanup_candidate = {
                        **updated,
                        "metadata": {**(updated.get("metadata") or {}), "exported_clip_paths": exported_clip_paths},
                    }
                    _cleanup_exported_clip_files(cleanup_candidate, cfg)
                    _refresh_daily_obsidian(updated["date_str"])
                    return None
                if exported_clip_paths:
                    updated = storage.update_task_metadata(
                        task_id,
                        {"exported_clip_paths": exported_clip_paths},
                    ) or updated
                _refresh_daily_obsidian(updated["date_str"])
                event_bus.publish(
                    "task.done",
                    {
                        "task_id": task_id,
                        "kind": "clip",
                        "status": "done",
                        "stage": "done",
                        "progress_pct": 100,
                        "title": str(updated.get("title") or ""),
                        "cover_url": str((updated.get("metadata") or {}).get("cover_url") or ""),
                        "task": storage.task_to_api_dict(updated),
                    },
                )
                if updated["status"] == "done":
                    _schedule_auto_summarize(updated["date_str"])
                return updated
            except StructuredClipError as exc:
                current_task = storage.get_task(task_id)
                task_url = (
                    (current_task or {}).get("source_url")
                    or task.get("source_url")
                    or ""
                )
                _get_backend_logger().exception(
                    "clip_extraction_failed task_id=%s code=%s detail=%s url=%s",
                    task_id,
                    exc.code,
                    exc.detail or "-",
                    _redact_url_for_log(str(task_url)),
                )
                if storage.get_task(task_id) is None:
                    return None
                err_msg = _sanitize_error_message(exc.message or clip_error_message(exc.code))
                failed = storage.update_task(
                    task_id,
                    status="error",
                    error=err_msg,
                    metadata={
                        "stage": "error",
                        "stage_label": "提取失败",
                        "progress_pct": 0,
                        "clip_error_code": exc.code,
                    },
                )
                if failed is None:
                    return None
                event_bus.publish(
                    "task.error",
                    {
                        "task_id": task_id,
                        "kind": "clip",
                        "status": "error",
                        "error": err_msg,
                        "clip_error_code": exc.code,
                        "task": storage.task_to_api_dict(failed),
                    },
                )
                return failed
            except Exception as exc:
                current_task = storage.get_task(task_id)
                task_url = (
                    (current_task or {}).get("source_url")
                    or task.get("source_url")
                    or ""
                )
                _get_backend_logger().exception(
                    "clip_extraction_error task_id=%s url=%s",
                    task_id,
                    _redact_url_for_log(str(task_url)),
                )
                if storage.get_task(task_id) is None:
                    return None
                err_msg = _sanitize_error_message(exc)
                failed = storage.update_task(
                    task_id,
                    status="error",
                    error=err_msg,
                    metadata={
                        "stage": "error",
                        "stage_label": "提取失败",
                        "progress_pct": 0,
                        "clip_error_code": ClipErrorCode.EXTRACT_FAILED.value,
                    },
                )
                if failed is None:
                    return None
                event_bus.publish(
                    "task.error",
                    {
                        "task_id": task_id,
                        "kind": "clip",
                        "status": "error",
                        "error": err_msg,
                        "clip_error_code": ClipErrorCode.EXTRACT_FAILED.value,
                        "task": storage.task_to_api_dict(failed),
                    },
                )
                return failed
    finally:
        with _TASK_RUN_LOCKS_GUARD:
            _SUBMITTED_TASK_IDS.discard(task_id)


_UNIX_HOST_PATH_ROOTS = (
    "Users|home|private|var|tmp|opt|etc|Library|Applications|System|Volumes|root|srv|usr|mnt|media|proc"
)
_QUOTED_UNIX_PATH_RE = re.compile(
    rf"(?P<q>['\"])(?P<path>/(?:{_UNIX_HOST_PATH_ROOTS})/[^'\"\r\n]+)(?P=q)"
)
_QUOTED_WIN_PATH_RE = re.compile(
    r"(?P<q>['\"])(?P<path>[A-Za-z]:[\\/][^'\"\r\n]+)(?P=q)"
)
_UNQUOTED_UNIX_PATH_RE = re.compile(
    rf"(?<![A-Za-z0-9_.:/-])(?P<path>/(?:{_UNIX_HOST_PATH_ROOTS})/[^\s'\"`,;)\]}}]+)"
)
_UNQUOTED_WIN_PATH_RE = re.compile(
    r"(?<![A-Za-z0-9_.:/\\-])(?P<path>[A-Za-z]:[\\/][^\s'\"`,;)\]}]+)"
)


def _format_redacted_local_path(raw_path: str) -> str:
    cleaned = raw_path.rstrip("/\\")
    if not cleaned:
        return "<local-path>"
    parts = [p for p in re.split(r"[/\\]+", cleaned) if p]
    if not parts:
        return "<local-path>"
    if len(parts) <= 2 and parts[0].lower() in ("users", "home"):
        return "<local-path>"
    if (
        len(parts) <= 3
        and re.match(r"^[A-Za-z]:$", parts[0])
        and len(parts) >= 2
        and parts[1].lower() == "users"
    ):
        return "<local-path>"
    basename = parts[-1]
    if not basename or re.match(r"^[A-Za-z]:$", basename):
        return "<local-path>"
    return f"<local-path>/{basename}"


def _redact_local_paths(text: str) -> str:
    def _sub_quoted(match: re.Match[str]) -> str:
        q = match.group("q")
        return f"{q}{_format_redacted_local_path(match.group('path'))}{q}"

    def _sub_unquoted(match: re.Match[str]) -> str:
        raw_path = match.group("path")
        trailing = ""
        while raw_path and raw_path[-1] in ":;,!?.":
            trailing = raw_path[-1] + trailing
            raw_path = raw_path[:-1]
        return f"{_format_redacted_local_path(raw_path)}{trailing}"

    out = _QUOTED_UNIX_PATH_RE.sub(_sub_quoted, text)
    out = _QUOTED_WIN_PATH_RE.sub(_sub_quoted, out)
    out = _UNQUOTED_UNIX_PATH_RE.sub(_sub_unquoted, out)
    out = _UNQUOTED_WIN_PATH_RE.sub(_sub_unquoted, out)
    return out


def _sanitize_error_message(err: Any, max_len: int = 240) -> str:
    """Return a concise user-facing error message without raw internal stack traces or local host paths."""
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
    msg = _redact_local_paths(msg)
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
    raw_share_text: str = ""


class ClipPreviewRequest(BaseModel):
    text: str = ""
    url: str = ""
    source_app: str = ""


class WebViewAckRequest(BaseModel):
    request_id: str
    phase: str = "running"


class WebViewResultRequest(BaseModel):
    request_id: str
    status: str = "failed"
    router_data: Any = None
    html: str | None = None
    media_urls: list[str] = Field(default_factory=list)
    page_title: str | None = None
    page_text: str | None = None
    error_code: str | None = None


class RepairRequest(BaseModel):
    action: str = "all"


class SegmentInsightsRequest(BaseModel):
    force: bool = False


class SegmentChatRequest(BaseModel):
    question: str = ""
    history: list[dict[str, str]] = Field(default_factory=list)
    include_related: bool = True


class SegmentHighlightRequest(BaseModel):
    highlighted: bool = True
    note: str | None = None


class DailyTodoPatchRequest(BaseModel):
    todo_key: str | None = None
    completed: bool | None = None
    states: dict[str, bool] | None = None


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
    date: str | None = ""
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
    recognition_language: str | None = None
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
    plaud_user_id: str | None = None
    plaud_mcp_url: str | None = None
    plaud_auto_sync_enabled: bool | None = None
    plaud_prefer_local_asr: bool | None = None
    voice_memos_enabled: bool | None = None
    voice_memos_dir: str | None = None
    voice_memos_since_ts: float | None = None
    voice_memos_prefer_apple_transcript: bool | None = None
    voice_memos_poll_sec: int | None = None
    feishu_enabled: bool | None = None
    feishu_webhook_url: str | None = None
    feishu_webhook_secret: str | None = None
    feishu_auto_push_daily: bool | None = None
    feishu_app_id: str | None = None
    feishu_app_secret: str | None = None
    feishu_domain: str | None = None
    feishu_bitable_app_token: str | None = None
    feishu_bitable_table_id: str | None = None
    feishu_doc_folder_token: str | None = None
    feishu_use_lark_cli: bool | None = None
    generic_webhook_url: str | None = None
    auto_summarize_enabled: bool | None = None
    auto_summarize_debounce_sec: int | None = None
    auto_polish_after_transcribe: bool | None = None
    session_gap_minutes: int | None = None
    glossary_enabled: bool | None = None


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
    user_id: str | None = None


class PlaudOAuthStartRequest(BaseModel):
    open_browser: bool = True


class PlaudSyncRequest(BaseModel):
    file_ids: list[str] = Field(default_factory=list)
    limit: int = Field(default=10, ge=1, le=50)
    sync: bool = False


class VoiceMemosSyncRequest(BaseModel):
    unique_ids: list[str] = Field(default_factory=list)
    limit: int = Field(default=10, ge=1, le=50)
    since_epoch: float = 0.0
    sync: bool = False


class FeishuWebhookTestRequest(BaseModel):
    webhook_url: str | None = None
    secret: str | None = None


class FeishuPushDailyRequest(BaseModel):
    date: str | None = None
    webhook_url: str | None = None
    secret: str | None = None
    include_generic: bool = True


class FeishuSyncMinuteRequest(BaseModel):
    url_or_token: str


class FeishuExportRequest(BaseModel):
    date: str | None = None


class WatchFolderScanRequest(BaseModel):
    sync: bool = False


class WatchFolderConfigRequest(BaseModel):
    enabled: bool | None = None
    folders: list[str] | None = None
    poll_sec: int | None = None


class ModelDownloadRequest(BaseModel):
    force: bool = False
    sync: bool = False


class EnvironmentDeployRequest(BaseModel):
    target: str
    method: str = "auto"
    force: bool = False
    sync: bool = False


class EnvironmentProviderDeployRequest(BaseModel):
    method: str = "auto"
    force: bool = False
    sync: bool = False


class EnvironmentDeployMissingRequest(BaseModel):
    include_optional: bool = False
    targets: list[str] | None = None
    force: bool = False
    sync: bool = False


class SimulateDeviceRequest(BaseModel):
    device_id: str = "sim-passport-01"
    device_name: str = "模拟随身录音器 (测试)"
    vendor: str = "folotoy"
    text: str = "Echooooo 硬件链路自检：已通过局域网自动发现回传测试录音，准备自动同步到 Obsidian。"
    trigger_summary: bool = False


class AskMemoriesRequest(BaseModel):
    question: str = ""
    days: int = 90
    limit: int = 8
    include_obsidian: bool = True
    history: list[dict[str, str]] = Field(default_factory=list)
    task_id: str | None = None
    session_id: str | None = None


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


def _on_voice_memos_ingested(count: int) -> None:
    if count > 0:
        event_bus.publish("voice_memos.synced", {"count": count})


def get_voice_memos_service() -> voice_memos.VoiceMemosSyncService:
    global _VOICE_MEMOS_SERVICE
    with _VOICE_MEMOS_LOCK:
        if _VOICE_MEMOS_SERVICE is None:
            cfg = load_config()
            _VOICE_MEMOS_SERVICE = voice_memos.VoiceMemosSyncService(
                enabled=cfg.voice_memos_enabled,
                poll_sec=cfg.voice_memos_poll_sec,
                since_epoch=cfg.voice_memos_since_ts,
                ingest_callback=_ingest_audio_bytes,
                on_ingested_callback=_on_voice_memos_ingested,
            )
        return _VOICE_MEMOS_SERVICE


def _init_voice_memos_service(cfg: EchoBeanConfig) -> voice_memos.VoiceMemosSyncService:
    global _VOICE_MEMOS_SERVICE
    with _VOICE_MEMOS_LOCK:
        if _VOICE_MEMOS_SERVICE is not None:
            _VOICE_MEMOS_SERVICE.stop()
        svc = voice_memos.VoiceMemosSyncService(
            enabled=cfg.voice_memos_enabled,
            poll_sec=cfg.voice_memos_poll_sec,
            since_epoch=cfg.voice_memos_since_ts,
            ingest_callback=_ingest_audio_bytes,
            on_ingested_callback=_on_voice_memos_ingested,
        )
        _VOICE_MEMOS_SERVICE = svc
        if cfg.voice_memos_enabled:
            svc.start()
        return svc


def _stop_voice_memos_service() -> None:
    global _VOICE_MEMOS_SERVICE
    with _VOICE_MEMOS_LOCK:
        if _VOICE_MEMOS_SERVICE is not None:
            _VOICE_MEMOS_SERVICE.stop()
            _VOICE_MEMOS_SERVICE = None


def _reload_voice_memos_service(cfg: EchoBeanConfig) -> voice_memos.VoiceMemosSyncService:
    svc = get_voice_memos_service()
    svc.reload(
        enabled=cfg.voice_memos_enabled,
        poll_sec=cfg.voice_memos_poll_sec,
        since_epoch=cfg.voice_memos_since_ts,
    )
    return svc


def _requeue_recovered_task(task: dict[str, Any]) -> None:
    kind = str(task.get("kind") or "")
    task_id = str(task.get("id") or "")
    if not task_id:
        return
    if kind == "audio":
        _submit_task(task_id, _process_audio_task, task_id)
    elif kind == "clip":
        _submit_task(task_id, _process_clip_task, task_id)


def install_uvicorn_shutdown_hook() -> None:
    """Close active SSE streams immediately when Uvicorn starts exiting, before waiting for HTTP drain."""
    try:
        import uvicorn
    except Exception:
        return
    server_cls = getattr(uvicorn, "Server", None)
    if server_cls is None:
        return

    orig_handle_exit = getattr(server_cls, "handle_exit", None)
    if orig_handle_exit is not None and not getattr(orig_handle_exit, "_echobean_sse_hooked", False):
        def _cooperative_handle_exit(self: Any, *args: Any, **kwargs: Any) -> Any:
            try:
                event_bus.event_bus.shutdown()
            except Exception:
                pass
            return orig_handle_exit(self, *args, **kwargs)

        _cooperative_handle_exit._echobean_sse_hooked = True  # type: ignore[attr-defined]
        server_cls.handle_exit = _cooperative_handle_exit  # type: ignore[method-assign]

    orig_shutdown = getattr(server_cls, "shutdown", None)
    if orig_shutdown is not None and not getattr(orig_shutdown, "_echobean_sse_hooked", False):
        async def _cooperative_shutdown(self: Any, *args: Any, **kwargs: Any) -> Any:
            try:
                event_bus.event_bus.shutdown()
            except Exception:
                pass
            return await orig_shutdown(self, *args, **kwargs)

        _cooperative_shutdown._echobean_sse_hooked = True  # type: ignore[attr-defined]
        server_cls.shutdown = _cooperative_shutdown  # type: ignore[method-assign]


@asynccontextmanager
async def lifespan(_app: FastAPI):
    ensure_writable_tempdir()
    cfg = load_config()
    storage.init_db()
    event_bus.event_bus.startup()
    install_uvicorn_shutdown_hook()
    _reset_auto_summarize_state()
    _get_executor()
    requeue_clips = os.environ.get("ECHOBEAN_REQUEUE_CLIPS_ON_STARTUP", "") == "1"
    diagnostics.recover_stuck_tasks(
        requeue_fn=_requeue_recovered_task,
        requeue_clips=requeue_clips,
    )
    start_bonjour(get_server_port(), cfg=cfg)
    _init_watch_folder_service(cfg)
    _init_voice_memos_service(cfg)
    try:
        yield
    finally:
        for teardown_step in (
            stop_bonjour,
            _stop_watch_folder_service,
            _stop_voice_memos_service,
            _stop_auto_summarize_timers,
            webview_bridge.shutdown,
            _shutdown_executor,
            event_bus.event_bus.shutdown,
        ):
            try:
                teardown_step()
            except Exception:
                pass


app = FastAPI(title="EchoBean Backend", version=__version__, lifespan=lifespan)


@app.middleware("http")
async def _limit_webview_callback_body(request: Request, call_next):
    # 在 JSON 解析前拦截超大回调请求体，避免 8MB 以上负载进入业务解析。
    if _WEBVIEW_CALLBACK_PATH_RE.match(request.url.path):
        content_length = (request.headers.get("content-length") or "").strip()
        if content_length.isdigit() and int(content_length) > _WEBVIEW_CALLBACK_MAX_BODY_BYTES:
            return JSONResponse(status_code=413, content={"detail": "Request body too large"})
    return await call_next(request)


@app.exception_handler(Exception)
async def _global_exception_handler(_request: Request, exc: Exception) -> JSONResponse:
    return JSONResponse(
        status_code=500,
        content={
            "ok": False,
            "error": _sanitize_error_message(exc),
            "code": "ERR_INTERNAL",
        },
    )


@app.options("/api/health")
def api_health_options() -> Response:
    return Response(
        status_code=204,
        headers={
            "Access-Control-Allow-Origin": "*",
            "Access-Control-Allow-Methods": "GET, OPTIONS",
            "Access-Control-Allow-Headers": "Content-Type, X-EchoBean-Token, X-Device-Token, Authorization",
            "Access-Control-Allow-Private-Network": "true",
        },
    )


_DEFAULT_HTTPX_GET = httpx.get


def _is_cross_origin_browser_request(request: Request) -> bool:
    origin = (request.headers.get("origin") or "").strip()
    if not origin or origin.lower() == "null":
        return False
    host = (urlparse(origin).hostname or "").lower()
    return host not in ("127.0.0.1", "localhost", "::1")


@app.get("/api/health")
def api_health(request: Request, response: Response) -> dict[str, Any]:
    response.headers["Access-Control-Allow-Origin"] = "*"
    response.headers["Access-Control-Allow-Private-Network"] = "true"
    cfg = load_config()
    port = get_server_port()
    lan_ip = detect_lan_ip()
    ts_info = detect_tailscale_info(port=port)
    hostname = get_hostname()
    asr_status = asr.get_asr_status(cfg)
    yt_mode = video_clip.get_yt_dlp_mode()
    local_llms = diagnostics.detect_local_llm_candidates()

    expected_token = (cfg.pairing_token or "").strip()
    provided_token = _extract_request_token(request)
    token_required = bool(expected_token)
    auth_ok = (not expected_token) or hmac.compare_digest(provided_token, expected_token)
    redact_local_paths = (not auth_ok) or _is_cross_origin_browser_request(request)

    # Only expose raw pairing_token in pairing_url when no token is set or caller is authenticated
    visible_token = expected_token if auth_ok else "***"
    pairing_url = build_pairing_url(
        lan_ip=lan_ip,
        port=port,
        token=visible_token,
        hostname=hostname,
    )
    tailscale_pairing_url = build_tailscale_pairing_url(
        tailscale_info=ts_info,
        port=port,
        token=visible_token,
        hostname=hostname,
    )
    return {
        "ok": True,
        "service": "echobean-backend",
        "version": __version__,
        "token_required": token_required,
        "auth_ok": auth_ok,
        "port": port,
        "lan_ip": lan_ip,
        "tailscale_ip": ts_info.get("tailscale_ip"),
        "tailscale_dns_name": ts_info.get("tailscale_dns_name"),
        "tailscale_https_url": ts_info.get("tailscale_https_url"),
        "hostname": hostname,
        "pairing_url": pairing_url,
        "tailscale_pairing_url": tailscale_pairing_url,
        "asr_mode": asr_status.get("asr_mode", cfg.asr_mode),
        "asr_engine": asr_status["asr_engine"],
        "asr_ready": asr_status["asr_ready"],
        "asr_model": asr_status["asr_model"],
        "asr_cloud_preset": asr_status.get("asr_cloud_preset", cfg.asr_cloud_preset),
        "yt_dlp_ready": yt_mode in ("cli", "python"),
        "yt_dlp_mode": yt_mode,
        "ffmpeg_ready": asr_status["ffmpeg_ready"],
        "runtime_mode": models_manager.get_runtime_mode(),
        "stuck_tasks_count": diagnostics.count_stuck_tasks(active_task_ids=_get_active_running_task_ids()),
        "local_llm_detected": len(local_llms) > 0,
        "local_llm_provider": (local_llms[0].get("provider") if local_llms else None),
        "obsidian_dir": "" if redact_local_paths else cfg.obsidian_vault_dir,
        "notebooklm_dir": "" if redact_local_paths else cfg.notebooklm_dir,
        "cloud_dirs_detected": [] if redact_local_paths else detect_cloud_dirs(),
        "sync_dirs": [] if redact_local_paths else cfg.sync_dirs,
        "bonjour_service": "_echobean._tcp.local.",
        "mdns_hostname": f"{get_short_hostname()}.local",
        "auto_summarize_enabled": cfg.auto_summarize_enabled,
        "auto_summarize_debounce_sec": cfg.auto_summarize_debounce_sec,
        "auto_summarize_status": _get_auto_summarize_status(),
    }


@app.get("/api/events", dependencies=[Depends(require_token)])
async def api_events(
    request: Request,
    heartbeat_sec: float = Query(15.0, ge=0.05, le=60.0),
    max_events: int | None = Query(default=None, ge=1, le=1000),
) -> StreamingResponse:
    """Real-time Server-Sent Events stream for task stages, summaries, and device heartbeats."""
    last_event_id = (request.headers.get("Last-Event-ID") or "").strip() or None
    return StreamingResponse(
        event_bus.subscribe(
            heartbeat_sec=heartbeat_sec,
            max_events=max_events,
            last_event_id=last_event_id,
        ),
        media_type="text/event-stream",
        headers={
            "Cache-Control": "no-cache",
            "Connection": "keep-alive",
            "X-Accel-Buffering": "no",
        },
    )


@app.get("/api/diagnostics", dependencies=[Depends(require_token)])
def api_diagnostics() -> dict[str, Any]:
    cfg = load_config()
    return diagnostics.collect_diagnostics(
        cfg=cfg,
        db_path=storage.get_db_path(),
        active_task_ids=_get_active_running_task_ids(),
    )


@app.post("/api/diagnostics/repair", dependencies=[Depends(require_token)])
def api_diagnostics_repair(
    body: RepairRequest | None = Body(default=None),
) -> dict[str, Any]:
    req = body or RepairRequest()
    cfg = load_config()
    return diagnostics.run_repair(
        req.action,
        cfg=cfg,
        db_path=storage.get_db_path(),
        active_task_ids=_get_active_running_task_ids(),
    )


_SUPPORTED_CODECS = ("m4a", "wav", "opus", "pcm16", "adpcm", "aac", "mp3", "ogg", "flac", "caf", "aiff", "qta")
_MAX_UPLOAD_BYTES = 100 * 1024 * 1024
_MAX_WEBHOOK_AUDIO_BYTES = 150 * 1024 * 1024
_MAX_WS_BUFFER_BYTES = 8 * 1024 * 1024


async def _read_upload_bounded(
    file: UploadFile,
    request: Request | None = None,
    *,
    max_bytes: int | None = None,
) -> bytes:
    """Read an uploaded file with a hard upper size limit to protect memory."""
    limit = _MAX_UPLOAD_BYTES if max_bytes is None else max_bytes
    if request is not None:
        clen = (request.headers.get("content-length") or "").strip()
        if clen.isdigit() and int(clen) > limit + 1024 * 1024:
            await file.close()
            raise HTTPException(
                status_code=413,
                detail=f"Uploaded file exceeds maximum allowed size ({max(1, limit // (1024 * 1024))} MB)",
            )
    buf = bytearray()
    try:
        while True:
            chunk = await file.read(1024 * 1024)
            if not chunk:
                break
            buf.extend(chunk)
            if len(buf) > limit:
                raise HTTPException(
                    status_code=413,
                    detail=f"Uploaded file exceeds maximum allowed size ({max(1, limit // (1024 * 1024))} MB)",
                )
    finally:
        await file.close()
    return bytes(buf)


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
    title_override: str = "",
    prebuilt_transcript: str = "",
    prebuilt_asr_engine: str = "",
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
    chunk_digest = hashlib.sha256(clean_chunk_id.encode("utf-8")).hexdigest()[:8]
    stem = f"{_safe_filename_stem(clean_chunk_id)}_{chunk_digest}"

    if clean_codec in ("pcm16", "opus", "adpcm"):
        dest_path = audio_dir / f"{stem}.wav"
        if not dest_path.exists():
            with temporary_directory(prefix="echobean_ingest_") as tmpdir:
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
                    shutil.copyfile(tmp_out, tmp_dest)
                    tmp_dest.replace(dest_path)
                finally:
                    tmp_dest.unlink(missing_ok=True)
    else:
        orig_suffix = Path(filename or f"audio.{clean_codec}").suffix.lower() or f".{clean_codec}"
        if orig_suffix not in (".m4a", ".wav", ".aac", ".mp3", ".ogg", ".flac", ".caf", ".aiff", ".qta"):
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
    clean_prebuilt = (prebuilt_transcript or "").strip()
    if clean_prebuilt:
        meta_extra["prebuilt_transcript"] = clean_prebuilt
        meta_extra["prebuilt_asr_engine"] = (prebuilt_asr_engine or "").strip() or "prebuilt"
    task, duplicate = storage.create_audio_task(
        chunk_id=clean_chunk_id,
        recorded_at=recorded_at or None,
        audio_path=str(dest_path),
        duration_sec=duration_sec,
        saved_silence_sec=saved_silence_sec,
        is_highlight=is_highlight,
        highlight_note=highlight_note,
        device_name=effective_device_name,
        title_override=title_override,
        metadata_extra=meta_extra,
    )
    audio_saved = bool(dest_path.is_file() and dest_path.stat().st_size > 0)

    clean_dev_id = device_id.strip()
    if record_device and clean_dev_id:
        eff_vendor = vendor if vendor is not None else device_type
        updated_dev = storage.record_device_ingest(
            clean_dev_id,
            vendor=eff_vendor,
            device_name=device_name.strip() or None,
            transport=transport.strip() or None,
            firmware_version=firmware_version.strip() or None,
            battery_pct=battery_pct,
            ip_address=ip_address.strip() or None,
            increment_chunks=not duplicate,
        )
        event_bus.publish(
            "device.heartbeat",
            {
                "device_id": updated_dev["device_id"],
                "device_name": updated_dev["device_name"],
                "vendor": updated_dev["vendor"],
                "battery_pct": updated_dev.get("battery_pct"),
                "online": updated_dev.get("online", True),
            },
        )

    if not duplicate:
        dur_hint = f"{duration_sec:.1f}s" if duration_sec > 0 else f"{len(raw_bytes)}B"
        _record_hardware_event(
            "ingest",
            f"收到音频片段 ({clean_codec}, {dur_hint})",
            device_id=clean_dev_id,
            device_name=effective_device_name,
            status="ok",
        )
        event_bus.publish(
            "task.created",
            {
                "task_id": task["id"],
                "kind": "audio",
                "status": task["status"],
                "task": storage.task_to_api_dict(task),
            },
        )

    if duplicate:
        if sync and task["status"] == "queued":
            task = _process_audio_task(task["id"], force_transcribe=force_transcribe) or task
        elif sync and task["status"] == "processing":
            # Wait for the active worker to finish instead of starting a duplicate ASR run
            deadline = time.monotonic() + 30.0
            while time.monotonic() < deadline:
                latest = storage.get_task(task["id"])
                if latest is None or latest["status"] != "processing":
                    if latest is not None:
                        task = latest
                    break
                time.sleep(0.05)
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
        updated = _process_audio_task(task["id"], force_transcribe=force_transcribe) or task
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

    _submit_task(task["id"], _process_audio_task, task["id"], force_transcribe=force_transcribe)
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
    request: Request,
    file: UploadFile = File(...),
    chunk_id: str = Form(...),
    recorded_at: str = Form(""),
    duration_sec: str = Form("0.0"),
    saved_silence_sec: str = Form("0.0"),
    is_highlight: str = Form("false"),
    highlight_note: str = Form(""),
    device_type: str = Form("ios"),
    device_id: str = Form(""),
    device_name: str = Form(""),
    transport: str = Form(""),
    firmware_version: str = Form(""),
    battery_pct: str = Form(""),
    seq: str = Form(""),
    session_id: str = Form(""),
    session_label: str = Form(""),
    force_transcribe: str = Form("false"),
    sync: int = Query(0),
) -> dict[str, Any]:
    raw_bytes = await _read_upload_bounded(file, request)
    clean_type = re.sub(r"[^a-z0-9_-]+", "", device_type.strip().lower()) or "ios"
    clean_dev = device_id.strip()
    clean_transport = transport.strip()
    is_folotoy_passport = "folotoy" in clean_type or "passport" in device_name.strip().lower()
    if is_folotoy_passport:
        effective_vendor: str | None = "folotoy"
        effective_device_id = clean_dev or "folotoy-passport-01"
        effective_device_name = device_name.strip() or "FoloToy AI Passport"
        effective_transport = clean_transport or ("ble_relay" if "ble" in clean_type else "wifi")
    else:
        effective_vendor = clean_type
        effective_device_id = clean_dev
        effective_device_name = device_name
        effective_transport = clean_transport or ("ble_relay" if "ble" in clean_type else "")

    parsed_seq: int | None = None
    if seq.strip():
        try:
            parsed_seq = int(seq.strip())
        except ValueError:
            raise HTTPException(status_code=400, detail="seq must be an integer")

    return await asyncio.to_thread(
        _ingest_audio_bytes,
        raw_bytes=raw_bytes,
        chunk_id=chunk_id,
        filename=file.filename or "audio.m4a",
        recorded_at=recorded_at,
        duration_sec=_parse_float(duration_sec),
        saved_silence_sec=_parse_float(saved_silence_sec),
        is_highlight=_parse_bool(is_highlight),
        highlight_note=highlight_note,
        device_type=clean_type,
        vendor=effective_vendor,
        device_id=effective_device_id,
        device_name=effective_device_name,
        session_id=session_id.strip(),
        session_label=session_label.strip(),
        seq=parsed_seq,
        battery_pct=_parse_opt_int(battery_pct),
        firmware_version=firmware_version.strip(),
        transport=effective_transport,
        ip_address=_client_ip_from_request(request),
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
    raw_bytes = await _read_upload_bounded(file, request)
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

    return await asyncio.to_thread(
        _ingest_audio_bytes,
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
    raw_bytes = await _read_upload_bounded(file, request)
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
        res = await asyncio.to_thread(
            _ingest_audio_bytes,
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
    "audio/quicktime": "qta",
    "video/quicktime": "qta",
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
            video_clip.validate_clip_url(clean_audio_url, resolve_dns=True)
        except video_clip.ClipError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

        raw_bytes = b""
        resp_content_type = ""
        current_audio_url = clean_audio_url
        try:
            if httpx.get is not _DEFAULT_HTTPX_GET:
                # Preserve monkeypatched httpx.get in unit tests
                resp = None
                for _ in range(9):
                    resp = httpx.get(current_audio_url, timeout=30.0, follow_redirects=False)
                    status = int(getattr(resp, "status_code", 200))
                    resp_headers = getattr(resp, "headers", None) or {}
                    location = str(resp_headers.get("location") or "").strip() if hasattr(resp_headers, "get") else ""
                    if status in (301, 302, 303, 307, 308) and location:
                        next_url = urljoin(current_audio_url, location)
                        try:
                            video_clip.validate_clip_url(next_url, resolve_dns=True)
                        except video_clip.ClipError as exc:
                            raise HTTPException(status_code=400, detail=str(exc)) from exc
                        current_audio_url = next_url
                        continue
                    resp.raise_for_status()
                    break
                else:
                    raise HTTPException(status_code=400, detail="audio_url exceeded redirect limit")
                assert resp is not None
                content_len_hdr = (resp.headers.get("content-length") or "").strip()
                if content_len_hdr.isdigit() and int(content_len_hdr) > _MAX_WEBHOOK_AUDIO_BYTES:
                    raise HTTPException(status_code=413, detail="audio_url payload exceeds size limit")
                raw_bytes = resp.content
                resp_content_type = (resp.headers.get("content-type") or "").split(";")[0].strip().lower()
            else:
                with httpx.Client(timeout=30.0, follow_redirects=False) as dl_client:
                    for _ in range(9):
                        with dl_client.stream("GET", current_audio_url) as resp:
                            status = int(resp.status_code)
                            location = str(resp.headers.get("location") or "").strip()
                            if status in (301, 302, 303, 307, 308) and location:
                                next_url = urljoin(current_audio_url, location)
                                try:
                                    video_clip.validate_clip_url(next_url, resolve_dns=True)
                                except video_clip.ClipError as exc:
                                    raise HTTPException(status_code=400, detail=str(exc)) from exc
                                current_audio_url = next_url
                                continue
                            resp.raise_for_status()
                            content_len_hdr = (resp.headers.get("content-length") or "").strip()
                            if content_len_hdr.isdigit() and int(content_len_hdr) > _MAX_WEBHOOK_AUDIO_BYTES:
                                raise HTTPException(status_code=413, detail="audio_url payload exceeds size limit")
                            buf = bytearray()
                            for chunk in resp.iter_bytes():
                                buf.extend(chunk)
                                if len(buf) > _MAX_WEBHOOK_AUDIO_BYTES:
                                    raise HTTPException(status_code=413, detail="audio_url payload exceeds size limit")
                            raw_bytes = bytes(buf)
                            resp_content_type = (resp.headers.get("content-type") or "").split(";")[0].strip().lower()
                            break
                    else:
                        raise HTTPException(status_code=400, detail="audio_url exceeded redirect limit")
        except HTTPException:
            raise
        except httpx.HTTPError as exc:
            raise HTTPException(status_code=502, detail=f"Failed to download audio_url: {exc}") from exc

        parsed = urlparse(current_audio_url)
        if not raw_bytes:
            raise HTTPException(status_code=400, detail="Downloaded audio_url payload is empty")
        if len(raw_bytes) > _MAX_WEBHOOK_AUDIO_BYTES:
            raise HTTPException(status_code=413, detail="audio_url payload exceeds size limit")

        url_path = Path(parsed.path or "")
        ext = url_path.suffix.lower().lstrip(".")
        if ext not in _SUPPORTED_CODECS:
            ext = _AUDIO_EXT_BY_CONTENT_TYPE.get(resp_content_type, "m4a")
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
        _record_hardware_event(
            "webhook",
            f"Webhook 音频入库：{filename}",
            device_id=clean_dev,
            device_name=body.title.strip() or clean_dev or clean_source,
            status="ok",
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
        _record_hardware_event(
            "webhook",
            f"Webhook 文本入库：{task['title']}",
            device_id=clean_dev,
            device_name=clean_source,
            status="ok",
        )
        _schedule_auto_summarize(task["date_str"])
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
        _record_hardware_event(
            "webhook",
            f"Webhook 剪藏入库：{task.get('title') or cleaned_url}",
            device_id=clean_dev,
            device_name=clean_source,
            status="ok",
        )
        if body.sync:
            updated = _process_clip_task(task["id"]) or task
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
        _submit_task(task["id"], _process_clip_task, task["id"])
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

    async def _flush_buffer(reason: str) -> dict[str, Any] | None:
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
        res = await asyncio.to_thread(
            _ingest_audio_bytes,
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
                    raw_codec = str(ctrl.get("codec") or codec).strip().lower() or "pcm16"
                    if raw_codec == "pcm":
                        raw_codec = "pcm16"
                    elif raw_codec in ("ima_adpcm", "ima-adpcm"):
                        raw_codec = "adpcm"
                    if raw_codec not in _SUPPORTED_CODECS:
                        await websocket.send_json({"ok": False, "error": f"Unsupported audio codec: {raw_codec}"})
                        await websocket.close(code=4400)
                        return
                    codec = raw_codec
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
                    if "sync" in ctrl:
                        raw_sync = ctrl.get("sync")
                        sync_mode = _parse_bool(raw_sync) if isinstance(raw_sync, str) else bool(raw_sync)
                    if raw_dev_id:
                        eff_vendor = vendor or (device_type if device_type != "generic" else None)
                        await asyncio.to_thread(
                            storage.touch_device_heartbeat,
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
                        hl_task = await asyncio.to_thread(storage.create_highlight_task, timestamp=None, note=note)
                        await asyncio.to_thread(_refresh_daily_obsidian, hl_task["date_str"])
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
                        await asyncio.to_thread(
                            storage.touch_device_heartbeat,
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
                    try:
                        out = await _flush_buffer("flush")
                        await websocket.send_json(out or {"ok": True, "event": "empty"})
                    except HTTPException as exc:
                        await websocket.send_json({"ok": False, "event": "error", "error": _sanitize_error_message(exc.detail)})
                    except Exception as exc:
                        await websocket.send_json({"ok": False, "event": "error", "error": _sanitize_error_message(exc)})
                elif mtype == "stop":
                    try:
                        out = await _flush_buffer("stop")
                        await websocket.send_json(out or {"ok": True, "event": "stopped"})
                    except HTTPException as exc:
                        await websocket.send_json({"ok": False, "event": "error", "error": _sanitize_error_message(exc.detail)})
                    except Exception as exc:
                        await websocket.send_json({"ok": False, "event": "error", "error": _sanitize_error_message(exc)})
                    break
            elif "bytes" in msg and msg["bytes"] is not None:
                frame = msg["bytes"]
                if len(frame) > _MAX_WS_BUFFER_BYTES or len(buf) + len(frame) > _MAX_WS_BUFFER_BYTES * 2:
                    await websocket.send_json({"ok": False, "error": "WebSocket audio frame exceeds size limit"})
                    await websocket.close(code=1009)
                    return
                buf.extend(frame)
                if codec == "pcm16":
                    max_bytes = min(_MAX_WS_BUFFER_BYTES, int(chunk_sec * sample_rate * channels * 2))
                elif codec in ("adpcm", "ima_adpcm", "ima-adpcm"):
                    max_bytes = min(_MAX_WS_BUFFER_BYTES, max(1, int(chunk_sec * sample_rate * channels / 2)))
                elif codec == "opus":
                    # Bound Opus buffer size cleanly (~16 KB/s cap, max 8 MB)
                    max_bytes = min(_MAX_WS_BUFFER_BYTES, max(65536, int(chunk_sec * 16000)))
                else:
                    max_bytes = _MAX_WS_BUFFER_BYTES
                if len(buf) >= max_bytes:
                    try:
                        out = await _flush_buffer("chunk_sec")
                        if out:
                            await websocket.send_json(out)
                    except HTTPException as exc:
                        await websocket.send_json({"ok": False, "event": "error", "error": _sanitize_error_message(exc.detail)})
                    except Exception as exc:
                        await websocket.send_json({"ok": False, "event": "error", "error": _sanitize_error_message(exc)})
    except WebSocketDisconnect:
        pass
    finally:
        if buf:
            try:
                await _flush_buffer("disconnect")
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


@app.post("/api/clip/preview", dependencies=[Depends(require_token)])
def api_clip_preview(body: ClipPreviewRequest) -> dict[str, Any]:
    raw_input = (body.text or body.url or "").strip()
    if not raw_input:
        raise HTTPException(status_code=400, detail="text or url is required")
    return video_clip.preview_url(raw_input, source_app=body.source_app)


@app.post("/api/clip", dependencies=[Depends(require_token)])
def api_clip(body: ClipRequest) -> dict[str, Any]:
    raw_url = body.url.strip()
    raw_share_text = (body.raw_share_text or "").strip()
    if not raw_url and not raw_share_text:
        raise HTTPException(status_code=400, detail="url is required")
    if raw_url:
        # 显式传入的 url 优先；raw_share_text 仅补充脱敏配文与作者信息。
        share_payload = video_clip.extract_share_payload(raw_url)
        cleaned_url = share_payload["url"] or raw_url
        if raw_share_text:
            caption_payload = video_clip.extract_share_payload(raw_share_text)
            caption_title = caption_payload["caption_title"]
            caption_author = caption_payload["caption_author"]
        else:
            caption_title = share_payload["caption_title"]
            caption_author = share_payload["caption_author"]
        stored_raw_share_text = raw_share_text or raw_url
    else:
        share_payload = video_clip.extract_share_payload(raw_share_text)
        cleaned_url = share_payload["url"]
        caption_title = share_payload["caption_title"]
        caption_author = share_payload["caption_author"]
        stored_raw_share_text = raw_share_text
    cleaned_note = video_clip.clean_share_caption(body.note or "")
    detected_platform = video_clip.detect_platform(cleaned_url, source_app=body.source_app)
    task = storage.create_clip_task(
        url=cleaned_url,
        source_app=body.source_app,
        note=cleaned_note,
        clipped_at=body.clipped_at or None,
        title=caption_title,
        author=caption_author,
        platform=detected_platform,
        metadata_extra={
            "raw_share_text": stored_raw_share_text,
            "caption_title": caption_title,
            "caption_author": caption_author,
            "stage": "queued",
            "stage_label": "已加入剪藏队列…",
            "progress_pct": 5,
        },
    )
    clip_id = task["metadata"].get("clip_id", task["id"])
    event_bus.publish(
        "task.created",
        {
            "task_id": task["id"],
            "kind": "clip",
            "status": task["status"],
            "task": storage.task_to_api_dict(task),
        },
    )

    if body.sync:
        updated = _process_clip_task(task["id"]) or task
        meta = updated.get("metadata") or {}
        return {
            "ok": updated["status"] == "done",
            "task_id": updated["id"],
            "clip_id": clip_id,
            "status": updated["status"],
            "url": updated.get("source_url") or cleaned_url,
            "title": updated.get("title"),
            "author": updated.get("author"),
            "platform": updated.get("platform"),
            "cover_url": str(meta.get("cover_url") or ""),
            "stage": str(meta.get("stage") or updated["status"]),
            "progress_pct": int(meta.get("progress_pct") or (100 if updated["status"] == "done" else 0)),
            "insights": meta.get("insights") if isinstance(meta.get("insights"), dict) else None,
            "track": meta.get("track"),
            "text_quality": str(meta.get("text_quality") or ""),
            "clip_error_code": str(meta.get("clip_error_code") or ""),
            "webview_request_id": str(meta.get("webview_request_id") or ""),
            "transcript": updated.get("transcript", ""),
            "error": updated.get("error"),
        }

    _submit_task(task["id"], _process_clip_task, task["id"])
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
    updated = _process_clip_task(task_id, allow_rerun=True)
    if updated is None:
        raise HTTPException(status_code=404, detail="Clip task not found")
    return {
        "ok": updated["status"] == "done",
        "task_id": updated["id"],
        "status": updated["status"],
        "task": storage.task_to_api_dict(updated),
        "error": updated.get("error"),
    }


@app.post(
    "/api/clip/{task_id}/webview_ack",
    dependencies=[Depends(require_token), Depends(require_webview_callback_guard)],
)
def api_clip_webview_ack(task_id: str, body: WebViewAckRequest) -> dict[str, Any]:
    task = storage.get_task(task_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Clip task not found")
    if task.get("kind") != "clip":
        raise HTTPException(status_code=400, detail="Only clip tasks accept WebView callbacks")
    phase = (body.phase or "running").strip().lower()
    if phase not in ("queued", "running"):
        raise HTTPException(status_code=400, detail="Invalid webview_ack phase")
    result = webview_bridge.ack_webview_request(task_id=task_id, request_id=body.request_id, phase=phase)
    if not result.get("ok"):
        raise HTTPException(status_code=404, detail=str(result.get("error") or "WebView request not found"))
    return result


@app.post(
    "/api/clip/{task_id}/webview_result",
    dependencies=[Depends(require_token), Depends(require_webview_callback_guard)],
)
def api_clip_webview_result(task_id: str, body: WebViewResultRequest) -> dict[str, Any]:
    task = storage.get_task(task_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Clip task not found")
    if task.get("kind") != "clip":
        raise HTTPException(status_code=400, detail="Only clip tasks accept WebView callbacks")
    if body.status not in webview_bridge.VALID_RESULT_STATUSES:
        raise HTTPException(status_code=400, detail="Invalid webview result status")
    try:
        result = webview_bridge.submit_webview_result(task_id=task_id, payload=body.model_dump())
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    if not result.get("ok"):
        raise HTTPException(status_code=404, detail=str(result.get("error") or "WebView request not found"))
    return result


@app.post("/api/highlight", dependencies=[Depends(require_token)])
def api_highlight(body: HighlightRequest) -> dict[str, Any]:
    task = storage.create_highlight_task(
        timestamp=body.timestamp or None,
        note=body.note,
    )
    _refresh_daily_obsidian(task["date_str"])
    event_bus.publish(
        "task.created",
        {
            "task_id": task["id"],
            "kind": "highlight",
            "status": task["status"],
            "task": storage.task_to_api_dict(task),
        },
    )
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
    ".qta": "audio/quicktime",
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
        updated = _process_clip_task(segment_id, allow_rerun=True)
        if updated is None:
            raise HTTPException(status_code=404, detail="Segment not found")
        return {
            "ok": updated["status"] == "done",
            "task": storage.task_to_api_dict(updated),
        }
    if task["kind"] != "audio":
        raise HTTPException(status_code=400, detail="Only audio or clip segments can be retranscribed")
    if _resolve_segment_audio_path(task) is None:
        raise HTTPException(status_code=404, detail="Audio file not found")
    engine_override = (body.engine or "").strip() if body and body.engine else None
    updated = _process_audio_task(
        segment_id,
        engine_override=engine_override,
        force_transcribe=True,
        allow_rerun=True,
    )
    if updated is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    return {
        "ok": updated["status"] == "done",
        "task": storage.task_to_api_dict(updated),
    }


@app.post("/api/segments/{segment_id}/insights", dependencies=[Depends(require_token)])
def api_segment_insights(
    segment_id: str,
    body: SegmentInsightsRequest | None = Body(default=None),
) -> dict[str, Any]:
    task = storage.get_task(segment_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    cfg = load_config()
    req = body or SegmentInsightsRequest()
    insights = memory_ai.generate_segment_insights(task, cfg, force=bool(req.force))
    updated = storage.update_task_metadata(segment_id, {"insights": insights}) or task
    if updated.get("kind") == "clip" and updated.get("status") == "done":
        exported_paths = exporter.export_clip_note(updated, cfg=cfg)
        if exported_paths:
            updated = storage.update_task_metadata(
                segment_id, {"exported_clip_paths": exported_paths}
            ) or updated
    return {
        "ok": True,
        "task_id": segment_id,
        "insights": insights,
        "task": storage.task_to_api_dict(updated),
    }


@app.post("/api/segments/{segment_id}/chat", dependencies=[Depends(require_token)])
def api_segment_chat(
    segment_id: str,
    body: SegmentChatRequest,
) -> dict[str, Any]:
    task = storage.get_task(segment_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    question = (body.question or "").strip()
    if not question:
        raise HTTPException(status_code=400, detail="question is required")
    cfg = load_config()
    related: list[dict[str, Any]] = []
    if body.include_related:
        start_str = (datetime.now().astimezone().date() - timedelta(days=180)).strftime("%Y-%m-%d")
        recent_tasks = storage.list_tasks_since(start_str, limit=800)
        related = memory_ai.find_related_memories(task, recent_tasks, limit=5)
    return memory_ai.chat_with_segment(
        task,
        question,
        history=body.history,
        related_tasks=related,
        cfg=cfg,
    )


@app.get("/api/segments/{segment_id}/related", dependencies=[Depends(require_token)])
def api_segment_related(
    segment_id: str,
    limit: int = Query(5, ge=1, le=20),
) -> dict[str, Any]:
    task = storage.get_task(segment_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    start_str = (datetime.now().astimezone().date() - timedelta(days=365)).strftime("%Y-%m-%d")
    all_tasks = storage.list_tasks_since(start_str, limit=1500)
    related = memory_ai.find_related_memories(task, all_tasks, limit=limit)
    return {
        "ok": True,
        "task_id": segment_id,
        "related": related,
    }


@app.post("/api/segments/{segment_id}/highlight", dependencies=[Depends(require_token)])
def api_segment_highlight(
    segment_id: str,
    body: SegmentHighlightRequest,
) -> dict[str, Any]:
    task = storage.get_task(segment_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    fields: dict[str, Any] = {"is_highlight": 1 if body.highlighted else 0}
    if body.note is not None:
        fields["highlight_note"] = body.note.strip()
    updated = storage.update_task(segment_id, **fields)
    if updated is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    _refresh_daily_obsidian(updated["date_str"])
    event_type = "task.done" if updated.get("status") == "done" else "task.updated"
    event_bus.publish(
        event_type,
        {
            "task_id": segment_id,
            "kind": updated["kind"],
            "status": updated["status"],
            "task": storage.task_to_api_dict(updated),
        },
    )
    return {
        "ok": True,
        "task_id": segment_id,
        "highlighted": bool(updated["is_highlight"]),
        "is_highlight": bool(updated["is_highlight"]),
        "task": storage.task_to_api_dict(updated),
    }


def _cleanup_exported_clip_files(task: dict[str, Any], cfg: EchoBeanConfig) -> None:
    """Safely remove orphan exported clip Markdown notes belonging to a deleted clip task."""
    if task.get("kind") != "clip":
        return
    vault_dir = resolve_path(cfg.obsidian_vault_dir)
    allowed_roots: list[Path] = []
    try:
        allowed_roots.append((vault_dir / "Clips").resolve())
    except OSError:
        pass
    for raw_sync in cfg.sync_dirs:
        if raw_sync.strip():
            try:
                base = resolve_path(raw_sync)
                if base.name.startswith("GoogleDrive-") and not os.access(base, os.W_OK):
                    writable = resolve_gdrive_writable_dirs(base)
                    if writable:
                        base = writable[0]
                allowed_roots.append((base / "EchoBean" / "Clips").resolve())
                allowed_roots.append((base / "Echooooo" / "Clips").resolve())
            except OSError:
                continue

    candidates: list[Path] = []
    meta = task.get("metadata") or {}
    recorded = meta.get("exported_clip_paths")
    if isinstance(recorded, list):
        for p_str in recorded:
            if isinstance(p_str, str) and p_str.strip():
                candidates.append(Path(p_str))
    candidates.append(vault_dir / exporter.clip_relpath(task))

    for cand in candidates:
        try:
            resolved = cand.resolve()
        except OSError:
            continue
        if resolved.suffix.lower() != ".md" or not resolved.is_file():
            continue
        if any(
            resolved == root or root in resolved.parents
            for root in allowed_roots
        ):
            try:
                resolved.unlink(missing_ok=True)
            except OSError:
                pass


@app.delete("/api/segments/{segment_id}", dependencies=[Depends(require_token)])
def api_segment_delete(segment_id: str) -> dict[str, Any]:
    if storage.get_task(segment_id) is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    run_lock = _get_task_run_lock(segment_id)
    acquired = run_lock.acquire(timeout=0.5)
    try:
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
        cfg = load_config()
        _cleanup_exported_clip_files(deleted, cfg)
        date_str = deleted["date_str"]
        summary_rec = storage.get_daily_summary(date_str)
        if summary_rec is not None:
            remaining = storage.list_tasks(date_str=date_str, limit=5000)
            if not remaining:
                storage.delete_daily_summary(date_str)
            elif not summary_rec.get("used_llm"):
                stats = storage.get_daily_stats(date_str, tasks=remaining)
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
    finally:
        if acquired:
            run_lock.release()
    event_bus.publish(
        "task.deleted",
        {
            "task_id": segment_id,
            "kind": str(deleted.get("kind") or ""),
            "date": date_str,
        },
    )
    return {"ok": True, "deleted_id": segment_id}


@app.patch("/api/daily/{date}/todos", dependencies=[Depends(require_token)])
def api_daily_todos_patch(date: str, body: DailyTodoPatchRequest) -> dict[str, Any]:
    date_str = storage.parse_date_str(date or None)
    updates: dict[str, bool] = {}
    if isinstance(body.states, dict):
        for k, v in body.states.items():
            clean_k = str(k or "").strip()
            if clean_k:
                updates[clean_k] = bool(v)
    if body.todo_key is not None and body.todo_key.strip():
        updates[body.todo_key.strip()] = bool(body.completed)
    if not updates:
        raise HTTPException(status_code=400, detail="todo_key or states is required")
    todo_states = storage.set_todo_states(date_str, updates)
    return {
        "ok": True,
        "date": date_str,
        "todo_states": todo_states,
    }


@app.get("/api/daily", dependencies=[Depends(require_token)])
def api_daily(date: str = Query("")) -> dict[str, Any]:
    date_str = storage.parse_date_str(date or None)
    cfg = load_config()
    tasks = storage.list_tasks(date_str=date_str, limit=5000)
    stats = storage.get_daily_stats(date_str, tasks=tasks)
    transcript_md = exporter.build_transcript_markdown(date_str, tasks)
    summary_rec = storage.get_daily_summary(date_str)
    summary_md = summary_rec["summary_markdown"] if summary_rec else ""
    summary_structured = summarizer.parse_summary_structured(summary_md, tasks, stats)
    todo_states = storage.get_todo_states(date_str)
    if todo_states and isinstance(summary_structured.get("todos"), list):
        for idx, todo_item in enumerate(summary_structured["todos"]):
            if isinstance(todo_item, dict):
                t_key = str(todo_item.get("text") or "").strip()
                if t_key in todo_states:
                    todo_item["done"] = todo_states[t_key]
                elif f"{idx}:{t_key}" in todo_states:
                    todo_item["done"] = todo_states[f"{idx}:{t_key}"]

    obsidian_daily_path = str(resolve_path(cfg.obsidian_vault_dir) / "Daily" / f"{date_str}.md")
    notebooklm_daily_path = str(resolve_path(cfg.notebooklm_dir) / f"EchoBean_{date_str}.md")
    day_session_ids = list({
        str((t.get("metadata") or {}).get("session_id") or "").strip()
        for t in tasks
        if str((t.get("metadata") or {}).get("session_id") or "").strip()
    })
    sessions_list = storage.list_sessions(date_str=date_str, session_ids=day_session_ids or None, limit=500)
    return {
        "date": date_str,
        "stats": stats,
        "tasks": [storage.task_to_api_dict(t) for t in tasks],
        "sessions": sessions_list,
        "transcript_markdown": transcript_md,
        "summary_markdown": summary_md,
        "summary_structured": summary_structured,
        "todo_states": todo_states,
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


def _run_daily_summary_pipeline(
    date_str: str,
    *,
    provider_override: str | None = None,
) -> dict[str, Any]:
    clean_date = storage.parse_date_str(date_str or None)
    cfg = load_config()
    tasks = storage.list_tasks(date_str=clean_date, limit=5000)
    stats = storage.get_daily_stats(clean_date, tasks=tasks)
    result = summarizer.summarize_day(
        clean_date,
        tasks,
        stats,
        cfg=cfg,
        provider_override=provider_override,
    )
    with _get_daily_export_lock(clean_date):
        latest_tasks = storage.list_tasks(date_str=clean_date, limit=5000)
        latest_stats = storage.get_daily_stats(clean_date, tasks=latest_tasks)
        _, written_paths = exporter.export_daily_obsidian(
            clean_date,
            latest_tasks,
            latest_stats,
            result["summary_markdown"],
            cfg=cfg,
        )
        written_paths.extend(_maybe_auto_sync_desktop(cfg, clean_date))
        written_paths = list(dict.fromkeys(written_paths))
        summary_structured = summarizer.parse_summary_structured(
            result["summary_markdown"], latest_tasks, latest_stats
        )
        storage.save_daily_summary(
            date_str=clean_date,
            summary_markdown=result["summary_markdown"],
            used_llm=result["used_llm"],
            llm_backend=result["llm_backend"],
            written_paths=written_paths,
            summary_structured=summary_structured,
        )
        if cfg.feishu_enabled and cfg.feishu_auto_push_daily and (cfg.feishu_webhook_url or cfg.generic_webhook_url):
            def _bg_push_feishu(d: str = clean_date, c: EchoBeanConfig = cfg) -> None:
                try:
                    feishu_integration.push_daily_to_feishu_webhook(d, cfg=c)
                except Exception:
                    pass

            threading.Thread(target=_bg_push_feishu, name=f"feishu-push-{clean_date}", daemon=True).start()
    event_bus.publish(
        "summary.ready",
        {
            "date": clean_date,
            "used_llm": result["used_llm"],
            "llm_backend": result["llm_backend"],
            "written_paths_count": len(written_paths),
        },
    )
    return {
        "ok": True,
        "date": clean_date,
        "used_llm": result["used_llm"],
        "llm_backend": result["llm_backend"],
        "llm_error": result.get("llm_error", ""),
        "summary_markdown": result["summary_markdown"],
        "summary_structured": summary_structured,
        "written_paths": written_paths,
    }


@app.post("/api/summarize", dependencies=[Depends(require_token)])
def api_summarize(body: SummarizeRequest) -> dict[str, Any]:
    date_str = storage.parse_date_str(body.date or None)
    return _run_daily_summary_pipeline(date_str, provider_override=body.provider)


def _compute_activity_level(count: int, speech_sec: float) -> int:
    if count <= 0:
        return 0
    if count >= 8 or speech_sec >= 900.0:
        return 4
    if count >= 5 or speech_sec >= 420.0:
        return 3
    if count >= 2 or speech_sec >= 120.0:
        return 2
    return 1


@app.get("/api/activity", dependencies=[Depends(require_token)])
def api_activity(days: int = Query(84)) -> dict[str, Any]:
    clamped_days = max(7, min(365, int(days)))
    today = datetime.now().astimezone().date()
    start_day = today - timedelta(days=clamped_days - 1)
    start_str = start_day.strftime("%Y-%m-%d")
    end_str = today.strftime("%Y-%m-%d")

    by_date = storage.get_activity_aggregates(start_str, end_str)

    items: list[dict[str, Any]] = []
    total_records = 0
    total_speech_sec = 0.0
    active_days = 0
    for offset in range(clamped_days):
        day = start_day + timedelta(days=offset)
        day_str = day.strftime("%Y-%m-%d")
        rec = by_date.get(day_str)
        if rec:
            cnt = rec["count"]
            sec = rec["speech_sec"]
            hl = rec["highlights"]
            clips = rec["clips"]
        else:
            cnt = 0
            sec = 0.0
            hl = 0
            clips = 0
        level = _compute_activity_level(cnt, sec)
        items.append(
            {
                "date": day_str,
                "count": cnt,
                "speech_sec": sec,
                "highlights": hl,
                "clips": clips,
                "level": level,
            }
        )
        total_records += cnt
        total_speech_sec += sec
        if cnt > 0:
            active_days += 1

    # Compute current consecutive active streak (ending today, or grace-period ending yesterday)
    streak_days = 0
    cursor_day = today
    if by_date.get(today.strftime("%Y-%m-%d"), {}).get("count", 0) <= 0:
        yesterday = today - timedelta(days=1)
        if by_date.get(yesterday.strftime("%Y-%m-%d"), {}).get("count", 0) > 0:
            cursor_day = yesterday
        else:
            cursor_day = None
    while cursor_day is not None and cursor_day >= start_day:
        if by_date.get(cursor_day.strftime("%Y-%m-%d"), {}).get("count", 0) > 0:
            streak_days += 1
            cursor_day -= timedelta(days=1)
        else:
            break

    return {
        "ok": True,
        "days": clamped_days,
        "total_records": total_records,
        "total_speech_sec": round(total_speech_sec, 2),
        "active_days": active_days,
        "streak_days": streak_days,
        "items": items,
    }


_ASK_ASCII_TOKEN_RE = re.compile(r"[a-z0-9][a-z0-9_.-]{1,}")
_ASK_CJK_RUN_RE = re.compile(r"[\u4e00-\u9fff]+")
_ASK_CJK_STOP_CHARS = frozenset(
    "的了呢吗吧啊呀哦么什哪些谁怎么如何为啥帮我请问道一下这个那些有无是在和与及或就也都才把被让给向从到过过去自己近期最近本周这周今天昨天总整理结说聊谈提及记录内容事情东西东西点条项"
)
_ASK_CJK_STOP_BIGRAMS = frozenset(
    {
        "最近", "近期", "帮我", "整理", "总结", "梳理", "一下", "哪些", "什么", "怎么", "如何",
        "关于", "有关", "请问", "这周", "本周", "上周", "今天", "昨天", "过去", "自己",
        "聊过", "说过", "提到", "记录", "核心", "主要", "内容", "东西", "有没有", "是否",
        "结合", "联合", "联动", "笔记", "文档", "知识", "识库",
    }
)
_ASK_HIGHLIGHT_INTENT_KWS = ("重点", "高光", "标星", "星标", "标记", "关键", "highlight", "star")
_ASK_TODO_INTENT_KWS = ("待办", "todo", "行动项", "行动", "任务", "计划", "安排", "跟进", "要做", "记得")
_ASK_OVERVIEW_INTENT_KWS = ("总结", "整理", "梳理", "想法", "灵感", "核心", "概览", "回顾", "聊过", "话题", "主题", "summary", "recap")
_ASK_OBSIDIAN_INTENT_KWS = ("obsidian", "vault", "笔记", "知识库", "文档")
_ASK_KIND_LABELS = {
    "audio": "语音记录",
    "clip": "视频剪藏",
    "highlight": "高光标记",
    "summary": "每日总结",
    "obsidian": "Obsidian 笔记",
}


_ASK_GENERIC_PHRASES = (
    "帮我整理", "帮我总结", "帮我梳理", "帮我看看", "帮我找", "帮我",
    "最近", "近期", "这周", "本周", "上周", "今天", "昨天", "过去", "自己",
    "标了", "标记", "打标", "星标", "标星", "重点", "高光",
    "待办事项", "待办", "行动项", "事项", "任务", "计划", "安排", "跟进",
    "核心想法", "想法", "灵感", "总结", "整理", "梳理", "概览", "回顾", "聊过", "说过", "提到",
    "哪些", "什么", "怎么", "如何", "有没有", "是否", "请问", "一下", "关于", "有关",
    "结合", "联合", "联动", "跨源",
    "核心", "主要", "记录", "内容", "highlight", "star", "todo", "summary", "recap",
)
_ASK_OBSIDIAN_SCAFFOLD_PHRASES = (
    "obsidian", "vault", "知识库", "笔记", "文档",
)


def _extract_ask_query_features(question: str) -> dict[str, Any]:
    raw = question.strip()
    low = raw.lower()
    ascii_tokens = list(dict.fromkeys(_ASK_ASCII_TOKEN_RE.findall(low)))
    cjk_runs = _ASK_CJK_RUN_RE.findall(raw)

    bigrams: list[str] = []
    unigrams: list[str] = []
    phrases: list[str] = []
    for run in cjk_runs:
        if len(run) >= 2 and run not in _ASK_CJK_STOP_BIGRAMS:
            phrases.append(run)
        if len(run) >= 2:
            for i in range(len(run) - 1):
                bg = run[i : i + 2]
                if bg not in _ASK_CJK_STOP_BIGRAMS and not (
                    bg[0] in _ASK_CJK_STOP_CHARS and bg[1] in _ASK_CJK_STOP_CHARS
                ):
                    bigrams.append(bg)
        for ch in run:
            if ch not in _ASK_CJK_STOP_CHARS:
                unigrams.append(ch)

    bigrams = list(dict.fromkeys(bigrams))
    unigrams = list(dict.fromkeys(unigrams))
    phrases = list(dict.fromkeys(phrases))

    highlight_intent = any(k in low for k in _ASK_HIGHLIGHT_INTENT_KWS)
    todo_intent = any(k in low for k in _ASK_TODO_INTENT_KWS)
    overview_intent = any(k in low for k in _ASK_OVERVIEW_INTENT_KWS)
    obsidian_intent = any(k in low for k in _ASK_OBSIDIAN_INTENT_KWS)

    # Strip generic prompt scaffolding & intent words to detect whether a specific topic was requested
    residual = low
    for phrase in sorted(_ASK_GENERIC_PHRASES, key=len, reverse=True):
        residual = residual.replace(phrase, " ")
    if highlight_intent or todo_intent or overview_intent:
        for phrase in sorted(_ASK_OBSIDIAN_SCAFFOLD_PHRASES, key=len, reverse=True):
            residual = residual.replace(phrase, " ")
    residual_ascii = _ASK_ASCII_TOKEN_RE.findall(residual)
    residual_cjk = [
        ch for ch in "".join(_ASK_CJK_RUN_RE.findall(residual))
        if ch not in _ASK_CJK_STOP_CHARS
    ]
    has_specific_topic = bool(
        residual_ascii
        or len(residual_cjk) >= 2
        or (not (highlight_intent or todo_intent or overview_intent) and len(residual_cjk) >= 1)
    )

    return {
        "raw": raw,
        "low": low,
        "ascii_tokens": ascii_tokens,
        "bigrams": bigrams,
        "unigrams": unigrams,
        "phrases": phrases,
        "highlight_intent": highlight_intent,
        "todo_intent": todo_intent,
        "overview_intent": overview_intent,
        "obsidian_intent": obsidian_intent,
        "has_specific_topic": has_specific_topic,
    }


def _scan_obsidian_candidates(
    *,
    cfg: EchoBeanConfig,
    today_date: date,
    window_days: int,
    features: dict[str, Any],
    summary_date_set: set[str],
    existing_snippets: set[str],
    indexed_clip_paths: set[str] | None = None,
) -> tuple[list[dict[str, Any]], int]:
    """Delegate to incremental mtime-cached Obsidian Vault scanner in memory_ai."""
    return memory_ai.scan_obsidian_cached(
        cfg=cfg,
        today_date=today_date,
        window_days=window_days,
        features=features,
        summary_date_set=summary_date_set,
        existing_snippets=existing_snippets,
        scorer_fn=_score_memory_candidate,
        snippet_fn=_extract_memory_snippet,
        indexed_clip_paths=indexed_clip_paths,
    )


def _extract_memory_snippet(text: str, terms: list[str], max_len: int = 150) -> str:
    cleaned = re.sub(r"\s+", " ", (text or "").replace("#", " ")).strip()
    if not cleaned:
        return ""
    if len(cleaned) <= max_len:
        return cleaned
    low = cleaned.lower()
    hit_pos = -1
    for term in terms:
        if not term:
            continue
        idx = low.find(term.lower())
        if idx >= 0:
            hit_pos = idx
            break
    if hit_pos < 0:
        return cleaned[: max_len - 1].rstrip() + "…"
    start = max(0, hit_pos - 36)
    end = min(len(cleaned), start + max_len)
    if end - start < max_len and start > 0:
        start = max(0, end - max_len)
    snippet = cleaned[start:end].strip()
    if start > 0:
        snippet = "…" + snippet
    if end < len(cleaned):
        snippet = snippet + "…"
    return snippet


def _score_memory_candidate(
    *,
    title: str,
    body_text: str,
    note_text: str,
    extra_text: str,
    is_highlight: bool,
    kind: str,
    date_str: str,
    today_date: date,
    window_days: int,
    features: dict[str, Any],
) -> tuple[float, list[str]]:
    title_low = (title or "").lower()
    note_low = (note_text or "").lower()
    body_low = (body_text or "").lower()
    combined_low = " ".join(p for p in (title_low, note_low, body_low, (extra_text or "").lower()) if p)
    if not combined_low.strip():
        return 0.0, []

    score = 0.0
    matched_terms: list[str] = []
    strong_lexical_hits = 0

    raw_low = features["low"]
    if len(raw_low) >= 2 and raw_low in combined_low:
        score += 12.0
        strong_lexical_hits += 1
        matched_terms.append(features["raw"])

    for tok in features["ascii_tokens"]:
        if tok in combined_low:
            score += 6.5
            if tok in title_low or tok in note_low:
                score += 2.0
            strong_lexical_hits += 1
            matched_terms.append(tok)

    for bg in features["bigrams"]:
        if bg in combined_low:
            score += 5.0
            if bg in title_low or bg in note_low:
                score += 1.5
            strong_lexical_hits += 1
            matched_terms.append(bg)

    for ph in features["phrases"]:
        if len(ph) >= 3 and ph in combined_low:
            score += 4.0
            strong_lexical_hits += 1
            if ph not in matched_terms:
                matched_terms.insert(0, ph)

    # CJK single-character fallback only when query has no multi-char terms or already has a hit
    unigram_hits = [ch for ch in features["unigrams"] if ch in combined_low]
    if unigram_hits:
        if strong_lexical_hits > 0:
            score += min(4.0, len(unigram_hits) * 0.8)
        elif not features["bigrams"] and not features["ascii_tokens"]:
            score += len(unigram_hits) * 3.0
            strong_lexical_hits += len(unigram_hits)
            matched_terms.extend(unigram_hits)

    # Intent boosts for natural studio prompts
    intent_bonus = 0.0
    if features["highlight_intent"] and (is_highlight or kind == "highlight"):
        intent_bonus += 7.0
    if features["todo_intent"]:
        todo_hits = [kw for kw in summarizer._TODO_KEYWORDS if kw in combined_low]
        if todo_hits:
            intent_bonus += 5.5 + min(2.5, len(todo_hits) * 0.6)
            matched_terms.extend(todo_hits[:3])
    if features["overview_intent"] and not features["has_specific_topic"]:
        if kind == "obsidian":
            if len((body_text or "").strip()) >= 12:
                intent_bonus += 4.3 if features.get("obsidian_intent") else 3.6
        elif not summarizer._is_trivial_noise_transcript(body_text or note_text):
            intent_bonus += 3.5 if kind != "summary" else 4.2
            if is_highlight:
                intent_bonus += 1.5

    # If the user asked about a specific topic (not pure highlight/todo/overview), require lexical match
    if features["has_specific_topic"] and strong_lexical_hits == 0:
        return 0.0, []

    score += intent_bonus
    if score <= 0.0:
        return 0.0, []

    # Slight preference for primary segments over daily summaries when tied
    if kind == "summary" and not features["overview_intent"]:
        score *= 0.92

    # Recency bonus
    try:
        item_day = datetime.strptime(date_str[:10], "%Y-%m-%d").date()
        age_days = max(0, (today_date - item_day).days)
    except ValueError:
        age_days = window_days
    recency_bonus = max(0.0, 1.8 * (1.0 - min(age_days, window_days) / max(1, window_days)))
    return round(score + recency_bonus, 2), matched_terms


def _build_local_ask_answer(
    question: str,
    citations: list[dict[str, Any]],
    days: int,
    features: dict[str, Any],
) -> str:
    if not citations:
        return f"在最近 {days} 天的本地记录中，没有找到与「{question}」直接相关的记忆片段。可以换个关键词，或扩大时间范围试试。"

    has_obsidian = any(item.get("kind") == "obsidian" for item in citations)
    has_voice = any(item.get("kind") != "obsidian" for item in citations)
    if has_obsidian and has_voice:
        scope_label = "本地语音记忆与 Obsidian 笔记"
    elif has_obsidian:
        scope_label = "Obsidian 笔记"
    else:
        scope_label = "本地记忆"

    if features["highlight_intent"] and not features["has_specific_topic"]:
        header = f"在最近 {days} 天内，为你找到 {len(citations)} 条重点记录："
    elif features["todo_intent"] and not features["has_specific_topic"]:
        header = f"从最近 {days} 天的{scope_label}中，提取到以下 {len(citations)} 条待办与行动线索："
    elif features["overview_intent"] and not features["has_specific_topic"]:
        header = f"为你梳理了最近 {days} 天{scope_label}中的 {len(citations)} 条核心片段："
    else:
        header = f"在{scope_label}中，共找到 {len(citations)} 条与「{question}」相关的记录："

    lines = [header, ""]
    for item in citations[:6]:
        kind = item.get("kind") or "audio"
        snippet = item.get("snippet") or item.get("title") or ""
        if kind == "obsidian":
            note_title = item.get("title") or "未命名笔记"
            lines.append(f"- [Obsidian · {note_title}] {snippet}")
        elif kind == "summary":
            lines.append(f"- [{item['date']} · 每日总结] {snippet}")
        else:
            short_kind = "语音" if kind == "audio" else _ASK_KIND_LABELS.get(kind, kind)
            time_part = f" {item['time']}" if item.get("time") and item["time"] != "每日总结" else ""
            lines.append(f"- [{item['date']}{time_part} · {short_kind}] {snippet}")
    return "\n".join(lines)


def _call_ask_llm(
    question: str,
    context_items: list[dict[str, Any]],
    cfg: EchoBeanConfig,
    *,
    history: list[dict[str, str]] | None = None,
) -> str | None:
    provider = (cfg.llm_provider or "auto").strip().lower()
    if provider == "offline":
        return None

    context_lines: list[str] = []
    for idx, item in enumerate(context_items, start=1):
        kind = item.get("kind") or "audio"
        kind_label = _ASK_KIND_LABELS.get(kind, kind)
        raw_content = (item.get("full_text") or item.get("snippet") or "").strip()
        if len(raw_content) > 600:
            raw_content = raw_content[:597] + "…"
        if kind == "obsidian":
            context_lines.append(
                f"[{idx}] 来源：Obsidian 笔记 | 笔记名：{item['title']} | 日期：{item['date']}\n内容：{raw_content}"
            )
        else:
            time_part = item.get("time") or "--:--"
            context_lines.append(
                f"[{idx}] 来源：{kind_label} | 日期：{item['date']} {time_part} | 标题：{item['title']}\n内容：{raw_content}"
            )

    user_prompt = (
        "请只基于以下本地语音记录与 Obsidian 笔记片段回答用户的问题，严禁编造片段中未提及的事实；"
        "在关键结论后必须附带来源引用：语音记录使用 [日期 时间 · 语音]（如 [2026-12-16 14:20 · 语音]），"
        "Obsidian 笔记使用 [Obsidian · 笔记名]（如 [Obsidian · 项目规划]），语言简洁清晰。\n\n"
        f"用户问题：{question}\n\n"
        "本地记录与笔记片段：\n" + "\n\n".join(context_lines)
    )

    clean_history: list[dict[str, str]] = []
    for turn in (history or [])[-8:]:
        if not isinstance(turn, dict):
            continue
        role = str(turn.get("role") or "").strip().lower()
        content = str(turn.get("content") or "").strip()
        if role in ("user", "assistant") and content:
            clean_history.append({"role": role, "content": content[:1000]})

    target = memory_ai._resolve_llm_target(cfg)
    if target is not None:
        base_url, model, api_key = target
        url = f"{base_url}/chat/completions"
        messages = [
            {
                "role": "system",
                "content": "你是 Echooooo 的本地声纹记忆与 Obsidian 知识库助手。只基于用户提供的本地语音记录与 Obsidian 笔记片段作答，准确附带 [日期 时间 · 语音] 或 [Obsidian · 笔记名] 引用，不编造。",
            },
            *clean_history,
            {"role": "user", "content": user_prompt},
        ]
        payload = {
            "model": model,
            "messages": messages,
            "temperature": 0.2,
        }
        headers = {
            "Authorization": f"Bearer {api_key}",
            "Content-Type": "application/json",
        }
        try:
            resp = httpx.post(url, json=payload, headers=headers, timeout=35.0)
            resp.raise_for_status()
            data = resp.json()
            choices = data.get("choices") or []
            if choices:
                content = (choices[0].get("message", {}).get("content") or "").strip()
                if content:
                    return content
        except Exception:
            return None

    if provider == "dsh" and os.environ.get("ECHOBEAN_DISABLE_DSH", "") != "1":
        try:
            out = summarizer._call_dsh_headless(user_prompt).strip()
            if out:
                return out
        except Exception:
            return None

    return None


@app.post("/api/ask", dependencies=[Depends(require_token)])
def api_ask(body: AskMemoriesRequest) -> dict[str, Any]:
    question = (body.question or "").strip()
    if not question:
        raise HTTPException(status_code=400, detail="question is required")

    clamped_days = max(1, min(365, int(body.days)))
    clamped_limit = max(1, min(20, int(body.limit)))

    today = datetime.now().astimezone().date()
    start_str = (today - timedelta(days=clamped_days - 1)).strftime("%Y-%m-%d")

    # Combine short follow-up question with last user turn for retrieval continuity
    retrieval_question = question
    if body.history and len(question) <= 20:
        prev_users = [
            str(m.get("content") or "").strip()
            for m in body.history[-4:]
            if isinstance(m, dict) and str(m.get("role") or "").lower() == "user"
        ]
        if prev_users:
            retrieval_question = f"{prev_users[-1]} {question}"

    features = _extract_ask_query_features(retrieval_question)

    if body.session_id and body.session_id.strip():
        clean_sid = body.session_id.strip()
        scoped_tasks = session_service.resolve_session_tasks(
            clean_sid,
            gap_minutes=load_config().session_gap_minutes,
        )
        if scoped_tasks:
            task_rows = scoped_tasks
        else:
            task_rows = [
                t
                for t in storage.list_tasks_since(start_str, limit=3000)
                if str((t.get("metadata") or {}).get("session_id") or "").strip() == clean_sid
            ]
    else:
        task_rows = storage.list_tasks_since(start_str, limit=3000)
    summary_rows = storage.list_daily_summaries_since(start_str, limit=400)
    fts_hits = storage.search_tasks_fts(retrieval_question, limit=40, date_from=start_str)
    fts_hit_ids = {str(t["id"]) for t in fts_hits}

    anchor_task: dict[str, Any] | None = None
    if body.task_id and body.task_id.strip():
        anchor_task = storage.get_task(body.task_id.strip())
        if anchor_task is not None and not any(t["id"] == anchor_task["id"] for t in task_rows):
            task_rows.insert(0, anchor_task)

    candidates: list[dict[str, Any]] = []
    for t in task_rows:
        title = (t.get("title") or "").strip()
        meta = t.get("metadata") or {}
        polished = str(meta.get("polished_transcript") or "").strip()
        transcript = polished or (t.get("transcript") or "").strip()
        note = (t.get("highlight_note") or "").strip()
        extra = " ".join(
            str(x)
            for x in (
                t.get("author") or "",
                t.get("platform") or "",
                t.get("device_name") or "",
                meta.get("session_label") or "",
            )
            if x
        )
        full_text = "\n".join(p for p in (note, transcript) if p) or title
        score, matched_terms = _score_memory_candidate(
            title=title,
            body_text=transcript,
            note_text=note,
            extra_text=extra,
            is_highlight=bool(t.get("is_highlight")),
            kind=str(t.get("kind") or "audio"),
            date_str=str(t.get("date_str") or ""),
            today_date=today,
            window_days=clamped_days,
            features=features,
        )
        if str(t.get("id") or "") in fts_hit_ids and score > 0.0:
            score = round(score + 1.5, 2)
        if anchor_task is not None and str(t.get("id") or "") == str(anchor_task["id"]):
            score = round(max(score, 25.0) + 50.0, 2)
        if score <= 0.0:
            continue
        snippet_source = note if (note and (t.get("kind") == "highlight" or not transcript)) else (transcript or note or title)
        snippet = _extract_memory_snippet(snippet_source, matched_terms)
        candidates.append(
            {
                "date": str(t.get("date_str") or ""),
                "time": storage.format_hhmm(t.get("created_at")),
                "task_id": str(t.get("id") or ""),
                "kind": str(t.get("kind") or "audio"),
                "title": title or "未命名记录",
                "snippet": snippet,
                "score": score,
                "full_text": full_text,
            }
        )

    for s in summary_rows:
        md = s["summary_markdown"].strip()
        if not md:
            continue
        d_str = s["date_str"]
        title = f"{d_str} 每日总结"
        score, matched_terms = _score_memory_candidate(
            title=title,
            body_text=md,
            note_text="",
            extra_text="",
            is_highlight=False,
            kind="summary",
            date_str=d_str,
            today_date=today,
            window_days=clamped_days,
            features=features,
        )
        if score <= 0.0:
            continue
        snippet = _extract_memory_snippet(md, matched_terms)
        candidates.append(
            {
                "date": d_str,
                "time": "每日总结",
                "task_id": "",
                "kind": "summary",
                "title": title,
                "snippet": snippet,
                "score": score,
                "full_text": md,
            }
        )

    cfg = load_config()
    voice_candidates = sorted(
        candidates,
        key=lambda item: (item["score"], item["date"], item["time"]),
        reverse=True,
    )

    obsidian_candidates: list[dict[str, Any]] = []
    obsidian_scanned = 0
    if body.include_obsidian:
        summary_date_set = {
            s["date_str"] for s in summary_rows if s["summary_markdown"].strip()
        } | {
            str(t.get("date_str") or "") for t in task_rows if t.get("date_str")
        }
        indexed_clip_paths: set[str] = set()
        vault_base = resolve_path(cfg.obsidian_vault_dir) if (cfg.obsidian_vault_dir or "").strip() else None
        for t in task_rows:
            if str(t.get("kind") or "") != "clip":
                continue
            t_meta = t.get("metadata") or {}
            for raw_p in (t_meta.get("exported_clip_paths") or []):
                try:
                    indexed_clip_paths.add(str(Path(str(raw_p)).resolve()))
                except OSError:
                    pass
            if vault_base is not None:
                try:
                    indexed_clip_paths.add(str((vault_base / exporter.clip_relpath(t)).resolve()))
                except OSError:
                    pass
        existing_snippets = {
            re.sub(r"\s+", "", (c.get("snippet") or ""))[:80]
            for c in voice_candidates
            if c.get("snippet")
        }
        obsidian_candidates, obsidian_scanned = _scan_obsidian_candidates(
            cfg=cfg,
            today_date=today,
            window_days=clamped_days,
            features=features,
            summary_date_set=summary_date_set,
            existing_snippets=existing_snippets,
            indexed_clip_paths=indexed_clip_paths,
        )

    combined = sorted(
        voice_candidates + obsidian_candidates,
        key=lambda item: (item["score"], item["date"], item["time"]),
        reverse=True,
    )
    top_candidates = combined[:clamped_limit]

    # Ensure balanced cross-source representation when both voice memories and Obsidian notes match strongly
    if clamped_limit >= 2 and voice_candidates and obsidian_candidates:
        obs_in_top = sum(1 for c in top_candidates if c["kind"] == "obsidian")
        voice_in_top = len(top_candidates) - obs_in_top
        if obs_in_top == 0 and obsidian_candidates[0]["score"] >= max(3.0, voice_candidates[0]["score"] * 0.45):
            reserve = min(len(obsidian_candidates), max(1, clamped_limit // 3))
            top_candidates = top_candidates[: clamped_limit - reserve] + obsidian_candidates[:reserve]
            top_candidates.sort(key=lambda item: (item["score"], item["date"], item["time"]), reverse=True)
        elif voice_in_top == 0 and voice_candidates[0]["score"] >= max(3.0, obsidian_candidates[0]["score"] * 0.45):
            reserve = min(len(voice_candidates), max(1, clamped_limit // 2))
            top_candidates = top_candidates[: clamped_limit - reserve] + voice_candidates[:reserve]
            top_candidates.sort(key=lambda item: (item["score"], item["date"], item["time"]), reverse=True)

    obsidian_matched = sum(1 for c in top_candidates if c["kind"] == "obsidian")

    citations: list[dict[str, Any]] = []
    for c in top_candidates:
        item_dict: dict[str, Any] = {
            "date": c["date"],
            "time": c["time"],
            "task_id": c["task_id"],
            "kind": c["kind"],
            "title": c["title"],
            "snippet": c["snippet"],
            "score": c["score"],
        }
        if c.get("source_path"):
            item_dict["source_path"] = c["source_path"]
        if c.get("obsidian_url"):
            item_dict["obsidian_url"] = c["obsidian_url"]
        citations.append(item_dict)

    mode = "local"
    answer = ""
    if top_candidates:
        llm_answer = _call_ask_llm(question, top_candidates, cfg, history=body.history)
        if llm_answer:
            mode = "llm"
            answer = llm_answer

    if not answer:
        mode = "local"
        answer = _build_local_ask_answer(question, citations, clamped_days, features)

    return {
        "ok": True,
        "question": question,
        "answer": answer,
        "mode": mode,
        "citations": citations,
        "suggested_followups": memory_ai.suggest_followups(question, citations, anchor_task),
        "obsidian_matched": obsidian_matched,
        "obsidian_scanned": obsidian_scanned,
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
    google_drive_sync.invalidate_rclone_cache()
    cfg = load_config()
    req = body or GDriveSyncRequest()
    raw_date = (req.date or "").strip()
    date_str = storage.parse_date_str(raw_date) if raw_date else None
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
    if any(k.startswith("voice_memos_") for k in patch):
        _reload_voice_memos_service(updated)
    if any(k.startswith("gdrive_") for k in patch):
        google_drive_sync.invalidate_rclone_cache()
    if any(k.startswith("llm_") for k in patch):
        diagnostics.invalidate_local_llm_cache()
    if not updated.auto_summarize_enabled:
        _cancel_pending_auto_summarize_timers()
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
    _record_hardware_event(
        "device_register",
        f"设备已注册：{device['device_name']} ({device['vendor']})",
        device_id=device["device_id"],
        device_name=device["device_name"],
        status="ok",
    )
    event_bus.publish(
        "device.heartbeat",
        {
            "device_id": device["device_id"],
            "device_name": device["device_name"],
            "vendor": device["vendor"],
            "battery_pct": device.get("battery_pct"),
            "online": device.get("online", True),
        },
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
    _record_hardware_event(
        "heartbeat",
        f"收到设备心跳：{device['device_name']}",
        device_id=device["device_id"],
        device_name=device["device_name"],
        status="ok",
    )
    event_bus.publish(
        "device.heartbeat",
        {
            "device_id": device["device_id"],
            "device_name": device["device_name"],
            "vendor": device["vendor"],
            "battery_pct": device.get("battery_pct"),
            "online": device.get("online", True),
        },
    )
    return {"ok": True, "device": device}


@app.get("/api/hardware/events", dependencies=[Depends(require_token)])
def api_hardware_events(limit: int = Query(30, ge=1, le=60)) -> dict[str, Any]:
    with _HARDWARE_EVENTS_LOCK:
        list_of_events = list(_HARDWARE_EVENTS)
    return {
        "ok": True,
        "events": list(reversed(list_of_events))[:limit],
        "auto_summarize": _get_auto_summarize_status(),
    }


@app.post("/api/devices/simulate", dependencies=[Depends(require_token)])
def api_devices_simulate(
    body: SimulateDeviceRequest | None = Body(default=None),
) -> dict[str, Any]:
    req = body or SimulateDeviceRequest()
    clean_id = req.device_id.strip()
    if not clean_id:
        raise HTTPException(status_code=400, detail="device_id is required")
    clean_name = req.device_name.strip() or clean_id
    clean_vendor = req.vendor.strip() or "folotoy"
    clean_text = req.text.strip() or (
        "Echooooo 硬件链路自检：已通过局域网自动发现回传测试录音，准备自动同步到 Obsidian。"
    )

    storage.upsert_device(
        clean_id,
        vendor=clean_vendor,
        device_name=clean_name,
        firmware_version="1.2.0-sim",
        battery_pct=92,
        transport="wifi",
        ip_address="127.0.0.1",
        metadata={"simulated": True},
    )
    updated_device = storage.record_device_ingest(
        clean_id,
        vendor=clean_vendor,
        device_name=clean_name,
        firmware_version="1.2.0-sim",
        battery_pct=92,
        transport="wifi",
        ip_address="127.0.0.1",
        increment_chunks=True,
    )

    task = storage.create_simulated_audio_task(
        device_id=clean_id,
        device_name=clean_name,
        vendor=clean_vendor,
        transcript=clean_text,
        duration_sec=6.0,
        source_app=clean_vendor or "hardware_sim",
        metadata_extra={
            "simulated": True,
            "vendor": clean_vendor,
            "device_name": clean_name,
        },
    )
    _refresh_daily_obsidian(task["date_str"])

    if req.trigger_summary:
        _run_daily_summary_pipeline(task["date_str"])
    elif load_config().auto_summarize_enabled:
        _schedule_auto_summarize(task["date_str"])

    _record_hardware_event(
        "simulate",
        f"模拟硬件链路测试：{updated_device['device_name']} → Obsidian",
        device_id=clean_id,
        device_name=updated_device["device_name"],
        status="ok",
    )
    return {
        "ok": True,
        "device": updated_device,
        "task_id": task["id"],
        "date": task["date_str"],
        "obsidian_synced": bool(load_config().obsidian_enabled),
        "summary_triggered": bool(req.trigger_summary),
    }


@app.get("/api/devices", dependencies=[Depends(require_token)])
def api_devices(online_window_sec: int = Query(180, ge=1, le=86400)) -> dict[str, Any]:
    devices = storage.list_devices(online_window_sec=online_window_sec)
    online_count = sum(1 for d in devices if d["online"])
    return {
        "ok": True,
        "devices": devices,
        "online_count": online_count,
    }


def _resolve_plaud_credentials(cfg: EchoBeanConfig, req: PlaudTokenRequest) -> tuple[str, str, str, str]:
    client_id = (
        (req.client_id or "").strip()
        or (cfg.plaud_client_id or "").strip()
        or os.environ.get("PLAUD_CLIENT_ID", "").strip()
    )
    saved_api_base = (
        (cfg.plaud_api_base or "").strip()
        or os.environ.get("PLAUD_API_BASE", "").strip()
        or "https://platform.plaud.ai/developer/api"
    ).rstrip("/")
    req_api_base = (req.api_base or "").strip().rstrip("/")
    api_base = req_api_base or saved_api_base
    req_key = (req.api_key or "").strip()
    if req_key == SECRET_MASK:
        req_key = ""
    if req_key:
        api_key = req_key
    elif req_api_base and not summarizer._same_url_origin(req_api_base, saved_api_base):
        # Never forward stored Plaud secret to a different caller-supplied host
        api_key = ""
    else:
        api_key = (
            (cfg.plaud_api_key or "").strip()
            or os.environ.get("PLAUD_API_KEY", "").strip()
        )
    user_id = (
        (req.user_id or "").strip()
        or (cfg.plaud_user_id or "").strip()
        or "echobean-user"
    )
    return client_id, api_key, api_base, user_id


@app.post("/api/integrations/plaud/token", dependencies=[Depends(require_token)])
def api_plaud_token(body: PlaudTokenRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or PlaudTokenRequest()
    client_id, api_key, api_base, user_id = _resolve_plaud_credentials(cfg, req)

    if not client_id or not api_key:
        return {
            "ok": False,
            "configured": False,
            "error": "尚未配置 PLAUD_CLIENT_ID 或 PLAUD_API_KEY",
            "setup_guide": "docs/PLAUD_ADAPTER.md",
            "hint": "个人用户可直接使用「Plaud 官方账号一键授权同步」或右侧「自动监听文件夹」免资质接入 Plaud；开发者请在设置填入 Plaud Partner 凭证。",
        }

    # Official Plaud Developer Portal / Embedded SDK uses 2-step Partner->User token exchange
    parsed_plaud_base = urlparse(api_base)
    plaud_host = (parsed_plaud_base.hostname or "").lower().rstrip(".")
    is_partner_gateway = (
        api_base.endswith("/developer/api")
        or plaud_host in ("platform.plaud.ai", "platform-us.plaud.ai", "platform-eu.plaud.ai", "platform.plaud.cn")
    )
    if is_partner_gateway:
        return plaud_integration.exchange_partner_user_token(
            client_id=client_id,
            secret_key=api_key,
            api_base=api_base,
            user_id=user_id,
        )

    # Custom/legacy OAuth token gateway compatibility (validate non-private URL + DNS)
    token_url = f"{api_base}/oauth/token"
    try:
        video_clip.validate_clip_url(token_url, resolve_dns=True)
    except video_clip.ClipError as exc:
        return {
            "ok": False,
            "configured": True,
            "error": str(exc),
            "setup_guide": "docs/PLAUD_ADAPTER.md",
        }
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


@app.post("/api/integrations/plaud/partner-token", dependencies=[Depends(require_token)])
def api_plaud_partner_token(body: PlaudTokenRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or PlaudTokenRequest()
    client_id, api_key, api_base, user_id = _resolve_plaud_credentials(cfg, req)
    return plaud_integration.exchange_partner_user_token(
        client_id=client_id,
        secret_key=api_key,
        api_base=api_base,
        user_id=user_id,
    )


@app.get("/api/integrations/plaud/oauth/status", dependencies=[Depends(require_token)])
def api_plaud_oauth_status() -> dict[str, Any]:
    return {"ok": True, **plaud_integration.get_plaud_oauth_status()}


@app.post("/api/integrations/plaud/oauth/start", dependencies=[Depends(require_token)])
def api_plaud_oauth_start(body: PlaudOAuthStartRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or PlaudOAuthStartRequest()
    return plaud_integration.start_plaud_oauth_login(cfg=cfg, open_browser=req.open_browser)


@app.post("/api/integrations/plaud/oauth/disconnect", dependencies=[Depends(require_token)])
def api_plaud_oauth_disconnect() -> dict[str, Any]:
    return {"ok": True, **plaud_integration.disconnect_plaud_oauth()}


@app.get("/api/integrations/plaud/recordings", dependencies=[Depends(require_token)])
def api_plaud_recordings(limit: int = Query(default=25, ge=1, le=100), cursor: str | None = None) -> dict[str, Any]:
    cfg = load_config()
    try:
        client = plaud_integration.PlaudMCPClient(mcp_url=cfg.plaud_mcp_url)
        data = client.list_recordings(limit=limit, cursor=cursor)
        return {"ok": True, **data}
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@app.post("/api/integrations/plaud/sync", dependencies=[Depends(require_token)])
def api_plaud_sync(body: PlaudSyncRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or PlaudSyncRequest()
    try:
        return plaud_integration.sync_plaud_recordings(
            ingest_callback=_ingest_audio_bytes,
            cfg=cfg,
            file_ids=req.file_ids or None,
            limit=req.limit,
            sync=req.sync,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@app.get("/api/integrations/voice-memos/status", dependencies=[Depends(require_token)])
def api_voice_memos_status() -> dict[str, Any]:
    svc = get_voice_memos_service()
    return {"ok": True, **svc.get_status()}


@app.get("/api/integrations/voice-memos/list", dependencies=[Depends(require_token)])
def api_voice_memos_list(
    limit: int = Query(default=40, ge=1, le=200),
    since_epoch: float = 0.0,
    include_transcripts: bool = False,
) -> dict[str, Any]:
    cfg = load_config()
    data = voice_memos.list_voice_memos(
        cfg=cfg,
        limit=limit,
        since_epoch=since_epoch,
        include_transcripts=include_transcripts,
    )
    return {"ok": True, **data}


@app.post("/api/integrations/voice-memos/sync", dependencies=[Depends(require_token)])
def api_voice_memos_sync(body: VoiceMemosSyncRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or VoiceMemosSyncRequest()
    return voice_memos.sync_voice_memos(
        ingest_callback=_ingest_audio_bytes,
        cfg=cfg,
        unique_ids=req.unique_ids or None,
        limit=req.limit,
        since_epoch=req.since_epoch,
        sync=req.sync,
    )


@app.get("/api/integrations/feishu/status", dependencies=[Depends(require_token)])
def api_feishu_status(verify_lark_cli: bool = False) -> dict[str, Any]:
    cfg = load_config()
    return {"ok": True, **feishu_integration.get_feishu_status(cfg=cfg, verify_lark_cli=verify_lark_cli)}


@app.post("/api/integrations/feishu/test", dependencies=[Depends(require_token)])
def api_feishu_test(body: FeishuWebhookTestRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or FeishuWebhookTestRequest()
    try:
        return feishu_integration.send_feishu_test_message(
            cfg=cfg,
            webhook_url=req.webhook_url or "",
            secret=req.secret or "",
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@app.post("/api/integrations/feishu/push-daily", dependencies=[Depends(require_token)])
def api_feishu_push_daily(body: FeishuPushDailyRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or FeishuPushDailyRequest()
    try:
        return feishu_integration.push_daily_to_feishu_webhook(
            date_str=req.date,
            cfg=cfg,
            webhook_url=req.webhook_url or "",
            secret=req.secret or "",
            include_generic=req.include_generic,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@app.get("/api/integrations/feishu/minutes", dependencies=[Depends(require_token)])
def api_feishu_minutes(query: str = "", count: int = Query(default=12, ge=1, le=30)) -> dict[str, Any]:
    items = feishu_integration.lark_cli_list_minutes(query=query, count=count)
    return {"ok": True, "items": items}


@app.post("/api/integrations/feishu/sync-minute", dependencies=[Depends(require_token)])
def api_feishu_sync_minute(body: FeishuSyncMinuteRequest) -> dict[str, Any]:
    cfg = load_config()
    try:
        res = feishu_integration.sync_feishu_minute(body.url_or_token, cfg=cfg)
        task = res.get("task")
        return {
            "ok": True,
            "duplicate": bool(res.get("duplicate")),
            "minute_token": res.get("minute_token"),
            "task": storage.task_to_api_dict(task) if task else None,
        }
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@app.post("/api/integrations/feishu/export-doc", dependencies=[Depends(require_token)])
def api_feishu_export_doc(body: FeishuExportRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or FeishuExportRequest()
    try:
        return feishu_integration.export_daily_to_feishu_doc(date_str=req.date, cfg=cfg)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@app.post("/api/integrations/feishu/export-bitable", dependencies=[Depends(require_token)])
def api_feishu_export_bitable(body: FeishuExportRequest | None = Body(default=None)) -> dict[str, Any]:
    cfg = load_config()
    req = body or FeishuExportRequest()
    try:
        return feishu_integration.export_daily_to_feishu_bitable(date_str=req.date, cfg=cfg)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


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
    if res["ingested_count"] > 0:
        _record_hardware_event(
            "watch_folder",
            f"自动监听文件夹导入 {res['ingested_count']} 条音频",
            device_id="watch-folder",
            device_name="自动监听文件夹",
            status="ok",
        )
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


@app.get("/api/environment/status", dependencies=[Depends(require_token)])
@app.get("/api/environment/preflight", dependencies=[Depends(require_token)])
def api_environment_status() -> dict[str, Any]:
    return environment.collect_environment_status(cfg=load_config())


@app.get("/api/environment/jobs", dependencies=[Depends(require_token)])
def api_environment_jobs() -> dict[str, Any]:
    return environment.get_deploy_jobs_status()


@app.get("/api/environment/jobs/{component_id}", dependencies=[Depends(require_token)])
def api_environment_job_detail(component_id: str) -> dict[str, Any]:
    return environment.get_deploy_jobs_status(target=component_id)


@app.post("/api/environment/deploy-missing", dependencies=[Depends(require_token)])
def api_environment_deploy_missing(
    body: EnvironmentDeployMissingRequest | None = Body(default=None),
    sync: int = Query(0),
) -> dict[str, Any]:
    req = body or EnvironmentDeployMissingRequest()
    eff_sync = (sync == 1) or bool(req.sync)
    return environment.deploy_missing_environment(
        include_optional=bool(req.include_optional),
        targets=req.targets,
        force=bool(req.force),
        sync=eff_sync,
        cfg=load_config(),
    )


@app.post("/api/environment/deploy", dependencies=[Depends(require_token)])
def api_environment_deploy(
    body: EnvironmentDeployRequest,
    sync: int = Query(0),
) -> dict[str, Any]:
    eff_sync = (sync == 1) or bool(body.sync)
    return environment.deploy_environment_target(
        body.target,
        method=body.method,
        force=bool(body.force),
        sync=eff_sync,
        cfg=load_config(),
    )


@app.post("/api/environment/deploy/{component_id}", dependencies=[Depends(require_token)])
@app.post("/api/environment/providers/{component_id}/deploy", dependencies=[Depends(require_token)])
def api_environment_provider_deploy(
    component_id: str,
    body: EnvironmentProviderDeployRequest | None = Body(default=None),
    sync: int = Query(0),
) -> dict[str, Any]:
    req = body or EnvironmentProviderDeployRequest()
    eff_sync = (sync == 1) or bool(req.sync)
    return environment.deploy_environment_target(
        component_id,
        method=req.method,
        force=bool(req.force),
        sync=eff_sync,
        cfg=load_config(),
    )


# ---------------------------------------------------------------------------
# Sessions, Transcript Polishing, Grouped Search & Personal Glossary
# ---------------------------------------------------------------------------


class SessionUpdateRequest(BaseModel):
    title: str | None = None
    todo_states: dict[str, bool] | None = None
    date_str: str | None = None


class SessionSummarizeRequest(BaseModel):
    force: bool = False
    date: str | None = None


class SessionPolishRequest(BaseModel):
    force: bool = False
    apply_glossary: bool = True
    save_suggestions: bool = True
    date: str | None = None


class SessionSplitRequest(BaseModel):
    split_task_id: str
    date: str | None = None


class SessionMergeRequest(BaseModel):
    session_ids: list[str]
    title: str = ""
    date: str | None = None


class SegmentPolishRequest(BaseModel):
    apply_glossary: bool = True
    save_suggestions: bool = True


class SegmentTranscriptPatchRequest(BaseModel):
    polished_transcript: str | None = None
    learn_alias: str | None = None
    learn_canonical: str | None = None
    learn_category: str = ""


class GlossaryCreateRequest(BaseModel):
    canonical: str
    aliases: list[str] = Field(default_factory=list)
    category: str = ""
    note: str = ""
    approved: bool = True


class GlossaryUpdateRequest(BaseModel):
    canonical: str | None = None
    aliases: list[str] | None = None
    category: str | None = None
    note: str | None = None
    approved: bool | None = None


@app.get("/api/sessions", dependencies=[Depends(require_token)])
def api_list_sessions(
    date: str = Query(""),
    limit: int = Query(500, ge=1, le=2000),
) -> dict[str, Any]:
    items = storage.list_sessions(date_str=date.strip() or None, limit=limit)
    return {"ok": True, "sessions": items}


@app.get("/api/sessions/{session_id}", dependencies=[Depends(require_token)])
def api_get_session(session_id: str, date: str = Query("")) -> dict[str, Any]:
    cfg = load_config()
    tasks = session_service.resolve_session_tasks(
        session_id, date_hint=date.strip() or None, gap_minutes=cfg.session_gap_minutes
    )
    rec = storage.get_session(session_id)
    if rec is None and not tasks:
        raise HTTPException(status_code=404, detail="Session not found")
    return {
        "ok": True,
        "session": rec,
        "tasks": [storage.task_to_api_dict(t) for t in tasks],
    }


@app.patch("/api/sessions/{session_id}", dependencies=[Depends(require_token)])
def api_update_session(session_id: str, body: SessionUpdateRequest) -> dict[str, Any]:
    clean_sid = (session_id or "").strip()
    if not clean_sid:
        raise HTTPException(status_code=400, detail="session_id is required")
    existing = storage.get_session(clean_sid)
    effective_date = (
        (body.date_str or "").strip()
        or str((existing or {}).get("date_str") or "").strip()
        or session_service.extract_virtual_session_date(clean_sid)
        or ""
    )
    if not effective_date:
        cfg = load_config()
        resolved_tasks = session_service.resolve_session_tasks(clean_sid, gap_minutes=cfg.session_gap_minutes)
        if resolved_tasks:
            effective_date = str(resolved_tasks[0].get("date_str") or "").strip()
    llm_backend = "manual" if (body.title is not None and (not existing or not existing.get("used_llm"))) else None
    updated = storage.upsert_session(
        clean_sid,
        title=body.title,
        todo_states=body.todo_states,
        date_str=effective_date or None,
        llm_backend=llm_backend,
    )
    if effective_date:
        try:
            _refresh_daily_obsidian(effective_date)
        except Exception:
            pass
    return {"ok": True, "session": updated}


@app.post("/api/sessions/{session_id}/summarize", dependencies=[Depends(require_token)])
def api_summarize_session(
    session_id: str,
    body: SessionSummarizeRequest | None = Body(default=None),
) -> dict[str, Any]:
    req = body or SessionSummarizeRequest()
    try:
        res = session_service.summarize_session(
            session_id,
            cfg=load_config(),
            force=bool(req.force),
            date_hint=(req.date or "").strip() or None,
        )
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    sync_date = str((res.get("session") or {}).get("date_str") or req.date or "").strip()
    if sync_date:
        try:
            _refresh_daily_obsidian(sync_date)
        except Exception:
            pass
    return res


@app.post("/api/sessions/{session_id}/polish", dependencies=[Depends(require_token)])
def api_polish_session(
    session_id: str,
    body: SessionPolishRequest | None = Body(default=None),
) -> dict[str, Any]:
    req = body or SessionPolishRequest()
    try:
        res = session_service.polish_session(
            session_id,
            cfg=load_config(),
            force=bool(req.force),
            apply_glossary=bool(req.apply_glossary),
            save_suggestions=bool(req.save_suggestions),
            date_hint=(req.date or "").strip() or None,
        )
    except ValueError as exc:
        raise HTTPException(status_code=404, detail=str(exc)) from exc
    polished_dates = {
        str(t.get("date_str") or "").strip()
        for t in (res.get("tasks") or [])
        if isinstance(t, dict) and str(t.get("date_str") or "").strip()
    }
    if not polished_dates and (req.date or "").strip():
        polished_dates.add((req.date or "").strip())
    for d in sorted(polished_dates):
        try:
            _refresh_daily_obsidian(d)
        except Exception:
            pass
    return res


@app.post("/api/sessions/{session_id}/split", dependencies=[Depends(require_token)])
def api_split_session(session_id: str, body: SessionSplitRequest) -> dict[str, Any]:
    try:
        res = session_service.split_session_at(
            session_id,
            body.split_task_id,
            date_hint=(body.date or "").strip() or None,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    split_task = storage.get_task(body.split_task_id)
    sync_date = str((split_task or {}).get("date_str") or body.date or "").strip()
    if sync_date:
        try:
            _refresh_daily_obsidian(sync_date)
        except Exception:
            pass
    return res


@app.post("/api/sessions/merge", dependencies=[Depends(require_token)])
def api_merge_sessions(body: SessionMergeRequest) -> dict[str, Any]:
    try:
        res = session_service.merge_sessions(
            body.session_ids,
            title=body.title or "",
            date_hint=(body.date or "").strip() or None,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    merged_tasks = storage.list_tasks_by_session(str(res.get("session_id") or ""))
    merged_dates = {str(t.get("date_str") or "").strip() for t in merged_tasks if str(t.get("date_str") or "").strip()}
    if not merged_dates and (body.date or "").strip():
        merged_dates.add((body.date or "").strip())
    for d in sorted(merged_dates):
        try:
            _refresh_daily_obsidian(d)
        except Exception:
            pass
    return res


@app.post("/api/segments/{segment_id}/polish", dependencies=[Depends(require_token)])
def api_polish_segment(
    segment_id: str,
    body: SegmentPolishRequest | None = Body(default=None),
) -> dict[str, Any]:
    req = body or SegmentPolishRequest()
    try:
        res = session_service.polish_segment(
            segment_id,
            cfg=load_config(),
            apply_glossary=bool(req.apply_glossary),
            save_suggestions=bool(req.save_suggestions),
        )
    except ValueError as exc:
        msg = str(exc)
        code = 404 if "not found" in msg.lower() else 400
        raise HTTPException(status_code=code, detail=msg) from exc
    seg_date = str(((res.get("task") or {}).get("date_str")) or "").strip()
    if seg_date:
        try:
            _refresh_daily_obsidian(seg_date)
        except Exception:
            pass
    return res


@app.patch("/api/segments/{segment_id}/transcript", dependencies=[Depends(require_token)])
def api_patch_segment_transcript(
    segment_id: str,
    body: SegmentTranscriptPatchRequest,
) -> dict[str, Any]:
    task = storage.get_task(segment_id)
    if task is None:
        raise HTTPException(status_code=404, detail="Segment not found")
    patch: dict[str, Any] = {}
    if body.polished_transcript is not None:
        patch["polished_transcript"] = body.polished_transcript.strip()
        patch["polish_model"] = "user-edited"
        patch["polished_at"] = storage.now_iso()
    updated = storage.update_task_metadata(segment_id, patch) if patch else task
    final_task = updated or task
    if patch:
        try:
            _refresh_daily_obsidian(final_task["date_str"])
        except Exception:
            pass
        event_bus.publish(
            "task.done",
            {
                "task_id": final_task["id"],
                "date": final_task["date_str"],
                "kind": final_task.get("kind", "audio"),
            },
        )
    learned_term = None
    if body.learn_canonical and body.learn_canonical.strip():
        aliases = [body.learn_alias.strip()] if (body.learn_alias and body.learn_alias.strip()) else []
        learned_term = storage.upsert_glossary_term(
            body.learn_canonical.strip(),
            aliases=aliases,
            category=body.learn_category or "",
            source="user_edit",
            approved=True,
            bump_hit=True,
        )
    return {
        "ok": True,
        "task": storage.task_to_api_dict(final_task),
        "learned_term": learned_term,
    }


@app.get("/api/search", dependencies=[Depends(require_token)])
def api_search_grouped(
    q: str = Query(""),
    scope: str = Query("day"),
    date: str = Query(""),
    session_id: str = Query(""),
    days: int = Query(180, ge=1, le=365),
    limit: int = Query(50, ge=1, le=200),
    use_glossary: bool = Query(True),
) -> dict[str, Any]:
    return session_service.search_memories_grouped(
        q,
        scope=scope,
        date_str=date.strip() or None,
        session_id=session_id.strip() or None,
        days=days,
        limit=limit,
        use_glossary=use_glossary,
    )


@app.get("/api/glossary", dependencies=[Depends(require_token)])
def api_list_glossary(
    approved_only: bool = Query(False),
    include_pending: bool = Query(True),
) -> dict[str, Any]:
    terms = storage.list_glossary_terms(approved_only=approved_only, include_pending=include_pending)
    pending_count = sum(1 for t in terms if not t.get("approved"))
    approved_count = sum(1 for t in terms if t.get("approved"))
    return {
        "ok": True,
        "terms": terms,
        "approved_count": approved_count,
        "pending_count": pending_count,
    }


@app.post("/api/glossary", dependencies=[Depends(require_token)])
def api_create_glossary(body: GlossaryCreateRequest) -> dict[str, Any]:
    try:
        term = storage.upsert_glossary_term(
            body.canonical,
            aliases=body.aliases,
            category=body.category,
            note=body.note,
            source="manual",
            approved=body.approved,
        )
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    return {"ok": True, "term": term}


@app.patch("/api/glossary/{term_id}", dependencies=[Depends(require_token)])
def api_update_glossary(term_id: str, body: GlossaryUpdateRequest) -> dict[str, Any]:
    try:
        updated = storage.update_glossary_term(
            term_id,
            canonical=body.canonical,
            aliases=body.aliases,
            category=body.category,
            note=body.note,
            approved=body.approved,
        )
    except ValueError as exc:
        raise HTTPException(status_code=409, detail=str(exc)) from exc
    if updated is None:
        raise HTTPException(status_code=404, detail="Glossary term not found")
    return {"ok": True, "term": updated}


@app.delete("/api/glossary/{term_id}", dependencies=[Depends(require_token)])
def api_delete_glossary(term_id: str) -> dict[str, Any]:
    ok = storage.delete_glossary_term(term_id)
    if not ok:
        raise HTTPException(status_code=404, detail="Glossary term not found")
    return {"ok": True, "id": term_id}
