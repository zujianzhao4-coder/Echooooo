"""Thread-safe and asyncio-safe pub/sub EventBus for real-time Server-Sent Events (SSE)."""

from __future__ import annotations

import asyncio
import json
import threading
from collections import deque
from datetime import datetime
from typing import Any, AsyncIterator


def _now_iso() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def _safe_queue_put(queue: asyncio.Queue[dict[str, Any] | None], item: dict[str, Any] | None) -> bool:
    """Enqueue an event (or None shutdown sentinel) on the subscriber's loop, dropping oldest if full.

    Returns True if an older non-sentinel event was dropped due to queue overflow.
    """
    dropped = False
    if queue.full():
        try:
            oldest = queue.get_nowait()
        except asyncio.QueueEmpty:
            oldest = None
        else:
            if oldest is None:
                # Never evict a shutdown sentinel for a subsequent event.
                try:
                    queue.put_nowait(None)
                except asyncio.QueueFull:
                    pass
                return item is not None
            dropped = True
    try:
        queue.put_nowait(item)
    except asyncio.QueueFull:
        return item is not None
    return dropped


class EventBus:
    """Thread-safe and asyncio-safe fan-out bus for SSE streaming."""

    def __init__(
        self,
        *,
        history_size: int = 100,
        queue_maxsize: int = 256,
        max_subscribers: int = 64,
    ) -> None:
        self._lock = threading.RLock()
        self._subscribers: dict[int, tuple[asyncio.AbstractEventLoop, asyncio.Queue[dict[str, Any] | None]]] = {}
        self._next_sub_id = 1
        self._seq = 0
        self._history: deque[dict[str, Any]] = deque(maxlen=max(1, history_size))
        self._queue_maxsize = max(16, queue_maxsize)
        self._max_subscribers = max(4, max_subscribers)
        self._closed = False
        self._dropped_count = 0

    @property
    def dropped_count(self) -> int:
        with self._lock:
            return self._dropped_count

    def _enqueue_for_subscriber(
        self,
        queue: asyncio.Queue[dict[str, Any] | None],
        item: dict[str, Any] | None,
    ) -> None:
        if item is not None and self._closed:
            return
        if _safe_queue_put(queue, item):
            with self._lock:
                self._dropped_count += 1

    def startup(self) -> None:
        with self._lock:
            self._closed = False

    def shutdown(self) -> None:
        """Signal all active SSE subscribers to close promptly on server shutdown."""
        with self._lock:
            if self._closed:
                return
            self._closed = True
            subscribers_snapshot = list(self._subscribers.items())
        for _sub_id, (loop, queue) in subscribers_snapshot:
            if loop.is_closed():
                continue
            try:
                loop.call_soon_threadsafe(self._enqueue_for_subscriber, queue, None)
            except RuntimeError:
                pass

    def publish(self, event_type: str, data: dict[str, Any] | None = None) -> dict[str, Any] | None:
        """Publish an event safely from any thread or coroutine."""
        clean_type = (event_type or "message").strip() or "message"
        payload_data = dict(data) if isinstance(data, dict) else {}
        ts = _now_iso()
        with self._lock:
            if self._closed:
                return None
            self._seq += 1
            event_record: dict[str, Any] = {
                "id": str(self._seq),
                "type": clean_type,
                "timestamp": ts,
                "data": {**payload_data, "timestamp": payload_data.get("timestamp") or ts},
            }
            self._history.append(event_record)
            subscribers_snapshot = list(self._subscribers.items())

        dead_ids: list[int] = []
        for sub_id, (loop, queue) in subscribers_snapshot:
            if loop.is_closed():
                dead_ids.append(sub_id)
                continue
            try:
                loop.call_soon_threadsafe(self._enqueue_for_subscriber, queue, event_record)
            except RuntimeError:
                dead_ids.append(sub_id)

        if dead_ids:
            with self._lock:
                for sub_id in dead_ids:
                    self._subscribers.pop(sub_id, None)

        return event_record

    @staticmethod
    def format_sse(event_type: str, data: dict[str, Any], *, event_id: str | None = None) -> str:
        """Encode an event dictionary into standard Server-Sent Events wire format."""
        lines: list[str] = []
        if event_id:
            lines.append(f"id: {event_id}")
        lines.append(f"event: {event_type}")
        encoded = json.dumps(data, ensure_ascii=False, default=str)
        for data_line in encoded.splitlines() or ["{}"]:
            lines.append(f"data: {data_line}")
        return "\n".join(lines) + "\n\n"

    async def subscribe(
        self,
        *,
        heartbeat_sec: float = 15.0,
        max_events: int | None = None,
        include_connected: bool = True,
        last_event_id: str | None = None,
    ) -> AsyncIterator[str]:
        """Async generator yielding SSE-formatted chunks with periodic `event: ping` heartbeats."""
        loop = asyncio.get_running_loop()
        queue: asyncio.Queue[dict[str, Any] | None] = asyncio.Queue(maxsize=self._queue_maxsize)
        replay_records: list[dict[str, Any]] = []
        evicted: list[tuple[asyncio.AbstractEventLoop, asyncio.Queue[dict[str, Any] | None]]] = []
        with self._lock:
            if self._closed:
                return
            while len(self._subscribers) >= self._max_subscribers:
                oldest_id = next(iter(self._subscribers))
                evicted.append(self._subscribers.pop(oldest_id))
            sub_id = self._next_sub_id
            self._next_sub_id += 1
            self._subscribers[sub_id] = (loop, queue)
            if last_event_id and str(last_event_id).strip().isdigit():
                last_seq = int(str(last_event_id).strip())
                replay_records = [
                    rec for rec in self._history if str(rec.get("id", "")).isdigit() and int(rec["id"]) > last_seq
                ]

        for ev_loop, ev_queue in evicted:
            if not ev_loop.is_closed():
                try:
                    ev_loop.call_soon_threadsafe(self._enqueue_for_subscriber, ev_queue, None)
                except RuntimeError:
                    pass

        delivered = 0
        eff_heartbeat = max(0.05, float(heartbeat_sec))
        try:
            if include_connected:
                yield self.format_sse("connected", {"ok": True, "timestamp": _now_iso()})
            for rec in replay_records:
                if max_events is not None and delivered >= max_events:
                    return
                delivered += 1
                yield self.format_sse(rec["type"], rec["data"], event_id=rec["id"])
            while True:
                if max_events is not None and delivered >= max_events:
                    break
                try:
                    record = await asyncio.wait_for(queue.get(), timeout=eff_heartbeat)
                    if record is None:
                        break
                    delivered += 1
                    yield self.format_sse(
                        record["type"],
                        record["data"],
                        event_id=record["id"],
                    )
                except asyncio.TimeoutError:
                    if self._closed:
                        break
                    yield self.format_sse("ping", {"timestamp": _now_iso()})
                    if max_events is not None:
                        delivered += 1
        except asyncio.CancelledError:
            raise
        finally:
            with self._lock:
                self._subscribers.pop(sub_id, None)

    def recent_events(self, limit: int = 30) -> list[dict[str, Any]]:
        with self._lock:
            items = list(self._history)
        return items[-max(1, int(limit)) :]

    def subscriber_count(self) -> int:
        with self._lock:
            return len(self._subscribers)

    def reset(self) -> None:
        with self._lock:
            self._closed = False
            self._dropped_count = 0
            self._history.clear()
            self._subscribers.clear()


event_bus = EventBus()


def publish(event_type: str, data: dict[str, Any] | None = None) -> dict[str, Any] | None:
    """Publish an event onto the global Echooooo SSE bus."""
    return event_bus.publish(event_type, data)


async def subscribe(
    *,
    heartbeat_sec: float = 15.0,
    max_events: int | None = None,
    include_connected: bool = True,
    last_event_id: str | None = None,
) -> AsyncIterator[str]:
    """Subscribe to the global Echooooo SSE bus."""
    async for chunk in event_bus.subscribe(
        heartbeat_sec=heartbeat_sec,
        max_events=max_events,
        include_connected=include_connected,
        last_event_id=last_event_id,
    ):
        yield chunk
