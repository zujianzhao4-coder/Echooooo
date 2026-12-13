"""Entry point: `python -m backend` starts FastAPI + Bonjour on ECHOBEAN_PORT (default 8765)."""

from __future__ import annotations

import os
import uvicorn

from backend.server import get_server_port


def main() -> None:
    host = os.environ.get("ECHOBEAN_HOST", "0.0.0.0")
    port = get_server_port()
    uvicorn.run("backend.server:app", host=host, port=port, log_level="info")


if __name__ == "__main__":
    main()
