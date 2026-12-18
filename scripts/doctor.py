#!/usr/bin/env python3
"""Environment & quickstart healthcheck for Echooooo (`make doctor`).

Uses Python stdlib only at startup so contributors can run it before installing
backend dependencies.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import platform
import shutil
import socket
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent

REQUIRED_PYTHON_MODULES: tuple[tuple[str, str], ...] = (
    ("fastapi", "fastapi"),
    ("uvicorn", "uvicorn"),
    ("httpx", "httpx"),
    ("numpy", "numpy"),
    ("pydantic", "pydantic"),
    ("multipart", "python-multipart"),
    ("websockets", "websockets"),
)

OPTIONAL_PYTHON_MODULES: tuple[tuple[str, str], ...] = (
    ("sherpa_onnx", "sherpa-onnx (local SenseVoice ASR)"),
    ("onnxruntime", "onnxruntime (local ONNX runtime)"),
    ("yt_dlp", "yt-dlp (video/podcast clipping)"),
    ("pytest", "pytest (test suite)"),
)


def _check_python_version() -> dict[str, Any]:
    ver = sys.version_info
    ok = (ver.major, ver.minor) >= (3, 10)
    return {
        "name": "python",
        "status": "pass" if ok else "fail",
        "detail": f"{ver.major}.{ver.minor}.{ver.micro} ({sys.executable})",
        "hint": "" if ok else "Install Python 3.10+ (3.12 recommended).",
    }


def _check_modules(modules: tuple[tuple[str, str], ...], *, required: bool) -> dict[str, Any]:
    missing: list[str] = []
    present: list[str] = []
    for mod_name, label in modules:
        if importlib.util.find_spec(mod_name) is not None:
            present.append(mod_name)
        else:
            missing.append(label)
    if not missing:
        status = "pass"
        detail = f"{len(present)}/{len(modules)} installed"
        hint = ""
    else:
        status = "fail" if required else "warn"
        detail = f"missing: {', '.join(missing)}"
        hint = "Run: python3 -m pip install -r backend/requirements.txt"
    return {
        "name": "python_deps_core" if required else "python_deps_optional",
        "status": status,
        "detail": detail,
        "hint": hint,
    }


def _check_binary(name: str, extra_paths: tuple[str, ...] = (), *, required: bool = False, hint: str = "") -> dict[str, Any]:
    found = shutil.which(name)
    if not found:
        for cand in extra_paths:
            if os.path.isfile(cand) and os.access(cand, os.X_OK):
                found = cand
                break
    if found:
        return {"name": name, "status": "pass", "detail": found, "hint": ""}
    return {
        "name": name,
        "status": "fail" if required else "warn",
        "detail": "not found in PATH",
        "hint": hint,
    }


def _check_tempdir() -> dict[str, Any]:
    try:
        with tempfile.TemporaryDirectory(prefix="echobean_doctor_") as td:
            probe = Path(td) / "probe"
            probe.write_text("ok", encoding="utf-8")
            assert probe.read_text(encoding="utf-8") == "ok"
        return {
            "name": "tempdir",
            "status": "pass",
            "detail": tempfile.gettempdir(),
            "hint": "",
        }
    except Exception as exc:
        return {
            "name": "tempdir",
            "status": "fail",
            "detail": f"unwritable ({exc})",
            "hint": "Export TMPDIR=/tmp before launching.",
        }


def _check_config_templates() -> dict[str, Any]:
    cfg_example = REPO_ROOT / "config.example.json"
    env_example = REPO_ROOT / ".env.example"
    issues: list[str] = []
    if not cfg_example.is_file():
        issues.append("config.example.json missing")
    else:
        try:
            json.loads(cfg_example.read_text(encoding="utf-8"))
        except Exception as exc:
            issues.append(f"config.example.json invalid JSON ({exc})")
    if not env_example.is_file():
        issues.append(".env.example missing")
    if issues:
        return {
            "name": "config_templates",
            "status": "fail",
            "detail": "; ".join(issues),
            "hint": "Restore config.example.json and .env.example from the repository.",
        }
    return {
        "name": "config_templates",
        "status": "pass",
        "detail": "config.example.json (valid JSON) + .env.example present",
        "hint": "",
    }


def _check_sensevoice_model() -> dict[str, Any]:
    candidates: list[Path] = []
    env_models = os.environ.get("ECHOBEAN_MODELS_DIR", "").strip()
    if env_models:
        candidates.append(Path(env_models).expanduser() / "sensevoice-small")
    else:
        candidates.append(Path.home() / ".cache" / "echooooo" / "models" / "sensevoice-small")
        candidates.append(Path.home() / ".cache" / "echobean" / "models" / "sensevoice-small")

    for model_dir in candidates:
        tokens = model_dir / "tokens.txt"
        model_int8 = model_dir / "model.int8.onnx"
        model_fp32 = model_dir / "model.onnx"
        model_file = model_int8 if model_int8.is_file() else (model_fp32 if model_fp32.is_file() else None)
        if tokens.is_file() and model_file is not None and model_file.stat().st_size > 0:
            size_mb = round((tokens.stat().st_size + model_file.stat().st_size) / (1024 * 1024), 1)
            return {
                "name": "sensevoice_model",
                "status": "pass",
                "detail": f"ready ({size_mb} MB at {model_dir})",
                "hint": "",
            }
    return {
        "name": "sensevoice_model",
        "status": "warn",
        "detail": "not downloaded yet (~228.5 MB)",
        "hint": "Download in-app or POST /api/models/download after starting the backend.",
    }


def _check_backend_port(port: int) -> dict[str, Any]:
    url = f"http://127.0.0.1:{port}/api/health"
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(url, timeout=3.0) as resp:
            body = json.loads(resp.read().decode("utf-8", errors="replace"))
        if isinstance(body, dict) and body.get("service") == "echobean-backend":
            return {
                "name": "backend_service",
                "status": "pass",
                "detail": f"running on 127.0.0.1:{port} (v{body.get('version', '?')}, asr={body.get('asr_engine', '?')})",
                "hint": "",
            }
    except (urllib.error.URLError, TimeoutError, OSError, json.JSONDecodeError):
        pass

    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(0.5)
        in_use = sock.connect_ex(("127.0.0.1", port)) == 0
    if in_use:
        return {
            "name": "backend_service",
            "status": "warn",
            "detail": f"port {port} is in use by another process",
            "hint": f"Set ECHOBEAN_PORT={port + 1} or stop the process using port {port}.",
        }
    return {
        "name": "backend_service",
        "status": "pass",
        "detail": f"port {port} is free (start with: python3 -m backend)",
        "hint": "",
    }


def run_doctor(*, port: int = 8765, strict: bool = False) -> dict[str, Any]:
    checks: list[dict[str, Any]] = [
        _check_python_version(),
        _check_modules(REQUIRED_PYTHON_MODULES, required=True),
        _check_modules(OPTIONAL_PYTHON_MODULES, required=False),
        _check_binary(
            "ffmpeg",
            ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"),
            required=strict,
            hint="Install ffmpeg (`brew install ffmpeg` on macOS, `apt-get install ffmpeg` on Debian/Ubuntu).",
        ),
        _check_tempdir(),
        _check_config_templates(),
        _check_sensevoice_model(),
        _check_backend_port(port),
    ]

    if platform.system() == "Darwin":
        checks.append(
            _check_binary(
                "swift",
                ("/usr/bin/swift",),
                required=False,
                hint="Install Xcode Command Line Tools (`xcode-select --install`) to build Echooooo.app.",
            )
        )
    checks.append(
        _check_binary(
            "cc",
            ("/usr/bin/cc",),
            required=False,
            hint="Install clang/gcc to run pure-C FoloToy firmware host tests.",
        )
    )

    fail_count = sum(1 for c in checks if c["status"] == "fail")
    warn_count = sum(1 for c in checks if c["status"] == "warn")
    ok = fail_count == 0 and (not strict or warn_count == 0)
    return {
        "ok": ok,
        "platform": f"{platform.system().lower()}-{platform.machine().lower()}",
        "repo_root": str(REPO_ROOT),
        "fail_count": fail_count,
        "warn_count": warn_count,
        "checks": checks,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Check local environment readiness for Echooooo.")
    parser.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("ECHOBEAN_PORT", "8765") or "8765"),
        help="Backend port to probe (default: ECHOBEAN_PORT or 8765).",
    )
    parser.add_argument("--strict", action="store_true", help="Treat warnings as failures.")
    parser.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON output.")
    args = parser.parse_args(argv)

    report = run_doctor(port=args.port, strict=args.strict)
    if args.as_json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print(f"Echooooo Doctor ({report['platform']})")
        for item in report["checks"]:
            tag = item["status"].upper().ljust(4)
            print(f"  [{tag}] {item['name']}: {item['detail']}")
            if item["hint"]:
                print(f"         -> {item['hint']}")
        print(
            f"\nSummary: {'OK' if report['ok'] else 'ISSUES FOUND'} "
            f"({report['fail_count']} failed, {report['warn_count']} warnings)"
        )
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
