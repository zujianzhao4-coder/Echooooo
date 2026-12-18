"""Persistent configuration, legacy migration, and cloud storage detection for Echooooo."""

from __future__ import annotations

import json
import math
import os
import shutil
import tempfile
import threading
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any

_CONFIG_LOCK = threading.RLock()
_TMPDIR_LOCK = threading.RLock()
SECRET_MASK = "***"


def _is_isolated_config_env() -> bool:
    return bool(
        os.environ.get("ECHOBEAN_CONFIG", "").strip()
        or os.environ.get("ECHOBEAN_DATA_DIR", "").strip()
    )


def get_data_dir() -> Path:
    """Return the runtime data directory (SQLite DB, audio chunks)."""
    env_dir = os.environ.get("ECHOBEAN_DATA_DIR", "").strip()
    if env_dir:
        path = Path(env_dir).expanduser()
    else:
        echooooo_dir = Path.home() / ".local" / "share" / "echooooo"
        legacy_dir = Path.home() / ".local" / "share" / "echobean"
        if legacy_dir.is_dir() and not echooooo_dir.exists():
            path = legacy_dir
        else:
            path = echooooo_dir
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
    return Path.home() / ".config" / "echooooo" / "config.json"


def resolve_path(raw: str | Path) -> Path:
    """Expand ~ and environment variables cleanly."""
    return Path(os.path.expandvars(str(raw))).expanduser()


_EPHEMERAL_TMP_MARKERS = ("/tmp/oacp-", "/private/tmp/oacp-")


def _is_ephemeral_runner_tmpdir(raw: str) -> bool:
    norm = raw.replace("\\", "/")
    return any(marker in norm for marker in _EPHEMERAL_TMP_MARKERS)


def _is_writable_dir(path: Path) -> bool:
    try:
        return path.is_dir() and os.access(path, os.W_OK | os.X_OK)
    except OSError:
        return False


def ensure_writable_tempdir() -> Path:
    """Return a verified writable temp directory, healing missing or ephemeral TMPDIR at runtime."""
    with _TMPDIR_LOCK:
        env_tmp = (os.environ.get("TMPDIR") or "").strip()
        if env_tmp:
            if not _is_ephemeral_runner_tmpdir(env_tmp):
                cand = Path(env_tmp)
                if _is_writable_dir(cand):
                    if tempfile.tempdir and (
                        _is_ephemeral_runner_tmpdir(tempfile.tempdir)
                        or not _is_writable_dir(Path(tempfile.tempdir))
                    ):
                        tempfile.tempdir = str(cand)
                    return cand
        else:
            if tempfile.tempdir:
                cached = Path(tempfile.tempdir)
                if not _is_ephemeral_runner_tmpdir(tempfile.tempdir) and _is_writable_dir(cached):
                    return cached
                tempfile.tempdir = None
            try:
                default_tmp = Path(tempfile.gettempdir())
                if not _is_ephemeral_runner_tmpdir(str(default_tmp)) and _is_writable_dir(default_tmp):
                    return default_tmp
            except OSError:
                pass

        for fallback in (get_data_dir() / "tmp", Path("/tmp")):
            try:
                fallback.mkdir(parents=True, exist_ok=True)
            except OSError:
                continue
            if _is_writable_dir(fallback):
                resolved = str(fallback)
                os.environ["TMPDIR"] = resolved
                for stale_key in ("TEMP", "TMP"):
                    stale_val = (os.environ.get(stale_key) or "").strip()
                    if stale_val and (
                        _is_ephemeral_runner_tmpdir(stale_val)
                        or not _is_writable_dir(Path(stale_val))
                    ):
                        os.environ[stale_key] = resolved
                tempfile.tempdir = resolved
                return fallback

        tempfile.tempdir = None
        return Path(tempfile.gettempdir())


def temporary_directory(prefix: str = "echobean_") -> tempfile.TemporaryDirectory[str]:
    """Create a TemporaryDirectory under a verified writable temp root (auto-heals stale TMPDIR)."""
    return tempfile.TemporaryDirectory(prefix=prefix, dir=str(ensure_writable_tempdir()))


_GDRIVE_SUBFOLDERS = ("我的云端硬盘", "My Drive")
_VALID_GDRIVE_MODES = ("auto", "desktop", "rclone", "disabled")
_VALID_ASR_MODES = ("local", "cloud")
_VALID_ASR_LANGUAGES = ("zh-en", "zh", "en")
_VALID_RECOGNITION_LANGUAGES = ("auto", "zh", "en", "ja", "ko")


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


def _default_obsidian_vault_dir() -> str:
    obsidian_root = Path.home() / "Documents" / "Obsidian Vault"
    if obsidian_root.is_dir():
        return str(obsidian_root / "Echooooo")
    return str(Path.home() / "Documents" / "Echooooo")


def _default_notebooklm_dir() -> str:
    return str(Path.home() / "Documents" / "Echooooo" / "NotebookLM")


@dataclass
class EchoBeanConfig:
    obsidian_enabled: bool = True
    obsidian_vault_dir: str = field(default_factory=_default_obsidian_vault_dir)
    notebooklm_dir: str = field(default_factory=_default_notebooklm_dir)
    sync_dirs: list[str] = field(default_factory=list)
    gdrive_enabled: bool = True
    gdrive_mode: str = "auto"
    gdrive_desktop_dir: str = ""
    gdrive_rclone_remote: str = ""
    gdrive_remote_folder: str = "Echooooo"
    asr_engine: str = "auto"
    asr_model: str = ""
    asr_language: str = "zh-en"
    recognition_language: str = "auto"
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
    plaud_api_base: str = "https://platform.plaud.ai/developer/api"
    plaud_user_id: str = "echobean-user"
    plaud_mcp_url: str = "https://mcp.plaud.ai/mcp"
    plaud_auto_sync_enabled: bool = False
    plaud_prefer_local_asr: bool = False
    voice_memos_enabled: bool = False
    voice_memos_dir: str = ""
    voice_memos_since_ts: float = 0.0
    voice_memos_prefer_apple_transcript: bool = True
    voice_memos_poll_sec: int = 15
    feishu_enabled: bool = False
    feishu_webhook_url: str = ""
    feishu_webhook_secret: str = ""
    feishu_auto_push_daily: bool = False
    feishu_app_id: str = ""
    feishu_app_secret: str = ""
    feishu_domain: str = "feishu"
    feishu_bitable_app_token: str = ""
    feishu_bitable_table_id: str = ""
    feishu_doc_folder_token: str = ""
    feishu_use_lark_cli: bool = True
    generic_webhook_url: str = ""
    auto_summarize_enabled: bool = True
    auto_summarize_debounce_sec: int = 45
    auto_polish_after_transcribe: bool = False
    session_gap_minutes: int = 15
    glossary_enabled: bool = True

    def to_public_dict(self) -> dict[str, Any]:
        """Return config dict with secrets masked for GET /api/config."""
        data = asdict(self)
        data["llm_api_key"] = SECRET_MASK if self.llm_api_key else ""
        data["asr_cloud_api_key"] = SECRET_MASK if self.asr_cloud_api_key else ""
        data["plaud_api_key"] = SECRET_MASK if self.plaud_api_key else ""
        data["feishu_app_secret"] = SECRET_MASK if self.feishu_app_secret else ""
        data["feishu_webhook_secret"] = SECRET_MASK if self.feishu_webhook_secret else ""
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

    raw_rec_lang = str(raw.get("recognition_language") or defaults.recognition_language).strip().lower()
    recognition_language = (
        raw_rec_lang if raw_rec_lang in _VALID_RECOGNITION_LANGUAGES else defaults.recognition_language
    )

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

    auto_sum_raw = raw.get("auto_summarize_debounce_sec", defaults.auto_summarize_debounce_sec)
    try:
        auto_sum_sec = max(1, min(1800, int(auto_sum_raw)))
    except (TypeError, ValueError):
        auto_sum_sec = defaults.auto_summarize_debounce_sec

    vm_poll_raw = raw.get("voice_memos_poll_sec", defaults.voice_memos_poll_sec)
    try:
        vm_poll_sec = max(5, min(600, int(vm_poll_raw)))
    except (TypeError, ValueError):
        vm_poll_sec = defaults.voice_memos_poll_sec

    vm_since_raw = raw.get("voice_memos_since_ts", defaults.voice_memos_since_ts)
    try:
        parsed_since = float(vm_since_raw or 0.0)
        vm_since_ts = max(0.0, parsed_since) if math.isfinite(parsed_since) else 0.0
    except (TypeError, ValueError):
        vm_since_ts = 0.0

    raw_gap = raw.get("session_gap_minutes", defaults.session_gap_minutes)
    try:
        if isinstance(raw_gap, bool):
            session_gap = defaults.session_gap_minutes
        elif isinstance(raw_gap, (int, float)):
            session_gap = int(raw_gap) if math.isfinite(float(raw_gap)) else defaults.session_gap_minutes
        else:
            session_gap = int(str(raw_gap).strip())
    except (TypeError, ValueError, OverflowError):
        session_gap = defaults.session_gap_minutes
    session_gap = max(2, min(180, session_gap))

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
        recognition_language=recognition_language,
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
        plaud_user_id=str(
            raw.get("plaud_user_id") if raw.get("plaud_user_id") is not None else defaults.plaud_user_id
        ).strip()
        or defaults.plaud_user_id,
        plaud_mcp_url=str(
            raw.get("plaud_mcp_url") if raw.get("plaud_mcp_url") is not None else defaults.plaud_mcp_url
        )
        .strip()
        .rstrip("/")
        or defaults.plaud_mcp_url,
        plaud_auto_sync_enabled=_coerce_bool(
            raw.get("plaud_auto_sync_enabled"), defaults.plaud_auto_sync_enabled
        ),
        plaud_prefer_local_asr=_coerce_bool(
            raw.get("plaud_prefer_local_asr"), defaults.plaud_prefer_local_asr
        ),
        voice_memos_enabled=_coerce_bool(raw.get("voice_memos_enabled"), defaults.voice_memos_enabled),
        voice_memos_dir=str(
            raw.get("voice_memos_dir") if raw.get("voice_memos_dir") is not None else defaults.voice_memos_dir
        ).strip(),
        voice_memos_since_ts=vm_since_ts,
        voice_memos_prefer_apple_transcript=_coerce_bool(
            raw.get("voice_memos_prefer_apple_transcript"),
            defaults.voice_memos_prefer_apple_transcript,
        ),
        voice_memos_poll_sec=vm_poll_sec,
        feishu_enabled=_coerce_bool(raw.get("feishu_enabled"), defaults.feishu_enabled),
        feishu_webhook_url=str(
            raw.get("feishu_webhook_url") if raw.get("feishu_webhook_url") is not None else defaults.feishu_webhook_url
        ).strip(),
        feishu_webhook_secret=str(
            raw.get("feishu_webhook_secret")
            if raw.get("feishu_webhook_secret") is not None
            else defaults.feishu_webhook_secret
        ).strip(),
        feishu_auto_push_daily=_coerce_bool(
            raw.get("feishu_auto_push_daily"), defaults.feishu_auto_push_daily
        ),
        feishu_app_id=str(
            raw.get("feishu_app_id") if raw.get("feishu_app_id") is not None else defaults.feishu_app_id
        ).strip(),
        feishu_app_secret=str(
            raw.get("feishu_app_secret")
            if raw.get("feishu_app_secret") is not None
            else defaults.feishu_app_secret
        ).strip(),
        feishu_domain=str(
            raw.get("feishu_domain") if raw.get("feishu_domain") is not None else defaults.feishu_domain
        )
        .strip()
        .rstrip("/")
        or defaults.feishu_domain,
        feishu_bitable_app_token=str(
            raw.get("feishu_bitable_app_token")
            if raw.get("feishu_bitable_app_token") is not None
            else defaults.feishu_bitable_app_token
        ).strip(),
        feishu_bitable_table_id=str(
            raw.get("feishu_bitable_table_id")
            if raw.get("feishu_bitable_table_id") is not None
            else defaults.feishu_bitable_table_id
        ).strip(),
        feishu_doc_folder_token=str(
            raw.get("feishu_doc_folder_token")
            if raw.get("feishu_doc_folder_token") is not None
            else defaults.feishu_doc_folder_token
        ).strip(),
        feishu_use_lark_cli=_coerce_bool(raw.get("feishu_use_lark_cli"), defaults.feishu_use_lark_cli),
        generic_webhook_url=str(
            raw.get("generic_webhook_url")
            if raw.get("generic_webhook_url") is not None
            else defaults.generic_webhook_url
        ).strip(),
        auto_summarize_enabled=_coerce_bool(
            raw.get("auto_summarize_enabled"), defaults.auto_summarize_enabled
        ),
        auto_summarize_debounce_sec=auto_sum_sec,
        auto_polish_after_transcribe=_coerce_bool(
            raw.get("auto_polish_after_transcribe"), defaults.auto_polish_after_transcribe
        ),
        session_gap_minutes=session_gap,
        glossary_enabled=_coerce_bool(
            raw.get("glossary_enabled"), defaults.glossary_enabled
        ),
    )


def _load_raw_config_dict(cfg_path: Path) -> dict[str, Any]:
    try:
        raw = json.loads(cfg_path.read_text(encoding="utf-8"))
        return raw if isinstance(raw, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def _copy_file_atomic_if_missing(src: Path, dest: Path) -> bool:
    """Copy src to dest safely via temp file without overwriting any existing target."""
    if dest.exists() or dest.is_symlink():
        return False
    try:
        dest.parent.mkdir(parents=True, exist_ok=True)
        if src.is_symlink():
            os.symlink(os.readlink(src), dest)
            return True
        tmp_path = dest.with_name(f".{dest.name}.tmp.{os.getpid()}.{threading.get_ident()}")
        try:
            shutil.copy2(src, tmp_path)
            if dest.exists() or dest.is_symlink():
                return False
            tmp_path.replace(dest)
            return True
        finally:
            tmp_path.unlink(missing_ok=True)
    except OSError:
        return False


def _is_legacy_obsidian_vault_path(path: Path) -> bool:
    parts = path.parts
    if len(parts) < 2:
        return False
    return parts[-2:] == ("Obsidian Vault", "EchoBean") or parts[-2:] == ("Documents", "EchoBean")


def _is_legacy_notebooklm_path(path: Path) -> bool:
    parts = path.parts
    return len(parts) >= 3 and parts[-3:] == ("Documents", "EchoBean", "NotebookLM_Sources")


def _migrate_directory_no_overwrite(old_dir: Path, new_dir: Path) -> bool:
    """Safely migrate old_dir into new_dir without overwriting any conflicting files."""
    if new_dir.exists() and not new_dir.is_dir():
        return False

    src_dirs: list[Path] = []
    src_files: list[Path] = []
    try:
        for dirpath, dirnames, filenames in os.walk(old_dir):
            cur = Path(dirpath)
            for dname in dirnames:
                src_dirs.append((cur / dname).relative_to(old_dir))
            for fname in filenames:
                src_files.append((cur / fname).relative_to(old_dir))
    except OSError:
        return False

    if not new_dir.exists():
        try:
            new_dir.parent.mkdir(parents=True, exist_ok=True)
            old_dir.rename(new_dir)
            if new_dir.is_dir() and all(
                (new_dir / rel).exists() or (new_dir / rel).is_symlink() for rel in src_files
            ):
                return True
        except OSError:
            pass

    if new_dir.exists() and not new_dir.is_dir():
        return False

    try:
        new_dir.mkdir(parents=True, exist_ok=True)
        for rel_d in src_dirs:
            target_d = new_dir / rel_d
            if not target_d.exists() and not target_d.is_symlink():
                target_d.mkdir(parents=True, exist_ok=True)
    except OSError:
        return False

    for rel_f in src_files:
        src_f = old_dir / rel_f
        dest_f = new_dir / rel_f
        if dest_f.exists() or dest_f.is_symlink():
            continue
        _copy_file_atomic_if_missing(src_f, dest_f)

    return all((new_dir / rel).exists() or (new_dir / rel).is_symlink() for rel in src_files)


def _copy_markdown_files_no_overwrite(old_dir: Path, new_dir: Path) -> bool:
    """Safely copy .md files from old_dir into new_dir without overwriting conflicts."""
    if new_dir.exists() and not new_dir.is_dir():
        return False
    try:
        md_files = [
            p
            for p in sorted(old_dir.rglob("*"))
            if (p.is_file() or p.is_symlink()) and p.suffix.lower() == ".md"
        ]
    except OSError:
        return False

    if not md_files:
        return True

    try:
        new_dir.mkdir(parents=True, exist_ok=True)
    except OSError:
        return False

    for src_f in md_files:
        rel_f = src_f.relative_to(old_dir)
        dest_f = new_dir / rel_f
        if dest_f.exists() or dest_f.is_symlink():
            continue
        _copy_file_atomic_if_missing(src_f, dest_f)

    return all(
        (new_dir / src_f.relative_to(old_dir)).exists()
        or (new_dir / src_f.relative_to(old_dir)).is_symlink()
        for src_f in md_files
    )


def migrate_legacy_defaults_if_needed(
    cfg: EchoBeanConfig | None = None,
    *,
    persist: bool = True,
) -> EchoBeanConfig:
    """Upgrade legacy EchoBean default paths/settings cleanly to Echooooo without data loss."""
    with _CONFIG_LOCK:
        if cfg is None:
            cfg_path = get_config_path()
            if not cfg_path.exists():
                cfg = EchoBeanConfig()
            else:
                cfg = _coerce_config(_load_raw_config_dict(cfg_path))

        changed = False

        # Migrate NotebookLM before Obsidian in case Obsidian was ~/Documents/EchoBean
        raw_nlm = (cfg.notebooklm_dir or "").strip()
        if raw_nlm:
            old_nlm = resolve_path(raw_nlm)
            if _is_legacy_notebooklm_path(old_nlm):
                new_nlm = old_nlm.parent.parent / "Echooooo" / "NotebookLM"
                if old_nlm.is_dir():
                    if _copy_markdown_files_no_overwrite(old_nlm, new_nlm):
                        cfg.notebooklm_dir = str(new_nlm)
                        changed = True
                elif not (new_nlm.exists() and not new_nlm.is_dir()):
                    cfg.notebooklm_dir = str(new_nlm)
                    changed = True

        raw_obs = (cfg.obsidian_vault_dir or "").strip()
        if raw_obs:
            old_obs = resolve_path(raw_obs)
            if _is_legacy_obsidian_vault_path(old_obs):
                new_obs = old_obs.parent / "Echooooo"
                if old_obs.is_dir():
                    if _migrate_directory_no_overwrite(old_obs, new_obs):
                        cfg.obsidian_vault_dir = str(new_obs)
                        changed = True
                elif not (new_obs.exists() and not new_obs.is_dir()):
                    cfg.obsidian_vault_dir = str(new_obs)
                    changed = True

        if (cfg.gdrive_remote_folder or "").strip() == "EchoBean":
            cfg.gdrive_remote_folder = "Echooooo"
            changed = True

        if changed and persist:
            save_config(cfg)
        return cfg


def load_config() -> EchoBeanConfig:
    """Load config from disk, migrating legacy EchoBean config/defaults smoothly on first load."""
    with _CONFIG_LOCK:
        cfg_path = get_config_path()
        isolated = _is_isolated_config_env()
        if not isolated and not cfg_path.exists():
            legacy_cfg_path = Path.home() / ".config" / "echobean" / "config.json"
            if legacy_cfg_path.is_file():
                _copy_file_atomic_if_missing(legacy_cfg_path, cfg_path)

        if not cfg_path.exists():
            cfg = EchoBeanConfig()
            save_config(cfg)
            return cfg
        raw = _load_raw_config_dict(cfg_path)
        cfg = _coerce_config(raw)
        if not isolated:
            cfg = migrate_legacy_defaults_if_needed(cfg, persist=True)
        return cfg


def save_config(cfg: EchoBeanConfig) -> None:
    """Persist config atomically to disk with owner-only permissions (0600)."""
    with _CONFIG_LOCK:
        cfg_path = get_config_path()
        cfg_path.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = cfg_path.with_suffix(".json.tmp")
        tmp_path.write_text(
            json.dumps(asdict(cfg), ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        try:
            os.chmod(tmp_path, 0o600)
        except OSError:
            pass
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
            if key in (
                "llm_api_key",
                "asr_cloud_api_key",
                "plaud_api_key",
                "feishu_app_secret",
                "feishu_webhook_secret",
            ) and value == SECRET_MASK:
                # Preserve existing secret when client submits masked placeholder
                continue
            merged[key] = value
        updated = _coerce_config(merged)
        save_config(updated)
        return updated
