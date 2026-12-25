"""Device registry, heartbeats, hardware events, and simulation routes."""

from __future__ import annotations

from typing import Any

from fastapi import APIRouter, Body, HTTPException, Query, Request
from pydantic import BaseModel

router = APIRouter()


class DeviceRegisterRequest(BaseModel):
    device_id: str
    vendor: str = "generic"
    device_name: str = ""
    firmware_version: str = ""
    battery_pct: int | None = None
    storage_free_mb: float | None = None
    transport: str = "wifi"
    ip_address: str = ""
    metadata: dict[str, Any] | None = None


class DeviceHeartbeatRequest(BaseModel):
    battery_pct: int | None = None
    storage_free_mb: float | None = None
    firmware_version: str | None = None
    ip_address: str | None = None
    transport: str | None = None
    vendor: str | None = None
    device_name: str | None = None
    metadata: dict[str, Any] | None = None


class SimulateDeviceRequest(BaseModel):
    device_id: str = "sim-passport-01"
    device_name: str = "模拟随身录音器 (测试)"
    vendor: str = "folotoy"
    text: str = "Echooooo 硬件连接测试：已通过局域网自动发现回传测试录音，准备自动同步到 Obsidian。"
    trigger_summary: bool = False


@router.post("/api/devices/register")
def api_devices_register(request: Request, body: DeviceRegisterRequest) -> dict[str, Any]:
    from backend import server as _srv

    clean_id = body.device_id.strip()
    if not clean_id:
        raise HTTPException(status_code=400, detail="device_id is required")
    device = _srv.storage.upsert_device(
        clean_id,
        vendor=body.vendor,
        device_name=body.device_name,
        firmware_version=body.firmware_version,
        battery_pct=body.battery_pct,
        storage_free_mb=body.storage_free_mb,
        transport=body.transport,
        ip_address=body.ip_address.strip() or _srv._client_ip_from_request(request),
        metadata=body.metadata,
    )
    _srv._record_hardware_event(
        "device_register",
        f"设备已注册：{device['device_name']} ({device['vendor']})",
        device_id=device["device_id"],
        device_name=device["device_name"],
        status="ok",
    )
    _srv.event_bus.publish(
        "device.heartbeat",
        {
            "device_id": device["device_id"],
            "device_name": device["device_name"],
            "vendor": device["vendor"],
            "battery_pct": device.get("battery_pct"),
            "online": device.get("online", True),
        },
    )
    return {"ok": True, "device": device}


@router.post("/api/devices/{device_id}/heartbeat")
def api_device_heartbeat(
    request: Request,
    device_id: str,
    body: DeviceHeartbeatRequest | None = Body(default=None),
) -> dict[str, Any]:
    from backend import server as _srv

    clean_id = device_id.strip()
    if not clean_id:
        raise HTTPException(status_code=400, detail="device_id is required")
    req = body or DeviceHeartbeatRequest()
    eff_ip = (req.ip_address or "").strip() or (_srv._client_ip_from_request(request) or None)
    device = _srv.storage.touch_device_heartbeat(
        clean_id,
        battery_pct=req.battery_pct,
        storage_free_mb=req.storage_free_mb,
        firmware_version=req.firmware_version,
        ip_address=eff_ip,
        transport=req.transport,
        vendor=req.vendor,
        device_name=req.device_name,
        metadata=req.metadata,
    )
    _srv._record_hardware_event(
        "heartbeat",
        f"收到设备心跳：{device['device_name']}",
        device_id=device["device_id"],
        device_name=device["device_name"],
        status="ok",
    )
    _srv.event_bus.publish(
        "device.heartbeat",
        {
            "device_id": device["device_id"],
            "device_name": device["device_name"],
            "vendor": device["vendor"],
            "battery_pct": device.get("battery_pct"),
            "online": device.get("online", True),
        },
    )
    return {"ok": True, "device": device}


@router.get("/api/hardware/events")
def api_hardware_events(limit: int = Query(30, ge=1, le=60)) -> dict[str, Any]:
    from backend import server as _srv

    with _srv._HARDWARE_EVENTS_LOCK:
        list_of_events = list(_srv._HARDWARE_EVENTS)
    return {
        "ok": True,
        "events": list(reversed(list_of_events))[:limit],
        "auto_summarize": _srv._get_auto_summarize_status(),
    }


@router.post("/api/devices/simulate")
def api_devices_simulate(
    body: SimulateDeviceRequest | None = Body(default=None),
) -> dict[str, Any]:
    from backend import server as _srv

    req = body or SimulateDeviceRequest()
    clean_id = req.device_id.strip()
    if not clean_id:
        raise HTTPException(status_code=400, detail="device_id is required")
    clean_name = req.device_name.strip() or clean_id
    clean_vendor = req.vendor.strip() or "folotoy"
    clean_text = req.text.strip() or (
        "Echooooo 硬件连接测试：已通过局域网自动发现回传测试录音，准备自动同步到 Obsidian。"
    )

    _srv.storage.upsert_device(
        clean_id,
        vendor=clean_vendor,
        device_name=clean_name,
        firmware_version="1.2.0-sim",
        battery_pct=92,
        transport="wifi",
        ip_address="127.0.0.1",
        metadata={"simulated": True},
    )
    updated_device = _srv.storage.record_device_ingest(
        clean_id,
        vendor=clean_vendor,
        device_name=clean_name,
        firmware_version="1.2.0-sim",
        battery_pct=92,
        transport="wifi",
        ip_address="127.0.0.1",
        increment_chunks=True,
    )

    task = _srv.storage.create_simulated_audio_task(
        device_id=clean_id,
        device_name=clean_name,
        vendor=clean_vendor,
        transcript=clean_text,
        duration_sec=6.0,
        source_app=clean_vendor or "hardware_sim",
        metadata_extra={
            "simulated": True,
            "vendor": clean_vendor,
            "device_name": clean_name,
        },
    )
    _srv._refresh_daily_obsidian(task["date_str"])

    if req.trigger_summary:
        _srv._run_daily_summary_pipeline(task["date_str"])
    elif _srv.load_config().auto_summarize_enabled:
        _srv._schedule_auto_summarize(task["date_str"])

    _srv._record_hardware_event(
        "simulate",
        f"模拟硬件连接测试：{updated_device['device_name']} → Obsidian",
        device_id=clean_id,
        device_name=updated_device["device_name"],
        status="ok",
    )
    return {
        "ok": True,
        "device": updated_device,
        "task_id": task["id"],
        "date": task["date_str"],
        "obsidian_synced": bool(_srv.load_config().obsidian_enabled),
        "summary_triggered": bool(req.trigger_summary),
    }


@router.get("/api/devices")
def api_devices(online_window_sec: int = Query(180, ge=1, le=86400)) -> dict[str, Any]:
    from backend import server as _srv

    devices = _srv.storage.list_devices(online_window_sec=online_window_sec)
    online_count = sum(1 for d in devices if d["online"])
    return {
        "ok": True,
        "devices": devices,
        "online_count": online_count,
    }
