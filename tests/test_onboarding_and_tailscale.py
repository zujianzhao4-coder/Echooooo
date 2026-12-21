"""Tests for zero-friction Tailscale pairing, multi-ESP32 unique device_id onboarding,
hardware simulator helpers, and valid .shortcut bundles.
"""

from __future__ import annotations

import json
import os
import plistlib
import socket
import subprocess
import sys
import threading
import time
import wave
from pathlib import Path
from types import SimpleNamespace
from typing import Any
from urllib.parse import parse_qs, urlparse

import pytest
import uvicorn
from fastapi.testclient import TestClient

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from backend import asr, config, server  # noqa: E402
from scripts import simulate_hardware  # noqa: E402


@pytest.fixture()
def isolated_onboarding_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, Path]:
    data_dir = tmp_path / "data"
    obsidian_dir = tmp_path / "Obsidian" / "EchoBean"
    notebooklm_dir = tmp_path / "NotebookLM_Sources"
    data_dir.mkdir(parents=True)
    obsidian_dir.mkdir(parents=True)
    notebooklm_dir.mkdir(parents=True)

    monkeypatch.setenv("ECHOBEAN_DATA_DIR", str(data_dir))
    monkeypatch.delenv("ECHOBEAN_CONFIG", raising=False)
    monkeypatch.setenv("ECHOBEAN_PORT", "18765")
    monkeypatch.setenv("ECHOBEAN_DISABLE_BONJOUR", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_DSH", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_RCLONE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_AUTO_SUMMARIZE", "1")
    monkeypatch.setenv("ECHOBEAN_CLOUD_STORAGE_DIR", str(tmp_path / "EmptyCloudStorage"))

    # Pin Obsidian/NotebookLM directories inside tmp_path so tests never touch a developer's real Vault
    config.save_config(
        config.EchoBeanConfig(
            obsidian_vault_dir=str(obsidian_dir),
            notebooklm_dir=str(notebooklm_dir),
            sync_dirs=[],
            llm_provider="offline",
            auto_summarize_enabled=False,
        )
    )

    server.clear_lan_ip_cache()
    server.clear_tailscale_cache()
    return {
        "tmp": tmp_path,
        "data": data_dir,
        "obsidian": obsidian_dir,
        "notebooklm": notebooklm_dir,
    }


def _make_pcm16_tone(duration_sec: float = 0.6, sample_rate: int = 16000) -> bytes:
    return simulate_hardware._synthesize_tone_pcm16(duration_sec=duration_sec, sample_rate=sample_rate)


def _make_wav_bytes(tmp_path: Path, name: str = "sample.wav", duration_sec: float = 0.6) -> bytes:
    wav_path = tmp_path / name
    pcm = _make_pcm16_tone(duration_sec=duration_sec)
    with wave.open(str(wav_path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(16000)
        wf.writeframes(pcm)
    return wav_path.read_bytes()


def test_tailscale_ipv4_validation_and_cli_detection(monkeypatch: pytest.MonkeyPatch) -> None:
    assert server._is_tailscale_ipv4("100.64.0.1") is True
    assert server._is_tailscale_ipv4("100.101.42.9") is True
    assert server._is_tailscale_ipv4("100.127.255.254") is True
    assert server._is_tailscale_ipv4("100.63.255.254") is False
    assert server._is_tailscale_ipv4("100.128.0.1") is False
    assert server._is_tailscale_ipv4("192.168.1.50") is False
    assert server._is_tailscale_ipv4("198.18.0.2") is False

    server.clear_tailscale_cache()
    monkeypatch.setattr(server, "_find_tailscale_cli", lambda: "/usr/local/bin/tailscale")

    status_payload = {
        "BackendState": "Running",
        "Self": {
            "TailscaleIPs": ["fd7a:115c:a1e0::1", "100.101.12.34"],
            "DNSName": "studio-mac.tail1234.ts.net.",
        },
    }
    serve_payload = {
        "Web": {
            "studio-mac.tail1234.ts.net:443": {
                "Handlers": {
                    "/": {"Proxy": "http://127.0.0.1:8765"},
                }
            }
        }
    }

    def fake_run(cmd: list[str], **kwargs: Any) -> SimpleNamespace:
        if cmd[1:3] == ["status", "--json"]:
            return SimpleNamespace(returncode=0, stdout=json.dumps(status_payload), stderr="")
        if cmd[1:4] == ["serve", "status", "--json"]:
            return SimpleNamespace(returncode=0, stdout=json.dumps(serve_payload), stderr="")
        raise AssertionError(f"Unexpected command: {cmd}")

    monkeypatch.setattr(server.subprocess, "run", fake_run)

    info = server.detect_tailscale_info(port=8765)
    assert info["tailscale_ip"] == "100.101.12.34"
    assert info["tailscale_dns_name"] == "studio-mac.tail1234.ts.net"
    assert info["tailscale_https_url"] == "https://studio-mac.tail1234.ts.net"
    assert server.detect_tailscale_ip() == "100.101.12.34"

    # Stopped Tailscale should return None even if utun interface still lingers
    server.clear_tailscale_cache()
    monkeypatch.setattr(
        server.subprocess,
        "run",
        lambda cmd, **kwargs: SimpleNamespace(
            returncode=0,
            stdout=json.dumps({"BackendState": "Stopped"}),
            stderr="",
        ),
    )
    monkeypatch.setattr(server, "_detect_tailscale_utun_ipv4", lambda: "100.99.88.77")
    stopped = server.detect_tailscale_info(port=8765)
    assert stopped == {
        "tailscale_ip": None,
        "tailscale_dns_name": None,
        "tailscale_https_url": None,
    }


def test_tailscale_utun_fallback_and_timeout_safety(monkeypatch: pytest.MonkeyPatch) -> None:
    server.clear_tailscale_cache()
    monkeypatch.setattr(server, "_find_tailscale_cli", lambda: "/usr/local/bin/tailscale")

    if server.sys.platform == "darwin":
        iface_output = (
            "en0: flags=8863<UP,BROADCAST>\n"
            "\tinet 192.168.1.44 netmask 0xffffff00 broadcast 192.168.1.255\n"
            "utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1280\n"
            "\tinet 100.88.55.12 --> 100.88.55.12 netmask 0xffffffff\n"
        )
    else:
        iface_output = (
            "2: eth0    inet 192.168.1.44/24 brd 192.168.1.255 scope global eth0\n"
            "3: tailscale0    inet 100.88.55.12/32 scope global tailscale0\n"
        )

    def fake_run(cmd: list[str], **kwargs: Any) -> SimpleNamespace:
        if cmd and "tailscale" in cmd[0]:
            raise subprocess.TimeoutExpired(cmd=cmd, timeout=1.2)
        return SimpleNamespace(returncode=0, stdout=iface_output, stderr="")

    monkeypatch.setattr(server.subprocess, "run", fake_run)

    info = server.detect_tailscale_info(port=8765)
    assert info["tailscale_ip"] == "100.88.55.12"
    assert info["tailscale_dns_name"] is None
    assert info["tailscale_https_url"] is None


def test_api_health_tailscale_fields_and_token_masking(
    isolated_onboarding_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(server, "detect_lan_ip", lambda: "192.168.1.88")
    monkeypatch.setattr(
        server,
        "detect_tailscale_info",
        lambda port=None: {
            "tailscale_ip": "100.77.66.55",
            "tailscale_dns_name": "macbook.tail9999.ts.net",
            "tailscale_https_url": "https://macbook.tail9999.ts.net",
        },
    )

    with TestClient(server.app) as client:
        # Configure pairing token cleanly
        res_cfg = client.post(
            "/api/config",
            json={
                "obsidian_vault_dir": str(isolated_onboarding_env["obsidian"]),
                "notebooklm_dir": str(isolated_onboarding_env["notebooklm"]),
                "pairing_token": "echo-secret-9876",
            },
        )
        assert res_cfg.status_code == 200

        # Unauthenticated health request must mask token in BOTH LAN and Tailscale pairing URLs
        unauth = client.get("/api/health")
        assert unauth.status_code == 200
        data_unauth = unauth.json()
        assert data_unauth["lan_ip"] == "192.168.1.88"
        assert data_unauth["tailscale_ip"] == "100.77.66.55"
        assert data_unauth["tailscale_dns_name"] == "macbook.tail9999.ts.net"
        assert data_unauth["tailscale_https_url"] == "https://macbook.tail9999.ts.net"

        ts_parsed_unauth = urlparse(data_unauth["tailscale_pairing_url"])
        assert ts_parsed_unauth.scheme == "echobean"
        assert ts_parsed_unauth.netloc == "pair"
        ts_qs_unauth = parse_qs(ts_parsed_unauth.query)
        assert ts_qs_unauth["host"] == ["https://macbook.tail9999.ts.net"]
        assert "port" not in ts_qs_unauth
        assert ts_qs_unauth["token"] == ["***"]

        # Authenticated health request exposes raw token in both URLs
        auth = client.get("/api/health", headers={"X-Device-Token": "echo-secret-9876"})
        assert auth.status_code == 200
        data_auth = auth.json()
        ts_qs_auth = parse_qs(urlparse(data_auth["tailscale_pairing_url"]).query)
        assert ts_qs_auth["token"] == ["echo-secret-9876"]

        # Fallback without HTTPS Serve: builds MagicDNS + explicit port
        monkeypatch.setattr(
            server,
            "detect_tailscale_info",
            lambda port=None: {
                "tailscale_ip": "100.77.66.55",
                "tailscale_dns_name": "macbook.tail9999.ts.net",
                "tailscale_https_url": None,
            },
        )
        no_https = client.get("/api/health", headers={"Authorization": "Bearer echo-secret-9876"}).json()
        no_https_qs = parse_qs(urlparse(no_https["tailscale_pairing_url"]).query)
        assert no_https_qs["host"] == ["macbook.tail9999.ts.net"]
        assert no_https_qs["port"] == ["18765"]
        assert no_https_qs["token"] == ["echo-secret-9876"]


def test_multi_esp32_unique_device_id_onboarding_and_ingest(
    isolated_onboarding_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setattr(
        asr,
        "transcribe_audio",
        lambda path, **kwargs: {
            "engine": "stub",
            "model": "ci-stub",
            "text": "测试多台硬件并发唯一设备标识回传。",
            "duration_sec": float(kwargs.get("duration_sec") or 0.6),
            "skipped_reason": None,
        },
    )
    wav_bytes = _make_wav_bytes(isolated_onboarding_env["tmp"])

    with TestClient(server.app) as client:
        # Device A: DIY ESP32-C3 with hardware MAC-derived ID
        r_a = client.post(
            "/api/devices/register",
            json={
                "device_id": "esp32-c3-a1b2c3",
                "vendor": "esp32",
                "device_name": "客厅随身豆",
                "firmware_version": "1.6.0",
                "transport": "wifi",
            },
        )
        assert r_a.status_code == 200 and r_a.json()["ok"] is True

        # Device B: FoloToy AI Passport #2 with distinct hardware ID
        r_b = client.post(
            "/api/devices/register",
            json={
                "device_id": "folotoy-passport-998877",
                "vendor": "folotoy",
                "device_name": "书桌 AI 工牌",
                "firmware_version": "1.6.0",
                "transport": "ble_relay",
            },
        )
        assert r_b.status_code == 200 and r_b.json()["ok"] is True

        up_a = client.post(
            "/api/audio/upload?sync=1",
            data={
                "chunk_id": "esp32_a_chunk_1",
                "duration_sec": "0.60",
                "device_name": "客厅随身豆",
                "device_type": "esp32",
                "device_id": "esp32-c3-a1b2c3",
                "transport": "wifi",
                "force_transcribe": "false",
            },
            files={"file": ("chunk_a.wav", wav_bytes, "audio/wav")},
        )
        assert up_a.status_code == 200 and up_a.json()["ok"] is True

        up_b = client.post(
            "/api/audio/upload?sync=1",
            data={
                "chunk_id": "passport_b_chunk_1",
                "duration_sec": "0.60",
                "device_name": "书桌 AI 工牌",
                "device_type": "folotoy",
                "device_id": "folotoy-passport-998877",
                "transport": "ble_relay",
                "force_transcribe": "false",
            },
            files={"file": ("chunk_b.wav", wav_bytes, "audio/wav")},
        )
        assert up_b.status_code == 200 and up_b.json()["ok"] is True

        # Device C via WebSocket /ws/ingest/stream start frame with unique device_id
        with client.websocket_connect("/ws/ingest/stream") as ws:
            ws.send_json(
                {
                    "type": "start",
                    "device_id": "folotoy-c3-deadbeef",
                    "device_type": "esp32",
                    "vendor": "folotoy",
                    "device_name": "随身备用工牌",
                    "codec": "pcm16",
                    "sample_rate": 16000,
                    "channels": 1,
                    "chunk_sec": 30,
                    "sync": True,
                }
            )
            ready = ws.receive_json()
            assert ready["ok"] is True and ready["event"] == "ready"
            ws.send_bytes(_make_pcm16_tone(duration_sec=0.4))
            ws.send_json({"type": "flush"})
            committed = ws.receive_json()
            assert committed["ok"] is True and committed["event"] == "chunk_committed"
            ws.send_json({"type": "stop"})

        devs_res = client.get("/api/devices")
        assert devs_res.status_code == 200
        by_id = {d["device_id"]: d for d in devs_res.json()["devices"]}
        assert "esp32-c3-a1b2c3" in by_id
        assert "folotoy-passport-998877" in by_id
        assert "folotoy-c3-deadbeef" in by_id
        assert "folotoy-passport-01" not in by_id
        assert by_id["esp32-c3-a1b2c3"]["chunks_ingested"] == 1
        assert by_id["folotoy-passport-998877"]["chunks_ingested"] == 1
        assert by_id["folotoy-c3-deadbeef"]["chunks_ingested"] == 1


def _find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def test_simulate_hardware_url_and_multi_device_e2e(
    isolated_onboarding_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    assert (
        simulate_hardware._http_to_ws_url("https://my-mac.tail1234.ts.net", "/ws/ingest/stream")
        == "wss://my-mac.tail1234.ts.net/ws/ingest/stream"
    )
    assert (
        simulate_hardware._http_to_ws_url("https://mac.example.com/echobean/", "ws/ingest/stream")
        == "wss://mac.example.com/echobean/ws/ingest/stream"
    )
    assert (
        simulate_hardware._http_to_ws_url("http://10.0.0.8:8765", "/ws/ingest/stream")
        == "ws://10.0.0.8:8765/ws/ingest/stream"
    )

    # Stub ASR and synthesizer so the live server runs fast and weight-free in CI
    monkeypatch.setattr(
        asr,
        "transcribe_audio",
        lambda path, **kwargs: {
            "engine": "stub",
            "model": "ci-stub",
            "text": "今天下午三点召开产品需求评审会，会后导出录音豆日报。",
            "duration_sec": float(kwargs.get("duration_sec") or 1.0),
            "skipped_reason": None,
        },
    )
    monkeypatch.setattr(
        simulate_hardware,
        "generate_test_audio",
        lambda work_dir: {
            "generator": "ci-deterministic",
            "is_real_speech": False,
            "duration_sec": 0.6,
            "pcm_bytes": _make_pcm16_tone(duration_sec=0.6),
            "audio_path": work_dir / "tone.wav",
        },
    )

    port = _find_free_port()
    monkeypatch.setenv("ECHOBEAN_PORT", str(port))
    config = uvicorn.Config(server.app, host="127.0.0.1", port=port, log_level="warning")
    uv_server = uvicorn.Server(config)
    thread = threading.Thread(target=uv_server.run, daemon=True)
    thread.start()

    try:
        base_url = f"http://127.0.0.1:{port}"
        deadline = time.monotonic() + 8.0
        ready = False
        while time.monotonic() < deadline:
            try:
                code, health = simulate_hardware.api_json(base_url, "GET", "/api/health", timeout=1.0)
                if code == 200 and health.get("ok"):
                    ready = True
                    break
            except Exception:
                time.sleep(0.05)
        assert ready, "Live uvicorn test server failed to become healthy"

        rc1 = simulate_hardware.main(
            ["--mode", "esp32", "--base-url", base_url, "--device-id", "sim-esp32-node-alpha"]
        )
        assert rc1 == 0

        rc2 = simulate_hardware.main(
            ["--mode", "folotoy", "--base-url", base_url, "--device-id", "sim-folotoy-node-beta"]
        )
        assert rc2 == 0

        code, devs = simulate_hardware.api_json(base_url, "GET", "/api/devices")
        assert code == 200
        ids = {d["device_id"] for d in devs["devices"]}
        assert {"sim-esp32-node-alpha", "sim-folotoy-node-beta"}.issubset(ids)
    finally:
        uv_server.should_exit = True
        thread.join(timeout=5.0)


def test_shortcuts_bundles_are_valid_and_truthful() -> None:
    shortcuts_dir = REPO_ROOT / "shortcuts"
    clip_path = shortcuts_dir / "Echooooo_Clip.shortcut"
    hl_path = shortcuts_dir / "Echooooo_Highlight.shortcut"
    guide_path = shortcuts_dir / "EchoBean_Share_Guide.md"

    assert clip_path.is_file()
    assert hl_path.is_file()
    assert guide_path.is_file()

    with clip_path.open("rb") as fh:
        clip_plist = plistlib.load(fh)
    assert "ActionExtension" in clip_plist["WFWorkflowTypes"]
    assert "WatchKit" not in clip_plist["WFWorkflowTypes"]
    clip_actions = clip_plist["WFWorkflowActions"]
    assert [a["WFWorkflowActionIdentifier"] for a in clip_actions] == [
        "is.workflow.actions.detect.link",
        "is.workflow.actions.conditional",
        "is.workflow.actions.getitemfromlist",
        "is.workflow.actions.conditional",
        "is.workflow.actions.gettext",
        "is.workflow.actions.conditional",
        "is.workflow.actions.urlencode",
        "is.workflow.actions.openurl",
    ]
    urlencode_uuid = clip_actions[-2]["WFWorkflowActionParameters"]["UUID"]
    open_input = clip_actions[-1]["WFWorkflowActionParameters"]["WFInput"]["Value"]
    expected_prefix = "echobean://clip?url="
    assert open_input["string"] == f"{expected_prefix}\uFFFC"
    assert f"{{{len(expected_prefix)}, 1}}" in open_input["attachmentsByRange"]
    assert open_input["attachmentsByRange"][f"{{{len(expected_prefix)}, 1}}"]["OutputUUID"] == urlencode_uuid

    with hl_path.open("rb") as fh:
        hl_plist = plistlib.load(fh)
    assert "WatchKit" not in hl_plist["WFWorkflowTypes"]
    hl_actions = hl_plist["WFWorkflowActions"]
    assert [a["WFWorkflowActionIdentifier"] for a in hl_actions] == [
        "is.workflow.actions.ask",
        "is.workflow.actions.urlencode",
        "is.workflow.actions.openurl",
    ]
    hl_open_input = hl_actions[2]["WFWorkflowActionParameters"]["WFInput"]["Value"]
    hl_prefix = "echobean://highlight?note="
    assert hl_open_input["string"] == f"{hl_prefix}\uFFFC"
    assert f"{{{len(hl_prefix)}, 1}}" in hl_open_input["attachmentsByRange"]

    guide_text = guide_path.read_text(encoding="utf-8")
    assert "Echooooo_Clip.shortcut" in guide_text
    assert "Echooooo_Highlight.shortcut" in guide_text
    # Ensure no fabricated external iCloud shortcut links exist
    assert "https://www.icloud.com/shortcuts/" not in guide_text
