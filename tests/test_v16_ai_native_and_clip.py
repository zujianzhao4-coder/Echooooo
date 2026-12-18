"""Comprehensive tests for Echooooo v1.6.0 Backend Modernization, SSE, Clip Upgrade, Diagnostics, and AI-Native Memory Engine."""

from __future__ import annotations

import asyncio
import io
import json
import shutil
import socket
import subprocess
import sys
import threading
import time
import types
import wave
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent

import httpx
import numpy as np
import pytest
from fastapi.testclient import TestClient

from backend import (
    __version__,
    asr,
    config,
    diagnostics,
    event_bus,
    google_drive_sync,
    memory_ai,
    server,
    storage,
    transcriber,
    video_clip,
    video_clipper,
)
from backend.__main__ import select_available_port


def _generate_speech_wav(out_path: Path, text: str = "今天测试录音豆一点六版本播客与直链剪藏。") -> Path:
    """Synthesize a short spoken WAV using macOS `say` + `ffmpeg`, or fall back to voiced tone."""
    aiff = out_path.with_suffix(".aiff")
    say_bin = asr.find_binary("say", ("/usr/bin/say",))
    ffmpeg_bin = asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    if say_bin and ffmpeg_bin:
        try:
            subprocess.run([say_bin, "-v", "Tingting", "-o", str(aiff), text], check=True, timeout=20)
            subprocess.run(
                [ffmpeg_bin, "-y", "-i", str(aiff), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(out_path)],
                check=True,
                capture_output=True,
                timeout=20,
            )
            aiff.unlink(missing_ok=True)
            if out_path.is_file() and out_path.stat().st_size > 1000:
                return out_path
        except Exception:
            pass
    sr = 16000
    t = np.linspace(0, 1.5, int(sr * 1.5), endpoint=False)
    pcm = (0.25 * np.sin(2 * np.pi * 440.0 * t) * 32767.0).astype(np.int16)
    with wave.open(str(out_path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(pcm.tobytes())
    return out_path


@pytest.fixture()
def v16_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, Path]:
    data_dir = tmp_path / "data"
    obsidian_dir = tmp_path / "ObsidianVault" / "Echooooo"
    notebooklm_dir = tmp_path / "NotebookLM"
    sync_dir = tmp_path / "CloudSync"
    data_dir.mkdir(parents=True)
    obsidian_dir.mkdir(parents=True)
    (tmp_path / "ObsidianVault" / ".obsidian").mkdir(parents=True)
    notebooklm_dir.mkdir(parents=True)
    sync_dir.mkdir(parents=True)

    monkeypatch.setenv("ECHOBEAN_DATA_DIR", str(data_dir))
    monkeypatch.delenv("ECHOBEAN_CONFIG", raising=False)
    monkeypatch.setenv("ECHOBEAN_PORT", "18766")
    monkeypatch.setenv("ECHOBEAN_DISABLE_BONJOUR", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_DSH", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_RCLONE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_LOCAL_LLM_PROBE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_AUTO_SUMMARIZE", "1")
    monkeypatch.setenv("ECHOBEAN_CLOUD_STORAGE_DIR", str(tmp_path / "EmptyCloud"))

    memory_ai.clear_obsidian_cache()
    diagnostics.invalidate_local_llm_cache()
    google_drive_sync.invalidate_rclone_cache()
    event_bus.event_bus.reset()

    return {
        "tmp": tmp_path,
        "data": data_dir,
        "vault_root": tmp_path / "ObsidianVault",
        "obsidian": obsidian_dir,
        "notebooklm": notebooklm_dir,
        "sync": sync_dir,
    }


def _configure_v16(client: TestClient, env_dirs: dict[str, Path]) -> None:
    r = client.post(
        "/api/config",
        json={
            "obsidian_vault_dir": str(env_dirs["obsidian"]),
            "notebooklm_dir": str(env_dirs["notebooklm"]),
            "sync_dirs": [str(env_dirs["sync"])],
            "llm_provider": "offline",
        },
    )
    assert r.status_code == 200, r.text


def test_version_recognition_language_and_port_fallback(
    v16_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    expected_version = (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()
    assert __version__ == expected_version

    # Port fallback skips occupied port cleanly
    blocker = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    blocker.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    blocker.bind(("127.0.0.1", 0))
    blocker.listen(1)
    occupied_port = blocker.getsockname()[1]
    try:
        chosen = select_available_port("127.0.0.1", occupied_port, max_offset=10)
        assert chosen > occupied_port
        assert chosen <= occupied_port + 10
    finally:
        blocker.close()

    with TestClient(server.app) as client:
        _configure_v16(client, v16_env)
        cfg0 = client.get("/api/config").json()
        assert cfg0["recognition_language"] == "auto"

        cfg1 = client.post("/api/config", json={"recognition_language": "ja"}).json()
        assert cfg1["recognition_language"] == "ja"

        cfg_bad = client.post("/api/config", json={"recognition_language": "klingon"}).json()
        assert cfg_bad["recognition_language"] == "auto"

        health = client.get("/api/health").json()
        assert health["version"] == (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()
        assert health["yt_dlp_mode"] in ("cli", "python", "none")
        assert health["stuck_tasks_count"] == 0
        assert health["local_llm_detected"] is False

    # Verify recognition_language='ja' and 'ko' propagate to Cloud ASR payload
    seen_langs: list[str | None] = []

    def fake_cloud_post(_url: str, data: dict[str, Any] | None = None, **_kw: Any) -> Any:
        seen_langs.append((data or {}).get("language"))

        class _R:
            headers = {"content-type": "application/json"}
            text = '{"text":"ok"}'

            def raise_for_status(self) -> None:
                return None

            def json(self) -> dict[str, Any]:
                return {"text": "ok"}

        return _R()

    monkeypatch.setattr(transcriber.httpx, "post", fake_cloud_post)
    wav_stub = v16_env["tmp"] / "lang_stub.wav"
    _generate_speech_wav(wav_stub, text="测试语言切换")
    cloud_p = transcriber.OpenAICompatCloudASRProvider()
    for lang in ("auto", "ja", "ko"):
        cloud_p.transcribe_wav(
            wav_stub,
            config.EchoBeanConfig(
                recognition_language=lang,
                asr_language="zh-en",
                asr_cloud_api_key="k",
                asr_cloud_model="m",
            ),
        )
    assert seen_langs == [None, "ja", "ko"]


def test_ytdlp_python_module_fallback_and_clip_metadata_cleanup(
    v16_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """When yt-dlp CLI binary is missing, in-process yt_dlp.YoutubeDL runs seamlessly (Track 1 + Track 2)."""
    real_find_binary = asr.find_binary

    def no_ytdlp_cli(name: str, extra_paths: tuple[str, ...] = ()) -> str | None:
        if name == "yt-dlp":
            return None
        return real_find_binary(name, extra_paths)

    monkeypatch.setattr(asr, "find_binary", no_ytdlp_cli)

    speech_wav = _generate_speech_wav(v16_env["tmp"] / "py_ytdlp_audio.wav", text="内置引擎音频兜底转写成功。")
    seen_opts: list[dict[str, Any]] = []

    class _FakeYoutubeDL:
        def __init__(self, opts: dict[str, Any]) -> None:
            self.opts = dict(opts)
            seen_opts.append(self.opts)

        def __enter__(self) -> "_FakeYoutubeDL":
            return self

        def __exit__(self, *_args: Any) -> None:
            return None

        def extract_info(self, url: str, download: bool = True) -> dict[str, Any]:
            out_dir = Path(self.opts["outtmpl"]).parent
            if "py_sub" in url:
                if self.opts.get("skip_download"):
                    vtt = "WEBVTT\n\n00:00:01.000 --> 00:00:04.000\n今天使用内置 Python yt_dlp 提取字幕并自动提炼要点，记得明天复盘。\n"
                    (out_dir / "pyvid1.ai-zh.vtt").write_text(vtt, encoding="utf-8")
                return {
                    "id": "pyvid1",
                    "title": "Python 内置 yt-dlp 字幕测试",
                    "uploader": "EchoLab",
                    "webpage_url": url,
                    "duration": 88.0,
                    "thumbnail": "https://cdn.example.com/thumb1.jpg",
                    "upload_date": "20261215",
                    "description": "使用进程内 yt_dlp 模块免 Homebrew 安装。",
                    "tags": ["Python", "AI"],
                }
            if "py_audio" in url:
                if not self.opts.get("skip_download"):
                    shutil.copy2(speech_wav, out_dir / "audio.wav")
                return {
                    "id": "pyvid2",
                    "title": "Python 内置 yt-dlp 音频兜底测试",
                    "uploader": "EchoLab",
                    "webpage_url": url,
                    "duration": 5.0,
                    "thumbnail": "https://cdn.example.com/thumb2.jpg",
                    "upload_date": "20261216",
                }
            raise RuntimeError("Unsupported URL")

    fake_mod = types.ModuleType("yt_dlp")
    fake_mod.YoutubeDL = _FakeYoutubeDL  # type: ignore[attr-defined]
    monkeypatch.setitem(sys.modules, "yt_dlp", fake_mod)

    assert video_clip.get_yt_dlp_mode() == "python"
    assert video_clip.is_yt_dlp_ready() is True

    with TestClient(server.app) as client:
        _configure_v16(client, v16_env)

        h = client.get("/api/health").json()
        assert h["yt_dlp_mode"] == "python"
        assert h["yt_dlp_ready"] is True

        # Track 1 via Python yt_dlp module
        r1 = client.post(
            "/api/clip",
            json={
                "url": "https://www.youtube.com/watch?v=py_sub",
                "clipped_at": "2026-12-16T10:00:00+08:00",
                "sync": True,
            },
        )
        assert r1.status_code == 200, r1.text
        d1 = r1.json()
        assert d1["ok"] is True
        assert d1["track"] == "subtitles"
        assert d1["cover_url"] == "https://cdn.example.com/thumb1.jpg"
        assert d1["stage"] == "done"
        assert d1["progress_pct"] == 100
        assert d1["insights"] is not None
        assert d1["insights"]["one_liner"]
        assert len(d1["insights"]["flashcards"]) >= 1

        # Verify exported clip note contains cover_url and AI insights
        clip_md_path = v16_env["obsidian"] / "Clips" / "2026-12-16_Python_内置_yt-dlp_字幕测试.md"
        assert clip_md_path.is_file()
        clip_md = clip_md_path.read_text(encoding="utf-8")
        assert 'cover_url: "https://cdn.example.com/thumb1.jpg"' in clip_md
        assert "## AI 提炼要点" in clip_md

        # Track 2 audio fallback via Python yt_dlp module (no brew install error!)
        r2 = client.post(
            "/api/clip",
            json={
                "url": "https://www.bilibili.com/video/BVpy_audio",
                "clipped_at": "2026-12-16T10:05:00+08:00",
                "sync": True,
            },
        )
        assert r2.status_code == 200, r2.text
        d2 = r2.json()
        assert d2["ok"] is True
        assert d2["track"] == "audio-asr"
        assert any("ffmpeg_location" in opts for opts in seen_opts)

        # Verify DELETE /api/segments/{id} cleans up orphan exported clip markdown
        del_r = client.delete(f"/api/segments/{d1['task_id']}")
        assert del_r.status_code == 200
        assert not clip_md_path.exists()


def test_podcast_direct_media_preview_and_ssrf_guard(
    v16_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify /api/clip/preview, file:// & private SSRF rejection, Podcast RSS/HTML, and Direct Media ASR."""
    speech_wav = _generate_speech_wav(v16_env["tmp"] / "pod_audio.wav", text="欢迎收听本期本地人工智能播客节目。")
    audio_bytes = speech_wav.read_bytes()

    rss_xml = """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
      <channel>
        <title>AI 工程播客</title>
        <itunes:author>EchoHost</itunes:author>
        <itunes:image href="https://cdn.example.com/pod-cover.jpg" />
        <itunes:category text="Technology" />
        <item>
          <title>EP01 本地语音记忆架构</title>
          <pubDate>2026-12-15</pubDate>
          <description>探讨离线 ASR 与知识库联动方案。</description>
          <enclosure url="https://cdn.example.com/ep01.wav" type="audio/wav" />
        </item>
      </channel>
    </rss>"""

    xyz_html = """<!doctype html><html><head>
      <title>小宇宙单集测试</title>
      <meta property="og:title" content="小宇宙：语音胶囊设计哲学" />
      <meta property="og:audio" content="https://cdn.example.com/xyz-ep.wav" />
      <meta property="og:image" content="https://cdn.example.com/xyz-cover.png" />
      <meta property="og:description" content="聊聊硬件与软件的无缝体验。" />
    </head><body></body></html>"""

    class _FakeResp:
        def __init__(self, url: str, *, text: str = "", content: bytes = b"", ctype: str = "text/html") -> None:
            self.url = url
            self.text = text
            self._content = content
            self.status_code = 200
            self.headers = {"content-type": ctype, "content-length": str(len(content or text.encode()))}

        def raise_for_status(self) -> None:
            return None

        def iter_bytes(self, chunk_size: int = 65536):
            data = self._content
            for i in range(0, len(data), chunk_size):
                yield data[i : i + chunk_size]

        def __enter__(self) -> "_FakeResp":
            return self

        def __exit__(self, *_args: Any) -> None:
            return None

    class _FakeClient:
        def __init__(self, *_args: Any, **_kwargs: Any) -> None:
            pass

        def __enter__(self) -> "_FakeClient":
            return self

        def __exit__(self, *_args: Any) -> None:
            return None

        def get(self, url: str) -> _FakeResp:
            if url.endswith(".rss"):
                return _FakeResp(url, text=rss_xml, ctype="application/rss+xml")
            if "xiaoyuzhoufm.com" in url:
                return _FakeResp(url, text=xyz_html, ctype="text/html")
            return _FakeResp(url, text="<html></html>", ctype="text/html")

        def stream(self, _method: str, url: str) -> _FakeResp:
            return _FakeResp(url, content=audio_bytes, ctype="audio/wav")

    monkeypatch.setattr(video_clipper.httpx, "Client", _FakeClient)

    with TestClient(server.app) as client:
        _configure_v16(client, v16_env)

        # 1. Preview endpoint classifications
        p_pod = client.post("/api/clip/preview", json={"text": "推荐这期播客 https://www.xiaoyuzhoufm.com/episode/abc123"}).json()
        assert p_pod["ok"] is True
        assert p_pod["platform"] == "podcast"
        assert p_pod["platform_label"] == "播客"
        assert p_pod["supported"] is True

        p_dir = client.post("/api/clip/preview", json={"text": "https://cdn.example.com/talks/keynote_2026.mp3"}).json()
        assert p_dir["platform"] == "direct_media"
        assert p_dir["supported"] is True
        assert "keynote_2026" in p_dir["suggested_title"]

        # 2. SSRF & file:// rejection on preview and clip
        for bad_url in (
            "file:///etc/passwd",
            "http://127.0.0.1:8765/api/config",
            "http://localhost:8765/api/health",
            "http://169.254.169.254/latest/meta-data/",
            "http://192.168.1.1/admin",
        ):
            pr = client.post("/api/clip/preview", json={"text": bad_url}).json()
            assert pr["supported"] is False, f"Expected unsupported for {bad_url}"

        bad_clip = client.post("/api/clip", json={"url": "file:///etc/passwd", "sync": True}).json()
        assert bad_clip["ok"] is False
        assert bad_clip["status"] == "error"
        assert "file://" in (bad_clip["error"] or "")

        ssrf_clip = client.post("/api/clip", json={"url": "http://127.0.0.1:8765/api/config", "sync": True}).json()
        assert ssrf_clip["ok"] is False
        assert ssrf_clip["status"] == "error"

        # 3. Podcast RSS fast path -> ASR
        r_rss = client.post(
            "/api/clip",
            json={"url": "https://podcast.example.com/feed.rss", "clipped_at": "2026-12-16T11:00:00+08:00", "sync": True},
        )
        assert r_rss.status_code == 200, r_rss.text
        d_rss = r_rss.json()
        assert d_rss["ok"] is True
        assert d_rss["platform"] == "podcast"
        assert d_rss["track"] == "podcast-asr"
        assert d_rss["title"] == "EP01 本地语音记忆架构"
        assert d_rss["author"] == "EchoHost"
        assert d_rss["cover_url"] == "https://cdn.example.com/pod-cover.jpg"
        assert d_rss["transcript"]

        # 4. Xiaoyuzhou HTML og:audio fast path -> ASR
        r_xyz = client.post(
            "/api/clip",
            json={"url": "https://www.xiaoyuzhoufm.com/episode/67890", "clipped_at": "2026-12-16T11:05:00+08:00", "sync": True},
        )
        assert r_xyz.status_code == 200, r_xyz.text
        d_xyz = r_xyz.json()
        assert d_xyz["ok"] is True
        assert d_xyz["platform"] == "podcast"
        assert d_xyz["cover_url"] == "https://cdn.example.com/xyz-cover.png"

        # 5. Direct Media URL fast path -> ASR
        r_dm = client.post(
            "/api/clip",
            json={"url": "https://cdn.example.com/recordings/demo_clip.wav", "clipped_at": "2026-12-16T11:10:00+08:00", "sync": True},
        )
        assert r_dm.status_code == 200, r_dm.text
        d_dm = r_dm.json()
        assert d_dm["ok"] is True
        assert d_dm["platform"] == "direct_media"
        assert d_dm["track"] == "direct-media-asr"
        assert d_dm["title"] == "demo_clip"


def test_sse_events_streaming_auth_and_stages(v16_env: dict[str, Path]) -> None:
    """Verify GET /api/events enforces auth, streams task.stage/task.done & ping heartbeats."""
    with TestClient(server.app) as client:
        _configure_v16(client, v16_env)
        client.post("/api/config", json={"pairing_token": "sse-tok-123"})

        # Unauthorized SSE rejected
        assert client.get("/api/events").status_code == 401

        # Start publisher thread once subscriber connects
        def _publisher() -> None:
            deadline = time.time() + 3.0
            while event_bus.event_bus.subscriber_count() == 0 and time.time() < deadline:
                time.sleep(0.02)
            event_bus.publish(
                "task.stage",
                {"task_id": "clip_demo", "stage": "transcribing", "stage_label": "正在转写", "progress_pct": 70},
            )
            event_bus.publish(
                "task.done",
                {"task_id": "clip_demo", "status": "done", "progress_pct": 100},
            )

        t = threading.Thread(target=_publisher, daemon=True)
        t.start()

        chunks: list[str] = []
        with client.stream(
            "GET",
            "/api/events?token=sse-tok-123&max_events=3&heartbeat_sec=0.15",
        ) as resp:
            assert resp.status_code == 200
            assert "text/event-stream" in resp.headers.get("content-type", "")
            assert resp.headers.get("cache-control") == "no-cache"
            assert resp.headers.get("x-accel-buffering") == "no"
            for line in resp.iter_lines():
                chunks.append(line)

        t.join(timeout=3.0)
        raw_sse = "\n".join(chunks)
        assert "event: connected" in raw_sse
        assert "event: task.stage" in raw_sse
        assert "transcribing" in raw_sse
        assert "event: task.done" in raw_sse
        assert "event: ping" in raw_sse


def test_diagnostics_local_llm_stuck_recovery_and_global_exception_handler(
    v16_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify /api/diagnostics, /api/diagnostics/repair, startup crash recovery, and sanitized 500 handler."""
    # 1. Mock Ollama + LM Studio local probe
    monkeypatch.delenv("ECHOBEAN_DISABLE_LOCAL_LLM_PROBE", raising=False)

    class _FakeProbeResp:
        def __init__(self, status_code: int, payload: dict[str, Any]) -> None:
            self.status_code = status_code
            self._payload = payload
            self.content = json.dumps(payload).encode()

        def json(self) -> dict[str, Any]:
            return self._payload

    class _FakeProbeClient:
        def __init__(self, *_args: Any, **_kwargs: Any) -> None:
            pass

        def __enter__(self) -> "_FakeProbeClient":
            return self

        def __exit__(self, *_args: Any) -> None:
            return None

        def get(self, url: str) -> _FakeProbeResp:
            if "11434/api/tags" in url:
                return _FakeProbeResp(200, {"models": [{"name": "qwen2.5:7b"}]})
            if "1234/v1/models" in url:
                return _FakeProbeResp(200, {"data": [{"id": "deepseek-r1-local"}]})
            return _FakeProbeResp(404, {})

    monkeypatch.setattr(diagnostics.httpx, "Client", _FakeProbeClient)
    diagnostics.invalidate_local_llm_cache()

    # 2. Pre-populate a crashed task BEFORE server lifespan boots -> startup auto-recovers!
    crashed_task = storage.create_clip_task(
        url="https://example.com/crashed",
        source_app="web",
        note="",
        clipped_at="2026-12-16T08:00:00+08:00",
    )
    storage.update_task(crashed_task["id"], status="processing")
    assert diagnostics.count_stuck_tasks() == 1

    with TestClient(server.app) as client:
        _configure_v16(client, v16_env)

        # Startup lifespan must have recovered the crashed task already
        assert diagnostics.count_stuck_tasks() == 0
        recovered = storage.get_task(crashed_task["id"])
        assert recovered is not None
        assert recovered["status"] == "error"
        assert "重试" in (recovered["error"] or "")

        # Now inject a new stuck task and verify diagnostics + repair endpoint
        stuck_clip = storage.create_clip_task(
            url="https://example.com/stuck2",
            source_app="web",
            note="",
            clipped_at="2026-12-16T09:00:00+08:00",
        )
        storage.update_task(stuck_clip["id"], status="processing")

        diag_r = client.get("/api/diagnostics")
        assert diag_r.status_code == 200, diag_r.text
        diag = diag_r.json()
        assert diag["ok"] is True
        assert diag["version"] == (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()
        assert diag["stuck_tasks_count"] == 1
        assert diag["local_llm_detected"] is True
        assert len(diag["local_llm_candidates"]) == 2
        codes = {c["code"] for c in diag["checks"]}
        assert {"yt_dlp_mode", "ffmpeg", "asr_model", "llm", "local_llm", "stuck_tasks", "disk"} <= codes
        assert diag["status"] in ("degraded", "action_needed")

        # Run repair(all) -> unlocks stuck task, vacuums DB, cleans temp, probes local LLM
        rep_r = client.post("/api/diagnostics/repair", json={"action": "all"})
        assert rep_r.status_code == 200, rep_r.text
        rep = rep_r.json()
        assert rep["ok"] is True
        assert rep["results"]["recover_stuck_tasks"]["recovered_count"] == 1
        assert rep["diagnostics"]["stuck_tasks_count"] == 0

    # 3. Verify global FastAPI exception handler returns sanitized JSON (no raw traceback)
    monkeypatch.setattr(storage, "list_devices", lambda **_kw: (_ for _ in ()).throw(RuntimeError("boom internal secret\nTraceback (most recent call last):\n  File \"/secret.py\", line 1, in x")))
    with TestClient(server.app, raise_server_exceptions=False) as client_no_raise:
        err_r = client_no_raise.get("/api/devices")
        assert err_r.status_code == 500
        body = err_r.json()
        assert body["ok"] is False
        assert body["code"] == "ERR_INTERNAL"
        assert "Traceback" not in body["error"]
        assert "/secret.py" not in body["error"]


def test_ai_native_insights_chat_related_highlight_todos_and_ask_cache(
    v16_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify per-segment insights/flashcards, multi-turn chat, related memories, highlight, daily todos, FTS5, and Obsidian mtime cache."""
    d0 = "2026-12-16"
    d1 = "2026-12-14"

    obs_note = v16_env["vault_root"] / "Notes" / "MemoryEngine.md"
    obs_note.parent.mkdir(parents=True, exist_ok=True)
    obs_note.write_text(
        f"---\ndate: {d0}\ntitle: \"本地记忆引擎规划\"\n---\n\n# 本地记忆引擎规划\n\n核心方向：通过 FTS5 全文检索和闪卡复习提升随身录音复盘效率。\n",
        encoding="utf-8",
    )

    with TestClient(server.app) as client:
        _configure_v16(client, v16_env)

        t1 = storage.create_simulated_audio_task(
            device_id="passport-ai",
            device_name="AI Passport",
            vendor="folotoy",
            transcript="今天讨论了本地记忆引擎的 FTS5 全文检索架构，核心优势是零延迟离线搜索。记得明天完成闪卡复习界面联调。",
            duration_sec=42.0,
            recorded_at=f"{d0}T14:00:00+08:00",
        )
        t2 = storage.create_webhook_note_task(
            title="FTS5 检索与闪卡设计灵感",
            transcript="SQLite FTS5 可以让本地语音记忆在毫秒级返回，搭配学习闪卡和金句卡片非常实用。",
            source_app="webhook",
            recorded_at=f"{d1}T18:00:00+08:00",
        )
        t_other = storage.create_simulated_audio_task(
            device_id="passport-ai",
            device_name="AI Passport",
            vendor="folotoy",
            transcript="周末去超市买了牛奶、鸡蛋和苹果。",
            duration_sec=10.0,
            recorded_at=f"{d1}T09:00:00+08:00",
        )

        # 1. SQLite FTS5 search finds English & Chinese tasks and updates cleanly
        fts_en = storage.search_tasks_fts("FTS5")
        assert {t["id"] for t in fts_en} >= {t1["id"], t2["id"]}
        assert t_other["id"] not in {t["id"] for t in fts_en}
        fts_zh = storage.search_tasks_fts("闪卡复习")
        assert any(t["id"] == t1["id"] for t in fts_zh)

        # 2. Per-segment insights (offline local mode)
        ins_r = client.post(f"/api/segments/{t1['id']}/insights")
        assert ins_r.status_code == 200, ins_r.text
        ins = ins_r.json()["insights"]
        assert ins["mode"] == "local"
        assert ins["one_liner"]
        assert len(ins["key_points"]) >= 1
        assert len(ins["golden_quotes"]) >= 1
        assert any("闪卡" in a for a in ins["action_items"])
        assert len(ins["flashcards"]) >= 1
        assert "front" in ins["flashcards"][0] and "back" in ins["flashcards"][0]

        # Insights persisted on /api/tasks top-level
        tasks_list = client.get(f"/api/tasks?date={d0}").json()["tasks"]
        t1_api = next(t for t in tasks_list if t["id"] == t1["id"])
        assert t1_api["insights"]["one_liner"] == ins["one_liner"]

        # 3. Related memories excludes self and ranks overlapping FTS5/闪卡 task first
        rel_r = client.get(f"/api/segments/{t1['id']}/related?limit=5")
        assert rel_r.status_code == 200, rel_r.text
        related = rel_r.json()["related"]
        assert all(item["task_id"] != t1["id"] for item in related)
        assert len(related) >= 1
        assert related[0]["task_id"] == t2["id"]
        assert related[0]["shared_terms"]

        # 4. Multi-turn segment chat (local mode + mocked LLM mode)
        chat_local = client.post(
            f"/api/segments/{t1['id']}/chat",
            json={
                "question": "有哪些待办行动项？",
                "history": [{"role": "user", "content": "先总结一下这条录音"}],
            },
        )
        assert chat_local.status_code == 200, chat_local.text
        cl = chat_local.json()
        assert cl["ok"] is True
        assert cl["mode"] == "local"
        assert "闪卡" in cl["answer"]
        assert len(cl["suggested_followups"]) == 3
        assert t2["id"] in cl["related_ids"]

        # LLM JSON insights + multi-turn chat via mocked memory_ai.httpx.post
        client.post(
            "/api/config",
            json={
                "llm_provider": "openai_compat",
                "llm_base_url": "https://api.example.test/v1",
                "llm_model": "deepseek-chat",
                "llm_api_key": "sk-v16-test",
            },
        )
        captured_messages: list[Any] = []

        def _fake_ai_post(_url: str, json: dict[str, Any], **_kw: Any) -> Any:
            captured_messages.append(json["messages"])
            want_json = "response_format" in json

            class _Resp:
                status_code = 200

                def raise_for_status(self) -> None:
                    return None

                def json(self) -> dict[str, Any]:
                    if want_json:
                        content = (
                            '{"one_liner":"FTS5实现毫秒级离线记忆检索",'
                            '"key_points":["FTS5离线零延迟","闪卡增强复盘"],'
                            '"golden_quotes":["零延迟离线搜索是本地优先的核心优势"],'
                            '"action_items":["明天完成闪卡复习界面联调"],'
                            '"tags":["FTS5","记忆引擎"],'
                            '"flashcards":[{"front":"本地检索用什么引擎？","back":"SQLite FTS5"}]}'
                        )
                    else:
                        content = "结合上一轮上下文，明天需要优先完成闪卡复习界面联调。"
                    return {"choices": [{"message": {"content": content}}]}

            return _Resp()

        monkeypatch.setattr(memory_ai.httpx, "post", _fake_ai_post)

        ins_llm = client.post(f"/api/segments/{t1['id']}/insights", json={"force": True}).json()["insights"]
        assert ins_llm["mode"] == "llm"
        assert ins_llm["model"] == "deepseek-chat"
        assert ins_llm["flashcards"][0]["back"] == "SQLite FTS5"

        chat_llm = client.post(
            f"/api/segments/{t1['id']}/chat",
            json={
                "question": "具体什么时候做？",
                "history": [
                    {"role": "user", "content": "下一步要做什么？"},
                    {"role": "assistant", "content": "完成闪卡复习界面联调。"},
                ],
            },
        ).json()
        assert chat_llm["mode"] == "llm"
        assert "联调" in chat_llm["answer"]
        assert any(m["role"] == "assistant" for m in captured_messages[-1])

        # Switch back to offline for deterministic /api/ask cache assertions
        client.post("/api/config", json={"llm_provider": "offline"})

        # 5. Persistent highlight toggle
        hl_on = client.post(
            f"/api/segments/{t1['id']}/highlight",
            json={"highlighted": True, "note": "核心架构决策"},
        )
        assert hl_on.status_code == 200
        assert hl_on.json()["highlighted"] is True
        assert hl_on.json()["task"]["highlighted"] is True
        assert hl_on.json()["task"]["highlight_note"] == "核心架构决策"

        hl_off = client.post(f"/api/segments/{t1['id']}/highlight", json={"highlighted": False})
        assert hl_off.status_code == 200
        assert hl_off.json()["highlighted"] is False

        # 6. Persistent daily todos via PATCH /api/daily/{date}/todos & GET /api/daily
        client.post("/api/summarize", json={"date": d0, "provider": "offline"})
        daily_before = client.get(f"/api/daily?date={d0}").json()
        todos = daily_before["summary_structured"]["todos"]
        assert len(todos) >= 1
        first_todo_key = todos[0]["text"]
        assert todos[0]["done"] is False

        patch_todo = client.patch(
            f"/api/daily/{d0}/todos",
            json={"todo_key": first_todo_key, "completed": True},
        )
        assert patch_todo.status_code == 200, patch_todo.text
        assert patch_todo.json()["todo_states"][first_todo_key] is True

        daily_after = client.get(f"/api/daily?date={d0}").json()
        assert daily_after["todo_states"][first_todo_key] is True
        matched_todo = next(x for x in daily_after["summary_structured"]["todos"] if x["text"] == first_todo_key)
        assert matched_todo["done"] is True

        # 7. Enhanced /api/ask with history, task_id, suggested_followups & Obsidian mtime cache hits
        memory_ai.clear_obsidian_cache()
        ask1 = client.post(
            "/api/ask",
            json={
                "question": "FTS5 全文检索和闪卡复习有什么规划？",
                "days": 90,
                "include_obsidian": True,
                "task_id": t1["id"],
            },
        )
        assert ask1.status_code == 200, ask1.text
        a1 = ask1.json()
        assert a1["ok"] is True
        assert a1["obsidian_matched"] >= 1
        assert len(a1["suggested_followups"]) == 3
        assert a1["citations"][0]["task_id"] == t1["id"]
        stats_after_1 = memory_ai.get_obsidian_cache_stats()
        assert stats_after_1["misses"] >= 1

        ask2 = client.post(
            "/api/ask",
            json={
                "question": "还有呢？",
                "days": 90,
                "include_obsidian": True,
                "history": [{"role": "user", "content": "FTS5 全文检索和闪卡复习"}],
            },
        )
        assert ask2.status_code == 200
        assert len(ask2.json()["citations"]) >= 1
        stats_after_2 = memory_ai.get_obsidian_cache_stats()
        assert stats_after_2["hits"] >= 1


def test_adpcm_zero_subprocess_rclone_cache_upload_guard_and_event_loop_unblocking(
    v16_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify raw ADPCM avoids ffmpeg subprocess, rclone probe is cached, upload guard enforces 413, and event loop stays responsive."""
    # 1. Raw IMA-ADPCM 16kHz mono -> WAV with ZERO subprocess calls
    adpcm_in = v16_env["tmp"] / "raw.adpcm"
    wav_out = v16_env["tmp"] / "decoded.wav"
    adpcm_in.write_bytes(bytes([0x12, 0x34, 0x56, 0x78] * 200))

    subprocess_called = {"count": 0}

    def _forbid_subprocess(*_args: Any, **_kwargs: Any) -> Any:
        subprocess_called["count"] += 1
        raise AssertionError("convert_adpcm_to_wav16k must not spawn subprocess for raw 16kHz mono ADPCM!")

    monkeypatch.setattr(transcriber.subprocess, "run", _forbid_subprocess)
    transcriber.convert_adpcm_to_wav16k(adpcm_in, wav_out, sample_rate=16000, channels=1)
    assert subprocess_called["count"] == 0
    assert wav_out.is_file()
    with wave.open(str(wav_out), "rb") as wf:
        assert wf.getnchannels() == 1
        assert wf.getframerate() == 16000
        assert wf.getnframes() == 1600

    # 2. Rclone status probe is cached across consecutive polls and cleared on invalidation
    rclone_invocations = {"listremotes": 0}

    def _fake_rclone(cmd: list[str], *_args: Any, **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        if cmd[1] == "listremotes":
            rclone_invocations["listremotes"] += 1
            return subprocess.CompletedProcess(cmd, 0, stdout="gdrive-main:\n", stderr="")
        if cmd[1:3] == ["config", "show"]:
            return subprocess.CompletedProcess(cmd, 0, stdout="[gdrive-main]\ntype = drive\n", stderr="")
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    monkeypatch.delenv("ECHOBEAN_DISABLE_RCLONE", raising=False)
    monkeypatch.setattr(google_drive_sync, "_find_rclone_binary", lambda: "/opt/homebrew/bin/rclone")
    monkeypatch.setattr(google_drive_sync.subprocess, "run", _fake_rclone)
    google_drive_sync.invalidate_rclone_cache()

    ok1, rem1 = google_drive_sync.detect_rclone_remotes()
    ok2, rem2 = google_drive_sync.detect_rclone_remotes()
    assert ok1 and ok2 and rem1 == ["gdrive-main:"] and rem2 == ["gdrive-main:"]
    assert rclone_invocations["listremotes"] == 1

    google_drive_sync.invalidate_rclone_cache()
    google_drive_sync.detect_rclone_remotes()
    assert rclone_invocations["listremotes"] == 2

    # 3. Upload size guard (HTTP 413)
    monkeypatch.setattr(server, "_MAX_UPLOAD_BYTES", 1024)
    with TestClient(server.app) as client:
        _configure_v16(client, v16_env)
        oversized = client.post(
            "/api/audio/upload",
            data={"chunk_id": "too_big_chunk"},
            files={"file": ("big.wav", b"0" * 2048, "audio/wav")},
        )
        assert oversized.status_code == 413

    # 4. Event-loop non-blocking verification (slow _ingest_audio_bytes runs in threadpool while event loop serves concurrently)
    entered = threading.Event()
    release = threading.Event()

    def _slow_ingest(**_kwargs: Any) -> dict[str, Any]:
        entered.set()
        release.wait(timeout=5.0)
        return {"ok": True, "chunk_id": "async_test", "task_id": "audio_async", "status": "queued", "duplicate": False, "transcript": ""}

    monkeypatch.setattr(server, "_MAX_UPLOAD_BYTES", 10 * 1024 * 1024)
    monkeypatch.setattr(server, "_ingest_audio_bytes", _slow_ingest)

    async def _verify_non_blocking() -> None:
        transport = httpx.ASGITransport(app=server.app)
        async with httpx.AsyncClient(transport=transport, base_url="http://testserver") as ac:
            upload_task = asyncio.create_task(
                ac.post(
                    "/api/audio/upload",
                    data={"chunk_id": "async_test"},
                    files={"file": ("tiny.wav", b"RIFF0000WAVE", "audio/wav")},
                )
            )
            # Wait until slow _ingest_audio_bytes is blocked inside worker thread
            for _ in range(100):
                if entered.is_set():
                    break
                await asyncio.sleep(0.01)
            assert entered.is_set(), "Upload did not enter worker thread"

            # Meanwhile, health check MUST return promptly on the same event loop!
            t0 = time.monotonic()
            health_resp = await ac.get("/api/health")
            elapsed = time.monotonic() - t0
            assert health_resp.status_code == 200
            assert elapsed < 1.0

            release.set()
            up_resp = await upload_task
            assert up_resp.status_code == 200
            assert up_resp.json()["task_id"] == "audio_async"

    asyncio.run(_verify_non_blocking())


def test_adversarial_ssrf_redirect_fts5_sse_and_live_task_safety(
    v16_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Adversarial QA regression suite (portable, zero ASR model download required):
    1. SSRF canonical/octal/hex/decimal/short-form IPv4, IPv6 mapped/6to4, trailing-dot localhost, CGNAT, and HTTP 302 redirect bypasses.
    2. SQLite FTS5 & LIKE hardening against syntax symbols, wildcards, NUL bytes, and 60k-char inputs.
    3. SSE EventBus disconnect cleanup, Last-Event-ID replay, and clean shutdown wakeup.
    4. Active running task excluded from stuck-task repair & safe concurrent delete during clip completion.
    """
    # 1A. All literal & non-canonical SSRF targets rejected synchronously (resolve_dns=False)
    blocked_urls = [
        "file:///etc/passwd",
        "http://127.0.0.1/",
        "http://[::1]/",
        "http://0177.0.0.1/",
        "http://0x7f000001/",
        "http://2130706433/",
        "http://127.1/",
        "http://0/",
        "http://0.0.0.0/",
        "http://localhost./",
        "http://sub.localhost./",
        "http://[::ffff:127.0.0.1]/",
        "http://[::ffff:169.254.169.254]/",
        "http://[2002:7f00:0001::]/",
        "http://169.254.169.254/latest/meta-data/",
        "http://100.64.0.1/",
        "http://198.18.0.1/",
        "http://example.com/\nX-Injected: 1",
    ]
    for bad in blocked_urls:
        with pytest.raises(video_clipper.ClipError):
            video_clipper.validate_clip_url(bad, resolve_dns=False)

    # Public domains still pass (and DNS Clash fake-IP 198.18.x.x is allowed ONLY via DNS resolution)
    video_clipper.validate_clip_url("https://www.youtube.com/watch?v=abc", resolve_dns=False)
    assert video_clipper._is_blocked_ip(
        video_clipper._parse_ip_literal("198.18.0.5"),  # type: ignore[arg-type]
        allow_clash_fake_ip=True,
    ) is False
    assert video_clipper._is_blocked_ip(
        video_clipper._parse_ip_literal("198.18.0.5"),  # type: ignore[arg-type]
        allow_clash_fake_ip=False,
    ) is True

    # 1B. HTTP 302 redirect bypass blocked BEFORE contacting loopback/metadata target
    secret_hit = {"called": False}

    class _RedirectResp:
        def __init__(self, status_code: int, url: str, location: str = "") -> None:
            self.status_code = status_code
            self.url = url
            self.headers = {"location": location} if location else {}
            self.text = "SECRET"

        def raise_for_status(self) -> None:
            return None

        def __enter__(self) -> "_RedirectResp":
            return self

        def __exit__(self, *_args: Any) -> None:
            return None

    class _RedirectClient:
        def __init__(self, *_args: Any, **kwargs: Any) -> None:
            assert kwargs.get("follow_redirects") is False, "Must disable automatic redirects for SSRF safety"

        def __enter__(self) -> "_RedirectClient":
            return self

        def __exit__(self, *_args: Any) -> None:
            return None

        def get(self, url: str) -> _RedirectResp:
            if "127.0.0.1" in url or "169.254.169.254" in url or "0177.0.0.1" in url:
                secret_hit["called"] = True
                return _RedirectResp(200, url)
            return _RedirectResp(302, url, location="http://127.0.0.1:8765/api/config")

        def stream(self, _method: str, url: str) -> _RedirectResp:
            return self.get(url)

    monkeypatch.setattr(video_clipper.httpx, "Client", _RedirectClient)
    with pytest.raises(video_clipper.ClipError):
        video_clipper._extract_web_article(
            "https://public.example.com/start",
            note="",
            caption_title="",
            caption_author="",
        )
    assert secret_hit["called"] is False

    with pytest.raises(video_clipper.ClipError):
        video_clipper._expand_short_url("https://v.douyin.com/fake302/")
    assert secret_hit["called"] is False

    dl_ok = video_clipper._download_media_candidates(
        ["https://public.example.com/audio.mp3"],
        v16_env["tmp"] / "blocked.mp3",
        referer="https://public.example.com/",
    )
    assert dl_ok is False
    assert secret_hit["called"] is False

    # Webhook audio_url also blocks direct SSRF & 302 redirect bypass
    monkeypatch.setattr(
        server.httpx,
        "get",
        lambda url, **_kw: _RedirectResp(302, url, location="http://169.254.169.254/latest/meta-data/"),
    )
    with TestClient(server.app) as client:
        _configure_v16(client, v16_env)
        for bad_wh in ("http://0177.0.0.1/a.wav", "http://[::1]:8765/a.wav", "https://public.example.com/redirect.wav"):
            r_wh = client.post("/api/ingest/webhook", json={"audio_url": bad_wh})
            assert r_wh.status_code == 400, f"Expected 400 SSRF block for {bad_wh}, got {r_wh.status_code}: {r_wh.text}"

        # 2. FTS5 + LIKE hostile queries never raise OperationalError and never leak via %/_ wildcards
        storage.create_webhook_note_task(
            title="正常笔记标题",
            transcript='包含 "引号" 和 (括号) 以及 C++ 2026 内容',
            source_app="webhook",
            recorded_at="2026-12-16T12:00:00+08:00",
        )
        for hostile in (
            "",
            "   ",
            '"',
            '"""',
            "()",
            "(((",
            "-",
            "*",
            "AND",
            "OR",
            "NOT",
            "NEAR/3",
            'title:"foo" OR bar*',
            "（中文标点），。！？【】《》“”‘’",
            "a\x00b",
            "a" * 60000,
            "中" * 60000,
            "-" * 60000,
        ):
            res = storage.search_tasks_fts(hostile)
            assert isinstance(res, list)
        # SQL LIKE wildcards must be escaped literally and NOT match arbitrary rows
        for wc in ("%", "%%%", "_", "___"):
            assert storage.search_tasks_fts(wc) == []

        # 3. SSE Last-Event-ID replay, subscriber cleanup, and clean shutdown wakeup
        bus = event_bus.EventBus()
        ev1 = bus.publish("task.stage", {"task_id": "t_sse", "stage": "resolving_url", "progress_pct": 10})
        bus.publish("task.done", {"task_id": "t_sse", "stage": "done", "progress_pct": 100})

        async def _verify_sse_lifecycle() -> None:
            replayed: list[str] = []
            async for chunk in bus.subscribe(
                heartbeat_sec=0.1,
                max_events=1,
                include_connected=False,
                last_event_id=ev1["id"],
            ):
                replayed.append(chunk)
            assert len(replayed) == 1
            assert "event: task.done" in replayed[0]
            assert bus.subscriber_count() == 0

            # Verify shutdown wakes blocked subscribers immediately
            got_chunks: list[str] = []

            async def _consumer() -> None:
                async for chunk in bus.subscribe(heartbeat_sec=30.0, include_connected=True):
                    got_chunks.append(chunk)

            task_sub = asyncio.create_task(_consumer())
            await asyncio.sleep(0.05)
            assert bus.subscriber_count() == 1
            t0 = time.monotonic()
            bus.shutdown()
            await asyncio.wait_for(task_sub, timeout=1.0)
            assert time.monotonic() - t0 < 1.0
            assert bus.subscriber_count() == 0
            assert len(got_chunks) == 1 and "event: connected" in got_chunks[0]

        asyncio.run(_verify_sse_lifecycle())

        # 4. Active running task is NOT misclassified as stuck or killed by /api/diagnostics/repair
        running_clip = storage.create_clip_task(
            url="https://example.com/in-flight",
            source_app="web",
            note="",
            clipped_at="2026-12-16T13:00:00+08:00",
        )
        storage.update_task(running_clip["id"], status="processing")
        run_lock = server._get_task_run_lock(running_clip["id"])
        assert run_lock.acquire(blocking=False)
        try:
            diag_live = client.get("/api/diagnostics").json()
            assert diag_live["stuck_tasks_count"] == 0
            rep_live = client.post("/api/diagnostics/repair", json={"action": "recover_stuck_tasks"}).json()
            assert rep_live["results"]["recover_stuck_tasks"]["recovered_count"] == 0
            still_proc = storage.get_task(running_clip["id"])
            assert still_proc is not None and still_proc["status"] == "processing"
        finally:
            run_lock.release()

        # 5. Deleting a clip task while _process_clip_task is in-flight exits cleanly without AssertionError
        vanish_task = storage.create_clip_task(
            url="https://example.com/vanish",
            source_app="web",
            note="",
            clipped_at="2026-12-16T13:05:00+08:00",
        )

        def _clip_then_delete(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            storage.delete_task(vanish_task["id"])
            return {
                "title": "已删除的剪藏",
                "author": "",
                "platform": "web",
                "source_url": "https://example.com/vanish",
                "transcript": "正文内容",
                "duration_sec": 0.0,
                "track": "web-article",
                "note": "",
            }

        monkeypatch.setattr(server.video_clip, "clip_url", _clip_then_delete)
        event_bus.event_bus.reset()
        server._process_clip_task(vanish_task["id"])
        assert storage.get_task(vanish_task["id"]) is None
        recent = event_bus.event_bus.recent_events(limit=20)
        assert not any(ev["type"] == "task.error" for ev in recent)


def test_ask_deduplicates_auto_exported_echo_markdown_across_audio_clip_and_obsidian(
    v16_env: dict[str, Path],
) -> None:
    """Ask My Echoes retrieves voice + clip + external Obsidian note without duplicating Echooooo auto-exports."""
    from datetime import datetime

    today_str = datetime.now().astimezone().strftime("%Y-%m-%d")
    vault_root = v16_env["vault_root"]
    ext_note = vault_root / "Projects" / "QuantumAudioNote.md"
    ext_note.parent.mkdir(parents=True, exist_ok=True)
    ext_note.write_text(
        f"---\ntitle: 量子声纹架构手册\ndate: {today_str}\n---\n\n"
        "# 量子声纹架构手册\n\n"
        "详细记录量子声纹协议的离线检索设计。\n",
        encoding="utf-8",
    )

    with TestClient(server.app) as client:
        _configure_v16(client, v16_env)

        t_audio = storage.create_simulated_audio_task(
            device_id="passport-qa",
            device_name="AI Passport",
            vendor="folotoy",
            transcript="今天通过量子声纹协议完成了离线语音入库测试。",
            duration_sec=12.0,
            recorded_at=f"{today_str}T10:00:00+08:00",
        )
        t_clip = storage.create_clip_task(
            url="https://www.bilibili.com/video/BV1qaTest123",
            source_app="mac_app",
            note="量子声纹协议参考视频",
            clipped_at=f"{today_str}T10:05:00+08:00",
            title="量子声纹协议解析视频",
            platform="bilibili",
        )
        t_clip = storage.update_task(
            t_clip["id"],
            status="done",
            transcript="这期视频深入介绍了量子声纹协议与本地语音转写结合的工程方案。",
        )
        assert t_clip is not None
        exported_clip = server.exporter.export_clip_note(t_clip)
        storage.update_task_metadata(t_clip["id"], {"exported_clip_paths": exported_clip})
        server._refresh_daily_obsidian(today_str)

        memory_ai.clear_obsidian_cache()
        resp = client.post(
            "/api/ask",
            json={
                "question": "量子声纹协议有哪些语音、视频剪藏和 Obsidian 笔记？",
                "days": 90,
                "limit": 10,
                "include_obsidian": True,
            },
        )
        assert resp.status_code == 200, resp.text
        data = resp.json()
        citations = data["citations"]
        kinds = {c["kind"] for c in citations}
        assert {"audio", "clip", "obsidian"} <= kinds

        obs_cits = [c for c in citations if c["kind"] == "obsidian"]
        assert len(obs_cits) == 1
        assert obs_cits[0]["source_path"] == str(ext_note.resolve())
        assert obs_cits[0]["obsidian_url"].startswith("obsidian://open?path=")
        assert any(c["task_id"] == t_audio["id"] for c in citations)
        assert any(c["task_id"] == t_clip["id"] for c in citations)
