"""End-to-end verification tests for EchoBean backend."""

from __future__ import annotations

import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
import uuid
from datetime import date, datetime
from pathlib import Path
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from backend import asr, config, google_drive_sync, server, storage, summarizer, video_clip  # noqa: E402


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
    monkeypatch.setenv("ECHOBEAN_DISABLE_RCLONE", "1")
    monkeypatch.setenv("ECHOBEAN_CLOUD_STORAGE_DIR", str(tmp_path / "EmptyCloudStorage"))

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
        assert h["asr_engine"] == "sensevoice"
        assert h["asr_model"] == "sensevoice-small"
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
    recorded_at = "2026-12-12T15:00:00+08:00"
    highlight_at = "2026-12-12T15:10:00+08:00"
    test_date = storage.parse_date_str(recorded_at)
    assert storage.parse_date_str(highlight_at) == test_date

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
            json={"timestamp": highlight_at, "note": "记得跟进录音豆真机配对"},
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
        assert daily_text.startswith(f"---\ndate: {test_date}\ntags: [echobean, daily]")
        assert "产品评审重点" in daily_text
        assert "记得跟进录音豆真机配对" in daily_text

        # Mirrored into sync_dirs & Obsidian Sources/
        obsidian_source = isolated_env["obsidian"] / "Sources" / f"{test_date}_Sources.md"
        assert obsidian_source.is_file()
        assert f"[[Daily/{test_date}|{test_date} 日报]]" in obsidian_source.read_text(encoding="utf-8")
        mirrored_daily = isolated_env["sync"] / "EchoBean" / "Daily" / f"{test_date}.md"
        assert mirrored_daily.is_file()

        # NotebookLM export (daily + weekly)
        nlm_resp = client.post("/api/notebooklm/export", json={"date": test_date, "days": 7})
        assert nlm_resp.status_code == 200
        nlm_data = nlm_resp.json()
        assert nlm_data["ok"] is True
        nlm_daily = isolated_env["notebooklm"] / f"EchoBean_{test_date}.md"
        iso_year, iso_week, _ = date.fromisoformat(test_date).isocalendar()
        nlm_week = isolated_env["notebooklm"] / f"EchoBean_Week_{iso_year}-W{iso_week:02d}.md"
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

    clip1_at = "2026-12-12T16:00:00+08:00"
    clip2_at = "2026-12-12T16:05:00+08:00"
    clip3_at = "2026-12-12T16:10:00+08:00"
    test_date = storage.parse_date_str(clip1_at)
    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        # Track 1 clip
        r1 = client.post(
            "/api/clip",
            json={
                "url": "https://www.youtube.com/watch?v=track1",
                "source_app": "youtube",
                "note": "字幕直出",
                "clipped_at": clip1_at,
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
                "clipped_at": clip2_at,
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
                "clipped_at": clip3_at,
                "sync": True,
            },
        )
        assert r3.status_code == 200
        d3 = r3.json()
        assert d3["status"] == "error"
        assert "暂时无法提取" in (d3["error"] or "")
        assert "Cookies" not in (d3["error"] or "")
        assert "Playwright" not in (d3["error"] or "")
        assert d3["clip_error_code"] == "extract_failed"

        # Summarize and verify Clip notes + [[Clips/...]] wikilinks in Daily note
        sum_r = client.post("/api/summarize", json={"date": test_date})
        assert sum_r.status_code == 200
        daily_md = (isolated_env["obsidian"] / "Daily" / f"{test_date}.md").read_text(encoding="utf-8")
        assert f"[[Clips/{test_date}_录音豆字幕剪藏测试|" in daily_md
        clip_note = isolated_env["obsidian"] / "Clips" / f"{test_date}_录音豆字幕剪藏测试.md"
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


def test_detect_cloud_dirs_resolves_writable_gdrive_subfolder(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    cloud_root = isolated_env["tmp"] / "CloudStorage"
    gd1 = cloud_root / "GoogleDrive-alice@gmail.com"
    gd2 = cloud_root / "GoogleDrive-bob@gmail.com"
    sub1 = gd1 / "我的云端硬盘"
    sub2 = gd2 / "My Drive"
    sub1.mkdir(parents=True)
    sub2.mkdir(parents=True)

    # Simulate macOS FileProvider read-only GoogleDrive-* parent mounts (dr-x------)
    gd1.chmod(0o500)
    gd2.chmod(0o500)
    try:
        monkeypatch.setenv("ECHOBEAN_CLOUD_STORAGE_DIR", str(cloud_root))
        detected = config.detect_cloud_dirs()
        assert str(sub1) in detected
        assert str(sub2) in detected
        assert str(gd1) not in detected
        assert str(gd2) not in detected

        desktop_dirs = google_drive_sync.detect_desktop_drive_dirs()
        assert desktop_dirs == sorted([str(sub1), str(sub2)], key=lambda s: s.lower())

        with TestClient(server.app) as client:
            _configure_paths(client, isolated_env)
            cfg_resp = client.get("/api/config")
            assert cfg_resp.status_code == 200
            cfg_json = cfg_resp.json()
            assert cfg_json["gdrive_enabled"] is True
            assert cfg_json["gdrive_mode"] == "auto"
            assert cfg_json["gdrive_remote_folder"] == "Echooooo"
            assert str(sub1) in cfg_json["cloud_dirs_detected"]
    finally:
        gd1.chmod(0o700)
        gd2.chmod(0o700)


def test_llm_test_endpoint_and_fallback_diagnostics(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        # 1. Offline mode test
        off_resp = client.post("/api/llm/test", json={"provider": "offline"})
        assert off_resp.status_code == 200
        off_json = off_resp.json()
        assert off_json["ok"] is True
        assert off_json["llm_backend"] == "offline-structured"
        assert off_json["reply"]
        assert off_json["error"] == ""
        assert isinstance(off_json["latency_ms"], int)

        # 2. Mocked OpenAI-compatible failure -> /api/llm/test reports ok=False + error; /api/summarize captures llm_error
        def fake_post_error(*args: Any, **kwargs: Any) -> Any:
            raise httpx.ConnectError("mocked upstream timeout")

        monkeypatch.setattr(summarizer.httpx, "post", fake_post_error)
        fail_test = client.post(
            "/api/llm/test",
            json={"provider": "openai_compat", "api_key": "sk-test-invalid", "model": "deepseek-chat"},
        )
        assert fail_test.status_code == 200
        ft = fail_test.json()
        assert ft["ok"] is False
        assert ft["llm_backend"] == "openai_compat:deepseek-chat"
        assert "mocked upstream timeout" in ft["error"]

        client.post("/api/config", json={"llm_api_key": "sk-test-invalid"})
        sum_fail = client.post("/api/summarize", json={"date": "2026-12-13", "provider": "openai_compat"})
        assert sum_fail.status_code == 200
        sf = sum_fail.json()
        assert sf["used_llm"] is False
        assert sf["llm_backend"] == "offline-structured"
        assert "openai_compat" in sf["llm_error"]
        assert "mocked upstream timeout" in sf["llm_error"]

        # 3. DEEPSEEK_API_KEY env fallback (when config llm_api_key is empty)
        client.post("/api/config", json={"llm_api_key": ""})
        captured_headers: dict[str, str] = {}

        class FakeResp:
            def raise_for_status(self) -> None:
                return None

            def json(self) -> dict[str, Any]:
                return {"choices": [{"message": {"content": "连接正常"}}]}

        def fake_post_ok(url: str, *, json: Any = None, headers: dict[str, str] | None = None, timeout: float = 45.0) -> FakeResp:
            captured_headers.update(headers or {})
            return FakeResp()

        monkeypatch.setenv("DEEPSEEK_API_KEY", "sk-env-fallback-key")
        monkeypatch.setattr(summarizer.httpx, "post", fake_post_ok)
        env_test = client.post("/api/llm/test", json={"provider": "openai_compat"})
        assert env_test.status_code == 200
        assert env_test.json()["ok"] is True
        assert env_test.json()["reply"] == "连接正常"
        assert captured_headers.get("Authorization") == "Bearer sk-env-fallback-key"

        # 4. dsh headless invocation flags, cwd=data_dir, stdin=DEVNULL, locale & PATH
        recorded_dsh_call: dict[str, Any] = {}

        def fake_dsh_run(cmd: list[str], *args: Any, **kwargs: Any) -> subprocess.CompletedProcess[str]:
            recorded_dsh_call["cmd"] = cmd
            recorded_dsh_call["kwargs"] = kwargs
            return subprocess.CompletedProcess(cmd, 0, stdout="连接正常\n", stderr="")

        monkeypatch.setattr(summarizer, "_find_dsh_binary", lambda: "/usr/local/bin/dsh")
        monkeypatch.setattr(summarizer.subprocess, "run", fake_dsh_run)

        dsh_test = client.post("/api/llm/test", json={"provider": "dsh"})
        assert dsh_test.status_code == 200
        dj = dsh_test.json()
        assert dj["ok"] is True
        assert dj["llm_backend"] == "dsh"
        assert dj["reply"] == "连接正常"
        assert recorded_dsh_call["cmd"][:6] == [
            "/usr/local/bin/dsh",
            "headless",
            "--permission-mode",
            "read-only",
            "--approval-policy",
            "never",
        ]
        assert recorded_dsh_call["kwargs"]["stdin"] == subprocess.DEVNULL
        assert recorded_dsh_call["kwargs"]["cwd"] == str(isolated_env["data"])
        assert recorded_dsh_call["kwargs"]["timeout"] == 45
        assert recorded_dsh_call["kwargs"]["env"]["LANG"] == "en_US.UTF-8"
        assert recorded_dsh_call["kwargs"]["env"]["LC_ALL"] == "en_US.UTF-8"
        assert "/opt/homebrew/bin" in recorded_dsh_call["kwargs"]["env"]["PATH"]


def test_gdrive_status_and_dual_mode_sync(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    highlight_at = "2026-12-13T10:00:00+08:00"
    test_date = storage.parse_date_str(highlight_at)

    # When neither desktop nor rclone is available -> active_mode="none" with clear setup_hint
    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        empty_status = client.get("/api/gdrive/status")
        assert empty_status.status_code == 200
        es = empty_status.json()
        assert es["desktop_available"] is False
        assert es["rclone_available"] is False
        assert es["active_mode"] == "none"
        assert es["setup_hint"]

    # Now mount fake read-only GoogleDrive-* with writable 我的云端硬盘 + mocked rclone
    cloud_root = isolated_env["tmp"] / "CloudStorage"
    gd_root = cloud_root / "GoogleDrive-test@gmail.com"
    gd_drive = gd_root / "我的云端硬盘"
    gd_drive.mkdir(parents=True)
    gd_root.chmod(0o500)

    rclone_calls: list[list[str]] = []

    def fake_rclone_run(cmd: list[str], *args: Any, **kwargs: Any) -> subprocess.CompletedProcess[str]:
        rclone_calls.append(cmd)
        if cmd[1] == "listremotes":
            return subprocess.CompletedProcess(cmd, 0, stdout="ugreen:\ngdrive-main:\n", stderr="")
        if cmd[1:3] == ["config", "show"]:
            return subprocess.CompletedProcess(
                cmd,
                0,
                stdout="[ugreen]\ntype = webdav\n\n[gdrive-main]\ntype = drive\n",
                stderr="",
            )
        if cmd[1] == "copy":
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
        return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="unknown rclone cmd")

    try:
        monkeypatch.setenv("ECHOBEAN_CLOUD_STORAGE_DIR", str(cloud_root))
        monkeypatch.delenv("ECHOBEAN_DISABLE_RCLONE", raising=False)
        monkeypatch.setattr(google_drive_sync, "_find_rclone_binary", lambda: "/opt/homebrew/bin/rclone")
        monkeypatch.setattr(google_drive_sync.subprocess, "run", fake_rclone_run)

        with TestClient(server.app) as client:
            _configure_paths(client, isolated_env)

            st_resp = client.get("/api/gdrive/status")
            assert st_resp.status_code == 200
            st = st_resp.json()
            assert st["desktop_available"] is True
            assert st["desktop_dirs"] == [str(gd_drive)]
            assert st["rclone_available"] is True
            assert st["rclone_remotes"] == ["gdrive-main:", "ugreen:"]
            assert st["active_mode"] == "both"
            assert st["remote_folder"] == "Echooooo"
            assert st["setup_hint"] == ""

            # Create daily note + highlight + NotebookLM export (should auto-sync Desktop files)
            hl = client.post("/api/highlight", json={"timestamp": highlight_at, "note": "云端同步验证"})
            assert hl.status_code == 200
            sum_r = client.post("/api/summarize", json={"date": test_date, "provider": "offline"})
            assert sum_r.status_code == 200
            nlm_r = client.post("/api/notebooklm/export", json={"date": test_date, "days": 7})
            assert nlm_r.status_code == 200

            assert (gd_drive / "Echooooo" / "Daily" / f"{test_date}.md").is_file()
            assert (gd_drive / "Echooooo" / "Sources" / f"{test_date}_Sources.md").is_file()
            assert (gd_drive / "Echooooo" / "NotebookLM_Sources" / f"EchoBean_{test_date}.md").is_file()

            # Explicit dual-mode sync via POST /api/gdrive/sync
            rclone_calls.clear()
            sync_resp = client.post("/api/gdrive/sync", json={"date": test_date, "mode": "auto"})
            assert sync_resp.status_code == 200
            sr = sync_resp.json()
            assert sr["ok"] is True
            assert sr["mode"] == "desktop+rclone"
            assert sr["errors"] == []
            assert any("gdrive-main:Echooooo/Daily" in item for item in sr["synced_files"])
            assert any("gdrive-main:Echooooo/NotebookLM_Sources" in item for item in sr["synced_files"])

            copy_cmds = [c for c in rclone_calls if len(c) > 1 and c[1] == "copy"]
            assert any(c[3] == "gdrive-main:Echooooo/Daily" for c in copy_cmds)
            assert any(c[3] == "gdrive-main:Echooooo/Sources" for c in copy_cmds)
            assert any(c[3] == "gdrive-main:Echooooo/NotebookLM_Sources" for c in copy_cmds)

            # Verify rclone error handling surfaces concise error without crashing
            def fake_rclone_fail(cmd: list[str], *args: Any, **kwargs: Any) -> subprocess.CompletedProcess[str]:
                if cmd[1] == "listremotes":
                    return subprocess.CompletedProcess(cmd, 0, stdout="gdrive-main:\n", stderr="")
                if cmd[1:3] == ["config", "show"]:
                    return subprocess.CompletedProcess(cmd, 0, stdout="[gdrive-main]\ntype = drive\n", stderr="")
                if cmd[1] == "copy":
                    return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="ERROR: oauth token expired")
                return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="")

            monkeypatch.setattr(google_drive_sync.subprocess, "run", fake_rclone_fail)
            err_resp = client.post("/api/gdrive/sync", json={"date": test_date, "mode": "rclone"})
            assert err_resp.status_code == 200
            er = err_resp.json()
            assert er["ok"] is False
            assert er["mode"] == "rclone"
            assert er["errors"]
            assert "oauth token expired" in er["errors"][0]
    finally:
        gd_root.chmod(0o700)


def _generate_low_energy_noise_m4a(out_dir: Path, amplitude: float = 0.0018, duration_sec: float = 2.0) -> Path:
    """Generate a -55 dBFS low-energy noise .m4a file to verify Step A silence gate."""
    import wave
    import numpy as np

    wav_path = out_dir / "noise_55dbfs.wav"
    m4a_path = out_dir / "noise_55dbfs.m4a"
    sr = 16000
    rng = np.random.default_rng(42)
    samples = rng.normal(0.0, amplitude / 1.8, size=int(sr * duration_sec))
    samples = np.clip(samples, -amplitude, amplitude)
    pcm = (samples * 32767.0).astype(np.int16)
    with wave.open(str(wav_path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(pcm.tobytes())

    ffmpeg_bin = asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    assert ffmpeg_bin
    proc = subprocess.run(
        [ffmpeg_bin, "-y", "-i", str(wav_path), "-ar", "16000", "-ac", "1", "-c:a", "aac", str(m4a_path)],
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    assert proc.returncode == 0 and m4a_path.is_file(), f"ffmpeg noise encode failed: {proc.stderr}"
    return m4a_path


def test_utc_to_local_timezone_conversion(isolated_env: dict[str, Path], monkeypatch: pytest.MonkeyPatch) -> None:
    """UTC timestamps must convert to local timezone (Asia/Shanghai +08:00 -> 2026-12-14 00:13)."""
    if not hasattr(time, "tzset"):
        pytest.skip("time.tzset() is unavailable on this platform")

    m4a_path = _generate_chinese_m4a(isolated_env["tmp"], text="凌晨测试语音切片时区转换。")
    utc_ts = "2026-12-13T16:13:00Z"
    expected_date = "2026-12-14"

    try:
        with monkeypatch.context() as mp:
            mp.setenv("TZ", "Asia/Shanghai")
            time.tzset()

            with TestClient(server.app) as client:
                _configure_paths(client, isolated_env)

                with m4a_path.open("rb") as f:
                    up = client.post(
                        "/api/audio/upload?sync=1",
                        data={
                            "chunk_id": f"utc-{uuid.uuid4().hex[:8]}",
                            "recorded_at": utc_ts,
                            "duration_sec": "2.4",
                            "saved_silence_sec": "5.0",
                            "is_highlight": "true",
                            "highlight_note": "凌晨灵感记录",
                        },
                        files={"file": ("utc.m4a", f, "audio/mp4")},
                    )
                assert up.status_code == 200, up.text
                assert up.json()["ok"] is True

                # Must appear under local date 2026-12-14 with local_hhmm 00:13 (NOT 2026-12-13 / 16:13)
                tasks_13 = client.get("/api/tasks?date=2026-12-13").json()["tasks"]
                assert tasks_13 == []

                tasks_14 = client.get(f"/api/tasks?date={expected_date}").json()["tasks"]
                assert len(tasks_14) == 1
                t = tasks_14[0]
                assert t["local_hhmm"] == "00:13"
                assert t["title"] == "语音切片 00:13"
                assert t["created_at"].startswith("2026-12-14T00:13:00")

                # Highlight with UTC timestamp also converts to local date/time
                hl = client.post(
                    "/api/highlight",
                    json={"timestamp": "2026-12-13T16:20:00Z", "note": "跨日高光校验"},
                )
                assert hl.status_code == 200

                sum_resp = client.post("/api/summarize", json={"date": expected_date, "provider": "offline"})
                assert sum_resp.status_code == 200
                sum_md = sum_resp.json()["summary_markdown"]
                assert "`00:13`" in sum_md
                assert "`00:20`" in sum_md
                assert "16:13" not in sum_md
                assert "16:20" not in sum_md

                daily_md = (isolated_env["obsidian"] / "Daily" / f"{expected_date}.md").read_text(encoding="utf-8")
                assert "### 00:13" in daily_md
                assert "### 16:13" not in daily_md

                nlm_resp = client.post("/api/notebooklm/export", json={"date": expected_date, "days": 1})
                assert nlm_resp.status_code == 200
                nlm_md = (isolated_env["notebooklm"] / f"EchoBean_{expected_date}.md").read_text(encoding="utf-8")
                assert "[00:13" in nlm_md
                assert "[16:13" not in nlm_md
    finally:
        # Restore process C timezone state after monkeypatch restores TZ env var
        time.tzset()


def test_anti_hallucination_silence_gate_and_sensevoice_accuracy(isolated_env: dict[str, Path]) -> None:
    """Verify -55 dBFS noise skips ASR, hallucination filter cleans artifacts, and SenseVoice transcribes cleanly."""
    # 1. Post-ASR hallucination filter unit checks
    assert asr.clean_transcript("中文字幕:YK") == ""
    assert asr.clean_transcript("请不吝点赞 订阅转发 打赏支持明镜与点点") == ""
    assert asr.clean_transcript("字幕由Amara.org提供 谢谢观看！") == ""
    assert asr.clean_transcript("以下是普通话简体中文对话记录。今天讨论项目排期。") == "今天讨论项目排期。"
    assert asr.clean_transcript("<|zh|><|NEUTRAL|><|Speech|><|withitn|>你好世界。") == "你好世界。"
    assert asr.clean_transcript("啊", duration_sec=0.8) == ""
    assert asr.clean_transcript("。", duration_sec=0.9) == ""

    noise_m4a = _generate_low_energy_noise_m4a(isolated_env["tmp"])
    mixed_m4a = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="今天下午三点开产品评审会，用 Python 和 Obsidian 整理项目周报。",
    )
    noise_recorded_at = "2026-12-14T09:00:00+08:00"
    speech_recorded_at = "2026-12-14T09:05:00+08:00"
    test_date = storage.parse_date_str(speech_recorded_at)

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        # 2. Pure -55 dBFS noise must skip ASR cleanly with empty transcript
        with noise_m4a.open("rb") as f:
            noise_resp = client.post(
                "/api/audio/upload?sync=1",
                data={
                    "chunk_id": f"noise-{uuid.uuid4().hex[:8]}",
                    "recorded_at": noise_recorded_at,
                    "duration_sec": "2.0",
                },
                files={"file": ("noise.m4a", f, "audio/mp4")},
            )
        assert noise_resp.status_code == 200, noise_resp.text
        nd = noise_resp.json()
        assert nd["ok"] is True
        assert nd["status"] == "done"
        assert nd["transcript"] == ""

        # 3. Real Chinese + English speech must use sensevoice with 0 hallucinations
        with mixed_m4a.open("rb") as f:
            speech_resp = client.post(
                "/api/audio/upload?sync=1",
                data={
                    "chunk_id": f"sv-{uuid.uuid4().hex[:8]}",
                    "recorded_at": speech_recorded_at,
                    "duration_sec": "4.5",
                },
                files={"file": ("mixed.m4a", f, "audio/mp4")},
            )
        assert speech_resp.status_code == 200, speech_resp.text
        sd = speech_resp.json()
        assert sd["ok"] is True
        assert sd["status"] == "done"
        transcript = sd["transcript"]
        assert transcript
        for bad in ("中文字幕", "请不吝点赞", "打赏支持", "明镜与点点", "<|"):
            assert bad not in transcript
        matched = sum(1 for kw in ("下午", "产品", "评审", "周报", "Python") if kw.lower() in transcript.lower())
        assert matched >= 3, f"Unexpected SenseVoice mixed transcript: {transcript!r}"

        tasks = client.get(f"/api/tasks?date={test_date}").json()["tasks"]
        speech_task = next(t for t in tasks if t["id"] == sd["task_id"])
        assert speech_task["asr_engine"] == "sensevoice"


def test_segment_audio_retranscribe_delete_and_structured_summary(isolated_env: dict[str, Path]) -> None:
    """Verify GET /audio, POST /retranscribe, DELETE /segments/{id}, and summary_structured."""
    m4a_path = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="记得今天完成语音分段回放和结构化总结接口开发。",
    )
    recorded_at = "2026-12-14T10:30:00+08:00"
    test_date = storage.parse_date_str(recorded_at)
    expected_hhmm = storage.format_hhmm(recorded_at)

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        with m4a_path.open("rb") as f:
            up = client.post(
                "/api/audio/upload?sync=1",
                data={
                    "chunk_id": f"seg-{uuid.uuid4().hex[:8]}",
                    "recorded_at": recorded_at,
                    "duration_sec": "4.2",
                    "is_highlight": "true",
                    "highlight_note": "接口联调重点",
                },
                files={"file": ("seg.m4a", f, "audio/mp4")},
            )
        assert up.status_code == 200
        seg_id = up.json()["task_id"]

        # Verify task API fields
        tasks = client.get(f"/api/tasks?date={test_date}").json()["tasks"]
        assert len(tasks) == 1
        t = tasks[0]
        assert t["local_hhmm"] == expected_hhmm
        assert t["has_audio"] is True
        assert t["audio_url"] == f"/api/segments/{seg_id}/audio"
        assert t["asr_engine"] == "sensevoice"

        # 1. Audio streaming endpoint
        audio_resp = client.get(f"/api/segments/{seg_id}/audio")
        assert audio_resp.status_code == 200
        assert audio_resp.headers["content-type"].startswith("audio/mp4")
        assert len(audio_resp.content) == m4a_path.stat().st_size

        assert client.get("/api/segments/audio_nonexistent/audio").status_code == 404

        # 2. Retranscribe with mlx-whisper, then back to default sensevoice
        re_mlx = client.post(f"/api/segments/{seg_id}/retranscribe", json={"engine": "mlx-whisper"})
        assert re_mlx.status_code == 200, re_mlx.text
        mlx_body = re_mlx.json()
        assert mlx_body["ok"] is True
        assert mlx_body["task"]["asr_engine"] == "mlx-whisper"
        assert mlx_body["task"]["transcript"]

        re_sv = client.post(f"/api/segments/{seg_id}/retranscribe", json={})
        assert re_sv.status_code == 200, re_sv.text
        sv_body = re_sv.json()
        assert sv_body["ok"] is True
        assert sv_body["task"]["asr_engine"] == "sensevoice"
        assert sv_body["task"]["transcript"]

        # 3. Structured summary in POST /api/summarize and GET /api/daily
        sum_resp = client.post("/api/summarize", json={"date": test_date, "provider": "offline"})
        assert sum_resp.status_code == 200
        sum_json = sum_resp.json()
        ss = sum_json["summary_structured"]
        assert isinstance(ss["overview"], str) and ss["overview"]
        assert isinstance(ss["key_points"], list) and len(ss["key_points"]) >= 1
        assert isinstance(ss["todos"], list) and len(ss["todos"]) >= 1
        assert isinstance(ss["todos"][0]["done"], bool)
        assert isinstance(ss["video_cards"], list)
        assert isinstance(ss["highlights"], list) and len(ss["highlights"]) == 1
        assert ss["highlights"][0]["time"] == expected_hhmm
        assert ss["highlights"][0]["note"] == "接口联调重点"
        assert "#echobean" in ss["tags"]

        daily_resp = client.get(f"/api/daily?date={test_date}")
        assert daily_resp.status_code == 200
        daily_json = daily_resp.json()
        assert len(daily_json["tasks"]) == 1
        assert daily_json["tasks"][0]["id"] == seg_id
        assert daily_json["summary_structured"]["highlights"][0]["note"] == "接口联调重点"

        # 4. Delete segment removes DB record, audio file, and refreshes Obsidian note
        del_resp = client.delete(f"/api/segments/{seg_id}")
        assert del_resp.status_code == 200
        assert del_resp.json() == {"ok": True, "deleted_id": seg_id}

        assert client.get(f"/api/segments/{seg_id}/audio").status_code == 404
        assert client.get(f"/api/tasks?date={test_date}").json()["tasks"] == []
        audio_files_left = list((isolated_env["data"] / "audio").glob("*"))
        assert audio_files_left == []
        daily_md = (isolated_env["obsidian"] / "Daily" / f"{test_date}.md").read_text(encoding="utf-8")
        assert "接口联调重点" not in daily_md


def test_detect_lan_ip_skips_clash_fake_ip(monkeypatch: pytest.MonkeyPatch) -> None:
    """Verify detect_lan_ip rejects Clash TUN 198.18.0.1 and prefers physical LAN IP."""
    assert server._is_usable_lan_ipv4("198.18.0.1") is False
    assert server._is_usable_lan_ipv4("198.19.12.34") is False
    assert server._is_usable_lan_ipv4("127.0.0.1") is False
    assert server._is_usable_lan_ipv4("169.254.1.2") is False
    assert server._is_usable_lan_ipv4("192.168.31.91") is True

    class _FakeSocket:
        def __init__(self, *_args: object, **_kwargs: object) -> None:
            self._ip = "198.18.0.1"

        def connect(self, addr: tuple[str, int]) -> None:
            self._ip = "198.18.0.1" if addr[0] == "8.8.8.8" else "198.18.0.2"

        def getsockname(self) -> tuple[str, int]:
            return (self._ip, 12345)

        def close(self) -> None:
            return None

    monkeypatch.setattr(server.sys, "platform", "darwin")
    monkeypatch.setattr(
        server.subprocess,
        "run",
        lambda cmd, **_kwargs: subprocess.CompletedProcess(
            cmd,
            0,
            stdout="192.168.31.91\n" if cmd[-1] == "en0" else "",
            stderr="",
        ),
    )
    monkeypatch.setattr(server.socket, "socket", _FakeSocket)
    assert server.detect_lan_ip() == "192.168.31.91"

    # Non-darwin fallback skips 198.18.0.1 even if UDP probe hits Clash TUN first
    monkeypatch.setattr(server.sys, "platform", "linux")
    monkeypatch.setattr(
        server.socket,
        "getaddrinfo",
        lambda *_args, **_kwargs: [(socket.AF_INET, socket.SOCK_DGRAM, 0, "", ("192.168.50.10", 0))],
    )
    assert server.detect_lan_ip() == "192.168.50.10"


def test_pluggable_cloud_asr_config_masking_and_transcription(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify cloud ASR presets, API key masking, /api/asr/test, and mocked cloud transcription."""
    from backend import transcriber

    m4a_path = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="云端低价识别接口联调成功。",
    )
    captured: dict[str, Any] = {}

    def fake_httpx_post(url: str, data: dict[str, Any] | None = None, files: Any = None, headers: dict[str, str] | None = None, **_kwargs: Any) -> Any:
        captured["url"] = url
        captured["model"] = (data or {}).get("model")
        captured["auth"] = (headers or {}).get("Authorization")

        class _Resp:
            status_code = 200
            headers = {"content-type": "application/json"}
            text = '{"text":"云端低价识别接口联调成功。"}'

            def raise_for_status(self) -> None:
                return None

            def json(self) -> dict[str, Any]:
                return {"text": "云端低价识别接口联调成功。"}

        return _Resp()

    monkeypatch.setattr(transcriber.httpx, "post", fake_httpx_post)

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        patch_r = client.post(
            "/api/config",
            json={
                "asr_mode": "cloud",
                "asr_engine": "cloud",
                "asr_cloud_preset": "siliconflow",
                "asr_cloud_base_url": "https://api.siliconflow.cn/v1",
                "asr_cloud_model": "FunAudioLLM/SenseVoiceSmall",
                "asr_cloud_api_key": "dummy-asr-test-key-1234",
            },
        )
        assert patch_r.status_code == 200
        assert patch_r.json()["asr_cloud_api_key"] == "***"
        assert patch_r.json()["asr_mode"] == "cloud"

        # Submitting *** preserves existing cloud ASR key
        preserve_r = client.post(
            "/api/config",
            json={"asr_cloud_api_key": "***", "asr_cloud_preset": "groq", "asr_cloud_base_url": "https://api.groq.com/openai/v1", "asr_cloud_model": "whisper-large-v3-turbo"},
        )
        assert preserve_r.status_code == 200
        assert preserve_r.json()["asr_cloud_api_key"] == "***"

        test_r = client.post("/api/asr/test", json={"mode": "cloud"})
        assert test_r.status_code == 200
        test_body = test_r.json()
        assert test_body["ok"] is True
        assert test_body["asr_engine"] == "cloud"
        assert captured["url"] == "https://api.groq.com/openai/v1/audio/transcriptions"
        assert captured["model"] == "whisper-large-v3-turbo"
        assert captured["auth"] == "Bearer dummy-asr-test-key-1234"

        with m4a_path.open("rb") as fh:
            up = client.post(
                "/api/audio/upload?sync=1",
                data={"chunk_id": f"cloud-{uuid.uuid4().hex[:8]}", "recorded_at": "2026-12-14T11:00:00+08:00"},
                files={"file": ("cloud.m4a", fh, "audio/mp4")},
            )
        assert up.status_code == 200
        assert up.json()["ok"] is True
        assert "云端低价识别接口联调成功" in up.json()["transcript"]


def test_esp32_ingest_pcm16_http_and_websocket(isolated_env: dict[str, Path]) -> None:
    """Verify POST /api/ingest/audio (pcm16 + X-Device-Token + idempotency) and WS /ws/ingest/esp32."""
    m4a_path = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="硬件录音板正在通过局域网传输语音切片。",
    )
    pcm_path = isolated_env["tmp"] / "esp32_raw.pcm"
    proc = subprocess.run(
        ["ffmpeg", "-y", "-i", str(m4a_path), "-ar", "16000", "-ac", "1", "-f", "s16le", str(pcm_path)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert proc.returncode == 0 and pcm_path.is_file()
    pcm_bytes = pcm_path.read_bytes()

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        client.post("/api/config", json={"pairing_token": "dev-secret-token"})

        # Unauthorized without token
        unauth = client.post(
            "/api/ingest/audio?sync=1",
            data={"device_type": "esp32", "device_id": "esp32-s3-01", "session_id": "s1", "seq": "1", "codec": "pcm16"},
            files={"file": ("chunk.pcm", pcm_bytes, "application/octet-stream")},
        )
        assert unauth.status_code == 401

        headers = {"X-Device-Token": "dev-secret-token"}
        r1 = client.post(
            "/api/ingest/audio?sync=1",
            headers=headers,
            data={
                "device_type": "esp32",
                "device_id": "esp32-s3-01",
                "session_id": "s1",
                "seq": "1",
                "codec": "pcm16",
                "sample_rate": "16000",
                "channels": "1",
                "recorded_at": "2026-12-14T12:15:00+08:00",
            },
            files={"file": ("chunk.pcm", pcm_bytes, "application/octet-stream")},
        )
        assert r1.status_code == 200, r1.text
        d1 = r1.json()
        assert d1["ok"] is True
        assert d1["duplicate"] is False
        assert d1["device_type"] == "esp32"
        assert d1["codec"] == "pcm16"
        assert d1["seq"] == 1
        assert any(k in d1["transcript"] for k in ("硬件", "录音", "传输", "切片")), d1["transcript"]

        # Playable WAV generated from raw PCM16
        audio_play = client.get(f"/api/segments/{d1['task_id']}/audio", headers=headers)
        assert audio_play.status_code == 200
        assert audio_play.headers["content-type"].startswith("audio/wav")

        # Duplicate retry with same (session_id, seq) is idempotent
        r_dup = client.post(
            "/api/ingest/audio?sync=1",
            headers=headers,
            data={"device_type": "esp32", "device_id": "esp32-s3-01", "session_id": "s1", "seq": "1", "codec": "pcm16"},
            files={"file": ("chunk.pcm", pcm_bytes, "application/octet-stream")},
        )
        assert r_dup.status_code == 200
        assert r_dup.json()["duplicate"] is True
        assert r_dup.json()["task_id"] == d1["task_id"]

        # WebSocket streaming PCM16 ingestion
        with client.websocket_connect("/ws/ingest/esp32?token=dev-secret-token") as ws:
            ws.send_json(
                {
                    "type": "start",
                    "device_type": "esp32",
                    "device_id": "esp32-s3-02",
                    "session_id": "ws-sess-1",
                    "codec": "pcm16",
                    "sample_rate": 16000,
                    "channels": 1,
                    "chunk_sec": 30,
                    "sync": True,
                }
            )
            ready = ws.receive_json()
            assert ready["ok"] is True and ready["event"] == "ready"
            ws.send_bytes(pcm_bytes)
            ws.send_json({"type": "flush"})
            committed = ws.receive_json()
            assert committed["ok"] is True
            assert committed["event"] == "chunk_committed"
            assert committed["seq"] == 1
            assert any(k in committed["transcript"] for k in ("硬件", "录音", "传输", "切片")), committed["transcript"]
            ws.send_json({"type": "stop"})


def test_share_payload_parser_and_4level_clip_fallbacks(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify share-text parsing, XHS image-text note, XHS 300031 error, web article, and clip retry."""
    from backend import video_clipper

    # 1. extract_share_payload() on Douyin, Xiaohongshu, and Bilibili share copy
    dy = video_clip.extract_share_payload(
        "6.64 复制打开抖音，看看【ROAYER的作品】GPT6.3 抖音工作台 # chatgpt # ... https://v.douyin.com/N3aHdQk5yzA/ HiP:/ q@e.od 03/28 :9pm"
    )
    assert dy["url"] == "https://v.douyin.com/N3aHdQk5yzA/"
    assert dy["caption_author"] == "ROAYER"
    assert dy["caption_title"] == "GPT6.3 抖音工作台 # chatgpt"

    dy2 = video_clip.extract_share_payload(
        "AI 指挥官 Felix：不到 2MB，我们给AI重做 Blender # bl... https://v.douyin.com/9Q2zSgfY8Ig/ t@E.ho 07/03 :8pm WZm:/"
    )
    assert dy2["url"] == "https://v.douyin.com/9Q2zSgfY8Ig/"
    assert "t@E.ho" not in dy2["caption_title"] and "WZm:/" not in dy2["caption_title"]
    assert "不到 2MB" in dy2["caption_title"]

    xhs = video_clip.extract_share_payload(
        "92 【高效学习工作流 - 小红书】 😆 AbCd1234 😆 https://xhslink.com/o/xyz12345，复制本条信息，打开【小红书】App查看精彩内容！"
    )
    assert xhs["url"] == "https://xhslink.com/o/xyz12345"
    assert xhs["caption_title"] == "高效学习工作流"
    assert xhs["caption_author"] == ""

    bili = video_clip.extract_share_payload("【开源项目推荐】本地语音助手实战 https://b23.tv/abc123。")
    assert bili["url"] == "https://b23.tv/abc123"
    assert "本地语音助手实战" in bili["caption_title"]

    assert video_clip.detect_platform("https://v.douyin.com/N3aHdQk5yzA/", source_app="mac_app") == "douyin"
    assert video_clip.detect_platform("https://www.xiaohongshu.com/explore/6b1275c9000000001600a08b", source_app="mac_app") == "xiaohongshu"
    assert video_clip.detect_platform("https://www.bilibili.com/video/BV1GJ411x7h7", source_app="ios") == "bilibili"

    # Douyin aweme/detail JSON & modal_id normalization (covers MSE blob:<url> videos)
    assert (
        video_clipper._normalize_douyin_url("https://www.douyin.com/discover?modal_id=7718467414081843648")
        == "https://www.douyin.com/video/7718467414081843648"
    )
    aw_fields = video_clipper._extract_douyin_aweme_fields(
        {
            "aweme_detail": {
                "desc": "不到2MB重做Blender #开源",
                "author": {"nickname": "AI指挥官Felix"},
                "video": {
                    "duration": 170030,
                    "play_addr": {"url_list": ["https://v26-web.douyinvod.com/test/video.mp4"]},
                },
            }
        }
    )
    assert aw_fields["author"] == "AI指挥官Felix"
    assert aw_fields["stream_urls"] == ["https://v26-web.douyinvod.com/test/video.mp4"]
    assert aw_fields["duration_sec"] == 170.03

    # 2. Xiaohongshu image-text note HTML / __INITIAL_STATE__ extraction (track="note-text", 0 video formats error)
    xhs_state = {
        "note": {
            "noteDetailMap": {
                "67890": {
                    "note": {
                        "title": "本地语音知识库搭建指南",
                        "desc": "第一步安装SenseVoice，第二步接入Obsidian。",
                        "user": {"nickname": "知识库达人"},
                        "tagList": [{"name": "AI工具"}, {"name": "Obsidian"}],
                        "imageList": [{"url": "https://ci.xiaohongshu.com/1.jpg"}, {"url": "https://ci.xiaohongshu.com/2.jpg"}],
                    }
                }
            }
        }
    }
    xhs_html = f"""<!doctype html><html><head><title>本地语音知识库搭建指南 - 小红书</title></head>
    <body><script>window.__INITIAL_STATE__={json.dumps(xhs_state, ensure_ascii=False)};</script></body></html>"""

    # 3. Generic web article HTML extraction
    article_html = """<!doctype html><html><head>
    <title>EchoBean Architecture Notes</title>
    <meta name="author" content="EchoAuthor" />
    </head><body>
    <nav>Home | About</nav>
    <main><article>
      <h1>Local-First Voice Notes</h1>
      <p>EchoBean captures voice segments locally without cloud lock-in.</p>
      <p>Markdown exports sync directly into Obsidian vaults.</p>
    </article></main>
    </body></html>"""

    def fake_ytdlp_unsupported(cmd: list[str], *args: Any, **kwargs: Any) -> subprocess.CompletedProcess[str]:
        if Path(cmd[0]).name == "yt-dlp":
            url = cmd[-1]
            if "xiaohongshu.com" in url:
                return subprocess.CompletedProcess(
                    cmd,
                    1,
                    stdout="",
                    stderr="ERROR: [Xiaohongshu] No video formats found!; please report this issue on https://github.com/yt-dlp/yt-dlp",
                )
            return subprocess.CompletedProcess(
                cmd,
                1,
                stdout="",
                stderr="ERROR: Unsupported URL: https://example.com/post",
            )
        return subprocess.run(cmd, *args, **kwargs)

    monkeypatch.setattr(video_clip.subprocess, "run", fake_ytdlp_unsupported)

    xhs_blocked_mode = {"blocked": False}

    class _FakeResp:
        def __init__(self, url: str, text: str, status_code: int = 200) -> None:
            self.url = url
            self.text = text
            self.status_code = status_code

        def raise_for_status(self) -> None:
            if self.status_code >= 400:
                raise httpx.HTTPStatusError("err", request=httpx.Request("GET", self.url), response=httpx.Response(self.status_code))

    class _FakeStreamResp:
        def __init__(self, final_url: str) -> None:
            self.url = final_url

        def __enter__(self) -> "_FakeStreamResp":
            return self

        def __exit__(self, *_args: Any) -> None:
            return None

    class _FakeHttpxClient:
        def __init__(self, *_args: Any, **_kwargs: Any) -> None:
            pass

        def __enter__(self) -> "_FakeHttpxClient":
            return self

        def __exit__(self, *_args: Any) -> None:
            return None

        def stream(self, _method: str, url: str) -> _FakeStreamResp:
            if "xhslink.com" in url:
                return _FakeStreamResp("https://www.xiaohongshu.com/explore/67890?xsec_token=ok")
            return _FakeStreamResp(url)

        def get(self, url: str) -> _FakeResp:
            if "xiaohongshu.com" in url:
                if xhs_blocked_mode["blocked"]:
                    return _FakeResp(
                        "https://www.xiaohongshu.com/404?error_code=300031&error_msg=%E5%BD%93%E5%89%8D%E7%AC%94%E8%AE%B0%E6%9A%82%E6%97%B6%E6%97%A0%E6%B3%95%E6%B5%8F%E8%A7%88",
                        "<html><title>404</title><body>当前笔记暂时无法浏览</body></html>",
                    )
                return _FakeResp("https://www.xiaohongshu.com/explore/67890?xsec_token=ok", xhs_html)
            return _FakeResp(url, article_html)

    monkeypatch.setattr(video_clipper.httpx, "Client", _FakeHttpxClient)

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        test_date = "2026-12-14"

        # XHS image-text note via mixed share text -> status="done", track="note-text"
        r_xhs = client.post(
            "/api/clip",
            json={
                "url": "92 【本地语音知识库搭建指南 - 小红书】 😆 AbCd1234 😆 https://xhslink.com/o/testnote 复制本条信息，打开【小红书】App查看精彩内容！",
                "clipped_at": f"{test_date}T14:00:00+08:00",
                "sync": True,
            },
        )
        assert r_xhs.status_code == 200, r_xhs.text
        dx = r_xhs.json()
        assert dx["ok"] is True
        assert dx["status"] == "done"
        assert dx["track"] == "note-text"
        assert dx["title"] == "本地语音知识库搭建指南"
        assert dx["author"] == "知识库达人"
        assert "第一步安装SenseVoice" in dx["transcript"]
        assert "#AI工具" in dx["transcript"]
        assert "附图：2 张" in dx["transcript"]
        assert "No video formats" not in (dx["error"] or "")

        # Generic web article fallback -> track="web-article", status="done"
        r_web = client.post(
            "/api/clip",
            json={
                "url": "https://example.com/articles/echobean-notes。",
                "clipped_at": f"{test_date}T14:05:00+08:00",
                "sync": True,
            },
        )
        assert r_web.status_code == 200, r_web.text
        dw = r_web.json()
        assert dw["ok"] is True
        assert dw["status"] == "done"
        assert dw["track"] == "web-article"
        assert dw["title"] == "EchoBean Architecture Notes"
        assert dw["author"] == "EchoAuthor"
        assert "Local-First Voice Notes" in dw["transcript"]
        assert "Obsidian vaults" in dw["transcript"]

        # XHS 300031 error -> clean actionable Chinese error, 0 yt-dlp traceback/GitHub URL, then retry recovers
        xhs_blocked_mode["blocked"] = True
        r_err = client.post(
            "/api/clip",
            json={
                "url": "6.64 【保留分享标题 - 小红书】 https://www.xiaohongshu.com/explore/6b1275c9000000001600a08b",
                "note": "稍后重试卡片",
                "clipped_at": f"{test_date}T14:10:00+08:00",
                "sync": True,
            },
        )
        assert r_err.status_code == 200
        de = r_err.json()
        assert de["status"] == "error"
        assert de["title"] == "保留分享标题"
        assert "完整分享链接" in (de["error"] or "")
        assert "xsec_token" not in (de["error"] or "")
        assert "Cookies" not in (de["error"] or "")
        assert "github.com/yt-dlp" not in (de["error"] or "")
        assert "Traceback" not in (de["error"] or "")

        # Retry via POST /api/clip/{task_id}/retry and POST /api/segments/{id}/retranscribe
        xhs_blocked_mode["blocked"] = False
        retry_r = client.post(f"/api/clip/{de['task_id']}/retry")
        assert retry_r.status_code == 200, retry_r.text
        dr = retry_r.json()
        assert dr["ok"] is True
        assert dr["status"] == "done"
        assert dr["task"]["title"] == "本地语音知识库搭建指南"

        re_r = client.post(f"/api/segments/{de['task_id']}/retranscribe")
        assert re_r.status_code == 200, re_r.text
        assert re_r.json()["ok"] is True
        assert re_r.json()["task"]["status"] == "done"


def test_force_transcribe_soft_speech_and_session_metadata(isolated_env: dict[str, Path]) -> None:
    """Verify soft -46 dBFS speech is skipped under auto-VAD, rescued by force_transcribe=True, and persists session fields."""
    import wave
    import numpy as np

    loud_m4a = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="手动停止录音片段需要完整保留并提高音量识别。",
    )
    raw_wav = isolated_env["tmp"] / "loud.wav"
    soft_wav = isolated_env["tmp"] / "soft_46dbfs.wav"
    soft_m4a = isolated_env["tmp"] / "soft_46dbfs.m4a"

    ffmpeg_bin = asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    assert ffmpeg_bin
    assert (
        subprocess.run(
            [ffmpeg_bin, "-y", "-i", str(loud_m4a), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(raw_wav)],
            capture_output=True,
            check=False,
        ).returncode
        == 0
    )

    with wave.open(str(raw_wav), "rb") as wf:
        sr = wf.getframerate()
        pcm = np.frombuffer(wf.readframes(wf.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0

    # Scale signal so p95 frame RMS sits around -46 dBFS and peak_amp < 0.012 (caught by Step A auto-VAD gate)
    target_peak = 0.009
    cur_peak = float(np.max(np.abs(pcm))) or 1.0
    scaled = np.clip(pcm * (target_peak / cur_peak), -1.0, 1.0)
    with wave.open(str(soft_wav), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes((scaled * 32767.0).astype(np.int16).tobytes())

    assert (
        subprocess.run(
            [ffmpeg_bin, "-y", "-i", str(soft_wav), "-ar", "16000", "-ac", "1", "-c:a", "aac", str(soft_m4a)],
            capture_output=True,
            check=False,
        ).returncode
        == 0
    )

    auto_recorded_at = "2026-12-14T18:00:00+08:00"
    force_recorded_at = "2026-12-14T18:05:00+08:00"
    test_date = storage.parse_date_str(force_recorded_at)
    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        # 1. Default auto-VAD (force_transcribe=false) skips low-energy soft clip
        with soft_m4a.open("rb") as fh:
            auto_r = client.post(
                "/api/audio/upload?sync=1",
                data={
                    "chunk_id": f"soft-auto-{uuid.uuid4().hex[:8]}",
                    "recorded_at": auto_recorded_at,
                    "session_id": "sess-manual-01",
                    "session_label": "晚间复盘",
                    "force_transcribe": "false",
                },
                files={"file": ("soft.m4a", fh, "audio/mp4")},
            )
        assert auto_r.status_code == 200, auto_r.text
        auto_body = auto_r.json()
        assert auto_body["transcript"] == ""
        assert auto_body["session_id"] == "sess-manual-01"
        assert auto_body["session_label"] == "晚间复盘"

        # 2. Retranscribe on that task uses force_transcribe=True -> dynaudnorm rescues soft speech
        re_r = client.post(f"/api/segments/{auto_body['task_id']}/retranscribe", json={})
        assert re_r.status_code == 200, re_r.text
        re_task = re_r.json()["task"]
        assert re_task["transcript"], "force_transcribe on retranscribe should rescue -46 dBFS speech"
        assert any(k in re_task["transcript"] for k in ("手动", "停止", "录音", "识别")), re_task["transcript"]

        # 3. Direct upload with force_transcribe=true bypasses Step A immediately + persists session metadata
        with soft_m4a.open("rb") as fh:
            force_r = client.post(
                "/api/audio/upload?sync=1",
                data={
                    "chunk_id": f"soft-force-{uuid.uuid4().hex[:8]}",
                    "recorded_at": force_recorded_at,
                    "session_id": "sess-manual-02",
                    "session_label": "手动分段测试",
                    "force_transcribe": "true",
                },
                files={"file": ("soft_force.m4a", fh, "audio/mp4")},
            )
        assert force_r.status_code == 200, force_r.text
        fb = force_r.json()
        assert fb["ok"] is True
        assert fb["transcript"], "force_transcribe=true upload must not drop soft speech"
        assert any(k in fb["transcript"] for k in ("手动", "停止", "录音", "识别")), fb["transcript"]

        # 4. /api/tasks exposes session_id, session_label, device_type
        tasks = client.get(f"/api/tasks?date={test_date}").json()["tasks"]
        t_force = next(t for t in tasks if t["id"] == fb["task_id"])
        assert t_force["session_id"] == "sess-manual-02"
        assert t_force["session_label"] == "手动分段测试"
        assert t_force["device_type"] == "ios"


def _encode_raw_ima_adpcm(pcm_samples: Any) -> bytes:
    """Encode signed 16-bit mono PCM samples into raw headerless IMA ADPCM (low nibble first)."""
    from backend import transcriber

    step_table = transcriber._IMA_STEP_TABLE
    index_table = transcriber._IMA_INDEX_TABLE
    predictor = 0
    step_index = 0
    out = bytearray()
    low_nibble: int | None = None

    for raw_sample in pcm_samples:
        sample = int(raw_sample)
        step = step_table[step_index]
        diff = sample - predictor
        nibble = 0
        if diff < 0:
            nibble = 8
            diff = -diff
        mask = 4
        temp_step = step
        for bit in (4, 2, 1):
            if diff >= temp_step:
                nibble |= bit
                diff -= temp_step
            temp_step >>= 1

        delta = step >> 3
        if nibble & 4:
            delta += step
        if nibble & 2:
            delta += step >> 1
        if nibble & 1:
            delta += step >> 2
        predictor = predictor - delta if (nibble & 8) else predictor + delta
        predictor = max(-32768, min(32767, predictor))
        step_index = max(0, min(88, step_index + index_table[nibble]))

        if low_nibble is None:
            low_nibble = nibble
        else:
            out.append((low_nibble & 0x0F) | ((nibble & 0x0F) << 4))
            low_nibble = None

    if low_nibble is not None:
        out.append(low_nibble & 0x0F)
    return bytes(out)


def test_device_registry_heartbeat_and_online_status(isolated_env: dict[str, Path]) -> None:
    """Verify POST /api/devices/register, heartbeat auto-upsert, and dynamic online calculation."""
    from datetime import datetime, timedelta
    from backend import storage

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        client.post("/api/config", json={"pairing_token": "dev-bus-token"})
        headers = {"X-EchoBean-Token": "dev-bus-token"}

        assert client.get("/api/devices").status_code == 401

        # 1. Explicit registration
        reg = client.post(
            "/api/devices/register",
            headers=headers,
            json={
                "device_id": "plaud-note-01",
                "vendor": "plaud",
                "device_name": "Plaud Note Pro",
                "firmware_version": "v2.3.1",
                "battery_pct": 88,
                "storage_free_mb": 4096.5,
                "transport": "wifi",
                "ip_address": "192.168.1.42",
                "metadata": {"serial": "PN-001"},
            },
        )
        assert reg.status_code == 200, reg.text
        dev = reg.json()["device"]
        assert dev["device_id"] == "plaud-note-01"
        assert dev["vendor"] == "plaud"
        assert dev["battery_pct"] == 88
        assert dev["online"] is True

        # 2. Heartbeat auto-upserts an unseen device with sensible defaults
        hb_new = client.post(
            "/api/devices/omi-collar-99/heartbeat",
            headers=headers,
            json={"battery_pct": 72, "transport": "ble_relay"},
        )
        assert hb_new.status_code == 200, hb_new.text
        omi_dev = hb_new.json()["device"]
        assert omi_dev["vendor"] == "omi"
        assert omi_dev["transport"] == "ble_relay"
        assert omi_dev["battery_pct"] == 72
        assert omi_dev["online"] is True

        # 3. Backdate plaud-note-01 last_seen_at by 10 minutes -> offline under 180s window
        stale_ts = (datetime.now().astimezone() - timedelta(minutes=10)).isoformat(timespec="seconds")
        storage.upsert_device("plaud-note-01", last_seen_at=stale_ts)

        listed = client.get("/api/devices", headers=headers)
        assert listed.status_code == 200
        body = listed.json()
        assert body["ok"] is True
        assert body["online_count"] == 1
        by_id = {d["device_id"]: d for d in body["devices"]}
        assert by_id["plaud-note-01"]["online"] is False
        assert by_id["omi-collar-99"]["online"] is True

        # 4. Subsequent heartbeat brings plaud-note-01 back online and updates metrics
        hb_back = client.post(
            "/api/devices/plaud-note-01/heartbeat",
            headers=headers,
            json={"battery_pct": 95, "storage_free_mb": 3500.0},
        )
        assert hb_back.status_code == 200
        assert hb_back.json()["device"]["online"] is True
        assert hb_back.json()["device"]["battery_pct"] == 95
        assert client.get("/api/devices", headers=headers).json()["online_count"] == 2


def test_pending_mac_recording_retry_reuses_durable_file_and_recording_day(
    isolated_env: dict[str, Path], monkeypatch: pytest.MonkeyPatch
) -> None:
    """A lost native upload reply followed by a retry/fallback must not create a new recording."""
    import io
    import wave

    sample = io.BytesIO()
    with wave.open(sample, "wb") as wav:
        wav.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
        wav.writeframes(b"\x00\x00" * 800)
    audio = sample.getvalue()
    queued: list[str] = []
    monkeypatch.setattr(server, "_submit_task", lambda task_id, *a, **kw: queued.append(task_id))
    storage.reset_init_cache()
    client = TestClient(server.app)  # exercise the real routes/storage without starting optional services
    hardware_id = "mac_mic_example_1700000000_1644"
    recorded = datetime(2026, 1, 15, 23, 58).astimezone().isoformat()
    fields = {"device_id": "mac-mic", "recorded_at": recorded}

    def upload(path: str, data: dict[str, str]) -> dict[str, Any]:
        response = client.post(path, data={**fields, **data}, files={"file": ("memo.wav", audio, "audio/wav")})
        assert response.status_code == 200
        return response.json()

    primary = {"vendor": "mac_mic", "hardware_file_id": hardware_id}
    first = upload("/api/ingest/file", primary)
    again = upload("/api/ingest/file", primary)
    legacy = upload("/api/ingest/audio", {
        "device_type": "mac_mic", "codec": "wav", "chunk_id": f"hw_mac_mic_mac-mic_{hardware_id}"
    })
    assert first["safe_to_delete"] and not first["duplicate"]
    assert again["safe_to_delete"] and again["duplicate"]
    assert legacy["audio_saved"] and legacy["duplicate"]
    assert first["task_id"] == again["task_id"] == legacy["task_id"]
    assert queued == [first["task_id"]]
    tasks = storage.list_tasks(date_str="2026-01-15")
    assert len(tasks) == 1 and Path(tasks[0]["audio_path"]).read_bytes() == audio


def test_plaud_ingest_file_adpcm_codec_and_ws_stream(isolated_env: dict[str, Path]) -> None:
    """Verify POST /api/ingest/file idempotency/safe_to_delete, ADPCM codec, plaud_bridge, and WS /ws/ingest/stream."""
    import wave
    import numpy as np
    from adapters.plaud import plaud_bridge

    m4a_path = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="这是一段 Plaud 通话录音文件，测试无线快传幂等落盘。",
    )
    speech_wav = isolated_env["tmp"] / "adpcm_src.wav"
    ima_wav = isolated_env["tmp"] / "adpcm_ima.wav"
    ffmpeg_bin = asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    assert ffmpeg_bin
    assert (
        subprocess.run(
            [ffmpeg_bin, "-y", "-i", str(m4a_path), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(speech_wav)],
            capture_output=True,
            check=False,
        ).returncode
        == 0
    )
    assert (
        subprocess.run(
            [ffmpeg_bin, "-y", "-i", str(speech_wav), "-c:a", "adpcm_ima_wav", str(ima_wav)],
            capture_output=True,
            check=False,
        ).returncode
        == 0
    )
    with wave.open(str(speech_wav), "rb") as wf:
        pcm_samples = np.frombuffer(wf.readframes(wf.getnframes()), dtype=np.int16)
    raw_adpcm_bytes = _encode_raw_ima_adpcm(pcm_samples)

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        test_date = "2026-12-14"

        # 1. POST /api/ingest/file with hardware_file_id & capture_mode=call
        with m4a_path.open("rb") as fh:
            r1 = client.post(
                "/api/ingest/file?sync=1",
                data={
                    "hardware_file_id": "rec-20261214-001",
                    "device_id": "plaud-note-01",
                    "vendor": "plaud",
                    "device_name": "Plaud Note",
                    "recorded_at": f"{test_date}T11:20:00+08:00",
                    "capture_mode": "call",
                    "is_highlight": "true",
                    "highlight_note": "客户电话会议",
                },
                files={"file": ("call_001.m4a", fh, "audio/mp4")},
            )
        assert r1.status_code == 200, r1.text
        d1 = r1.json()
        assert d1["ok"] is True
        assert d1["segment_id"] == d1["task_id"]
        assert d1["hardware_file_id"] == "rec-20261214-001"
        assert d1["duplicate"] is False
        assert d1["status"] == "done"
        assert d1["capture_mode"] == "call"
        assert d1["safe_to_delete"] is True
        assert any(k in d1["transcript"] for k in ("通话", "录音", "文件", "无线", "测试")), d1["transcript"]

        # Idempotent retry with same hardware_file_id
        with m4a_path.open("rb") as fh:
            r_dup = client.post(
                "/api/ingest/file?sync=1",
                data={
                    "hardware_file_id": "rec-20261214-001",
                    "device_id": "plaud-note-01",
                    "vendor": "plaud",
                    "capture_mode": "call",
                },
                files={"file": ("call_001.m4a", fh, "audio/mp4")},
            )
        assert r_dup.status_code == 200
        dd = r_dup.json()
        assert dd["duplicate"] is True
        assert dd["task_id"] == d1["task_id"]
        assert dd["safe_to_delete"] is True

        # 2. plaud_bridge upload + cleanup ack verification
        bridge_dir = isolated_env["tmp"] / "plaud_pulled"
        bridge_dir.mkdir()
        shutil.copy2(m4a_path, bridge_dir / "meeting_02.m4a")
        ack_path = isolated_env["tmp"] / "cleanup_ack.json"
        entries = plaud_bridge.discover_directory_entries(bridge_dir, device_id="plaud-note-01", capture_mode="ambient")
        bridge_res = plaud_bridge.sync_plaud_recordings(
            entries,
            server_url="http://testserver",
            sync=True,
            cleanup_out=ack_path,
            client=client,
        )
        assert bridge_res["ok"] is True
        assert bridge_res["uploaded_count"] == 1
        assert bridge_res["cleanup_ack_records"][0]["safe_to_delete"] is True
        assert ack_path.is_file()

        # 3. ADPCM WAV ingestion via POST /api/ingest/audio
        with ima_wav.open("rb") as fh:
            r_adpcm_wav = client.post(
                "/api/ingest/audio?sync=1",
                data={
                    "device_type": "omi",
                    "device_id": "omi-ble-01",
                    "codec": "adpcm",
                    "battery_pct": "81",
                    "firmware_version": "1.2.0",
                    "transport": "ble_relay",
                    "recorded_at": f"{test_date}T11:25:00+08:00",
                },
                files={"file": ("omi_wav.adpcm", fh, "application/octet-stream")},
            )
        assert r_adpcm_wav.status_code == 200, r_adpcm_wav.text
        assert r_adpcm_wav.json()["ok"] is True
        assert r_adpcm_wav.json()["codec"] == "adpcm"
        assert any(k in r_adpcm_wav.json()["transcript"] for k in ("通话", "录音", "文件", "无线", "测试"))

        # 4. Raw headerless IMA ADPCM streaming over WS /ws/ingest/stream
        with client.websocket_connect("/ws/ingest/stream") as ws:
            ws.send_json(
                {
                    "type": "start",
                    "device_type": "omi",
                    "device_id": "omi-ble-01",
                    "session_id": "stream-adpcm-1",
                    "codec": "adpcm",
                    "sample_rate": 16000,
                    "channels": 1,
                    "chunk_sec": 30,
                    "transport": "ble_relay",
                    "sync": True,
                }
            )
            ready = ws.receive_json()
            assert ready["ok"] is True and ready["event"] == "ready"
            ws.send_bytes(raw_adpcm_bytes)
            ws.send_json({"type": "flush"})
            committed = ws.receive_json()
            assert committed["ok"] is True
            assert committed["event"] == "chunk_committed"
            assert committed["codec"] == "adpcm"
            assert any(k in committed["transcript"] for k in ("通话", "录音", "文件", "无线", "测试")), committed["transcript"]
            ws.send_json({"type": "stop"})

        # Device registry should have recorded ingests automatically (2 unique chunks on plaud-note-01, 2 on omi-ble-01)
        devices = {d["device_id"]: d for d in client.get("/api/devices").json()["devices"]}
        assert devices["plaud-note-01"]["chunks_ingested"] == 2
        assert devices["omi-ble-01"]["chunks_ingested"] == 2
        assert devices["omi-ble-01"]["transport"] == "ble_relay"
        assert devices["omi-ble-01"]["battery_pct"] == 81


def test_webhook_ingest_text_and_audio_url(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify POST /api/ingest/webhook supports text notes, mocked audio_url ASR, and validation."""
    m4a_path = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="自动化工作流推送了一段外部语音消息。",
    )
    m4a_bytes = m4a_path.read_bytes()

    class _FakeAudioResp:
        status_code = 200
        headers = {"content-type": "audio/mp4", "content-length": str(len(m4a_bytes))}
        content = m4a_bytes

        def raise_for_status(self) -> None:
            return None

    monkeypatch.setattr(server.httpx, "get", lambda *_args, **_kwargs: _FakeAudioResp())

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        txt_recorded_at = "2026-12-14T13:00:00+08:00"
        aud_recorded_at = "2026-12-14T13:05:00+08:00"
        url_recorded_at = "2026-12-14T13:10:00+08:00"
        test_date = storage.parse_date_str(txt_recorded_at)

        # 1. Empty payload rejected with 400
        bad = client.post("/api/ingest/webhook", json={})
        assert bad.status_code == 400

        # 2. Text webhook creates done task + Obsidian note
        txt_r = client.post(
            "/api/ingest/webhook",
            json={
                "text": "会议结论：下周二发布 Stage 11 硬件总线。",
                "title": "Raycast 速记推送",
                "source_app": "raycast",
                "note": "来自快捷键",
                "recorded_at": txt_recorded_at,
            },
        )
        assert txt_r.status_code == 200, txt_r.text
        td = txt_r.json()
        assert td["ok"] is True
        assert td["status"] == "done"
        assert td["title"] == "Raycast 速记推送"
        assert "Stage 11" in td["transcript"]
        daily_md = (isolated_env["obsidian"] / "Daily" / f"{test_date}.md").read_text(encoding="utf-8")
        assert "Raycast 速记推送" in daily_md

        # 3. Audio URL webhook downloads & transcribes
        aud_r = client.post(
            "/api/ingest/webhook",
            json={
                "audio_url": "https://cdn.example.com/voice/note_01.m4a?token=abc",
                "source_app": "shortcuts",
                "recorded_at": aud_recorded_at,
                "sync": True,
            },
        )
        assert aud_r.status_code == 200, aud_r.text
        ad = aud_r.json()
        assert ad["ok"] is True
        assert ad["kind"] == "audio"
        assert ad["status"] == "done"
        assert any(k in ad["transcript"] for k in ("工作流", "外部", "语音", "消息")), ad["transcript"]

        # 4. Clip URL webhook routes through video_clip pipeline
        monkeypatch.setattr(
            video_clip,
            "clip_url",
            lambda raw, **_kw: {
                "title": "Webhook 剪藏测试",
                "author": "EchoTester",
                "platform": "web",
                "source_url": "https://example.com/clip",
                "transcript": "网页剪藏正文内容。",
                "duration_sec": 0.0,
                "note": _kw.get("note", ""),
                "track": "web-article",
                "asr_engine": None,
            },
        )
        url_r = client.post(
            "/api/ingest/webhook",
            json={
                "url": "https://example.com/clip",
                "source_app": "n8n",
                "recorded_at": url_recorded_at,
                "sync": True,
            },
        )
        assert url_r.status_code == 200, url_r.text
        ud = url_r.json()
        assert ud["ok"] is True
        assert ud["kind"] == "clip"
        assert ud["status"] == "done"
        assert ud["title"] == "Webhook 剪藏测试"


def test_plaud_token_exchange_and_secret_masking(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify Plaud config masking, unconfigured guide response, and mocked OAuth token exchange."""
    captured: dict[str, Any] = {}

    class _FakeTokenResp:
        status_code = 200
        content = b'{"access_token":"plaud-oauth-tok-xyz","expires_in":3600}'

        def raise_for_status(self) -> None:
            return None

        def json(self) -> dict[str, Any]:
            return {"access_token": "plaud-oauth-tok-xyz", "expires_in": 3600, "token_type": "Bearer"}

    def fake_post(url: str, *, json: Any = None, headers: Any = None, timeout: float = 10.0) -> _FakeTokenResp:
        captured["url"] = url
        captured["json"] = json
        captured["headers"] = headers
        return _FakeTokenResp()

    monkeypatch.delenv("PLAUD_CLIENT_ID", raising=False)
    monkeypatch.delenv("PLAUD_API_KEY", raising=False)
    monkeypatch.setattr(server.httpx, "post", fake_post)

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        # 1. Unconfigured returns actionable setup guide with HTTP 200
        unconf = client.post("/api/integrations/plaud/token", json={})
        assert unconf.status_code == 200
        ub = unconf.json()
        assert ub["ok"] is False
        assert ub["configured"] is False
        assert ub["setup_guide"] == "docs/PLAUD_ADAPTER.md"
        assert "自动监听文件夹" in ub["hint"]

        # 2. Save Plaud credentials via POST /api/config and check masking + '***' preservation
        upd = client.post(
            "/api/config",
            json={
                "plaud_client_id": "plaud-cid-123",
                "plaud_api_key": "plaud-secret-999",
                "plaud_api_base": "https://mock.plaud.test/api/",
            },
        )
        assert upd.status_code == 200
        assert upd.json()["plaud_api_key"] == "***"
        assert upd.json()["plaud_api_base"] == "https://mock.plaud.test/api"

        pres = client.post("/api/config", json={"plaud_api_key": "***"})
        assert pres.status_code == 200
        assert pres.json()["plaud_api_key"] == "***"
        assert config.load_config().plaud_api_key == "plaud-secret-999"

        # 3. Configured token exchange hits {api_base}/oauth/token cleanly
        tok = client.post("/api/integrations/plaud/token", json={})
        assert tok.status_code == 200
        tb = tok.json()
        assert tb["ok"] is True
        assert tb["configured"] is True
        assert tb["access_token"] == "plaud-oauth-tok-xyz"
        assert tb["expires_in"] == 3600
        assert captured["url"] == "https://mock.plaud.test/api/oauth/token"
        assert captured["json"]["client_id"] == "plaud-cid-123"
        assert captured["json"]["client_secret"] == "plaud-secret-999"


def test_watch_folder_real_chinese_asr_and_sha256_dedup(isolated_env: dict[str, Path]) -> None:
    """Verify WatchFolderService config, real Chinese speech ASR, stability check, and SHA-256 deduplication."""
    watch_dir = isolated_env["tmp"] / "PlaudDrop"
    watch_dir.mkdir(parents=True)

    m4a_path = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="录音笔导出的会议音频已经自动进入监听目录。",
    )
    dropped_file = watch_dir / "plaud_export_01.m4a"
    shutil.copy2(m4a_path, dropped_file)
    # Zero-byte incomplete file must be skipped cleanly
    (watch_dir / "empty_pending.wav").write_bytes(b"")

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        # 1. Configure watch folder via PUT /api/watch-folder/config (also checks clamping of poll_sec)
        cfg_r = client.put(
            "/api/watch-folder/config",
            json={"enabled": True, "folders": [str(watch_dir)], "poll_sec": 1},
        )
        assert cfg_r.status_code == 200, cfg_r.text
        cb = cfg_r.json()
        assert cb["ok"] is True
        assert cb["enabled"] is True
        assert cb["running"] is True
        assert cb["poll_sec"] == 2
        assert cb["folders"] == [str(watch_dir)]

        # 2. Trigger immediate scan with sync=True -> real SenseVoice transcript
        scan1 = client.post("/api/watch-folder/scan", json={"sync": True})
        assert scan1.status_code == 200, scan1.text
        s1 = scan1.json()
        assert s1["ok"] is True
        assert s1["ingested_count"] == 1
        assert s1["skipped_count"] == 1  # empty_pending.wav skipped
        assert len(s1["ingested_tasks"]) == 1
        task_info = s1["ingested_tasks"][0]
        assert task_info["status"] == "done"
        assert any(k in task_info["transcript"] for k in ("录音", "会议", "音频", "监听", "导出")), task_info["transcript"]

        # 3. Rescan (and even copy identical bytes under a new filename) -> SHA-256 deduplicates cleanly
        shutil.copy2(dropped_file, watch_dir / "plaud_export_01_copy.m4a")
        scan2 = client.post("/api/watch-folder/scan", json={"sync": True})
        assert scan2.status_code == 200
        s2 = scan2.json()
        assert s2["ingested_count"] == 0
        assert s2["skipped_count"] >= 2

        # 4. Status reflects processed_count=1 and recent_files
        st = client.get("/api/watch-folder/status")
        assert st.status_code == 200
        sb = st.json()
        assert sb["ok"] is True
        assert sb["processed_count"] == 1
        assert len(sb["recent_files"]) == 1
        assert sb["recent_files"][0]["file_name"] == "plaud_export_01.m4a"

        # 5. Polling stability check skips freshly-written file on poll 1, ingests once stable on poll 2
        from adapters.watch_folder.watcher import WatchFolderService

        stable_dir = isolated_env["tmp"] / "StableCheck"
        stable_dir.mkdir()
        wav_file = stable_dir / "fresh_clip.wav"
        ffmpeg_bin = asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
        assert ffmpeg_bin
        assert (
            subprocess.run(
                [ffmpeg_bin, "-y", "-i", str(m4a_path), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(wav_file)],
                capture_output=True,
                check=False,
            ).returncode
            == 0
        )
        seen_hashes: set[str] = set()
        ingested_calls: list[str] = []
        poll_svc = WatchFolderService(
            folders=[str(stable_dir)],
            poll_sec=5,
            enabled=True,
            min_file_age_sec=60.0,
            is_seen_callback=lambda sha, _cid: sha in seen_hashes,
            mark_seen_callback=lambda **kw: seen_hashes.add(kw["file_sha256"]),
            ingest_callback=lambda **kw: (ingested_calls.append(kw["filename"]), {"task_id": "t_1", "status": "done", "duplicate": False})[1],
        )
        p1 = poll_svc.scan_now(sync=False, skip_stability_check=False)
        assert p1["ingested_count"] == 0
        assert ingested_calls == []
        p2 = poll_svc.scan_now(sync=False, skip_stability_check=False)
        assert p2["ingested_count"] == 1
        assert ingested_calls == ["fresh_clip.wav"]


def test_models_status_and_download_progress_and_bundled_binary(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify bundled binary priority, /api/models/status, and atomic mirror /api/models/download."""
    from contextlib import contextmanager
    from backend import models_manager, transcriber

    custom_models = isolated_env["tmp"] / "custom_models"
    bundled_bin = isolated_env["tmp"] / "bundled_bin"
    bundled_bin.mkdir(parents=True)
    bundled_ffmpeg = bundled_bin / "ffmpeg"
    bundled_ffmpeg.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    bundled_ffmpeg.chmod(0o755)

    # 1. Verify ECHOBEAN_BUNDLED_BIN_DIR takes precedence over PATH and Homebrew
    monkeypatch.setenv("ECHOBEAN_BUNDLED_BIN_DIR", str(bundled_bin))
    assert asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",)) == str(bundled_ffmpeg)

    # 1b. Verify frozen __main__.main() calls multiprocessing.freeze_support() and passes FastAPI app object
    import multiprocessing
    import uvicorn
    from backend import __main__ as backend_main

    called: dict[str, Any] = {}
    monkeypatch.setattr(backend_main.sys, "frozen", True, raising=False)
    monkeypatch.setattr(multiprocessing, "freeze_support", lambda: called.setdefault("freeze_support", True))
    monkeypatch.setattr(
        uvicorn,
        "run",
        lambda app_arg, **kw: called.update({"app_arg": app_arg, "kw": kw}),
    )
    backend_main.main()
    assert called.get("freeze_support") is True
    assert called.get("app_arg") is server.app
    monkeypatch.setattr(backend_main.sys, "frozen", False, raising=False)

    # 2. Verify Path(sys.executable).parent / "bin" also takes precedence when ECHOBEAN_BUNDLED_BIN_DIR is unset
    rt_dir = isolated_env["tmp"] / "backend-runtime"
    (rt_dir / "bin").mkdir(parents=True)
    rt_ffmpeg = rt_dir / "bin" / "ffmpeg"
    rt_ffmpeg.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    rt_ffmpeg.chmod(0o755)
    monkeypatch.delenv("ECHOBEAN_BUNDLED_BIN_DIR", raising=False)
    monkeypatch.setattr(transcriber.sys, "executable", str(rt_dir / "echobean-backend"))
    assert asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",)) == str(rt_ffmpeg)

    # Restore bundled dir for status check + runtime_mode
    monkeypatch.setenv("ECHOBEAN_BUNDLED_BIN_DIR", str(bundled_bin))
    monkeypatch.setenv("ECHOBEAN_MODELS_DIR", str(custom_models))
    monkeypatch.setenv("ECHOBEAN_RUNTIME_MODE", "bundled")

    tokens_payload = b"0 0\n1 <unk>\n2 test\n" * 16
    model_chunks = [b"A" * 1024, b"B" * 1024, b"C" * 1024, b"D" * 1024]
    model_payload = b"".join(model_chunks)
    seen_urls: list[str] = []
    mid_stream_snapshots: list[dict[str, Any]] = []
    sv_dir = custom_models / "sensevoice-small"

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        client.post("/api/config", json={"pairing_token": "model-token-12"})
        headers = {"X-EchoBean-Token": "model-token-12"}

        # Auth enforced on both model endpoints
        assert client.get("/api/models/status").status_code == 401
        assert client.post("/api/models/download").status_code == 401

        st0_r = client.get("/api/models/status", headers=headers)
        assert st0_r.status_code == 200, st0_r.text
        st0 = st0_r.json()
        assert st0["ok"] is True
        assert st0["models_dir"] == str(custom_models)
        assert st0["sensevoice_dir"] == str(sv_dir)
        assert st0["sensevoice_ready"] is False
        assert st0["model_size_mb"] == 228.5
        assert st0["downloading"] is False
        assert st0["progress_pct"] == 0.0
        assert st0["downloaded_bytes"] == 0
        assert st0["total_bytes"] == 239549735
        assert st0["ffmpeg_ready"] is True
        assert st0["runtime_mode"] == "bundled"

        class _FakeStreamResp:
            def __init__(self, url: str, data: bytes, chunks: list[bytes]) -> None:
                self.url = url
                self.status_code = 200
                self.headers = {"content-length": str(len(data))}
                self._chunks = chunks
                self._is_model = url.endswith("model.int8.onnx")

            def raise_for_status(self) -> None:
                return None

            def iter_bytes(self, chunk_size: int = 65536):
                for idx, chunk in enumerate(self._chunks):
                    yield chunk
                    if self._is_model and idx == 1:
                        snap = models_manager.get_models_status()
                        snap["_tmp_exists"] = (sv_dir / "model.int8.onnx.tmp").is_file()
                        snap["_final_exists"] = (sv_dir / "model.int8.onnx").is_file()
                        mid_stream_snapshots.append(snap)

        @contextmanager
        def fake_httpx_stream(method: str, url: str, **_kwargs: Any):
            assert method == "GET"
            seen_urls.append(url)
            if "hf-mirror.com" in url and url.endswith("tokens.txt"):
                raise httpx.ConnectError("Primary mirror unreachable")
            if url.endswith("tokens.txt"):
                yield _FakeStreamResp(url, tokens_payload, [tokens_payload])
            elif url.endswith("model.int8.onnx"):
                yield _FakeStreamResp(url, model_payload, model_chunks)
            else:
                raise AssertionError(f"Unexpected URL: {url}")

        monkeypatch.setattr(models_manager.httpx, "stream", fake_httpx_stream)

        dl1 = client.post("/api/models/download?sync=1", headers=headers)
        assert dl1.status_code == 200, dl1.text
        d1 = dl1.json()
        assert d1["ok"] is True
        assert d1["already_ready"] is False
        assert d1["started"] is True
        assert d1["status"]["sensevoice_ready"] is True
        assert d1["status"]["downloading"] is False
        assert d1["status"]["progress_pct"] == 100.0
        assert d1["status"]["downloaded_bytes"] == len(tokens_payload) + len(model_payload)
        assert d1["status"]["total_bytes"] == len(tokens_payload) + len(model_payload)
        assert d1["status"]["error"] == ""

        # Mirror fallback + atomic .tmp write + mid-stream live progress verified
        assert any("hf-mirror.com" in u and u.endswith("tokens.txt") for u in seen_urls)
        assert any("huggingface.co" in u and u.endswith("tokens.txt") for u in seen_urls)
        assert len(mid_stream_snapshots) == 1
        mid = mid_stream_snapshots[0]
        assert mid["downloading"] is True
        assert mid["current_file"] == "model.int8.onnx"
        assert 0.0 < mid["progress_pct"] < 100.0
        assert mid["_tmp_exists"] is True
        assert mid["_final_exists"] is False

        assert (sv_dir / "tokens.txt").read_bytes() == tokens_payload
        assert (sv_dir / "model.int8.onnx").read_bytes() == model_payload
        assert not (sv_dir / "tokens.txt.tmp").exists()
        assert not (sv_dir / "model.int8.onnx.tmp").exists()

        # Subsequent status check shows ready and actual size
        st1 = client.get("/api/models/status", headers=headers).json()
        assert st1["sensevoice_ready"] is True
        assert st1["model_size_mb"] > 0

        # Calling download again without force skips cleanly
        dl_dup = client.post("/api/models/download", headers=headers, json={})
        assert dl_dup.status_code == 200
        assert dl_dup.json()["already_ready"] is True
        assert dl_dup.json()["started"] is False

        # Calling async background download with force=True succeeds cleanly
        dl_async = client.post("/api/models/download", headers=headers, json={"force": True, "sync": False})
        assert dl_async.status_code == 200
        assert dl_async.json()["started"] is True
        deadline = time.monotonic() + 5.0
        final_st = dl_async.json()["status"]
        while time.monotonic() < deadline:
            final_st = client.get("/api/models/status", headers=headers).json()
            if not final_st["downloading"]:
                break
            time.sleep(0.05)
        assert final_st["downloading"] is False
        assert final_st["sensevoice_ready"] is True
        assert final_st["progress_pct"] == 100.0


def test_ws_ingest_folotoy_adpcm_small_frames_and_highlight_control(isolated_env: dict[str, Path]) -> None:
    """Verify FoloToy AI Passport 120ms IMA-ADPCM streaming, WS highlight control frames, and real SenseVoice ASR."""
    import wave
    import numpy as np

    m4a_path = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="这是一个测试，请标记当前重点对话内容。",
    )
    speech_wav = isolated_env["tmp"] / "folotoy_src.wav"
    ffmpeg_bin = asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    assert ffmpeg_bin
    assert (
        subprocess.run(
            [ffmpeg_bin, "-y", "-i", str(m4a_path), "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le", str(speech_wav)],
            capture_output=True,
            check=False,
        ).returncode
        == 0
    )
    with wave.open(str(speech_wav), "rb") as wf:
        pcm_samples = np.frombuffer(wf.readframes(wf.getnframes()), dtype=np.int16)
    raw_adpcm_bytes = _encode_raw_ima_adpcm(pcm_samples)
    # 120ms at 16kHz 4-bit IMA-ADPCM = 1920 samples = 960 bytes per WS binary frame
    frame_bytes = 960
    frames = [raw_adpcm_bytes[i : i + frame_bytes] for i in range(0, len(raw_adpcm_bytes), frame_bytes)]
    assert len(frames) >= 5

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        client.post("/api/config", json={"pairing_token": "passport-tok"})
        headers = {"X-EchoBean-Token": "passport-tok"}

        with client.websocket_connect("/ws/ingest/stream?token=passport-tok") as ws:
            ws.send_json(
                {
                    "type": "start",
                    "device_type": "folotoy",
                    "vendor": "folotoy",
                    "device_id": "folotoy-passport-01",
                    "device_name": "FoloToy AI Passport",
                    "firmware_version": "v1.4.2",
                    "battery_pct": 91,
                    "session_id": "passport-sess-1",
                    "codec": "adpcm",
                    "sample_rate": 16000,
                    "channels": 1,
                    "chunk_sec": 30,
                    "transport": "wifi",
                    "sync": True,
                }
            )
            ready = ws.receive_json()
            assert ready["ok"] is True and ready["event"] == "ready"

            # Device registry must reflect heartbeat/online status immediately on start frame
            devs_before = {d["device_id"]: d for d in client.get("/api/devices", headers=headers).json()["devices"]}
            assert "folotoy-passport-01" in devs_before
            assert devs_before["folotoy-passport-01"]["vendor"] == "folotoy"
            assert devs_before["folotoy-passport-01"]["online"] is True
            assert devs_before["folotoy-passport-01"]["battery_pct"] == 91

            # Empty-buffer highlight records immediately without waiting for audio bytes
            ws.send_json({"type": "highlight", "note": "Idle bookmark"})
            hl_empty = ws.receive_json()
            assert hl_empty["ok"] is True
            assert hl_empty["event"] == "highlight_recorded"
            assert hl_empty["note"] == "Idle bookmark"
            assert hl_empty.get("task_id")

            # Stream small 120ms IMA-ADPCM frames
            for frame in frames:
                ws.send_bytes(frame)

            # Hardware UP-key highlight while audio is buffered marks the buffered chunk
            ws.send_json({"type": "highlight", "note": "Passport key"})
            hl_buf = ws.receive_json()
            assert hl_buf["ok"] is True
            assert hl_buf["event"] == "highlight_recorded"
            assert hl_buf["note"] == "Passport key"

            ws.send_json({"type": "flush"})
            committed = ws.receive_json()
            assert committed["ok"] is True
            assert committed["event"] == "chunk_committed"
            assert committed["codec"] == "adpcm"
            assert committed["is_highlight"] is True
            assert committed["highlight_note"] == "Passport key"
            assert any(k in committed["transcript"] for k in ("测试", "标记", "重点", "对话", "内容")), committed["transcript"]

            ws.send_json({"type": "stop"})
            stopped = ws.receive_json()
            assert stopped["ok"] is True and stopped["event"] == "stopped"

        tasks = client.get("/api/tasks", headers=headers).json()["tasks"]
        hl_audio = next(t for t in tasks if t["id"] == committed["task_id"])
        assert hl_audio["is_highlight"] is True
        assert hl_audio["highlight_note"] == "Passport key"
        assert hl_audio["device_type"] == "folotoy"
        assert hl_audio["device_id"] == "folotoy-passport-01"

        devs_after = {d["device_id"]: d for d in client.get("/api/devices", headers=headers).json()["devices"]}
        assert devs_after["folotoy-passport-01"]["chunks_ingested"] == 1
        assert devs_after["folotoy-passport-01"]["vendor"] == "folotoy"


def test_ingest_file_formats_temp_cleanup_and_sanitized_errors(isolated_env: dict[str, Path]) -> None:
    """Verify /api/ingest/file handles multiple codecs cleanly, cleans up temp files, and sanitizes errors."""
    m4a_path = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="多种音频格式上传测试，确保临时文件自动清理。",
    )
    ffmpeg_bin = asr.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    assert ffmpeg_bin

    format_specs = [
        ("sample.m4a", "audio/mp4", ["-c:a", "aac"]),
        ("sample.mp3", "audio/mpeg", ["-c:a", "libmp3lame"]),
        ("sample.wav", "audio/wav", ["-c:a", "pcm_s16le"]),
        ("sample.ogg", "audio/ogg", ["-c:a", "libvorbis"]),
        ("sample.opus", "audio/opus", ["-c:a", "libopus"]),
        ("sample.aac", "audio/aac", ["-c:a", "aac"]),
        ("sample.flac", "audio/flac", ["-c:a", "flac"]),
    ]
    sample_files: list[tuple[str, str, Path]] = []
    for fname, mime, codec_args in format_specs:
        out_p = isolated_env["tmp"] / fname
        proc = subprocess.run(
            [ffmpeg_bin, "-y", "-i", str(m4a_path), "-ar", "16000", "-ac", "1", *codec_args, str(out_p)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0 and out_p.is_file():
            sample_files.append((fname, mime, out_p))
    assert len(sample_files) >= 5

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        for idx, (fname, mime, path) in enumerate(sample_files):
            with path.open("rb") as fh:
                resp = client.post(
                    "/api/ingest/file?sync=1",
                    data={"hardware_file_id": f"fmt-{idx}", "device_id": "plaud-fmt-01", "vendor": "plaud"},
                    files={"file": (fname, fh, mime)},
                )
            assert resp.status_code == 200, f"{fname}: {resp.text}"
            body = resp.json()
            assert body["ok"] is True, f"{fname}: {body}"
            assert body["safe_to_delete"] is True
            assert body["status"] == "done"

        # Corrupt .opus upload must fail cleanly without raw traceback and leave no .tmp files
        bad_resp = client.post(
            "/api/ingest/file?sync=1",
            data={"hardware_file_id": "fmt-bad-opus", "device_id": "plaud-fmt-01", "vendor": "plaud"},
            files={"file": ("corrupt.opus", b"not-a-valid-opus-stream", "audio/opus")},
        )
        assert bad_resp.status_code == 200
        bad = bad_resp.json()
        assert bad["ok"] is False
        assert bad["safe_to_delete"] is False
        assert bad["status"] == "error"
        assert bad["error"]
        assert "Traceback" not in bad["error"]
        assert 'File "' not in bad["error"]

        audio_dir = isolated_env["data"] / "audio"
        leftover_tmps = [p for p in audio_dir.iterdir() if ".tmp" in p.name]
        assert leftover_tmps == []

    # Background WatchFolderService fast-cycles 0.25s on freshly dropped files instead of stalling full poll_sec
    from adapters.watch_folder.watcher import WatchFolderService

    fast_dir = isolated_env["tmp"] / "FastWatch"
    fast_dir.mkdir()
    shutil.copy2(m4a_path, fast_dir / "dropped_fast.m4a")
    fast_done = threading.Event()
    fast_seen: set[str] = set()
    fast_files: list[str] = []

    def _fast_ingest(**kw: Any) -> dict[str, Any]:
        fast_files.append(kw["filename"])
        fast_done.set()
        return {"task_id": "t_fast", "status": "done", "duplicate": False}

    fast_svc = WatchFolderService(
        folders=[str(fast_dir)],
        poll_sec=10,
        enabled=True,
        is_seen_callback=lambda sha, _cid: sha in fast_seen,
        mark_seen_callback=lambda **kw: fast_seen.add(kw["file_sha256"]),
        ingest_callback=_fast_ingest,
    )
    fast_svc.start()
    try:
        assert fast_done.wait(timeout=2.0), "Background WatchFolderService stalled instead of fast-stabilizing"
        assert fast_files == ["dropped_fast.m4a"]
    finally:
        fast_svc.stop()


def test_stage13_config_obsidian_toggle_and_asr_language_persistence(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify Stage 13 config fields, obsidian_enabled=False export skip, and ASR language mapping."""
    from backend import exporter, transcriber

    recorded_at = "2026-12-14T11:00:00+08:00"
    test_date = storage.parse_date_str(recorded_at)
    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        # Default values
        init_cfg = client.get("/api/config").json()
        assert init_cfg["obsidian_enabled"] is True
        assert init_cfg["asr_language"] == "zh-en"
        assert init_cfg["audio_input_device"] == ""

        # Persist obsidian_enabled=False, asr_language, and audio_input_device
        patch_resp = client.post(
            "/api/config",
            json={
                "obsidian_enabled": False,
                "asr_language": "en",
                "audio_input_device": "MacBook Pro Microphone",
            },
        )
        assert patch_resp.status_code == 200
        patched = patch_resp.json()
        assert patched["obsidian_enabled"] is False
        assert patched["asr_language"] == "en"
        assert patched["audio_input_device"] == "MacBook Pro Microphone"

        persisted = client.get("/api/config").json()
        assert persisted["obsidian_enabled"] is False
        assert persisted["asr_language"] == "en"
        assert persisted["audio_input_device"] == "MacBook Pro Microphone"

        # Invalid asr_language falls back cleanly to zh-en
        bad_lang = client.post("/api/config", json={"asr_language": "invalid-lang"}).json()
        assert bad_lang["asr_language"] == "zh-en"

        # Create a webhook clip + highlight + summarize with obsidian_enabled=False
        wh_resp = client.post(
            "/api/ingest/webhook",
            json={
                "title": "Obsidian 开关关闭测试",
                "text": "关闭 Obsidian 写入时不落盘 Markdown 文件。",
                "recorded_at": recorded_at,
            },
        )
        assert wh_resp.status_code == 200 and wh_resp.json()["ok"] is True

        sum_resp = client.post("/api/summarize", json={"date": test_date, "provider": "offline"})
        assert sum_resp.status_code == 200
        assert sum_resp.json()["written_paths"] == []

        assert not (isolated_env["obsidian"] / "Daily" / f"{test_date}.md").exists()
        assert not (isolated_env["obsidian"] / "Sources" / f"{test_date}_Sources.md").exists()
        assert not list((isolated_env["obsidian"] / "Clips").glob("*")) if (isolated_env["obsidian"] / "Clips").exists() else True
        assert not (isolated_env["sync"] / "EchoBean" / "Daily" / f"{test_date}.md").exists()

        # NotebookLM export remains independent of obsidian_enabled
        nlm_resp = client.post("/api/notebooklm/export", json={"date": test_date, "days": 7})
        assert nlm_resp.status_code == 200 and nlm_resp.json()["ok"] is True
        assert (isolated_env["notebooklm"] / f"EchoBean_{test_date}.md").is_file()

        # Re-enabling obsidian_enabled writes Obsidian vault + sync_dirs cleanly
        client.post("/api/config", json={"obsidian_enabled": True})
        sum_on = client.post("/api/summarize", json={"date": test_date, "provider": "offline"})
        assert sum_on.status_code == 200
        assert (isolated_env["obsidian"] / "Daily" / f"{test_date}.md").is_file()
        assert (isolated_env["sync"] / "EchoBean" / "Daily" / f"{test_date}.md").is_file()

        # Direct exporter guard check
        disabled_cfg = config.EchoBeanConfig(
            obsidian_enabled=False,
            obsidian_vault_dir=str(isolated_env["obsidian"] / "DisabledVault"),
        )
        daily_p, written = exporter.export_daily_obsidian(test_date, [], {"audio_chunks": 0}, "", cfg=disabled_cfg)
        assert daily_p == "" and written == []
        assert not (isolated_env["obsidian"] / "DisabledVault").exists()
        assert exporter.export_clip_note({"id": "c1", "title": "Skip", "date_str": test_date}, cfg=disabled_cfg) == []

    # Verify transcriber language mapping across providers
    seen_cloud_data: list[dict[str, Any]] = []

    def fake_cloud_post(url: str, data: dict[str, Any] | None = None, **_kw: Any) -> Any:
        seen_cloud_data.append(dict(data or {}))

        class _R:
            headers = {"content-type": "application/json"}
            text = '{"text":"hello"}'

            def raise_for_status(self) -> None:
                return None

            def json(self) -> dict[str, Any]:
                return {"text": "hello"}

        return _R()

    monkeypatch.setattr(transcriber.httpx, "post", fake_cloud_post)
    wav_stub = isolated_env["tmp"] / "stub.wav"
    wav_stub.write_bytes(b"RIFF\x24\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80>\x00\x00\x00}\x00\x00\x02\x00\x10\x00data\x00\x00\x00\x00")
    cloud_p = transcriber.OpenAICompatCloudASRProvider()
    for lang_val in ("zh-en", "zh", "en"):
        cloud_p.transcribe_wav(
            wav_stub,
            config.EchoBeanConfig(asr_language=lang_val, asr_cloud_api_key="k", asr_cloud_model="m"),
        )
    assert "language" not in seen_cloud_data[0]
    assert seen_cloud_data[1]["language"] == "zh"
    assert seen_cloud_data[2]["language"] == "en"


def test_stage13_summary_quality_noise_and_orphan_cleanup() -> None:
    """Verify jargon removal, trivial noise filtering, prompt hygiene, and orphan heading cleanup."""
    assert summarizer._is_trivial_noise_transcript("") is True
    assert summarizer._is_trivial_noise_transcript("...") is True
    assert summarizer._is_trivial_noise_transcript("The.") is True
    assert summarizer._is_trivial_noise_transcript("You") is True
    assert summarizer._is_trivial_noise_transcript("嗯") is True
    assert summarizer._is_trivial_noise_transcript("今天下午开产品评审会。") is False

    tasks = [
        {
            "id": "a_noise",
            "kind": "audio",
            "transcript": "The.",
            "created_at": "2026-12-14T09:00:00+08:00",
            "is_highlight": False,
            "highlight_note": "",
        },
        {
            "id": "a_real",
            "kind": "audio",
            "transcript": "记得周三前完成 Echooooo 桌面端打包测试。",
            "created_at": "2026-12-14T10:15:00+08:00",
            "is_highlight": False,
            "highlight_note": "",
        },
        {
            "id": "hl_empty",
            "kind": "highlight",
            "transcript": "",
            "highlight_note": "",
            "created_at": "2026-12-14T10:30:00+08:00",
            "is_highlight": True,
        },
    ]
    stats = {
        "audio_chunks": 2,
        "speech_sec": 12.4,
        "saved_silence_sec": 45.0,
        "clips_count": 0,
        "highlights_count": 0,
    }

    noise_hhmm = storage.format_hhmm(tasks[0]["created_at"])
    real_hhmm = storage.format_hhmm(tasks[1]["created_at"])
    empty_hl_hhmm = storage.format_hhmm(tasks[2]["created_at"])
    test_date = storage.parse_date_str(tasks[1]["created_at"])

    # 1. Offline summary & overview must not contain hardware/VAD jargon or noise transcripts
    offline_md = summarizer.offline_structured_summary(test_date, tasks, stats)
    assert "省电跳过" not in offline_md
    assert "VAD" not in offline_md
    assert "切片" not in offline_md
    assert "录音 2 段（共 12 秒）" in offline_md
    assert noise_hhmm not in offline_md
    assert real_hhmm in offline_md
    assert "The." not in offline_md

    # 2. LLM prompt excludes empty highlights, trivial noise audio, and silence-saved jargon
    prompt = summarizer._build_llm_prompt(test_date, tasks, stats)
    assert "节省静音" not in prompt
    assert "省电跳过" not in prompt
    assert f"[语音 {noise_hhmm}]" not in prompt
    assert f"[高光 {empty_hl_hhmm}]" not in prompt
    assert f"[语音 {real_hhmm}]" in prompt

    # 3. parse_summary_structured strips orphan colon-only lines and noise from both MD and fallback key_points
    orphan_md = f"""## {test_date} Echooooo 每日总结

### 核心对话与待办
- 可执行待办：
- 对话要点：
- 核心待办：
- {noise_hhmm} The.
- [ ] 完成测试
"""
    parsed = summarizer.parse_summary_structured(orphan_md, [tasks[0]], stats)
    assert parsed["key_points"] == []
    assert parsed["todos"] == [{"text": "完成测试", "done": False}]
    assert "省电跳过" not in parsed["overview"]
    assert "VAD" not in parsed["overview"]

    # Empty summary_markdown triggers fallback key_points over audio_tasks, skipping "The."
    fallback_parsed = summarizer.parse_summary_structured("", tasks, stats)
    assert len(fallback_parsed["key_points"]) == 1
    assert real_hhmm in fallback_parsed["key_points"][0]
    assert "Echooooo 桌面端打包测试" in fallback_parsed["key_points"][0]
    assert all("The." not in kp for kp in fallback_parsed["key_points"])


def test_stage14_echooooo_default_paths_and_data_dir_fallback(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify Stage 14 Echooooo defaults and zero-loss legacy ~/.local/share/echobean fallback."""
    monkeypatch.delenv("ECHOBEAN_DATA_DIR", raising=False)
    monkeypatch.delenv("ECHOBEAN_CONFIG", raising=False)

    fresh_home = tmp_path / "fresh_home"
    fresh_home.mkdir()
    monkeypatch.setenv("HOME", str(fresh_home))

    # 1. Without ~/Documents/Obsidian Vault -> ~/Documents/Echooooo
    cfg_no_vault = config.EchoBeanConfig()
    assert cfg_no_vault.obsidian_vault_dir == str(fresh_home / "Documents" / "Echooooo")
    assert cfg_no_vault.notebooklm_dir == str(fresh_home / "Documents" / "Echooooo" / "NotebookLM")
    assert cfg_no_vault.gdrive_remote_folder == "Echooooo"
    assert google_drive_sync.get_gdrive_status(config.EchoBeanConfig(gdrive_remote_folder=""))["remote_folder"] == "Echooooo"

    # 2. With ~/Documents/Obsidian Vault -> ~/Documents/Obsidian Vault/Echooooo
    (fresh_home / "Documents" / "Obsidian Vault").mkdir(parents=True)
    cfg_with_vault = config.EchoBeanConfig()
    assert cfg_with_vault.obsidian_vault_dir == str(fresh_home / "Documents" / "Obsidian Vault" / "Echooooo")
    assert cfg_with_vault.notebooklm_dir == str(fresh_home / "Documents" / "Echooooo" / "NotebookLM")
    assert cfg_with_vault.gdrive_remote_folder == "Echooooo"

    # 3. Fresh data_dir and config_path prefer echooooo
    assert config.get_config_path() == fresh_home / ".config" / "echooooo" / "config.json"
    assert config.get_data_dir() == fresh_home / ".local" / "share" / "echooooo"
    assert (fresh_home / ".local" / "share" / "echooooo").is_dir()

    # 4. Legacy ~/.local/share/echobean with existing DB is reused safely when echooooo does not exist
    legacy_home = tmp_path / "legacy_home"
    legacy_data = legacy_home / ".local" / "share" / "echobean"
    legacy_data.mkdir(parents=True)
    (legacy_data / "echobean.db").write_bytes(b"sqlite-legacy-db")
    monkeypatch.setenv("HOME", str(legacy_home))

    assert config.get_data_dir() == legacy_data
    assert (legacy_data / "echobean.db").read_bytes() == b"sqlite-legacy-db"
    assert not (legacy_home / ".local" / "share" / "echooooo").exists()


def test_stage14_legacy_obsidian_and_config_non_destructive_migration(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify non-destructive config.json + Obsidian EchoBean->Echooooo + NotebookLM migration."""
    monkeypatch.delenv("ECHOBEAN_DATA_DIR", raising=False)
    monkeypatch.delenv("ECHOBEAN_CONFIG", raising=False)

    # Scenario A: Fresh target directory (Obsidian Vault/Echooooo does not exist yet)
    home_a = tmp_path / "home_a"
    legacy_vault_a = home_a / "Documents" / "Obsidian Vault" / "EchoBean"
    (legacy_vault_a / "Daily").mkdir(parents=True)
    (legacy_vault_a / "Clips").mkdir(parents=True)
    (legacy_vault_a / "Daily" / "2026-12-10.md").write_text("legacy daily note", encoding="utf-8")
    (legacy_vault_a / "Clips" / "2026-12-10_clip.md").write_text("legacy clip note", encoding="utf-8")

    legacy_nlm_a = home_a / "Documents" / "EchoBean" / "NotebookLM_Sources"
    legacy_nlm_a.mkdir(parents=True)
    (legacy_nlm_a / "EchoBean_2026-12-10.md").write_text("legacy nlm daily", encoding="utf-8")

    legacy_cfg_a = home_a / ".config" / "echobean" / "config.json"
    legacy_cfg_a.parent.mkdir(parents=True)
    legacy_payload_a = {
        "obsidian_vault_dir": str(legacy_vault_a),
        "notebooklm_dir": str(legacy_nlm_a),
        "gdrive_remote_folder": "EchoBean",
        "llm_api_key": "sk-legacy-preserve",
    }
    legacy_cfg_a.write_text(json.dumps(legacy_payload_a, ensure_ascii=False, indent=2), encoding="utf-8")

    monkeypatch.setenv("HOME", str(home_a))
    loaded_a = config.load_config()

    new_cfg_a = home_a / ".config" / "echooooo" / "config.json"
    new_vault_a = home_a / "Documents" / "Obsidian Vault" / "Echooooo"
    new_nlm_a = home_a / "Documents" / "Echooooo" / "NotebookLM"
    assert new_cfg_a.is_file()
    # Original legacy config.json remains untouched as backup
    assert json.loads(legacy_cfg_a.read_text(encoding="utf-8")) == legacy_payload_a
    assert loaded_a.obsidian_vault_dir == str(new_vault_a)
    assert loaded_a.notebooklm_dir == str(new_nlm_a)
    assert loaded_a.gdrive_remote_folder == "Echooooo"
    assert loaded_a.llm_api_key == "sk-legacy-preserve"
    assert (new_vault_a / "Daily" / "2026-12-10.md").read_text(encoding="utf-8") == "legacy daily note"
    assert (new_vault_a / "Clips" / "2026-12-10_clip.md").read_text(encoding="utf-8") == "legacy clip note"
    assert (new_nlm_a / "EchoBean_2026-12-10.md").read_text(encoding="utf-8") == "legacy nlm daily"

    # Scenario B: Destination already exists with a conflicting file -> zero overwrite & zero data loss
    home_b = tmp_path / "home_b"
    legacy_vault_b = home_b / "Documents" / "Obsidian Vault" / "EchoBean"
    (legacy_vault_b / "Daily").mkdir(parents=True)
    (legacy_vault_b / "Daily" / "2026-12-09.md").write_text("unique legacy daily", encoding="utf-8")
    (legacy_vault_b / "Daily" / "2026-12-10.md").write_text("legacy conflicting daily", encoding="utf-8")

    target_vault_b = home_b / "Documents" / "Obsidian Vault" / "Echooooo"
    (target_vault_b / "Daily").mkdir(parents=True)
    (target_vault_b / "Daily" / "2026-12-10.md").write_text("existing destination daily", encoding="utf-8")

    legacy_nlm_b = home_b / "Documents" / "EchoBean" / "NotebookLM_Sources"
    legacy_nlm_b.mkdir(parents=True)
    (legacy_nlm_b / "EchoBean_2026-12-09.md").write_text("unique legacy nlm", encoding="utf-8")
    (legacy_nlm_b / "EchoBean_2026-12-10.md").write_text("legacy conflicting nlm", encoding="utf-8")

    target_nlm_b = home_b / "Documents" / "Echooooo" / "NotebookLM"
    target_nlm_b.mkdir(parents=True)
    (target_nlm_b / "EchoBean_2026-12-10.md").write_text("existing destination nlm", encoding="utf-8")

    legacy_cfg_b = home_b / ".config" / "echobean" / "config.json"
    legacy_cfg_b.parent.mkdir(parents=True)
    legacy_cfg_b.write_text(
        json.dumps(
            {
                "obsidian_vault_dir": str(legacy_vault_b),
                "notebooklm_dir": str(legacy_nlm_b),
                "gdrive_remote_folder": "EchoBean",
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )

    monkeypatch.setenv("HOME", str(home_b))
    loaded_b = config.load_config()

    assert loaded_b.obsidian_vault_dir == str(target_vault_b)
    assert loaded_b.notebooklm_dir == str(target_nlm_b)
    assert loaded_b.gdrive_remote_folder == "Echooooo"
    assert (target_vault_b / "Daily" / "2026-12-09.md").read_text(encoding="utf-8") == "unique legacy daily"
    assert (target_vault_b / "Daily" / "2026-12-10.md").read_text(encoding="utf-8") == "existing destination daily"
    assert (legacy_vault_b / "Daily" / "2026-12-10.md").read_text(encoding="utf-8") == "legacy conflicting daily"
    assert (target_nlm_b / "EchoBean_2026-12-09.md").read_text(encoding="utf-8") == "unique legacy nlm"
    assert (target_nlm_b / "EchoBean_2026-12-10.md").read_text(encoding="utf-8") == "existing destination nlm"

    # Reloading config is idempotent and persisted on disk
    persisted_raw_b = json.loads((home_b / ".config" / "echooooo" / "config.json").read_text(encoding="utf-8"))
    assert persisted_raw_b["obsidian_vault_dir"] == str(target_vault_b)
    assert persisted_raw_b["notebooklm_dir"] == str(target_nlm_b)
    assert persisted_raw_b["gdrive_remote_folder"] == "Echooooo"
    assert config.load_config().obsidian_vault_dir == str(target_vault_b)

    # Scenario C: Legacy Obsidian Vault/EchoBean folder did not exist on disk -> path upgrades cleanly
    home_c = tmp_path / "home_c"
    cfg_c = home_c / ".config" / "echooooo" / "config.json"
    cfg_c.parent.mkdir(parents=True)
    cfg_c.write_text(
        json.dumps({"obsidian_vault_dir": str(home_c / "Documents" / "Obsidian Vault" / "EchoBean")}),
        encoding="utf-8",
    )
    monkeypatch.setenv("HOME", str(home_c))
    loaded_c = config.load_config()
    assert loaded_c.obsidian_vault_dir == str(home_c / "Documents" / "Obsidian Vault" / "Echooooo")
    assert not (home_c / "Documents" / "Obsidian Vault" / "Echooooo").exists()

    # Scenario D: Nested ~/Documents/EchoBean + ~/Documents/EchoBean/NotebookLM_Sources migrate cleanly
    home_d = tmp_path / "home_d"
    nested_vault = home_d / "Documents" / "EchoBean"
    (nested_vault / "Daily").mkdir(parents=True)
    (nested_vault / "Daily" / "2026-12-11.md").write_text("nested daily", encoding="utf-8")
    nested_nlm = nested_vault / "NotebookLM_Sources"
    nested_nlm.mkdir(parents=True)
    (nested_nlm / "EchoBean_2026-12-11.md").write_text("nested nlm", encoding="utf-8")
    cfg_d = home_d / ".config" / "echobean" / "config.json"
    cfg_d.parent.mkdir(parents=True)
    cfg_d.write_text(
        json.dumps(
            {
                "obsidian_vault_dir": str(nested_vault),
                "notebooklm_dir": str(nested_nlm),
                "gdrive_remote_folder": "EchoBean",
            }
        ),
        encoding="utf-8",
    )
    monkeypatch.setenv("HOME", str(home_d))
    loaded_d = config.load_config()
    assert loaded_d.obsidian_vault_dir == str(home_d / "Documents" / "Echooooo")
    assert loaded_d.notebooklm_dir == str(home_d / "Documents" / "Echooooo" / "NotebookLM")
    assert (home_d / "Documents" / "Echooooo" / "Daily" / "2026-12-11.md").read_text(encoding="utf-8") == "nested daily"
    assert (home_d / "Documents" / "Echooooo" / "NotebookLM" / "EchoBean_2026-12-11.md").read_text(encoding="utf-8") == "nested nlm"


def test_stage14_legacy_sensevoice_model_cache_reuse(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify legacy ~/.cache/echobean/models/sensevoice-small is reused with sensevoice_ready=True."""
    from backend import models_manager, transcriber

    model_home = tmp_path / "model_home"
    model_home.mkdir()
    data_dir = tmp_path / "model_data"
    data_dir.mkdir()

    monkeypatch.setenv("HOME", str(model_home))
    monkeypatch.setenv("ECHOBEAN_DATA_DIR", str(data_dir))
    monkeypatch.delenv("ECHOBEAN_CONFIG", raising=False)
    monkeypatch.delenv("ECHOBEAN_MODELS_DIR", raising=False)
    monkeypatch.setenv("ECHOBEAN_DISABLE_BONJOUR", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_RCLONE", "1")

    echooooo_models = model_home / ".cache" / "echooooo" / "models"
    legacy_models = model_home / ".cache" / "echobean" / "models"

    # 1. No models yet -> defaults to echooooo cache path and sensevoice_ready == False
    assert transcriber._cache_models_dir() == echooooo_models
    assert models_manager.get_models_status()["sensevoice_ready"] is False

    # 2. Existing legacy ~/.cache/echobean/models/sensevoice-small -> reused with sensevoice_ready == True
    legacy_sv = legacy_models / "sensevoice-small"
    legacy_sv.mkdir(parents=True)
    (legacy_sv / "model.int8.onnx").write_bytes(b"legacy-sensevoice-onnx-bytes")
    (legacy_sv / "tokens.txt").write_text("0 <blk>\n1 test\n", encoding="utf-8")

    assert transcriber._cache_models_dir() == legacy_models
    status = models_manager.get_models_status()
    assert status["models_dir"] == str(legacy_models)
    assert status["sensevoice_ready"] is True

    with TestClient(server.app) as client:
        api_st = client.get("/api/models/status")
        assert api_st.status_code == 200
        assert api_st.json()["sensevoice_ready"] is True
        assert api_st.json()["models_dir"] == str(legacy_models)

    # 3. Once echooooo cache has model.int8.onnx, it takes precedence over legacy cache
    echooooo_sv = echooooo_models / "sensevoice-small"
    echooooo_sv.mkdir(parents=True)
    (echooooo_sv / "model.int8.onnx").write_bytes(b"echooooo-sensevoice-onnx-bytes")
    (echooooo_sv / "tokens.txt").write_text("0 <blk>\n1 test\n", encoding="utf-8")
    assert transcriber._cache_models_dir() == echooooo_models
    assert models_manager.get_models_status()["sensevoice_ready"] is True


def test_health_mdns_and_auto_summarize_config(isolated_env: dict[str, Path]) -> None:
    """Verify /api/health exposes Bonjour/mDNS & auto-summarize metadata and /api/config updates/clamps it."""
    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        h = client.get("/api/health").json()
        assert h["bonjour_service"] == "_echobean._tcp.local."
        assert h["mdns_hostname"].endswith(".local")
        assert h["auto_summarize_enabled"] is True
        assert h["auto_summarize_debounce_sec"] == 45
        st = h["auto_summarize_status"]
        assert st["enabled"] is True
        assert st["debounce_sec"] == 45
        assert st["pending_dates"] == []
        assert st["running"] is False
        assert st["last_triggered_at"] is None
        assert st["last_date"] is None
        assert st["last_error"] == ""

        # Update via POST /api/config and check clamping (0 -> 1, 9999 -> 1800)
        p1 = client.post(
            "/api/config",
            json={"auto_summarize_enabled": False, "auto_summarize_debounce_sec": 0},
        )
        assert p1.status_code == 200
        assert p1.json()["auto_summarize_enabled"] is False
        assert p1.json()["auto_summarize_debounce_sec"] == 1

        p2 = client.post(
            "/api/config",
            json={"auto_summarize_enabled": True, "auto_summarize_debounce_sec": 9999},
        )
        assert p2.status_code == 200
        assert p2.json()["auto_summarize_enabled"] is True
        assert p2.json()["auto_summarize_debounce_sec"] == 1800

        h2 = client.get("/api/health").json()
        assert h2["auto_summarize_enabled"] is True
        assert h2["auto_summarize_debounce_sec"] == 1800
        assert h2["auto_summarize_status"]["debounce_sec"] == 1800


def test_devices_simulate_and_hardware_events(isolated_env: dict[str, Path]) -> None:
    """Verify POST /api/devices/simulate and GET /api/hardware/events live diagnostics."""
    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        client.post(
            "/api/config",
            json={"pairing_token": "sim-tok", "auto_summarize_debounce_sec": 60},
        )
        headers = {"X-EchoBean-Token": "sim-tok"}

        # Protected endpoints require token
        assert client.get("/api/hardware/events").status_code == 401
        assert client.post("/api/devices/simulate", json={}).status_code == 401

        # Trigger hardware registration + heartbeat + simulate
        reg = client.post(
            "/api/devices/register",
            headers=headers,
            json={"device_id": "esp32-s3-desk01", "vendor": "esp32", "device_name": "Desk Node"},
        )
        assert reg.status_code == 200

        sim = client.post(
            "/api/devices/simulate",
            headers=headers,
            json={
                "device_id": "sim-passport-01",
                "device_name": "模拟随身录音器 (测试)",
                "vendor": "folotoy",
                "text": "Echooooo 模拟链路验证：准备自动写入 Obsidian 日报并生成总结。",
                "trigger_summary": True,
            },
        )
        assert sim.status_code == 200, sim.text
        sb = sim.json()
        assert sb["ok"] is True
        assert sb["device"]["device_id"] == "sim-passport-01"
        assert sb["device"]["vendor"] == "folotoy"
        assert sb["device"]["chunks_ingested"] == 1
        assert sb["device"]["online"] is True
        assert sb["obsidian_synced"] is True
        assert sb["summary_triggered"] is True
        date_str = sb["date"]

        # Task appears cleanly in /api/tasks and /api/daily
        tasks_resp = client.get(f"/api/tasks?date={date_str}", headers=headers)
        assert tasks_resp.status_code == 200
        tasks = tasks_resp.json()["tasks"]
        sim_task = next(t for t in tasks if t["id"] == sb["task_id"])
        assert sim_task["status"] == "done"
        assert sim_task["device_id"] == "sim-passport-01"
        assert "模拟链路验证" in sim_task["transcript"]

        daily_resp = client.get(f"/api/daily?date={date_str}", headers=headers)
        assert daily_resp.status_code == 200
        assert "模拟链路验证" in daily_resp.json()["summary_markdown"]

        obsidian_daily = isolated_env["obsidian"] / "Daily" / f"{date_str}.md"
        assert obsidian_daily.is_file()
        assert "模拟链路验证" in obsidian_daily.read_text(encoding="utf-8")

        # Live hardware events are newest-first
        ev_resp = client.get("/api/hardware/events?limit=10", headers=headers)
        assert ev_resp.status_code == 200
        ev_body = ev_resp.json()
        assert ev_body["ok"] is True
        kinds = [e["kind"] for e in ev_body["events"]]
        assert kinds[0] == "simulate"
        assert "device_register" in kinds
        assert "auto_summarize" in ev_body


def test_auto_summarize_debounced_pipeline_and_deferral(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify debounced auto-summarize triggers after webhook/audio ingest, defers for queued work, and writes Obsidian."""
    m4a_path = _generate_chinese_m4a(
        isolated_env["tmp"],
        text="今天测试自动发现与自动汇总写入知识库。",
    )
    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        cfg_r = client.post(
            "/api/config",
            json={"auto_summarize_enabled": True, "auto_summarize_debounce_sec": 1},
        )
        assert cfg_r.status_code == 200
        assert cfg_r.json()["auto_summarize_debounce_sec"] == 1

        # 1. Test deferral when an active queued task exists for the same date
        recorded_at = datetime.now().astimezone().isoformat(timespec="seconds")
        today_str = storage.parse_date_str(recorded_at)
        pending_task, _ = storage.create_audio_task(
            chunk_id=f"queued_{uuid.uuid4().hex[:8]}",
            recorded_at=recorded_at,
            audio_path="/tmp/nonexistent.wav",
            duration_sec=2.0,
            saved_silence_sec=0.0,
            is_highlight=False,
            highlight_note="",
            device_name="test-defer",
        )
        assert pending_task["status"] == "queued"

        # Webhook text ingest schedules debounced auto-summarize (1s)
        wh = client.post(
            "/api/ingest/webhook",
            json={
                "title": "散步灵感笔记",
                "text": "回家后记得检查 Obsidian 自动汇总。",
                "source_app": "shortcut",
                "device_id": "iphone-test",
                "recorded_at": recorded_at,
            },
        )
        assert wh.status_code == 200, wh.text

        # While pending_task stays queued, auto-summarize defers instead of summarizing prematurely
        time.sleep(1.3)
        assert storage.get_daily_summary(today_str) is None

        # Mark queued task done -> deferred timer runs within ~1s and summarizes!
        storage.update_task(pending_task["id"], status="done", transcript="补充测试语音内容。")

        deadline = time.time() + 5.0
        summary_rec = None
        while time.time() < deadline:
            summary_rec = storage.get_daily_summary(today_str)
            if summary_rec is not None:
                break
            time.sleep(0.15)
        assert summary_rec is not None, "Expected deferred auto-summarize to complete"
        assert "补充测试语音内容" in summary_rec["summary_markdown"]

        obsidian_daily = isolated_env["obsidian"] / "Daily" / f"{today_str}.md"
        assert obsidian_daily.is_file()
        assert "补充测试语音内容" in obsidian_daily.read_text(encoding="utf-8")

        ev_body = client.get("/api/hardware/events").json()
        assert any(e["kind"] == "auto_summary" and e["status"] == "ok" for e in ev_body["events"])
        assert ev_body["auto_summarize"]["last_date"] == today_str
        assert ev_body["auto_summarize"]["last_triggered_at"] is not None

        # 2. Audio upload also triggers debounced auto-summarize when completed
        with m4a_path.open("rb") as fh:
            up = client.post(
                "/api/audio/upload?sync=1",
                data={
                    "chunk_id": f"auto_sum_audio_{uuid.uuid4().hex[:8]}",
                    "recorded_at": "2026-12-10T10:00:00+08:00",
                    "duration_sec": "3.0",
                },
                files={"file": ("speech.m4a", fh, "audio/mp4")},
            )
        assert up.status_code == 200
        assert up.json()["status"] == "done"

        deadline2 = time.time() + 5.0
        audio_day_summary = None
        while time.time() < deadline2:
            audio_day_summary = storage.get_daily_summary("2026-12-10")
            if audio_day_summary is not None:
                break
            time.sleep(0.15)
        assert audio_day_summary is not None
        assert (isolated_env["obsidian"] / "Daily" / "2026-12-10.md").is_file()

        # 3. ECHOBEAN_DISABLE_AUTO_SUMMARIZE=1 skips scheduling
        monkeypatch.setenv("ECHOBEAN_DISABLE_AUTO_SUMMARIZE", "1")
        assert server._schedule_auto_summarize("2026-12-09") is False


def test_activity_heatmap_metrics_clamping_and_streak(isolated_env: dict[str, Path]) -> None:
    """Verify GET /api/activity aggregates daily counts, speech_sec, highlights, clips, levels, and streak."""
    from datetime import timedelta

    today = datetime.now().astimezone().date()
    d0 = today.strftime("%Y-%m-%d")
    d1 = (today - timedelta(days=1)).strftime("%Y-%m-%d")
    d3 = (today - timedelta(days=3)).strftime("%Y-%m-%d")

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        # Today: 2 audio chunks (150s total) + 1 highlight
        t_today_1 = storage.create_simulated_audio_task(
            device_id="sim-01",
            device_name="Passport",
            vendor="folotoy",
            transcript="今天讨论了声纹记忆热力图和产品节奏。",
            duration_sec=90.0,
            recorded_at=f"{d0}T10:00:00+08:00",
        )
        assert t_today_1["date_str"] == d0
        storage.create_simulated_audio_task(
            device_id="sim-01",
            device_name="Passport",
            vendor="folotoy",
            transcript="下午复盘录音质量。",
            duration_sec=60.0,
            recorded_at=f"{d0}T14:30:00+08:00",
        )
        storage.create_highlight_task(
            timestamp=f"{d0}T15:00:00+08:00",
            note="重点：本周完成 macOS 声纹热力图上线",
        )

        # Yesterday: 1 clip task
        storage.create_webhook_note_task(
            title="视频选题灵感",
            transcript="记录一个关于 Plaud 和本地隐私的短视频选题。",
            source_app="shortcut",
            recorded_at=f"{d1}T19:00:00+08:00",
        )

        # 3 days ago (gap on 2 days ago breaks streak at 2): 1 audio chunk
        storage.create_simulated_audio_task(
            device_id="sim-01",
            device_name="Passport",
            vendor="folotoy",
            transcript="三天前的散步想法。",
            duration_sec=25.0,
            recorded_at=f"{d3}T09:15:00+08:00",
        )

        # Default days=84
        r = client.get("/api/activity")
        assert r.status_code == 200, r.text
        body = r.json()
        assert body["ok"] is True
        assert body["days"] == 84
        assert len(body["items"]) == 84
        assert body["total_records"] == 5
        assert body["total_speech_sec"] == pytest.approx(175.0, abs=0.01)
        assert body["active_days"] == 3
        assert body["streak_days"] == 2

        by_date = {item["date"]: item for item in body["items"]}
        assert by_date[d0]["count"] == 3
        assert by_date[d0]["speech_sec"] == pytest.approx(150.0, abs=0.01)
        assert by_date[d0]["highlights"] == 1
        assert by_date[d0]["clips"] == 0
        assert by_date[d0]["level"] >= 2

        assert by_date[d1]["count"] == 1
        assert by_date[d1]["clips"] == 1
        assert by_date[d1]["level"] == 1

        assert by_date[d3]["count"] == 1
        assert by_date[d3]["level"] == 1

        # Clamping checks: min=7, max=365
        assert client.get("/api/activity?days=2").json()["days"] == 7
        assert client.get("/api/activity?days=999").json()["days"] == 365


def test_ask_memories_cjk_english_local_and_byok_llm(
    isolated_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify POST /api/ask supports CJK/English retrieval, intent prompts, offline fallback, and BYOK LLM."""
    from datetime import timedelta

    today = datetime.now().astimezone().date()
    d0 = today.strftime("%Y-%m-%d")
    d2 = (today - timedelta(days=2)).strftime("%Y-%m-%d")
    d5 = (today - timedelta(days=5)).strftime("%Y-%m-%d")

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        t_passport = storage.create_simulated_audio_task(
            device_id="passport-01",
            device_name="AI Passport",
            vendor="folotoy",
            transcript="今天调试了 AI 护照的蓝牙配网流程，记得明天测试断网缓存续传。",
            duration_sec=35.0,
            recorded_at=f"{d0}T11:20:00+08:00",
        )
        t_plaud = storage.create_webhook_note_task(
            title="Plaud 硬件对比笔记",
            transcript="对比了 Plaud Note 的录音体验，我们的本地零费用架构更有优势。",
            source_app="webhook",
            recorded_at=f"{d2}T16:40:00+08:00",
        )
        t_topic = storage.create_highlight_task(
            timestamp=f"{d5}T20:10:00+08:00",
            note="视频选题：为什么全天候随身录音必须本地优先？",
        )
        storage.save_daily_summary(
            date_str=d2,
            summary_markdown="## 每日总结\n- 讨论了 Plaud 硬件差异与视频选题方向。",
            used_llm=False,
            llm_backend="offline-structured",
            written_paths=[],
        )

        # Empty question -> 400
        assert client.post("/api/ask", json={"question": "   "}).status_code == 400

        # 1. Chinese query: "护照" -> local offline mode
        r_cn = client.post("/api/ask", json={"question": "护照", "days": 90, "limit": 8})
        assert r_cn.status_code == 200, r_cn.text
        body_cn = r_cn.json()
        assert body_cn["ok"] is True
        assert body_cn["mode"] == "local"
        assert body_cn["question"] == "护照"
        assert len(body_cn["citations"]) >= 1
        assert body_cn["citations"][0]["task_id"] == t_passport["id"]
        assert body_cn["citations"][0]["date"] == d0
        assert "护照" in body_cn["citations"][0]["snippet"]
        assert d0 in body_cn["answer"]

        # 2. English query: "Plaud" (case-insensitive)
        r_en = client.post("/api/ask", json={"question": "plaud", "days": 90})
        assert r_en.status_code == 200
        body_en = r_en.json()
        assert body_en["mode"] == "local"
        cited_ids = [c["task_id"] for c in body_en["citations"]]
        assert t_plaud["id"] in cited_ids

        # 3. Multi-char Chinese query: "视频选题"
        r_topic = client.post("/api/ask", json={"question": "视频选题", "days": 90})
        assert r_topic.status_code == 200
        body_topic = r_topic.json()
        assert any(c["task_id"] == t_topic["id"] for c in body_topic["citations"])

        # 4. Starter prompt: highlight intent
        r_hl = client.post("/api/ask", json={"question": "最近我标了哪些重点？", "days": 90})
        assert r_hl.status_code == 200
        assert any(c["task_id"] == t_topic["id"] for c in r_hl.json()["citations"])

        # 5. Unmatched specific query -> clean empty citations
        r_none = client.post("/api/ask", json={"question": "量子纠缠火星移民", "days": 90})
        assert r_none.status_code == 200
        assert r_none.json()["citations"] == []
        assert r_none.json()["mode"] == "local"

        # 6. BYOK LLM mode (mocked httpx.post) + graceful fallback on failure
        cfg_resp = client.post(
            "/api/config",
            json={
                "llm_provider": "openai_compat",
                "llm_base_url": "https://api.example.test/v1",
                "llm_model": "deepseek-chat",
                "llm_api_key": "sk-test-ask-key",
            },
        )
        assert cfg_resp.status_code == 200

        class _FakeResp:
            def raise_for_status(self) -> None:
                return None

            def json(self) -> dict[str, Any]:
                return {
                    "choices": [
                        {
                            "message": {
                                "content": f"你在 [{d0} 11:20] 调试了 AI 护照蓝牙配网，并计划次日测试断网续传。"
                            }
                        }
                    ]
                }

        captured_payload: dict[str, Any] = {}

        def _fake_post(url: str, json: dict[str, Any], headers: dict[str, str], timeout: float) -> _FakeResp:
            captured_payload["url"] = url
            captured_payload["json"] = json
            captured_payload["headers"] = headers
            return _FakeResp()

        monkeypatch.setattr(server.httpx, "post", _fake_post)
        r_llm = client.post("/api/ask", json={"question": "AI护照最近进展是什么？", "days": 90})
        assert r_llm.status_code == 200
        body_llm = r_llm.json()
        assert body_llm["mode"] == "llm"
        assert d0 in body_llm["answer"]
        assert captured_payload["url"] == "https://api.example.test/v1/chat/completions"
        assert captured_payload["headers"]["Authorization"] == "Bearer sk-test-ask-key"

        # Simulate LLM failure -> graceful fallback to local mode
        def _failing_post(*args: Any, **kwargs: Any) -> Any:
            raise httpx.ConnectError("network down")

        monkeypatch.setattr(server.httpx, "post", _failing_post)
        r_fb = client.post("/api/ask", json={"question": "护照", "days": 90})
        assert r_fb.status_code == 200
        body_fb = r_fb.json()
        assert body_fb["mode"] == "local"
        assert len(body_fb["citations"]) >= 1


def test_ask_memories_obsidian_joint_search(
    isolated_env: dict[str, Path],
) -> None:
    """Verify POST /api/ask joint search over Obsidian Vault Markdown notes and voice memories."""
    today = datetime.now().astimezone().date()
    d0 = today.strftime("%Y-%m-%d")

    # Simulate realistic Obsidian Vault root with `.obsidian/` and `EchoBean/` subfolder
    vault_root = isolated_env["obsidian"].parent
    (vault_root / ".obsidian").mkdir(parents=True, exist_ok=True)
    (vault_root / ".obsidian" / "ignored.md").write_text("# Hidden\n声纹胶囊架构机密", encoding="utf-8")
    (vault_root / ".trash").mkdir(parents=True, exist_ok=True)
    (vault_root / ".trash" / "deleted.md").write_text("# Deleted\n声纹胶囊架构回收站", encoding="utf-8")
    (vault_root / "node_modules").mkdir(parents=True, exist_ok=True)
    (vault_root / "node_modules" / "pkg.md").write_text("# Pkg\n声纹胶囊架构依赖", encoding="utf-8")

    # Oversized file (> 512 KB) should be skipped
    oversized = vault_root / "Projects" / "huge_dump.md"
    oversized.parent.mkdir(parents=True, exist_ok=True)
    oversized.write_text("# Huge Dump\n" + ("声纹胶囊架构 " * 45000), encoding="utf-8")
    assert oversized.stat().st_size > 512 * 1024

    # Real user Obsidian note with YAML frontmatter & markdown syntax
    project_note = vault_root / "Projects" / "EchoCapsule_Architecture.md"
    project_note.write_text(
        "---\n"
        f"date: {d0}\n"
        'title: "声纹胶囊架构设计"\n'
        "tags: [architecture, echo]\n"
        "---\n\n"
        "# 声纹胶囊架构设计\n\n"
        "核心目标：实现 **零云端依赖** 的 [[本地声纹检索]] 与离线知识图谱联合问答。\n\n"
        "- [ ] 完成 ESP32 低功耗唤醒与 5MB SPIFFS 断网缓存验证。\n",
        encoding="utf-8",
    )

    # Echooooo's own exported daily summary file matching `daily_summaries` should not duplicate
    daily_export = isolated_env["obsidian"] / "Daily" / f"{d0}.md"
    daily_export.parent.mkdir(parents=True, exist_ok=True)
    daily_export.write_text(
        f"---\ndate: {d0}\ntags: [echobean, daily]\n---\n\n# Echooooo 日报 · {d0}\n\n讨论了声纹胶囊架构设计方案。\n",
        encoding="utf-8",
    )

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        local_tz = datetime.now().astimezone().tzinfo
        t_voice = storage.create_simulated_audio_task(
            device_id="passport-obs-01",
            device_name="AI Passport",
            vendor="folotoy",
            transcript="刚才散步时想到声纹胶囊架构可以先在 macOS 本地完成检索融合。",
            duration_sec=28.0,
            recorded_at=datetime(today.year, today.month, today.day, 14, 15, tzinfo=local_tz).isoformat(),
        )
        storage.save_daily_summary(
            date_str=d0,
            summary_markdown="## 每日总结\n- 讨论了声纹胶囊架构设计方案。",
            used_llm=False,
            llm_backend="offline-structured",
            written_paths=[str(daily_export)],
        )

        # 1. include_obsidian=True (default) finds both voice memory and custom Obsidian note
        r_joint = client.post(
            "/api/ask",
            json={"question": "声纹胶囊架构", "days": 90, "limit": 8, "include_obsidian": True},
        )
        assert r_joint.status_code == 200, r_joint.text
        body_joint = r_joint.json()
        assert body_joint["ok"] is True
        assert body_joint["obsidian_scanned"] == 1  # Only project_note (hidden/trash/node_modules/oversized/daily skipped)
        assert body_joint["obsidian_matched"] >= 1

        obs_citations = [c for c in body_joint["citations"] if c["kind"] == "obsidian"]
        voice_citations = [c for c in body_joint["citations"] if c["task_id"] == t_voice["id"]]
        assert len(obs_citations) == 1
        assert len(voice_citations) == 1

        obs_c = obs_citations[0]
        assert obs_c["title"] == "声纹胶囊架构设计"
        assert obs_c["date"] == d0
        assert obs_c["source_path"] == str(project_note.resolve())
        assert obs_c["obsidian_url"].startswith("obsidian://open?path=")
        assert "[[" not in obs_c["snippet"] and "**" not in obs_c["snippet"]
        assert "[Obsidian · 声纹胶囊架构设计]" in body_joint["answer"]
        assert f"[{d0} 14:15 · 语音]" in body_joint["answer"]

        # 2. Cross-source overview starter prompt returns both voice and Obsidian notes
        r_cross = client.post(
            "/api/ask",
            json={"question": "结合 Obsidian 笔记，梳理近期核心想法", "days": 90, "include_obsidian": True},
        )
        assert r_cross.status_code == 200, r_cross.text
        body_cross = r_cross.json()
        assert body_cross["obsidian_matched"] >= 1
        assert any(c["kind"] == "obsidian" for c in body_cross["citations"])
        assert any(c["kind"] != "obsidian" for c in body_cross["citations"])

        # 3. include_obsidian=False excludes Obsidian notes completely
        r_no_obs = client.post(
            "/api/ask",
            json={"question": "声纹胶囊架构", "days": 90, "limit": 8, "include_obsidian": False},
        )
        assert r_no_obs.status_code == 200, r_no_obs.text
        body_no_obs = r_no_obs.json()
        assert body_no_obs["obsidian_scanned"] == 0
        assert body_no_obs["obsidian_matched"] == 0
        assert all(c["kind"] != "obsidian" for c in body_no_obs["citations"])
        assert any(c["task_id"] == t_voice["id"] for c in body_no_obs["citations"])


def test_passport_offline_crc_scoped_chunk_id_prevents_silent_drop(
    isolated_env: dict[str, Path],
) -> None:
    """Offline flash/USB slots with CRC32-scoped chunk_id stay idempotent on retry without dropping new recordings."""
    import zlib

    adpcm_a = bytes([0x12, 0x34] * 400)
    adpcm_b = bytes([0x56, 0x78] * 400)
    crc_a = f"{zlib.crc32(adpcm_a) & 0xFFFFFFFF:08x}"
    crc_b = f"{zlib.crc32(adpcm_b) & 0xFFFFFFFF:08x}"
    assert crc_a != crc_b

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)

        def post_slot(payload: bytes, chunk_id: str, transport: str) -> dict[str, Any]:
            resp = client.post(
                "/api/ingest/audio?sync=0",
                files={"file": ("offline_1.adpcm", payload, "application/octet-stream")},
                data={
                    "device_type": "esp32",
                    "device_id": "folotoy-passport-01",
                    "device_name": "FoloToy AI Passport",
                    "firmware_version": "1.5.0",
                    "transport": transport,
                    "codec": "adpcm",
                    "sample_rate": "16000",
                    "channels": "1",
                    "session_id": "offline_folotoy-passport-01",
                    "seq": "1",
                    "chunk_id": chunk_id,
                    "duration_sec": "0.10",
                    "is_highlight": "false",
                    "highlight_note": "",
                },
            )
            assert resp.status_code == 200, resp.text
            return resp.json()

        first = post_slot(adpcm_a, f"offline_folotoy-passport-01_s1_{crc_a}", "offline_flash")
        assert first["ok"] is True
        assert first["duplicate"] is False

        retry = post_slot(adpcm_a, f"offline_folotoy-passport-01_s1_{crc_a}", "usb_serial")
        assert retry["ok"] is True
        assert retry["duplicate"] is True
        assert retry["task_id"] == first["task_id"]

        distinct = post_slot(adpcm_b, f"offline_folotoy-passport-01_s1_{crc_b}", "usb_serial")
        assert distinct["ok"] is True
        assert distinct["duplicate"] is False
        assert distinct["task_id"] != first["task_id"]

        ev_resp = client.get("/api/hardware/events?limit=10")
        assert ev_resp.status_code == 200, ev_resp.text
        assert len(ev_resp.json()["events"]) >= 2


def test_ios_ble_relay_upload_preserves_passport_device_attribution(
    isolated_env: dict[str, Path],
) -> None:
    """iPhone BLE relay uploads via /api/audio/upload preserve folotoy-ble device attribution and ble_relay transport."""
    import io
    import wave

    wav_buf = io.BytesIO()
    with wave.open(wav_buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(16000)
        wf.writeframes(b"\x00\x00" * 1600)

    with TestClient(server.app) as client:
        _configure_paths(client, isolated_env)
        resp = client.post(
            "/api/audio/upload?sync=0",
            files={"file": ("passport_ble_seg1.wav", wav_buf.getvalue(), "audio/wav")},
            data={
                "chunk_id": "ble_passport_test_seg1",
                "recorded_at": "2026-12-16T20:10:00+08:00",
                "duration_sec": "0.10",
                "saved_silence_sec": "0.0",
                "is_highlight": "false",
                "highlight_note": "",
                "device_type": "folotoy-ble",
                "device_name": "Echooooo-Passport (BLE)",
                "firmware_version": "1.6.0",
                "battery_pct": "84",
                "seq": "7",
                "session_id": "offline_s7",
                "session_label": "AI工牌离线同步",
                "force_transcribe": "false",
            },
        )
        assert resp.status_code == 200, resp.text
        body = resp.json()
        assert body["ok"] is True
        assert body["device_type"] == "folotoy-ble"
        assert body["device_id"] == "folotoy-passport-01"
        assert body["seq"] == 7

        devs = client.get("/api/devices")
        assert devs.status_code == 200, devs.text
        items = devs.json()["devices"]
        passport = next(d for d in items if d["device_id"] == "folotoy-passport-01")
        assert passport["vendor"] == "folotoy"
        assert passport["transport"] == "ble_relay"
        assert passport["firmware_version"] == "1.6.0"
        assert passport["battery_pct"] == 84
