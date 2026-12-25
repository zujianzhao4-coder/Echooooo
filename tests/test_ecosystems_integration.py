"""Integration tests for Apple Voice Memos (.qta/tsrp), Plaud OAuth/Partner/MCP, and Feishu ecosystems."""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import shutil
import socket
import sqlite3
import struct
import sys
from pathlib import Path
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from adapters.watch_folder.watcher import WatchFolderService  # noqa: E402
from backend import config, feishu_integration, plaud_integration, server, storage, video_clip, video_clipper, voice_memos  # noqa: E402


def _mp4_box(box_type: bytes, payload: bytes) -> bytes:
    return struct.pack(">I4s", 8 + len(payload), box_type) + payload


def _build_qta_with_tsrp(path: Path, tsrp_obj: dict[str, Any], *, large_mdat_bytes: int = 0) -> None:
    ftyp = _mp4_box(b"ftyp", b"qt  \x00\x00\x00\x00qt  ")
    mdat = _mp4_box(b"mdat", (b"\x00" * large_mdat_bytes) if large_mdat_bytes > 0 else b"fakeaacpayload")
    tsrp_bytes = b"\x00\x00\x00\x00" + json.dumps(tsrp_obj, ensure_ascii=False).encode("utf-8")
    tsrp = _mp4_box(b"tsrp", tsrp_bytes)
    udta = _mp4_box(b"udta", tsrp)
    moov = _mp4_box(b"moov", udta)
    path.write_bytes(ftyp + mdat + moov)


def _create_cloud_recordings_db(db_path: Path, rows: list[dict[str, Any]]) -> None:
    conn = sqlite3.connect(str(db_path))
    try:
        conn.execute(
            "CREATE TABLE ZFOLDER (Z_PK INTEGER PRIMARY KEY, ZUUID TEXT, ZENCRYPTEDNAME TEXT)"
        )
        conn.execute(
            """
            CREATE TABLE ZCLOUDRECORDING (
                Z_PK INTEGER PRIMARY KEY,
                ZPATH TEXT,
                ZCUSTOMLABEL TEXT,
                ZENCRYPTEDTITLE TEXT,
                ZDATE REAL,
                ZDURATION REAL,
                ZUNIQUEID TEXT,
                ZFOLDER INTEGER
            )
            """
        )
        conn.execute("INSERT INTO ZFOLDER (Z_PK, ZUUID, ZENCRYPTEDNAME) VALUES (1, 'f1', '产品会议')")
        for idx, item in enumerate(rows, start=1):
            conn.execute(
                """
                INSERT INTO ZCLOUDRECORDING
                    (Z_PK, ZPATH, ZCUSTOMLABEL, ZENCRYPTEDTITLE, ZDATE, ZDURATION, ZUNIQUEID, ZFOLDER)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    idx,
                    item["path"],
                    item.get("label", ""),
                    item.get("title", ""),
                    float(item["zdate"]),
                    float(item.get("duration", 12.5)),
                    item["uid"],
                    item.get("folder", 1),
                ),
            )
        conn.commit()
    finally:
        conn.close()


@pytest.fixture()
def iso_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, Path]:
    data_dir = tmp_path / "data"
    obsidian_dir = tmp_path / "Obsidian" / "EchoBean"
    notebooklm_dir = tmp_path / "NotebookLM"
    sync_dir = tmp_path / "CloudSync"
    for d in (data_dir, obsidian_dir, notebooklm_dir, sync_dir):
        d.mkdir(parents=True)

    monkeypatch.setenv("ECHOBEAN_DATA_DIR", str(data_dir))
    monkeypatch.delenv("ECHOBEAN_CONFIG", raising=False)
    monkeypatch.setenv("ECHOBEAN_PORT", "18766")
    monkeypatch.setenv("ECHOBEAN_DISABLE_BONJOUR", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_DSH", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_RCLONE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_LARK_CLI", "1")
    monkeypatch.setenv("ECHOBEAN_CLOUD_STORAGE_DIR", str(tmp_path / "EmptyCloudStorage"))

    return {
        "tmp": tmp_path,
        "data": data_dir,
        "obsidian": obsidian_dir,
        "notebooklm": notebooklm_dir,
        "sync": sync_dir,
    }


def _configure_base(client: TestClient, env_dirs: dict[str, Path]) -> None:
    r = client.post(
        "/api/config",
        json={
            "obsidian_vault_dir": str(env_dirs["obsidian"]),
            "notebooklm_dir": str(env_dirs["notebooklm"]),
            "sync_dirs": [str(env_dirs["sync"])],
            "llm_provider": "offline",
            "auto_summarize_enabled": False,
        },
    )
    assert r.status_code == 200, r.text


# ---------------------------------------------------------------------------
# 1. Apple Voice Memos (.qta + large mdat seek + tsrp + SQLite + API routes)
# ---------------------------------------------------------------------------


def test_voice_memos_tsrp_qta_and_incremental_sync(
    iso_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    vm_dir = iso_env["tmp"] / "VoiceMemos"
    vm_dir.mkdir(parents=True)

    # Older memo (filtered out when since_epoch is newer)
    old_qta = vm_dir / "old_memo.qta"
    _build_qta_with_tsrp(
        old_qta,
        {"attributedString": {"runs": ["旧录音内容。", {}]}},
    )

    # Newer memo with >2.2 MB mdat before moov -> verifies seek-based MP4 box traversal
    new_qta = vm_dir / "watch_idea.qta"
    _build_qta_with_tsrp(
        new_qta,
        {"attributedString": {"runs": ["Watch抬腕记录：", {"timeRange": [0, 1]}, "周末把声学工作台收尾。", {}]}},
        large_mdat_bytes=2_300_000,
    )
    # Waveform sidecar must never be listed or imported
    (vm_dir / "watch_idea-track0.waveform").write_bytes(b"\x01\x02\x03waveform")

    old_unix = 1_760_000_000.0
    new_unix = 1_765_000_000.0
    _create_cloud_recordings_db(
        vm_dir / "CloudRecordings.db",
        [
            {
                "path": "old_memo.qta",
                "title": "上周旧备忘录",
                "zdate": old_unix - 978_307_200.0,
                "duration": 8.0,
                "uid": "vm-old-1",
            },
            {
                "path": "watch_idea.qta",
                "label": "Apple Watch 灵感",
                "zdate": new_unix - 978_307_200.0,
                "duration": 18.0,
                "uid": "vm-new-2",
            },
        ],
    )

    # Ensure tsrp extraction succeeds directly across >2MB mdat without running ASR
    extracted = voice_memos.extract_apple_tsrp_transcript(new_qta)
    assert extracted == "Watch抬腕记录：周末把声学工作台收尾。"

    asr_called = False

    def fail_if_asr_called(*args: Any, **kwargs: Any) -> dict[str, Any]:
        nonlocal asr_called
        asr_called = True
        return {"text": "fallback", "engine": "mock", "model": "mock"}

    monkeypatch.setattr(server.asr, "transcribe_audio", fail_if_asr_called)

    with TestClient(server.app) as client:
        _configure_base(client, iso_env)
        # Cold-start TCC guard: when voice_memos is disabled and no custom dir is set,
        # default status check must NOT touch the Apple VoiceMemos Group Container.
        scandir_calls: list[Any] = []
        orig_probe = server.voice_memos.probe_voice_memos_access

        def spy_probe(cfg_arg: Any = None) -> dict[str, Any]:
            scandir_calls.append(cfg_arg)
            return orig_probe(cfg_arg)

        monkeypatch.setattr(server.voice_memos, "probe_voice_memos_access", spy_probe)
        cold_st = client.get("/api/integrations/voice-memos/status")
        assert cold_st.status_code == 200
        assert cold_st.json()["probed"] is False
        assert scandir_calls == []
        monkeypatch.setattr(server.voice_memos, "probe_voice_memos_access", orig_probe)

        cfg_r = client.post(
            "/api/config",
            json={
                "voice_memos_dir": str(vm_dir),
                "voice_memos_prefer_apple_transcript": True,
                "voice_memos_since_ts": new_unix - 100.0,
            },
        )
        assert cfg_r.status_code == 200

        st = client.get("/api/integrations/voice-memos/status")
        assert st.status_code == 200
        stb = st.json()
        assert stb["ok"] is True
        assert stb["readable"] is True
        assert stb["db_present"] is True
        assert stb["audio_count"] == 2

        ls = client.get(f"/api/integrations/voice-memos/list?since_epoch={int(new_unix - 100)}")
        assert ls.status_code == 200
        items = ls.json()["items"]
        assert len(items) == 1
        assert items[0]["unique_id"] == "vm-new-2"
        assert items[0]["file_ext"] == "qta"
        assert items[0]["folder_name"] == "产品会议"

        sync_r = client.post(
            "/api/integrations/voice-memos/sync",
            json={"since_epoch": new_unix - 100.0, "sync": True},
        )
        assert sync_r.status_code == 200
        sb = sync_r.json()
        assert sb["ok"] is True
        assert sb["ingested_count"] == 1
        assert asr_called is False

        # Re-syncing is strictly idempotent
        sync_dup = client.post(
            "/api/integrations/voice-memos/sync",
            json={"since_epoch": new_unix - 100.0, "sync": True},
        )
        assert sync_dup.status_code == 200
        assert sync_dup.json()["ingested_count"] == 0
        assert sync_dup.json()["skipped_count"] == 1

        daily = client.get(f"/api/daily?date={items[0]['recorded_at'][:10]}").json()
        matching = [t for t in daily["tasks"] if t["id"] == sb["tasks"][0]["task_id"]]
        assert len(matching) == 1
        assert matching[0]["title"] == "Apple Watch 灵感"
        assert matching[0]["transcript"] == "Watch抬腕记录：周末把声学工作台收尾。"
        assert matching[0]["asr_engine"] == "apple_tsrp"

        # Retained .qta audio remains playable from /api/segments/{id}/audio
        aud = client.get(f"/api/segments/{matching[0]['id']}/audio")
        assert aud.status_code == 200
        assert "audio/quicktime" in aud.headers["content-type"]


def test_watch_folder_accepts_qta_and_skips_waveform(tmp_path: Path) -> None:
    drop_dir = tmp_path / "inbox"
    drop_dir.mkdir()
    qta_file = drop_dir / "watch_recording.qta"
    qta_file.write_bytes(b"fake-qta-bytes")
    (drop_dir / "watch_recording-track0.waveform").write_bytes(b"fake-waveform")

    ingested: list[dict[str, Any]] = []

    def fake_ingest(**kwargs: Any) -> dict[str, Any]:
        ingested.append(kwargs)
        return {"task_id": "t1", "duplicate": False}

    svc = WatchFolderService(
        folders=[str(drop_dir)],
        enabled=False,
        min_file_age_sec=0.0,
        is_seen_callback=lambda sha, cid: False,
        mark_seen_callback=lambda **kw: None,
        ingest_callback=fake_ingest,
    )
    res = svc.scan_now(sync=True, skip_stability_check=True)
    assert res["scanned_files"] == 1
    assert res["ingested_count"] == 1
    assert ingested[0]["filename"] == "watch_recording.qta"


# ---------------------------------------------------------------------------
# 2. Plaud Official 2-Step Partner Auth, MCP JSON-RPC & Share Links
# ---------------------------------------------------------------------------


def test_plaud_partner_two_step_mcp_sync_and_share_link(
    iso_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # A) 2-Step Partner SDK Exchange
    calls: list[dict[str, Any]] = []

    def mock_partner_transport(request: httpx.Request) -> httpx.Response:
        calls.append({"url": str(request.url), "auth": request.headers.get("Authorization", "")})
        if request.url.path.endswith("/oauth/partner/access-token"):
            return httpx.Response(200, json={"access_token": "partner-tok-1", "expires_in": 3600})
        if request.url.path.endswith("/open/partner/users/access-token"):
            return httpx.Response(200, json={"access_token": "user-tok-2", "expires_in": 7200})
        return httpx.Response(404)

    with httpx.Client(transport=httpx.MockTransport(mock_partner_transport)) as hc:
        res = plaud_integration.exchange_partner_user_token(
            client_id="cid_test",
            secret_key="sec_test",
            api_base="https://platform.plaud.ai/developer/api",
            user_id="u_99",
            http_client=hc,
        )
    assert res["ok"] is True
    assert res["access_token"] == "user-tok-2"
    assert len(calls) == 2
    assert calls[0]["auth"].startswith("Basic ")
    assert calls[1]["auth"] == "Bearer partner-tok-1"

    # B) Store local OAuth tokens cleanly and test MCP list -> sync -> dedup -> disconnect
    store_path = plaud_integration.get_plaud_oauth_store_path()
    plaud_integration._write_private_json(
        store_path,
        {
            "issuer": "https://mcp.plaud.ai",
            "client_id": "dyn-client",
            "access_token": "plaud-oauth-access-abc",
            "refresh_token": "plaud-oauth-refresh-xyz",
            "expires_at": 4_000_000_000.0,
            "scopes": "read",
            "user_label": "test-plaud@example.com",
        },
    )

    presigned_headers_seen: list[dict[str, str]] = []

    def mock_mcp_transport(request: httpx.Request) -> httpx.Response:
        if "s3.example.com" in str(request.url):
            presigned_headers_seen.append(dict(request.headers))
            return httpx.Response(200, content=b"ID3plaudmp3", headers={"content-type": "audio/mpeg"})

        body = json.loads(request.content.decode("utf-8"))
        method = body.get("method")
        if method == "initialize":
            return httpx.Response(
                200,
                json={"jsonrpc": "2.0", "id": body["id"], "result": {"protocolVersion": "2025-03-26"}},
                headers={"Mcp-Session-Id": "sess-plaud-1"},
            )
        if method == "notifications/initialized":
            return httpx.Response(202, json={})
        if method == "tools/call":
            tname = body["params"]["name"]
            targs = body["params"].get("arguments") or {}
            if tname == "list_recordings":
                payload = {
                    "recordings": [
                        {
                            "file_id": "pf_001",
                            "filename": "客户拜访纪要",
                            "duration": 64_000,
                            "start_time": 1765001000000,
                            "has_transcript": True,
                        }
                    ]
                }
            elif tname == "get_recording":
                fid = str(targs.get("file_id") or "")
                if fid.startswith("https://web.plaud.ai/s/"):
                    payload = {
                        "metadata": {"filename": "公开分享 Plaud 纪要"},
                        "objects": [{"object_type": "transcript", "content_id": "cnt_share"}],
                    }
                else:
                    payload = {
                        "metadata": {"filename": "客户拜访纪要", "duration": 64_000, "start_time": 1765001000000},
                        "objects": [
                            {
                                "object_type": "file-audio",
                                "mime_type": "audio/mpeg",
                                "download_url": "https://s3.example.com/presigned/audio.mp3",
                            },
                            {"object_type": "transcript", "content_id": "cnt_001"},
                        ],
                    }
            elif tname == "read_content":
                payload = {"content": "Plaud 转写正文：下周交付 V1 原型。", "has_more": False}
            else:
                payload = {}

            sse = f"event: message\ndata: {json.dumps({'jsonrpc': '2.0', 'id': body['id'], 'result': {'content': [{'type': 'text', 'text': json.dumps(payload)}]}})}\n\n"
            return httpx.Response(200, content=sse.encode("utf-8"), headers={"content-type": "text/event-stream"})
        return httpx.Response(404)

    transport = httpx.MockTransport(mock_mcp_transport)
    orig_client_cls = plaud_integration.httpx.Client
    monkeypatch.setattr(
        plaud_integration.httpx,
        "Client",
        lambda *a, **kw: orig_client_cls(transport=transport, **{k: v for k, v in kw.items() if k != "transport"}),
    )
    # Force server worker pool sync via non-ASR prebuilt path
    monkeypatch.setattr(
        server.asr,
        "transcribe_audio",
        lambda *a, **kw: (_ for _ in ()).throw(AssertionError("Local ASR should not run when plaud_prefer_local_asr=False")),
    )
    monkeypatch.setattr(video_clipper, "_expand_short_url", lambda u: u)
    monkeypatch.setattr(video_clipper, "validate_clip_url", lambda u, **kw: u)

    with TestClient(server.app) as client:
        _configure_base(client, iso_env)
        st = client.get("/api/integrations/plaud/oauth/status").json()
        assert st["connected"] is True
        assert st["user_label"] == "test-plaud@example.com"

        recs = client.get("/api/integrations/plaud/recordings").json()
        assert recs["ok"] is True
        assert len(recs["items"]) == 1
        assert recs["items"][0]["file_id"] == "pf_001"
        assert recs["items"][0]["duration_sec"] == pytest.approx(64.0)

        sync_r = client.post("/api/integrations/plaud/sync", json={"limit": 5, "sync": True}).json()
        assert sync_r["ok"] is True
        assert sync_r["ingested_count"] == 1
        assert len(presigned_headers_seen) == 1
        assert "authorization" not in {k.lower() for k in presigned_headers_seen[0]}

        task_data = client.get(f"/api/daily?date={recs['items'][0]['recorded_at'][:10]}").json()
        matched_plaud = [t for t in task_data["tasks"] if t["id"] == sync_r["tasks"][0]["task_id"]]
        assert len(matched_plaud) == 1
        assert matched_plaud[0]["title"] == "客户拜访纪要"
        assert "下周交付 V1 原型" in matched_plaud[0]["transcript"]

        # Share link detection & extraction
        assert video_clip.detect_platform("https://web.plaud.ai/s/abcxyz") == "plaud"
        clipped = video_clip.clip_url("https://web.plaud.ai/s/abcxyz", cfg=config.load_config())
        assert clipped["platform"] == "plaud"
        assert "下周交付 V1 原型" in clipped["transcript"]

        disc = client.post("/api/integrations/plaud/oauth/disconnect").json()
        assert disc["ok"] is True
        assert client.get("/api/integrations/plaud/oauth/status").json()["connected"] is False


# ---------------------------------------------------------------------------
# 3. Feishu / Lark Webhook Cards, OpenAPI Minutes/Docx/Bitable & Masking
# ---------------------------------------------------------------------------


def test_feishu_webhook_signing_minutes_export_and_secret_masking(
    iso_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        feishu_integration.socket,
        "getaddrinfo",
        lambda *_a, **_kw: [(socket.AF_INET, socket.SOCK_STREAM, 0, "", ("93.184.216.34", 443))],
    )
    posted_requests: list[dict[str, Any]] = []

    def mock_feishu_transport(request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content.decode("utf-8")) if request.content else {}
        posted_requests.append(
            {
                "method": request.method,
                "url": str(request.url),
                "auth": request.headers.get("Authorization", ""),
                "body": body,
            }
        )
        u = str(request.url)
        if "/open-apis/bot/v2/hook/" in u:
            return httpx.Response(200, json={"code": 0, "msg": "success"})
        if "hooks.example.com/generic" in u:
            return httpx.Response(200, json={"received": True})
        if u.endswith("/auth/v3/tenant_access_token/internal"):
            return httpx.Response(200, json={"code": 0, "tenant_access_token": "t-feishu-123", "expire": 7200})
        if "/minutes/v1/minutes/obcn123/transcript" in u:
            return httpx.Response(
                200,
                json={
                    "code": 0,
                    "data": {
                        "paragraphs": [
                            {"speaker_name": "张工", "text": "本周完成声学流水线改造。"},
                            {"speaker_name": "李敏", "text": "周五进行全量联调。"},
                        ]
                    },
                },
            )
        if "/minutes/v1/minutes/obcn123" in u:
            return httpx.Response(
                200,
                json={"code": 0, "data": {"minute": {"title": "周三声学架构评审", "duration": 180000}}},
            )
        if request.method == "POST" and u.endswith("/docx/v1/documents"):
            return httpx.Response(200, json={"code": 0, "data": {"document": {"document_id": "doxcn999"}}})
        if "/docx/v1/documents/doxcn999/blocks/doxcn999/children" in u:
            return httpx.Response(200, json={"code": 0, "data": {"children": []}})
        if "/bitable/v1/apps/bascn1/tables/tbl1/records" in u:
            return httpx.Response(200, json={"code": 0, "data": {"record": {"record_id": "rec_888"}}})
        return httpx.Response(404)

    transport = httpx.MockTransport(mock_feishu_transport)
    orig_client_cls = feishu_integration.httpx.Client
    monkeypatch.setattr(
        feishu_integration.httpx,
        "Client",
        lambda *a, **kw: orig_client_cls(transport=transport, **{k: v for k, v in kw.items() if k != "transport"}),
    )

    # SSRF validation blocks non-feishu host when feishu host is required and blocks metadata IP
    with pytest.raises(ValueError):
        feishu_integration.validate_webhook_url("https://evil.example.com/hook", require_feishu_host=True)
    with pytest.raises(ValueError):
        feishu_integration.validate_webhook_url("https://169.254.169.254/latest", require_feishu_host=False)

    # Platform detection
    assert video_clip.detect_platform("https://acme.feishu.cn/minutes/obcn123") == "feishu"
    assert video_clip.detect_platform("https://acme.larksuite.com/docx/doxcn456") == "feishu"
    monkeypatch.setattr(video_clipper, "_expand_short_url", lambda u: u)
    monkeypatch.setattr(video_clipper, "validate_clip_url", lambda u, **kw: u)

    with TestClient(server.app) as client:
        _configure_base(client, iso_env)
        cfg_r = client.post(
            "/api/config",
            json={
                "feishu_enabled": True,
                "feishu_webhook_url": "https://open.feishu.cn/open-apis/bot/v2/hook/test-hook",
                "feishu_webhook_secret": "sec-hmac-xyz",
                "feishu_app_id": "cli_test_123",
                "feishu_app_secret": "app-secret-789",
                "feishu_bitable_app_token": "bascn1",
                "feishu_bitable_table_id": "tbl1",
                "generic_webhook_url": "https://hooks.example.com/generic",
            },
        )
        assert cfg_r.status_code == 200
        public = cfg_r.json()
        assert public["feishu_webhook_secret"] == "***"
        assert public["feishu_app_secret"] == "***"

        # Sending '***' back preserves stored secret
        pres = client.post("/api/config", json={"feishu_webhook_secret": "***", "feishu_app_secret": "***"})
        assert pres.status_code == 200
        loaded = config.load_config()
        assert loaded.feishu_webhook_secret == "sec-hmac-xyz"
        assert loaded.feishu_app_secret == "app-secret-789"

        # Create a note/task & daily summary for today
        storage.create_highlight_task(note="记得发布前跑一次回归测试", timestamp=None)

        # Test Feishu webhook + HMAC-SHA256 verification
        t_res = client.post("/api/integrations/feishu/test", json={}).json()
        assert t_res["ok"] is True
        wh_req = posted_requests[-1]
        ts = int(wh_req["body"]["timestamp"])
        expected_sig = base64.b64encode(
            hmac.new(f"{ts}\nsec-hmac-xyz".encode("utf-8"), msg=b"", digestmod=hashlib.sha256).digest()
        ).decode("utf-8")
        assert wh_req["body"]["sign"] == expected_sig
        assert wh_req["body"]["msg_type"] == "interactive"

        # Push daily summary -> dispatches BOTH Feishu interactive card + generic webhook JSON
        posted_requests.clear()
        p_res = client.post("/api/integrations/feishu/push-daily", json={}).json()
        assert p_res["ok"] is True
        assert set(p_res["targets"]) == {"feishu_webhook", "generic_webhook"}
        assert any("open.feishu.cn/open-apis/bot/v2/hook/" in r["url"] for r in posted_requests)
        assert any("hooks.example.com/generic" in r["url"] for r in posted_requests)

        # Import Feishu Minutes via endpoint & deduplicate
        m_res = client.post(
            "/api/integrations/feishu/sync-minute",
            json={"url_or_token": "https://acme.feishu.cn/minutes/obcn123"},
        ).json()
        assert m_res["ok"] is True
        assert m_res["duplicate"] is False
        assert m_res["task"]["title"] == "周三声学架构评审"
        assert "张工：本周完成声学流水线改造。" in m_res["task"]["transcript"]

        m_dup = client.post(
            "/api/integrations/feishu/sync-minute",
            json={"url_or_token": "https://acme.feishu.cn/minutes/obcn123"},
        ).json()
        assert m_dup["duplicate"] is True

        # Fast Path F via video_clipper.clip_url directly
        clipped_fs = video_clip.clip_url("https://acme.feishu.cn/minutes/obcn123", cfg=config.load_config())
        assert clipped_fs["platform"] == "feishu"
        assert clipped_fs["title"] == "周三声学架构评审"

        # Export daily summary to Feishu Docx & Bitable
        doc_res = client.post("/api/integrations/feishu/export-doc", json={}).json()
        assert doc_res["ok"] is True
        assert doc_res["document_id"] == "doxcn999"

        bit_res = client.post("/api/integrations/feishu/export-bitable", json={}).json()
        assert bit_res["ok"] is True
        assert bit_res["record_id"] == "rec_888"
