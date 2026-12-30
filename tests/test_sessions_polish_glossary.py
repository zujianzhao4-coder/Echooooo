"""Tests for session rollup, LLM polishing, personal glossary learning, and grouped search."""

from __future__ import annotations

import sys
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from backend import (  # noqa: E402
    config,
    event_bus,
    memory_ai,
    server,
    session_service,
    storage,
    transcriber,
)


@pytest.fixture()
def env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> TestClient:
    data_dir = tmp_path / "data"
    data_dir.mkdir(parents=True)
    monkeypatch.setenv("ECHOBEAN_DATA_DIR", str(data_dir))
    monkeypatch.delenv("ECHOBEAN_CONFIG", raising=False)
    monkeypatch.setenv("ECHOBEAN_DISABLE_BONJOUR", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_DSH", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_RCLONE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_LOCAL_LLM_PROBE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_AUTO_SUMMARIZE", "1")
    storage.reset_init_cache()
    event_bus.event_bus.reset()
    client = TestClient(server.app)
    client.post(
        "/api/config",
        json={
            "obsidian_vault_dir": str(tmp_path / "Obsidian"),
            "notebooklm_dir": str(tmp_path / "NLM"),
            "llm_provider": "offline",
        },
    )
    return client


# Day-scoped cases below use local wall time: the backend archives by the Mac's local date.
def _make_audio_task(
    chunk_id: str,
    transcript: str,
    recorded_at: str,
    *,
    session_id: str = "",
    seq: int | None = None,
    device_type: str = "iphone",
    duration_sec: float = 90.0,
) -> dict[str, Any]:
    t, _ = storage.create_audio_task(
        chunk_id=chunk_id,
        recorded_at=recorded_at,
        audio_path=None,
        duration_sec=duration_sec,
        saved_silence_sec=0.0,
        is_highlight=False,
        highlight_note="",
        device_name="iPhone",
        metadata_extra={
            "session_id": session_id or None,
            "seq": seq,
            "device_type": device_type,
        },
    )
    return storage.update_task(t["id"], status="done", transcript=transcript) or t


def test_session_grouping_and_virtual_clustering(env: TestClient) -> None:
    _make_audio_task("c1", "第一段关于 giub 开源", "2026-12-18T14:14:00", session_id="sess_a", seq=1)
    _make_audio_task("c2", "第二段关于触觉数据", "2026-12-18T14:15:30", session_id="sess_a", seq=2)
    # Sessionless within 15 min -> merged into one virtual session
    _make_audio_task("c3", "老数据片段一", "2026-12-18T16:00:00", session_id="", duration_sec=60)
    _make_audio_task("c4", "老数据片段二", "2026-12-18T16:05:00", session_id="", duration_sec=60)
    # Standalone far away -> single
    _make_audio_task("c5", "晚上随手记", "2026-12-18T20:00:00", session_id="", duration_sec=20)

    tasks = storage.list_tasks(date_str="2026-12-18", limit=100)
    groups = session_service.group_tasks_into_sessions(tasks, gap_minutes=15)
    assert len(groups) == 3
    by_sid = {g["session_id"]: g for g in groups}
    assert "sess_a" in by_sid
    assert [t["chunk_id"] for t in by_sid["sess_a"]["tasks"]] == ["c1", "c2"]

    # seq is exposed in API dict
    r = env.get("/api/daily", params={"date": "2026-12-18"})
    assert r.status_code == 200
    body = r.json()
    assert "sessions" in body
    by_id = {x["transcript"]: x for x in body["tasks"]}
    assert by_id["第一段关于 giub 开源"]["seq"] == 1


def test_glossary_crud_asr_prompt_and_offline_polish(env: TestClient) -> None:
    r = env.post(
        "/api/glossary",
        json={"canonical": "GitHub", "aliases": ["giub", "gethub"], "category": "技术", "approved": True},
    )
    assert r.status_code == 200
    term = r.json()["term"]
    assert term["canonical"] == "GitHub"
    assert "giub" in term["aliases"]

    # ASR prompt includes approved glossary
    prompt = transcriber._build_asr_prompt(config.load_config(), storage.get_glossary_prompt_terms())
    assert "GitHub" in prompt

    t1 = _make_audio_task(
        "c_pol",
        "资源全都在 giub 上面，这个这个这个对",
        "2026-12-18T14:14:00",
        session_id="sess_pol",
        seq=1,
    )
    # Offline polish applies glossary & strips repeated filler without modifying raw transcript
    pr = env.post(f"/api/segments/{t1['id']}/polish", json={})
    assert pr.status_code == 200
    pdata = pr.json()
    assert pdata["used_llm"] is False
    assert "GitHub" in pdata["task"]["polished_transcript"]
    assert "giub" in pdata["task"]["transcript"]  # raw preserved!

    # Delete glossary term
    dr = env.delete(f"/api/glossary/{term['id']}")
    assert dr.status_code == 200


def test_llm_polish_learns_pending_terms_and_session_summarize(
    env: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    def fake_llm(messages, cfg, **kwargs):
        sys_msg = messages[0]["content"]
        if "精修" in sys_msg:
            return (
                '{"polished": "资源都在 GitHub 上，支持宇树机械臂。", '
                '"learned_terms": [{"canonical": "宇树", "alias": "语数", "category": "品牌", "reason": "同音误写"}]}',
                "mock-llm",
            )
        return (
            '{"title": "机械臂开源评审", "summary": "对齐 GitHub 与宇树适配。", '
            '"topics": ["开源", "URDF"], '
            '"chapters": [{"title": "开源资料", "start_index": 0, "end_index": 1, "bullets": ["统一放到 GitHub"]}], '
            '"todos": [{"text": "整理 URDF", "done": false}], '
            '"learned_terms": [{"canonical": "URDF", "alias": "you rdf", "category": "技术", "reason": "听写"}]}',
            "mock-llm",
        )

    monkeypatch.setattr(memory_ai, "_call_chat_llm", fake_llm)

    t1 = _make_audio_task("ls1", "资源都在 giub 上支持语数", "2026-12-18T14:14:00", session_id="sess_llm", seq=1)
    t2 = _make_audio_task("ls2", "包含 you rdf 文件", "2026-12-18T14:15:30", session_id="sess_llm", seq=2)

    pr = env.post(f"/api/sessions/sess_llm/polish", json={"force": True})
    assert pr.status_code == 200
    assert pr.json()["used_llm"] is True
    assert pr.json()["polished_count"] == 2

    # Pending term saved for user approval
    gl = env.get("/api/glossary").json()
    assert gl["pending_count"] >= 1
    pending = [x for x in gl["terms"] if x["canonical"] == "宇树"][0]
    assert pending["approved"] is False

    # Approve term
    ar = env.patch(f"/api/glossary/{pending['id']}", json={"approved": True})
    assert ar.status_code == 200
    assert ar.json()["term"]["approved"] is True

    # Summarize session
    sr = env.post("/api/sessions/sess_llm/summarize", json={"force": True})
    assert sr.status_code == 200
    srec = sr.json()["session"]
    assert srec["title"] == "机械臂开源评审"
    assert srec["used_llm"] is True
    assert len(srec["chapters"]) == 1
    assert srec["chapters"][0]["start_task_id"] == t1["id"]
    assert srec["chapters"][0]["end_task_id"] == t2["id"]


def test_grouped_search_boundary_and_glossary_alias(env: TestClient) -> None:
    env.post("/api/glossary", json={"canonical": "GitHub", "aliases": ["giub"], "approved": True})
    _make_audio_task("sb1", "我们把资料放 giub 上，然后讨论真机", "2026-12-18T14:14:00", session_id="sess_s", seq=1)
    _make_audio_task("sb2", "校准的参数怎么对齐", "2026-12-18T14:15:30", session_id="sess_s", seq=2)

    # Search canonical -> matches alias in raw transcript
    r1 = env.get("/api/search", params={"q": "GitHub", "scope": "day", "date": "2026-12-18"})
    assert r1.status_code == 200
    d1 = r1.json()
    assert d1["total_hits"] == 1
    assert d1["groups"][0]["session_id"] == "sess_s"
    assert d1["groups"][0]["matches"][0]["via_alias"] == "GitHub → giub"

    # Cross-chunk boundary search: "真机 | 校准"
    r2 = env.get("/api/search", params={"q": "真机校准", "scope": "day", "date": "2026-12-18"})
    assert r2.status_code == 200
    d2 = r2.json()
    assert d2["total_hits"] == 1
    assert d2["groups"][0]["matches"][0]["is_boundary"] is True


def test_split_and_merge_sessions(env: TestClient) -> None:
    _make_audio_task("sm1", "片1", "2026-12-18T14:14:00", session_id="sess_m", seq=1)
    t2 = _make_audio_task("sm2", "片2", "2026-12-18T14:15:30", session_id="sess_m", seq=2)
    _make_audio_task("sm3", "片3", "2026-12-18T14:17:00", session_id="sess_m", seq=3)

    sp = env.post("/api/sessions/sess_m/split", json={"split_task_id": t2["id"]})
    assert sp.status_code == 200
    sd = sp.json()
    assert sd["first_count"] == 1
    assert sd["second_count"] == 2
    second_sid = sd["second_session_id"]

    mg = env.post("/api/sessions/merge", json={"session_ids": ["sess_m", second_sid], "title": "合并后会议"})
    assert mg.status_code == 200
    assert mg.json()["merged_count"] == 3
    assert storage.get_session("sess_m")["title"] == "合并后会议"


def test_virtual_session_rename_persists_date_and_resolves_historical(env: TestClient) -> None:
    # Historical sessionless recordings (>90 days ago) must resolve by date encoded in auto_YYYY-MM-DD_*
    _make_audio_task("old1", "历史片段一", "2025-01-15T10:00:00", session_id="", duration_sec=45)
    _make_audio_task("old2", "历史片段二", "2025-01-15T10:03:00", session_id="", duration_sec=45)

    tasks_old = storage.list_tasks(date_str="2025-01-15", limit=50)
    groups = session_service.group_tasks_into_sessions(tasks_old, gap_minutes=15)
    assert len(groups) == 1
    vid = groups[0]["session_id"]
    assert vid.startswith("auto_2025-01-15_")

    # Resolving without date_hint must still find the historical virtual session
    resolved = session_service.resolve_session_tasks(vid)
    assert len(resolved) == 2

    # PATCH /api/sessions/{vid} without date_str must infer 2025-01-15 so GET /api/daily returns it
    patch_resp = env.patch(f"/api/sessions/{vid}", json={"title": "历史复盘会议"})
    assert patch_resp.status_code == 200
    assert patch_resp.json()["session"]["date_str"] == "2025-01-15"

    daily_resp = env.get("/api/daily", params={"date": "2025-01-15"})
    assert daily_resp.status_code == 200
    sessions_by_id = {s["session_id"]: s for s in daily_resp.json()["sessions"]}
    assert vid in sessions_by_id
    assert sessions_by_id[vid]["title"] == "历史复盘会议"

