"""Google Drive and NotebookLM sync/export routes."""

from __future__ import annotations

from typing import Any

from fastapi import APIRouter, Body
from pydantic import BaseModel, Field

router = APIRouter()


class GDriveSyncRequest(BaseModel):
    date: str | None = ""
    mode: str | None = None


class NotebookLMExportRequest(BaseModel):
    date: str = ""
    days: int = Field(default=7, ge=1, le=31)


@router.get("/api/gdrive/status")
def api_gdrive_status() -> dict[str, Any]:
    from backend import server as _srv

    cfg = _srv.load_config()
    return _srv.google_drive_sync.get_gdrive_status(cfg)


@router.post("/api/gdrive/sync")
def api_gdrive_sync(body: GDriveSyncRequest | None = Body(default=None)) -> dict[str, Any]:
    from backend import server as _srv

    _srv.google_drive_sync.invalidate_rclone_cache()
    cfg = _srv.load_config()
    req = body or GDriveSyncRequest()
    raw_date = (req.date or "").strip()
    date_str = _srv.storage.parse_date_str(raw_date) if raw_date else None
    return _srv.google_drive_sync.sync_to_google_drive(
        cfg,
        date_str=date_str,
        mode_override=req.mode,
    )


@router.post("/api/notebooklm/export")
def api_notebooklm_export(body: NotebookLMExportRequest) -> dict[str, Any]:
    from backend import server as _srv

    date_str = _srv.storage.parse_date_str(body.date or None)
    cfg = _srv.load_config()
    export_dir, files = _srv.exporter.export_notebooklm(date_str, days=body.days, cfg=cfg)
    files.extend(_srv._maybe_auto_sync_desktop(cfg, date_str))
    files = list(dict.fromkeys(files))
    return {
        "ok": True,
        "export_dir": export_dir,
        "files": files,
    }
