"""Entry point: `python -m backend` starts FastAPI + Bonjour on ECHOBEAN_PORT (default 8765)."""

from __future__ import annotations

import errno
import multiprocessing
import os
import socket
import sys

import uvicorn

from backend.config import ensure_writable_tempdir
from backend.server import app, get_server_port, install_uvicorn_shutdown_hook

PORT_FALLBACK_SPAN = 20


def _is_port_available(host: str, port: int) -> bool:
    """Return True if a TCP listener can bind cleanly to (host, port)."""
    check_hosts = [host]
    if host in ("0.0.0.0", ""):
        check_hosts = ["0.0.0.0", "127.0.0.1"]
    for bind_host in check_hosts:
        family = socket.AF_INET6 if ":" in bind_host else socket.AF_INET
        sock = socket.socket(family, socket.SOCK_STREAM)
        try:
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind((bind_host, port))
        except OSError as exc:
            if exc.errno in (errno.EADDRINUSE, errno.EACCES):
                return False
            return False
        finally:
            sock.close()
    return True


def select_available_port(host: str, preferred_port: int, max_offset: int = PORT_FALLBACK_SPAN) -> int:
    """Select preferred_port if free, otherwise scan preferred_port+1 .. preferred_port+max_offset."""
    start = max(1, min(65535, int(preferred_port)))
    end = min(65535, start + max(0, int(max_offset)))
    for candidate in range(start, end + 1):
        if _is_port_available(host, candidate):
            return candidate
    return start


def main() -> None:
    if getattr(sys, "frozen", False):
        multiprocessing.freeze_support()
    ensure_writable_tempdir()
    host = os.environ.get("ECHOBEAN_HOST", "0.0.0.0")
    preferred_port = get_server_port()
    port = select_available_port(host, preferred_port, max_offset=PORT_FALLBACK_SPAN)
    if port != preferred_port:
        os.environ["ECHOBEAN_PORT"] = str(port)
        print(
            f"[Echooooo] Port {preferred_port} is already in use; automatically falling back to port {port}.",
            file=sys.stderr,
            flush=True,
        )
    install_uvicorn_shutdown_hook()
    uvicorn.run(app, host=host, port=port, log_level="info", timeout_graceful_shutdown=3)


if __name__ == "__main__":
    main()
