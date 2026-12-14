"""Entry point: `python -m backend` starts FastAPI + Bonjour on ECHOBEAN_PORT (default 8765)."""

from __future__ import annotations

import multiprocessing
import os
import sys

import uvicorn

from backend.server import app, get_server_port


def main() -> None:
    if getattr(sys, "frozen", False):
        multiprocessing.freeze_support()
    host = os.environ.get("ECHOBEAN_HOST", "0.0.0.0")
    port = get_server_port()
    uvicorn.run(app, host=host, port=port, log_level="info")


if __name__ == "__main__":
    main()
