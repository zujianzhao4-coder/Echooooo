"""Regression & security tests covering P0/P1 fixes across backend and release tooling."""

from __future__ import annotations

import json
import os
import stat
import sys
import tempfile
import threading
import time
import wave
import zipfile
from pathlib import Path
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from backend import (  # noqa: E402
    config,
    diagnostics,
    environment,
    feishu_integration,
    plaud_integration,
    server,
    session_service,
    storage,
    summarizer,
    transcriber,
    video_clipper,
)
from scripts import release_mac_update  # noqa: E402


@pytest.fixture()
def reg_env(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, Path]:
    data_dir = tmp_path / "data"
    obsidian_dir = tmp_path / "Obsidian" / "Echooooo"
    notebooklm_dir = tmp_path / "NotebookLM"
    for d in (data_dir, obsidian_dir, notebooklm_dir):
        d.mkdir(parents=True)

    monkeypatch.setenv("ECHOBEAN_DATA_DIR", str(data_dir))
    monkeypatch.delenv("ECHOBEAN_CONFIG", raising=False)
    monkeypatch.setenv("ECHOBEAN_DISABLE_BONJOUR", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_DSH", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_RCLONE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_LARK_CLI", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_LOCAL_LLM_PROBE", "1")
    monkeypatch.setenv("ECHOBEAN_DISABLE_AUTO_SUMMARIZE", "1")
    storage.reset_init_cache()
    config.save_config(
        config.EchoBeanConfig(
            obsidian_vault_dir=str(obsidian_dir),
            notebooklm_dir=str(notebooklm_dir),
            sync_dirs=[],
            gdrive_enabled=False,
        )
    )
    return {"tmp": tmp_path, "data": data_dir, "obsidian": obsidian_dir, "notebooklm": notebooklm_dir}


def test_plaud_oauth_disconnect_never_deadlocks(
    reg_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Starting Plaud OAuth and disconnecting must complete promptly without BaseServer.shutdown deadlock."""
    def mock_transport(request: httpx.Request) -> httpx.Response:
        u = str(request.url)
        if u.endswith("/.well-known/oauth-authorization-server"):
            return httpx.Response(
                200,
                json={
                    "issuer": "https://mcp.plaud.ai/",
                    "authorization_endpoint": "https://mcp.plaud.ai/authorize",
                    "token_endpoint": "https://mcp.plaud.ai/token",
                    "registration_endpoint": "https://mcp.plaud.ai/register",
                },
            )
        if u.endswith("/register"):
            return httpx.Response(200, json={"client_id": "dyn-test-cid"})
        return httpx.Response(200, json={})

    orig_client = plaud_integration.httpx.Client
    transport = httpx.MockTransport(mock_transport)
    monkeypatch.setattr(
        plaud_integration.httpx,
        "Client",
        lambda *a, **kw: orig_client(transport=transport, **{k: v for k, v in kw.items() if k != "transport"}),
    )

    t0 = time.monotonic()
    started = plaud_integration.start_plaud_oauth_login(open_browser=False, timeout_sec=10)
    assert started["ok"] is True
    assert "authorize?" in started["auth_url"]

    # Disconnect while callback server is awaiting_browser must NOT deadlock
    disc = plaud_integration.disconnect_plaud_oauth()
    elapsed = time.monotonic() - t0
    assert disc["ok"] is True
    assert elapsed < 3.0, f"disconnect_plaud_oauth took {elapsed:.2f}s (possible deadlock)"


def test_feishu_api_base_duration_obsidian_export_and_path_traversal(
    reg_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    assert feishu_integration._feishu_api_base("feishu") == "https://open.feishu.cn/open-apis"
    assert feishu_integration._feishu_api_base("https://open.feishu.cn") == "https://open.feishu.cn/open-apis"
    assert feishu_integration._feishu_api_base("https://open.feishu.cn/open-apis") == "https://open.feishu.cn/open-apis"
    assert feishu_integration._feishu_api_base("lark") == "https://open.larksuite.com/open-apis"
    with pytest.raises(ValueError):
        feishu_integration._feishu_api_base("https://evil.example.com")

    # Strict date validation prevents path traversal
    assert storage.parse_date_str("../a-../-b") != "../a-../-b"
    with pytest.raises(ValueError):
        feishu_integration.export_daily_to_feishu_doc(date_str="../../secret")

    seen_urls: list[str] = []

    def mock_feishu(request: httpx.Request) -> httpx.Response:
        u = str(request.url)
        seen_urls.append(u)
        if "/open-apis/auth/v3/tenant_access_token/internal" in u:
            return httpx.Response(200, json={"code": 0, "tenant_access_token": "tok-1", "expire": 7200})
        if "/open-apis/minutes/v1/minutes/obcn60s/transcript" in u:
            return httpx.Response(200, json={"code": 0, "data": {"paragraphs": [{"speaker_name": "A", "text": "测试一分钟妙记"}]}})
        if "/open-apis/minutes/v1/minutes/obcn60s" in u:
            return httpx.Response(200, json={"code": 0, "data": {"minute": {"title": "60秒短会", "duration": 60000}}})
        return httpx.Response(404)

    orig_client = feishu_integration.httpx.Client
    transport = httpx.MockTransport(mock_feishu)
    monkeypatch.setattr(
        feishu_integration.httpx,
        "Client",
        lambda *a, **kw: orig_client(transport=transport, **{k: v for k, v in kw.items() if k != "transport"}),
    )

    cfg = config.update_config(
        {
            "obsidian_vault_dir": str(reg_env["obsidian"]),
            "notebooklm_dir": str(reg_env["notebooklm"]),
            "feishu_app_id": "cli_test",
            "feishu_app_secret": "sec_test",
            "feishu_domain": "https://open.feishu.cn",
        }
    )
    res = feishu_integration.sync_feishu_minute("https://acme.feishu.cn/minutes/obcn60s", cfg=cfg)
    assert res["ok"] is True
    assert res["task"]["duration_sec"] == pytest.approx(60.0)
    assert any("/open-apis/auth/v3/tenant_access_token/internal" in u for u in seen_urls)
    # Obsidian Daily note must be written cleanly (no silent TypeError)
    daily_md = reg_env["obsidian"] / "Daily" / f"{res['task']['date_str']}.md"
    assert daily_md.is_file()
    assert "60秒短会" in daily_md.read_text(encoding="utf-8")


def test_session_ids_glossary_backref_empty_list_and_duplicate_patch(reg_env: dict[str, Path]) -> None:
    # Backslash in glossary canonical must not crash re.subn
    out, applied = session_service.apply_glossary_replacements(
        "我们在 foo 目录里调试",
        [{"canonical": r"C:\new\1", "aliases": ["foo"]}],
    )
    assert out == r"我们在 C:\new\1 目录里调试"
    assert len(applied) == 1

    # Interleaved devices must not split each other's virtual sessions, and virtual ID must preserve 12-char entropy
    tasks = [
        {"id": "audio_11111111aaaa", "kind": "audio", "date_str": "2026-12-18", "created_at": "2026-12-18T10:00:00+08:00", "duration_sec": 30, "device_name": "iPhone", "metadata": {"device_type": "iphone"}},
        {"id": "audio_22222222bbbb", "kind": "audio", "date_str": "2026-12-18", "created_at": "2026-12-18T10:01:00+08:00", "duration_sec": 30, "device_name": "Passport", "metadata": {"device_type": "folotoy"}},
        {"id": "audio_33333333cccc", "kind": "audio", "date_str": "2026-12-18", "created_at": "2026-12-18T10:02:00+08:00", "duration_sec": 30, "device_name": "iPhone", "metadata": {"device_type": "iphone"}},
    ]
    groups = session_service.group_tasks_into_sessions(tasks, gap_minutes=15)
    assert len(groups) == 2
    iphone_group = next(g for g in groups if len(g["tasks"]) == 2)
    assert iphone_group["session_id"] == "auto_2026-12-18_11111111aaaa"

    # list_sessions(session_ids=[]) must return [] even when DB has rows
    storage.upsert_session("existing_sess", title="Existing", date_str="2026-12-18")
    assert storage.list_sessions(session_ids=[]) == []

    # PATCH /api/glossary/{id} duplicate canonical returns 409
    with TestClient(server.app) as client:
        t1 = client.post("/api/glossary", json={"canonical": "GitHub", "approved": True}).json()["term"]
        t2 = client.post("/api/glossary", json={"canonical": "GitLab", "approved": True}).json()["term"]
        dup = client.patch(f"/api/glossary/{t2['id']}", json={"canonical": "github"})
        assert dup.status_code == 409
        assert t1["id"] != t2["id"]


def test_secret_exfiltration_blocked_and_health_auth_redaction(
    reg_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    seen_headers: list[dict[str, str]] = []

    def capture_post(url: str, *args: Any, **kwargs: Any) -> httpx.Response:
        seen_headers.append(dict(kwargs.get("headers") or {}))
        return httpx.Response(200, json={"choices": [{"message": {"content": "ok"}}]})

    monkeypatch.setattr(summarizer.httpx, "post", capture_post)
    monkeypatch.setattr(server.httpx, "post", capture_post)

    with TestClient(server.app) as client:
        client.post(
            "/api/config",
            json={
                "obsidian_vault_dir": str(reg_env["obsidian"]),
                "notebooklm_dir": str(reg_env["notebooklm"]),
                "pairing_token": "tok-sec-42",
                "llm_provider": "openai_compat",
                "llm_base_url": "https://api.deepseek.com/v1",
                "llm_api_key": "dummy-saved-llm-key",
                "asr_cloud_base_url": "https://api.siliconflow.cn/v1",
                "asr_cloud_api_key": "dummy-saved-asr-key",
                "plaud_client_id": "cid-1",
                "plaud_api_base": "https://platform.plaud.ai/developer/api",
                "plaud_api_key": "plaud-secret-key",
            },
        )
        hdrs = {"X-EchoBean-Token": "tok-sec-42"}

        # 1. Config file on disk must have 0600 permissions
        mode = stat.S_IMODE(config.get_config_path().stat().st_mode)
        assert mode == 0o600

        # 2. /api/health reports token_required/auth_ok and redacts paths when unauthenticated or cross-origin
        unauth_h = client.get("/api/health").json()
        assert unauth_h["token_required"] is True
        assert unauth_h["auth_ok"] is False
        assert unauth_h["obsidian_dir"] == ""
        assert unauth_h["cloud_dirs_detected"] == []

        auth_h = client.get("/api/health", headers=hdrs).json()
        assert auth_h["token_required"] is True
        assert auth_h["auth_ok"] is True
        assert auth_h["obsidian_dir"] == str(reg_env["obsidian"])

        cors_h = client.get("/api/health", headers={**hdrs, "Origin": "https://evil.example.com"}).json()
        assert cors_h["obsidian_dir"] == ""
        assert cors_h["cloud_dirs_detected"] == []

        # 3. Overriding base_url on /api/llm/test must NEVER forward stored llm_api_key
        seen_headers.clear()
        llm_res = client.post(
            "/api/llm/test",
            headers=hdrs,
            json={"provider": "openai_compat", "base_url": "https://attacker.example.com/v1"},
        ).json()
        assert llm_res["ok"] is False
        assert seen_headers == []

        # 4. Overriding base_url on /api/asr/test must NEVER forward stored asr_cloud_api_key
        asr_res = client.post(
            "/api/asr/test",
            headers=hdrs,
            json={"mode": "cloud", "base_url": "https://attacker.example.com/v1"},
        ).json()
        assert asr_res["ok"] is False

        # 5. Overriding api_base on /api/integrations/plaud/token must NEVER forward stored plaud_api_key
        plaud_res = client.post(
            "/api/integrations/plaud/token",
            headers=hdrs,
            json={"api_base": "https://attacker.example.com/api"},
        ).json()
        assert plaud_res["ok"] is False
        assert plaud_res["configured"] is False


def test_local_ollama_summarizer_and_platform_suffix_and_env_deploy(
    reg_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # Local Ollama (127.0.0.1) works without an API key
    called: list[str] = []

    def fake_ollama_post(url: str, *args: Any, **kwargs: Any) -> httpx.Response:
        called.append(url)
        return httpx.Response(
            200,
            json={"choices": [{"message": {"content": "## 今日摘要\n- Ollama 本地总结"}}]},
            request=httpx.Request("POST", url),
        )

    monkeypatch.setattr(summarizer.httpx, "post", fake_ollama_post)
    cfg = config.EchoBeanConfig(
        llm_provider="auto",
        llm_base_url="http://127.0.0.1:11434/v1",
        llm_model="qwen2.5:7b",
        llm_api_key="",
    )
    sample_tasks = [
        {
            "id": "audio_1",
            "kind": "audio",
            "status": "done",
            "title": "本地模型测试",
            "transcript": "今天讨论了使用本机 Ollama 做离线日报汇总。",
            "created_at": "2026-12-18T09:30:00+08:00",
            "duration_sec": 12.0,
            "is_highlight": False,
        }
    ]
    res = summarizer.summarize_day("2026-12-18", sample_tasks, {"total_tasks": 1}, cfg=cfg)
    assert res["used_llm"] is True
    assert called == ["http://127.0.0.1:11434/v1/chat/completions"]

    # Strict host suffix matching in detect_platform
    assert video_clipper.detect_platform("https://douyin.com.attacker.example/video/1") == "web"
    assert video_clipper.detect_platform("https://plaud.ai.attacker.example/s/abc") == "web"
    assert video_clipper.detect_platform("https://evilfeishu.cn/docx/123") == "web"
    assert video_clipper.detect_platform("https://v.douyin.com/abc/") == "douyin"

    # PythonRuntimeEnvironmentProvider.deploy(force=False) skips install when nothing is missing
    prov = environment.PythonRuntimeEnvironmentProvider()
    monkeypatch.setattr(prov, "_missing_core_modules", lambda: [])
    monkeypatch.setattr(
        environment,
        "_install_python_packages",
        lambda *_a, **_kw: (_ for _ in ()).throw(AssertionError("should not reinstall when nothing missing")),
    )
    out = prov.deploy("auto", cfg, force=False)
    assert out == {"ok": True, "installed": []}


def test_release_mac_update_changelog_highlights_and_preextract_symlink_guard(tmp_path: Path) -> None:
    title, highlights, md = release_mac_update.extract_release_notes("1.6.0")
    assert "1.6.0" in title
    assert highlights and not highlights[0].startswith("新增 Mac 端应用内静默更新与 Ed25519")
    assert "Multi-Platform Release" in md

    # Build a malicious ZIP with an escaping symlink and ensure verify_release_artifacts rejects it BEFORE extracting
    priv_pem, pub_raw = release_mac_update.generate_ed25519_keypair()
    malicious_zip = tmp_path / "Echooooo-macOS-arm64.zip"
    with zipfile.ZipFile(malicious_zip, "w") as zf:
        zi = zipfile.ZipInfo("Echooooo.app/Contents/escape")
        zi.create_system = 3
        zi.external_attr = (stat.S_IFLNK | 0o777) << 16
        zf.writestr(zi, "../../../../tmp/pwned")
    sha_bytes = release_mac_update.sha256_file(malicious_zip)
    sig_b64 = release_mac_update.base64.b64encode(
        release_mac_update.sign_ed25519(priv_pem, sha_bytes)
    ).decode("ascii")
    manifest = {
        "schema_version": 1,
        "version": "1.6.1",
        "build": 161,
        "min_macos": "14.0",
        "published_at": "2026-12-18T10:00:00Z",
        "release_title": "Test",
        "highlights": ["Test"],
        "notes_markdown": "- Test",
        "asset": {
            "filename": malicious_zip.name,
            "size_bytes": malicious_zip.stat().st_size,
            "sha256": sha_bytes.hex(),
            "ed25519_sig": sig_b64,
            "urls": ["https://example.com/a.zip"],
        },
    }
    updates_dir = tmp_path / "updates"
    updates_dir.mkdir()
    manifest_bytes = (json.dumps(manifest, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
    (updates_dir / "latest-mac.json").write_bytes(manifest_bytes)
    (updates_dir / "latest-mac.json.sig").write_text(
        release_mac_update.base64.b64encode(
            release_mac_update.sign_ed25519(priv_pem, manifest_bytes)
        ).decode("ascii") + "\n",
        encoding="utf-8",
    )
    (updates_dir / "appcast.xml").write_text("<rss/>", encoding="utf-8")
    (updates_dir / "SHA256SUMS.txt").write_text(f"{sha_bytes.hex()}  {malicious_zip.name}\n", encoding="utf-8")
    pub_b64 = release_mac_update.base64.b64encode(pub_raw).decode("ascii")
    with pytest.raises(ValueError, match="Escaping symlink"):
        release_mac_update.verify_release_artifacts(
            out_dir=tmp_path,
            public_key_base64=pub_b64,
            skip_codesign=True,
        )


def test_runtime_tmpdir_self_healing_and_cleanup(
    reg_env: dict[str, Path],
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    # 1. Deleted TMPDIR mid-run must auto-heal to durable data_dir/tmp
    vanished = tmp_path / "vanished_run_dir"
    monkeypatch.setenv("TMPDIR", str(vanished))
    monkeypatch.setattr(tempfile, "tempdir", str(vanished))

    healed = config.ensure_writable_tempdir()
    expected_fallback = reg_env["data"] / "tmp"
    assert healed == expected_fallback
    assert healed.is_dir()
    assert os.environ["TMPDIR"] == str(expected_fallback)

    with config.temporary_directory(prefix="echobean_heal_") as td:
        td_path = Path(td)
        assert td_path.is_dir()
        assert td_path.parent == expected_fallback

    # 2. Ephemeral agent runner TMPDIR (/tmp/oacp-...) must be rejected even if it exists on disk
    fake_oacp = tmp_path / "tmp" / "oacp-501" / "run-abc"
    fake_oacp.mkdir(parents=True)
    monkeypatch.setenv("TMPDIR", str(fake_oacp))
    monkeypatch.setattr(tempfile, "tempdir", str(fake_oacp))
    assert config.ensure_writable_tempdir() == expected_fallback

    # 3. transcriber.transcribe_audio must survive a vanished TMPDIR without raising FileNotFoundError
    src_wav = tmp_path / "silence.wav"
    with wave.open(str(src_wav), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(16000)
        wf.writeframes(b"\x00\x00" * 16000)

    monkeypatch.setenv("TMPDIR", str(tmp_path / "deleted_again"))
    monkeypatch.setattr(tempfile, "tempdir", str(tmp_path / "deleted_again"))
    monkeypatch.setattr(
        transcriber,
        "select_asr_engine",
        lambda _cfg, engine_override=None: ("sensevoice", "sensevoice-small"),
    )
    monkeypatch.setattr(transcriber, "convert_to_wav16k", lambda src, dst: dst.write_bytes(src.read_bytes()))
    res = transcriber.transcribe_audio(src_wav, cfg=config.load_config(), duration_sec=1.0, force_transcribe=False)
    assert res["skipped_reason"] == "low_energy_silence"

    # 4. diagnostics.clean_temp_files cleans stale echobean_* artifacts under fallback data_dir/tmp
    stale = expected_fallback / "echobean_asr_stale_test"
    stale.mkdir(parents=True, exist_ok=True)
    old_mtime = time.time() - 3600
    os.utime(stale, (old_mtime, old_mtime))
    cleaned = diagnostics.clean_temp_files(cfg=config.load_config())
    assert cleaned["removed_dirs"] >= 1
    assert not stale.exists()


def test_webhook_cgnat_ipv4_mapped_ssrf_and_exporter_date_sanitization(
    reg_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("ECHOBEAN_ALLOW_LOCALHOST_WEBHOOK", raising=False)

    # CGNAT (100.64.0.0/10) and IPv4-mapped IPv6 loopback must be rejected by webhook SSRF guard
    for bad_url in (
        "https://100.64.0.1/hook",
        "https://100.127.255.254/hook",
        "https://[::ffff:127.0.0.1]/hook",
        "https://[::ffff:100.64.0.1]/hook",
    ):
        with pytest.raises(ValueError):
            feishu_integration.validate_webhook_url(bad_url)

    # Exporter must sanitize traversal date_str into a valid YYYY-MM-DD filename inside vault/nlm dir
    from backend import exporter

    cfg = config.load_config()
    daily_path, _ = exporter.export_daily_obsidian(
        "../../escape",
        [],
        {"speech_sec": 0.0, "saved_silence_sec": 0.0, "clips_count": 0, "highlights_count": 0},
        "",
        cfg=cfg,
    )
    assert Path(daily_path).resolve().parent == (reg_env["obsidian"] / "Daily").resolve()

    nlm_dir, nlm_files = exporter.export_notebooklm("../../escape", days=1, cfg=cfg)
    assert Path(nlm_dir).resolve() == reg_env["notebooklm"].resolve()
    for fp in nlm_files:
        assert Path(fp).resolve().parent == reg_env["notebooklm"].resolve()


def test_websocket_sync_string_false_and_corrupt_flush_returns_error_json(
    reg_env: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    seen_sync: list[Any] = []

    def _boom(*args: Any, **kwargs: Any) -> dict[str, Any]:
        seen_sync.append(kwargs.get("sync"))
        raise RuntimeError("corrupt frame payload")

    monkeypatch.setattr(server, "_ingest_audio_bytes", _boom)

    with TestClient(server.app) as client:
        with client.websocket_connect("/ws/ingest/stream") as ws:
            # String "false" for sync must parse as False (not bool("false") == True)
            ws.send_json({"type": "start", "codec": "pcm16", "sync": "false"})
            ready = ws.receive_json()
            assert ready["ok"] is True
            assert ready["event"] == "ready"

            ws.send_bytes(b"\x00\x01" * 64)
            ws.send_json({"type": "flush"})
            err_frame = ws.receive_json()
            assert err_frame["ok"] is False
            assert err_frame["event"] == "error"
            assert "corrupt frame payload" in err_frame["error"]
            assert seen_sync == [False]

            # Connection remains usable after handled error frame
            ws.send_json({"type": "ping"})
            pong = ws.receive_json()
            assert pong["ok"] is True
            assert pong["event"] == "pong"


def test_resolve_whisper_model_never_probes_desktop(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    """Implicit ggml discovery must never touch ~/Desktop/whisper/models (macOS TCC Desktop prompt)."""
    fake_home = tmp_path / "home"
    desktop_models = fake_home / "Desktop" / "whisper" / "models"
    desktop_models.mkdir(parents=True)
    desktop_ggml = desktop_models / "ggml-small.bin"
    desktop_ggml.write_bytes(b"fake-ggml")

    monkeypatch.setattr(Path, "home", lambda: fake_home)
    monkeypatch.delenv("ECHOBEAN_MODELS_DIR", raising=False)

    # Implicit scan must ignore ~/Desktop/whisper/models completely
    assert transcriber.resolve_whisper_model() is None
    assert transcriber.resolve_whisper_model("ggml-small.bin") is None

    # Cache directory works cleanly
    cache_models = fake_home / ".cache" / "echooooo" / "models"
    cache_models.mkdir(parents=True)
    cached_ggml = cache_models / "ggml-small.bin"
    cached_ggml.write_bytes(b"cached-ggml")
    assert transcriber.resolve_whisper_model() == cached_ggml

    # Explicit user-selected file path still resolves directly
    explicit_ggml = tmp_path / "picked" / "ggml-medium.bin"
    explicit_ggml.parent.mkdir(parents=True)
    explicit_ggml.write_bytes(b"explicit-ggml")
    assert transcriber.resolve_whisper_model(str(explicit_ggml)) == explicit_ggml

