"""Architecture reliability invariants for Echooooo backend."""

from __future__ import annotations

import asyncio
import os
import sqlite3
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from backend import (  # noqa: E402
    __main__ as backend_main,
    diagnostics,
    event_bus,
    exporter,
    google_drive_sync,
    memory_ai,
    server,
    storage,
)


@pytest.fixture()
def arch_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, Path]:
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
    monkeypatch.setenv("ECHOBEAN_PORT", "18769")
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


def test_queued_submitted_tasks_protected_from_stuck_recovery_and_lock_pruning(
    arch_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Tasks queued in _EXECUTOR (_SUBMITTED_TASK_IDS) are never marked stuck/error or lock-pruned."""
    with TestClient(server.app) as client:
        _configure_env(client, arch_env)

        # 1. Create a genuinely queued task tracked via _SUBMITTED_TASK_IDS + an orphaned stuck task
        audio_dir = arch_env["data"] / "audio"
        audio_dir.mkdir(parents=True, exist_ok=True)
        dummy_audio = audio_dir / "queued_sample.m4a"
        dummy_audio.write_bytes(b"\x00" * 64)

        queued_task, _ = storage.create_audio_task(
            chunk_id="arch-queued-live-1",
            recorded_at="2026-12-17T10:00:00+08:00",
            audio_path=str(dummy_audio),
            duration_sec=3.0,
            saved_silence_sec=0.0,
            is_highlight=False,
            highlight_note="",
            device_name="test",
        )
        orphan_task = storage.create_clip_task(
            url="https://example.com/orphan-stuck",
            source_app="web",
            note="",
            clipped_at="2026-12-17T10:01:00+08:00",
        )

        # Saturate the executor with 3 blocking jobs so our 4th task truly sits queued in _EXECUTOR
        gate = threading.Event()
        entered = threading.Event()
        entered_count = 0
        entered_lock = threading.Lock()

        def _blocker() -> None:
            nonlocal entered_count
            with entered_lock:
                entered_count += 1
                if entered_count >= 3:
                    entered.set()
            gate.wait(timeout=5.0)

        def _fake_transcribe(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            return {
                "text": "排队任务顺利完成转写",
                "engine": "mock",
                "model": "mock",
                "duration_sec": 3.0,
                "skipped_reason": None,
            }

        monkeypatch.setattr(server.asr, "transcribe_audio", _fake_transcribe)

        exec_pool = server._get_executor()
        blocker_futs = [exec_pool.submit(_blocker) for _ in range(3)]
        assert entered.wait(timeout=3.0)

        event_bus.event_bus.reset()
        queued_fut = server._submit_task(
            queued_task["id"],
            server._process_audio_task,
            queued_task["id"],
        )
        try:
            assert queued_task["id"] in server._get_active_running_task_ids()

            # Health & diagnostics must count ONLY the orphan task, NOT the live queued task
            health = client.get("/api/health").json()
            assert health["stuck_tasks_count"] == 1
            diag = client.get("/api/diagnostics").json()
            assert diag["stuck_tasks_count"] == 1

            # Repair must recover ONLY orphan_task and emit task.error SSE for it, leaving queued_task untouched
            rep = client.post("/api/diagnostics/repair", json={"action": "recover_stuck_tasks"}).json()
            rec = rep["results"]["recover_stuck_tasks"]
            assert rec["recovered_ids"] == [orphan_task["id"]]
            assert queued_task["id"] not in rec["recovered_ids"]

            still_queued = storage.get_task(queued_task["id"])
            assert still_queued is not None and still_queued["status"] == "queued"

            orphan_after = storage.get_task(orphan_task["id"])
            assert orphan_after is not None and orphan_after["status"] == "error"

            recent = event_bus.event_bus.recent_events(limit=20)
            error_events = [ev for ev in recent if ev["type"] == "task.error"]
            assert any(ev["data"]["task_id"] == orphan_task["id"] for ev in error_events)
            assert not any(ev["data"]["task_id"] == queued_task["id"] for ev in error_events)

            # 2. Verify _TASK_RUN_LOCKS pruning (>512) NEVER prunes submitted or locked entries
            submitted_lock = server._get_task_run_lock(queued_task["id"])
            locked_id = "locked_active_task_id"
            locked_obj = server._get_task_run_lock(locked_id)
            assert locked_obj.acquire(blocking=False)
            try:
                with server._TASK_RUN_LOCKS_GUARD:
                    for idx in range(530):
                        server._TASK_RUN_LOCKS[f"stale_unlocked_{idx}"] = threading.Lock()
                # Trigger prune by requesting a new lock
                _ = server._get_task_run_lock("trigger_prune_task")
                with server._TASK_RUN_LOCKS_GUARD:
                    assert server._TASK_RUN_LOCKS.get(queued_task["id"]) is submitted_lock
                    assert server._TASK_RUN_LOCKS.get(locked_id) is locked_obj
                    assert "stale_unlocked_0" not in server._TASK_RUN_LOCKS
            finally:
                locked_obj.release()
        finally:
            gate.set()
            for fut in blocker_futs:
                fut.result(timeout=5.0)
            queued_fut.result(timeout=5.0)

        # After worker finishes, task is done and removed from _SUBMITTED_TASK_IDS
        done_task = storage.get_task(queued_task["id"])
        assert done_task is not None and done_task["status"] == "done"
        assert queued_task["id"] not in server._SUBMITTED_TASK_IDS


def test_concurrent_write_text_atomic_has_zero_collisions(tmp_path: Path) -> None:
    """Concurrent writes to the exact same target via _write_text_atomic never collide or leave .tmp files."""
    target = tmp_path / "Daily" / "2026-12-17.md"
    errors: list[BaseException] = []
    valid_payloads: set[str] = set()

    def _writer(worker_id: int) -> None:
        try:
            for step in range(25):
                payload = f"# Daily Note\nworker={worker_id} step={step}\n" + ("x" * 2048)
                valid_payloads.add(payload)
                exporter._write_text_atomic(target, payload)
        except BaseException as exc:  # pragma: no cover - captured for assertion
            errors.append(exc)

    with ThreadPoolExecutor(max_workers=12) as pool:
        futs = [pool.submit(_writer, i) for i in range(12)]
        for f in futs:
            f.result(timeout=15.0)

    assert errors == []
    assert target.is_file()
    final_content = target.read_text(encoding="utf-8")
    assert final_content in valid_payloads
    leftover_tmp = list(target.parent.glob("*.tmp")) + list(target.parent.glob(".*.tmp"))
    assert leftover_tmp == []


def test_write_text_atomic_cleans_up_tmp_on_replace_failure(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    target = tmp_path / "fail.md"

    def _boom(_src: Any, _dst: Any) -> None:
        raise OSError("simulated replace failure")

    monkeypatch.setattr(os, "replace", _boom)
    with pytest.raises(OSError, match="simulated replace failure"):
        exporter._write_text_atomic(target, "content")
    assert not target.exists()
    assert list(tmp_path.glob(".*.tmp")) == []


def test_duplicate_process_audio_and_clip_on_done_or_deleted_is_safe_noop(
    arch_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Re-running _process_audio_task/_process_clip_task on done or deleted tasks is a safe no-op."""
    audio_dir = arch_env["data"] / "audio"
    audio_dir.mkdir(parents=True, exist_ok=True)
    audio_file = audio_dir / "done_sample.m4a"
    audio_file.write_bytes(b"\x00" * 64)

    audio_task, _ = storage.create_audio_task(
        chunk_id="arch-done-audio-1",
        recorded_at="2026-12-17T11:00:00+08:00",
        audio_path=str(audio_file),
        duration_sec=5.0,
        saved_silence_sec=0.0,
        is_highlight=False,
        highlight_note="",
        device_name="ios",
    )
    storage.update_task(audio_task["id"], status="done", transcript="既有转写结果")

    clip_task = storage.create_clip_task(
        url="https://example.com/done-clip",
        source_app="web",
        note="",
        clipped_at="2026-12-17T11:05:00+08:00",
    )
    storage.update_task(clip_task["id"], status="done", transcript="既有剪藏正文")

    calls = {"asr": 0, "clip": 0, "export": 0}

    def _counting_asr(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
        calls["asr"] += 1
        return {"text": "re-ran", "engine": "mock", "model": "mock", "duration_sec": 5.0}

    def _counting_clip(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
        calls["clip"] += 1
        return {
            "title": "re-ran",
            "author": "",
            "platform": "web",
            "source_url": "https://example.com/done-clip",
            "transcript": "re-ran",
            "duration_sec": 0.0,
            "track": "web",
            "note": "",
        }

    def _counting_export(*_args: Any, **_kwargs: Any) -> None:
        calls["export"] += 1

    monkeypatch.setattr(server.asr, "transcribe_audio", _counting_asr)
    monkeypatch.setattr(server.video_clip, "clip_url", _counting_clip)
    monkeypatch.setattr(server, "_refresh_daily_obsidian", _counting_export)

    # Default (allow_rerun=False): done tasks return immediately with 0 ASR/clip/export calls
    res_audio = server._process_audio_task(audio_task["id"])
    assert res_audio is not None
    assert res_audio["status"] == "done"
    assert res_audio["transcript"] == "既有转写结果"

    res_clip = server._process_clip_task(clip_task["id"])
    assert res_clip is not None
    assert res_clip["status"] == "done"
    assert res_clip["transcript"] == "既有剪藏正文"

    assert calls == {"asr": 0, "clip": 0, "export": 0}

    # Deleted tasks return None cleanly without raising or emitting task.error
    event_bus.event_bus.reset()
    assert server._process_audio_task("audio_nonexistent_deleted") is None
    assert server._process_clip_task("clip_nonexistent_deleted") is None
    assert event_bus.event_bus.recent_events(limit=10) == []

    # Explicit allow_rerun=True (used by /retranscribe & /retry) still re-runs as expected
    rerun_audio = server._process_audio_task(audio_task["id"], allow_rerun=True)
    assert rerun_audio is not None and rerun_audio["transcript"] == "re-ran"
    assert calls["asr"] == 1


def test_event_bus_publish_after_shutdown_and_overflow_drop_counter() -> None:
    """publish() after shutdown() returns None without evicting None sentinel; overflow increments dropped_count."""
    bus = event_bus.EventBus(queue_maxsize=16)

    async def _run() -> None:
        # 1. Queue overflow tracking while open
        sub_started = asyncio.Event()
        release_consumer = asyncio.Event()
        received: list[str] = []

        async def _slow_consumer() -> None:
            async for chunk in bus.subscribe(heartbeat_sec=5.0, include_connected=True):
                received.append(chunk)
                if not sub_started.is_set():
                    sub_started.set()
                    await release_consumer.wait()

        consumer_task = asyncio.create_task(_slow_consumer())
        await asyncio.wait_for(sub_started.wait(), timeout=1.0)
        assert bus.subscriber_count() == 1

        # Push 25 events into a maxsize=16 queue before consumer drains -> at least 9 overflows
        for i in range(25):
            ev = bus.publish("task.stage", {"seq_idx": i})
            assert ev is not None
        await asyncio.sleep(0.05)
        assert bus.dropped_count >= 9

        # 2. Shutdown enqueues None sentinel; subsequent publish() must return None and NOT evict sentinel
        history_len_before = len(bus.recent_events(limit=200))
        bus.shutdown()
        for i in range(30):
            assert bus.publish("task.stage", {"after_shutdown": i}) is None
        assert len(bus.recent_events(limit=200)) == history_len_before

        # Release consumer: it must drain remaining events and exit cleanly on the preserved None sentinel
        release_consumer.set()
        await asyncio.wait_for(consumer_task, timeout=1.0)
        assert bus.subscriber_count() == 0

    asyncio.run(_run())


def test_storage_connect_closes_commits_rolls_back_and_vacuums(arch_env: dict[str, Path]) -> None:
    """storage._connect() enforces PRAGMAs, commits/rolls back transactions, closes connections, and supports vacuum_db."""
    storage.init_db()
    db_path = storage.get_db_path()

    # 1. Verify PRAGMAs and guaranteed connection closure on normal exit
    with storage._connect(db_path) as conn:
        busy = conn.execute("PRAGMA busy_timeout;").fetchone()[0]
        jmode = str(conn.execute("PRAGMA journal_mode;").fetchone()[0]).lower()
        fk = conn.execute("PRAGMA foreign_keys;").fetchone()[0]
        assert int(busy) == 10000
        assert jmode == "wal"
        assert int(fk) == 1
        conn.execute(
            "INSERT INTO daily_todo_states (date_str, todo_key, completed, updated_at) VALUES (?, ?, ?, ?)",
            ("2026-12-17", "committed_key", 1, storage.now_iso()),
        )

    with pytest.raises(sqlite3.ProgrammingError, match="closed"):
        conn.execute("SELECT 1")

    assert storage.get_todo_states("2026-12-17").get("committed_key") is True

    # 2. Verify rollback + guaranteed closure on exception
    leaked_conn: sqlite3.Connection | None = None
    with pytest.raises(RuntimeError, match="boom"):
        with storage._connect(db_path) as conn2:
            leaked_conn = conn2
            conn2.execute(
                "INSERT INTO daily_todo_states (date_str, todo_key, completed, updated_at) VALUES (?, ?, ?, ?)",
                ("2026-12-17", "rolled_back_key", 1, storage.now_iso()),
            )
            raise RuntimeError("boom")

    assert leaked_conn is not None
    with pytest.raises(sqlite3.ProgrammingError, match="closed"):
        leaked_conn.execute("SELECT 1")
    assert "rolled_back_key" not in storage.get_todo_states("2026-12-17")

    # 3. Verify vacuum_db works outside transaction with isolation_level=None
    storage.vacuum_db(db_path)
    assert storage.get_todo_states("2026-12-17").get("committed_key") is True


def test_delete_segment_emits_task_deleted_and_suppresses_ghost_errors(
    arch_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """DELETE /api/segments/{id} publishes task.deleted and in-flight worker errors on deleted rows stay silent."""
    with TestClient(server.app) as client:
        _configure_env(client, arch_env)

        audio_dir = arch_env["data"] / "audio"
        audio_dir.mkdir(parents=True, exist_ok=True)
        wav1 = audio_dir / "del_sse.m4a"
        wav1.write_bytes(b"\x01" * 128)
        t1, _ = storage.create_audio_task(
            chunk_id="arch-del-sse-1",
            recorded_at="2026-12-17T12:00:00+08:00",
            audio_path=str(wav1),
            duration_sec=4.0,
            saved_silence_sec=0.0,
            is_highlight=False,
            highlight_note="",
            device_name="ios",
        )
        storage.update_task(t1["id"], status="done", transcript="待删除语音")

        event_bus.event_bus.reset()
        del_r = client.delete(f"/api/segments/{t1['id']}")
        assert del_r.status_code == 200, del_r.text
        assert del_r.json() == {"ok": True, "deleted_id": t1["id"]}
        assert not wav1.exists()

        recent = event_bus.event_bus.recent_events(limit=20)
        deleted_events = [ev for ev in recent if ev["type"] == "task.deleted"]
        assert len(deleted_events) == 1
        assert deleted_events[0]["data"]["task_id"] == t1["id"]
        assert deleted_events[0]["data"]["date"] == t1["date_str"]

        # Simulate task deleted while ASR is in flight and ASR raises FileNotFoundError -> zero ghost task.error
        wav2 = audio_dir / "del_race.m4a"
        wav2.write_bytes(b"\x02" * 128)
        t2, _ = storage.create_audio_task(
            chunk_id="arch-del-race-2",
            recorded_at="2026-12-17T12:05:00+08:00",
            audio_path=str(wav2),
            duration_sec=4.0,
            saved_silence_sec=0.0,
            is_highlight=False,
            highlight_note="",
            device_name="ios",
        )

        def _delete_then_raise(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            storage.delete_task(t2["id"])
            raise FileNotFoundError("audio deleted mid-flight")

        monkeypatch.setattr(server.asr, "transcribe_audio", _delete_then_raise)
        event_bus.event_bus.reset()
        res = server._process_audio_task(t2["id"])
        assert res is None
        recent_after_race = event_bus.event_bus.recent_events(limit=20)
        assert not any(ev["type"] == "task.error" for ev in recent_after_race)

        # Same ghost-error suppression for clip tasks deleted mid-flight before clip_url raises
        c1 = storage.create_clip_task(
            url="https://example.com/del-race-clip",
            source_app="web",
            note="",
            clipped_at="2026-12-17T12:06:00+08:00",
        )

        def _delete_clip_then_raise(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            storage.delete_task(c1["id"])
            raise RuntimeError("clip extraction aborted after delete")

        monkeypatch.setattr(server.video_clip, "clip_url", _delete_clip_then_raise)
        event_bus.event_bus.reset()
        assert server._process_clip_task(c1["id"]) is None
        assert not any(ev["type"] == "task.error" for ev in event_bus.event_bus.recent_events(limit=20))


def test_daily_export_lock_serializes_concurrent_refresh(
    arch_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """_get_daily_export_lock serializes concurrent _refresh_daily_obsidian calls for the same date."""
    with TestClient(server.app) as client:
        _configure_env(client, arch_env)

        date_str = "2026-12-17"
        assert server._get_daily_export_lock(date_str) is server._get_daily_export_lock(date_str)

        active = 0
        max_overlap = 0
        probe_lock = threading.Lock()
        orig_export = exporter.export_daily_obsidian

        def _instrumented_export(*args: Any, **kwargs: Any) -> tuple[str, list[str]]:
            nonlocal active, max_overlap
            with probe_lock:
                active += 1
                max_overlap = max(max_overlap, active)
            try:
                time.sleep(0.03)
                return orig_export(*args, **kwargs)
            finally:
                with probe_lock:
                    active -= 1

        monkeypatch.setattr(exporter, "export_daily_obsidian", _instrumented_export)

        with ThreadPoolExecutor(max_workers=6) as pool:
            futs = [pool.submit(server._refresh_daily_obsidian, date_str) for _ in range(6)]
            for f in futs:
                f.result(timeout=10.0)

        assert max_overlap == 1


def test_clean_temp_files_lifespan_order_and_uvicorn_graceful_timeout(
    arch_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify stale .*.tmp cleanup (>120s), resilient lifespan teardown order, and uvicorn graceful timeout."""
    with TestClient(server.app) as client:
        _configure_env(client, arch_env)

        # 1. Stale .*.tmp files (>120s) in Obsidian Daily/Clips & audio/ are removed; fresh ones (<120s) stay
        daily_dir = arch_env["obsidian"] / "Daily"
        clips_dir = arch_env["obsidian"] / "Clips"
        audio_dir = arch_env["data"] / "audio"
        daily_dir.mkdir(parents=True, exist_ok=True)
        clips_dir.mkdir(parents=True, exist_ok=True)
        audio_dir.mkdir(parents=True, exist_ok=True)

        stale_daily = daily_dir / ".2026-12-17.md.1234.abcd1234.tmp"
        fresh_daily = daily_dir / ".2026-12-17.md.1234.fresh999.tmp"
        real_daily = daily_dir / "2026-12-17.md"
        stale_clip = clips_dir / ".clip.md.1234.abcd1234.tmp"
        stale_audio = audio_dir / ".chunk.m4a.1234.abcd1234.tmp"

        for p in (stale_daily, fresh_daily, real_daily, stale_clip, stale_audio):
            p.write_text("data", encoding="utf-8")

        old_ts = time.time() - 300
        for p in (stale_daily, stale_clip, stale_audio):
            os.utime(p, (old_ts, old_ts))

        cleaned = diagnostics.clean_temp_files()
        assert cleaned["removed_files"] >= 3
        assert not stale_daily.exists()
        assert not stale_clip.exists()
        assert not stale_audio.exists()
        assert fresh_daily.exists()
        assert real_daily.exists()

    # 2. Verify lifespan teardown executes _shutdown_executor BEFORE event_bus.shutdown even if earlier step fails
    call_order: list[str] = []

    def _failing_bonjour() -> None:
        call_order.append("stop_bonjour")
        raise RuntimeError("bonjour failure")

    orig_stop_watch = server._stop_watch_folder_service
    orig_stop_auto = server._stop_auto_summarize_timers
    orig_shutdown_exec = server._shutdown_executor
    orig_bus_shutdown = event_bus.event_bus.shutdown

    monkeypatch.setattr(server, "stop_bonjour", _failing_bonjour)
    monkeypatch.setattr(
        server,
        "_stop_watch_folder_service",
        lambda: (call_order.append("stop_watch"), orig_stop_watch()),
    )
    monkeypatch.setattr(
        server,
        "_stop_auto_summarize_timers",
        lambda: (call_order.append("stop_auto"), orig_stop_auto()),
    )
    monkeypatch.setattr(
        server,
        "_shutdown_executor",
        lambda: (call_order.append("shutdown_executor"), orig_shutdown_exec()),
    )
    monkeypatch.setattr(
        event_bus.event_bus,
        "shutdown",
        lambda: (call_order.append("event_bus_shutdown"), orig_bus_shutdown()),
    )

    with TestClient(server.app):
        pass

    assert call_order == [
        "stop_bonjour",
        "stop_watch",
        "stop_auto",
        "shutdown_executor",
        "event_bus_shutdown",
    ]

    # 3. Verify backend.__main__.main passes timeout_graceful_shutdown=3 to uvicorn.run
    captured_kwargs: dict[str, Any] = {}

    def _fake_uvicorn_run(*_args: Any, **kwargs: Any) -> None:
        captured_kwargs.update(kwargs)

    monkeypatch.setattr(backend_main.uvicorn, "run", _fake_uvicorn_run)
    monkeypatch.setattr(backend_main, "select_available_port", lambda _h, p, **_kw: p)
    backend_main.main()
    assert captured_kwargs.get("timeout_graceful_shutdown") == 3


def test_async_clip_ssrf_blocked_highlight_404_on_delete_and_orphan_clip_cleanup(
    arch_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Verify echobean://clip SSRF targets are rejected async, highlight returns 404 on race delete, and orphan clips clean up."""
    with TestClient(server.app) as client:
        _configure_env(client, arch_env)

        # 1. Async POST /api/clip (exact payload sent by macOS echobean://clip?url=http://127.0.0.1:8765/api/config)
        resp = client.post(
            "/api/clip",
            json={"url": "http://127.0.0.1:8765/api/config", "source_app": "web", "note": "", "sync": False},
        )
        assert resp.status_code == 200, resp.text
        task_id = resp.json()["task_id"]

        # Wait briefly for executor worker to reject via SSRF guard
        deadline = time.time() + 5.0
        final_task = None
        while time.time() < deadline:
            cur = storage.get_task(task_id)
            if cur and cur["status"] in ("error", "done"):
                final_task = cur
                break
            time.sleep(0.05)

        assert final_task is not None
        assert final_task["status"] == "error"
        assert "安全限制" in (final_task.get("error") or "")

        # 2. Highlight endpoint returns clean 404 (never 500 AssertionError) if row vanishes before update_task
        t_hl = storage.create_highlight_task(timestamp="2026-12-17T13:00:00+08:00", note="race")
        orig_update = storage.update_task

        def _vanished_update(tid: str, **kwargs: Any) -> dict[str, Any] | None:
            if tid == t_hl["id"]:
                storage.delete_task(tid)
                return None
            return orig_update(tid, **kwargs)

        monkeypatch.setattr(storage, "update_task", _vanished_update)
        r_hl = client.post(f"/api/segments/{t_hl['id']}/highlight", json={"highlighted": True})
        assert r_hl.status_code == 404
        monkeypatch.setattr(storage, "update_task", orig_update)

        # 3. _process_clip_task cleans up newly written clip note if deleted during export_clip_note
        c_orphan = storage.create_clip_task(
            url="https://example.com/orphan-export-race",
            source_app="web",
            note="",
            clipped_at="2026-12-17T13:05:00+08:00",
        )
        orig_export_clip = exporter.export_clip_note
        exported_paths_seen: list[Path] = []

        def _fake_clip_url(*_args: Any, **_kwargs: Any) -> dict[str, Any]:
            return {
                "title": "Orphan Race Clip",
                "author": "QA",
                "platform": "web",
                "source_url": "https://example.com/orphan-export-race",
                "transcript": "hello world",
                "duration_sec": 0.0,
                "track": "web",
                "note": "",
            }

        def _export_then_delete(task: dict[str, Any], *, cfg: Any = None) -> list[str]:
            paths = orig_export_clip(task, cfg=cfg)
            exported_paths_seen.extend(Path(p) for p in paths)
            storage.delete_task(task["id"])
            return paths

        monkeypatch.setattr(server.video_clip, "clip_url", _fake_clip_url)
        monkeypatch.setattr(exporter, "export_clip_note", _export_then_delete)
        event_bus.event_bus.reset()
        assert server._process_clip_task(c_orphan["id"]) is None
        assert exported_paths_seen, "expected clip export path to be created before delete"
        for p in exported_paths_seen:
            assert not p.exists(), f"orphan clip file survived delete race: {p}"
        assert not any(ev["type"] == "task.done" for ev in event_bus.event_bus.recent_events(limit=20))
