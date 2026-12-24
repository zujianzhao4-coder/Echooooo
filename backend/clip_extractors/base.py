"""Shared primitives for zero-config clip extractors.

Only standard library + existing httpx usage; no new third-party dependencies.
"""

from __future__ import annotations

import copy
import threading
import time
from dataclasses import asdict, dataclass, field
from enum import Enum
from typing import Any, Callable


class ClipErrorCode(str, Enum):
    """Structured clip extraction failure codes exposed to the client metadata."""

    NOT_FOUND = "not_found"
    THROTTLED = "throttled"
    NEEDS_HUMAN = "needs_human"
    NEEDS_HUMAN_TIMEOUT = "needs_human_timeout"
    NETWORK = "network"
    NO_MEDIA = "no_media"
    EXTRACT_FAILED = "extract_failed"

    def __str__(self) -> str:  # pragma: no cover - trivial
        return self.value


_CLIP_ERROR_MESSAGES: dict[str, str] = {
    ClipErrorCode.NOT_FOUND.value: "这条抖音已被删除，或作者设成了私密。",
    ClipErrorCode.THROTTLED.value: "抖音暂时限制了访问，请半分钟后点击「重试」。",
    ClipErrorCode.NEEDS_HUMAN.value: "这条内容需要你在窗口中完成一次确认，通过后会自动继续。",
    ClipErrorCode.NEEDS_HUMAN_TIMEOUT.value: "确认已超时，请点击「重试」再试一次。",
    ClipErrorCode.NETWORK.value: "暂时连不上目标站点，检查网络后点击「重试」。",
    ClipErrorCode.NO_MEDIA.value: "这条内容没有可提取的声音或文字。",
    ClipErrorCode.EXTRACT_FAILED.value: "暂时无法提取这条内容，请稍后点击「重试」。",
}


def clip_error_message(code: str | ClipErrorCode) -> str:
    """Map a structured error code to a jargon-free Chinese user-facing message."""
    key = code.value if isinstance(code, ClipErrorCode) else str(code or "").strip().lower()
    return _CLIP_ERROR_MESSAGES.get(key, _CLIP_ERROR_MESSAGES[ClipErrorCode.EXTRACT_FAILED.value])


class StructuredClipError(RuntimeError):
    """Extraction error carrying a stable code for metadata plus a private diagnostic detail.

    ``message`` is the only field safe to show to end users; ``detail`` must stay in
    background logs and never be displayed in client cards or API error fields.
    """

    def __init__(
        self,
        code: str | ClipErrorCode,
        message: str = "",
        detail: str = "",
    ) -> None:
        self.code = code.value if isinstance(code, ClipErrorCode) else str(code or ClipErrorCode.EXTRACT_FAILED.value)
        self.message = (message or "").strip() or clip_error_message(self.code)
        self.detail = str(detail or "").strip()
        super().__init__(self.message)


@dataclass
class ClipMetaResult:
    """Normalized metadata + content payload returned by extractor implementations."""

    title: str
    author: str = ""
    platform: str = ""
    source_url: str = ""
    duration_sec: float = 0.0
    status: str = "done"
    transcript: str = ""
    track: str = ""
    asr_engine: str | None = None
    asr_model: str | None = None
    cover_url: str = ""
    publish_date: str = ""
    description: str = ""
    tags: list[str] = field(default_factory=list)
    note: str = ""
    text_quality: str = ""
    image_count: int = 0

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


class TokenBucket:
    """Thread-safe token bucket limiter (default Douyin: 1.0 req/s, burst 6)."""

    def __init__(
        self,
        rate: float = 1.0,
        burst: float = 6.0,
        *,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self.rate = max(0.001, float(rate))
        self.burst = max(1.0, float(burst))
        self._clock = clock or time.monotonic
        self._tokens = self.burst
        self._last = self._clock()
        self._lock = threading.Lock()

    def _refill_locked(self) -> None:
        now = self._clock()
        elapsed = max(0.0, now - self._last)
        self._last = now
        self._tokens = min(self.burst, self._tokens + elapsed * self.rate)

    def try_acquire(self, tokens: float = 1.0) -> bool:
        need = float(tokens)
        with self._lock:
            self._refill_locked()
            if self._tokens >= need:
                self._tokens -= need
                return True
            return False

    def acquire(self, tokens: float = 1.0, *, max_wait_sec: float = 60.0) -> bool:
        """Block until ``tokens`` are available; returns False when the wait expires."""
        need = float(tokens)
        deadline = time.monotonic() + max_wait_sec
        while True:
            with self._lock:
                self._refill_locked()
                if self._tokens >= need:
                    self._tokens -= need
                    return True
                wait_for = (need - self._tokens) / self.rate
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return False
            time.sleep(max(0.001, min(wait_for, remaining, 1.0)))

    def reset(self) -> None:
        with self._lock:
            self._last = self._clock()
            self._tokens = self.burst

    @property
    def available_tokens(self) -> float:
        with self._lock:
            self._refill_locked()
            return self._tokens


class TTLCache:
    """Small thread-safe in-memory TTL cache for parsed video payloads."""

    def __init__(
        self,
        default_ttl_sec: float = 600.0,
        *,
        clock: Callable[[], float] | None = None,
        max_entries: int = 512,
    ) -> None:
        self.default_ttl_sec = float(default_ttl_sec)
        self.max_entries = max(1, int(max_entries))
        self._clock = clock or time.monotonic
        self._items: dict[str, tuple[float, Any]] = {}
        self._lock = threading.Lock()

    def get(self, key: str) -> Any | None:
        now = self._clock()
        with self._lock:
            entry = self._items.get(key)
            if entry is None:
                return None
            expires_at, value = entry
            if expires_at <= now:
                self._items.pop(key, None)
                return None
            return copy.deepcopy(value)

    def set(self, key: str, value: Any, ttl_sec: float | None = None) -> None:
        ttl = self.default_ttl_sec if ttl_sec is None else float(ttl_sec)
        now = self._clock()
        with self._lock:
            # 清理过期条目，并在写入新 key 前按最早过期时间淘汰，避免内存无限增长。
            expired = [k for k, (expires_at, _v) in self._items.items() if expires_at <= now]
            for old_key in expired:
                self._items.pop(old_key, None)
            if key not in self._items and len(self._items) >= self.max_entries:
                oldest_key = min(self._items, key=lambda k: self._items[k][0])
                self._items.pop(oldest_key, None)
            self._items[key] = (now + max(0.0, ttl), copy.deepcopy(value))

    def delete(self, key: str) -> None:
        with self._lock:
            self._items.pop(key, None)

    def clear(self) -> None:
        with self._lock:
            self._items.clear()

    def __len__(self) -> int:
        with self._lock:
            return len(self._items)


def extract_balanced_json_object(text: str, start_idx: int) -> str | None:
    """Extract a balanced ``{...}`` JSON object starting at ``start_idx`` (string-aware)."""
    if start_idx < 0 or start_idx >= len(text) or text[start_idx] != "{":
        return None
    depth = 0
    in_str = False
    escape = False
    for idx in range(start_idx, len(text)):
        ch = text[idx]
        if in_str:
            if escape:
                escape = False
            elif ch == "\\":
                escape = True
            elif ch == '"':
                in_str = False
            continue
        if ch == '"':
            in_str = True
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[start_idx : idx + 1]
    return None
