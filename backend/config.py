"""Persistent configuration and cloud storage detection for EchoBean."""

from __future__ import annotations

import json
import os
import threading
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any

_CONFIG_LOCK = threading.RLock()
SECRET_MASK = "***"


def get_data_dir() -> Path:
    """Return the runtime data directory (SQLite DB, audio chunks)."""
    env_dir = os.environ.get("ECHOBEAN_DATA_DIR", "").strip()
    if env_dir:
        path = Path(env_dir).expanduser()
    else:
        path = Path.home() / ".local" / "share" / "echobean"
    path.mkdir(parents=True, exist_ok=True)
    return path


def get_config_path() -> Path:
    """Return path to config.json, isolated automatically when ECHOBEAN_DATA_DIR is set."""
    env_cfg = os.environ.get("ECHOBEAN_CONFIG", "").strip()
    if env_cfg:
        return Path(env_cfg).expanduser()
    env_dir = os.environ.get("ECHOBEAN_DATA_DIR", "").strip()
    if env_dir:
        return Path(env_dir).expanduser() / "config.json"
    return Path.home() / ".config" / "echobean" / "config.json"


def resolve_path(raw: str | Path) -> Path:
    """Expand ~ and environment variables cleanly."""
    return Path(os.path.expandvars(str(raw))).expanduser()


_GDRIVE_SUBFOLDERS = ("我的云端硬盘", "My Drive")
_VALID_GDRIVE_MODES = ("auto", "desktop", "rclone", "disabled")
_VALID_ASR_MODES = ("local", "cloud")
_VALID_ASR_LANGUAGES = ("zh-en", "zh", "en")


def get_cloud_storage_root() -> Path:
    """Return CloudStorage root directory (overridable via ECHOBEAN_CLOUD_STORAGE_DIR for tests)."""
    env_dir = os.environ.get("ECHOBEAN_CLOUD_STORAGE_DIR", "").strip()
    if env_dir:
        return Path(env_dir).expanduser()
    return Path.home() / "Library" / "CloudStorage"


def resolve_gdrive_writable_dirs(drive_root: Path) -> list[Path]:
    """Resolve writable Drive subfolders inside a GoogleDrive-* mount root."""
    writable: list[Path] = []
    for sub_name in _GDRIVE_SUBFOLDERS:
        sub = drive_root / sub_name
        try:
            if sub.is_dir() and os.access(sub, os.W_OK):
                writable.append(sub)
        except OSError:
            continue
    return writable


def detect_cloud_dirs() -> list[str]:
    """Scan ~/Library/CloudStorage/* for writable mounted cloud sync directories."""
    cloud_root = get_cloud_storage_root()
    if not cloud_root.is_dir():
        return []
    found: list[Path] = []
    try:
        for entry in cloud_root.iterdir():
            if entry.name.startswith(".") or not entry.is_dir():
                continue
            if entry.name.startswith("GoogleDrive-"):
                found.extend(resolve_gdrive_writable_dirs(entry))
                continue
            if os.access(entry, os.W_OK):
                found.append(entry)
    except OSError:
        return []
    # Sort GoogleDrive-* first, then alphabetically
    found.sort(key=lambda p: (0 if "GoogleDrive-" in str(p) else 1, str(p).lower()))
    return [str(p) for p in found]


@dataclass
class EchoBeanConfig:
    obsidian_enabled: bool = True
    obsidian_vault_dir: str = field(
        default_factory=lambda: str(Path.home() / "Documents" / "Obsidian Vault" / "EchoBean")
    )
    notebooklm_dir: str = field(
        default_factory=lambda: str(Path.home() / "Documents" / "EchoBean" / "NotebookLM_Sources")
    )
    sync_dirs: list[str] = field(default_factory=list)
    gdrive_enabled: bool = True
    gdrive_mode: str = "auto"
    gdrive_desktop_dir: str = ""
    gdrive_rclone_remote: str = ""
    gdrive_remote_folder: str = "EchoBean"
    asr_engine: str = "auto"
    asr_model: str = ""
    asr_language: str = "zh-en"
    asr_mode: str = "local"
    asr_cloud_preset: str = "siliconflow"
    asr_cloud_base_url: str = "https://api.siliconflow.cn/v1"
    asr_cloud_model: str = "FunAudioLLM/SenseVoiceSmall"
    asr_cloud_api_key: str = ""
    audio_input_device: str = ""
    llm_provider: str = "auto"
    llm_base_url: str = "https://api.deepseek.com/v1"
    llm_model: str = "deepseek-chat"
    llm_api_key: str = ""
    pairing_token: str = ""
    watch_folder_enabled: bool = True
    watch_folders: list[str] = field(default_factory=list)
    watch_folder_poll_sec: int = 5
    plaud_client_id: str = ""
    plaud_api_key: str = ""
    plaud_api_base: str = "https://platform.plaud.cn/api"

    def to_public_dict(self) -> dict[str, Any]:
        """Return config dict with secrets masked for GET /api/config."""
        data = asdict(self)
        data["llm_api_key"] = SECRET_MASK if self.llm_api_key else ""
        data["asr_cloud_api_key"] = SECRET_MASK if self.asr_cloud_api_key else ""
        data["plaud_api_key"] = SECRET_MASK if self.plaud_api_key else ""
        return data


def _coerce_bool(value: Any, default: bool) -> bool:
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        return value.strip().lower() in ("1", "true", "yes", "on")
    return bool(value)


def _coerce_config(raw: dict[str, Any]) -> EchoBeanConfig:
    defaults = EchoBeanConfig()
    sync_dirs_raw = raw.get("sync_dirs", defaults.sync_dirs)
    if isinstance(sync_dirs_raw, list):
        sync_dirs = [str(x).strip() for x in sync_dirs_raw if str(x).strip()]
    else:
        sync_dirs = list(defaults.sync_dirs)

    raw_mode = str(raw.get("gdrive_mode") or defaults.gdrive_mode).strip().lower()
    gdrive_mode = raw_mode if raw_mode in _VALID_GDRIVE_MODES else defaults.gdrive_mode

    raw_asr_mode = str(raw.get("asr_mode") or defaults.asr_mode).strip().lower()
    asr_mode = raw_asr_mode if raw_asr_mode in _VALID_ASR_MODES else defaults.asr_mode

    raw_asr_lang = str(raw.get("asr_language") or defaults.asr_language).strip().lower()
    asr_language = raw_asr_lang if raw_asr_lang in _VALID_ASR_LANGUAGES else defaults.asr_language

    watch_folders_raw = raw.get("watch_folders", defaults.watch_folders)
    if isinstance(watch_folders_raw, list):
        watch_folders = list(dict.fromkeys(str(x).strip() for x in watch_folders_raw if str(x).strip()))
    else:
        watch_folders = list(defaults.watch_folders)

    poll_raw = raw.get("watch_folder_poll_sec", defaults.watch_folder_poll_sec)
    try:
        poll_sec = max(2, min(300, int(poll_raw)))
    except (TypeError, ValueError):
        poll_sec = defaults.watch_folder_poll_sec

    return EchoBeanConfig(
        obsidian_enabled=_coerce_bool(raw.get("obsidian_enabled"), defaults.obsidian_enabled),
        obsidian_vault_dir=str(raw.get("obsidian_vault_dir") or defaults.obsidian_vault_dir),
        notebooklm_dir=str(raw.get("notebooklm_dir") or defaults.notebooklm_dir),
        sync_dirs=sync_dirs,
        gdrive_enabled=_coerce_bool(raw.get("gdrive_enabled"), defaults.gdrive_enabled),
        gdrive_mode=gdrive_mode,
        gdrive_desktop_dir=str(
            raw.get("gdrive_desktop_dir") if raw.get("gdrive_desktop_dir") is not None else defaults.gdrive_desktop_dir
        ).strip(),
        gdrive_rclone_remote=str(
            raw.get("gdrive_rclone_remote") if raw.get("gdrive_rclone_remote") is not None else defaults.gdrive_rclone_remote
        ).strip(),
        gdrive_remote_folder=str(raw.get("gdrive_remote_folder") or defaults.gdrive_remote_folder).strip()
        or defaults.gdrive_remote_folder,
        asr_engine=str(raw.get("asr_engine") or defaults.asr_engine),
        asr_model=str(raw.get("asr_model") if raw.get("asr_model") is not None else defaults.asr_model),
        asr_language=asr_language,
        asr_mode=asr_mode,
        asr_cloud_preset=str(raw.get("asr_cloud_preset") or defaults.asr_cloud_preset).strip().lower(),
        asr_cloud_base_url=str(
            raw.get("asr_cloud_base_url") if raw.get("asr_cloud_base_url") is not None else defaults.asr_cloud_base_url
        ).strip(),
        asr_cloud_model=str(
            raw.get("asr_cloud_model") if raw.get("asr_cloud_model") is not None else defaults.asr_cloud_model
        ).strip(),
        asr_cloud_api_key=str(
            raw.get("asr_cloud_api_key") if raw.get("asr_cloud_api_key") is not None else defaults.asr_cloud_api_key
        ),
        audio_input_device=str(
            raw.get("audio_input_device") if raw.get("audio_input_device") is not None else defaults.audio_input_device
        ).strip(),
        llm_provider=str(raw.get("llm_provider") or defaults.llm_provider),
        llm_base_url=str(raw.get("llm_base_url") or defaults.llm_base_url),
        llm_model=str(raw.get("llm_model") or defaults.llm_model),
        llm_api_key=str(raw.get("llm_api_key") if raw.get("llm_api_key") is not None else defaults.llm_api_key),
        pairing_token=str(raw.get("pairing_token") if raw.get("pairing_token") is not None else defaults.pairing_token),
        watch_folder_enabled=_coerce_bool(raw.get("watch_folder_enabled"), defaults.watch_folder_enabled),
        watch_folders=watch_folders,
        watch_folder_poll_sec=poll_sec,
        plaud_client_id=str(
            raw.get("plaud_client_id") if raw.get("plaud_client_id") is not None else defaults.plaud_client_id
        ).strip(),
        plaud_api_key=str(
            raw.get("plaud_api_key") if raw.get("plaud_api_key") is not None else defaults.plaud_api_key
        ),
        plaud_api_base=str(
            raw.get("plaud_api_base") if raw.get("plaud_api_base") is not None else defaults.plaud_api_base
        )
        .strip()
        .rstrip("/")
        or defaults.plaud_api_base,
    )


def load_config() -> EchoBeanConfig:
    """Load config from disk, creating defaults if not yet persisted."""
    with _CONFIG_LOCK:
        cfg_path = get_config_path()
        if not cfg_path.exists():
            cfg = EchoBeanConfig()
            save_config(cfg)
            return cfg
        try:
            raw = json.loads(cfg_path.read_text(encoding="utf-8"))
            if not isinstance(raw, dict):
                raw = {}
        except (OSError, json.JSONDecodeError):
            raw = {}
        return _coerce_config(raw)


def save_config(cfg: EchoBeanConfig) -> None:
    """Persist config atomically to disk."""
    with _CONFIG_LOCK:
        cfg_path = get_config_path()
        cfg_path.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = cfg_path.with_suffix(".json.tmp")
        tmp_path.write_text(
            json.dumps(asdict(cfg), ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        tmp_path.replace(cfg_path)


def update_config(patch: dict[str, Any]) -> EchoBeanConfig:
    """Apply partial updates to config and persist."""
    with _CONFIG_LOCK:
        current = load_config()
        merged = asdict(current)
        allowed_fields = set(merged.keys())
        for key, value in patch.items():
            if key not in allowed_fields or value is None:
                continue
            if key in ("llm_api_key", "asr_cloud_api_key", "plaud_api_key") and value == SECRET_MASK:
                # Preserve existing secret when client submits masked placeholder
                continue
            merged[key] = value
        updated = _coerce_config(merged)
        save_config(updated)
        return updated
