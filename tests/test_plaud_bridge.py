"""Unit tests for scripts/plaud_bridge.py (watch, plaud-api, webhook-relay, dedup, CLI)."""

from __future__ import annotations

import base64
import json
import subprocess
import sys
import threading
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from scripts import plaud_bridge as pb  # noqa: E402


# ---------------------------------------------------------------------------
# Deduplication Store (SQLite & JSON)
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("filename", ["state.db", "state.json"])
def test_dedup_store_persists_sha256_and_remote_id(tmp_path: Path, filename: str) -> None:
    state_path = tmp_path / filename
    store = pb.DedupStore(state_path)
    assert store.count() == 0
    assert not store.has_sha256("abc123")
    assert not store.has_remote_id("plaud_rec_01")

    store.mark_synced(
        sha256="abc123",
        remote_id="plaud_rec_01",
        hardware_file_id="plaud_abc123",
        vendor="plaud",
        source_ref="meeting.mp3",
        task_id="task_001",
    )
    assert store.count() == 1
    assert store.has_sha256("abc123")
    assert store.has_remote_id("plaud_rec_01")

    # Reload from disk and verify persistence
    reloaded = pb.DedupStore(state_path)
    assert reloaded.count() == 1
    assert reloaded.has_sha256("abc123")
    assert reloaded.has_remote_id("plaud_rec_01")


# ---------------------------------------------------------------------------
# Watch Mode: discovery, upload payload validation, deduplication, dry-run
# ---------------------------------------------------------------------------


def test_watch_bridge_uploads_and_deduplicates_by_sha256(tmp_path: Path) -> None:
    watch_dir = tmp_path / "plaud_exports"
    watch_dir.mkdir()
    audio_a = watch_dir / "standup.mp3"
    audio_a.write_bytes(b"ID3fake-mp3-audio-payload-A")
    audio_b = watch_dir / "nested" / "interview.opus"
    audio_b.parent.mkdir()
    audio_b.write_bytes(b"OggSfake-opus-payload-B")
    # Files that must be ignored
    (watch_dir / ".hidden.mp3").write_bytes(b"ID3hidden")
    (watch_dir / "downloading.mp3.part").write_bytes(b"ID3partial")
    (watch_dir / "notes.txt").write_text("ignore me", encoding="utf-8")
    (watch_dir / "empty.wav").write_bytes(b"")

    captured_requests: list[dict[str, Any]] = []

    def mock_transport(
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None,
        timeout: float,
    ) -> pb.HttpResponse:
        captured_requests.append(
            {
                "method": method,
                "url": url,
                "headers": dict(headers),
                "body": body or b"",
            }
        )
        idx = len(captured_requests)
        return pb.HttpResponse(
            status_code=200,
            body=json.dumps(
                {
                    "ok": True,
                    "segment_id": f"seg_{idx}",
                    "task_id": f"task_{idx}",
                    "duplicate": False,
                    "status": "queued",
                    "safe_to_delete": True,
                }
            ).encode("utf-8"),
        )

    store = pb.DedupStore(tmp_path / "watch_state.db")
    client = pb.EchoooooIngestClient(
        "http://127.0.0.1:8765",
        token="secret-pair-tok",
        transport=mock_transport,
    )
    bridge = pb.WatchBridge(
        dirs=[watch_dir],
        ingest_client=client,
        store=store,
        vendor="sony",
        capture_mode="call",
        sync=True,
    )

    # First run: dry-run must NOT upload or touch state
    dry_res = bridge.scan_once(dry_run=True, skip_stability_check=True)
    assert dry_res["ok"] is True
    assert dry_res["uploaded_count"] == 2
    assert len(captured_requests) == 0
    assert store.count() == 0

    # Real run: uploads both valid audio files
    res1 = bridge.scan_once(dry_run=False, skip_stability_check=True)
    assert res1["ok"] is True
    assert res1["uploaded_count"] == 2
    assert res1["error_count"] == 0
    assert len(captured_requests) == 2
    assert store.count() == 2

    # Inspect multipart payload and headers for /api/ingest/file contract
    req0 = captured_requests[0]
    assert req0["method"] == "POST"
    assert req0["url"] == "http://127.0.0.1:8765/api/ingest/file?sync=1"
    assert req0["headers"]["X-EchoBean-Token"] == "secret-pair-tok"
    fields, file_part = pb.parse_multipart_body(req0["headers"]["Content-Type"], req0["body"])
    assert fields["vendor"] == "sony"
    assert fields["capture_mode"] == "call"
    assert fields["transport"] == "watch"
    assert fields["hardware_file_id"].startswith("sony_")
    assert file_part is not None
    assert file_part[0] in ("standup.mp3", "interview.opus")

    # Copy identical bytes under a new filename -> SHA-256 dedup must skip it!
    (watch_dir / "standup_renamed_copy.mp3").write_bytes(audio_a.read_bytes())
    res2 = bridge.scan_once(dry_run=False, skip_stability_check=True)
    assert res2["ok"] is True
    assert res2["uploaded_count"] == 0
    assert res2["skipped_count"] >= 3
    assert len(captured_requests) == 2


def test_ingest_client_rejects_missing_safe_to_delete() -> None:
    def bad_transport(
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None,
        timeout: float,
    ) -> pb.HttpResponse:
        return pb.HttpResponse(
            status_code=200,
            body=json.dumps({"ok": True, "task_id": "t1", "safe_to_delete": False}).encode("utf-8"),
        )

    client = pb.EchoooooIngestClient("http://127.0.0.1:8765", transport=bad_transport)
    with pytest.raises(RuntimeError, match="safe_to_delete"):
        client.upload_audio_bytes(
            audio_bytes=b"ID3audio",
            filename="clip.mp3",
            hardware_file_id="plaud_1",
        )


# ---------------------------------------------------------------------------
# Plaud Cloud API Mode: envelope parsing, temp-url download, Echooooo routing
# ---------------------------------------------------------------------------


def test_plaud_envelope_and_timestamp_parsing() -> None:
    assert len(pb.extract_plaud_recording_list({"data_file_list": [{"id": "1"}]})) == 1
    assert len(pb.extract_plaud_recording_list({"data": {"files": [{"id": "2"}]}})) == 1
    assert len(pb.extract_plaud_recording_list([{"id": "3"}])) == 1

    iso_ms = pb.parse_timestamp_iso(1735689600000)
    assert iso_ms.startswith("2025-01-01") or iso_ms.startswith("2024-12-31")

    item = pb.normalize_plaud_item(
        {
            "id": "rec_99",
            "title": "Board Sync",
            "start_time": 1735689600,
            "is_call": True,
            "is_star": True,
        }
    )
    assert item is not None
    assert item.remote_id == "rec_99"
    assert item.filename == "Board Sync.mp3"
    assert item.capture_mode == "call"
    assert item.is_highlight is True


def test_plaud_cloud_bridge_pulls_resolves_temp_url_and_routes_to_echobean(tmp_path: Path) -> None:
    plaud_calls: list[tuple[str, str, dict[str, str]]] = []
    ingest_calls: list[dict[str, Any]] = []

    def mock_plaud_transport(
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None,
        timeout: float,
    ) -> pb.HttpResponse:
        plaud_calls.append((method, url, dict(headers)))
        if "/file/simple/web" in url:
            return pb.HttpResponse(
                status_code=200,
                body=json.dumps(
                    {
                        "data_file_list": [
                            {
                                "id": "pl_101",
                                "filename": "client_call.m4a",
                                "start_time": 1767225600000,
                                "is_call": True,
                                "audio_url": "https://cdn.example.invalid/audio/pl_101.m4a",
                            },
                            {
                                "id": "pl_102",
                                "title": "coffee_chat",
                                "start_time": 1767229200000,
                                "scene": "ambient",
                                # No inline URL -> must call temp-url endpoint
                            },
                        ]
                    }
                ).encode("utf-8"),
            )
        if "/file/temp-url/pl_102" in url:
            return pb.HttpResponse(
                status_code=200,
                body=json.dumps(
                    {"status": 0, "temp_url": "https://cdn.example.invalid/audio/pl_102.mp3"}
                ).encode("utf-8"),
            )
        if url == "https://cdn.example.invalid/audio/pl_101.m4a":
            # Signed CDN URL should not receive Plaud bearer token
            assert "Authorization" not in headers
            return pb.HttpResponse(status_code=200, body=b"\x00\x00\x00\x18ftypM4A_BYTES_101")
        if url == "https://cdn.example.invalid/audio/pl_102.mp3":
            assert "Authorization" not in headers
            return pb.HttpResponse(status_code=200, body=b"ID3MP3_BYTES_102")
        return pb.HttpResponse(status_code=404, body=b"not found")

    def mock_ingest_transport(
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None,
        timeout: float,
    ) -> pb.HttpResponse:
        fields, file_part = pb.parse_multipart_body(headers["Content-Type"], body or b"")
        ingest_calls.append({"url": url, "fields": fields, "file_part": file_part})
        return pb.HttpResponse(
            status_code=200,
            body=json.dumps(
                {
                    "ok": True,
                    "task_id": f"task_{len(ingest_calls)}",
                    "duplicate": False,
                    "status": "queued",
                    "safe_to_delete": True,
                }
            ).encode("utf-8"),
        )

    store = pb.DedupStore(tmp_path / "plaud_state.json")
    archive_dir = tmp_path / "archive"
    ingest_client = pb.EchoooooIngestClient("http://127.0.0.1:8765", transport=mock_ingest_transport)
    bridge = pb.PlaudCloudBridge(
        access_token="user-supplied-token-xyz",
        ingest_client=ingest_client,
        store=store,
        api_base="https://api.plaud.example",
        save_audio_dir=archive_dir,
        transport=mock_plaud_transport,
    )

    # Dry-run lists 2 items without downloading audio or calling Echooooo
    dry = bridge.pull_once(limit=10, dry_run=True)
    assert dry["ok"] is True
    assert dry["fetched"] == 2
    assert dry["uploaded_count"] == 2
    assert len(ingest_calls) == 0

    # Real pull fetches both, resolves temp-url for pl_102, archives & uploads to Echooooo
    res = bridge.pull_once(limit=10, dry_run=False)
    assert res["ok"] is True
    assert res["uploaded_count"] == 2
    assert res["error_count"] == 0
    assert len(ingest_calls) == 2
    assert ingest_calls[0]["fields"]["vendor"] == "plaud"
    assert ingest_calls[0]["fields"]["hardware_file_id"] == "plaud_pl_101"
    assert ingest_calls[0]["fields"]["capture_mode"] == "call"
    assert ingest_calls[1]["fields"]["hardware_file_id"] == "plaud_pl_102"
    assert ingest_calls[1]["fields"]["transport"] == "cloud_bridge"
    assert len(list(archive_dir.glob("*"))) == 2

    # Second pull skips both by remote_id before even downloading audio
    plaud_calls.clear()
    res2 = bridge.pull_once(limit=10, dry_run=False)
    assert res2["ok"] is True
    assert res2["uploaded_count"] == 0
    assert res2["skipped_count"] == 2
    assert len(ingest_calls) == 2
    assert not any("cdn.example.invalid" in u for _, u, _ in plaud_calls)


# ---------------------------------------------------------------------------
# Webhook Relay Mode (Omi raw PCM16 -> WAV + JSON base64 + auth check)
# ---------------------------------------------------------------------------


def test_webhook_relay_forwards_pcm16_and_json_audio(tmp_path: Path) -> None:
    forwarded: list[dict[str, Any]] = []

    def mock_ingest_transport(
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None,
        timeout: float,
    ) -> pb.HttpResponse:
        fields, file_part = pb.parse_multipart_body(headers["Content-Type"], body or b"")
        forwarded.append({"fields": fields, "file_part": file_part})
        return pb.HttpResponse(
            status_code=200,
            body=json.dumps(
                {
                    "ok": True,
                    "task_id": f"wh_{len(forwarded)}",
                    "duplicate": False,
                    "status": "queued",
                    "safe_to_delete": True,
                }
            ).encode("utf-8"),
        )

    store = pb.DedupStore(tmp_path / "relay_state.db")
    ingest_client = pb.EchoooooIngestClient("http://127.0.0.1:8765", transport=mock_ingest_transport)
    server = pb.create_webhook_relay_server(
        bind="127.0.0.1",
        port=0,
        ingest_client=ingest_client,
        store=store,
        default_vendor="omi",
        relay_token="relay-secret",
    )
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
    thread.start()
    try:
        # 1. Health endpoint
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=5) as r:
            health = json.loads(r.read().decode("utf-8"))
        assert health["ok"] is True
        assert health["mode"] == "webhook-relay"

        # 2. Unauthorized request is rejected with 401
        bad_req = urllib.request.Request(
            f"http://127.0.0.1:{port}/webhook/omi",
            data=b"\x01\x02\x03\x04",
            headers={"Content-Type": "application/octet-stream"},
            method="POST",
        )
        with pytest.raises(urllib.error.HTTPError) as exc_info:
            urllib.request.urlopen(bad_req, timeout=5)
        assert exc_info.value.code == 401

        # 3. Omi raw PCM16 push (?sample_rate=16000) gets wrapped into RIFF WAVE
        raw_pcm = b"\x00\x01" * 160
        pcm_req = urllib.request.Request(
            f"http://127.0.0.1:{port}/webhook/omi?sample_rate=16000&uid=omi-neck-01",
            data=raw_pcm,
            headers={
                "Content-Type": "application/octet-stream",
                "X-Relay-Token": "relay-secret",
            },
            method="POST",
        )
        with urllib.request.urlopen(pcm_req, timeout=5) as r:
            res_pcm = json.loads(r.read().decode("utf-8"))
        assert res_pcm["ok"] is True
        assert len(forwarded) == 1
        assert forwarded[0]["fields"]["vendor"] == "omi"
        assert forwarded[0]["fields"]["device_id"] == "omi-neck-01"
        assert forwarded[0]["fields"]["codec"] == "wav"
        wav_bytes = forwarded[0]["file_part"][1]
        assert wav_bytes[:4] == b"RIFF"
        assert wav_bytes[8:12] == b"WAVE"
        assert len(wav_bytes) == 44 + len(raw_pcm)

        # 4. JSON base64 wearable push
        json_payload = json.dumps(
            {
                "vendor": "openglass",
                "device_id": "glass-01",
                "filename": "note.mp3",
                "is_highlight": True,
                "highlight_note": "tap temple",
                "audio_base64": base64.b64encode(b"ID3openglass-clip").decode("ascii"),
            }
        ).encode("utf-8")
        json_req = urllib.request.Request(
            f"http://127.0.0.1:{port}/webhook?token=relay-secret",
            data=json_payload,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(json_req, timeout=5) as r:
            res_json = json.loads(r.read().decode("utf-8"))
        assert res_json["ok"] is True
        assert len(forwarded) == 2
        assert forwarded[1]["fields"]["vendor"] == "openglass"
        assert forwarded[1]["fields"]["is_highlight"] == "true"
        assert forwarded[1]["fields"]["highlight_note"] == "tap temple"
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=2)


# ---------------------------------------------------------------------------
# CLI --help and --dry-run tests
# ---------------------------------------------------------------------------


def test_cli_help_and_watch_dry_run(tmp_path: Path) -> None:
    script = REPO_ROOT / "scripts" / "plaud_bridge.py"
    help_proc = subprocess.run(
        [sys.executable, str(script), "--help"],
        capture_output=True,
        text=True,
        check=True,
    )
    assert "watch" in help_proc.stdout
    assert "plaud-api" in help_proc.stdout
    assert "webhook-relay" in help_proc.stdout

    sample_dir = tmp_path / "rec"
    sample_dir.mkdir()
    (sample_dir / "voice_memo.m4a").write_bytes(b"\x00\x00\x00\x18ftypM4A_DRY_RUN")
    state_db = tmp_path / "cli_state.db"

    dry_proc = subprocess.run(
        [
            sys.executable,
            str(script),
            "--mode",
            "watch",
            "--dir",
            str(sample_dir),
            "--vendor",
            "iflytek",
            "--state-file",
            str(state_db),
            "--dry-run",
        ],
        capture_output=True,
        text=True,
        check=True,
    )
    payload = json.loads(dry_proc.stdout)
    assert payload["ok"] is True
    assert payload["mode"] == "watch"
    assert payload["uploaded_count"] == 1
    assert payload["uploaded"][0]["dry_run"] is True
    assert payload["uploaded"][0]["vendor"] == "iflytek"
