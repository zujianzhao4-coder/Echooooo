"""Wave 2A tests: zero-config Douyin SSR extraction + native WebView bridge protocol."""

from __future__ import annotations

import ast
import json
import re
import sys
import threading
import time
from pathlib import Path
from typing import Any, Callable

import httpx
import pytest
from fastapi.testclient import TestClient

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from backend import asr, config, event_bus, server, storage, video_clip, video_clipper  # noqa: E402
from backend.clip_extractors import (  # noqa: E402
    ClipErrorCode,
    StructuredClipError,
    TokenBucket,
    douyin,
    webview_bridge,
)
from backend.clip_extractors.base import TTLCache, _CLIP_ERROR_MESSAGES, clip_error_message  # noqa: E402

REAL_AWEME_ID = "7721395984437218575"
REAL_DESC = "GPT-6.3 Astra 能代替视频模型吗？ #ai新星计划 #抖音前沿科技首发计划 #抖音精选app #Codex #Astra"
REAL_AUTHOR = "一只桌子"
SHARE_VIDEO_URL = f"https://www.iesdouyin.com/share/video/{REAL_AWEME_ID}/"


# ---------------------------------------------------------------------------
# Fixtures / helpers
# ---------------------------------------------------------------------------


@pytest.fixture()
def dy_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, Path]:
    data_dir = tmp_path / "data"
    obsidian = tmp_path / "Obsidian" / "Echooooo"
    notebooklm = tmp_path / "NotebookLM"
    sync_dir = tmp_path / "CloudSync"
    for p in (data_dir, obsidian, notebooklm, sync_dir):
        p.mkdir(parents=True, exist_ok=True)

    monkeypatch.setenv("ECHOBEAN_DATA_DIR", str(data_dir))
    monkeypatch.setenv("ECHOBEAN_CONFIG", str(data_dir / "config.json"))
    monkeypatch.setenv("ECHOBEAN_LOG_DIR", str(tmp_path / "logs"))
    monkeypatch.setenv("ECHOBEAN_PORT", "18770")
    monkeypatch.setenv("ECHOBEAN_DISABLE_BONJOUR", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_DSH", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_RCLONE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_LOCAL_LLM_PROBE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_AUTO_SUMMARIZE", "1")
    monkeypatch.setenv("ECHOBEAN_CLOUD_STORAGE_DIR", str(tmp_path / "EmptyCloud"))
    # Avoid real DNS in unit tests; literal file/private URL checks remain active.
    monkeypatch.setenv("ECHOBEAN_ALLOW_PRIVATE_CLIP_URLS", "1")
    monkeypatch.delenv("ECHOBEAN_WEBVIEW_ACK_TIMEOUT_SEC", raising=False)
    monkeypatch.delenv("ECHOBEAN_WEBVIEW_NO_CLIENT_BACKOFF_SEC", raising=False)
    monkeypatch.delenv("ECHOBEAN_WEBVIEW_TIMEOUT_SEC", raising=False)

    douyin.reset_douyin_state()
    monkeypatch.setattr(douyin, "_RATE_LIMITER", TokenBucket(rate=10000.0, burst=100.0))
    monkeypatch.setattr(douyin, "THROTTLE_COOLDOWN_SEC", 0.05)
    webview_bridge.reset_bridge()
    event_bus.event_bus.reset()

    env = {
        "tmp": tmp_path,
        "data": data_dir,
        "obsidian": obsidian,
        "notebooklm": notebooklm,
        "sync": sync_dir,
        "logs": tmp_path / "logs",
    }
    yield env
    douyin.reset_douyin_state()
    webview_bridge.reset_bridge()
    event_bus.event_bus.reset()


def _configure_client(client: TestClient, env: dict[str, Path]) -> None:
    resp = client.post(
        "/api/config",
        json={
            "obsidian_vault_dir": str(env["obsidian"]),
            "notebooklm_dir": str(env["notebooklm"]),
            "sync_dirs": [str(env["sync"])],
            "llm_provider": "offline",
        },
    )
    assert resp.status_code == 200, resp.text


class _FakeResp:
    def __init__(
        self,
        url: str,
        status_code: int = 200,
        headers: dict[str, str] | None = None,
        body: bytes | str = b"",
    ) -> None:
        self.url = url
        self.status_code = status_code
        self.headers = {str(k).lower(): str(v) for k, v in (headers or {}).items()}
        self._body = body if isinstance(body, bytes) else str(body).encode("utf-8")
        self.text = self._body.decode("utf-8", errors="replace")
        self.encoding = "utf-8"

    def __enter__(self) -> "_FakeResp":
        return self

    def __exit__(self, *_args: Any) -> bool:
        return False

    def iter_bytes(self, chunk_size: int | None = None):
        step = int(chunk_size or len(self._body) or 1)
        for i in range(0, len(self._body), step):
            yield self._body[i : i + step]

    def raise_for_status(self) -> None:
        if self.status_code >= 400:
            req = httpx.Request("GET", self.url)
            resp = httpx.Response(self.status_code, request=req)
            raise httpx.HTTPStatusError(f"HTTP {self.status_code}", request=req, response=resp)


def _install_fake_http(
    monkeypatch: pytest.MonkeyPatch,
    router: Callable[[str, dict[str, str]], _FakeResp],
) -> dict[str, list[dict[str, Any]]]:
    records: dict[str, list[dict[str, Any]]] = {"requests": [], "client_headers": []}

    class _FakeClient:
        def __init__(self, *_args: Any, **kwargs: Any) -> None:
            if kwargs.get("follow_redirects") is not False:
                raise AssertionError("clip extractor must disable automatic redirects for SSRF safety")
            self.headers = dict(kwargs.get("headers") or {})
            records["client_headers"].append(self.headers)

        def __enter__(self) -> "_FakeClient":
            return self

        def __exit__(self, *_args: Any) -> bool:
            return False

        def _dispatch(self, method: str, url: str) -> _FakeResp:
            records["requests"].append({"method": method, "url": url, "headers": dict(self.headers)})
            return router(url, self.headers)

        def get(self, url: str, **_kwargs: Any) -> _FakeResp:
            return self._dispatch("GET", url)

        def stream(self, method: str, url: str, **_kwargs: Any) -> _FakeResp:
            return self._dispatch(method, url)

    monkeypatch.setattr(video_clipper.httpx, "Client", _FakeClient)
    return records


def _install_mock_asr(
    monkeypatch: pytest.MonkeyPatch,
    *,
    text: str = "这是本地语音转写正文。",
    duration_sec: float = 283.4,
) -> list[dict[str, Any]]:
    calls: list[dict[str, Any]] = []

    def _fake_transcribe(audio_path: Any, *, cfg: Any = None, duration_sec: float = 0.0, **_kwargs: Any) -> dict[str, Any]:
        p = Path(audio_path)
        calls.append({"path": str(p), "size": p.stat().st_size if p.is_file() else 0, "duration_sec": duration_sec})
        return {
            "text": text,
            "engine": "mock-sensevoice",
            "model": "sensevoice-small",
            "duration_sec": duration_sec,
        }

    monkeypatch.setattr(asr, "transcribe_audio", _fake_transcribe)
    return calls


def _build_item(
    *,
    aweme_id: str = REAL_AWEME_ID,
    desc: str = REAL_DESC,
    author: str = REAL_AUTHOR,
    duration_ms: int = 283434,
    aweme_type: int = 4,
    play_url: str = "https://aweme.snssdk.com/aweme/v1/playwm/?video_id=v0200test&ratio=720p&line=0",
    images: list[Any] | None = None,
) -> dict[str, Any]:
    video: dict[str, Any] = {
        "duration": duration_ms,
        "cover": {"url_list": ["https://p26-sign.douyinpic.com/cover.jpeg"]},
    }
    if play_url:
        video["play_addr"] = {"url_list": [play_url]}
        video["bit_rate"] = [
            {
                "bit_rate": 500000,
                "play_addr": {
                    "url_list": ["https://aweme.snssdk.com/aweme/v1/playwm/?video_id=v0200low&ratio=540p"]
                },
            }
        ]
    else:
        video["play_addr"] = {"url_list": []}
    item: dict[str, Any] = {
        "aweme_id": aweme_id,
        "desc": desc,
        "author": {"nickname": author},
        "create_time": 1797854400,
        "aweme_type": aweme_type,
        "video": video,
    }
    if images is not None:
        item["images"] = images
    return item


def _share_html(item: dict[str, Any] | None = None, *, filter_list: list[Any] | None = None, item_list: list[Any] | None = None) -> str:
    vir: dict[str, Any] = {
        "filter_list": filter_list or [],
        "item_list": item_list if item_list is not None else ([item] if item else []),
    }
    router = {"loaderData": {"video_(id)/page": {"videoInfoRes": vir}}}
    payload = json.dumps(router, ensure_ascii=False)
    # Real SSR pages also carry nonce="argus-csp-token"; presence alone must NOT be treated as a challenge.
    return (
        '<!doctype html><html><head><script nonce="argus-csp-token">var x=1;</script></head>'
        f"<body><script>window._ROUTER_DATA = {payload}</script></body></html>"
    )


def _challenge_html() -> str:
    return (
        '<!doctype html><html><head><script nonce="argus-csp-token">'
        "var e=\"1243\",t=\"16720\";</script></head><body>verify</body></html>"
    )


def _router_data_for(item: dict[str, Any]) -> dict[str, Any]:
    return {"loaderData": {"video_(id)/page": {"videoInfoRes": {"filter_list": [], "item_list": [item]}}}}


def _media_response(url: str) -> _FakeResp:
    return _FakeResp(url, 200, {"content-type": "video/mp4"}, body=b"\x00" * 4096)


def _wait_for(predicate: Callable[[], Any], *, timeout: float = 5.0, interval: float = 0.02) -> Any:
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        last = predicate()
        if last:
            return last
        time.sleep(interval)
    return last


def _find_webview_event(task_id: str, *, timeout: float = 5.0) -> dict[str, Any] | None:
    def _look() -> dict[str, Any] | None:
        for ev in event_bus.event_bus.recent_events(limit=200):
            if ev.get("type") != webview_bridge.EVENT_TYPE:
                continue
            data = ev.get("data") or {}
            if data.get("task_id") == task_id:
                return data
        return None

    return _wait_for(_look, timeout=timeout)


# ---------------------------------------------------------------------------
# 1. Tier 0a video SSR parse (no yt-dlp / no Playwright / no cookies)
# ---------------------------------------------------------------------------


def test_douyin_tier0_video_router_data_no_ytdlp_no_playwright(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    media_urls: list[str] = []

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "v.douyin.com" in url:
            return _FakeResp(
                url,
                302,
                {"location": f"https://www.iesdouyin.com/share/video/{REAL_AWEME_ID}/?from_ssr=1&share_sign=should_not_leak"},
            )
        if "iesdouyin.com/share/video/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_share_html(_build_item()))
        if "/aweme/v1/play" in url or "/playwm/" in url:
            media_urls.append(url)
            return _media_response(url)
        raise AssertionError(f"unexpected URL: {url}")

    records = _install_fake_http(monkeypatch, router)
    asr_calls = _install_mock_asr(monkeypatch, text="这是口播转写正文，GPT-6.3 Astra 能否代替视频模型。")

    # yt-dlp must never be touched for Douyin.
    ytdlp_calls: list[str] = []

    def _fail_ytdlp(*_args: Any, **_kwargs: Any) -> Any:
        ytdlp_calls.append("called")
        raise AssertionError("yt-dlp must be skipped for Douyin")

    monkeypatch.setattr(video_clipper, "_run_ytdlp_extraction", _fail_ytdlp)
    monkeypatch.setattr(video_clipper, "_run_ytdlp_python_extraction", _fail_ytdlp)
    real_find_binary = asr.find_binary

    def _find_binary(name: str, extra_paths: tuple[str, ...] = ()) -> str | None:
        if name == "yt-dlp":
            ytdlp_calls.append("find_binary")
        return real_find_binary(name, extra_paths)

    monkeypatch.setattr(asr, "find_binary", _find_binary)

    result = video_clip.clip_url(
        "https://v.douyin.com/mmYMBddN8Jc/",
        cfg=config.load_config(),
    )

    assert result["title"] == "GPT-6.3 Astra 能代替视频模型吗？"
    assert result["author"] == REAL_AUTHOR
    assert result["platform"] == "douyin"
    assert result["track"] == "douyin-asr"
    assert result.get("text_quality") == "full"
    assert result["duration_sec"] == pytest.approx(283.43, abs=0.05)
    assert "这是口播转写正文" in result["transcript"]
    assert result["asr_engine"] == "mock-sensevoice"
    assert result["cover_url"].startswith("https://p26-sign.douyinpic.com/")
    assert result["publish_date"] == "2026-12-21"

    assert ytdlp_calls == []
    assert len(media_urls) >= 1
    # First media candidate must be the watermark-free /play/ URL derived from /playwm/.
    assert "/aweme/v1/play/?" in media_urls[0]
    assert "/playwm/" not in media_urls[0]
    assert asr_calls and asr_calls[0]["size"] > 256

    # Short-link and SSR page requests must use the iPhone Safari UA.
    share_requests = [r for r in records["requests"] if "iesdouyin.com/share/video/" in r["url"]]
    assert share_requests
    for req in share_requests:
        assert "iPhone" in req["headers"].get("User-Agent", "")
    short_requests = [r for r in records["requests"] if "v.douyin.com" in r["url"]]
    assert short_requests
    assert "iPhone" in short_requests[0]["headers"].get("User-Agent", "")
    # Never fetch the desktop www.douyin.com page.
    assert not any("www.douyin.com" in r["url"] for r in records["requests"])
    # Parsed payload cached by aweme_id for TTL window.
    assert douyin._PARSE_CACHE.get(REAL_AWEME_ID) is not None


# ---------------------------------------------------------------------------
# 2. Image-text note -> non-empty text track
# ---------------------------------------------------------------------------


def test_douyin_image_note_returns_note_text(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    item = _build_item(
        desc="周末读书笔记：把复杂问题拆成三步。\n第二步记录证据。",
        author="笔记作者",
        aweme_type=68,
        play_url="",
        images=[
            {"url_list": ["https://p3.douyinpic.com/note1.jpg"]},
            {"url_list": ["https://p3.douyinpic.com/note2.jpg"]},
        ],
    )

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if f"/share/video/{REAL_AWEME_ID}/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_share_html(item))
        raise AssertionError(f"unexpected URL: {url}")

    records = _install_fake_http(monkeypatch, router)
    asr_calls = _install_mock_asr(monkeypatch)

    result = video_clip.clip_url(
        f"https://www.douyin.com/video/{REAL_AWEME_ID}",
        cfg=config.load_config(),
    )

    assert result["track"] == "douyin-note-text"
    assert result.get("text_quality") == "full"
    assert result["title"].startswith("周末读书笔记")
    assert result["author"] == "笔记作者"
    transcript = result["transcript"]
    assert transcript.strip()
    assert "把复杂问题拆成三步" in transcript
    assert "附图：2 张" in transcript
    assert asr_calls == []
    assert not any("/aweme/v1/play" in r["url"] for r in records["requests"])


# ---------------------------------------------------------------------------
# 3. Silent video with caption -> caption-only degradation
# ---------------------------------------------------------------------------


def test_douyin_silent_video_falls_back_to_caption_only(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    desc = "纯配乐宇航员混剪：这条视频没有口播只有文案。"
    item = _build_item(desc=desc)

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "/share/video/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_share_html(item))
        if "/aweme/v1/play" in url or "/playwm/" in url:
            return _media_response(url)
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, router)
    asr_calls = _install_mock_asr(monkeypatch, text="", duration_sec=12.0)

    result = video_clip.clip_url(
        f"https://www.douyin.com/video/{REAL_AWEME_ID}",
        cfg=config.load_config(),
    )

    assert asr_calls  # audio was actually downloaded + transcribed
    assert result["track"] == "douyin-caption-only"
    assert result.get("text_quality") == "caption_only"
    assert result["transcript"] == desc
    assert result["title"] == desc


# ---------------------------------------------------------------------------
# 4. Deleted / private item -> structured not_found, no retry, no WebView
# ---------------------------------------------------------------------------


def test_douyin_deleted_item_not_found_no_webview(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    deleted_html = _share_html(
        item_list=[],
        filter_list=[
            {
                "filter_reason": "SYSTEM_ITEM_NOT_EXIST",
                "filter_reason_code": "SYSTEM_ITEM_NOT_EXIST",
                "detail_msg": "作品已删除",
            }
        ],
    )

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=deleted_html)
        raise AssertionError(f"unexpected URL: {url}")

    records = _install_fake_http(monkeypatch, router)
    _install_mock_asr(monkeypatch)

    # Direct extractor raises structured error with exact friendly message.
    with pytest.raises(StructuredClipError) as excinfo:
        video_clip.clip_url(
            f"https://www.douyin.com/video/{REAL_AWEME_ID}",
            cfg=config.load_config(),
        )
    err = excinfo.value
    assert err.code == ClipErrorCode.NOT_FOUND.value
    assert err.message == "这条抖音已被删除，或作者设成了私密。"
    assert "SYSTEM_ITEM_NOT_EXIST" in err.detail
    assert "SYSTEM_ITEM_NOT_EXIST" not in err.message
    share_reqs = [r for r in records["requests"] if "iesdouyin.com/share/" in r["url"]]
    assert len(share_reqs) == 1, "not_found must not retry other kinds or WebView"
    assert not any(ev.get("type") == webview_bridge.EVENT_TYPE for ev in event_bus.event_bus.recent_events(limit=50))

    # Through the server API: metadata records clip_error_code=not_found and friendly error text.
    douyin.reset_douyin_state()
    event_bus.event_bus.reset()
    with TestClient(server.app) as client:
        _configure_client(client, dy_env)
        resp = client.post(
            "/api/clip",
            json={
                "url": f"https://www.douyin.com/video/{REAL_AWEME_ID}",
                "clipped_at": "2026-12-24T18:12:00+08:00",
                "sync": True,
            },
        )
        assert resp.status_code == 200, resp.text
        data = resp.json()
        assert data["status"] == "error"
        assert data["clip_error_code"] == "not_found"
        assert data["error"] == "这条抖音已被删除，或作者设成了私密。"
        for banned in ("Cookies", "cookies.txt", "Playwright", "无头浏览器", "token"):
            assert banned not in (data["error"] or "")
        task = storage.get_task(data["task_id"])
        assert task is not None
        assert (task.get("metadata") or {}).get("clip_error_code") == "not_found"


# ---------------------------------------------------------------------------
# 5. Argus challenge -> /note fallback, and full throttle -> WebView bridge
# ---------------------------------------------------------------------------


def test_douyin_argus_challenge_falls_back_to_note_kind(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    item = _build_item()

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "/share/video/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_challenge_html())
        if "/share/note/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_share_html(item))
        if "/aweme/v1/play" in url or "/playwm/" in url:
            return _media_response(url)
        return _FakeResp(url, 404, {"content-type": "text/html"}, body="not found")

    records = _install_fake_http(monkeypatch, router)
    _install_mock_asr(monkeypatch)

    result = video_clip.clip_url(
        f"https://www.douyin.com/video/{REAL_AWEME_ID}",
        cfg=config.load_config(),
    )

    assert result["track"] == "douyin-asr"
    assert result["author"] == REAL_AUTHOR
    share_urls = [r["url"] for r in records["requests"] if "iesdouyin.com/share/" in r["url"]]
    assert any("/share/video/" in u for u in share_urls)
    assert any("/share/note/" in u for u in share_urls)
    assert not any(ev.get("type") == webview_bridge.EVENT_TYPE for ev in event_bus.event_bus.recent_events(limit=50))


def test_webview_bridge_full_throttle_ack_and_result_recovery(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_challenge_html())
        if "/aweme/v1/play" in url or "/playwm/" in url:
            return _media_response(url)
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, router)
    _install_mock_asr(monkeypatch, text="通过本地窗口恢复后的口播转写。")

    with TestClient(server.app) as client:
        _configure_client(client, dy_env)
        created = client.post(
            "/api/clip",
            json={
                "url": f"https://www.douyin.com/video/{REAL_AWEME_ID}",
                "clipped_at": "2026-12-24T18:12:00+08:00",
                "sync": False,
            },
        )
        assert created.status_code == 200, created.text
        task_id = created.json()["task_id"]

        event = _find_webview_event(task_id)
        assert event is not None, "clip.webview_request SSE event was not published"
        assert set(event.keys()) >= {"task_id", "request_id", "url", "platform", "mode", "ua", "timeout_sec", "hint"}
        assert event["task_id"] == task_id
        assert event["url"] == SHARE_VIDEO_URL
        assert event["platform"] == "douyin"
        assert event["mode"] == "silent"
        assert event["ua"] == "mobile"
        assert event["timeout_sec"] == 20
        assert event["hint"] == "throttled"
        request_id = event["request_id"]
        assert webview_bridge.pending_count() == 1

        ack = client.post(
            f"/api/clip/{task_id}/webview_ack",
            json={"request_id": request_id},
        )
        assert ack.status_code == 200, ack.text
        assert ack.json().get("ok") is True
        assert ack.json().get("acked") is True

        item = _build_item()
        res = client.post(
            f"/api/clip/{task_id}/webview_result",
            json={
                "request_id": request_id,
                "status": "ok",
                "router_data": _router_data_for(item),
                "html": None,
                "media_urls": [],
                "page_title": None,
                "page_text": None,
                "error_code": None,
            },
        )
        assert res.status_code == 200, res.text
        assert res.json().get("ok") is True

        done_task = _wait_for(
            lambda: (lambda t: t if t and t.get("status") == "done" else None)(storage.get_task(task_id)),
            timeout=6.0,
        )
        assert done_task is not None, f"task did not recover via WebView: {storage.get_task(task_id)}"
        assert done_task["title"] == "GPT-6.3 Astra 能代替视频模型吗？"
        assert done_task["author"] == REAL_AUTHOR
        meta = done_task.get("metadata") or {}
        assert meta.get("track") == "douyin-asr"
        assert meta.get("clip_error_code") == ""
        assert meta.get("webview_request_id") == ""
        assert webview_bridge.pending_count() == 0


# ---------------------------------------------------------------------------
# 6. needs_human state flow -> awaiting_user -> ok / cancelled
# ---------------------------------------------------------------------------


def test_webview_needs_human_updates_metadata_and_resumes(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_challenge_html())
        if "/aweme/v1/play" in url or "/playwm/" in url:
            return _media_response(url)
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, router)
    _install_mock_asr(monkeypatch, text="用户确认后继续转写成功。")

    with TestClient(server.app) as client:
        _configure_client(client, dy_env)
        created = client.post(
            "/api/clip",
            json={
                "url": f"https://www.douyin.com/video/{REAL_AWEME_ID}",
                "clipped_at": "2026-12-24T18:13:00+08:00",
                "sync": False,
            },
        )
        task_id = created.json()["task_id"]
        event = _find_webview_event(task_id)
        assert event is not None
        assert event.get("needs_human_timeout_sec") == 300
        request_id = event["request_id"]

        ack = client.post(f"/api/clip/{task_id}/webview_ack", json={"request_id": request_id})
        assert ack.status_code == 200, ack.text

        needs_human = client.post(
            f"/api/clip/{task_id}/webview_result",
            json={"request_id": request_id, "status": "needs_human"},
        )
        assert needs_human.status_code == 200, needs_human.text
        assert needs_human.json().get("awaited") is True
        assert needs_human.json().get("status") == "needs_human"
        assert needs_human.json().get("timeout_sec") == 300

        mid_task = _wait_for(
            lambda: (lambda t: t if t and (t.get("metadata") or {}).get("stage") == "awaiting_user" else None)(
                storage.get_task(task_id)
            ),
            timeout=3.0,
        )
        assert mid_task is not None, f"stage did not become awaiting_user: {storage.get_task(task_id)}"
        mid_meta = mid_task["metadata"]
        assert mid_meta["stage"] == "awaiting_user"
        assert mid_meta["stage_label"] == "需要完成一次确认"
        assert mid_meta["clip_error_code"] == "needs_human"
        assert mid_meta["webview_request_id"] == request_id
        assert mid_meta["webview_url"] == SHARE_VIDEO_URL
        assert webview_bridge.pending_count() == 1
        assert mid_task["status"] == "processing"

        awaiting_list = client.get("/api/tasks?date=2026-12-24")
        assert awaiting_list.status_code == 200, awaiting_list.text
        awaiting_row = next(t for t in awaiting_list.json()["tasks"] if t["id"] == task_id)
        assert awaiting_row["clip_error_code"] == "needs_human"
        assert awaiting_row["webview_request_id"] == request_id
        assert awaiting_row["webview_url"] == SHARE_VIDEO_URL
        assert awaiting_row["stage"] == "awaiting_user"
        assert awaiting_row["stage_label"] == "需要完成一次确认"

        stage_events = [
            ev.get("data") or {}
            for ev in event_bus.event_bus.recent_events(limit=200)
            if ev.get("type") == "task.stage" and (ev.get("data") or {}).get("task_id") == task_id
        ]
        assert any(
            ev.get("stage") == "awaiting_user" and ev.get("webview_request_id") == request_id
            for ev in stage_events
        )

        # Second callback after user confirms in the native window resumes the same wait.
        final_res = client.post(
            f"/api/clip/{task_id}/webview_result",
            json={
                "request_id": request_id,
                "status": "ok",
                "router_data": _router_data_for(_build_item()),
            },
        )
        assert final_res.status_code == 200, final_res.text

        done_task = _wait_for(
            lambda: (lambda t: t if t and t.get("status") == "done" else None)(storage.get_task(task_id)),
            timeout=6.0,
        )
        assert done_task is not None, f"task did not finish after confirmation: {storage.get_task(task_id)}"
        done_meta = done_task.get("metadata") or {}
        assert done_meta.get("stage") == "done"
        assert done_meta.get("clip_error_code") == ""
        assert done_meta.get("webview_request_id") == ""
        assert "用户确认后继续转写成功" in done_task["transcript"]
        assert webview_bridge.pending_count() == 0


def test_webview_needs_human_then_cancelled_aborts_gracefully(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_challenge_html())
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, router)
    _install_mock_asr(monkeypatch)

    with TestClient(server.app) as client:
        _configure_client(client, dy_env)
        created = client.post(
            "/api/clip",
            json={
                "url": f"https://www.douyin.com/video/{REAL_AWEME_ID}",
                "clipped_at": "2026-12-24T18:14:00+08:00",
                "sync": False,
            },
        )
        task_id = created.json()["task_id"]
        event = _find_webview_event(task_id)
        assert event is not None
        request_id = event["request_id"]
        assert client.post(f"/api/clip/{task_id}/webview_ack", json={"request_id": request_id}).status_code == 200
        assert client.post(
            f"/api/clip/{task_id}/webview_result",
            json={"request_id": request_id, "status": "needs_human"},
        ).status_code == 200

        cancelled = client.post(
            f"/api/clip/{task_id}/webview_result",
            json={"request_id": request_id, "status": "cancelled"},
        )
        assert cancelled.status_code == 200, cancelled.text

        failed_task = _wait_for(
            lambda: (lambda t: t if t and t.get("status") == "error" else None)(storage.get_task(task_id)),
            timeout=6.0,
        )
        assert failed_task is not None, f"cancelled task did not abort: {storage.get_task(task_id)}"
        meta = failed_task.get("metadata") or {}
        assert meta.get("clip_error_code") == "extract_failed"
        assert "暂时无法提取" in (failed_task.get("error") or "")
        assert webview_bridge.pending_count() == 0


# ---------------------------------------------------------------------------
# 7. No Mac App online (no ack) -> backoff + single Tier 0a retry, no leak
# ---------------------------------------------------------------------------


def test_no_ack_backs_off_and_retries_tier0_once(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    item = _build_item()
    counts = {"video": 0}

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "/share/video/" in url:
            counts["video"] += 1
            if counts["video"] >= 2:
                return _FakeResp(url, 200, {"content-type": "text/html"}, body=_share_html(item))
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_challenge_html())
        if "/share/note/" in url or "/share/slides/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_challenge_html())
        if "/aweme/v1/play" in url or "/playwm/" in url:
            return _media_response(url)
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, router)
    _install_mock_asr(monkeypatch, text="退避重试后恢复的转写。")
    monkeypatch.setattr(webview_bridge, "ACK_TIMEOUT_SEC", 0.08)
    monkeypatch.setattr(webview_bridge, "NO_CLIENT_BACKOFF_SEC", 0.02)
    monkeypatch.setattr(douyin, "THROTTLE_COOLDOWN_SEC", 0.02)

    started = time.monotonic()
    result = video_clip.clip_url(
        f"https://www.douyin.com/video/{REAL_AWEME_ID}",
        cfg=config.load_config(),
    )
    elapsed = time.monotonic() - started

    assert result["track"] == "douyin-asr"
    assert "退避重试后恢复的转写" in result["transcript"]
    assert counts["video"] == 2
    assert elapsed < 3.0, f"no-client retry took too long: {elapsed}"
    assert webview_bridge.pending_count() == 0

    events = [
        ev
        for ev in event_bus.event_bus.recent_events(limit=200)
        if ev.get("type") == webview_bridge.EVENT_TYPE
    ]
    assert events, "expected a clip.webview_request before falling back"

    # If the single retry is also throttled, raise structured throttled error and leak nothing.
    douyin.reset_douyin_state()
    event_bus.event_bus.reset()

    def always_throttle(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_challenge_html())
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, always_throttle)
    other_id = "7721395984437299999"
    with pytest.raises(StructuredClipError) as excinfo:
        video_clip.clip_url(
            f"https://www.douyin.com/video/{other_id}",
            cfg=config.load_config(),
        )
    assert excinfo.value.code == ClipErrorCode.THROTTLED.value
    assert excinfo.value.message == "抖音暂时限制了访问，请半分钟后点击「重试」。"
    assert webview_bridge.pending_count() == 0


# ---------------------------------------------------------------------------
# 8. Share caption cleaning + /api/clip note sanitization
# ---------------------------------------------------------------------------


def test_clean_share_caption_strips_douyin_noise_tail() -> None:
    share_code = "B" + "@" + "G.VL"
    raw = f"一只桌子：GPT-6.3 Astra 能代替视频模型吗？ #... :2pm {share_code} 12/07 jpQ:/"
    assert video_clipper.clean_share_caption(raw) == "一只桌子：GPT-6.3 Astra 能代替视频模型吗？"
    payload = video_clipper.extract_share_payload(
        f"{raw} https://v.douyin.com/mmYMBddN8Jc/"
    )
    assert payload["url"] == "https://v.douyin.com/mmYMBddN8Jc/"
    assert payload["caption_title"] == "一只桌子：GPT-6.3 Astra 能代替视频模型吗？"
    assert share_code not in payload["caption_title"]
    assert "jpQ:/" not in payload["caption_title"]
    assert ":2pm" not in payload["caption_title"]
    assert "#..." not in payload["caption_title"]


def test_api_clip_cleans_note_and_accepts_raw_share_text(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    item = _build_item(
        desc="一条图文笔记正文",
        aweme_type=68,
        play_url="",
        images=[{"url_list": ["https://p3.douyinpic.com/one.jpg"]}],
    )

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "v.douyin.com" in url:
            return _FakeResp(url, 302, {"location": SHARE_VIDEO_URL})
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_share_html(item))
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, router)
    _install_mock_asr(monkeypatch)

    share_code = "B" + "@" + "G.VL"
    raw_note = f"一只桌子：GPT-6.3 Astra 能代替视频模型吗？ #... :2pm {share_code} 12/07 jpQ:/"
    raw_share_text = f"{raw_note} https://v.douyin.com/mmYMBddN8Jc/"

    with TestClient(server.app) as client:
        _configure_client(client, dy_env)
        resp = client.post(
            "/api/clip",
            json={
                "url": "https://v.douyin.com/mmYMBddN8Jc/",
                "raw_share_text": raw_share_text,
                "note": raw_note,
                "clipped_at": "2026-12-24T18:15:00+08:00",
                "sync": True,
            },
        )
        assert resp.status_code == 200, resp.text
        data = resp.json()
        assert data["ok"] is True
        assert data["status"] == "done"
        assert data["track"] == "douyin-note-text"
        task = storage.get_task(data["task_id"])
        assert task is not None
        assert task["highlight_note"] == "一只桌子：GPT-6.3 Astra 能代替视频模型吗？"
        meta = task.get("metadata") or {}
        assert meta.get("raw_share_text") == raw_share_text
        assert meta.get("caption_title") == "一只桌子：GPT-6.3 Astra 能代替视频模型吗？"

        # GET /api/tasks must serialize the five clip fields the macOS client reads.
        listed = client.get("/api/tasks?date=2026-12-24")
        assert listed.status_code == 200, listed.text
        rows = listed.json()["tasks"]
        row = next(t for t in rows if t["id"] == data["task_id"])
        assert row["track"] == "douyin-note-text"
        assert row["text_quality"] == "full"
        assert row["clip_error_code"] == ""
        assert row["webview_request_id"] == ""
        assert row["webview_url"] == ""




# ---------------------------------------------------------------------------
# 10. Wave 3B regressions: timeout code, two-phase ack, guards, cleanup
# ---------------------------------------------------------------------------


def test_webview_needs_human_timeout_returns_independent_error_code(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    assert webview_bridge.NEEDS_HUMAN_TIMEOUT_SEC == 300
    monkeypatch.setattr(webview_bridge, "NEEDS_HUMAN_TIMEOUT_SEC", 0.12)

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_challenge_html())
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, router)
    _install_mock_asr(monkeypatch)

    with TestClient(server.app) as client:
        _configure_client(client, dy_env)
        created = client.post(
            "/api/clip",
            json={
                "url": f"https://www.douyin.com/video/{REAL_AWEME_ID}",
                "clipped_at": "2026-12-24T18:20:00+08:00",
                "sync": False,
            },
        )
        assert created.status_code == 200, created.text
        task_id = created.json()["task_id"]
        event = _find_webview_event(task_id)
        assert event is not None
        request_id = event["request_id"]
        assert client.post(f"/api/clip/{task_id}/webview_ack", json={"request_id": request_id, "phase": "running"}).status_code == 200
        nh = client.post(
            f"/api/clip/{task_id}/webview_result",
            json={"request_id": request_id, "status": "needs_human"},
        )
        assert nh.status_code == 200, nh.text

        failed_task = _wait_for(
            lambda: (lambda t: t if t and t.get("status") == "error" else None)(storage.get_task(task_id)),
            timeout=6.0,
        )
        assert failed_task is not None, f"task did not time out: {storage.get_task(task_id)}"
        assert (failed_task.get("metadata") or {}).get("clip_error_code") == ClipErrorCode.NEEDS_HUMAN_TIMEOUT.value
        assert failed_task.get("error") == "确认已超时，请点击「重试」再试一次。"
        assert ClipErrorCode.NEEDS_HUMAN_TIMEOUT.value != ClipErrorCode.THROTTLED.value
        assert webview_bridge.pending_count() == 0


def test_webview_bridge_queued_then_running_ack_deadlines(dy_env: dict[str, Path]) -> None:
    bridge = webview_bridge.WebViewBridge()
    out: dict[str, Any] = {}

    def worker() -> None:
        out["res"] = bridge.request(
            "task_q",
            "https://www.iesdouyin.com/share/video/7721395984437218575/",
            platform="douyin",
            timeout_sec=0.1,
            ack_timeout_sec=0.5,
        )

    thread = threading.Thread(target=worker)
    thread.start()
    request_id = _wait_for(lambda: (bridge.pending_request_ids() or [None])[0], timeout=2.0)
    assert request_id is not None

    queued = bridge.ack("task_q", request_id, phase="queued")
    assert queued.get("ok") is True and queued.get("phase") == "queued"
    req = bridge._pending[request_id]
    queued_deadline = req.deadline
    assert req.phase == "queued"
    assert queued_deadline - time.monotonic() > 50.0

    # 超过原始 ack/result 超时后仍保持等待，证明 queued 不会提前判超时。
    time.sleep(0.15)
    assert thread.is_alive()
    assert bridge.pending_count() == 1

    running = bridge.ack("task_q", request_id, phase="running")
    assert running.get("ok") is True and running.get("phase") == "running"
    req = bridge._pending[request_id]
    running_remaining = req.deadline - time.monotonic()
    assert 9.0 < running_remaining < 11.0
    assert req.deadline < queued_deadline

    done = bridge.submit_result("task_q", {"request_id": request_id, "status": "ok", "page_text": "done"})
    assert done.get("ok") is True
    thread.join(2.0)
    assert not thread.is_alive()
    assert out["res"]["outcome"] == "ok"
    assert bridge.pending_count() == 0
    assert bridge.ack("task_q", request_id, phase="bogus").get("ok") is False


def test_webview_bridge_awaiting_user_not_shortened_or_extended(dy_env: dict[str, Path]) -> None:
    bridge = webview_bridge.WebViewBridge()
    callbacks: list[str] = []
    out: dict[str, Any] = {}

    def on_status(req: webview_bridge.PendingWebViewRequest, _payload: dict[str, Any]) -> None:
        callbacks.append(req.request_id)

    def worker() -> None:
        out["res"] = bridge.request(
            "task_a",
            "https://www.iesdouyin.com/share/video/7721395984437218575/",
            platform="douyin",
            timeout_sec=0.05,
            ack_timeout_sec=0.5,
            status_callback=on_status,
        )

    thread = threading.Thread(target=worker)
    thread.start()
    request_id = _wait_for(lambda: (bridge.pending_request_ids() or [None])[0], timeout=2.0)
    assert request_id is not None
    assert bridge.ack("task_a", request_id, phase="queued").get("phase") == "queued"

    first = bridge.submit_result("task_a", {"request_id": request_id, "status": "needs_human"})
    assert first.get("ok") is True and first.get("awaited") is True
    assert first.get("timeout_sec") == 300
    req = bridge._pending[request_id]
    initial_deadline = req.deadline
    assert req.phase == "awaiting_user"
    assert initial_deadline - time.monotonic() > 290.0
    assert callbacks == [request_id]

    late_running = bridge.ack("task_a", request_id, phase="running")
    assert late_running.get("ok") is True
    assert late_running.get("phase") == "awaiting_user"
    assert abs(bridge._pending[request_id].deadline - initial_deadline) < 1e-6

    late_queued = bridge.ack("task_a", request_id, phase="queued")
    assert late_queued.get("ok") is True
    assert abs(bridge._pending[request_id].deadline - initial_deadline) < 1e-6

    time.sleep(0.02)
    duplicate = bridge.submit_result("task_a", {"request_id": request_id, "status": "needs_human"})
    assert duplicate.get("ok") is True
    assert duplicate.get("duplicate") is True
    assert abs(bridge._pending[request_id].deadline - initial_deadline) < 1e-6
    assert callbacks == [request_id]

    final = bridge.submit_result("task_a", {"request_id": request_id, "status": "ok"})
    assert final.get("ok") is True
    thread.join(2.0)
    assert not thread.is_alive()
    assert out["res"]["outcome"] == "ok"
    assert bridge.pending_count() == 0


def test_webview_bridge_shutdown_and_reset_wake_waiters(dy_env: dict[str, Path]) -> None:
    bridge = webview_bridge.WebViewBridge()
    out: dict[str, Any] = {}

    def worker() -> None:
        out["res"] = bridge.request(
            "task_s",
            "https://www.iesdouyin.com/share/video/7721395984437218575/",
            platform="douyin",
            timeout_sec=30.0,
            ack_timeout_sec=30.0,
        )

    thread = threading.Thread(target=worker)
    thread.start()
    assert _wait_for(lambda: bridge.pending_count() == 1, timeout=2.0)
    started = time.monotonic()
    bridge.shutdown()
    thread.join(1.0)
    assert not thread.is_alive()
    assert time.monotonic() - started < 0.8
    assert out["res"]["outcome"] == "cancelled"
    assert bridge.pending_count() == 0

    out2: dict[str, Any] = {}

    def worker2() -> None:
        out2["res"] = webview_bridge.request_webview(
            "task_r",
            "https://www.iesdouyin.com/share/video/7721395984437218575/",
            platform="douyin",
            timeout_sec=30.0,
            ack_timeout_sec=30.0,
        )

    thread2 = threading.Thread(target=worker2)
    thread2.start()
    assert _wait_for(lambda: webview_bridge.pending_count() == 1, timeout=2.0)
    started = time.monotonic()
    webview_bridge.reset_bridge()
    thread2.join(1.0)
    assert not thread2.is_alive()
    assert time.monotonic() - started < 0.8
    assert out2["res"]["outcome"] == "cancelled"
    assert webview_bridge.pending_count() == 0


def test_webview_callback_body_limit_and_loopback_guard(dy_env: dict[str, Path]) -> None:
    huge = b'{"request_id":"x","status":"failed","html":"' + b"a" * (8 * 1024 * 1024) + b'"}'
    with TestClient(server.app) as client:
        _configure_client(client, dy_env)
        for path in ("/api/clip/t1/webview_ack", "/api/clip/t1/webview_result"):
            resp = client.post(path, content=huge)
            assert resp.status_code == 413, (path, resp.status_code, resp.text[:200])

    with TestClient(server.app, client=("203.0.113.7", 54321)) as remote:
        _configure_client(remote, dy_env)
        ack_resp = remote.post("/api/clip/t1/webview_ack", json={"request_id": "x"})
        assert ack_resp.status_code == 403, ack_resp.text
        res_resp = remote.post("/api/clip/t1/webview_result", json={"request_id": "x", "status": "failed"})
        assert res_resp.status_code == 403, res_resp.text


def test_douyin_unknown_filter_reason_with_filter_list_is_not_found(dy_env: dict[str, Path]) -> None:
    router = {
        "loaderData": {
            "video_(id)/page": {
                "videoInfoRes": {
                    "item_list": [],
                    "filter_list": [{"aweme_id": "7721395984437218575", "filter_reason": "BRAND_NEW_REASON"}],
                }
            }
        }
    }
    with pytest.raises(StructuredClipError) as excinfo:
        douyin.parse_douyin_router_data(router, "7721395984437218575")
    assert excinfo.value.code == ClipErrorCode.NOT_FOUND.value
    assert excinfo.value.message == clip_error_message(ClipErrorCode.NOT_FOUND)

    empty_router = {
        "loaderData": {
            "video_(id)/page": {"videoInfoRes": {"item_list": [], "filter_list": []}}
        }
    }
    with pytest.raises(StructuredClipError) as empty_exc:
        douyin.parse_douyin_router_data(empty_router, "7721395984437218575")
    assert empty_exc.value.code == ClipErrorCode.THROTTLED.value


def test_douyin_short_link_redirect_loop_is_bounded_and_redacted(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    short_url = "https://v.douyin.com/loop/?token=loopquerysecret"

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        return _FakeResp(url, 302, {"location": short_url})

    records = _install_fake_http(monkeypatch, router)
    with pytest.raises(StructuredClipError) as excinfo:
        douyin.resolve_douyin_short_url(short_url, timeout=0.1)
    assert excinfo.value.code == ClipErrorCode.EXTRACT_FAILED.value
    hits = [r for r in records["requests"] if "/loop/" in r["url"]]
    assert len(hits) == video_clipper._MAX_REDIRECT_HOPS + 1
    assert "loopquerysecret" not in excinfo.value.detail
    assert "?token" not in excinfo.value.detail


def test_xiaohongshu_login_wall_falls_back_to_webview_bridge(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(video_clipper, "validate_clip_url", lambda *args, **kwargs: None)
    monkeypatch.setattr(
        video_clipper,
        "_safe_http_get",
        lambda *args, **kwargs: (
            "https://www.xiaohongshu.com/explore/xhs123",
            "text/html",
            "<html><body>扫码登录 请登录后查看</body></html>",
            200,
        ),
    )
    task_id = "task_xhs_webview"

    def responder() -> None:
        event = _find_webview_event(task_id, timeout=3.0)
        if not event:
            return
        request_id = event["request_id"]
        webview_bridge.ack_webview_request(task_id, request_id, phase="running")
        webview_bridge.submit_webview_result(
            task_id,
            {
                "request_id": request_id,
                "status": "ok",
                "html": "",
                "media_urls": [],
                "page_title": "窗口里的标题",
                "page_text": "这是通过本地窗口读取的小红书正文。",
                "error_code": None,
            },
        )

    thread = threading.Thread(target=responder, daemon=True)
    thread.start()
    result = video_clipper._extract_xiaohongshu(
        "https://www.xiaohongshu.com/explore/xhs123",
        canonical_url="https://www.xiaohongshu.com/explore/xhs123",
        note="",
        cfg=config.load_config(),
        caption_title="",
        caption_author="",
        task_id=task_id,
    )
    thread.join(3.0)
    assert result["platform"] == "xiaohongshu"
    assert result["track"] == "note-text"
    assert result["title"] == "窗口里的标题"
    assert "这是通过本地窗口读取的小红书正文。" in result["transcript"]
    event = _find_webview_event(task_id)
    assert event is not None
    assert event["platform"] == "xiaohongshu"
    assert event["mode"] == "silent"
    assert event["ua"] == "desktop"
    assert event["hint"] == "login_wall"
    assert webview_bridge.pending_count() == 0


def test_api_clip_explicit_url_wins_over_raw_share_text(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    item = _build_item(
        desc="一条图文笔记正文",
        aweme_type=68,
        play_url="",
        images=[{"url_list": ["https://p3.douyinpic.com/one.jpg"]}],
    )
    requested: list[str] = []

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        requested.append(url)
        if "v.douyin.com/EXPLICIT/" in url:
            return _FakeResp(url, 302, {"location": SHARE_VIDEO_URL})
        if "v.douyin.com/OTHER/" in url:
            raise AssertionError("raw_share_text URL must not be fetched when explicit url is provided")
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_share_html(item))
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, router)
    _install_mock_asr(monkeypatch)
    raw_share_text = "一只桌子：分享配文 https://v.douyin.com/OTHER/"

    with TestClient(server.app) as client:
        _configure_client(client, dy_env)
        resp = client.post(
            "/api/clip",
            json={
                "url": "https://v.douyin.com/EXPLICIT/",
                "raw_share_text": raw_share_text,
                "note": "一只桌子：分享配文",
                "clipped_at": "2026-12-24T18:21:00+08:00",
                "sync": True,
            },
        )
        assert resp.status_code == 200, resp.text
        data = resp.json()
        assert data["ok"] is True
        assert data["track"] == "douyin-note-text"
        task = storage.get_task(data["task_id"])
        assert task is not None
        meta = task.get("metadata") or {}
        assert meta.get("raw_share_text") == raw_share_text
        assert any("v.douyin.com/EXPLICIT/" in u for u in requested)
        assert not any("v.douyin.com/OTHER/" in u for u in requested)


def test_douyin_error_log_redacts_url_and_never_logs_raw_share_text(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    deleted_html = _share_html(
        filter_list=[{"aweme_id": REAL_AWEME_ID, "filter_reason": "SYSTEM_ITEM_NOT_EXIST"}],
        item_list=[],
    )

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "v.douyin.com/SECRET/" in url:
            return _FakeResp(url, 302, {"location": SHARE_VIDEO_URL})
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=deleted_html)
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, router)
    private_caption = "用户私密分享文案-不应进入日志"
    raw_share_text = f"{private_caption} https://v.douyin.com/SECRET/?token=logquerysecret"

    with TestClient(server.app) as client:
        _configure_client(client, dy_env)
        resp = client.post(
            "/api/clip",
            json={
                "url": "https://v.douyin.com/SECRET/?token=logquerysecret",
                "raw_share_text": raw_share_text,
                "note": private_caption,
                "clipped_at": "2026-12-24T18:22:00+08:00",
                "sync": True,
            },
        )
        assert resp.status_code == 200, resp.text
        assert resp.json()["clip_error_code"] == "not_found"

    log_path = dy_env["logs"] / "backend.log"
    log_text = log_path.read_text(encoding="utf-8") if log_path.is_file() else ""
    assert private_caption not in log_text
    assert "logquerysecret" not in log_text
    assert "token=***" in log_text or "token=%2A%2A%2A" in log_text


def test_douyin_throttled_video_only_probes_note_once(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_challenge_html())
        raise AssertionError(f"unexpected URL: {url}")

    records = _install_fake_http(monkeypatch, router)
    parsed, throttled_any, last_error = douyin._tier0_attempt(REAL_AWEME_ID, "video", None)
    assert parsed is None
    assert throttled_any is True
    assert last_error is not None and last_error.code == ClipErrorCode.THROTTLED.value
    share_urls = [r["url"] for r in records["requests"] if "iesdouyin.com/share/" in r["url"]]
    assert len(share_urls) == 2
    assert any("/share/video/" in u for u in share_urls)
    assert any("/share/note/" in u for u in share_urls)
    assert not any("/share/slides/" in u for u in share_urls)
    assert douyin._cooldown_remaining() > 0


def test_douyin_progress_emits_45_before_download_and_never_regresses(
    dy_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    item = _build_item()

    def router(url: str, _headers: dict[str, str]) -> _FakeResp:
        if "iesdouyin.com/share/" in url:
            return _FakeResp(url, 200, {"content-type": "text/html"}, body=_share_html(item))
        if "/aweme/v1/play" in url or "/playwm/" in url:
            return _media_response(url)
        raise AssertionError(f"unexpected URL: {url}")

    _install_fake_http(monkeypatch, router)
    _install_mock_asr(monkeypatch, text="进度顺序测试转写。")
    events: list[tuple[str, int]] = []

    def progress_cb(stage: str, _label: str, pct: int, _extra: dict[str, Any] | None) -> None:
        events.append((stage, pct))

    result = douyin.extract_douyin_url(
        f"https://www.douyin.com/video/{REAL_AWEME_ID}",
        cfg=config.load_config(),
        progress_cb=progress_cb,
    )
    assert result["track"] == "douyin-asr"
    idx45 = [i for i, (stage, pct) in enumerate(events) if stage == "fetching_metadata" and pct == 45]
    assert len(idx45) == 1, events
    idx50 = [i for i, (_stage, pct) in enumerate(events) if pct == 50]
    idx70 = [i for i, (_stage, pct) in enumerate(events) if pct == 70]
    assert idx50 and idx70
    assert idx45[0] < idx50[0] < idx70[0]
    assert all(pct <= 70 for _stage, pct in events[idx70[0] + 1 :])
    assert not any(
        stage == "fetching_metadata" and pct == 45 for stage, pct in events[idx70[0] + 1 :]
    )


def test_token_bucket_and_ttl_cache_bounds(dy_env: dict[str, Path]) -> None:
    now = [0.0]
    bucket = TokenBucket(rate=1.0, burst=1.0, clock=lambda: now[0])
    assert bucket.acquire() is True
    assert bucket.acquire(max_wait_sec=0.01) is False

    ttl_cache = TTLCache(default_ttl_sec=5.0, clock=lambda: now[0], max_entries=2)
    ttl_cache.set("a", {"v": 1})
    now[0] = 6.0
    ttl_cache.set("b", 2)
    assert ttl_cache.get("a") is None
    assert len(ttl_cache) == 1
    ttl_cache.set("c", 3)
    ttl_cache.set("d", 4)
    assert len(ttl_cache) == 2


# ---------------------------------------------------------------------------
# 9. Copy compliance: no engineering jargon in user-facing error copy
# ---------------------------------------------------------------------------

_BANNED_JARGON = ("Cookies", "cookies.txt", "Playwright", "无头浏览器", "风控", "签名", "token")


def test_user_facing_error_copy_has_no_engineering_jargon() -> None:
    # 9A. All structured error messages.
    for code in ClipErrorCode:
        msg = clip_error_message(code)
        assert msg and len(msg) <= 40
        for banned in _BANNED_JARGON:
            assert banned.lower() not in msg.lower(), f"{code}: {msg!r} contains {banned!r}"
    for msg in _CLIP_ERROR_MESSAGES.values():
        for banned in _BANNED_JARGON:
            assert banned.lower() not in msg.lower(), f"{msg!r} contains {banned!r}"

    # 9B. All ClipError / StructuredClipError literal message arguments in extractor modules.
    files = [REPO_ROOT / "backend" / "video_clipper.py", *sorted((REPO_ROOT / "backend" / "clip_extractors").glob("*.py"))]
    for path in files:
        tree = ast.parse(path.read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if not isinstance(node, ast.Call):
                continue
            func_name = ""
            if isinstance(node.func, ast.Name):
                func_name = node.func.id
            if func_name not in ("ClipError", "StructuredClipError"):
                continue
            for arg in node.args:
                for sub in ast.walk(arg):
                    if isinstance(sub, ast.Constant) and isinstance(sub.value, str):
                        low = sub.value.lower()
                        # Skip internal error `detail=` positional? All positional args are user text or detail.
                        if func_name == "StructuredClipError" and node.args and arg is node.args[0]:
                            continue
                        for banned in _BANNED_JARGON:
                            assert banned.lower() not in low, (
                                f"{path.name} error message contains {banned!r}: {sub.value!r}"
                            )

    # 9C. yt-dlp diagnostic translations for representative raw stderr samples.
    stderr_samples = [
        "ERROR: [Douyin] Sign in to confirm you're not a bot / cookies required",
        "ERROR: HTTP Error 403: Forbidden",
        "ERROR: HTTP Error 404: Not Found",
        "ERROR: [Xiaohongshu] No video formats found!",
        "ERROR: Unsupported URL: https://example.com/x",
        "ERROR: Read timed out / network connection reset",
        "ERROR: some unknown failure mentioning cookies",
    ]
    for stderr in stderr_samples:
        msg = video_clipper._diagnose_ytdlp_error(stderr, "https://example.com/video")
        for banned in _BANNED_JARGON:
            assert banned.lower() not in msg.lower(), f"diagnosed error contains {banned!r}: {msg!r}"

    # 9D. XHS parser messages must not mention tokens/login cookies.
    xhs_html = "<html><body>扫码登录 请登录后查看</body></html>"
    with pytest.raises(video_clipper.ClipError) as excinfo:
        video_clipper.parse_xiaohongshu_html(xhs_html, final_url="https://www.xiaohongshu.com/explore/x")
    for banned in _BANNED_JARGON:
        assert banned.lower() not in str(excinfo.value).lower()
