"""Zero-friction self-diagnostics, local LLM discovery, and crash/maintenance repair."""

from __future__ import annotations

import os
import shutil
import threading
import time
from pathlib import Path
from typing import Any, Callable
from urllib.parse import urlparse

import httpx

from backend import __version__, asr, environment, event_bus, models_manager, storage, summarizer, video_clip
from backend.config import (
    EchoBeanConfig,
    ensure_writable_tempdir,
    get_data_dir,
    load_config,
    resolve_path,
)

_LOCAL_LLM_CACHE_TTL_SEC = 30.0
_LOCAL_LLM_CACHE_LOCK = threading.RLock()
_LOCAL_LLM_CACHE: dict[str, Any] = {
    "key": None,
    "ts": 0.0,
    "value": [],
}

_VALID_REPAIR_ACTIONS = (
    "all",
    "recover_stuck_tasks",
    "vacuum_db",
    "clean_temp",
    "detect_local_llm",
    "download_asr_model",
    "deploy_ffmpeg",
    "deploy_yt_dlp",
)


def invalidate_local_llm_cache() -> None:
    with _LOCAL_LLM_CACHE_LOCK:
        _LOCAL_LLM_CACHE["key"] = None
        _LOCAL_LLM_CACHE["ts"] = 0.0
        _LOCAL_LLM_CACHE["value"] = []


def detect_local_llm_candidates(
    *,
    force: bool = False,
    timeout_sec: float = 0.35,
) -> list[dict[str, Any]]:
    """Fast non-blocking probe of Ollama (11434) and LM Studio (1234) with 30s TTL cache."""
    disable_flag = os.environ.get("ECHOBEAN_DISABLE_LOCAL_LLM_PROBE", "")
    if disable_flag == "1":
        return []

    cache_key = (disable_flag, id(httpx.Client))
    now = time.monotonic()
    if not force:
        with _LOCAL_LLM_CACHE_LOCK:
            if (
                _LOCAL_LLM_CACHE["key"] == cache_key
                and (now - float(_LOCAL_LLM_CACHE["ts"])) < _LOCAL_LLM_CACHE_TTL_SEC
            ):
                return [dict(item) for item in _LOCAL_LLM_CACHE["value"]]

    candidates: list[dict[str, Any]] = []
    try:
        with httpx.Client(timeout=timeout_sec, trust_env=False) as client:
            # 1. Ollama local API
            try:
                resp = client.get("http://127.0.0.1:11434/api/tags")
                if resp.status_code == 200:
                    payload = resp.json() if resp.content else {}
                    models = [
                        str(m.get("name") or "").strip()
                        for m in (payload.get("models") or [])
                        if isinstance(m, dict) and str(m.get("name") or "").strip()
                    ]
                    candidates.append(
                        {
                            "provider": "ollama",
                            "name": "Ollama (本机)",
                            "base_url": "http://127.0.0.1:11434/v1",
                            "models": models[:20],
                            "default_model": models[0] if models else "",
                        }
                    )
            except Exception:
                pass

            # 2. LM Studio local OpenAI-compatible server
            try:
                resp = client.get("http://127.0.0.1:1234/v1/models")
                if resp.status_code == 200:
                    payload = resp.json() if resp.content else {}
                    models = [
                        str(m.get("id") or "").strip()
                        for m in (payload.get("data") or [])
                        if isinstance(m, dict) and str(m.get("id") or "").strip()
                    ]
                    candidates.append(
                        {
                            "provider": "lmstudio",
                            "name": "LM Studio (本机)",
                            "base_url": "http://127.0.0.1:1234/v1",
                            "models": models[:20],
                            "default_model": models[0] if models else "",
                        }
                    )
            except Exception:
                pass
    except Exception:
        pass

    with _LOCAL_LLM_CACHE_LOCK:
        _LOCAL_LLM_CACHE["key"] = cache_key
        _LOCAL_LLM_CACHE["ts"] = time.monotonic()
        _LOCAL_LLM_CACHE["value"] = [dict(item) for item in candidates]
    return candidates


def count_stuck_tasks(
    db_path: Path | None = None,
    *,
    active_task_ids: set[str] | None = None,
) -> int:
    """Count tasks stuck in queued/processing states, excluding actively executing tasks."""
    active = active_task_ids or set()
    rows = storage.list_tasks_by_statuses(("queued", "processing"), db_path=db_path)
    return sum(1 for row in rows if str(row.get("id") or "") not in active)


def recover_stuck_tasks(
    db_path: Path | None = None,
    *,
    requeue_fn: Callable[[dict[str, Any]], None] | None = None,
    requeue_clips: bool = False,
    active_task_ids: set[str] | None = None,
) -> dict[str, Any]:
    """Recover tasks left in queued/processing from crashed runs without interrupting active workers."""
    active = active_task_ids or set()
    stuck = [
        task
        for task in storage.list_tasks_by_statuses(("queued", "processing"), db_path=db_path)
        if str(task.get("id") or "") not in active
    ]
    requeued_ids: list[str] = []
    recovered_ids: list[str] = []

    for task in stuck:
        task_id = str(task["id"])
        kind = str(task.get("kind") or "")
        meta = task.get("metadata") or {}
        attempts = int(meta.get("recovery_attempts") or 0)
        audio_path = task.get("audio_path") or ""
        source_url = (task.get("source_url") or "").strip()

        can_requeue_audio = kind == "audio" and bool(audio_path) and Path(audio_path).is_file()
        can_requeue_clip = (
            requeue_clips
            and kind == "clip"
            and source_url.startswith(("http://", "https://"))
        )

        if requeue_fn is not None and attempts < 1 and (can_requeue_audio or can_requeue_clip):
            updated = storage.update_task(
                task_id,
                db_path=db_path,
                status="queued",
                error=None,
                metadata={
                    "recovery_attempts": attempts + 1,
                    "stage": "queued",
                    "stage_label": "正在恢复上次未完成的任务…",
                    "progress_pct": 5,
                    "recovered_at": storage.now_iso(),
                },
            )
            if updated is not None:
                try:
                    requeue_fn(updated)
                    requeued_ids.append(task_id)
                    continue
                except Exception:
                    pass

        err_msg = "上次运行异常中断，已自动解锁为可重试状态，可点击重新转写或重试。"
        updated_err = storage.update_task(
            task_id,
            db_path=db_path,
            status="error",
            error=err_msg,
            metadata={
                "recovery_attempts": attempts + 1,
                "stage": "error",
                "stage_label": "已解锁（可重试）",
                "progress_pct": 0,
                "recovered_at": storage.now_iso(),
            },
        )
        recovered_ids.append(task_id)
        if updated_err is not None:
            try:
                event_bus.publish(
                    "task.error",
                    {
                        "task_id": task_id,
                        "kind": str(updated_err.get("kind") or kind),
                        "status": "error",
                        "error": err_msg,
                        "task": storage.task_to_api_dict(updated_err),
                    },
                )
            except Exception:
                pass

    return {
        "recovered_count": len(requeued_ids) + len(recovered_ids),
        "requeued_ids": requeued_ids,
        "recovered_ids": recovered_ids,
    }


def clean_temp_files(cfg: EchoBeanConfig | None = None) -> dict[str, Any]:
    """Remove stale Echooooo temporary directories and leftover .tmp artifacts safely."""
    removed_dirs = 0
    removed_files = 0
    now = time.time()
    tmp_roots: list[Path] = []
    seen_tmp_roots: set[str] = set()
    for candidate_root in (ensure_writable_tempdir(), get_data_dir() / "tmp"):
        try:
            key = str(candidate_root.resolve())
        except OSError:
            key = str(candidate_root)
        if key not in seen_tmp_roots and candidate_root.is_dir():
            seen_tmp_roots.add(key)
            tmp_roots.append(candidate_root)

    for tmp_root in tmp_roots:
        try:
            for entry in tmp_root.iterdir():
                if not entry.name.startswith("echobean_"):
                    continue
                try:
                    age = now - entry.stat().st_mtime
                    if age < 600:
                        continue
                    if entry.is_dir():
                        shutil.rmtree(entry, ignore_errors=True)
                        removed_dirs += 1
                    elif entry.is_file():
                        entry.unlink(missing_ok=True)
                        removed_files += 1
                except OSError:
                    continue
        except OSError:
            pass

    audio_dir = get_data_dir() / "audio"
    if audio_dir.is_dir():
        try:
            for entry in audio_dir.iterdir():
                if not entry.is_file():
                    continue
                name = entry.name
                if name.startswith(".") and name.endswith(".tmp"):
                    min_age = 120
                elif ".tmp" in name and not name.startswith("."):
                    min_age = 60
                else:
                    continue
                try:
                    if (now - entry.stat().st_mtime) >= min_age:
                        entry.unlink(missing_ok=True)
                        removed_files += 1
                except OSError:
                    continue
        except OSError:
            pass

    try:
        eff_cfg = cfg or load_config()
    except Exception:
        eff_cfg = None

    if eff_cfg is not None:
        export_dirs: list[Path] = []
        seen_dirs: set[Path] = set()
        candidate_roots: list[Path] = []
        if (eff_cfg.obsidian_vault_dir or "").strip():
            vault_dir = resolve_path(eff_cfg.obsidian_vault_dir)
            candidate_roots.extend(
                [
                    vault_dir,
                    vault_dir / "Daily",
                    vault_dir / "Meetings",
                    vault_dir / "Clips",
                    vault_dir / "Sources",
                ]
            )
        if (eff_cfg.notebooklm_dir or "").strip():
            candidate_roots.append(resolve_path(eff_cfg.notebooklm_dir))
        for cand in candidate_roots:
            try:
                resolved = cand.resolve()
            except OSError:
                continue
            if resolved in seen_dirs or not resolved.is_dir():
                continue
            seen_dirs.add(resolved)
            export_dirs.append(resolved)

        for exp_dir in export_dirs:
            try:
                for entry in exp_dir.glob(".*.tmp"):
                    try:
                        if entry.is_file() and (now - entry.stat().st_mtime) >= 120:
                            entry.unlink(missing_ok=True)
                            removed_files += 1
                    except OSError:
                        continue
            except OSError:
                continue

    return {
        "removed_dirs": removed_dirs,
        "removed_files": removed_files,
    }


def collect_diagnostics(
    cfg: EchoBeanConfig | None = None,
    db_path: Path | None = None,
    *,
    active_task_ids: set[str] | None = None,
) -> dict[str, Any]:
    """Collect structured health checks and repair suggestions for Echooooo."""
    cfg = cfg or load_config()
    asr_status = asr.get_asr_status(cfg)
    yt_mode = video_clip.get_yt_dlp_mode()
    local_llms = detect_local_llm_candidates()
    stuck_count = count_stuck_tasks(db_path, active_task_ids=active_task_ids)

    checks: list[dict[str, Any]] = []

    # 1. yt-dlp mode
    if yt_mode == "cli":
        checks.append(
            {
                "code": "yt_dlp_mode",
                "severity": "ok",
                "title": "视频解析引擎 (yt-dlp CLI)",
                "detail": "系统 yt-dlp 命令行可用，支持主流视频平台字幕与音频提取。",
                "repair_action": None,
            }
        )
    elif yt_mode == "python":
        checks.append(
            {
                "code": "yt_dlp_mode",
                "severity": "ok",
                "title": "视频解析引擎 (内置 Python yt_dlp)",
                "detail": "正在使用进程内 yt_dlp 模块，无需额外安装 Homebrew CLI。",
                "repair_action": None,
            }
        )
    else:
        yt_can_deploy = any(
            m.get("automated")
            for m in environment.YtDlpEnvironmentProvider().inspect(cfg).get("deploy_methods", [])
        )
        checks.append(
            {
                "code": "yt_dlp_mode",
                "severity": "warning",
                "title": "视频解析引擎未就绪",
                "detail": "未检测到 yt-dlp CLI 或 Python yt_dlp 模块，播客与直链音频仍可用，YouTube/Bilibili 需安装 yt-dlp。",
                "repair_action": "deploy_yt_dlp" if yt_can_deploy else None,
            }
        )

    # 2. ffmpeg
    if asr_status.get("ffmpeg_ready"):
        checks.append(
            {
                "code": "ffmpeg",
                "severity": "ok",
                "title": "FFmpeg 音频编解码",
                "detail": "FFmpeg 就绪，支持全格式音视频解码与人声增强。",
                "repair_action": None,
            }
        )
    else:
        ff_can_deploy = any(
            m.get("automated")
            for m in environment.FFmpegEnvironmentProvider().inspect(cfg).get("deploy_methods", [])
        )
        checks.append(
            {
                "code": "ffmpeg",
                "severity": "error",
                "title": "缺少 FFmpeg",
                "detail": "未检测到 ffmpeg，本地录音转码和视频音频提取将不可用。",
                "repair_action": "deploy_ffmpeg" if ff_can_deploy else None,
            }
        )

    # 3. ASR model
    if asr_status.get("asr_ready"):
        checks.append(
            {
                "code": "asr_model",
                "severity": "ok",
                "title": "语音识别模型",
                "detail": f"当前引擎：{asr_status['asr_engine']} ({asr_status.get('asr_model') or 'ready'})。",
                "repair_action": None,
            }
        )
    else:
        checks.append(
            {
                "code": "asr_model",
                "severity": "error",
                "title": "语音识别模型未下载",
                "detail": "本地 SenseVoiceSmall 模型尚未就绪，可一键下载离线语音模型。",
                "repair_action": "download_asr_model",
            }
        )

    # 4. LLM configuration
    provider = (cfg.llm_provider or "auto").strip().lower()
    has_api_key = bool(summarizer._resolve_openai_api_key(cfg))
    llm_host = (urlparse((cfg.llm_base_url or "").strip()).hostname or "").lower()
    is_local_url = llm_host in ("127.0.0.1", "localhost", "::1")
    if provider == "offline":
        checks.append(
            {
                "code": "llm",
                "severity": "info",
                "title": "AI 总结引擎（离线模式）",
                "detail": "当前使用零依赖本地规则提炼，如需深度摘要可配置 API Key 或启用本机 Ollama。",
                "repair_action": "detect_local_llm" if local_llms else None,
            }
        )
    elif has_api_key or is_local_url:
        checks.append(
            {
                "code": "llm",
                "severity": "ok",
                "title": "AI 总结与记忆问答引擎",
                "detail": f"已配置 {provider} ({cfg.llm_model})。",
                "repair_action": None,
            }
        )
    elif local_llms:
        names = " / ".join(c["name"] for c in local_llms)
        checks.append(
            {
                "code": "llm",
                "severity": "info",
                "title": "检测到本机大模型服务",
                "detail": f"未配置云端 API Key，但已发现 {names}，可零费用用于本地 AI 提炼与问答。",
                "repair_action": "detect_local_llm",
            }
        )
    else:
        checks.append(
            {
                "code": "llm",
                "severity": "info",
                "title": "AI 总结引擎（离线兜底）",
                "detail": "尚未配置云端 API Key，系统将自动使用本地离线结构化提炼，不影响核心录音与剪藏。",
                "repair_action": "detect_local_llm",
            }
        )

    # 5. Local LLM discovery
    if local_llms:
        summary_txt = ", ".join(
            f"{c['provider']}({len(c.get('models') or [])} models)" for c in local_llms
        )
        checks.append(
            {
                "code": "local_llm",
                "severity": "ok",
                "title": "本机 LLM 探测",
                "detail": f"发现运行中的本机服务：{summary_txt}。",
                "repair_action": None,
            }
        )
    else:
        checks.append(
            {
                "code": "local_llm",
                "severity": "info",
                "title": "本机 LLM 探测",
                "detail": "未检测到正在运行的 Ollama (11434) 或 LM Studio (1234)。",
                "repair_action": "detect_local_llm",
            }
        )

    # 6. Stuck tasks
    if stuck_count == 0:
        checks.append(
            {
                "code": "stuck_tasks",
                "severity": "ok",
                "title": "后台任务队列",
                "detail": "没有卡住的排队或处理中任务。",
                "repair_action": None,
            }
        )
    else:
        checks.append(
            {
                "code": "stuck_tasks",
                "severity": "warning",
                "title": f"发现 {stuck_count} 条卡住的任务",
                "detail": "存在未完成的排队/处理中任务，点击修复可安全解锁为可重试状态。",
                "repair_action": "recover_stuck_tasks",
            }
        )

    # 7. Disk space
    data_dir = get_data_dir()
    try:
        usage = shutil.disk_usage(data_dir)
        free_gb = round(usage.free / (1024.0 ** 3), 2)
        if free_gb < 0.2:
            disk_sev = "error"
            disk_detail = f"数据目录剩余磁盘空间严重不足（仅剩 {free_gb} GB），请及时清理。"
        elif free_gb < 1.0:
            disk_sev = "warning"
            disk_detail = f"数据目录剩余磁盘空间偏低（{free_gb} GB），建议清理临时文件或释放空间。"
        else:
            disk_sev = "ok"
            disk_detail = f"数据目录剩余可用空间 {free_gb} GB。"
        checks.append(
            {
                "code": "disk",
                "severity": disk_sev,
                "title": "本地存储空间",
                "detail": disk_detail,
                "repair_action": "clean_temp" if disk_sev != "ok" else None,
            }
        )
    except OSError:
        checks.append(
            {
                "code": "disk",
                "severity": "warning",
                "title": "本地存储空间",
                "detail": "无法检测数据目录磁盘剩余空间。",
                "repair_action": None,
            }
        )

    severities = {c["severity"] for c in checks}
    if "error" in severities:
        overall_status = "action_needed"
    elif "warning" in severities:
        overall_status = "degraded"
    else:
        overall_status = "ok"

    return {
        "ok": True,
        "status": overall_status,
        "version": __version__,
        "yt_dlp_mode": yt_mode,
        "stuck_tasks_count": stuck_count,
        "local_llm_candidates": local_llms,
        "local_llm_detected": len(local_llms) > 0,
        "checks": checks,
        "checked_at": storage.now_iso(),
    }


def run_repair(
    action: str,
    cfg: EchoBeanConfig | None = None,
    db_path: Path | None = None,
    *,
    active_task_ids: set[str] | None = None,
) -> dict[str, Any]:
    """Execute one or all zero-friction self-healing repair actions."""
    clean_action = (action or "all").strip().lower() or "all"
    if clean_action not in _VALID_REPAIR_ACTIONS:
        err_msg = f"不支持的修复动作: {clean_action}，可用选项: {', '.join(_VALID_REPAIR_ACTIONS)}"
        return {
            "ok": False,
            "action": clean_action,
            "actions_run": [],
            "recovered_tasks": 0,
            "message": err_msg,
            "error": err_msg,
            "results": {},
        }

    cfg = cfg or load_config()
    results: dict[str, Any] = {}

    if clean_action in ("all", "recover_stuck_tasks"):
        results["recover_stuck_tasks"] = recover_stuck_tasks(
            db_path=db_path,
            active_task_ids=active_task_ids,
        )

    if clean_action in ("all", "clean_temp"):
        results["clean_temp"] = clean_temp_files(cfg=cfg)

    if clean_action in ("all", "vacuum_db"):
        storage.vacuum_db(db_path)
        results["vacuum_db"] = {"ok": True}

    if clean_action in ("all", "detect_local_llm"):
        candidates = detect_local_llm_candidates(force=True)
        results["detect_local_llm"] = {
            "detected": len(candidates) > 0,
            "candidates": candidates,
        }

    if clean_action == "download_asr_model":
        results["download_asr_model"] = models_manager.start_sensevoice_download(
            force=False,
            sync=False,
        )

    if clean_action == "deploy_ffmpeg":
        results["deploy_ffmpeg"] = environment.deploy_environment_target(
            "ffmpeg",
            method="auto",
            sync=False,
            cfg=cfg,
        )

    if clean_action == "deploy_yt_dlp":
        results["deploy_yt_dlp"] = environment.deploy_environment_target(
            "yt_dlp",
            method="auto",
            sync=False,
            cfg=cfg,
        )

    actions_run = list(results.keys())
    recovered_tasks = int((results.get("recover_stuck_tasks") or {}).get("recovered_count") or 0)
    summary_parts: list[str] = []
    if "recover_stuck_tasks" in results:
        summary_parts.append(f"恢复卡住任务 {recovered_tasks} 条")
    if "clean_temp" in results:
        ct = results["clean_temp"]
        summary_parts.append(f"清理临时文件 {int(ct.get('removed_dirs', 0)) + int(ct.get('removed_files', 0))} 项")
    if "vacuum_db" in results:
        summary_parts.append("已完成数据库整理")
    if "detect_local_llm" in results:
        cands = results["detect_local_llm"].get("candidates") or []
        summary_parts.append(f"探测到本机模型服务 {len(cands)} 个" if cands else "未探测到运行中的本机模型服务")
    if "download_asr_model" in results:
        summary_parts.append("已启动离线语音模型下载")
    if "deploy_ffmpeg" in results:
        summary_parts.append("已启动 FFmpeg 部署")
    if "deploy_yt_dlp" in results:
        summary_parts.append("已启动 yt-dlp 部署")
    friendly_message = "；".join(summary_parts) if summary_parts else "自愈检查已完成"

    return {
        "ok": True,
        "action": clean_action,
        "actions_run": actions_run,
        "recovered_tasks": recovered_tasks,
        "message": friendly_message,
        "results": results,
        "diagnostics": collect_diagnostics(
            cfg=cfg,
            db_path=db_path,
            active_task_ids=active_task_ids,
        ),
    }
