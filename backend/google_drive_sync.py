"""Google Drive dual-mode sync (Google Drive for Desktop mirror + rclone remote copy)."""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import threading
import time
from pathlib import Path
from typing import Any

from backend.asr import find_binary
from backend.config import (
    EchoBeanConfig,
    get_cloud_storage_root,
    resolve_gdrive_writable_dirs,
    resolve_path,
)

_OBSIDIAN_SUBDIRS = ("Daily", "Meetings", "Clips", "Sources")
_RCLONE_CACHE_TTL_SEC = 30.0
_RCLONE_CACHE_LOCK = threading.RLock()
_RCLONE_CACHE: dict[str, Any] = {
    "key": None,
    "ts": 0.0,
    "value": (False, []),
}


def invalidate_rclone_cache() -> None:
    """Clear cached rclone status probe so the next check refreshes immediately."""
    with _RCLONE_CACHE_LOCK:
        _RCLONE_CACHE["key"] = None
        _RCLONE_CACHE["ts"] = 0.0
        _RCLONE_CACHE["value"] = (False, [])


def detect_desktop_drive_dirs() -> list[str]:
    """Return writable GoogleDrive-*/{我的云端硬盘,My Drive} paths on macOS."""
    cloud_root = get_cloud_storage_root()
    if not cloud_root.is_dir():
        return []
    found: list[Path] = []
    try:
        for entry in sorted(cloud_root.iterdir(), key=lambda p: p.name.lower()):
            if entry.name.startswith(".") or not entry.is_dir():
                continue
            if entry.name.startswith("GoogleDrive-"):
                found.extend(resolve_gdrive_writable_dirs(entry))
    except OSError:
        return []
    return [str(p) for p in found]


def _find_rclone_binary() -> str | None:
    if os.environ.get("ECHOBEAN_DISABLE_RCLONE", "") == "1":
        return None
    return find_binary("rclone", ("/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"))


def _parse_rclone_drive_types(rclone_bin: str) -> set[str]:
    """Return remote names (with trailing ':') whose rclone config type is 'drive'."""
    drive_remotes: set[str] = set()
    try:
        proc = subprocess.run(
            [rclone_bin, "config", "show"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return drive_remotes
    if proc.returncode != 0:
        return drive_remotes

    current_section = ""
    for line in proc.stdout.splitlines():
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            current_section = stripped[1:-1].strip()
        elif current_section and stripped.lower().startswith("type") and "=" in stripped:
            _, val = stripped.split("=", 1)
            if val.strip().lower() == "drive":
                drive_remotes.add(f"{current_section}:")
    return drive_remotes


def detect_rclone_remotes(*, force: bool = False) -> tuple[bool, list[str]]:
    """Locate rclone and return (rclone_available, remotes) with 30s TTL caching."""
    rclone_bin = _find_rclone_binary()
    if not rclone_bin:
        return False, []

    cache_key = (
        os.environ.get("ECHOBEAN_DISABLE_RCLONE", ""),
        rclone_bin,
        id(subprocess.run),
    )
    now = time.monotonic()
    if not force:
        with _RCLONE_CACHE_LOCK:
            if (
                _RCLONE_CACHE["key"] == cache_key
                and (now - float(_RCLONE_CACHE["ts"])) < _RCLONE_CACHE_TTL_SEC
            ):
                avail, cached_remotes = _RCLONE_CACHE["value"]
                return bool(avail), list(cached_remotes)

    try:
        proc = subprocess.run(
            [rclone_bin, "listremotes"],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return False, []

    if proc.returncode != 0:
        return False, []

    remotes = [line.strip() for line in proc.stdout.splitlines() if line.strip()]
    if not remotes:
        result = (True, [])
        with _RCLONE_CACHE_LOCK:
            _RCLONE_CACHE["key"] = cache_key
            _RCLONE_CACHE["ts"] = time.monotonic()
            _RCLONE_CACHE["value"] = (True, [])
        return result

    drive_types = _parse_rclone_drive_types(rclone_bin)
    remotes.sort(
        key=lambda r: (
            0 if (r in drive_types or r.lower().startswith("gdrive")) else 1,
            r.lower(),
        )
    )
    with _RCLONE_CACHE_LOCK:
        _RCLONE_CACHE["key"] = cache_key
        _RCLONE_CACHE["ts"] = time.monotonic()
        _RCLONE_CACHE["value"] = (True, list(remotes))
    return True, remotes


def _resolve_desktop_dirs(cfg: EchoBeanConfig) -> list[str]:
    detected = detect_desktop_drive_dirs()
    configured = (cfg.gdrive_desktop_dir or "").strip()
    if not configured:
        return detected
    resolved = resolve_path(configured)
    if resolved.name.startswith("GoogleDrive-") and not os.access(resolved, os.W_OK):
        writable = resolve_gdrive_writable_dirs(resolved)
        if writable:
            resolved = writable[0]
    if resolved.is_dir() and os.access(resolved, os.W_OK):
        resolved_str = str(resolved)
        return [resolved_str] + [d for d in detected if d != resolved_str]
    return detected


def _normalize_remote(remote: str) -> str:
    clean = remote.strip()
    if clean and ":" not in clean:
        clean += ":"
    return clean


def get_gdrive_status(cfg: EchoBeanConfig) -> dict[str, Any]:
    """Return Google Drive dual-mode readiness and actionable setup hints."""
    desktop_dirs = _resolve_desktop_dirs(cfg)
    desktop_available = len(desktop_dirs) > 0

    rclone_available, rclone_remotes = detect_rclone_remotes()
    configured_remote = _normalize_remote(cfg.gdrive_rclone_remote or "")
    if configured_remote and configured_remote not in rclone_remotes and rclone_available:
        rclone_remotes = [configured_remote] + rclone_remotes
    rclone_usable = rclone_available and len(rclone_remotes) > 0

    remote_folder = _sanitize_remote_folder(cfg.gdrive_remote_folder or "Echooooo")
    mode = (cfg.gdrive_mode or "auto").strip().lower()

    if not cfg.gdrive_enabled or mode == "disabled":
        active_mode = "disabled"
        setup_hint = ""
    elif mode == "desktop":
        active_mode = "desktop" if desktop_available else "none"
        setup_hint = (
            ""
            if desktop_available
            else "未检测到可写的 Google Drive 桌面端目录（我的云端硬盘 / My Drive），请安装并登录 Google Drive for Desktop 或在设置中指定本地目录。"
        )
    elif mode == "rclone":
        active_mode = "rclone" if rclone_usable else "none"
        setup_hint = (
            ""
            if rclone_usable
            else "rclone 未安装或未配置 Google Drive remote，请运行 brew install rclone && rclone config 添加（例如 gdrive-main:）。"
        )
    else:
        if desktop_available and rclone_usable:
            active_mode = "both"
            setup_hint = ""
        elif desktop_available:
            active_mode = "desktop"
            setup_hint = ""
        elif rclone_usable:
            active_mode = "rclone"
            setup_hint = ""
        else:
            active_mode = "none"
            if rclone_available and not rclone_remotes:
                setup_hint = (
                    "已检测到 rclone 但尚未配置 remote，也未发现 Google Drive 桌面端挂载目录。"
                    "请运行 rclone config 添加 Google Drive remote，或安装 Google Drive for Desktop。"
                )
            else:
                setup_hint = (
                    "未检测到 Google Drive 桌面端目录（我的云端硬盘 / My Drive）或可用的 rclone remote。"
                    "请安装 Google Drive for Desktop 并登录，或运行 brew install rclone && rclone config。"
                )

    return {
        "desktop_available": desktop_available,
        "desktop_dirs": desktop_dirs,
        "rclone_available": rclone_available,
        "rclone_remotes": rclone_remotes,
        "active_mode": active_mode,
        "remote_folder": remote_folder,
        "setup_hint": setup_hint,
    }


def _collect_sync_items(cfg: EchoBeanConfig, date_str: str | None = None) -> list[tuple[Path, str]]:
    """Collect (src_path, rel_subpath) for Obsidian Daily/Clips/Sources and NotebookLM_Sources."""
    items: list[tuple[Path, str]] = []
    vault_dir = resolve_path(cfg.obsidian_vault_dir)
    nlm_dir = resolve_path(cfg.notebooklm_dir)

    for subdir in _OBSIDIAN_SUBDIRS:
        sub_path = vault_dir / subdir
        if not sub_path.is_dir():
            continue
        if date_str:
            if subdir == "Daily":
                candidates = [sub_path / f"{date_str}.md"]
            elif subdir == "Sources":
                candidates = [sub_path / f"{date_str}_Sources.md"]
            else:
                candidates = sorted(sub_path.glob(f"{date_str}_*.md"))
            for p in candidates:
                if p.is_file():
                    items.append((p, f"{subdir}/{p.name}"))
        else:
            for p in sorted(sub_path.rglob("*.md")):
                if p.is_file() and not p.name.startswith("."):
                    rel = p.relative_to(vault_dir).as_posix()
                    items.append((p, rel))

    if nlm_dir.is_dir():
        for p in sorted(nlm_dir.iterdir()):
            if p.is_file() and not p.name.startswith(".") and p.suffix.lower() == ".md":
                items.append((p, f"NotebookLM_Sources/{p.name}"))

    return items


def _sanitize_remote_folder(raw: str) -> str:
    cleaned = (raw or "").strip().replace("\\", "/")
    parts = [p.strip() for p in cleaned.split("/") if p.strip() and p.strip() not in (".", "..")]
    return "/".join(parts) or "Echooooo"


def _is_safe_rclone_remote(remote: str) -> bool:
    clean = (remote or "").strip()
    if not clean or clean.startswith("-"):
        return False
    return bool(re.fullmatch(r"[A-Za-z0-9_.-]+:", clean))


def _sync_desktop(
    items: list[tuple[Path, str]],
    desktop_dir: str,
    remote_folder: str,
) -> tuple[list[str], list[str]]:
    synced: list[str] = []
    errors: list[str] = []
    safe_folder = _sanitize_remote_folder(remote_folder)
    desktop_root = Path(desktop_dir).resolve()
    base = (desktop_root / safe_folder).resolve()
    if not base.is_relative_to(desktop_root):
        return [], [f"invalid remote folder: {remote_folder}"]
    for src_path, rel_subpath in items:
        dest = (base / rel_subpath).resolve()
        if not dest.is_relative_to(base):
            errors.append(f"invalid relative path: {rel_subpath}")
            continue
        try:
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src_path, dest)
            synced.append(str(dest))
        except OSError as exc:
            errors.append(f"desktop copy {rel_subpath}: {exc}")
    return synced, errors


def _sync_rclone(
    cfg: EchoBeanConfig,
    items: list[tuple[Path, str]],
    remote: str,
    remote_folder: str,
    date_str: str | None = None,
) -> tuple[list[str], list[str]]:
    rclone_bin = _find_rclone_binary()
    if not rclone_bin:
        return [], ["rclone binary not found"]
    if not _is_safe_rclone_remote(remote):
        return [], [f"invalid rclone remote: {remote}"]
    safe_folder = _sanitize_remote_folder(remote_folder)

    synced: list[str] = []
    errors: list[str] = []

    vault_dir = resolve_path(cfg.obsidian_vault_dir)
    nlm_dir = resolve_path(cfg.notebooklm_dir)

    # Group items by top-level subdir so we issue one clean rclone copy per existing subdir
    present_subdirs: dict[str, list[str]] = {}
    for _, rel in items:
        top, _, rest = rel.partition("/")
        if top and rest:
            present_subdirs.setdefault(top, []).append(rest)

    for subdir, rel_files in present_subdirs.items():
        src_dir = nlm_dir if subdir == "NotebookLM_Sources" else (vault_dir / subdir)
        if not src_dir.is_dir():
            continue
        dest_remote = f"{remote}{safe_folder}/{subdir}"
        cmd = [rclone_bin, "copy", str(src_dir), dest_remote]
        if date_str and subdir in _OBSIDIAN_SUBDIRS:
            pattern = f"{date_str}.md" if subdir == "Daily" else (
                f"{date_str}_Sources.md" if subdir == "Sources" else f"{date_str}_*.md"
            )
            cmd.extend(["--include", pattern])
        try:
            proc = subprocess.run(
                cmd,
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                timeout=90,
                check=False,
            )
        except subprocess.TimeoutExpired:
            errors.append(f"rclone copy {subdir} timed out after 90s")
            continue
        except OSError as exc:
            errors.append(f"rclone copy {subdir} failed: {exc}")
            continue

        if proc.returncode != 0:
            detail = (proc.stderr or proc.stdout or "").strip()[-200:]
            errors.append(f"rclone copy {subdir} failed (code {proc.returncode}): {detail}")
        else:
            for name in rel_files:
                synced.append(f"{dest_remote}/{name}")

    return synced, errors


def sync_to_google_drive(
    cfg: EchoBeanConfig,
    *,
    date_str: str | None = None,
    mode_override: str | None = None,
) -> dict[str, Any]:
    """Sync Echooooo Obsidian and NotebookLM files via Desktop Drive and/or rclone."""
    req_mode = (mode_override or cfg.gdrive_mode or "auto").strip().lower()
    if (not cfg.gdrive_enabled and mode_override is None) or req_mode == "disabled":
        return {
            "ok": False,
            "mode": "disabled",
            "synced_files": [],
            "errors": ["Google Drive 同步已禁用"],
        }

    status = get_gdrive_status(cfg)
    remote_folder = status["remote_folder"]
    desktop_dirs: list[str] = status["desktop_dirs"]
    rclone_available: bool = status["rclone_available"]
    rclone_remotes: list[str] = status["rclone_remotes"]

    chosen_remote = _normalize_remote(cfg.gdrive_rclone_remote or "")
    if not chosen_remote and rclone_remotes:
        chosen_remote = rclone_remotes[0]

    use_desktop = False
    use_rclone = False
    if req_mode == "desktop":
        use_desktop = True
    elif req_mode == "rclone":
        use_rclone = True
    else:
        use_desktop = len(desktop_dirs) > 0
        use_rclone = rclone_available and bool(chosen_remote)

    if not use_desktop and not use_rclone:
        return {
            "ok": False,
            "mode": "none",
            "synced_files": [],
            "errors": [status["setup_hint"] or "没有可用的 Google Drive 同步通道"],
        }

    items = _collect_sync_items(cfg, date_str=date_str)
    synced_files: list[str] = []
    errors: list[str] = []
    executed_modes: list[str] = []

    if use_desktop:
        if not desktop_dirs:
            errors.append("未检测到可写的 Google Drive 桌面端目录")
        else:
            executed_modes.append("desktop")
            d_synced, d_errors = _sync_desktop(items, desktop_dirs[0], remote_folder)
            synced_files.extend(d_synced)
            errors.extend(d_errors)

    if use_rclone:
        if not rclone_available or not chosen_remote:
            errors.append("rclone 未安装或未配置可用的 Google Drive remote")
        else:
            executed_modes.append("rclone")
            r_synced, r_errors = _sync_rclone(
                cfg,
                items,
                chosen_remote,
                remote_folder,
                date_str=date_str,
            )
            synced_files.extend(r_synced)
            errors.extend(r_errors)

    mode_label = "+".join(executed_modes) if executed_modes else "none"
    return {
        "ok": len(errors) == 0 and len(executed_modes) > 0,
        "mode": mode_label,
        "synced_files": list(dict.fromkeys(synced_files)),
        "errors": errors,
    }
