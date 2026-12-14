#!/usr/bin/env python3
"""EchoBean Stage 11 Hardware End-to-End Simulator.

Simulates ESP32-S3 streaming/chunk upload, Plaud full-file sync + safe-to-delete
acknowledgement, and Watch Folder ingestion + SHA-256 deduplication against a
running EchoBean backend without modifying user configuration permanently.

Examples:
    python3 scripts/simulate_hardware.py --mode all
    python3 scripts/simulate_hardware.py --mode esp32 --base-url http://127.0.0.1:8765 --token secret
"""

from __future__ import annotations

import argparse
import json
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid
import wave
from datetime import datetime
from pathlib import Path
from typing import Any

DEFAULT_SPEECH_TEXT = "今天下午三点召开产品需求评审会，会后导出录音豆日报并同步到知识库。"


def _find_binary(name: str, extra_paths: tuple[str, ...] = ()) -> str | None:
    found = shutil.which(name)
    if found:
        return found
    for candidate in extra_paths:
        if Path(candidate).is_file():
            return candidate
    return None


def _synthesize_tone_pcm16(duration_sec: float = 2.0, sample_rate: int = 16000) -> bytes:
    """Deterministic multi-harmonic PCM16 fallback for headless Linux environments."""
    total_samples = int(duration_sec * sample_rate)
    frames = bytearray(total_samples * 2)
    for i in range(total_samples):
        t = i / sample_rate
        envelope = 0.6 + 0.4 * math.sin(2.0 * math.pi * 3.0 * t)
        val = 0.25 * math.sin(2.0 * math.pi * 440.0 * t) + 0.15 * math.sin(2.0 * math.pi * 880.0 * t)
        sample = max(-32767, min(32767, int(val * envelope * 32767)))
        struct.pack_into("<h", frames, i * 2, sample)
    return bytes(frames)


def _write_wav_from_pcm16(pcm_bytes: bytes, wav_path: Path, sample_rate: int = 16000) -> None:
    with wave.open(str(wav_path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm_bytes)


def generate_test_audio(work_dir: Path) -> dict[str, Any]:
    """Generate 16kHz mono PCM16 and M4A/WAV speech test fixtures.

    Uses macOS `say` + `ffmpeg` for real Chinese speech when available, falling
    back cleanly to deterministic PCM16 synthesis on Linux/headless hosts.
    """
    pcm_path = work_dir / "speech.pcm"
    audio_path = work_dir / "speech.m4a"
    say_bin = _find_binary("say", ("/usr/bin/say",))
    ffmpeg_bin = _find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"))

    if say_bin and ffmpeg_bin:
        aiff_path = work_dir / "speech.aiff"
        say_cmds = [
            [say_bin, "-v", "Tingting", DEFAULT_SPEECH_TEXT, "-o", str(aiff_path)],
            [say_bin, DEFAULT_SPEECH_TEXT, "-o", str(aiff_path)],
        ]
        say_ok = False
        for cmd in say_cmds:
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=30, check=False)
            if proc.returncode == 0 and aiff_path.is_file() and aiff_path.stat().st_size > 0:
                say_ok = True
                break

        if say_ok:
            proc_pcm = subprocess.run(
                [
                    ffmpeg_bin,
                    "-y",
                    "-i",
                    str(aiff_path),
                    "-f",
                    "s16le",
                    "-acodec",
                    "pcm_s16le",
                    "-ar",
                    "16000",
                    "-ac",
                    "1",
                    str(pcm_path),
                ],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            proc_m4a = subprocess.run(
                [
                    ffmpeg_bin,
                    "-y",
                    "-i",
                    str(aiff_path),
                    "-ar",
                    "16000",
                    "-ac",
                    "1",
                    "-c:a",
                    "aac",
                    str(audio_path),
                ],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            if (
                proc_pcm.returncode == 0
                and pcm_path.is_file()
                and proc_m4a.returncode == 0
                and audio_path.is_file()
            ):
                pcm_bytes = pcm_path.read_bytes()
                return {
                    "pcm_bytes": pcm_bytes,
                    "audio_path": audio_path,
                    "audio_mime": "audio/mp4",
                    "duration_sec": len(pcm_bytes) / (16000 * 2),
                    "is_real_speech": True,
                    "generator": "macos_say_ffmpeg",
                }

    # Deterministic PCM16 tone fallback (Linux or missing say/ffmpeg)
    pcm_bytes = _synthesize_tone_pcm16(duration_sec=2.0, sample_rate=16000)
    pcm_path.write_bytes(pcm_bytes)
    wav_path = work_dir / "speech.wav"
    _write_wav_from_pcm16(pcm_bytes, wav_path, sample_rate=16000)
    out_audio = wav_path
    out_mime = "audio/wav"

    if ffmpeg_bin:
        proc_m4a = subprocess.run(
            [ffmpeg_bin, "-y", "-i", str(wav_path), "-ar", "16000", "-ac", "1", "-c:a", "aac", str(audio_path)],
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        if proc_m4a.returncode == 0 and audio_path.is_file():
            out_audio = audio_path
            out_mime = "audio/mp4"

    return {
        "pcm_bytes": pcm_bytes,
        "audio_path": out_audio,
        "audio_mime": out_mime,
        "duration_sec": len(pcm_bytes) / (16000 * 2),
        "is_real_speech": False,
        "generator": "pcm16_tone_fallback",
    }


def _encode_multipart(
    fields: dict[str, str],
    files: dict[str, tuple[str, bytes, str]],
) -> tuple[bytes, str]:
    boundary = f"----EchoBeanSim_{uuid.uuid4().hex}"
    chunks: list[bytes] = []
    for name, value in fields.items():
        chunks.append(
            (
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="{name}"\r\n\r\n'
                f"{value}\r\n"
            ).encode("utf-8")
        )
    for field_name, (filename, content, content_type) in files.items():
        chunks.append(
            (
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="{field_name}"; filename="{filename}"\r\n'
                f"Content-Type: {content_type}\r\n\r\n"
            ).encode("utf-8")
        )
        chunks.append(content)
        chunks.append(b"\r\n")
    chunks.append(f"--{boundary}--\r\n".encode("utf-8"))
    return b"".join(chunks), f"multipart/form-data; boundary={boundary}"


def api_json(
    base_url: str,
    method: str,
    path: str,
    *,
    token: str = "",
    payload: dict[str, Any] | None = None,
    timeout: float = 60.0,
) -> tuple[int, dict[str, Any]]:
    url = f"{base_url.rstrip('/')}{path}"
    headers: dict[str, str] = {"Accept": "application/json"}
    if token:
        headers["X-Device-Token"] = token
    data: bytes | None = None
    if payload is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8")

    req = urllib.request.Request(url, data=data, headers=headers, method=method.upper())
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(body)
        except json.JSONDecodeError:
            parsed = {"raw_error": body}
        return exc.code, parsed


def api_multipart(
    base_url: str,
    path: str,
    *,
    token: str = "",
    fields: dict[str, str],
    files: dict[str, tuple[str, bytes, str]],
    timeout: float = 120.0,
) -> tuple[int, dict[str, Any]]:
    body, content_type = _encode_multipart(fields, files)
    url = f"{base_url.rstrip('/')}{path}"
    headers = {
        "Content-Type": content_type,
        "Accept": "application/json",
    }
    if token:
        headers["X-Device-Token"] = token

    req = urllib.request.Request(url, data=body, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            return resp.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as exc:
        err_body = exc.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(err_body)
        except json.JSONDecodeError:
            parsed = {"raw_error": err_body}
        return exc.code, parsed


def _require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def run_esp32_simulation(base_url: str, token: str, fixture: dict[str, Any]) -> dict[str, Any]:
    device_id = "sim-esp32-s3-01"
    session_id = f"sim_esp32_{uuid.uuid4().hex[:8]}"

    code, reg = api_json(
        base_url,
        "POST",
        "/api/devices/register",
        token=token,
        payload={
            "device_id": device_id,
            "vendor": "esp32",
            "device_name": "Simulated ESP32-S3 INMP441",
            "firmware_version": "1.0.0",
            "battery_pct": 88,
            "storage_free_mb": 120.5,
            "transport": "wifi",
        },
    )
    _require(code == 200 and reg.get("ok") is True, f"ESP32 register failed ({code}): {reg}")

    code, hb = api_json(
        base_url,
        "POST",
        f"/api/devices/{device_id}/heartbeat",
        token=token,
        payload={"battery_pct": 87, "storage_free_mb": 120.0},
    )
    _require(code == 200 and hb.get("ok") is True, f"ESP32 heartbeat failed ({code}): {hb}")

    fields = {
        "device_type": "esp32",
        "device_id": device_id,
        "device_name": "Simulated ESP32-S3 INMP441",
        "session_id": session_id,
        "seq": "1",
        "codec": "pcm16",
        "sample_rate": "16000",
        "channels": "1",
        "duration_sec": f"{fixture['duration_sec']:.2f}",
        "is_highlight": "true",
        "highlight_note": "ESP32 simulator button trigger",
    }
    files = {"file": ("chunk.pcm", fixture["pcm_bytes"], "application/octet-stream")}

    code, ingest1 = api_multipart(
        base_url,
        "/api/ingest/audio?sync=1",
        token=token,
        fields=fields,
        files=files,
    )
    _require(code == 200 and ingest1.get("ok") is True, f"ESP32 ingest failed ({code}): {ingest1}")
    _require(ingest1.get("duplicate") is False, f"Expected first upload duplicate=False, got: {ingest1}")
    _require(ingest1.get("status") == "done", f"Expected status='done', got: {ingest1}")
    transcript = str(ingest1.get("transcript") or "").strip()
    if fixture["is_real_speech"]:
        _require(bool(transcript), f"Expected non-empty transcript on real speech, got: {ingest1}")

    code, ingest2 = api_multipart(
        base_url,
        "/api/ingest/audio?sync=1",
        token=token,
        fields=fields,
        files=files,
    )
    _require(code == 200 and ingest2.get("ok") is True, f"ESP32 duplicate check failed ({code}): {ingest2}")
    _require(ingest2.get("duplicate") is True, f"Expected duplicate=True on retry seq=1, got: {ingest2}")
    _require(ingest2.get("task_id") == ingest1.get("task_id"), "Duplicate seq returned different task_id")

    return {
        "mode": "esp32",
        "ok": True,
        "device_id": device_id,
        "session_id": session_id,
        "task_id": ingest1.get("task_id"),
        "duplicate_verified": True,
        "transcript": transcript,
    }


def run_plaud_simulation(base_url: str, token: str, fixture: dict[str, Any]) -> dict[str, Any]:
    device_id = "sim-plaud-note-01"
    hw_file_id = f"plaud_hw_{uuid.uuid4().hex[:10]}"
    audio_path: Path = fixture["audio_path"]
    audio_bytes = audio_path.read_bytes()

    code, reg = api_json(
        base_url,
        "POST",
        "/api/devices/register",
        token=token,
        payload={
            "device_id": device_id,
            "vendor": "plaud",
            "device_name": "Simulated Plaud Note",
            "firmware_version": "2.1.0",
            "battery_pct": 85,
            "storage_free_mb": 2048.0,
            "transport": "wifi",
        },
    )
    _require(code == 200 and reg.get("ok") is True, f"Plaud register failed ({code}): {reg}")

    code, hb = api_json(
        base_url,
        "POST",
        f"/api/devices/{device_id}/heartbeat",
        token=token,
        payload={"battery_pct": 84, "storage_free_mb": 2040.0},
    )
    _require(code == 200 and hb.get("ok") is True, f"Plaud heartbeat failed ({code}): {hb}")

    fields = {
        "hardware_file_id": hw_file_id,
        "device_id": device_id,
        "vendor": "plaud",
        "device_name": "Simulated Plaud Note",
        "recorded_at": datetime.now().astimezone().isoformat(timespec="seconds"),
        "capture_mode": "call",
        "is_highlight": "false",
        "highlight_note": "",
    }
    files = {"file": (audio_path.name, audio_bytes, fixture["audio_mime"])}

    code, res1 = api_multipart(
        base_url,
        "/api/ingest/file?sync=1",
        token=token,
        fields=fields,
        files=files,
    )
    _require(code == 200 and res1.get("ok") is True, f"Plaud ingest failed ({code}): {res1}")
    _require(res1.get("safe_to_delete") is True, f"Expected safe_to_delete=True, got: {res1}")
    _require(res1.get("hardware_file_id") == hw_file_id, f"Mismatched hardware_file_id: {res1}")
    _require(res1.get("duplicate") is False, f"Expected first Plaud sync duplicate=False, got: {res1}")
    transcript = str(res1.get("transcript") or "").strip()
    if fixture["is_real_speech"]:
        _require(bool(transcript), f"Expected non-empty Plaud transcript on real speech, got: {res1}")

    code, res2 = api_multipart(
        base_url,
        "/api/ingest/file?sync=1",
        token=token,
        fields=fields,
        files=files,
    )
    _require(code == 200 and res2.get("ok") is True, f"Plaud duplicate check failed ({code}): {res2}")
    _require(res2.get("duplicate") is True, f"Expected duplicate=True on repeat hardware_file_id, got: {res2}")
    _require(res2.get("safe_to_delete") is True, f"Expected safe_to_delete=True on duplicate, got: {res2}")

    return {
        "mode": "plaud",
        "ok": True,
        "device_id": device_id,
        "hardware_file_id": hw_file_id,
        "segment_id": res1.get("segment_id"),
        "safe_to_delete": res1.get("safe_to_delete"),
        "duplicate_verified": True,
        "transcript": transcript,
    }


def run_watch_folder_simulation(base_url: str, token: str, fixture: dict[str, Any]) -> dict[str, Any]:
    code, status_before = api_json(base_url, "GET", "/api/watch-folder/status", token=token)
    _require(
        code == 200 and status_before.get("ok") is True,
        f"GET /api/watch-folder/status failed ({code}): {status_before}",
    )

    orig_enabled = bool(status_before.get("enabled", True))
    orig_folders = list(status_before.get("folders") or [])
    orig_poll_sec = int(status_before.get("poll_sec") or 5)

    with tempfile.TemporaryDirectory(prefix="echobean_sim_watch_") as watch_tmp:
        watch_dir = Path(watch_tmp)
        temp_folders = list(dict.fromkeys([*orig_folders, str(watch_dir)]))
        restore_error: str | None = None
        result: dict[str, Any] | None = None

        try:
            # Point watch folder config to include isolated temp_dir (high poll_sec prevents race before explicit scan)
            code, upd = api_json(
                base_url,
                "PUT",
                "/api/watch-folder/config",
                token=token,
                payload={
                    "enabled": True,
                    "folders": temp_folders,
                    "poll_sec": 300,
                },
            )
            _require(code == 200 and upd.get("ok") is True, f"PUT /api/watch-folder/config failed ({code}): {upd}")

            # Drop test audio atomically after configuring folder so background poll won't consume it prematurely
            src_audio: Path = fixture["audio_path"]
            dest_name = f"sim_recorder_{uuid.uuid4().hex[:8]}{src_audio.suffix}"
            tmp_copy = watch_dir / f".{dest_name}.part"
            final_copy = watch_dir / dest_name
            shutil.copy2(src_audio, tmp_copy)
            os.replace(tmp_copy, final_copy)

            code, scan1 = api_json(
                base_url,
                "POST",
                "/api/watch-folder/scan",
                token=token,
                payload={"sync": True},
                timeout=120.0,
            )
            _require(code == 200 and scan1.get("ok") is True, f"First watch-folder scan failed ({code}): {scan1}")
            _require(
                int(scan1.get("ingested_count", 0)) >= 1,
                f"Expected ingested_count >= 1 on first scan, got: {scan1}",
            )

            code, scan2 = api_json(
                base_url,
                "POST",
                "/api/watch-folder/scan",
                token=token,
                payload={"sync": True},
                timeout=120.0,
            )
            _require(code == 200 and scan2.get("ok") is True, f"Second watch-folder scan failed ({code}): {scan2}")
            _require(
                int(scan2.get("ingested_count", -1)) == 0,
                f"Expected ingested_count == 0 on SHA-256 re-scan, got: {scan2}",
            )

            result = {
                "mode": "watch_folder",
                "ok": True,
                "watch_dir": str(watch_dir),
                "first_scan_ingested": scan1.get("ingested_count"),
                "second_scan_ingested": scan2.get("ingested_count"),
                "second_scan_skipped": scan2.get("skipped_count"),
                "config_restored": True,
            }
        finally:
            restore_code, restore_res = api_json(
                base_url,
                "PUT",
                "/api/watch-folder/config",
                token=token,
                payload={
                    "enabled": orig_enabled,
                    "folders": orig_folders,
                    "poll_sec": orig_poll_sec,
                },
            )
            if restore_code != 200 or not restore_res.get("ok"):
                restore_error = f"Failed to restore watch_folders config ({restore_code}): {restore_res}"
                print(f"[WARN] {restore_error}", file=sys.stderr)

        if restore_error:
            raise RuntimeError(restore_error)
        assert result is not None
        return result


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="EchoBean Stage 11 Hardware E2E Simulator")
    parser.add_argument(
        "--mode",
        choices=("all", "esp32", "plaud", "watch_folder"),
        default="all",
        help="Hardware simulation scenario to execute (default: all)",
    )
    parser.add_argument(
        "--base-url",
        default="http://127.0.0.1:8765",
        help="EchoBean backend base URL (default: http://127.0.0.1:8765)",
    )
    parser.add_argument(
        "--token",
        default="",
        help="Optional EchoBean pairing/device token sent via X-Device-Token",
    )
    args = parser.parse_args(argv)

    modes = ["esp32", "plaud", "watch_folder"] if args.mode == "all" else [args.mode]

    # Quick backend health preflight
    code, health = api_json(args.base_url, "GET", "/api/health", token=args.token, timeout=5.0)
    if code != 200 or not health.get("ok"):
        print(
            json.dumps(
                {
                    "ok": False,
                    "error": f"EchoBean backend not reachable or unhealthy at {args.base_url} (status={code})",
                    "detail": health,
                },
                ensure_ascii=False,
                indent=2,
            ),
            file=sys.stderr,
        )
        return 1

    results: list[dict[str, Any]] = []
    all_ok = True

    with tempfile.TemporaryDirectory(prefix="echobean_hw_sim_") as tmp_root:
        fixture = generate_test_audio(Path(tmp_root))
        started_at = time.monotonic()

        runners = {
            "esp32": run_esp32_simulation,
            "plaud": run_plaud_simulation,
            "watch_folder": run_watch_folder_simulation,
        }

        for mode in modes:
            t0 = time.monotonic()
            try:
                res = runners[mode](args.base_url, args.token, fixture)
                res["elapsed_ms"] = round((time.monotonic() - t0) * 1000, 1)
                results.append(res)
            except Exception as exc:
                all_ok = False
                results.append(
                    {
                        "mode": mode,
                        "ok": False,
                        "error": str(exc),
                        "elapsed_ms": round((time.monotonic() - t0) * 1000, 1),
                    }
                )

        # Verify devices summary endpoint
        dev_code, dev_res = api_json(args.base_url, "GET", "/api/devices", token=args.token)
        devices_summary = {
            "http_status": dev_code,
            "online_count": dev_res.get("online_count") if isinstance(dev_res, dict) else None,
        }

        summary = {
            "ok": all_ok,
            "base_url": args.base_url,
            "audio_generator": fixture["generator"],
            "is_real_speech": fixture["is_real_speech"],
            "total_elapsed_ms": round((time.monotonic() - started_at) * 1000, 1),
            "devices_registry": devices_summary,
            "results": results,
        }

    print(json.dumps(summary, ensure_ascii=False, indent=2))
    print("\n=== EchoBean Hardware Simulation Summary ===")
    for item in results:
        status_label = "PASS" if item.get("ok") else "FAIL"
        detail = (
            item.get("transcript")
            or f"ingested={item.get('first_scan_ingested')}->dedup={item.get('second_scan_ingested')}"
            if item.get("ok")
            else item.get("error", "")
        )
        print(f"  [{status_label}] {item['mode']:12s} ({item.get('elapsed_ms', 0)} ms) {detail}")

    return 0 if all_ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
