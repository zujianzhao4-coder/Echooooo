"""End-to-end verification tests for EchoBean backend."""

from __future__ import annotations

import json
import os
import shutil
import socket
import subprocess
import sys
import time
import uuid
from pathlib import Path
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from backend import asr, server, video_clip  # noqa: E402


def _generate_chinese_m4a(out_dir: Path, text: str = "今天下午三点开产品评审会，记得导出录音豆周报到知识库。") -> Path:
    """Synthesize real Chinese speech via macOS `say` and convert to 16kHz mono .m4a."""
    aiff_path = out_dir / "speech.aiff"
    m4a_path = out_dir / "speech.m4a"
    say_bin = shutil.which("say") or "/usr/bin/say"
    ffmpeg_bin = asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    assert ffmpeg_bin, "ffmpeg must be installed"

    proc_say = subprocess.run(
        [say_bin, "-v", "Tingting", text, "-o", str(aiff_path)],
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    assert proc_say.returncode == 0, f"say failed: {proc_say.stderr}"

    proc_ff = subprocess.run(
        [ffmpeg_bin, "-y", "-i", str(aiff_path), "-ar", "16000", "-ac", "1", "-c:a", "aac", str(m4a_path)],
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    assert proc_ff.returncode == 0 and m4a_path.is_file(), f"ffmpeg failed: {proc_ff.stderr}"
    return m4a_path


@pytest.fixture()
def isolated_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, Path]:
    data_dir = tmp_path / "data"
    obsidian_dir = tmp_path / "Obsidian" / "EchoBean"
    notebooklm_dir = tmp_path / "NotebookLM_Sources"
    sync_dir = tmp_path / "CloudSync"
    data_dir.mkdir(parents=True)
    obsidian_dir.mkdir(parents=True)
    notebooklm_dir.mkdir(parents=True)
    sync_dir.mkdir(parents=True)

    monkeypatch.setenv("ECHOBEAN_DATA_DIR", str(data_dir))
    monkeypatch.delenv("ECHOBEAN_CONFIG", raising=False)
    monkeypatch.setenv("ECHOBEAN_PORT", "18765")
    monkeypatch.setenv("ECHOBEAN_DISABLE_BONJOUR", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_DSH", "1")

    return {
        "tmp": tmp_path,
        "data": data_dir,
        "obsidian": obsidian_dir,
        "notebooklm": notebooklm_dir,
        "sync": sync_dir,
    }


def _configure_paths(client: TestClient, env_dirs: dict[str, Path]) -> None:
    resp = client.post(
        "/api/config",
        json={
            "obsidian_vault_dir": str(env_dirs["obsidian"]),
            "notebooklm_dir": str(env_dirs["notebooklm"]),
            "sync_dirs": [str(env_dirs["sync"])],
            "llm_provider": "offline",
        },
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["obsidian_vault_dir"] == str(env_dirs["obsidian"])
    assert body["notebooklm_dir"] == str(env_dirs["notebooklm"])
    assert body["sync_dirs"] == [str(env_dirs["sync"])]


def test_health_and_config_masking_and_token_auth(isolated_env: dict[str, Path]) -> None:
    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        health = client.get("/api/health")
        assert health.status_code == 200
        h = health.json()
        assert h["ok"] is True
        assert h["service"] == "echobean-backend"
        assert h["asr_ready"] is True
        assert h["yt_dlp_ready"] is True
        assert h["ffmpeg_ready"] is True
        assert h["asr_model"] == "ggml-small.bin"
        assert h["pairing_url"].startswith("echobean://pair?")

        # Set llm_api_key + pairing_token and verify masking + auth enforcement
        upd = client.post(
            "/api/config",
            json={
                "llm_api_key": "sk-secret-value-1234",
                "pairing_token": "bean-token-99",
            },
        )
        assert upd.status_code == 200
        assert upd.json()["llm_api_key"] == "***"

        # Unauthenticated request to protected endpoint must return 401
        unauth = client.get("/api/config")
        assert unauth.status_code == 401

        # Header auth succeeds and preserves secret when posting "***"
        authed = client.post(
            "/api/config",
            headers={"X-EchoBean-Token": "bean-token-99"},
            json={"llm_api_key": "***", "llm_model": "deepseek-v4.1-flash"},
        )
        assert authed.status_code == 200
        assert authed.json()["llm_api_key"] == "***"
        assert authed.json()["llm_model"] == "deepseek-v4.1-flash"

        # Query param auth also works
        q_authed = client.get("/api/tasks?token=bean-token-99")
        assert q_authed.status_code == 200

        # Health endpoint remains reachable and masks pairing_token when unauthenticated
        unauth_health = client.get("/api/health").json()
        assert "bean-token-99" not in unauth_health["pairing_url"]
        auth_health = client.get("/api/health", headers={"X-EchoBean-Token": "bean-token-99"}).json()
        assert "bean-token-99" in auth_health["pairing_url"]


def test_real_chinese_audio_upload_asr_idempotency_and_exports(isolated_env: dict[str, Path]) -> None:
    m4a_path = _generate_chinese_m4a(isolated_env["tmp"])
    test_date = "2026-12-12"
    recorded_at = f"{test_date}T15:00:00+08:00"

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        chunk_id = f"chunk-{uuid.uuid4().hex[:8]}"
        with m4a_path.open("rb") as f:
            resp = client.post(
                "/api/audio/upload?sync=1",
                data={
                    "chunk_id": chunk_id,
                    "recorded_at": recorded_at,
                    "duration_sec": "4.8",
                    "saved_silence_sec": "15.2",
                    "is_highlight": "true",
                    "highlight_note": "产品评审重点",
                    "device_name": "iPhone 16 Pro",
                },
                files={"file": ("speech.m4a", f, "audio/mp4")},
            )
        assert resp.status_code == 200, resp.text
        data = resp.json()
        assert data["ok"] is True
        assert data["status"] == "done"
        assert data["duplicate"] is False
        transcript = data["transcript"]
        assert transcript, "Transcript must be non-empty"
        # Whisper-cli on Tingting speech must recognize core Chinese keywords
        matched = sum(1 for kw in ("下午", "产品", "评审", "录音", "周报", "知识库") if kw in transcript)
        assert matched >= 3, f"Unexpected Chinese ASR transcript: {transcript!r}"

        # Idempotent duplicate check with same chunk_id
        with m4a_path.open("rb") as f:
            dup_resp = client.post(
                "/api/audio/upload?sync=1",
                data={
                    "chunk_id": chunk_id,
                    "recorded_at": recorded_at,
                    "duration_sec": "4.8",
                    "saved_silence_sec": "15.2",
                    "is_highlight": "true",
                    "highlight_note": "产品评审重点",
                },
                files={"file": ("speech.m4a", f, "audio/mp4")},
            )
        assert dup_resp.status_code == 200
        dup = dup_resp.json()
        assert dup["duplicate"] is True
        assert dup["task_id"] == data["task_id"]
        assert dup["transcript"] == transcript

        # Standalone highlight endpoint
        hl_resp = client.post(
            "/api/highlight",
            json={"timestamp": f"{test_date}T15:10:00+08:00", "note": "记得跟进录音豆真机配对"},
        )
        assert hl_resp.status_code == 200
        assert hl_resp.json()["ok"] is True

        # Summarize + Obsidian daily note
        sum_resp = client.post("/api/summarize", json={"date": test_date})
        assert sum_resp.status_code == 200
        sum_data = sum_resp.json()
        assert sum_data["ok"] is True
        assert sum_data["used_llm"] is False
        assert sum_data["llm_backend"] == "offline-structured"
        assert "### 核心对话与待办" in sum_data["summary_markdown"]
        assert "### 视频知识卡片" in sum_data["summary_markdown"]
        assert "### 个人灵感与高光打标" in sum_data["summary_markdown"]
        assert "### 知识主题标签" in sum_data["summary_markdown"]

        obsidian_daily = isolated_env["obsidian"] / "Daily" / f"{test_date}.md"
        assert obsidian_daily.is_file()
        assert obsidian_daily.stat().st_size < 100 * 1024
        daily_text = obsidian_daily.read_text(encoding="utf-8")
        assert daily_text.startswith("---\ndate: 2026-12-12\ntags: [echobean, daily]")
        assert "产品评审重点" in daily_text
        assert "记得跟进录音豆真机配对" in daily_text

        # Mirrored into sync_dirs & Obsidian Sources/
        obsidian_source = isolated_env["obsidian"] / "Sources" / f"{test_date}_Sources.md"
        assert obsidian_source.is_file()
        assert "[[Daily/2026-12-12|2026-12-12 日报]]" in obsidian_source.read_text(encoding="utf-8")
        mirrored_daily = isolated_env["sync"] / "EchoBean" / "Daily" / f"{test_date}.md"
        assert mirrored_daily.is_file()

        # NotebookLM export (daily + weekly)
        nlm_resp = client.post("/api/notebooklm/export", json={"date": test_date, "days": 7})
        assert nlm_resp.status_code == 200
        nlm_data = nlm_resp.json()
        assert nlm_data["ok"] is True
        nlm_daily = isolated_env["notebooklm"] / f"EchoBean_{test_date}.md"
        nlm_week = isolated_env["notebooklm"] / "EchoBean_Week_2026-W50.md"
        assert nlm_daily.is_file()
        assert nlm_week.is_file()
        assert "产品评审重点" in nlm_daily.read_text(encoding="utf-8")
        assert "EchoBean 周期知识汇总" in nlm_week.read_text(encoding="utf-8")
        assert (isolated_env["sync"] / "EchoBean" / "NotebookLM_Sources" / f"EchoBean_{test_date}.md").is_file()

        # GET /api/daily and GET /api/tasks
        daily_api = client.get(f"/api/daily?date={test_date}")
        assert daily_api.status_code == 200
        d_json = daily_api.json()
        assert d_json["stats"]["audio_chunks"] == 1
        assert d_json["stats"]["highlights_count"] == 2
        assert d_json["obsidian_daily_path"] == str(obsidian_daily)
        assert d_json["notebooklm_daily_path"] == str(nlm_daily)

        tasks_api = client.get(f"/api/tasks?date={test_date}&limit=50")
        assert tasks_api.status_code == 200
        assert len(tasks_api.json()["tasks"]) == 2


def test_vtt_parsing_and_dual_track_video_clip(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # 1. Subtitle VTT rolling-caption deduplication check
    sample_vtt = """WEBVTT
Kind: captions
Language: zh-Hans

00:00:01.000 --> 00:00:03.000
欢迎来到

00:00:03.000 --> 00:00:05.000
欢迎来到录音豆

00:00:05.000 --> 00:00:08.000
<c>今天介绍双轨视频剪藏。</c>

00:00:08.000 --> 00:00:10.000
今天介绍双轨视频剪藏。
"""
    parsed = video_clip.parse_vtt(sample_vtt)
    assert parsed == "欢迎来到录音豆\n今天介绍双轨视频剪藏。"

    # 2. Dual-track integration:
    #    - Track 1 (subtitles): mock yt-dlp writing .vtt + JSON metadata
    #    - Track 2 (audio fallback): mock yt-dlp omitting subs and writing real speech .m4a -> real whisper-cli ASR
    sample_m4a = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="欢迎使用录音豆，这是一条视频音频兜底转写测试。",
    )

    def fake_subprocess_run(cmd: list[str], *args: Any, **kwargs: Any) -> subprocess.CompletedProcess[str]:
        exe = Path(cmd[0]).name
        if exe == "yt-dlp":
            url = cmd[-1]
            out_tmpl = cmd[cmd.index("-o") + 1]
            out_dir = Path(out_tmpl).parent

            if "track1" in url:
                if "--skip-download" in cmd:
                    (out_dir / "vid1.zh-Hans.vtt").write_text(sample_vtt, encoding="utf-8")
                    meta = {
                        "id": "vid1",
                        "title": "录音豆字幕剪藏测试",
                        "uploader": "EchoBeanLab",
                        "webpage_url": "https://www.youtube.com/watch?v=track1",
                        "duration": 65.0,
                    }
                    return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(meta), stderr="")

            if "track2" in url:
                if "--skip-download" in cmd:
                    meta = {
                        "id": "vid2",
                        "title": "无字幕视频音频兜底测试",
                        "uploader": "BiliCreator",
                        "webpage_url": "https://www.bilibili.com/video/BVtrack2",
                        "duration": 12.0,
                    }
                    return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps(meta), stderr="")
                # Audio-only Track 2 fallback
                shutil.copy2(sample_m4a, out_dir / "audio.m4a")
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            if "login_required" in url:
                return subprocess.CompletedProcess(
                    cmd,
                    1,
                    stdout="",
                    stderr="ERROR: [Douyin] Sign in to confirm you're not a bot / cookies required",
                )

        return real_subprocess_run(cmd, *args, **kwargs)

    real_subprocess_run = subprocess.run
    monkeypatch.setattr(video_clip.subprocess, "run", fake_subprocess_run)

    test_date = "2026-12-12"
    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        # Track 1 clip
        r1 = client.post(
            "/api/clip",
            json={
                "url": "https://www.youtube.com/watch?v=track1",
                "source_app": "youtube",
                "note": "字幕直出",
                "clipped_at": f"{test_date}T16:00:00+08:00",
                "sync": True,
            },
        )
        assert r1.status_code == 200
        d1 = r1.json()
        assert d1["ok"] is True
        assert d1["status"] == "done"
        assert "今天介绍双轨视频剪藏" in d1["transcript"]

        # Track 2 audio fallback + real whisper-cli ASR
        r2 = client.post(
            "/api/clip",
            json={
                "url": "https://www.bilibili.com/video/BVtrack2",
                "source_app": "bilibili",
                "note": "音频转写兜底",
                "clipped_at": f"{test_date}T16:05:00+08:00",
                "sync": True,
            },
        )
        assert r2.status_code == 200
        d2 = r2.json()
        assert d2["ok"] is True
        assert d2["status"] == "done"
        assert any(k in d2["transcript"] for k in ("录音", "视频", "转写", "测试")), d2["transcript"]

        # Resilient login-required error handling (does not crash server)
        r3 = client.post(
            "/api/clip",
            json={
                "url": "https://www.douyin.com/video/login_required",
                "source_app": "douyin",
                "clipped_at": f"{test_date}T16:10:00+08:00",
                "sync": True,
            },
        )
        assert r3.status_code == 200
        d3 = r3.json()
        assert d3["status"] == "error"
        assert "Cookies" in (d3["error"] or "")

        # Summarize and verify Clip notes + [[Clips/...]] wikilinks in Daily note
        sum_r = client.post("/api/summarize", json={"date": test_date})
        assert sum_r.status_code == 200
        daily_md = (isolated_env["obsidian"] / "Daily" / f"{test_date}.md").read_text(encoding="utf-8")
        assert "[[Clips/2026-12-12_录音豆字幕剪藏测试|" in daily_md
        clip_note = isolated_env["obsidian"] / "Clips" / "2026-12-12_录音豆字幕剪藏测试.md"
        assert clip_note.is_file()
        clip_note_text = clip_note.read_text(encoding="utf-8")
        assert 'source_url: "https://www.youtube.com/watch?v=track1"' in clip_note_text
        assert 'author: "EchoBeanLab"' in clip_note_text


def test_bonjour_registration_lifecycle_and_live_uvicorn(isolated_env: dict[str, Path], monkeypatch: pytest.MonkeyPatch) -> None:
    # Verify real macOS dns-sd -R subprocess starts cleanly and shuts down cleanly
    monkeypatch.setenv("ECHOBEAN_DISABLE_BONJOUR", "0")
    proc = server.start_bonjour(18766)
    assert proc is not None
    time.sleep(0.6)
    assert proc.poll() is None, "dns-sd -R exited prematurely"
    server.stop_bonjour()
    assert proc.poll() is not None, "dns-sd -R was not terminated cleanly"

    # Also test live uvicorn HTTP server on an ephemeral port
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    free_port = sock.getsockname()[1]
    sock.close()

    env = os.environ.copy()
    env["ECHOBEAN_DATA_DIR"] = str(isolated_env["data"])
    env["ECHOBEAN_PORT"] = str(free_port)
    env["ECHOBEAN_HOST"] = "127.0.0.1"
    env.pop("ECHOBEAN_DISABLE_BONJOUR", None)

    srv_proc = subprocess.Popen(
        [sys.executable, "-m", "backend"],
        cwd=str(REPO_ROOT),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    try:
        health_url = f"http://127.0.0.1:{free_port}/api/health"
        last_err: Exception | None = None
        resp = None
        for _ in range(30):
            try:
                resp = httpx.get(health_url, timeout=1.5)
                if resp.status_code == 200:
                    break
            except Exception as exc:
                last_err = exc
            time.sleep(0.25)
        assert resp is not None and resp.status_code == 200, f"Live server unreachable: {last_err}"
        payload = resp.json()
        assert payload["ok"] is True
        assert payload["port"] == free_port
        assert payload["asr_ready"] is True
    finally:
        srv_proc.terminate()
        try:
            srv_proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            srv_proc.kill()
            srv_proc.wait(timeout=3)
