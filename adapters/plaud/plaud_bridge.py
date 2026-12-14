"""Plaud Track A bridge CLI/module: upload pulled Plaud recordings via /api/ingest/file and emit cleanup acks."""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from datetime import datetime
from pathlib import Path
from typing import Any

import httpx

SUPPORTED_AUDIO_SUFFIXES = (".m4a", ".wav", ".mp3", ".opus", ".ogg", ".aac", ".flac")


def _file_recorded_iso(path: Path) -> str:
    return datetime.fromtimestamp(path.stat().st_mtime).astimezone().isoformat(timespec="seconds")


def load_manifest_entries(manifest_path: Path) -> list[dict[str, Any]]:
    """Load pulled Plaud recording entries from a JSON manifest file."""
    raw = json.loads(manifest_path.read_text(encoding="utf-8"))
    if isinstance(raw, dict):
        items = raw.get("files") or raw.get("recordings") or []
    elif isinstance(raw, list):
        items = raw
    else:
        raise ValueError("Manifest JSON must be a list or an object containing 'files'")

    entries: list[dict[str, Any]] = []
    base_dir = manifest_path.parent
    for idx, item in enumerate(items):
        if not isinstance(item, dict):
            continue
        raw_path = str(item.get("file_path") or item.get("path") or "").strip()
        if not raw_path:
            continue
        p = Path(raw_path).expanduser()
        if not p.is_absolute():
            p = (base_dir / p).resolve()
        hw_id = str(item.get("hardware_file_id") or item.get("id") or f"{p.stem}_{idx}").strip()
        entries.append(
            {
                "file_path": p,
                "hardware_file_id": hw_id,
                "device_id": str(item.get("device_id") or "plaud-note").strip(),
                "vendor": str(item.get("vendor") or "plaud").strip(),
                "device_name": str(item.get("device_name") or "Plaud Note").strip(),
                "recorded_at": str(item.get("recorded_at") or "").strip(),
                "capture_mode": str(item.get("capture_mode") or "ambient").strip().lower(),
                "is_highlight": bool(item.get("is_highlight", False)),
                "highlight_note": str(item.get("highlight_note") or "").strip(),
            }
        )
    return entries


def discover_directory_entries(
    source_dir: Path,
    *,
    device_id: str = "plaud-note",
    device_name: str = "Plaud Note",
    capture_mode: str = "ambient",
) -> list[dict[str, Any]]:
    """Discover pulled audio files in a local folder and synthesize deterministic hardware_file_ids."""
    entries: list[dict[str, Any]] = []
    if not source_dir.is_dir():
        return entries
    for path in sorted(source_dir.rglob("*")):
        if not path.is_file() or path.name.startswith("."):
            continue
        if path.suffix.lower() not in SUPPORTED_AUDIO_SUFFIXES:
            continue
        st = path.stat()
        if st.st_size <= 0:
            continue
        digest = hashlib.sha256(f"{path.name}:{st.st_size}".encode("utf-8")).hexdigest()[:12]
        entries.append(
            {
                "file_path": path,
                "hardware_file_id": f"{path.stem}_{digest}",
                "device_id": device_id,
                "vendor": "plaud",
                "device_name": device_name,
                "recorded_at": _file_recorded_iso(path),
                "capture_mode": capture_mode,
                "is_highlight": False,
                "highlight_note": "",
            }
        )
    return entries


def upload_recording_file(
    entry: dict[str, Any],
    *,
    server_url: str,
    token: str = "",
    sync: bool = False,
    timeout: float = 120.0,
    client: httpx.Client | None = None,
) -> dict[str, Any]:
    """Upload one pulled Plaud recording to POST /api/ingest/file and require safe_to_delete=True."""
    file_path = Path(entry["file_path"])
    if not file_path.is_file():
        raise FileNotFoundError(f"Plaud recording not found: {file_path}")

    recorded_at = str(entry.get("recorded_at") or "").strip() or _file_recorded_iso(file_path)
    headers: dict[str, str] = {}
    if token.strip():
        headers["X-EchoBean-Token"] = token.strip()

    endpoint = f"{server_url.rstrip('/')}/api/ingest/file"
    params = {"sync": 1} if sync else {"sync": 0}
    form_data = {
        "hardware_file_id": str(entry["hardware_file_id"]),
        "device_id": str(entry.get("device_id") or "plaud-note"),
        "vendor": str(entry.get("vendor") or "plaud"),
        "device_name": str(entry.get("device_name") or "Plaud Note"),
        "recorded_at": recorded_at,
        "capture_mode": str(entry.get("capture_mode") or "ambient"),
        "is_highlight": "true" if entry.get("is_highlight") else "false",
        "highlight_note": str(entry.get("highlight_note") or ""),
    }

    own_client = client is None
    sess = client or httpx.Client(timeout=timeout)
    try:
        with file_path.open("rb") as fh:
            resp = sess.post(
                endpoint,
                params=params,
                headers=headers,
                data=form_data,
                files={"file": (file_path.name, fh, "application/octet-stream")},
            )
        resp.raise_for_status()
        payload = resp.json()
    finally:
        if own_client:
            sess.close()

    if not isinstance(payload, dict) or not payload.get("safe_to_delete"):
        raise RuntimeError(
            f"Backend did not confirm safe_to_delete for {entry['hardware_file_id']}: {payload}"
        )

    return {
        "hardware_file_id": payload.get("hardware_file_id") or entry["hardware_file_id"],
        "device_id": form_data["device_id"],
        "segment_id": payload.get("segment_id") or payload.get("task_id"),
        "task_id": payload.get("task_id"),
        "status": payload.get("status"),
        "duplicate": bool(payload.get("duplicate", False)),
        "capture_mode": payload.get("capture_mode") or form_data["capture_mode"],
        "safe_to_delete": True,
        "transcript": payload.get("transcript", ""),
        "source_file": str(file_path),
    }


def sync_plaud_recordings(
    entries: list[dict[str, Any]],
    *,
    server_url: str,
    token: str = "",
    sync: bool = False,
    cleanup_out: Path | None = None,
    client: httpx.Client | None = None,
) -> dict[str, Any]:
    """Upload all entries to EchoBean and emit safe_to_delete cleanup callback records."""
    receipts: list[dict[str, Any]] = []
    errors: list[dict[str, str]] = []

    for entry in entries:
        try:
            receipt = upload_recording_file(
                entry,
                server_url=server_url,
                token=token,
                sync=sync,
                client=client,
            )
            receipts.append(receipt)
        except Exception as exc:
            errors.append(
                {
                    "hardware_file_id": str(entry.get("hardware_file_id") or ""),
                    "source_file": str(entry.get("file_path") or ""),
                    "error": str(exc),
                }
            )

    summary = {
        "ok": len(errors) == 0,
        "uploaded_count": len(receipts),
        "error_count": len(errors),
        "cleanup_ack_records": receipts,
        "errors": errors,
    }
    if cleanup_out is not None:
        cleanup_out.parent.mkdir(parents=True, exist_ok=True)
        cleanup_out.write_text(
            json.dumps(summary, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
    return summary


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Upload pulled Plaud recordings to EchoBean /api/ingest/file")
    parser.add_argument("--server", default="http://127.0.0.1:8765", help="EchoBean backend base URL")
    parser.add_argument("--token", default="", help="Optional EchoBean pairing token")
    parser.add_argument("--manifest", type=Path, default=None, help="JSON manifest of pulled recordings")
    parser.add_argument("--source-dir", type=Path, default=None, help="Folder of pulled recordings")
    parser.add_argument("--device-id", default="plaud-note", help="Device ID for directory scans")
    parser.add_argument("--capture-mode", default="ambient", choices=("ambient", "call"), help="Capture mode")
    parser.add_argument("--sync", action="store_true", help="Wait for ASR transcription completion")
    parser.add_argument("--cleanup-out", type=Path, default=None, help="Write safe_to_delete ack records JSON")
    args = parser.parse_args(argv)

    entries: list[dict[str, Any]] = []
    if args.manifest is not None:
        entries.extend(load_manifest_entries(args.manifest))
    if args.source_dir is not None:
        entries.extend(
            discover_directory_entries(
                args.source_dir,
                device_id=args.device_id,
                capture_mode=args.capture_mode,
            )
        )
    if not entries and args.manifest is None and args.source_dir is None:
        parser.error("Provide --manifest or --source-dir")

    result = sync_plaud_recordings(
        entries,
        server_url=args.server,
        token=args.token,
        sync=args.sync,
        cleanup_out=args.cleanup_out,
    )
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
