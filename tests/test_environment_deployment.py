"""Tests for extensible environment detection and in-app deployment interfaces."""

from __future__ import annotations

import sys
from pathlib import Path
from typing import Any, Callable

import pytest
from fastapi.testclient import TestClient

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from backend import diagnostics, environment, event_bus, server, storage  # noqa: E402
from backend.config import EchoBeanConfig  # noqa: E402


@pytest.fixture()
def env_test_sandbox(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> dict[str, Path]:
    data_dir = tmp_path / "data"
    obsidian_dir = tmp_path / "ObsidianVault" / "Echooooo"
    data_dir.mkdir(parents=True)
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
    diagnostics.invalidate_local_llm_cache()
    event_bus.event_bus.reset()
    with environment._DEPLOY_LOCK:
        environment._DEPLOY_STATES.clear()
        environment._DEPLOY_THREADS.clear()
    return {"tmp": tmp_path, "data": data_dir, "obsidian": obsidian_dir}


def test_health_exposes_cors_pna_and_runtime_mode(env_test_sandbox: dict[str, Path]) -> None:
    del env_test_sandbox
    with TestClient(server.app) as client:
        opt = client.options("/api/health")
        assert opt.status_code == 204
        assert opt.headers.get("access-control-allow-origin") == "*"
        assert opt.headers.get("access-control-allow-private-network") == "true"

        res = client.get("/api/health")
        assert res.status_code == 200
        assert res.headers.get("access-control-allow-origin") == "*"
        assert res.headers.get("access-control-allow-private-network") == "true"
        body = res.json()
        assert body["runtime_mode"] in ("bundled", "source")


def test_environment_status_and_obsidian_deploy_sync(env_test_sandbox: dict[str, Path]) -> None:
    with TestClient(server.app) as client:
        cfg_res = client.post(
            "/api/config",
            json={
                "obsidian_vault_dir": str(env_test_sandbox["obsidian"]),
                "llm_provider": "offline",
                "auto_summarize_enabled": False,
                "watch_folder_enabled": False,
            },
        )
        assert cfg_res.status_code == 200

        st_res = client.get("/api/environment/status")
        assert st_res.status_code == 200
        st = st_res.json()
        assert st["ok"] is True
        ids = {item["id"] for item in st["items"]}
        assert {"sensevoice_model", "ffmpeg", "yt_dlp", "local_llm", "rclone", "obsidian_vault"}.issubset(ids)

        obs_before = next(i for i in st["items"] if i["id"] == "obsidian_vault")
        assert obs_before["status"] == "missing"

        dep_res = client.post(
            "/api/environment/deploy",
            json={"target": "obsidian_vault", "method": "init_directory", "sync": True},
        )
        assert dep_res.status_code == 200
        dep = dep_res.json()
        assert dep["ok"] is True
        assert (env_test_sandbox["obsidian"] / "Daily").is_dir()
        assert (env_test_sandbox["obsidian"] / "Clips").is_dir()
        assert (env_test_sandbox["obsidian"] / "Sources").is_dir()

        obs_after = next(i for i in dep["environment"]["items"] if i["id"] == "obsidian_vault")
        assert obs_after["status"] == "ready"


def test_custom_environment_provider_registration_and_unknown_target(
    env_test_sandbox: dict[str, Path],
) -> None:
    del env_test_sandbox

    class _DummyCustomProvider:
        provider_id = "custom_plugin_probe"
        name = "Custom Test Plugin"
        category = "core"
        required = False

        def __init__(self) -> None:
            self.deployed = False

        def inspect(self, cfg: EchoBeanConfig) -> dict[str, Any]:
            del cfg
            return environment._normalize_item(
                provider_id=self.provider_id,
                name=self.name,
                category=self.category,
                required=self.required,
                status="ready" if self.deployed else "missing",
                detail="ok" if self.deployed else "missing",
                deploy_methods=[
                    environment.DeployMethodSpec(
                        method="auto",
                        label="Install custom",
                        description="test",
                        automated=True,
                    )
                ],
            )

        def deploy(
            self,
            method: str,
            cfg: EchoBeanConfig,
            *,
            force: bool = False,
            progress_cb: Callable[[float, str], None] | None = None,
        ) -> dict[str, Any]:
            del method, cfg, force
            if progress_cb:
                progress_cb(50.0, "installing")
            self.deployed = True
            return {"ok": True}

    custom = _DummyCustomProvider()
    environment.register_environment_provider(custom)
    try:
        with TestClient(server.app) as client:
            bad = client.post("/api/environment/deploy", json={"target": "nonexistent_target", "sync": True})
            assert bad.status_code == 200
            assert bad.json()["ok"] is False

            res = client.post(
                "/api/environment/providers/custom_plugin_probe/deploy",
                json={"method": "auto", "sync": True},
            )
            assert res.status_code == 200
            payload = res.json()
            assert payload["ok"] is True
            matched = next(i for i in payload["environment"]["items"] if i["id"] == "custom_plugin_probe")
            assert matched["status"] == "ready"
    finally:
        assert environment.unregister_environment_provider("custom_plugin_probe") is True


def test_diagnostics_exposes_deploy_actions_for_missing_ffmpeg_and_yt_dlp(
    env_test_sandbox: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    del env_test_sandbox
    monkeypatch.setattr(environment, "_find_brew", lambda: "/opt/homebrew/bin/brew")
    monkeypatch.setattr(environment.video_clip, "get_yt_dlp_mode", lambda: "none")
    monkeypatch.setattr(environment.transcriber, "find_binary", lambda name, extra=(): None)
    monkeypatch.setattr(
        diagnostics.asr,
        "get_asr_status",
        lambda cfg: {"asr_engine": "sensevoice", "asr_model": "", "asr_ready": False, "ffmpeg_ready": False},
    )
    monkeypatch.setattr(diagnostics.video_clip, "get_yt_dlp_mode", lambda: "none")

    diag = diagnostics.collect_diagnostics()
    by_code = {c["code"]: c for c in diag["checks"]}
    assert by_code["ffmpeg"]["repair_action"] == "deploy_ffmpeg"
    assert by_code["yt_dlp_mode"]["repair_action"] == "deploy_yt_dlp"


def test_preflight_route_python_runtime_mirrors_and_action_types(
    env_test_sandbox: dict[str, Path],
) -> None:
    with TestClient(server.app) as client:
        client.post(
            "/api/config",
            json={
                "obsidian_vault_dir": str(env_test_sandbox["obsidian"]),
                "llm_provider": "offline",
                "auto_summarize_enabled": False,
                "watch_folder_enabled": False,
            },
        )
        res = client.get("/api/environment/preflight")
        assert res.status_code == 200
        body = res.json()
        assert body["ok"] is True
        by_id = {it["id"]: it for it in body["items"]}
        assert {
            "python_runtime",
            "sensevoice_model",
            "ffmpeg",
            "yt_dlp",
            "local_llm",
            "rclone",
            "obsidian_vault",
        }.issubset(by_id.keys())

        sv_method = by_id["sensevoice_model"]["deploy_methods"][0]
        assert sv_method["action_type"] == "in_app_download"
        assert any("hf-mirror.com" in u for u in sv_method["mirror_urls"])
        assert any("huggingface.co" in u for u in sv_method["mirror_urls"])

        obs_method = by_id["obsidian_vault"]["deploy_methods"][0]
        assert obs_method["action_type"] == "create_dir"

        py_item = by_id["python_runtime"]
        assert py_item["required"] is True
        assert py_item["category"] == "core"


def test_deploy_component_route_jobs_sse_and_deploy_missing_batch(
    env_test_sandbox: dict[str, Path],
) -> None:
    del env_test_sandbox
    state = {"auto_done": False}

    auto_hook = environment.CallableEnvironmentProvider(
        provider_id="custom_auto_hook",
        name="Custom Auto Hook",
        category="core",
        required=True,
        inspect_fn=lambda _cfg: environment.EnvironmentCheckItem(
            id="custom_auto_hook",
            name="Custom Auto Hook",
            category="core",
            required=True,
            status="ready" if state["auto_done"] else "missing",
            detail="ready" if state["auto_done"] else "needs deploy",
            deploy_methods=(
                environment.DeployActionSpec(
                    method="run_hook",
                    label="Run Custom Hook",
                    description="Executes custom hook",
                    automated=True,
                    action_type="custom_hook",
                ),
            ),
        ).to_dict(),
        deploy_fn=lambda method, cfg, force=False, progress_cb=None: (
            progress_cb(60.0, "running hook") if progress_cb else None,
            state.__setitem__("auto_done", True),
            {"ok": True, "method": method},
        )[-1],
    )
    manual_only = environment.CallableEnvironmentProvider(
        provider_id="custom_manual_only",
        name="Custom Manual Only",
        category="core",
        required=True,
        inspect_fn=lambda _cfg: environment.EnvironmentCheckItem(
            id="custom_manual_only",
            name="Custom Manual Only",
            category="core",
            required=True,
            status="missing",
            detail="manual install needed",
            deploy_methods=(
                environment.DeployActionSpec(
                    method="manual",
                    label="Download",
                    description="manual",
                    automated=False,
                    action_type="open_external",
                    download_url="https://example.com/download",
                ),
            ),
        ).to_dict(),
        deploy_fn=lambda *_args, **_kwargs: (_ for _ in ()).throw(RuntimeError("manual only")),
    )

    environment.register_environment_deployer(auto_hook)
    environment.register_environment_deployer(manual_only)
    try:
        with TestClient(server.app) as client:
            event_bus.event_bus.reset()

            # 1. Batch deploy-missing targeting custom hooks: deploys auto_hook, skips manual_only
            batch_res = client.post(
                "/api/environment/deploy-missing",
                json={"targets": ["custom_auto_hook", "custom_manual_only"], "sync": True},
            )
            assert batch_res.status_code == 200
            batch = batch_res.json()
            assert batch["ok"] is True
            assert batch["targets"] == ["custom_auto_hook"]
            assert any(s["id"] == "custom_manual_only" for s in batch["skipped"])
            assert state["auto_done"] is True

            # Verify SSE progress & done events were published
            recent = event_bus.event_bus.recent_events(limit=20)
            ev_types = [ev["type"] for ev in recent if ev["data"].get("target") == "custom_auto_hook"]
            assert "environment.deploy.progress" in ev_types
            assert "environment.deploy.done" in ev_types

            # Verify jobs endpoints report completion
            jobs_all = client.get("/api/environment/jobs").json()
            assert jobs_all["ok"] is True
            assert jobs_all["jobs"]["custom_auto_hook"]["progress_pct"] == 100.0

            job_one = client.get("/api/environment/jobs/custom_auto_hook").json()
            assert job_one["ok"] is True
            assert job_one["job"]["deploying"] is False
            assert job_one["job"]["progress_pct"] == 100.0

            # 2. Canonical path-param route POST /api/environment/deploy/{component_id}
            state["auto_done"] = False
            single_res = client.post(
                "/api/environment/deploy/custom_auto_hook",
                json={"method": "run_hook", "sync": True},
            )
            assert single_res.status_code == 200
            assert single_res.json()["ok"] is True
            assert state["auto_done"] is True
    finally:
        environment.unregister_environment_deployer("custom_auto_hook")
        environment.unregister_environment_deployer("custom_manual_only")


def test_python_package_installer_falls_back_to_cn_pypi_mirror(
    env_test_sandbox: dict[str, Path],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    del env_test_sandbox
    calls: list[list[str]] = []

    def _fake_run(cmd: list[str], *, timeout_sec: float = 300.0) -> tuple[int, str]:
        del timeout_sec
        calls.append(cmd)
        if "-i" in cmd:
            return 0, "ok"
        return 1, "timeout"

    monkeypatch.setattr(environment.models_manager, "get_runtime_mode", lambda: "source")
    monkeypatch.setattr(environment, "_find_uv", lambda: None)
    monkeypatch.setattr(environment, "_has_pip", lambda: True)
    monkeypatch.setattr(environment, "_run_install_command", _fake_run)

    environment._install_python_packages(["yt-dlp"])
    assert len(calls) == 2
    assert environment.CN_PYPI_MIRROR in calls[1]
