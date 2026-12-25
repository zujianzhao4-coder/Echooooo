"""Plaud, Apple Voice Memos, Feishu/Lark, and Watch Folder integration routes."""

from __future__ import annotations

import os
from typing import Any
from urllib.parse import urlparse

from fastapi import APIRouter, Body, HTTPException, Query
from pydantic import BaseModel, Field

router = APIRouter()


class PlaudTokenRequest(BaseModel):
    client_id: str | None = None
    api_key: str | None = None
    api_base: str | None = None
    user_id: str | None = None


class PlaudOAuthStartRequest(BaseModel):
    open_browser: bool = True


class PlaudSyncRequest(BaseModel):
    file_ids: list[str] = Field(default_factory=list)
    limit: int = Field(default=10, ge=1, le=50)
    sync: bool = False


class VoiceMemosSyncRequest(BaseModel):
    unique_ids: list[str] = Field(default_factory=list)
    limit: int = Field(default=10, ge=1, le=50)
    since_epoch: float = 0.0
    sync: bool = False


class FeishuWebhookTestRequest(BaseModel):
    webhook_url: str | None = None
    secret: str | None = None


class FeishuPushDailyRequest(BaseModel):
    date: str | None = None
    webhook_url: str | None = None
    secret: str | None = None
    include_generic: bool = True


class FeishuSyncMinuteRequest(BaseModel):
    url_or_token: str


class FeishuExportRequest(BaseModel):
    date: str | None = None


class WatchFolderScanRequest(BaseModel):
    sync: bool = False


class WatchFolderConfigRequest(BaseModel):
    enabled: bool | None = None
    folders: list[str] | None = None
    poll_sec: int | None = None


def _resolve_plaud_credentials(cfg: Any, req: PlaudTokenRequest) -> tuple[str, str, str, str]:
    from backend import server as _srv

    client_id = (
        (req.client_id or "").strip()
        or (cfg.plaud_client_id or "").strip()
        or os.environ.get("PLAUD_CLIENT_ID", "").strip()
    )
    saved_api_base = (
        (cfg.plaud_api_base or "").strip()
        or os.environ.get("PLAUD_API_BASE", "").strip()
        or "https://platform.plaud.ai/developer/api"
    ).rstrip("/")
    req_api_base = (req.api_base or "").strip().rstrip("/")
    api_base = req_api_base or saved_api_base
    req_key = (req.api_key or "").strip()
    if req_key == _srv.SECRET_MASK:
        req_key = ""
    if req_key:
        api_key = req_key
    elif req_api_base and not _srv.summarizer._same_url_origin(req_api_base, saved_api_base):
        api_key = ""
    else:
        api_key = (
            (cfg.plaud_api_key or "").strip()
            or os.environ.get("PLAUD_API_KEY", "").strip()
        )
    user_id = (
        (req.user_id or "").strip()
        or (cfg.plaud_user_id or "").strip()
        or "echobean-user"
    )
    return client_id, api_key, api_base, user_id


@router.post("/api/integrations/plaud/token")
def api_plaud_token(body: PlaudTokenRequest | None = Body(default=None)) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    req = body or PlaudTokenRequest()
    client_id, api_key, api_base, user_id = _resolve_plaud_credentials(cfg, req)

    if not client_id or not api_key:
        return {
            "ok": False,
            "configured": False,
            "error": "尚未配置 PLAUD_CLIENT_ID 或 PLAUD_API_KEY",
            "setup_guide": "docs/PLAUD_ADAPTER.md",
            "hint": "个人用户可直接使用「Plaud 官方账号一键授权同步」或右侧「自动监听文件夹」免资质接入 Plaud；开发者请在设置填入 Plaud Partner 凭证。",
        }

    parsed_plaud_base = urlparse(api_base)
    plaud_host = (parsed_plaud_base.hostname or "").lower().rstrip(".")
    is_partner_gateway = (
        api_base.endswith("/developer/api")
        or plaud_host in ("platform.plaud.ai", "platform-us.plaud.ai", "platform-eu.plaud.ai", "platform.plaud.cn")
    )
    if is_partner_gateway:
        return _srv.plaud_integration.exchange_partner_user_token(
            client_id=client_id,
            secret_key=api_key,
            api_base=api_base,
            user_id=user_id,
        )

    token_url = f"{api_base}/oauth/token"
    try:
        _srv.video_clip.validate_clip_url(token_url, resolve_dns=True)
    except _srv.video_clip.ClipError as exc:
        return {
            "ok": False,
            "configured": True,
            "error": str(exc),
            "setup_guide": "docs/PLAUD_ADAPTER.md",
        }
    try:
        resp = _srv.httpx.post(
            token_url,
            json={
                "client_id": client_id,
                "client_secret": api_key,
                "grant_type": "client_credentials",
            },
            headers={
                "X-API-Key": api_key,
                "Accept": "application/json",
            },
            timeout=10.0,
        )
        resp.raise_for_status()
        payload = resp.json() if resp.content else {}
        if not isinstance(payload, dict):
            raise ValueError("Invalid JSON token response from Plaud API")
        nested = payload.get("data") if isinstance(payload.get("data"), dict) else {}
        access_token = str(payload.get("access_token") or nested.get("access_token") or "").strip()
        expires_in = payload.get("expires_in") or nested.get("expires_in") or 7200
        if not access_token:
            err_msg = str(payload.get("error_description") or payload.get("message") or payload.get("error") or "Missing access_token")
            return {
                "ok": False,
                "configured": True,
                "error": err_msg,
                "setup_guide": "docs/PLAUD_ADAPTER.md",
            }
        return {
            "ok": True,
            "configured": True,
            "access_token": access_token,
            "expires_in": int(expires_in),
            "token_type": str(payload.get("token_type") or nested.get("token_type") or "Bearer"),
        }
    except Exception as exc:
        return {
            "ok": False,
            "configured": True,
            "error": str(exc).strip()[:300],
            "setup_guide": "docs/PLAUD_ADAPTER.md",
        }


@router.post("/api/integrations/plaud/partner-token")
def api_plaud_partner_token(body: PlaudTokenRequest | None = Body(default=None)) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    req = body or PlaudTokenRequest()
    client_id, api_key, api_base, user_id = _resolve_plaud_credentials(cfg, req)
    return _srv.plaud_integration.exchange_partner_user_token(
        client_id=client_id,
        secret_key=api_key,
        api_base=api_base,
        user_id=user_id,
    )


@router.get("/api/integrations/plaud/oauth/status")
def api_plaud_oauth_status() -> dict[str, Any]:
    from backend import server as _srv

    return {"ok": True, **_srv.plaud_integration.get_plaud_oauth_status()}


@router.post("/api/integrations/plaud/oauth/start")
def api_plaud_oauth_start(body: PlaudOAuthStartRequest | None = Body(default=None)) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    req = body or PlaudOAuthStartRequest()
    return _srv.plaud_integration.start_plaud_oauth_login(cfg=cfg, open_browser=req.open_browser)


@router.post("/api/integrations/plaud/oauth/disconnect")
def api_plaud_oauth_disconnect() -> dict[str, Any]:
    from backend import server as _srv

    return {"ok": True, **_srv.plaud_integration.disconnect_plaud_oauth()}


@router.get("/api/integrations/plaud/recordings")
def api_plaud_recordings(limit: int = Query(default=25, ge=1, le=100), cursor: str | None = None) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    try:
        client = _srv.plaud_integration.PlaudMCPClient(mcp_url=cfg.plaud_mcp_url)
        data = client.list_recordings(limit=limit, cursor=cursor)
        return {"ok": True, **data}
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.post("/api/integrations/plaud/sync")
def api_plaud_sync(body: PlaudSyncRequest | None = Body(default=None)) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    req = body or PlaudSyncRequest()
    try:
        return _srv.plaud_integration.sync_plaud_recordings(
            ingest_callback=_srv._ingest_audio_bytes,
            cfg=cfg,
            file_ids=req.file_ids or None,
            limit=req.limit,
            sync=req.sync,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.get("/api/integrations/voice-memos/status")
def api_voice_memos_status(probe: bool = False) -> dict[str, Any]:
    from backend import server as _srv

    svc = _srv.get_voice_memos_service()
    return {"ok": True, **svc.get_status(probe=probe)}


@router.get("/api/integrations/voice-memos/list")
def api_voice_memos_list(
    limit: int = Query(default=40, ge=1, le=200),
    since_epoch: float = 0.0,
    include_transcripts: bool = False,
) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    data = _srv.voice_memos.list_voice_memos(
        cfg=cfg,
        limit=limit,
        since_epoch=since_epoch,
        include_transcripts=include_transcripts,
    )
    return {"ok": True, **data}


@router.post("/api/integrations/voice-memos/sync")
def api_voice_memos_sync(body: VoiceMemosSyncRequest | None = Body(default=None)) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    req = body or VoiceMemosSyncRequest()
    return _srv.voice_memos.sync_voice_memos(
        ingest_callback=_srv._ingest_audio_bytes,
        cfg=cfg,
        unique_ids=req.unique_ids or None,
        limit=req.limit,
        since_epoch=req.since_epoch,
        sync=req.sync,
    )


@router.get("/api/integrations/feishu/status")
def api_feishu_status(verify_lark_cli: bool = False) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    return {"ok": True, **_srv.feishu_integration.get_feishu_status(cfg=cfg, verify_lark_cli=verify_lark_cli)}


@router.post("/api/integrations/feishu/test")
def api_feishu_test(body: FeishuWebhookTestRequest | None = Body(default=None)) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    req = body or FeishuWebhookTestRequest()
    try:
        return _srv.feishu_integration.send_feishu_test_message(
            cfg=cfg,
            webhook_url=req.webhook_url or "",
            secret=req.secret or "",
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.post("/api/integrations/feishu/push-daily")
def api_feishu_push_daily(body: FeishuPushDailyRequest | None = Body(default=None)) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    req = body or FeishuPushDailyRequest()
    try:
        return _srv.feishu_integration.push_daily_to_feishu_webhook(
            date_str=req.date,
            cfg=cfg,
            webhook_url=req.webhook_url or "",
            secret=req.secret or "",
            include_generic=req.include_generic,
        )
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.get("/api/integrations/feishu/minutes")
def api_feishu_minutes(query: str = "", count: int = Query(default=12, ge=1, le=30)) -> dict[str, Any]:
    from backend import server as _srv

    items = _srv.feishu_integration.lark_cli_list_minutes(query=query, count=count)
    return {"ok": True, "items": items}


@router.post("/api/integrations/feishu/sync-minute")
def api_feishu_sync_minute(body: FeishuSyncMinuteRequest) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    try:
        res = _srv.feishu_integration.sync_feishu_minute(body.url_or_token, cfg=cfg)
        task = res.get("task")
        return {
            "ok": True,
            "duplicate": bool(res.get("duplicate")),
            "minute_token": res.get("minute_token"),
            "task": _srv.storage.task_to_api_dict(task) if task else None,
        }
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.post("/api/integrations/feishu/export-doc")
def api_feishu_export_doc(body: FeishuExportRequest | None = Body(default=None)) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    req = body or FeishuExportRequest()
    try:
        return _srv.feishu_integration.export_daily_to_feishu_doc(date_str=req.date, cfg=cfg)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.post("/api/integrations/feishu/export-bitable")
def api_feishu_export_bitable(body: FeishuExportRequest | None = Body(default=None)) -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    req = body or FeishuExportRequest()
    try:
        return _srv.feishu_integration.export_daily_to_feishu_bitable(date_str=req.date, cfg=cfg)
    except Exception as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc


@router.get("/api/watch-folder/status")
def api_watch_folder_status() -> dict[str, Any]:
    from backend import server as _srv

    svc = _srv.get_watch_folder_service()
    return {"ok": True, **svc.get_status()}


@router.post("/api/watch-folder/scan")
def api_watch_folder_scan(
    body: WatchFolderScanRequest | None = Body(default=None),
    sync: int = Query(0),
) -> dict[str, Any]:
    from backend import server as _srv

    svc = _srv.get_watch_folder_service()
    eff_sync = (sync == 1) or bool(body.sync if body else False)
    res = svc.scan_now(sync=eff_sync, skip_stability_check=True)
    if res["ingested_count"] > 0:
        _srv._record_hardware_event(
            "watch_folder",
            f"自动监听文件夹导入 {res['ingested_count']} 条音频",
            device_id="watch-folder",
            device_name="自动监听文件夹",
            status="ok",
        )
    return {
        "ok": True,
        "scanned_files": res["scanned_files"],
        "ingested_count": res["ingested_count"],
        "skipped_count": res["skipped_count"],
        "ingested_tasks": res["ingested_tasks"],
        "status": svc.get_status(),
    }


@router.put("/api/watch-folder/config")
def api_watch_folder_config(body: WatchFolderConfigRequest) -> dict[str, Any]:
    from backend import server as _srv

    patch: dict[str, Any] = {}
    if body.enabled is not None:
        patch["watch_folder_enabled"] = body.enabled
    if body.folders is not None:
        patch["watch_folders"] = body.folders
    if body.poll_sec is not None:
        patch["watch_folder_poll_sec"] = body.poll_sec
    updated = _srv.update_config(patch)
    svc = _srv._reload_watch_folder_service(updated)
    return {"ok": True, **svc.get_status()}
