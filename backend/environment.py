"""Extensible environment detection & in-app deployment registry for Echooooo.

Provides a unified ``EnvironmentProvider`` protocol and registry so every local
runtime dependency (ASR models, FFmpeg, yt-dlp, local LLMs, rclone, Obsidian
vault directories, or future custom plugins) exposes uniform readiness status,
supported automated/manual deployment methods, and live progress tracking.
"""

from __future__ import annotations

import importlib.util
import os
import platform
import shutil
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Protocol, runtime_checkable

from backend import __version__, event_bus, google_drive_sync, models_manager, storage, transcriber, video_clip
from backend.config import EchoBeanConfig, get_data_dir, load_config, resolve_path

CN_PYPI_MIRROR = "https://pypi.tuna.tsinghua.edu.cn/simple"
GLOBAL_PYPI_URL = "https://pypi.org/simple"
CORE_PYTHON_MODULES: tuple[str, ...] = (
    "fastapi",
    "uvicorn",
    "httpx",
    "sherpa_onnx",
    "onnxruntime",
    "pydantic",
    "websockets",
)
VALID_ACTION_TYPES: tuple[str, ...] = (
    "in_app_download",
    "auto_deploy",
    "create_dir",
    "open_external",
    "custom_hook",
)


@dataclass(frozen=True)
class DeployMethodSpec:
    """Describes one way an environment dependency can be deployed or acquired."""

    method: str
    label: str
    description: str
    automated: bool = True
    action_type: str = "auto_deploy"
    command: str = ""
    download_url: str = ""
    mirror_urls: tuple[str, ...] = ()
    size_mb: float | None = None

    def to_dict(self) -> dict[str, Any]:
        return {
            "method": self.method,
            "label": self.label,
            "description": self.description,
            "automated": self.automated,
            "action_type": self.action_type,
            "command": self.command,
            "download_url": self.download_url,
            "mirror_urls": list(self.mirror_urls),
            "size_mb": self.size_mb,
        }


DeployActionSpec = DeployMethodSpec


@dataclass(frozen=True)
class EnvironmentCheckItem:
    """Typed view of a normalized environment check item."""

    id: str
    name: str
    category: str
    required: bool
    status: str
    detail: str
    path: str | None = None
    version: str | None = None
    deploy_methods: tuple[DeployMethodSpec, ...] = ()
    recommended_method: str | None = None
    deploy_state: dict[str, Any] | None = None

    def to_dict(self) -> dict[str, Any]:
        return normalize_environment_item(
            provider_id=self.id,
            name=self.name,
            category=self.category,
            required=self.required,
            status=self.status,
            detail=self.detail,
            path=self.path,
            version=self.version,
            deploy_methods=list(self.deploy_methods),
            recommended_method=self.recommended_method,
            deploy_state=self.deploy_state,
        )


@runtime_checkable
class EnvironmentProvider(Protocol):
    """Plugin interface for detecting and deploying a local environment dependency."""

    provider_id: str
    name: str
    category: str
    required: bool

    def inspect(self, cfg: EchoBeanConfig) -> dict[str, Any]:
        """Inspect current availability and return a normalized status dict."""

    def deploy(
        self,
        method: str,
        cfg: EchoBeanConfig,
        *,
        force: bool = False,
        progress_cb: Callable[[float, str], None] | None = None,
    ) -> dict[str, Any]:
        """Execute automated deployment for ``method`` and return result metadata."""


@dataclass
class _DeployJobState:
    deploying: bool = False
    progress_pct: float = 0.0
    method: str = ""
    message: str = ""
    error: str = ""
    updated_at: float = field(default_factory=time.monotonic)

    def to_dict(self) -> dict[str, Any]:
        return {
            "deploying": self.deploying,
            "progress_pct": round(float(self.progress_pct), 1),
            "method": self.method,
            "message": self.message,
            "error": self.error,
        }


_REGISTRY_LOCK = threading.RLock()
_PROVIDERS: dict[str, EnvironmentProvider] = {}
_DEPLOY_LOCK = threading.RLock()
_DEPLOY_STATES: dict[str, _DeployJobState] = {}
_DEPLOY_THREADS: dict[str, threading.Thread] = {}


def register_environment_provider(provider: EnvironmentProvider) -> None:
    """Register (or replace) an EnvironmentProvider in the global registry."""
    pid = str(getattr(provider, "provider_id", "") or "").strip()
    if not pid:
        raise ValueError("EnvironmentProvider must define a non-empty provider_id")
    with _REGISTRY_LOCK:
        _PROVIDERS[pid] = provider


def unregister_environment_provider(provider_id: str) -> bool:
    """Remove a registered provider by id. Returns True if removed."""
    pid = (provider_id or "").strip()
    with _REGISTRY_LOCK:
        return _PROVIDERS.pop(pid, None) is not None


def list_environment_providers() -> list[EnvironmentProvider]:
    """Return all currently registered EnvironmentProviders in registration order."""
    with _REGISTRY_LOCK:
        return list(_PROVIDERS.values())


def get_environment_provider(provider_id: str) -> EnvironmentProvider | None:
    with _REGISTRY_LOCK:
        return _PROVIDERS.get((provider_id or "").strip())


# Ergonomic aliases for plugin authors and external deployers
register_environment_deployer = register_environment_provider
unregister_environment_deployer = unregister_environment_provider
list_environment_deployers = list_environment_providers
get_environment_deployer = get_environment_provider


class CallableEnvironmentProvider:
    """Lightweight custom-hook deployer built from plain inspect/deploy callables."""

    def __init__(
        self,
        *,
        provider_id: str,
        name: str,
        category: str = "custom",
        required: bool = False,
        inspect_fn: Callable[[EchoBeanConfig], dict[str, Any]],
        deploy_fn: Callable[..., dict[str, Any]],
    ) -> None:
        self.provider_id = provider_id
        self.name = name
        self.category = category
        self.required = required
        self._inspect_fn = inspect_fn
        self._deploy_fn = deploy_fn

    def inspect(self, cfg: EchoBeanConfig) -> dict[str, Any]:
        return self._inspect_fn(cfg)

    def deploy(
        self,
        method: str,
        cfg: EchoBeanConfig,
        *,
        force: bool = False,
        progress_cb: Callable[[float, str], None] | None = None,
    ) -> dict[str, Any]:
        return self._deploy_fn(method, cfg, force=force, progress_cb=progress_cb)


def _find_brew() -> str | None:
    return transcriber.find_binary("brew", ("/opt/homebrew/bin/brew", "/usr/local/bin/brew"))


def _find_uv() -> str | None:
    home_uv = str(Path.home() / ".local" / "bin" / "uv")
    return transcriber.find_binary("uv", (home_uv, "/opt/homebrew/bin/uv", "/usr/local/bin/uv"))


def _has_pip() -> bool:
    if models_manager.get_runtime_mode() == "bundled":
        return False
    return importlib.util.find_spec("pip") is not None


def detect_package_managers() -> dict[str, Any]:
    """Probe available local package managers and host runtime metadata."""
    brew_bin = _find_brew()
    uv_bin = _find_uv()
    pip_ok = _has_pip()
    return {
        "brew": bool(brew_bin),
        "brew_path": brew_bin or "",
        "uv": bool(uv_bin),
        "uv_path": uv_bin or "",
        "pip": pip_ok,
        "python_executable": sys.executable if models_manager.get_runtime_mode() != "bundled" else "",
        "runtime_mode": models_manager.get_runtime_mode(),
        "platform": f"{platform.system().lower()}-{platform.machine().lower()}",
    }


def _run_install_command(cmd: list[str], *, timeout_sec: float = 300.0) -> tuple[int, str]:
    """Run a non-interactive installation command and return (returncode, sanitized_tail)."""
    env = os.environ.copy()
    env.setdefault("HOMEBREW_NO_AUTO_UPDATE", "1")
    env.setdefault("PIP_DISABLE_PIP_VERSION_CHECK", "1")
    proc = subprocess.run(
        cmd,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=timeout_sec,
        env=env,
        check=False,
    )
    combined = ((proc.stdout or "") + "\n" + (proc.stderr or "")).strip()
    tail = "\n".join(combined.splitlines()[-8:])[-600:] if combined else ""
    return proc.returncode, tail


def _install_python_packages(packages: list[str], *, progress_cb: Callable[[float, str], None] | None = None) -> None:
    if models_manager.get_runtime_mode() == "bundled":
        raise RuntimeError("当前运行在独立打包模式下，无法直接修改内置 Python 运行时")
    uv_bin = _find_uv()
    if uv_bin:
        base_cmd = [uv_bin, "pip", "install", "--python", sys.executable]
    elif _has_pip():
        base_cmd = [sys.executable, "-m", "pip", "install", "--upgrade"]
    else:
        raise RuntimeError("当前 Python 环境缺少 uv 与 pip，无法自动安装依赖包")

    if progress_cb:
        progress_cb(30.0, f"正在安装 {', '.join(packages)}…")
    code, tail = _run_install_command([*base_cmd, *packages], timeout_sec=300.0)
    if code != 0:
        if progress_cb:
            progress_cb(58.0, f"默认源较慢，正在切换国内 PyPI 镜像重试安装 {', '.join(packages)}…")
        code, tail = _run_install_command(
            [*base_cmd, "-i", CN_PYPI_MIRROR, *packages],
            timeout_sec=300.0,
        )
    if code != 0:
        raise RuntimeError(f"安装失败 (exit {code})：{tail or '请检查网络连接或源配置'}")
    importlib.invalidate_caches()


def _install_via_homebrew(formula: str, *, progress_cb: Callable[[float, str], None] | None = None) -> None:
    brew_bin = _find_brew()
    if not brew_bin:
        raise RuntimeError(f"未检测到 Homebrew，请先安装 Homebrew 或手动执行 brew install {formula}")
    if progress_cb:
        progress_cb(35.0, f"正在通过 Homebrew 安装 {formula}…")
    code, tail = _run_install_command([brew_bin, "install", formula], timeout_sec=600.0)
    if code != 0:
        raise RuntimeError(f"Homebrew 安装 {formula} 失败 (exit {code})：{tail or '请检查网络'}")


def _link_runtime_binary(src_path: str, name: str) -> str:
    """Expose a downloaded/package-provided binary inside data_dir/runtime/bin/."""
    src = Path(src_path)
    bin_dir = get_data_dir() / "runtime" / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    dest = bin_dir / name
    if dest.exists() or dest.is_symlink():
        dest.unlink()
    try:
        dest.symlink_to(src)
    except OSError:
        shutil.copy2(src, dest)
        dest.chmod(0o755)
    return str(dest)


def normalize_environment_item(
    *,
    provider_id: str,
    name: str,
    category: str,
    required: bool,
    status: str,
    detail: str,
    path: str | None = None,
    version: str | None = None,
    deploy_methods: list[DeployMethodSpec] | None = None,
    recommended_method: str | None = None,
    deploy_state: dict[str, Any] | None = None,
) -> dict[str, Any]:
    methods = [m.to_dict() for m in (deploy_methods or [])]
    if recommended_method is None:
        auto_first = next((m["method"] for m in methods if m.get("automated")), None)
        recommended_method = auto_first or (methods[0]["method"] if methods else None)
    return {
        "id": provider_id,
        "name": name,
        "category": category,
        "required": required,
        "status": status,
        "detail": detail,
        "path": path,
        "version": version,
        "deploy_methods": methods,
        "recommended_method": recommended_method,
        "deploy_state": deploy_state or _DeployJobState().to_dict(),
    }


_normalize_item = normalize_environment_item


class PythonRuntimeEnvironmentProvider:
    provider_id = "python_runtime"
    name = "Python 本地工作台运行环境"
    category = "core"
    required = True

    @staticmethod
    def _missing_core_modules() -> list[str]:
        return [mod for mod in CORE_PYTHON_MODULES if importlib.util.find_spec(mod) is None]

    def inspect(self, cfg: EchoBeanConfig) -> dict[str, Any]:
        del cfg
        rt_mode = models_manager.get_runtime_mode()
        py_ver = platform.python_version()
        if rt_mode == "bundled":
            return normalize_environment_item(
                provider_id=self.provider_id,
                name=self.name,
                category=self.category,
                required=True,
                status="ready",
                detail=f"内置独立运行时已就绪（Python {py_ver}），无需本机配置 Python。",
                path=sys.executable,
                version=f"bundled-py{py_ver}",
                deploy_methods=[],
            )

        missing = self._missing_core_modules()
        can_install = _has_pip() or bool(_find_uv())
        methods: list[DeployMethodSpec] = []
        if can_install:
            methods.append(
                DeployMethodSpec(
                    method="install_requirements",
                    label="一键补齐 Python 依赖",
                    description="自动安装缺失的核心工作台 Python 包，失败时自动切换清华 PyPI 国内镜像。",
                    automated=True,
                    action_type="auto_deploy",
                    command=f"{sys.executable} -m pip install {' '.join(missing or CORE_PYTHON_MODULES)}",
                    mirror_urls=(CN_PYPI_MIRROR, GLOBAL_PYPI_URL),
                )
            )
        methods.append(
            DeployMethodSpec(
                method="manual",
                label="下载独立安装包",
                description="或下载官方独立安装包 Echooooo-macOS-arm64.dmg 免配置运行。",
                automated=False,
                action_type="open_external",
                download_url="https://github.com/zujianzhao4-coder/Echooooo/releases/latest",
                mirror_urls=("https://github.com/zujianzhao4-coder/Echooooo/releases/latest",),
            )
        )

        if not missing:
            return normalize_environment_item(
                provider_id=self.provider_id,
                name=self.name,
                category=self.category,
                required=True,
                status="ready",
                detail=f"Python {py_ver} 与核心工作台运行库全部就绪。",
                path=sys.executable,
                version=py_ver,
                deploy_methods=methods,
            )

        return normalize_environment_item(
            provider_id=self.provider_id,
            name=self.name,
            category=self.category,
            required=True,
            status="missing",
            detail=f"当前 Python {py_ver} 缺少核心依赖：{', '.join(missing)}。",
            path=sys.executable,
            version=py_ver,
            deploy_methods=methods,
        )

    def deploy(
        self,
        method: str,
        cfg: EchoBeanConfig,
        *,
        force: bool = False,
        progress_cb: Callable[[float, str], None] | None = None,
    ) -> dict[str, Any]:
        del cfg
        if method not in ("auto", "install_requirements"):
            raise ValueError(f"python_runtime 不支持部署方式: {method}")
        if models_manager.get_runtime_mode() == "bundled":
            return {"ok": True, "runtime_mode": "bundled"}
        missing = self._missing_core_modules()
        pkg_map = {
            "sherpa_onnx": "sherpa-onnx",
        }
        target_mods = list(CORE_PYTHON_MODULES) if force else missing
        to_install = [pkg_map.get(m, m) for m in target_mods]
        if not to_install:
            return {"ok": True, "installed": []}
        _install_python_packages(to_install, progress_cb=progress_cb)
        remaining = self._missing_core_modules()
        if remaining:
            raise RuntimeError(f"依赖安装完成但仍缺少模块：{', '.join(remaining)}")
        return {"ok": True, "installed": to_install}


class SenseVoiceEnvironmentProvider:
    provider_id = "sensevoice_model"
    name = "SenseVoiceSmall 离线语音模型"
    category = "asr"
    required = True

    def inspect(self, cfg: EchoBeanConfig) -> dict[str, Any]:
        ms = models_manager.get_models_status()
        local_required = (cfg.asr_mode or "local").strip().lower() != "cloud" and (
            (cfg.asr_engine or "auto").strip().lower() in ("auto", "sensevoice")
        )
        ready = bool(ms.get("sensevoice_ready"))
        downloading = bool(ms.get("downloading"))
        err = str(ms.get("error") or "").strip()

        if downloading:
            status = "deploying"
            detail = f"正在下载离线语音模型 ({ms.get('progress_pct', 0):.1f}%)"
        elif ready:
            status = "ready"
            detail = f"离线语音模型已就绪 ({ms.get('model_size_mb', models_manager.DEFAULT_SENSEVOICE_SIZE_MB)} MB)。"
        elif err:
            status = "error"
            detail = f"模型下载曾中断：{err}"
        else:
            status = "missing" if local_required else "degraded"
            detail = "尚未下载 SenseVoiceSmall (int8) 离线语音模型，约 228.5 MB，下载后可 ¥0 离线转写。"

        sensevoice_mirrors = tuple(
            tpl.format(filename="model.int8.onnx") for tpl in models_manager.SENSEVOICE_MIRRORS
        )
        methods = [
            DeployMethodSpec(
                method="mirror_download",
                label="一键镜像下载 (~228.5 MB)",
                description="优先从国内镜像 hf-mirror 下载 SenseVoiceSmall int8 模型并自动校验。",
                automated=True,
                action_type="in_app_download",
                download_url=sensevoice_mirrors[0] if sensevoice_mirrors else "",
                mirror_urls=sensevoice_mirrors,
                size_mb=models_manager.DEFAULT_SENSEVOICE_SIZE_MB,
            )
        ]
        return _normalize_item(
            provider_id=self.provider_id,
            name=self.name,
            category=self.category,
            required=local_required,
            status=status,
            detail=detail,
            path=str(ms.get("sensevoice_dir") or ""),
            version="int8-2024-07-17" if ready else None,
            deploy_methods=methods,
            recommended_method="mirror_download",
            deploy_state={
                "deploying": downloading,
                "progress_pct": float(ms.get("progress_pct") or 0.0),
                "method": "mirror_download" if downloading else "",
                "message": str(ms.get("current_file") or ""),
                "error": err,
            },
        )

    def deploy(
        self,
        method: str,
        cfg: EchoBeanConfig,
        *,
        force: bool = False,
        progress_cb: Callable[[float, str], None] | None = None,
    ) -> dict[str, Any]:
        del cfg
        if method not in ("auto", "mirror_download"):
            raise ValueError(f"sensevoice_model 不支持部署方式: {method}")
        if progress_cb:
            progress_cb(5.0, "正在连接模型镜像源…")
        res = models_manager.start_sensevoice_download(force=force, sync=True)
        st = res.get("status") or {}
        if st.get("error"):
            raise RuntimeError(str(st["error"]))
        return {"ok": True, "sensevoice_ready": bool(st.get("sensevoice_ready"))}


class FFmpegEnvironmentProvider:
    provider_id = "ffmpeg"
    name = "FFmpeg 音视频处理引擎"
    category = "media"
    required = True

    def inspect(self, cfg: EchoBeanConfig) -> dict[str, Any]:
        del cfg
        ff_bin = transcriber.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"))
        rt_mode = models_manager.get_runtime_mode()
        brew_ok = bool(_find_brew())
        pip_ok = _has_pip() or bool(_find_uv())

        methods: list[DeployMethodSpec] = []
        if rt_mode == "source" and pip_ok:
            methods.append(
                DeployMethodSpec(
                    method="pip_imageio_ffmpeg",
                    label="一键安装内置 FFmpeg (imageio-ffmpeg)",
                    description="在当前 Python 环境安装独立 static FFmpeg，无需 Homebrew 或管理员权限。",
                    automated=True,
                    action_type="in_app_download",
                    command=f"{sys.executable} -m pip install imageio-ffmpeg",
                    mirror_urls=(CN_PYPI_MIRROR, GLOBAL_PYPI_URL),
                    size_mb=35.0,
                )
            )
        if brew_ok:
            methods.append(
                DeployMethodSpec(
                    method="homebrew",
                    label="通过 Homebrew 安装 ffmpeg",
                    description="执行 brew install ffmpeg 安装系统级 FFmpeg。",
                    automated=True,
                    action_type="auto_deploy",
                    command="brew install ffmpeg",
                )
            )
        methods.append(
            DeployMethodSpec(
                method="manual",
                label="使用完整版 DMG 或终端安装",
                description="安装 Echooooo-macOS-arm64.dmg 已内置独立 FFmpeg，或执行 brew install ffmpeg。",
                automated=False,
                action_type="open_external",
                command="brew install ffmpeg",
                download_url="https://github.com/zujianzhao4-coder/Echooooo/releases/latest",
                mirror_urls=("https://github.com/zujianzhao4-coder/Echooooo/releases/latest",),
            )
        )

        if ff_bin:
            return _normalize_item(
                provider_id=self.provider_id,
                name=self.name,
                category=self.category,
                required=True,
                status="ready",
                detail="FFmpeg 就绪，支持全格式音视频解码与人声增强。",
                path=ff_bin,
                deploy_methods=methods,
            )
        return _normalize_item(
            provider_id=self.provider_id,
            name=self.name,
            category=self.category,
            required=True,
            status="missing",
            detail="未检测到 ffmpeg，本地录音转码与视频音频抽取将不可用。",
            path=None,
            deploy_methods=methods,
        )

    def deploy(
        self,
        method: str,
        cfg: EchoBeanConfig,
        *,
        force: bool = False,
        progress_cb: Callable[[float, str], None] | None = None,
    ) -> dict[str, Any]:
        del cfg, force
        rt_mode = models_manager.get_runtime_mode()
        chosen = method
        if chosen == "auto":
            if rt_mode == "source" and (_has_pip() or _find_uv()):
                chosen = "pip_imageio_ffmpeg"
            elif _find_brew():
                chosen = "homebrew"
            else:
                raise RuntimeError("当前运行模式下无法自动安装 FFmpeg，请安装 Homebrew 或使用完整版 DMG。")

        if chosen == "pip_imageio_ffmpeg":
            _install_python_packages(["imageio-ffmpeg"], progress_cb=progress_cb)
            import imageio_ffmpeg  # type: ignore[import-not-found]

            ff_exe = imageio_ffmpeg.get_ffmpeg_exe()
            if not ff_exe or not Path(ff_exe).is_file():
                raise RuntimeError("imageio-ffmpeg 安装完成但未返回可用的 ffmpeg 可执行文件")
            linked = _link_runtime_binary(ff_exe, "ffmpeg")
            return {"ok": True, "path": linked, "method": chosen}

        if chosen == "homebrew":
            _install_via_homebrew("ffmpeg", progress_cb=progress_cb)
            ff_bin = transcriber.find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"))
            if not ff_bin:
                raise RuntimeError("Homebrew 安装完成但仍未在 PATH 中检测到 ffmpeg")
            return {"ok": True, "path": ff_bin, "method": chosen}

        raise ValueError(f"ffmpeg 不支持自动化部署方式: {method}")


class YtDlpEnvironmentProvider:
    provider_id = "yt_dlp"
    name = "yt-dlp 视频与播客解析引擎"
    category = "media"
    required = False

    def inspect(self, cfg: EchoBeanConfig) -> dict[str, Any]:
        del cfg
        mode = video_clip.get_yt_dlp_mode()
        rt_mode = models_manager.get_runtime_mode()
        brew_ok = bool(_find_brew())
        pip_ok = _has_pip() or bool(_find_uv())

        methods: list[DeployMethodSpec] = []
        if rt_mode == "source" and pip_ok:
            methods.append(
                DeployMethodSpec(
                    method="pip_install",
                    label="一键安装 Python yt-dlp",
                    description="在当前后端虚拟环境中安装/升级 yt-dlp。",
                    automated=True,
                    action_type="in_app_download",
                    command=f"{sys.executable} -m pip install -U yt-dlp",
                    mirror_urls=(CN_PYPI_MIRROR, GLOBAL_PYPI_URL),
                    size_mb=5.0,
                )
            )
        if brew_ok:
            methods.append(
                DeployMethodSpec(
                    method="homebrew",
                    label="通过 Homebrew 安装 yt-dlp",
                    description="执行 brew install yt-dlp。",
                    automated=True,
                    action_type="auto_deploy",
                    command="brew install yt-dlp",
                )
            )
        methods.append(
            DeployMethodSpec(
                method="manual",
                label="终端手动安装",
                description="如无内置模块，可执行 brew install yt-dlp。",
                automated=False,
                action_type="open_external",
                command="brew install yt-dlp",
                download_url="https://github.com/yt-dlp/yt-dlp/releases/latest",
                mirror_urls=("https://github.com/yt-dlp/yt-dlp/releases/latest",),
            )
        )

        if mode in ("cli", "python"):
            path = (
                transcriber.find_binary("yt-dlp", ("/opt/homebrew/bin/yt-dlp", "/usr/local/bin/yt-dlp"))
                if mode == "cli"
                else sys.executable
            )
            detail = (
                "yt-dlp CLI 已就绪，支持主流视频平台字幕与音频提取。"
                if mode == "cli"
                else "内置 Python yt_dlp 模块已就绪，无需额外安装命令行工具。"
            )
            return _normalize_item(
                provider_id=self.provider_id,
                name=self.name,
                category=self.category,
                required=False,
                status="ready",
                detail=detail,
                path=path,
                version=mode,
                deploy_methods=methods,
            )

        return _normalize_item(
            provider_id=self.provider_id,
            name=self.name,
            category=self.category,
            required=False,
            status="missing",
            detail="未检测到 yt-dlp，播客与直链仍可用，YouTube/B站视频剪藏需安装 yt-dlp。",
            deploy_methods=methods,
        )

    def deploy(
        self,
        method: str,
        cfg: EchoBeanConfig,
        *,
        force: bool = False,
        progress_cb: Callable[[float, str], None] | None = None,
    ) -> dict[str, Any]:
        del cfg, force
        rt_mode = models_manager.get_runtime_mode()
        chosen = method
        if chosen == "auto":
            if rt_mode == "source" and (_has_pip() or _find_uv()):
                chosen = "pip_install"
            elif _find_brew():
                chosen = "homebrew"
            else:
                raise RuntimeError("无法自动安装 yt-dlp，请通过 Homebrew 或完整版 DMG 安装。")

        if chosen == "pip_install":
            _install_python_packages(["yt-dlp"], progress_cb=progress_cb)
            return {"ok": True, "yt_dlp_mode": video_clip.get_yt_dlp_mode(), "method": chosen}
        if chosen == "homebrew":
            _install_via_homebrew("yt-dlp", progress_cb=progress_cb)
            return {"ok": True, "yt_dlp_mode": video_clip.get_yt_dlp_mode(), "method": chosen}
        raise ValueError(f"yt_dlp 不支持自动化部署方式: {method}")


class LocalLLMEnvironmentProvider:
    provider_id = "local_llm"
    name = "本机大模型服务 (Ollama / LM Studio)"
    category = "ai"
    required = False

    def inspect(self, cfg: EchoBeanConfig) -> dict[str, Any]:
        del cfg
        from backend import diagnostics

        candidates = diagnostics.detect_local_llm_candidates()
        ollama_bin = transcriber.find_binary(
            "ollama",
            (
                "/opt/homebrew/bin/ollama",
                "/usr/local/bin/ollama",
                "/Applications/Ollama.app/Contents/Resources/ollama",
            ),
        )
        brew_ok = bool(_find_brew())

        methods: list[DeployMethodSpec] = []
        if ollama_bin and not candidates:
            methods.append(
                DeployMethodSpec(
                    method="start_service",
                    label="启动本机 Ollama 服务",
                    description="检测到已安装 ollama，点击可在后台启动本地服务 (127.0.0.1:11434)。",
                    automated=True,
                    action_type="auto_deploy",
                    command="ollama serve",
                )
            )
        if brew_ok:
            methods.append(
                DeployMethodSpec(
                    method="homebrew",
                    label="通过 Homebrew 安装 Ollama",
                    description="执行 brew install ollama 并启动本地服务，零月费本地总结。",
                    automated=True,
                    action_type="auto_deploy",
                    command="brew install ollama",
                )
            )
        methods.append(
            DeployMethodSpec(
                method="manual",
                label="下载 Ollama 桌面客户端",
                description="可选组件：不安装也可使用离线规则提炼或 DeepSeek 等云端 API Key。",
                automated=False,
                action_type="open_external",
                download_url="https://ollama.com/download",
                mirror_urls=("https://ollama.com/download",),
            )
        )

        if candidates:
            names = " / ".join(
                f"{c['name']} ({len(c.get('models') or [])} 模型)" for c in candidates
            )
            return _normalize_item(
                provider_id=self.provider_id,
                name=self.name,
                category=self.category,
                required=False,
                status="ready",
                detail=f"运行中：{names}。",
                path=ollama_bin or candidates[0].get("base_url"),
                deploy_methods=methods,
            )

        if ollama_bin:
            return _normalize_item(
                provider_id=self.provider_id,
                name=self.name,
                category=self.category,
                required=False,
                status="degraded",
                detail="已检测到 Ollama 命令，但本地服务未启动；点击可一键启动或改用云端 API Key。",
                path=ollama_bin,
                deploy_methods=methods,
                recommended_method="start_service",
            )

        return _normalize_item(
            provider_id=self.provider_id,
            name=self.name,
            category=self.category,
            required=False,
            status="missing",
            detail="未检测到 Ollama 或 LM Studio（可选：不安装也可离线结构化提炼或填 API Key）。",
            deploy_methods=methods,
        )

    def deploy(
        self,
        method: str,
        cfg: EchoBeanConfig,
        *,
        force: bool = False,
        progress_cb: Callable[[float, str], None] | None = None,
    ) -> dict[str, Any]:
        del cfg, force
        from backend import diagnostics

        ollama_bin = transcriber.find_binary(
            "ollama",
            (
                "/opt/homebrew/bin/ollama",
                "/usr/local/bin/ollama",
                "/Applications/Ollama.app/Contents/Resources/ollama",
            ),
        )
        chosen = method
        if chosen == "auto":
            chosen = "start_service" if ollama_bin else ("homebrew" if _find_brew() else "manual")

        if chosen == "homebrew":
            _install_via_homebrew("ollama", progress_cb=progress_cb)
            ollama_bin = transcriber.find_binary(
                "ollama",
                ("/opt/homebrew/bin/ollama", "/usr/local/bin/ollama"),
            )
            chosen = "start_service"

        if chosen == "start_service":
            if not ollama_bin:
                raise RuntimeError("未找到 ollama 可执行文件")
            if progress_cb:
                progress_cb(65.0, "正在启动本机 Ollama 服务…")
            subprocess.Popen(
                [ollama_bin, "serve"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            for _ in range(10):
                diagnostics.invalidate_local_llm_cache()
                if diagnostics.detect_local_llm_candidates(force=True):
                    return {"ok": True, "started": True}
                time.sleep(0.4)
            return {"ok": True, "started": False, "detail": "已拉起 ollama serve，请稍候刷新"}

        raise ValueError(f"local_llm 不支持自动化部署方式: {method}")


class RcloneEnvironmentProvider:
    provider_id = "rclone"
    name = "rclone (Google Drive 命令行同步)"
    category = "sync"
    required = False

    def inspect(self, cfg: EchoBeanConfig) -> dict[str, Any]:
        del cfg
        rclone_bin = google_drive_sync._find_rclone_binary()
        desktop_dirs = google_drive_sync.detect_desktop_drive_dirs()
        brew_ok = bool(_find_brew())

        methods: list[DeployMethodSpec] = []
        if brew_ok:
            methods.append(
                DeployMethodSpec(
                    method="homebrew",
                    label="通过 Homebrew 安装 rclone",
                    description="执行 brew install rclone 后再配置 Google Drive remote。",
                    automated=True,
                    action_type="auto_deploy",
                    command="brew install rclone",
                )
            )
        methods.append(
            DeployMethodSpec(
                method="manual",
                label="下载 rclone / 使用 Google Drive 桌面版",
                description="如已安装 Google Drive for Desktop 可直接自动镜像，无需 rclone。",
                automated=False,
                action_type="open_external",
                download_url="https://rclone.org/downloads/",
                mirror_urls=("https://rclone.org/downloads/",),
            )
        )

        if rclone_bin:
            _, remotes = google_drive_sync.detect_rclone_remotes()
            detail = (
                f"已安装 rclone，已发现 remote: {', '.join(remotes)}"
                if remotes
                else "已安装 rclone（尚未配置 remote，可运行 rclone config 添加）。"
            )
            return _normalize_item(
                provider_id=self.provider_id,
                name=self.name,
                category=self.category,
                required=False,
                status="ready" if remotes else "degraded",
                detail=detail,
                path=rclone_bin,
                deploy_methods=methods,
            )

        if desktop_dirs:
            return _normalize_item(
                provider_id=self.provider_id,
                name=self.name,
                category=self.category,
                required=False,
                status="ready",
                detail=f"已检测到 Google Drive 桌面端挂载目录 ({desktop_dirs[0]})，无需额外安装 rclone。",
                path=desktop_dirs[0],
                deploy_methods=methods,
            )

        return _normalize_item(
            provider_id=self.provider_id,
            name=self.name,
            category=self.category,
            required=False,
            status="missing",
            detail="未检测到 rclone 或 Google Drive 桌面盘（仅在需要同步 Google Drive 时才需配置）。",
            deploy_methods=methods,
        )

    def deploy(
        self,
        method: str,
        cfg: EchoBeanConfig,
        *,
        force: bool = False,
        progress_cb: Callable[[float, str], None] | None = None,
    ) -> dict[str, Any]:
        del cfg, force
        chosen = "homebrew" if method == "auto" else method
        if chosen == "homebrew":
            _install_via_homebrew("rclone", progress_cb=progress_cb)
            google_drive_sync.invalidate_rclone_cache()
            return {"ok": True, "path": google_drive_sync._find_rclone_binary()}
        raise ValueError(f"rclone 不支持自动化部署方式: {method}")


class ObsidianVaultEnvironmentProvider:
    provider_id = "obsidian_vault"
    name = "Obsidian 本地笔记库目录"
    category = "storage"
    required = False

    def inspect(self, cfg: EchoBeanConfig) -> dict[str, Any]:
        vault_path = resolve_path(cfg.obsidian_vault_dir) if (cfg.obsidian_vault_dir or "").strip() else None
        methods = [
            DeployMethodSpec(
                method="init_directory",
                label="一键初始化笔记目录结构",
                description="创建 Echooooo 笔记根目录与 Daily / Clips / Sources 子目录。",
                automated=True,
                action_type="create_dir",
            )
        ]
        if vault_path and vault_path.is_dir():
            return _normalize_item(
                provider_id=self.provider_id,
                name=self.name,
                category=self.category,
                required=False,
                status="ready",
                detail=f"本地知识库目录就绪：{vault_path}",
                path=str(vault_path),
                deploy_methods=methods,
            )
        return _normalize_item(
            provider_id=self.provider_id,
            name=self.name,
            category=self.category,
            required=False,
            status="missing",
            detail="笔记导出目录尚未创建，可点击一键初始化。",
            path=str(vault_path) if vault_path else None,
            deploy_methods=methods,
        )

    def deploy(
        self,
        method: str,
        cfg: EchoBeanConfig,
        *,
        force: bool = False,
        progress_cb: Callable[[float, str], None] | None = None,
    ) -> dict[str, Any]:
        del force
        if method not in ("auto", "init_directory"):
            raise ValueError(f"obsidian_vault 不支持部署方式: {method}")
        raw = (cfg.obsidian_vault_dir or "").strip() or "~/Documents/Echooooo"
        vault_path = resolve_path(raw)
        if progress_cb:
            progress_cb(50.0, "正在初始化笔记目录…")
        vault_path.mkdir(parents=True, exist_ok=True)
        for sub in ("Daily", "Clips", "Sources"):
            (vault_path / sub).mkdir(parents=True, exist_ok=True)
        return {"ok": True, "path": str(vault_path)}


def _ensure_builtin_providers_registered() -> None:
    with _REGISTRY_LOCK:
        if _PROVIDERS:
            return
        for prov in (
            PythonRuntimeEnvironmentProvider(),
            SenseVoiceEnvironmentProvider(),
            FFmpegEnvironmentProvider(),
            YtDlpEnvironmentProvider(),
            LocalLLMEnvironmentProvider(),
            RcloneEnvironmentProvider(),
            ObsidianVaultEnvironmentProvider(),
        ):
            _PROVIDERS[prov.provider_id] = prov


def collect_environment_status(cfg: EchoBeanConfig | None = None) -> dict[str, Any]:
    """Collect normalized readiness, package-manager probes, and deployment options."""
    _ensure_builtin_providers_registered()
    eff_cfg = cfg or load_config()
    pkg_managers = detect_package_managers()

    items: list[dict[str, Any]] = []
    for prov in list_environment_providers():
        item = prov.inspect(eff_cfg)
        with _DEPLOY_LOCK:
            job = _DEPLOY_STATES.get(prov.provider_id)
            if job is not None and (job.deploying or job.error or job.message):
                # Do not override SenseVoice's live download telemetry when it is actively downloading
                if prov.provider_id != "sensevoice_model" or not item["deploy_state"].get("deploying"):
                    if item["status"] == "ready" and not job.deploying and job.error:
                        # Component became healthy manually; clear stale prior error state
                        job.error = ""
                    else:
                        item["deploy_state"] = job.to_dict()
                        if job.deploying:
                            item["status"] = "deploying"
                            item["detail"] = job.message or f"正在部署 {item['name']}..."
        items.append(item)

    missing_required = [it for it in items if it["required"] and it["status"] in ("missing", "error")]
    degraded_any = [it for it in items if it["status"] in ("missing", "degraded", "error")]
    if missing_required:
        overall_status = "action_needed"
    elif degraded_any:
        overall_status = "degraded"
    else:
        overall_status = "ready"

    return {
        "ok": True,
        "version": __version__,
        "runtime_mode": pkg_managers["runtime_mode"],
        "platform": pkg_managers["platform"],
        "overall_status": overall_status,
        "missing_required_count": len(missing_required),
        "package_managers": pkg_managers,
        "items": items,
        "checked_at": storage.now_iso(),
    }


def get_deploy_jobs_status(target: str | None = None) -> dict[str, Any]:
    """Return live/recent deployment job telemetry across registered components."""
    _ensure_builtin_providers_registered()
    jobs: dict[str, dict[str, Any]] = {}
    with _DEPLOY_LOCK:
        for pid, st in _DEPLOY_STATES.items():
            jobs[pid] = st.to_dict()

    ms = models_manager.get_models_status()
    if ms.get("downloading") or ms.get("error") or ms.get("sensevoice_ready"):
        jobs["sensevoice_model"] = {
            "deploying": bool(ms.get("downloading")),
            "progress_pct": round(float(ms.get("progress_pct") or 0.0), 1),
            "method": "mirror_download",
            "message": str(ms.get("current_file") or ("已就绪" if ms.get("sensevoice_ready") else "")),
            "error": str(ms.get("error") or ""),
        }

    if target is not None:
        clean = (target or "").strip()
        return {
            "ok": True,
            "target": clean,
            "job": jobs.get(clean, _DeployJobState().to_dict()),
            "checked_at": storage.now_iso(),
        }
    return {
        "ok": True,
        "jobs": jobs,
        "checked_at": storage.now_iso(),
    }


def _publish_deploy_event(
    event_type: str,
    *,
    target: str,
    method: str,
    status: str,
    progress_pct: float,
    message: str = "",
    error: str = "",
) -> None:
    try:
        event_bus.publish(
            event_type,
            {
                "target": target,
                "method": method,
                "status": status,
                "progress_pct": int(round(max(0.0, min(100.0, float(progress_pct))))),
                "message": message,
                "error": error,
            },
        )
    except Exception:
        pass


def _run_deploy_job(
    provider: EnvironmentProvider,
    method: str,
    cfg: EchoBeanConfig,
    force: bool,
) -> None:
    pid = provider.provider_id

    def _progress(pct: float, msg: str) -> None:
        clamped = max(0.0, min(99.0, float(pct)))
        with _DEPLOY_LOCK:
            st = _DEPLOY_STATES.setdefault(pid, _DeployJobState())
            st.deploying = True
            st.progress_pct = clamped
            st.method = method
            st.message = msg
            st.error = ""
            st.updated_at = time.monotonic()
        _publish_deploy_event(
            "environment.deploy.progress",
            target=pid,
            method=method,
            status="deploying",
            progress_pct=clamped,
            message=msg,
        )

    try:
        _progress(10.0, f"开始部署 {provider.name}…")
        provider.deploy(method, cfg, force=force, progress_cb=_progress)
        done_msg = f"{provider.name} 部署完成"
        with _DEPLOY_LOCK:
            st = _DEPLOY_STATES.setdefault(pid, _DeployJobState())
            st.deploying = False
            st.progress_pct = 100.0
            st.method = method
            st.message = done_msg
            st.error = ""
            st.updated_at = time.monotonic()
        _publish_deploy_event(
            "environment.deploy.done",
            target=pid,
            method=method,
            status="ready",
            progress_pct=100.0,
            message=done_msg,
        )
    except Exception as exc:
        err_msg = str(exc).strip().replace("\n", " ")[:400] or exc.__class__.__name__
        with _DEPLOY_LOCK:
            st = _DEPLOY_STATES.setdefault(pid, _DeployJobState())
            st.deploying = False
            st.progress_pct = 0.0
            st.method = method
            st.message = ""
            st.error = err_msg
            st.updated_at = time.monotonic()
        _publish_deploy_event(
            "environment.deploy.error",
            target=pid,
            method=method,
            status="error",
            progress_pct=0.0,
            error=err_msg,
        )


def deploy_environment_target(
    target: str,
    *,
    method: str = "auto",
    force: bool = False,
    sync: bool = False,
    cfg: EchoBeanConfig | None = None,
) -> dict[str, Any]:
    """Trigger deployment for a registered environment provider via unified interface."""
    _ensure_builtin_providers_registered()
    clean_target = (target or "").strip()
    clean_method = (method or "auto").strip() or "auto"
    provider = get_environment_provider(clean_target)
    if provider is None:
        valid = ", ".join(p.provider_id for p in list_environment_providers())
        err = f"未知的环境组件: {clean_target}，可用项: {valid}"
        return {
            "ok": False,
            "target": clean_target,
            "method": clean_method,
            "started": False,
            "error": err,
            "environment": collect_environment_status(cfg=cfg),
        }

    eff_cfg = cfg or load_config()

    # SenseVoice delegates to models_manager's dedicated async downloader
    if clean_target == "sensevoice_model" and not sync:
        dl_res = models_manager.start_sensevoice_download(force=force, sync=False)
        return {
            "ok": bool(dl_res.get("ok", True)),
            "target": clean_target,
            "method": "mirror_download" if clean_method == "auto" else clean_method,
            "started": bool(dl_res.get("started", False)),
            "environment": collect_environment_status(cfg=eff_cfg),
        }

    if sync:
        join_thread: threading.Thread | None = None
        with _DEPLOY_LOCK:
            existing_thread = _DEPLOY_THREADS.get(clean_target)
            existing_state = _DEPLOY_STATES.get(clean_target)
            if existing_thread is not None and existing_thread.is_alive() and existing_state and existing_state.deploying:
                join_thread = existing_thread
            else:
                _DEPLOY_STATES[clean_target] = _DeployJobState(
                    deploying=True,
                    progress_pct=5.0,
                    method=clean_method,
                    message=f"正在准备部署 {provider.name}…",
                )
        if join_thread is not None:
            join_thread.join(timeout=600)
        else:
            _run_deploy_job(provider, clean_method, eff_cfg, force)
        with _DEPLOY_LOCK:
            job = _DEPLOY_STATES.get(clean_target)
            err = job.error if job else ""
        return {
            "ok": not bool(err),
            "target": clean_target,
            "method": clean_method,
            "started": False,
            "error": err,
            "environment": collect_environment_status(cfg=eff_cfg),
        }

    with _DEPLOY_LOCK:
        existing_thread = _DEPLOY_THREADS.get(clean_target)
        existing_state = _DEPLOY_STATES.get(clean_target)
        if existing_thread is not None and existing_thread.is_alive() and existing_state and existing_state.deploying:
            return {
                "ok": True,
                "target": clean_target,
                "method": existing_state.method or clean_method,
                "started": False,
                "environment": collect_environment_status(cfg=eff_cfg),
            }
        _DEPLOY_STATES[clean_target] = _DeployJobState(
            deploying=True,
            progress_pct=5.0,
            method=clean_method,
            message=f"正在准备部署 {provider.name}…",
        )
        t = threading.Thread(
            target=_run_deploy_job,
            args=(provider, clean_method, eff_cfg, force),
            daemon=True,
            name=f"echobean-env-deploy-{clean_target}",
        )
        _DEPLOY_THREADS[clean_target] = t
        t.start()

    return {
        "ok": True,
        "target": clean_target,
        "method": clean_method,
        "started": True,
        "environment": collect_environment_status(cfg=eff_cfg),
    }


def deploy_missing_environment(
    *,
    include_optional: bool = False,
    targets: list[str] | None = None,
    force: bool = False,
    sync: bool = False,
    cfg: EchoBeanConfig | None = None,
) -> dict[str, Any]:
    """One-click batch deployment for all missing (and automatically deployable) components."""
    _ensure_builtin_providers_registered()
    eff_cfg = cfg or load_config()
    snapshot = collect_environment_status(cfg=eff_cfg)
    explicit_set = {t.strip() for t in (targets or []) if t and t.strip()}

    queued: list[tuple[str, str]] = []
    skipped: list[dict[str, str]] = []

    for item in snapshot["items"]:
        pid = str(item["id"])
        if explicit_set and pid not in explicit_set:
            continue
        if not explicit_set and not include_optional and not item.get("required"):
            continue

        status = str(item.get("status") or "")
        needs_deploy = status in ("missing", "error") or (
            status == "degraded" and (include_optional or bool(explicit_set))
        )
        if not needs_deploy:
            continue

        auto_methods = [m for m in (item.get("deploy_methods") or []) if m.get("automated")]
        if not auto_methods:
            skipped.append({"id": pid, "reason": "manual_only"})
            continue

        rec = item.get("recommended_method")
        chosen_method = rec if any(m.get("method") == rec for m in auto_methods) else str(auto_methods[0]["method"])
        queued.append((pid, chosen_method))

    if not queued:
        return {
            "ok": True,
            "started": False,
            "targets": [],
            "skipped": skipped,
            "results": {},
            "environment": snapshot,
        }

    if sync:
        results: dict[str, Any] = {}
        all_ok = True
        for pid, method in queued:
            res = deploy_environment_target(pid, method=method, force=force, sync=True, cfg=eff_cfg)
            results[pid] = {
                "ok": bool(res.get("ok")),
                "method": method,
                "error": str(res.get("error") or ""),
            }
            if not res.get("ok"):
                all_ok = False
        return {
            "ok": all_ok,
            "started": False,
            "targets": [pid for pid, _ in queued],
            "skipped": skipped,
            "results": results,
            "environment": collect_environment_status(cfg=eff_cfg),
        }

    # Async mode: kick off SenseVoice download immediately and serialize remaining installs to avoid pkg-manager locks
    serial_queue: list[tuple[EnvironmentProvider, str]] = []
    started_ids: list[str] = []
    for pid, method in queued:
        if pid == "sensevoice_model":
            models_manager.start_sensevoice_download(force=force, sync=False)
            started_ids.append(pid)
            continue
        prov = get_environment_provider(pid)
        if prov is None:
            continue
        with _DEPLOY_LOCK:
            existing_thread = _DEPLOY_THREADS.get(pid)
            existing_state = _DEPLOY_STATES.get(pid)
            if existing_thread is not None and existing_thread.is_alive() and existing_state and existing_state.deploying:
                started_ids.append(pid)
                continue
            _DEPLOY_STATES[pid] = _DeployJobState(
                deploying=True,
                progress_pct=3.0,
                method=method,
                message=f"已加入一键部署队列：{prov.name}…",
            )
        serial_queue.append((prov, method))
        started_ids.append(pid)

    if serial_queue:
        def _run_batch() -> None:
            for prov, method in serial_queue:
                _run_deploy_job(prov, method, eff_cfg, force)

        t = threading.Thread(
            target=_run_batch,
            daemon=True,
            name="echobean-env-deploy-batch",
        )
        with _DEPLOY_LOCK:
            for prov, _ in serial_queue:
                _DEPLOY_THREADS[prov.provider_id] = t
        t.start()

    return {
        "ok": True,
        "started": bool(started_ids),
        "targets": started_ids,
        "skipped": skipped,
        "results": {},
        "environment": collect_environment_status(cfg=eff_cfg),
    }
