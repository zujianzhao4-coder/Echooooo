"""Regression tests for SSE graceful shutdown, highlight events, memory_ai polished transcripts,
delete-while-finishing race, error path redaction, GDrive null date, and version/CI tooling."""

from __future__ import annotations

import asyncio
import importlib.util
import json
import os
import signal
import socket
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from backend import (  # noqa: E402
    diagnostics,
    event_bus,
    google_drive_sync,
    memory_ai,
    server,
    storage,
)


@pytest.fixture()
def reg_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, Path]:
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
    monkeypatch.setenv("ECHOBEAN_PORT", "18771")
    monkeypatch.setenv("ECHOBEAN_DISABLE_BONJOUR", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_DSH", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_RCLONE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_LOCAL_LLM_PROBE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_AUTO_SUMMARIZE", "1")
    monkeypatch.setenv("ECHOBEAN_CLOUD_STORAGE_DIR", str(tmp_path / "EmptyCloud"))

    storage.reset_init_cache()
    memory_ai.clear_obsidian_cache()
    diagnostics.invalidate_local_llm_cache()
    google_drive_sync.invalidate_rclone_cache()
    event_bus.event_bus.reset()

    yield {
        "tmp": tmp_path,
        "data": data_dir,
        "obsidian": obsidian_dir,
        "notebooklm": notebooklm_dir,
        "sync": sync_dir,
    }

    with server._TASK_RUN_LOCKS_GUARD:
        server._SUBMITTED_TASK_IDS.clear()


def _configure_env(client: TestClient, env_dirs: dict[str, Path]) -> None:
    r = client.post(
        "/api/config",
        json={
            "obsidian_vault_dir": str(env_dirs["obsidian"]),
            "notebooklm_dir": str(env_dirs["notebooklm"]),
            "sync_dirs": [str(env_dirs["sync"])],
            "llm_provider": "offline",
            "auto_summarize_enabled": False,
            "watch_folder_enabled": False,
        },
    )
    assert r.status_code == 200, r.text


def _find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def test_highlight_sse_event_type_respects_task_status(reg_env: dict[str, Path]) -> None:
    """Highlighting a queued/processing task must emit task.updated (never task.done); done tasks emit task.done."""
    with TestClient(server.app) as client:
        _configure_env(client, reg_env)
        audio_dir = reg_env["data"] / "audio"
        audio_dir.mkdir(parents=True, exist_ok=True)
        wav = audio_dir / "hl_state.m4a"
        wav.write_bytes(b"\x00" * 64)

        task, _ = storage.create_audio_task(
            chunk_id="hl-race-1",
            recorded_at="2026-12-18T10:00:00+08:00",
            audio_path=str(wav),
            duration_sec=5.0,
            saved_silence_sec=0.0,
            is_highlight=False,
            highlight_note="",
            device_name="mac",
        )

        # 1. Queued segment -> task.updated, never task.done
        event_bus.event_bus.reset()
        r_queued = client.post(f"/api/segments/{task['id']}/highlight", json={"highlighted": True, "note": "排队中"})
        assert r_queued.status_code == 200, r_queued.text
        evs_queued = event_bus.event_bus.recent_events(limit=10)
        assert any(ev["type"] == "task.updated" and ev["data"]["status"] == "queued" for ev in evs_queued)
        assert not any(ev["type"] == "task.done" for ev in evs_queued)

        # 2. Processing segment -> task.updated, never task.done
        storage.update_task(task["id"], status="processing")
        event_bus.event_bus.reset()
        r_proc = client.post(f"/api/segments/{task['id']}/highlight", json={"highlighted": False})
        assert r_proc.status_code == 200, r_proc.text
        evs_proc = event_bus.event_bus.recent_events(limit=10)
        assert any(ev["type"] == "task.updated" and ev["data"]["status"] == "processing" for ev in evs_proc)
        assert not any(ev["type"] == "task.done" for ev in evs_proc)

        # 3. Done segment -> backward-compatible task.done
        storage.update_task(task["id"], status="done", transcript="已完成转写")
        event_bus.event_bus.reset()
        r_done = client.post(f"/api/segments/{task['id']}/highlight", json={"highlighted": True, "note": "已完成重点"})
        assert r_done.status_code == 200, r_done.text
        evs_done = event_bus.event_bus.recent_events(limit=10)
        assert any(ev["type"] == "task.done" and ev["data"]["status"] == "done" for ev in evs_done)


def test_memory_ai_prefers_polished_transcript_and_chat_respects_include_related(
    reg_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """memory_ai uses metadata.polished_transcript across insights/related/chat, and chat honors include_related=False."""
    with TestClient(server.app) as client:
        _configure_env(client, reg_env)

        t1 = storage.create_simulated_audio_task(
            device_id="dev-polish",
            device_name="Mac",
            vendor="mac",
            transcript="原始杂音口误稿件完全不相关",
            duration_sec=20.0,
            recorded_at="2026-12-18T11:00:00+08:00",
        )
        t1 = storage.update_task_metadata(
            t1["id"],
            {
                "polished_transcript": (
                    "今天重点讨论了量子退火算法在组合优化中的核心优势，记得明天完成 QUBO 基准测试。"
                )
            },
        )
        assert t1 is not None

        t2 = storage.create_simulated_audio_task(
            device_id="dev-polish",
            device_name="Mac",
            vendor="mac",
            transcript="无关原始占位词",
            duration_sec=15.0,
            recorded_at="2026-12-17T11:00:00+08:00",
        )
        t2 = storage.update_task_metadata(
            t2["id"],
            {"polished_transcript": "量子退火与 QUBO 组合优化实验记录。"},
        )
        assert t2 is not None

        # 1. Local insights should extract from polished_transcript (not raw typo transcript)
        insights = memory_ai.generate_segment_insights(t1, force=True)
        assert "量子退火" in insights["one_liner"]
        assert any("QUBO" in a or "基准测试" in a for a in insights["action_items"])
        assert "原始杂音口误" not in insights["one_liner"]

        # 2. Related memories should match via polished_transcript on both target and candidate
        related = memory_ai.find_related_memories(t1, [t1, t2], limit=5)
        assert len(related) == 1
        assert related[0]["task_id"] == t2["id"]
        assert "QUBO" in related[0]["snippet"] or "量子退火" in related[0]["snippet"]

        # 3. Chat local mode uses polished_transcript and includes related by default
        r_with_rel = client.post(
            f"/api/segments/{t1['id']}/chat",
            json={"question": "有哪些待办行动项？"},
        )
        assert r_with_rel.status_code == 200, r_with_rel.text
        data_with_rel = r_with_rel.json()
        assert t2["id"] in data_with_rel["related_ids"]
        assert "QUBO" in data_with_rel["answer"] or "基准测试" in data_with_rel["answer"]

        # 4. Chat with include_related=False skips find_related_memories completely
        find_calls = 0
        orig_find = memory_ai.find_related_memories

        def _spy_find(*args: Any, **kwargs: Any) -> list[dict[str, Any]]:
            nonlocal find_calls
            find_calls += 1
            return orig_find(*args, **kwargs)

        monkeypatch.setattr(memory_ai, "find_related_memories", _spy_find)
        r_no_rel = client.post(
            f"/api/segments/{t1['id']}/chat",
            json={"question": "核心结论是什么？", "include_related": False},
        )
        assert r_no_rel.status_code == 200, r_no_rel.text
        assert find_calls == 0
        assert r_no_rel.json()["related_ids"] == []
        assert "量子退火" in r_no_rel.json()["answer"]

        # 5. LLM prompt receives polished_transcript in both insights and chat
        captured_prompts: list[list[dict[str, str]]] = []
        client.post(
            "/api/config",
            json={
                "llm_provider": "openai_compat",
                "llm_base_url": "https://api.example.test/v1",
                "llm_model": "test-model",
                "llm_api_key": "sk-test",
            },
        )

        def _fake_llm(messages: list[dict[str, str]], *_args: Any, **_kwargs: Any) -> tuple[str, str]:
            captured_prompts.append(messages)
            return ("已基于精修转写回答。", "test-model")

        monkeypatch.setattr(memory_ai, "_call_chat_llm", _fake_llm)
        chat_llm = memory_ai.chat_with_segment(t1, "总结核心内容", related_tasks=[])
        assert chat_llm["mode"] == "llm"
        sys_prompt = captured_prompts[-1][0]["content"]
        assert "量子退火算法" in sys_prompt
        assert "原始杂音口误" not in sys_prompt


def test_sanitize_error_message_redacts_local_host_paths() -> None:
    """_sanitize_error_message strips Unix & Windows host paths to <local-path>/<basename> before truncating."""
    mac_root = "/" + "Users"
    linux_root = "/" + "home"
    alice_home = f"{mac_root}/alice"
    secret_home = f"{mac_root}/secretuser"
    cases = [
        (
            f"[Errno 2] No such file or directory: '{alice_home}/Documents/EchoBean/secret.m4a'",
            "<local-path>/secret.m4a",
            [alice_home, "Documents"],
        ),
        (
            f'ffmpeg failed on "{alice_home}/Library/Application Support/EchoBean/clip 1.wav"',
            '"<local-path>/clip 1.wav"',
            [alice_home, "Application Support"],
        ),
        (
            "Cannot write /var/folders/ab/cd123/T/tmp999.wav: permission denied",
            "<local-path>/tmp999.wav:",
            ["/var/folders", "cd123"],
        ),
        (
            "Failed reading /private/tmp/echobean/voice.m4a.",
            "<local-path>/voice.m4a.",
            ["/private/tmp"],
        ),
        (
            f"Permission denied at {linux_root}/bob/audio/raw.flac",
            "<local-path>/raw.flac",
            [f"{linux_root}/bob"],
        ),
        (
            r"Error opening C:\Users\alice\Music\memo.m4a",
            "<local-path>/memo.m4a",
            [r"C:\Users\alice", "Music"],
        ),
    ]
    for raw, must_contain, must_not_contain in cases:
        sanitized = server._sanitize_error_message(raw)
        assert must_contain in sanitized, f"Expected {must_contain!r} in {sanitized!r}"
        for forbidden in must_not_contain:
            assert forbidden not in sanitized, f"Leaked {forbidden!r} in {sanitized!r}"

    # Home root path must not leak username as basename
    home_sanitized = server._sanitize_error_message(f"Cannot access {secret_home} and {linux_root}/secretuser2/")
    assert "secretuser" not in home_sanitized
    assert "<local-path>" in home_sanitized

    # URLs and API paths must stay intact
    url_msg = server._sanitize_error_message(f"GET https://example.com{alice_home}/info failed on /api/segments/seg_1")
    assert f"https://example.com{alice_home}/info" in url_msg
    assert "/api/segments/seg_1" in url_msg

    # Redaction occurs before max_len truncation
    deep_path = f"{alice_home}/" + ("nested/" * 40) + "target.m4a"
    trunc = server._sanitize_error_message(f"missing {deep_path}", max_len=60)
    assert "<local-path>/target.m4a" in trunc
    assert alice_home not in trunc


def test_gdrive_sync_accepts_explicit_null_date(
    reg_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """POST /api/gdrive/sync accepts explicit {'date': null} without HTTP 422."""
    captured: list[str | None] = []

    def _fake_sync(_cfg: Any, *, date_str: str | None = None, mode_override: str | None = None) -> dict[str, Any]:
        captured.append(date_str)
        return {"ok": True, "date": date_str, "mode": mode_override or "desktop"}

    monkeypatch.setattr(google_drive_sync, "sync_to_google_drive", _fake_sync)

    with TestClient(server.app) as client:
        _configure_env(client, reg_env)
        r_null = client.post("/api/gdrive/sync", json={"date": None})
        assert r_null.status_code == 200, r_null.text
        assert r_null.json()["ok"] is True
        assert captured[-1] is None

        r_date = client.post("/api/gdrive/sync", json={"date": "2026-12-18"})
        assert r_date.status_code == 200, r_date.text
        assert captured[-1] == "2026-12-18"


def test_process_audio_task_delete_while_finishing_suppresses_ghost_task_done(
    reg_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Deleting an audio segment right as ASR finishes or during Obsidian refresh must never publish ghost task.done."""
    with TestClient(server.app) as client:
        _configure_env(client, reg_env)
        audio_dir = reg_env["data"] / "audio"
        audio_dir.mkdir(parents=True, exist_ok=True)

        # Case 1: Deleted during transcribe_audio (succeeds with text, before update_task(done))
        wav1 = audio_dir / "race_asr_done.m4a"
        wav1.write_bytes(b"\x01" * 64)
        t1, _ = storage.create_audio_task(
            chunk_id="race-asr-finish-1",
            recorded_at="2026-12-18T12:00:00+08:00",
            audio_path=str(wav1),
            duration_sec=4.0,
            saved_silence_sec=0.0,
            is_highlight=False,
            highlight_note="",
            device_name="mac",
        )
        refresh_calls = 0
        orig_refresh = server._refresh_daily_obsidian

        def _spy_refresh(date_str: str) -> Any:
            nonlocal refresh_calls
            refresh_calls += 1
            return orig_refresh(date_str)

        def _transcribe_then_delete(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            storage.delete_task(t1["id"])
            return {"text": "刚转写完就被删了", "engine": "mock", "model": "mock", "duration_sec": 4.0}

        monkeypatch.setattr(server.asr, "transcribe_audio", _transcribe_then_delete)
        monkeypatch.setattr(server, "_refresh_daily_obsidian", _spy_refresh)
        event_bus.event_bus.reset()

        assert server._process_audio_task(t1["id"]) is None
        assert refresh_calls == 0
        assert not any(ev["type"] == "task.done" for ev in event_bus.event_bus.recent_events(limit=20))

        # Case 2: Deleted during _refresh_daily_obsidian (after update_task(done), before task.done publish)
        wav2 = audio_dir / "race_export_done.m4a"
        wav2.write_bytes(b"\x02" * 64)
        t2, _ = storage.create_audio_task(
            chunk_id="race-asr-finish-2",
            recorded_at="2026-12-18T12:05:00+08:00",
            audio_path=str(wav2),
            duration_sec=4.0,
            saved_silence_sec=0.0,
            is_highlight=False,
            highlight_note="",
            device_name="mac",
        )
        deleted_once = False

        def _transcribe_ok(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            return {"text": "导出中途被删除", "engine": "mock", "model": "mock", "duration_sec": 4.0}

        def _refresh_then_delete(date_str: str) -> Any:
            nonlocal deleted_once
            res = orig_refresh(date_str)
            if not deleted_once:
                deleted_once = True
                storage.delete_task(t2["id"])
            return res

        monkeypatch.setattr(server.asr, "transcribe_audio", _transcribe_ok)
        monkeypatch.setattr(server, "_refresh_daily_obsidian", _refresh_then_delete)
        event_bus.event_bus.reset()

        assert server._process_audio_task(t2["id"]) is None
        assert not any(ev["type"] == "task.done" for ev in event_bus.event_bus.recent_events(limit=20))


def test_uvicorn_graceful_shutdown_closes_open_sse_stream_fast(tmp_path: Path) -> None:
    """SIGTERM with an open GET /api/events SSE stream must close SSE and exit cleanly in <1.5s (not 3s hang)."""
    # 1. Verify EventBus.shutdown() idempotency directly
    bus = event_bus.EventBus()

    async def _check_idempotent() -> None:
        started = asyncio.Event()

        async def _consumer() -> None:
            async for _chunk in bus.subscribe(heartbeat_sec=30.0):
                started.set()

        t = asyncio.create_task(_consumer())
        await asyncio.wait_for(started.wait(), timeout=1.0)
        bus.shutdown()
        bus.shutdown()  # Second call must be a safe no-op
        await asyncio.wait_for(t, timeout=0.5)
        assert bus.subscriber_count() == 0

    asyncio.run(_check_idempotent())

    # 2. Live end-to-end subprocess check: real `python -m backend` + open SSE + SIGTERM
    port = _find_free_port()
    data_dir = tmp_path / "live_data"
    live_obsidian = tmp_path / "live_obsidian"
    live_nlm = tmp_path / "live_nlm"
    data_dir.mkdir(parents=True, exist_ok=True)
    live_obsidian.mkdir(parents=True, exist_ok=True)
    live_nlm.mkdir(parents=True, exist_ok=True)
    (data_dir / "config.json").write_text(
        json.dumps(
            {
                "obsidian_vault_dir": str(live_obsidian),
                "notebooklm_dir": str(live_nlm),
                "sync_dirs": [],
                "llm_provider": "offline",
                "auto_summarize_enabled": False,
            }
        ),
        encoding="utf-8",
    )
    env = os.environ.copy()
    env.update(
        {
            "ECHOBEAN_HOST": "127.0.0.1",
            "ECHOBEAN_PORT": str(port),
            "ECHOBEAN_DATA_DIR": str(data_dir),
            "ECHOBEAN_DISABLE_BONJOUR": "1",
            "ECHOBEAN_DISABLE_DSH": "1",
            "ECHOBEAN_DISABLE_RCLONE": "1",
            "ECHOBEAN_DISABLE_LOCAL_LLM_PROBE": "1",
            "ECHOBEAN_DISABLE_AUTO_SUMMARIZE": "1",
            "ECHOBEAN_CLOUD_STORAGE_DIR": str(tmp_path / "EmptyCloud"),
        }
    )
    env.pop("ECHOBEAN_CONFIG", None)

    proc = subprocess.Popen(
        [sys.executable, "-m", "backend"],
        cwd=str(REPO_ROOT),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        base_url = f"http://127.0.0.1:{port}"
        deadline = time.monotonic() + 10.0
        ready = False
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                out, err = proc.communicate(timeout=1.0)
                pytest.fail(f"Backend exited prematurely (rc={proc.returncode}): {out}\n{err}")
            try:
                resp = httpx.get(f"{base_url}/api/health", timeout=0.5)
                if resp.status_code == 200:
                    ready = True
                    break
            except Exception:
                time.sleep(0.05)
        assert ready, "Backend did not become healthy in time"

        with httpx.stream("GET", f"{base_url}/api/events?heartbeat_sec=30", timeout=5.0) as sse_resp:
            assert sse_resp.status_code == 200
            line_iter = sse_resp.iter_lines()
            saw_connected = False
            for line in line_iter:
                if line.startswith("event: connected"):
                    saw_connected = True
                    break
            assert saw_connected, "SSE stream did not emit connected event"

            # Send SIGTERM while the SSE stream is actively open and blocked on heartbeat_sec=30
            t0 = time.monotonic()
            proc.send_signal(signal.SIGTERM)

            # Drain SSE stream until server closes it
            for _ in line_iter:
                pass
            sse_closed_elapsed = time.monotonic() - t0

        rc = proc.wait(timeout=3.0)
        total_elapsed = time.monotonic() - t0
        _, stderr_text = proc.communicate(timeout=1.0)
        assert rc in (0, -signal.SIGTERM), f"Expected clean exit (0 or -SIGTERM), got {rc}\n{stderr_text}"
        assert "Application shutdown complete." in stderr_text, f"Lifespan shutdown did not complete:\n{stderr_text}"
        assert "timeout graceful shutdown exceeded" not in stderr_text, f"Uvicorn hit graceful timeout:\n{stderr_text}"
        assert sse_closed_elapsed < 1.5, f"SSE stream hung {sse_closed_elapsed:.2f}s on SIGTERM"
        assert total_elapsed < 1.5, f"Uvicorn graceful shutdown hung {total_elapsed:.2f}s (expected <1.5s)"
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=2.0)


def test_sync_version_monotonic_build_number_and_sidestore_workflow_plist_strip() -> None:
    """sync_version.py build numbers are strictly monotonic and SideStore CI strips Live Activities plist keys."""
    spec = importlib.util.spec_from_file_location("sync_version", REPO_ROOT / "scripts" / "sync_version.py")
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)

    assert mod.compute_build_number("1.6.1") == "10601"
    assert mod.compute_build_number("1.6.10") == "10610"
    assert mod.compute_build_number("1.7.0") == "10700"
    assert mod.compute_build_number("2.0.0") == "20000"

    ordered_versions = ["1.6.1", "1.6.9", "1.6.10", "1.7.0", "1.10.0", "2.0.0"]
    builds = [int(mod.compute_build_number(v)) for v in ordered_versions]
    assert builds == sorted(builds) and len(set(builds)) == len(builds)

    workflow_text = (REPO_ROOT / ".github" / "workflows" / "build-ios-ipa.yml").read_text(encoding="utf-8")
    assert 'PlistBuddy -c "Delete :NSSupportsLiveActivities"' in workflow_text
    assert 'PlistBuddy -c "Delete :NSSupportsLiveActivitiesFrequentUpdates"' in workflow_text


def test_obsidian_meetings_export_polished_filter_multipart_and_session_triggers(
    reg_env: dict[str, Path],
) -> None:
    """Obsidian exports independent Meetings/ notes with polished text, filtered errors,
    lossless multi-part splitting for >95KB meetings, and auto-sync on session summarize/patch/polish."""
    with TestClient(server.app) as client:
        _configure_env(client, reg_env)
        day = "2026-12-18"
        sid = "sess_mega_meeting_01"

        # Create 3 audio slices in one session: 2 done (one polished, one huge to test multi-part) + 1 failed error slice
        t1, _ = storage.create_audio_task(
            chunk_id="chunk-m1",
            recorded_at=f"{day}T14:19:00+08:00",
            audio_path="",
            duration_sec=180.0,
            saved_silence_sec=0.0,
            is_highlight=True,
            highlight_note="关键校准参数",
            device_name="iPhone",
            metadata_extra={"session_id": sid, "seq": 1},
        )
        storage.update_task(t1["id"], status="done", transcript="原始错别字 giub 校准参数")
        storage.update_task_metadata(t1["id"], {"polished_transcript": "润色后的 GitHub 校准参数"})

        t_err, _ = storage.create_audio_task(
            chunk_id="chunk-m2-err",
            recorded_at=f"{day}T14:22:00+08:00",
            audio_path="",
            duration_sec=60.0,
            saved_silence_sec=0.0,
            is_highlight=False,
            highlight_note="",
            device_name="iPhone",
            metadata_extra={"session_id": sid, "seq": 2},
        )
        storage.update_task(t_err["id"], status="error", transcript="", error="empty audio")

        # Create enough slices to exceed 95KB so lossless _Part2 splitting is exercised
        long_para = "这是一段用于验证四小时超长会议无截断分卷归档的真实中文会议记录内容。" * 35
        for idx in range(3, 45):
            tn, _ = storage.create_audio_task(
                chunk_id=f"chunk-m{idx}",
                recorded_at=f"{day}T14:{20 + (idx % 39):02d}:00+08:00",
                audio_path="",
                duration_sec=90.0,
                saved_silence_sec=0.0,
                is_highlight=False,
                highlight_note="",
                device_name="iPhone",
                metadata_extra={"session_id": sid, "seq": idx},
            )
            storage.update_task(tn["id"], status="done", transcript=f"第{idx}段核心讨论：{long_para}")

        # 1. Calling POST /api/sessions/{sid}/summarize must auto-sync Meetings/ + Daily/
        sum_res = client.post(f"/api/sessions/{sid}/summarize", json={"date": day, "force": True})
        assert sum_res.status_code == 200, sum_res.text

        meetings_dir = reg_env["obsidian"] / "Meetings"
        assert meetings_dir.is_dir()
        meeting_files = sorted(meetings_dir.glob(f"{day}_*.md"))
        assert len(meeting_files) >= 2, f"Expected multi-part split for >95KB meeting, got {meeting_files}"

        # Every individual meeting file must stay under 100KB, and zero content is truncated/lost
        combined_meeting_text = ""
        for mf in meeting_files:
            raw_bytes = mf.read_bytes()
            assert len(raw_bytes) <= 100 * 1024, f"{mf.name} exceeded 100KB ({len(raw_bytes)}B)"
            txt = raw_bytes.decode("utf-8")
            assert "内容过长已截断" not in txt
            combined_meeting_text += "\n" + txt

        # Polished transcript used instead of raw typo; failed error slice excluded; final slice #44 preserved!
        assert "润色后的 GitHub 校准参数" in combined_meeting_text
        assert "原始错别字 giub" not in combined_meeting_text
        assert "（处理中或无内容）" not in combined_meeting_text
        assert "第44段核心讨论" in combined_meeting_text
        assert "另有 1 段静音/识别失败未展开" in combined_meeting_text

        # Daily note stays under 100KB, links to Meetings/ (and Part 2), and has meetings_count: 1
        daily_path = reg_env["obsidian"] / "Daily" / f"{day}.md"
        daily_text = daily_path.read_text(encoding="utf-8")
        assert len(daily_text.encode("utf-8")) <= 100 * 1024
        assert "meetings_count: 1" in daily_text
        assert "[[Meetings/" in daily_text
        assert "_Part2|" in daily_text

        # 2. Renaming the session via PATCH /api/sessions/{sid} must update Meetings/ filename & clean stale old files
        patch_res = client.patch(
            f"/api/sessions/{sid}",
            json={"title": "真机校准专项评审会", "date_str": day},
        )
        assert patch_res.status_code == 200, patch_res.text
        renamed_files = sorted(meetings_dir.glob(f"{day}_*.md"))
        assert any("真机校准专项评审会" in f.name for f in renamed_files)
        # Old pre-rename files were cleaned up (no duplicate stale files left behind)
        assert all("真机校准专项评审会" in f.name for f in renamed_files)

        # 3. Single-segment polish via POST /api/segments/{id}/polish updates Obsidian automatically
        pol_res = client.post(f"/api/segments/{t1['id']}/polish", json={"apply_glossary": False})
        assert pol_res.status_code == 200, pol_res.text
        updated_part1 = renamed_files[0].read_text(encoding="utf-8")
        assert "真机校准专项评审会" in updated_part1
