"""Local zero-cost ASR engine (mlx-whisper / whisper-cli / faster-whisper) with ffmpeg preprocessing."""

from __future__ import annotations

import importlib.util
import platform
import shutil
import subprocess
import tempfile
from pathlib import Path
from typing import Any

from backend.config import EchoBeanConfig, load_config, resolve_path

CHINESE_PROMPT = "以下是普通话简体中文对话记录。"


def find_binary(name: str, extra_paths: tuple[str, ...] = ()) -> str | None:
    """Locate a CLI binary on PATH or common Homebrew locations."""
    found = shutil.which(name)
    if found:
        return found
    for candidate in extra_paths:
        if Path(candidate).is_file():
            return candidate
    for prefix in ("/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"):
        candidate = Path(prefix) / name
        if candidate.is_file():
            return str(candidate)
    return None


def is_apple_silicon() -> bool:
    return platform.system() == "Darwin" and platform.machine().lower() in ("arm64", "aarch64")


def resolve_whisper_model(configured_model: str = "") -> Path | None:
    """Resolve ggml model path from user config, ~/Desktop/whisper/models, or ~/.cache/echobean/models."""
    desktop_models = Path.home() / "Desktop" / "whisper" / "models"
    cache_models = Path.home() / ".cache" / "echobean" / "models"

    if configured_model:
        candidate = resolve_path(configured_model)
        if candidate.is_file():
            return candidate
        for folder in (desktop_models, cache_models):
            joined = folder / configured_model
            if joined.is_file():
                return joined

    preferred_names = (
        "ggml-small.bin",
        "ggml-base.bin",
        "ggml-medium.bin",
        "ggml-large-v3.bin",
        "ggml-large-v3-turbo.bin",
    )
    # Prefer ~/.cache/echobean/models over ~/Desktop/whisper/models to avoid macOS TCC Desktop prompts in GUI apps
    for folder in (cache_models, desktop_models):
        for name in preferred_names:
            p = folder / name
            if p.is_file():
                return p
        if folder.is_dir():
            bins = sorted(folder.glob("ggml-*.bin"))
            if bins:
                return bins[0]
    return None


def _has_module(mod_name: str) -> bool:
    return importlib.util.find_spec(mod_name) is not None


def select_asr_engine(cfg: EchoBeanConfig | None = None) -> tuple[str, str]:
    """Select best available ASR engine and return (engine_name, model_display)."""
    cfg = cfg or load_config()
    whisper_cli = find_binary("whisper-cli", ("/opt/homebrew/bin/whisper-cli",))
    ggml_model = resolve_whisper_model(cfg.asr_model)
    mlx_available = is_apple_silicon() and _has_module("mlx_whisper")
    faster_available = _has_module("faster_whisper")

    requested = (cfg.asr_engine or "auto").strip().lower()
    if requested == "mlx-whisper":
        model = cfg.asr_model or "mlx-community/whisper-small-mlx"
        return ("mlx-whisper", model) if mlx_available else ("mlx-whisper", "")
    if requested == "whisper-cli":
        return ("whisper-cli", ggml_model.name if ggml_model else "")
    if requested == "faster-whisper":
        model = cfg.asr_model or "small"
        return ("faster-whisper", model) if faster_available else ("faster-whisper", "")

    # Auto priority: mlx-whisper -> whisper-cli -> faster-whisper
    if mlx_available:
        return ("mlx-whisper", cfg.asr_model or "mlx-community/whisper-small-mlx")
    if whisper_cli and ggml_model:
        return ("whisper-cli", ggml_model.name)
    if faster_available:
        return ("faster-whisper", cfg.asr_model or "small")
    if whisper_cli:
        return ("whisper-cli", "")
    return ("none", "")


def get_asr_status(cfg: EchoBeanConfig | None = None) -> dict[str, Any]:
    """Return ASR & ffmpeg readiness info for /api/health."""
    cfg = cfg or load_config()
    ffmpeg_bin = find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    whisper_cli = find_binary("whisper-cli", ("/opt/homebrew/bin/whisper-cli",))
    ggml_model = resolve_whisper_model(cfg.asr_model)
    engine, model_name = select_asr_engine(cfg)

    ready = False
    if engine == "mlx-whisper":
        ready = is_apple_silicon() and _has_module("mlx_whisper") and bool(ffmpeg_bin)
    elif engine == "whisper-cli":
        ready = bool(whisper_cli and ggml_model and ffmpeg_bin)
    elif engine == "faster-whisper":
        ready = _has_module("faster_whisper") and bool(ffmpeg_bin)

    return {
        "asr_engine": engine,
        "asr_ready": ready,
        "asr_model": model_name,
        "ffmpeg_ready": bool(ffmpeg_bin),
        "apple_silicon": is_apple_silicon(),
    }


def probe_duration_sec(audio_path: Path) -> float:
    """Probe media duration in seconds using ffprobe if available."""
    ffprobe = find_binary("ffprobe", ("/opt/homebrew/bin/ffprobe",))
    if not ffprobe:
        return 0.0
    try:
        proc = subprocess.run(
            [
                ffprobe,
                "-v",
                "error",
                "-show_entries",
                "format=duration",
                "-of",
                "default=noprint_wrappers=1:nokey=1",
                str(audio_path),
            ],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout.strip():
            return round(float(proc.stdout.strip()), 2)
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return 0.0


def convert_to_wav16k(input_path: Path, output_wav: Path) -> None:
    """Convert incoming audio to 16kHz mono 16-bit PCM WAV using ffmpeg."""
    ffmpeg_bin = find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    if not ffmpeg_bin:
        raise RuntimeError("ffmpeg not found; install via `brew install ffmpeg`.")
    proc = subprocess.run(
        [
            ffmpeg_bin,
            "-y",
            "-i",
            str(input_path),
            "-ar",
            "16000",
            "-ac",
            "1",
            "-c:a",
            "pcm_s16le",
            str(output_wav),
        ],
        capture_output=True,
        text=True,
        timeout=120,
        check=False,
    )
    if proc.returncode != 0 or not output_wav.is_file():
        err = (proc.stderr or proc.stdout or "").strip()[-400:]
        raise RuntimeError(f"ffmpeg audio conversion failed: {err}")


def _transcribe_whisper_cli(wav_path: Path, cfg: EchoBeanConfig) -> tuple[str, str]:
    whisper_cli = find_binary("whisper-cli", ("/opt/homebrew/bin/whisper-cli",))
    if not whisper_cli:
        raise RuntimeError("whisper-cli not found at /opt/homebrew/bin/whisper-cli")
    model_path = resolve_whisper_model(cfg.asr_model)
    if not model_path:
        raise RuntimeError(
            "Whisper ggml model not found (checked ~/Desktop/whisper/models/ggml-small.bin and ~/.cache/echobean/models/)"
        )

    proc = subprocess.run(
        [
            whisper_cli,
            "-m",
            str(model_path),
            "-f",
            str(wav_path),
            "-l",
            "zh",
            "-nt",
            "--prompt",
            CHINESE_PROMPT,
        ],
        capture_output=True,
        text=True,
        timeout=300,
        check=False,
    )
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()[-400:]
        raise RuntimeError(f"whisper-cli failed (code {proc.returncode}): {err}")

    lines = [line.strip() for line in proc.stdout.splitlines() if line.strip()]
    text = " ".join(lines).strip()
    return text, model_path.name


def _transcribe_mlx_whisper(wav_path: Path, cfg: EchoBeanConfig) -> tuple[str, str]:
    import mlx_whisper  # type: ignore

    repo = cfg.asr_model or "mlx-community/whisper-small-mlx"
    result = mlx_whisper.transcribe(
        str(wav_path),
        path_or_hf_repo=repo,
        language="zh",
        initial_prompt=CHINESE_PROMPT,
    )
    text = (result.get("text") or "").strip() if isinstance(result, dict) else str(result).strip()
    return text, repo


def _transcribe_faster_whisper(wav_path: Path, cfg: EchoBeanConfig) -> tuple[str, str]:
    from faster_whisper import WhisperModel  # type: ignore

    model_name = cfg.asr_model or "small"
    model = WhisperModel(model_name, device="cpu", compute_type="int8")
    segments, _ = model.transcribe(
        str(wav_path),
        language="zh",
        initial_prompt=CHINESE_PROMPT,
    )
    text = " ".join(seg.text.strip() for seg in segments if seg.text.strip()).strip()
    return text, model_name


def transcribe_audio(
    audio_path: str | Path,
    *,
    cfg: EchoBeanConfig | None = None,
    duration_sec: float = 0.0,
) -> dict[str, Any]:
    """Convert audio to 16kHz mono WAV and transcribe with the best local engine."""
    cfg = cfg or load_config()
    src = Path(audio_path)
    if not src.is_file():
        raise FileNotFoundError(f"Audio file not found: {src}")

    measured_duration = duration_sec if duration_sec > 0 else probe_duration_sec(src)
    engine, _ = select_asr_engine(cfg)
    if engine == "none":
        raise RuntimeError("No local ASR engine available (checked mlx-whisper, whisper-cli, faster-whisper).")

    with tempfile.TemporaryDirectory(prefix="echobean_asr_") as tmpdir:
        wav_path = Path(tmpdir) / "audio_16k.wav"
        convert_to_wav16k(src, wav_path)
        if measured_duration <= 0:
            measured_duration = probe_duration_sec(wav_path)

        if engine == "mlx-whisper":
            text, model_name = _transcribe_mlx_whisper(wav_path, cfg)
        elif engine == "whisper-cli":
            text, model_name = _transcribe_whisper_cli(wav_path, cfg)
        elif engine == "faster-whisper":
            text, model_name = _transcribe_faster_whisper(wav_path, cfg)
        else:
            raise RuntimeError(f"Unsupported ASR engine: {engine}")

    return {
        "text": text,
        "engine": engine,
        "model": model_name,
        "duration_sec": round(float(measured_duration or 0.0), 2),
    }
