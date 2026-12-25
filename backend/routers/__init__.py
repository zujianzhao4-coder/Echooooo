"""Modular FastAPI routers split out from ``backend.server``."""

from .devices import router as devices_router
from .environment import router as environment_router
from .integrations import router as integrations_router
from .sessions import router as sessions_router
from .sync import router as sync_router

__all__ = [
    "devices_router",
    "environment_router",
    "integrations_router",
    "sessions_router",
    "sync_router",
]
