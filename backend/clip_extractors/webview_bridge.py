"""Thread-safe bridge between background clip workers and the Mac native WKWebView.

Protocol (must stay strictly aligned with the Swift side implemented in parallel):

1. SSE event ``clip.webview_request`` with fields:
   ``task_id, request_id, url, platform, mode, ua, timeout_sec, hint``.
2. ``POST /api/clip/{task_id}/webview_ack`` with
   ``{"request_id": "...", "phase": "queued" | "running"}`` (phase defaults to running).
   ``queued`` is sent as soon as the Mac accepts the request so a busy extraction queue
   is not mistaken for a timeout; ``running`` is sent right before the hidden WebView
   actually starts and sets the final wait window to ``timeout_sec + 10s``.
3. ``POST /api/clip/{task_id}/webview_result`` with
   ``request_id, status, router_data, html, media_urls, page_title, page_text, error_code``.
   ``status="needs_human"`` keeps waiting (up to 300s) for the user to complete
   a confirmation in the native window and does not release the worker.
"""

from __future__ import annotations

import os
import threading
import time
import uuid
from dataclasses import dataclass, field
from typing import Any, Callable

from backend.clip_extractors.base import ClipErrorCode

EVENT_TYPE = "clip.webview_request"

# Defaults (tests may monkeypatch these module attributes or set env overrides).
ACK_TIMEOUT_SEC = 8.0
DEFAULT_TIMEOUT_SEC = 20.0
NEEDS_HUMAN_TIMEOUT_SEC = 300.0
NO_CLIENT_BACKOFF_SEC = 30.0

VALID_RESULT_STATUSES = ("ok", "needs_human", "cancelled", "failed")


def _env_float(name: str, default: float) -> float:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return float(default)
    try:
        return max(0.0, float(raw))
    except ValueError:
        return float(default)


def get_ack_timeout_sec() -> float:
    return _env_float("ECHOBEAN_WEBVIEW_ACK_TIMEOUT_SEC", ACK_TIMEOUT_SEC)


def get_no_client_backoff_sec() -> float:
    return _env_float("ECHOBEAN_WEBVIEW_NO_CLIENT_BACKOFF_SEC", NO_CLIENT_BACKOFF_SEC)


def get_result_timeout_sec() -> float:
    return _env_float("ECHOBEAN_WEBVIEW_TIMEOUT_SEC", DEFAULT_TIMEOUT_SEC)


def _json_number(value: float) -> int | float:
    numeric = float(value)
    return int(numeric) if numeric.is_integer() else numeric


@dataclass
class PendingWebViewRequest:
    request_id: str
    task_id: str
    url: str
    platform: str
    mode: str
    ua: str
    timeout_sec: float
    hint: str
    deadline: float
    status_callback: Callable[["PendingWebViewRequest", dict[str, Any]], None] | None = None
    acked: bool = False
    phase: str = "requested"
    result: dict[str, Any] | None = None
    created_at: float = field(default_factory=time.monotonic)


def _publish_event(payload: dict[str, Any]) -> None:
    try:
        from backend import event_bus

        event_bus.publish(EVENT_TYPE, payload)
    except Exception:
        # Telemetry/SSE failure must never deadlock a clip worker.
        pass


def default_needs_human_status_handler(req: PendingWebViewRequest, _payload: dict[str, Any]) -> None:
    """Update task metadata + publish an SSE stage update when the window needs the user."""
    patch = {
        "stage": "awaiting_user",
        "stage_label": "需要完成一次确认",
        "clip_error_code": ClipErrorCode.NEEDS_HUMAN.value,
        "webview_request_id": req.request_id,
        "webview_url": req.url,
    }
    try:
        from backend import storage

        storage.update_task_metadata(req.task_id, patch)
    except Exception:
        pass
    try:
        from backend import event_bus

        event_bus.publish(
            "task.stage",
            {
                "task_id": req.task_id,
                "kind": "clip",
                "status": "processing",
                "stage": "awaiting_user",
                "stage_label": "需要完成一次确认",
                "progress_pct": 50,
                "clip_error_code": ClipErrorCode.NEEDS_HUMAN.value,
                "webview_request_id": req.request_id,
                "webview_url": req.url,
            },
        )
    except Exception:
        pass


class WebViewBridge:
    """In-memory registry coordinating worker threads and FastAPI route threads."""

    def __init__(self) -> None:
        self._cond = threading.Condition(threading.RLock())
        self._pending: dict[str, PendingWebViewRequest] = {}

    def pending_count(self) -> int:
        with self._cond:
            return len(self._pending)

    def pending_request_ids(self) -> list[str]:
        with self._cond:
            return list(self._pending.keys())

    def _cancel_pending_locked(self) -> None:
        # 标记所有等待中的请求为已取消并唤醒工作线程，避免关停或重置时线程挂死。
        for req in self._pending.values():
            if req.result is None:
                req.result = {"request_id": req.request_id, "status": "cancelled"}
            req.phase = "done"
        self._pending.clear()
        self._cond.notify_all()

    def reset(self) -> None:
        with self._cond:
            self._cancel_pending_locked()

    def shutdown(self) -> None:
        with self._cond:
            self._cancel_pending_locked()

    def request(
        self,
        task_id: str,
        url: str,
        *,
        platform: str,
        mode: str = "silent",
        ua: str = "mobile",
        timeout_sec: float | None = None,
        hint: str = "throttled",
        ack_timeout_sec: float | None = None,
        status_callback: Callable[[PendingWebViewRequest, dict[str, Any]], None] | None = None,
    ) -> dict[str, Any]:
        """Register a WebView request, publish SSE, and block until result / timeout."""
        request_id = str(uuid.uuid4())
        eff_timeout = float(timeout_sec if timeout_sec is not None else get_result_timeout_sec())
        eff_ack_timeout = float(ack_timeout_sec if ack_timeout_sec is not None else get_ack_timeout_sec())
        now = time.monotonic()
        req = PendingWebViewRequest(
            request_id=request_id,
            task_id=str(task_id or ""),
            url=str(url or ""),
            platform=str(platform or ""),
            mode=str(mode or "silent"),
            ua=str(ua or "mobile"),
            timeout_sec=eff_timeout,
            hint=str(hint or ""),
            deadline=now + max(0.0, eff_ack_timeout),
            status_callback=status_callback,
        )
        with self._cond:
            self._pending[request_id] = req

        _publish_event(
            {
                "task_id": req.task_id,
                "request_id": req.request_id,
                "url": req.url,
                "platform": req.platform,
                "mode": req.mode,
                "ua": req.ua,
                "timeout_sec": _json_number(eff_timeout),
                "needs_human_timeout_sec": _json_number(NEEDS_HUMAN_TIMEOUT_SEC),
                "hint": req.hint,
            }
        )

        outcome = "timed_out"
        try:
            with self._cond:
                while True:
                    if req.result is not None:
                        status = str(req.result.get("status") or "")
                        outcome = status if status in ("ok", "cancelled", "failed") else "failed"
                        break
                    now = time.monotonic()
                    if not req.acked:
                        remaining = req.deadline - now
                        if remaining <= 0:
                            outcome = "no_client"
                            break
                    else:
                        remaining = req.deadline - now
                        if remaining <= 0:
                            outcome = "timed_out"
                            break
                    self._cond.wait(timeout=max(0.005, min(remaining, 0.25)))
        finally:
            with self._cond:
                self._pending.pop(request_id, None)

        result = req.result or {}
        return {
            "request_id": req.request_id,
            "task_id": req.task_id,
            "url": req.url,
            "platform": req.platform,
            "outcome": outcome,
            "status": str(result.get("status") or outcome),
            "acked": req.acked,
            "phase": req.phase,
            "router_data": result.get("router_data"),
            "html": result.get("html"),
            "media_urls": list(result.get("media_urls") or []),
            "page_title": result.get("page_title"),
            "page_text": result.get("page_text"),
            "error_code": result.get("error_code"),
        }

    def ack(self, task_id: str, request_id: str, *, phase: str = "running") -> dict[str, Any]:
        rid = str(request_id or "").strip()
        phase_norm = str(phase or "running").strip().lower()
        if phase_norm not in ("queued", "running"):
            return {"ok": False, "error": "invalid_phase", "request_id": rid}
        with self._cond:
            req = self._pending.get(rid)
            if req is None:
                return {"ok": False, "error": "request_not_found", "request_id": rid}
            if task_id and req.task_id and str(task_id) != req.task_id:
                return {"ok": False, "error": "task_mismatch", "request_id": rid}
            if req.result is not None:
                return {"ok": False, "error": "request_already_completed", "request_id": rid}
            now = time.monotonic()
            req.acked = True
            if req.phase != "awaiting_user":
                if phase_norm == "queued":
                    # 安静抽取可能排在另一个网页任务后面，先给排队留出足够窗口。
                    if req.phase != "running":
                        req.phase = "queued"
                    queued_window = max(req.timeout_sec + 40.0, 60.0)
                    req.deadline = max(req.deadline, now + queued_window)
                else:
                    req.phase = "running"
                    # 真正开始加载后才进入结果等待窗口；处于 awaiting_user 时绝不缩短。
                    req.deadline = now + max(0.0, req.timeout_sec) + 10.0
            self._cond.notify_all()
            return {
                "ok": True,
                "request_id": rid,
                "task_id": req.task_id,
                "acked": True,
                "phase": req.phase,
            }

    def submit_result(self, task_id: str, payload: dict[str, Any]) -> dict[str, Any]:
        request_id = str((payload or {}).get("request_id") or "").strip()
        status = str((payload or {}).get("status") or "").strip().lower()
        if status not in VALID_RESULT_STATUSES:
            raise ValueError(f"invalid webview result status: {status!r}")

        needs_human_callback: Callable[[PendingWebViewRequest, dict[str, Any]], None] | None = None
        req_for_callback: PendingWebViewRequest | None = None
        duplicate_needs_human = False

        with self._cond:
            req = self._pending.get(request_id)
            if req is None or (task_id and str(task_id) != req.task_id):
                return {"ok": False, "error": "request_not_found", "request_id": request_id}
            if req.result is not None:
                return {"ok": False, "error": "request_already_completed", "request_id": request_id}

            if status == "needs_human":
                if req.phase == "awaiting_user":
                    # 同一 request_id 只允许进入一次 needs_human，重复回调不得无限续期。
                    duplicate_needs_human = True
                else:
                    req.acked = True
                    req.phase = "awaiting_user"
                    # Extend wait window for the user's confirmation in the native window.
                    req.deadline = time.monotonic() + max(0.0, float(NEEDS_HUMAN_TIMEOUT_SEC))
                    needs_human_callback = req.status_callback or default_needs_human_status_handler
                    req_for_callback = req
                    self._cond.notify_all()
            else:
                req.acked = True
                req.phase = "done"
                req.result = {
                    "request_id": request_id,
                    "status": status,
                    "router_data": (payload or {}).get("router_data"),
                    "html": (payload or {}).get("html"),
                    "media_urls": [
                        str(u).strip()
                        for u in ((payload or {}).get("media_urls") or [])
                        if isinstance(u, str) and str(u).strip()
                    ],
                    "page_title": (payload or {}).get("page_title"),
                    "page_text": (payload or {}).get("page_text"),
                    "error_code": (payload or {}).get("error_code"),
                }
                self._pending.pop(request_id, None)
                self._cond.notify_all()

        if status == "needs_human":
            if needs_human_callback is not None and req_for_callback is not None:
                try:
                    needs_human_callback(req_for_callback, dict(payload or {}))
                except Exception:
                    pass
            return {
                "ok": True,
                "request_id": request_id,
                "status": "needs_human",
                "awaited": True,
                "duplicate": duplicate_needs_human,
                "timeout_sec": _json_number(NEEDS_HUMAN_TIMEOUT_SEC),
            }

        return {
            "ok": True,
            "request_id": request_id,
            "status": status,
            "awaited": False,
        }


_bridge = WebViewBridge()


def request_webview(
    task_id: str,
    url: str,
    *,
    platform: str,
    mode: str = "silent",
    ua: str = "mobile",
    timeout_sec: float | None = None,
    hint: str = "throttled",
    ack_timeout_sec: float | None = None,
    status_callback: Callable[[PendingWebViewRequest, dict[str, Any]], None] | None = None,
) -> dict[str, Any]:
    return _bridge.request(
        task_id,
        url,
        platform=platform,
        mode=mode,
        ua=ua,
        timeout_sec=timeout_sec,
        hint=hint,
        ack_timeout_sec=ack_timeout_sec,
        status_callback=status_callback,
    )


def ack_webview_request(task_id: str, request_id: str, *, phase: str = "running") -> dict[str, Any]:
    return _bridge.ack(task_id, request_id, phase=phase)


def submit_webview_result(task_id: str, payload: dict[str, Any]) -> dict[str, Any]:
    return _bridge.submit_result(task_id, payload)


def pending_count() -> int:
    return _bridge.pending_count()


def pending_request_ids() -> list[str]:
    return _bridge.pending_request_ids()


def reset_bridge() -> None:
    _bridge.reset()


def shutdown() -> None:
    _bridge.shutdown()
