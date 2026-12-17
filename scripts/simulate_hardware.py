#!/usr/bin/env python3
"""EchoBean Stage 12 Hardware End-to-End Simulator.

Simulates ESP32-S3 streaming/chunk upload, FoloToy AI Passport (ESP32-C3 0-PSRAM
120ms IMA-ADPCM WebSocket streaming + UP highlight + DOWN flush), Plaud
full-file sync + safe-to-delete acknowledgement, and Watch Folder ingestion +
SHA-256 deduplication against a running EchoBean backend without modifying user
configuration permanently.

Examples:
    python3 scripts/simulate_hardware.py --mode all
    python3 scripts/simulate_hardware.py --mode folotoy
    python3 scripts/simulate_hardware.py --mode esp32 --base-url http://127.0.0.1:8765 --token secret
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import math
import os
import shutil
import socket
import ssl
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
from urllib.parse import urlparse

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


def run_esp32_simulation(
    base_url: str,
    token: str,
    fixture: dict[str, Any],
    *,
    device_id: str = "sim-esp32-s3-01",
) -> dict[str, Any]:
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


_IMA_INDEX_TABLE = (-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8)
_IMA_STEP_TABLE = (
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
    34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
    157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
    724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
    3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
)


def _encode_ima_adpcm_frame(pcm_slice: bytes, state: list[int]) -> bytes:
    """Encode an even-sample PCM16 s16le slice into raw 4-bit IMA-ADPCM (low nibble first).

    Mutates `state = [predictor, step_index]` in place across 120ms micro-frames so
    no large buffer (>32KB) is ever allocated.
    """
    if len(pcm_slice) % 2 != 0:
        raise ValueError("PCM16 slice length must be even")
    if (len(pcm_slice) // 2) % 2 != 0:
        pcm_slice = pcm_slice + b"\x00\x00"

    predictor, step_index = state
    out = bytearray(len(pcm_slice) // 4)
    out_idx = 0
    low_nibble: int | None = None

    for (sample,) in struct.iter_unpack("<h", pcm_slice):
        step = _IMA_STEP_TABLE[step_index]
        diff = sample - predictor
        nibble = 0
        if diff < 0:
            nibble = 8
            diff = -diff
        temp_step = step
        for bit in (4, 2, 1):
            if diff >= temp_step:
                nibble |= bit
                diff -= temp_step
            temp_step >>= 1

        delta = step >> 3
        if nibble & 4:
            delta += step
        if nibble & 2:
            delta += step >> 1
        if nibble & 1:
            delta += step >> 2
        predictor = predictor - delta if (nibble & 8) else predictor + delta
        if predictor > 32767:
            predictor = 32767
        elif predictor < -32768:
            predictor = -32768
        step_index += _IMA_INDEX_TABLE[nibble]
        if step_index < 0:
            step_index = 0
        elif step_index > 88:
            step_index = 88

        if low_nibble is None:
            low_nibble = nibble
        else:
            out[out_idx] = (low_nibble & 0x0F) | ((nibble & 0x0F) << 4)
            out_idx += 1
            low_nibble = None

    state[0] = predictor
    state[1] = step_index
    return bytes(out)


class _StdlibWebSocket:
    """Minimal RFC6455 WebSocket client built strictly on Python stdlib."""

    _WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

    def __init__(self, ws_url: str, *, headers: dict[str, str] | None = None, timeout: float = 60.0) -> None:
        self.ws_url = ws_url
        self.headers = headers or {}
        self.timeout = timeout
        self._sock: socket.socket | None = None
        self._rx_buf = bytearray()

    def __enter__(self) -> "_StdlibWebSocket":
        self.connect()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.close()

    def connect(self) -> None:
        parsed = urlparse(self.ws_url)
        if parsed.scheme not in ("ws", "wss") or not parsed.hostname:
            raise ValueError(f"Invalid WebSocket URL: {self.ws_url}")
        host = parsed.hostname
        port = parsed.port or (443 if parsed.scheme == "wss" else 80)
        path = parsed.path or "/"
        if parsed.query:
            path = f"{path}?{parsed.query}"

        raw_sock = socket.create_connection((host, port), timeout=self.timeout)
        raw_sock.settimeout(self.timeout)
        if parsed.scheme == "wss":
            ctx = ssl.create_default_context()
            self._sock = ctx.wrap_socket(raw_sock, server_hostname=host)
        else:
            self._sock = raw_sock

        sec_key = base64.b64encode(os.urandom(16)).decode("ascii")
        host_hdr = f"{host}:{port}" if parsed.port else host
        req_lines = [
            f"GET {path} HTTP/1.1",
            f"Host: {host_hdr}",
            "Upgrade: websocket",
            "Connection: Upgrade",
            f"Sec-WebSocket-Key: {sec_key}",
            "Sec-WebSocket-Version: 13",
        ]
        for k, v in self.headers.items():
            req_lines.append(f"{k}: {v}")
        req_bytes = ("\r\n".join(req_lines) + "\r\n\r\n").encode("utf-8")
        self._sock.sendall(req_bytes)

        hdr_buf = bytearray()
        while b"\r\n\r\n" not in hdr_buf:
            chunk = self._sock.recv(4096)
            if not chunk:
                raise ConnectionError("WebSocket handshake closed before response headers")
            hdr_buf.extend(chunk)
            if len(hdr_buf) > 32768:
                raise ConnectionError("WebSocket handshake headers exceeded 32KB")

        sep_idx = hdr_buf.index(b"\r\n\r\n")
        raw_hdr = hdr_buf[:sep_idx].decode("iso-8859-1")
        if len(hdr_buf) > sep_idx + 4:
            self._rx_buf.extend(hdr_buf[sep_idx + 4 :])

        lines = raw_hdr.split("\r\n")
        status_line = lines[0] if lines else ""
        if " 101 " not in status_line:
            raise ConnectionError(f"WebSocket handshake failed: {status_line}")

        resp_headers: dict[str, str] = {}
        for line in lines[1:]:
            if ":" in line:
                k, v = line.split(":", 1)
                resp_headers[k.strip().lower()] = v.strip()

        expected_accept = base64.b64encode(
            hashlib.sha1((sec_key + self._WS_GUID).encode("ascii")).digest()
        ).decode("ascii")
        if resp_headers.get("sec-websocket-accept") != expected_accept:
            raise ConnectionError("WebSocket Sec-WebSocket-Accept mismatch")

    def _read_exact(self, n: int) -> bytes:
        assert self._sock is not None
        while len(self._rx_buf) < n:
            chunk = self._sock.recv(max(4096, n - len(self._rx_buf)))
            if not chunk:
                raise ConnectionError("WebSocket stream closed unexpectedly")
            self._rx_buf.extend(chunk)
        out = bytes(self._rx_buf[:n])
        del self._rx_buf[:n]
        return out

    def _send_frame(self, opcode: int, payload: bytes) -> None:
        if self._sock is None:
            raise ConnectionError("WebSocket is not connected")
        header = bytearray()
        header.append(0x80 | (opcode & 0x0F))
        length = len(payload)
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        mask = os.urandom(4)
        header.extend(mask)
        masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
        self._sock.sendall(bytes(header) + masked)

    def send_json(self, payload: dict[str, Any]) -> None:
        self._send_frame(0x1, json.dumps(payload, ensure_ascii=False).encode("utf-8"))

    def send_binary(self, data: bytes) -> None:
        self._send_frame(0x2, data)

    def recv_json(self) -> dict[str, Any]:
        msg_opcode: int | None = None
        chunks: list[bytes] = []

        while True:
            b1, b2 = self._read_exact(2)
            fin = bool(b1 & 0x80)
            opcode = b1 & 0x0F
            masked = bool(b2 & 0x80)
            length = b2 & 0x7F
            if length == 126:
                length = struct.unpack("!H", self._read_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self._read_exact(8))[0]
            mask_key = self._read_exact(4) if masked else b""
            payload = self._read_exact(length) if length > 0 else b""
            if masked and payload:
                payload = bytes(b ^ mask_key[i & 3] for i, b in enumerate(payload))

            if opcode == 0x9:  # Ping -> auto-Pong
                self._send_frame(0xA, payload)
                continue
            if opcode == 0xA:  # Pong -> ignore
                continue
            if opcode == 0x8:  # Close
                try:
                    self._send_frame(0x8, b"")
                except OSError:
                    pass
                raise ConnectionError("Server closed WebSocket connection")

            if opcode != 0x0:
                msg_opcode = opcode
            chunks.append(payload)
            if fin:
                break

        full_payload = b"".join(chunks)
        if msg_opcode != 0x1:
            raise ValueError(f"Expected WebSocket text JSON frame, got opcode=0x{msg_opcode or 0:x}")
        return json.loads(full_payload.decode("utf-8"))

    def close(self) -> None:
        if self._sock is not None:
            try:
                self._send_frame(0x8, b"")
            except OSError:
                pass
            try:
                self._sock.close()
            finally:
                self._sock = None


def _http_to_ws_url(base_url: str, path: str) -> str:
    raw = base_url.strip().rstrip("/")
    if "://" not in raw:
        raw = f"http://{raw}"
    parsed = urlparse(raw)
    scheme = "wss" if parsed.scheme.lower() == "https" else "ws"
    base_path = parsed.path.rstrip("/")
    norm_path = path if path.startswith("/") else f"/{path}"
    return f"{scheme}://{parsed.netloc}{base_path}{norm_path}"


def run_folotoy_sim(
    base_url: str,
    token: str,
    fixture: dict[str, Any],
    *,
    device_id: str = "sim-folotoy-passport-01",
) -> dict[str, Any]:
    """Simulate FoloToy AI Passport (ESP32-C3, 0 PSRAM, ES8311, CW2017, GPIO0 3-key)."""
    session_id = f"sim_folotoy_{uuid.uuid4().hex[:8]}"

    code, reg = api_json(
        base_url,
        "POST",
        "/api/devices/register",
        token=token,
        payload={
            "device_id": device_id,
            "vendor": "esp32",
            "device_name": "Simulated FoloToy AI Passport",
            "firmware_version": "1.0.0",
            "battery_pct": 82,
            "transport": "wifi",
            "metadata": {
                "board": "folotoy-ai-passport",
                "codec": "es8311",
                "psram_kb": 0,
            },
        },
    )
    _require(code == 200 and reg.get("ok") is True, f"FoloToy register failed ({code}): {reg}")
    reg_meta = (reg.get("device") or {}).get("metadata") or {}
    _require(reg_meta.get("psram_kb") == 0, f"Expected psram_kb=0 in metadata, got: {reg}")

    code, hb = api_json(
        base_url,
        "POST",
        f"/api/devices/{device_id}/heartbeat",
        token=token,
        payload={"battery_pct": 82, "vendor": "esp32", "transport": "wifi"},
    )
    _require(code == 200 and hb.get("ok") is True, f"FoloToy heartbeat failed ({code}): {hb}")
    _require((hb.get("device") or {}).get("battery_pct") == 82, f"Expected battery_pct=82, got: {hb}")

    pcm_bytes: bytes = fixture["pcm_bytes"]
    _require(len(pcm_bytes) > 0, "Generated PCM fixture is empty")

    # 120ms @ 16kHz 16-bit mono = 3840 B PCM16 -> 960 B 4:1 IMA-ADPCM (no >32KB ring buffers)
    max_pcm_slice_bytes = 3840
    max_adpcm_frame_bytes = 960
    total_frames = (len(pcm_bytes) + max_pcm_slice_bytes - 1) // max_pcm_slice_bytes
    highlight_after_frame = max(1, total_frames // 2)

    ws_url = _http_to_ws_url(base_url, "/ws/ingest/stream")
    ws_headers = {"X-Device-Token": token} if token else {}

    adpcm_state = [0, 0]
    frame_count = 0
    max_frame_bytes = 0
    total_adpcm_bytes = 0
    highlight_ack: dict[str, Any] | None = None
    committed: dict[str, Any] | None = None

    with _StdlibWebSocket(ws_url, headers=ws_headers, timeout=120.0) as ws:
        ws.send_json(
            {
                "type": "start",
                "device_type": "esp32",
                "device_id": device_id,
                "device_name": "Simulated FoloToy AI Passport",
                "firmware_version": "1.0.0",
                "battery_pct": 82,
                "transport": "wifi",
                "session_id": session_id,
                "codec": "adpcm",
                "sample_rate": 16000,
                "channels": 1,
                "chunk_sec": 15,
                "sync": True,
            }
        )
        ready = ws.recv_json()
        _require(
            ready.get("ok") is True and ready.get("event") == "ready",
            f"Expected WS ready event, got: {ready}",
        )

        for offset in range(0, len(pcm_bytes), max_pcm_slice_bytes):
            pcm_slice = pcm_bytes[offset : offset + max_pcm_slice_bytes]
            _require(
                len(pcm_slice) <= max_pcm_slice_bytes,
                f"PCM slice {len(pcm_slice)} exceeds 120ms limit ({max_pcm_slice_bytes}B)",
            )
            adpcm_frame = _encode_ima_adpcm_frame(pcm_slice, adpcm_state)
            _require(
                0 < len(adpcm_frame) <= max_adpcm_frame_bytes,
                f"ADPCM frame {len(adpcm_frame)} exceeds 120ms/4:1 limit ({max_adpcm_frame_bytes}B)",
            )
            ws.send_binary(adpcm_frame)
            frame_count += 1
            total_adpcm_bytes += len(adpcm_frame)
            if len(adpcm_frame) > max_frame_bytes:
                max_frame_bytes = len(adpcm_frame)

            if frame_count == highlight_after_frame:
                ws.send_json({"type": "highlight", "note": "Passport UP 重点标记"})
                while True:
                    msg = ws.recv_json()
                    if msg.get("event") == "chunk_committed":
                        # Reset ADPCM state if an auto chunk_sec boundary happened to fire
                        adpcm_state = [0, 0]
                        continue
                    highlight_ack = msg
                    break
                _require(
                    highlight_ack is not None
                    and highlight_ack.get("ok") is True
                    and highlight_ack.get("event") == "highlight_recorded",
                    f"Expected highlight_recorded response, got: {highlight_ack}",
                )

        ws.send_json({"type": "flush"})
        while True:
            msg = ws.recv_json()
            if msg.get("event") == "chunk_committed":
                committed = msg
                break
            raise AssertionError(f"Unexpected WS message waiting for chunk_committed: {msg}")

        _require(committed.get("ok") is True, f"Expected chunk_committed ok=True, got: {committed}")
        _require(committed.get("codec") == "adpcm", f"Expected codec='adpcm', got: {committed}")
        _require(committed.get("is_highlight") is True, f"Expected is_highlight=True, got: {committed}")

        transcript = str(committed.get("transcript") or "").strip()
        if fixture["is_real_speech"]:
            has_cjk = any("\u4e00" <= ch <= "\u9fff" for ch in transcript)
            _require(
                bool(transcript) and has_cjk,
                f"Expected non-empty Chinese transcript on FoloToy real speech, got: {committed}",
            )

        ws.send_json({"type": "stop"})

    return {
        "mode": "folotoy",
        "ok": True,
        "device_id": device_id,
        "session_id": session_id,
        "task_id": committed.get("task_id"),
        "battery_pct": 82,
        "codec": "adpcm",
        "frame_count": frame_count,
        "max_frame_bytes": max_frame_bytes,
        "total_adpcm_bytes": total_adpcm_bytes,
        "highlight_recorded": True,
        "is_highlight": committed.get("is_highlight"),
        "transcript": transcript,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="EchoBean Hardware E2E Simulator")
    parser.add_argument(
        "--mode",
        choices=("all", "esp32", "plaud", "watch_folder", "folotoy"),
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
    parser.add_argument(
        "--device-id",
        default="",
        help="Optional explicit device_id override for multi-device esp32/folotoy simulations",
    )
    args = parser.parse_args(argv)

    modes = ["esp32", "plaud", "watch_folder", "folotoy"] if args.mode == "all" else [args.mode]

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
            "folotoy": run_folotoy_sim,
        }

        for mode in modes:
            t0 = time.monotonic()
            try:
                custom_dev = args.device_id.strip()
                if custom_dev and mode in ("esp32", "folotoy"):
                    res = runners[mode](args.base_url, args.token, fixture, device_id=custom_dev)
                else:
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
