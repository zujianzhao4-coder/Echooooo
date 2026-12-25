"""Model download and environment preflight/deployment routes."""

from __future__ import annotations

from typing import Any

from fastapi import APIRouter, Body, Query
from pydantic import BaseModel

router = APIRouter()


class ModelDownloadRequest(BaseModel):
    force: bool = False
    sync: bool = False


class EnvironmentDeployRequest(BaseModel):
    target: str
    method: str = "auto"
    force: bool = False
    sync: bool = False


class EnvironmentProviderDeployRequest(BaseModel):
    method: str = "auto"
    force: bool = False
    sync: bool = False


class EnvironmentDeployMissingRequest(BaseModel):
    include_optional: bool = False
    targets: list[str] | None = None
    force: bool = False
    sync: bool = False


@router.get("/api/models/status")
def api_models_status() -> dict[str, Any]:
    from backend import server as _srv

    return _srv.models_manager.get_models_status()


@router.post("/api/models/download")
def api_models_download(
    body: ModelDownloadRequest | None = Body(default=None),
    sync: int = Query(0),
) -> dict[str, Any]:
    from backend import server as _srv

    req = body or ModelDownloadRequest()
    eff_sync = (sync == 1) or bool(req.sync)
    return _srv.models_manager.start_sensevoice_download(force=bool(req.force), sync=eff_sync)


@router.get("/api/environment/status")
@router.get("/api/environment/preflight")
def api_environment_status() -> dict[str, Any]:
    from backend import server as _srv

    return _srv.environment.collect_environment_status(cfg=_srv.load_config())


@router.get("/api/environment/jobs")
def api_environment_jobs() -> dict[str, Any]:
    from backend import server as _srv

    return _srv.environment.get_deploy_jobs_status()


@router.get("/api/environment/jobs/{component_id}")
def api_environment_job_detail(component_id: str) -> dict[str, Any]:
    from backend import server as _srv

    return _srv.environment.get_deploy_jobs_status(target=component_id)


@router.post("/api/environment/deploy-missing")
def api_environment_deploy_missing(
    body: EnvironmentDeployMissingRequest | None = Body(default=None),
    sync: int = Query(0),
) -> dict[str, Any]:
    from backend import server as _srv

    req = body or EnvironmentDeployMissingRequest()
    eff_sync = (sync == 1) or bool(req.sync)
    return _srv.environment.deploy_missing_environment(
        include_optional=bool(req.include_optional),
        targets=req.targets,
        force=bool(req.force),
        sync=eff_sync,
        cfg=_srv.load_config(),
    )


@router.post("/api/environment/deploy")
def api_environment_deploy(
    body: EnvironmentDeployRequest,
    sync: int = Query(0),
) -> dict[str, Any]:
    from backend import server as _srv

    eff_sync = (sync == 1) or bool(body.sync)
    return _srv.environment.deploy_environment_target(
        body.target,
        method=body.method,
        force=bool(body.force),
        sync=eff_sync,
        cfg=_srv.load_config(),
    )


@router.post("/api/environment/deploy/{component_id}")
@router.post("/api/environment/providers/{component_id}/deploy")
def api_environment_provider_deploy(
    component_id: str,
    body: EnvironmentProviderDeployRequest | None = Body(default=None),
    sync: int = Query(0),
) -> dict[str, Any]:
    from backend import server as _srv

    req = body or EnvironmentProviderDeployRequest()
    eff_sync = (sync == 1) or bool(req.sync)
    return _srv.environment.deploy_environment_target(
        component_id,
        method=req.method,
        force=bool(req.force),
        sync=eff_sync,
        cfg=_srv.load_config(),
    )
