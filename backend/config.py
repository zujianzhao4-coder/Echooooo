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


def detect_cloud_dirs() -> list[str]:
    """Scan ~/Library/CloudStorage/* for mounted cloud sync directories."""
    cloud_root = Path.home() / "Library" / "CloudStorage"
    if not cloud_root.is_dir():
        return []
    found: list[Path] = []
    try:
        for entry in cloud_root.iterdir():
            if entry.name.startswith("."):
                continue
            if entry.is_dir():
                found.append(entry)
    except OSError:
        return []
    # Sort GoogleDrive-* first, then alphabetically
    found.sort(key=lambda p: (0 if p.name.startswith("GoogleDrive-") else 1, p.name.lower()))
    return [str(p) for p in found]


@dataclass
class EchoBeanConfig:
    obsidian_vault_dir: str = field(
        default_factory=lambda: str(Path.home() / "Documents" / "Obsidian Vault" / "EchoBean")
    )
    notebooklm_dir: str = field(
        default_factory=lambda: str(Path.home() / "Documents" / "EchoBean" / "NotebookLM_Sources")
    )
    sync_dirs: list[str] = field(default_factory=list)
    asr_engine: str = "auto"
    asr_model: str = ""
    llm_provider: str = "auto"
    llm_base_url: str = "https://api.deepseek.com/v1"
    llm_model: str = "deepseek-chat"
    llm_api_key: str = ""
    pairing_token: str = ""

    def to_public_dict(self) -> dict[str, Any]:
        """Return config dict with secrets masked for GET /api/config."""
        data = asdict(self)
        data["llm_api_key"] = SECRET_MASK if self.llm_api_key else ""
        return data


def _coerce_config(raw: dict[str, Any]) -> EchoBeanConfig:
    defaults = EchoBeanConfig()
    sync_dirs_raw = raw.get("sync_dirs", defaults.sync_dirs)
    if isinstance(sync_dirs_raw, list):
        sync_dirs = [str(x).strip() for x in sync_dirs_raw if str(x).strip()]
    else:
        sync_dirs = list(defaults.sync_dirs)

    return EchoBeanConfig(
        obsidian_vault_dir=str(raw.get("obsidian_vault_dir") or defaults.obsidian_vault_dir),
        notebooklm_dir=str(raw.get("notebooklm_dir") or defaults.notebooklm_dir),
        sync_dirs=sync_dirs,
        asr_engine=str(raw.get("asr_engine") or defaults.asr_engine),
        asr_model=str(raw.get("asr_model") if raw.get("asr_model") is not None else defaults.asr_model),
        llm_provider=str(raw.get("llm_provider") or defaults.llm_provider),
        llm_base_url=str(raw.get("llm_base_url") or defaults.llm_base_url),
        llm_model=str(raw.get("llm_model") or defaults.llm_model),
        llm_api_key=str(raw.get("llm_api_key") if raw.get("llm_api_key") is not None else defaults.llm_api_key),
        pairing_token=str(raw.get("pairing_token") if raw.get("pairing_token") is not None else defaults.pairing_token),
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
            if key == "llm_api_key" and value == SECRET_MASK:
                # Preserve existing secret when client submits masked placeholder
                continue
            merged[key] = value
        updated = _coerce_config(merged)
        save_config(updated)
        return updated
