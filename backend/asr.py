"""Local zero-cost ASR engine (SenseVoice / mlx-whisper / whisper-cli / faster-whisper) with anti-hallucination pipeline."""

from __future__ import annotations

import importlib.util
import math
import platform
import re
import shutil
import subprocess
import tempfile
import threading
import wave
from pathlib import Path
from typing import Any

import numpy as np

from backend.config import EchoBeanConfig, load_config, resolve_path

CHINESE_PROMPT = "以下是普通话简体中文对话记录。"
DEFAULT_MLX_WHISPER_REPO = "mlx-community/whisper-large-v3-turbo-q4"

_SENSEVOICE_LOCK = threading.Lock()
_SENSEVOICE_CACHE: dict[tuple[str, str], Any] = {}
_MLX_LOCK = threading.Lock()

_SENSEVOICE_TAG_RE = re.compile(r"<\|[^|]*\|>")
_PUNCT_ONLY_RE = re.compile(r"^[\s.,!?;:，。！？；：、\"'“”‘’\-—~·…()\[\]【】]+$")
_HALLUCINATION_PATTERNS = (
    re.compile(r"中文字幕(?:\s*[:：]\s*[A-Za-z0-9_.\-]+)?", re.IGNORECASE),
    re.compile(r"请不吝点赞[，,、\s]*(?:订阅[，,、\s]*)?(?:转发[，,、\s]*)?(?:打赏支持)?"),
    re.compile(r"订阅[^。！？\n]{0,12}转发"),
    re.compile(r"打赏支持"),
    re.compile(r"明镜与点点"),
    re.compile(r"以下是普通话简体中文对话记录[。.]?"),
    re.compile(r"字幕由[^。！？\n]{0,20}提供"),
    re.compile(r"Amara\.org", re.IGNORECASE),
    re.compile(r"(?:谢谢观看|感谢收看)[！!。.]?"),
)


def _cache_models_dir() -> Path:
    return Path.home() / ".cache" / "echobean" / "models"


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


def _has_module(mod_name: str) -> bool:
    return importlib.util.find_spec(mod_name) is not None


def resolve_sensevoice_model(configured_model: str = "") -> tuple[Path, Path] | None:
    """Resolve SenseVoice (model.int8.onnx, tokens.txt) paths."""
    candidates: list[Path] = []
    if configured_model:
        p = resolve_path(configured_model)
        if p.is_file() and p.suffix == ".onnx":
            tok = p.parent / "tokens.txt"
            if tok.is_file():
                return p, tok
        elif p.is_dir():
            candidates.append(p)
        joined = _cache_models_dir() / configured_model
        if joined.is_dir():
            candidates.append(joined)

    candidates.append(_cache_models_dir() / "sensevoice-small")
    for folder in candidates:
        if not folder.is_dir():
            continue
        tok = folder / "tokens.txt"
        if not tok.is_file():
            continue
        for model_name in ("model.int8.onnx", "model.onnx"):
            model_path = folder / model_name
            if model_path.is_file():
                return model_path, tok
    return None


def resolve_mlx_whisper_model(configured_model: str = "") -> str:
    """Resolve local MLX Whisper directory or HuggingFace repo ID."""
    if configured_model:
        raw = configured_model.strip()
        if raw and not raw.endswith((".bin", ".onnx")) and "sensevoice" not in raw.lower():
            local_cand = resolve_path(raw)
            if local_cand.is_dir() and (local_cand / "config.json").is_file():
                return str(local_cand)
            if "/" in raw or raw.startswith("mlx-community/"):
                return raw

    local_turbo = _cache_models_dir() / "whisper-large-v3-turbo-q4"
    if (local_turbo / "config.json").is_file() and (local_turbo / "weights.npz").is_file():
        return str(local_turbo)
    return DEFAULT_MLX_WHISPER_REPO


def resolve_whisper_model(configured_model: str = "") -> Path | None:
    """Resolve ggml model path, preferring large-v3-turbo over ggml-small.bin."""
    desktop_models = Path.home() / "Desktop" / "whisper" / "models"
    cache_models = _cache_models_dir()

    if configured_model and (configured_model.endswith(".bin") or "ggml" in configured_model.lower()):
        candidate = resolve_path(configured_model)
        if candidate.is_file():
            return candidate
        for folder in (cache_models, desktop_models):
            joined = folder / configured_model
            if joined.is_file():
                return joined

    preferred_names = (
        "ggml-large-v3-turbo.bin",
        "ggml-large-v3-turbo-q5_0.bin",
        "ggml-large-v3-turbo-q8_0.bin",
        "ggml-large-v3.bin",
        "ggml-medium.bin",
        "ggml-small.bin",
        "ggml-base.bin",
    )
    # Prefer ~/.cache/echobean/models over ~/Desktop/whisper/models to avoid macOS TCC Desktop prompts
    for folder in (cache_models, desktop_models):
        if not folder.is_dir():
            continue
        turbo_bins = sorted(folder.glob("ggml-large-v3-turbo*.bin"))
        if turbo_bins:
            return turbo_bins[0]
        for name in preferred_names:
            p = folder / name
            if p.is_file():
                return p
        bins = sorted(folder.glob("ggml-*.bin"))
        if bins:
            return bins[0]
    return None


def _display_model_name(model_ref: str) -> str:
    p = Path(model_ref)
    if p.exists():
        return p.name
    return model_ref


def select_asr_engine(
    cfg: EchoBeanConfig | None = None,
    *,
    engine_override: str | None = None,
) -> tuple[str, str]:
    """Select best available ASR engine and return (engine_name, model_display)."""
    cfg = cfg or load_config()
    requested = (engine_override or cfg.asr_engine or "auto").strip().lower()

    sv_available = _has_module("sherpa_onnx") and (
        resolve_sensevoice_model(cfg.asr_model if requested == "sensevoice" else "") is not None
    )
    mlx_available = is_apple_silicon() and _has_module("mlx_whisper")
    whisper_cli = find_binary("whisper-cli", ("/opt/homebrew/bin/whisper-cli",))
    ggml_model = resolve_whisper_model(cfg.asr_model if requested == "whisper-cli" else "")
    faster_available = _has_module("faster_whisper")

    if requested == "sensevoice":
        sv = resolve_sensevoice_model(cfg.asr_model)
        return ("sensevoice", sv[0].parent.name) if (_has_module("sherpa_onnx") and sv) else ("sensevoice", "")
    if requested == "mlx-whisper":
        model_ref = resolve_mlx_whisper_model(cfg.asr_model)
        return ("mlx-whisper", _display_model_name(model_ref)) if mlx_available else ("mlx-whisper", "")
    if requested == "whisper-cli":
        return ("whisper-cli", ggml_model.name if ggml_model else "")
    if requested == "faster-whisper":
        model = cfg.asr_model or "small"
        return ("faster-whisper", model) if faster_available else ("faster-whisper", "")

    # Auto priority: sensevoice -> mlx-whisper -> whisper-cli -> faster-whisper
    if sv_available:
        sv = resolve_sensevoice_model("")
        assert sv is not None
        return ("sensevoice", sv[0].parent.name)
    if mlx_available:
        model_ref = resolve_mlx_whisper_model(cfg.asr_model)
        return ("mlx-whisper", _display_model_name(model_ref))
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
    if engine == "sensevoice":
        ready = bool(
            _has_module("sherpa_onnx")
            and resolve_sensevoice_model(cfg.asr_model if cfg.asr_engine == "sensevoice" else "")
            and ffmpeg_bin
        )
    elif engine == "mlx-whisper":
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


def inspect_wav_energy(wav_path: Path) -> dict[str, float]:
    """Compute RMS dBFS, 20ms active speech duration (>-42 dBFS), p95/peak frame RMS, and peak amplitude."""
    with wave.open(str(wav_path), "rb") as wf:
        sample_rate = wf.getframerate() or 16000
        n_frames = wf.getnframes()
        raw_bytes = wf.readframes(n_frames)

    samples = np.frombuffer(raw_bytes, dtype=np.int16).astype(np.float32) / 32768.0
    if samples.size == 0:
        return {
            "duration_sec": 0.0,
            "overall_dbfs": -120.0,
            "active_speech_sec": 0.0,
            "p95_frame_dbfs": -120.0,
            "peak_frame_dbfs": -120.0,
            "peak_amp": 0.0,
        }

    duration_sec = float(samples.size) / float(sample_rate)
    peak_amp = float(np.max(np.abs(samples)))
    overall_rms = float(np.sqrt(np.mean(samples * samples)))
    overall_dbfs = 20.0 * math.log10(max(overall_rms, 1e-9))

    frame_len = max(1, int(sample_rate * 0.02))
    n_complete = samples.size // frame_len
    if n_complete > 0:
        frames = samples[: n_complete * frame_len].reshape(n_complete, frame_len)
        frame_rms = np.sqrt(np.mean(frames * frames, axis=1))
        frame_dbfs = 20.0 * np.log10(np.maximum(frame_rms, 1e-9))
        active_speech_sec = float(np.sum(frame_dbfs > -42.0)) * (float(frame_len) / float(sample_rate))
        p95_frame_dbfs = float(np.percentile(frame_dbfs, 95))
        peak_frame_dbfs = float(np.max(frame_dbfs))
    else:
        active_speech_sec = duration_sec if overall_dbfs > -42.0 else 0.0
        p95_frame_dbfs = overall_dbfs
        peak_frame_dbfs = overall_dbfs

    return {
        "duration_sec": round(duration_sec, 3),
        "overall_dbfs": round(overall_dbfs, 2),
        "active_speech_sec": round(active_speech_sec, 3),
        "p95_frame_dbfs": round(p95_frame_dbfs, 2),
        "peak_frame_dbfs": round(peak_frame_dbfs, 2),
        "peak_amp": round(peak_amp, 5),
    }


def enhance_wav16k(raw_wav: Path, enhanced_wav: Path) -> None:
    """Apply bandpass + dynamic normalization voice enhancement before ASR."""
    ffmpeg_bin = find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    if not ffmpeg_bin:
        raise RuntimeError("ffmpeg not found; install via `brew install ffmpeg`.")
    proc = subprocess.run(
        [
            ffmpeg_bin,
            "-y",
            "-i",
            str(raw_wav),
            "-af",
            "highpass=f=80,lowpass=f=7800,dynaudnorm=f=150:g=15",
            str(enhanced_wav),
        ],
        capture_output=True,
        text=True,
        timeout=120,
        check=False,
    )
    if proc.returncode != 0 or not enhanced_wav.is_file():
        err = (proc.stderr or proc.stdout or "").strip()[-400:]
        raise RuntimeError(f"ffmpeg voice enhancement failed: {err}")


def clean_transcript(text: str, *, duration_sec: float = 0.0) -> str:
    """Strip SenseVoice tags, Whisper/subtitle hallucinations, and short-clip artifacts."""
    cleaned = _SENSEVOICE_TAG_RE.sub("", text or "")
    for pat in _HALLUCINATION_PATTERNS:
        cleaned = pat.sub("", cleaned)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    cleaned = cleaned.lstrip(" ,，.。;；:：、!！?？")
    if not cleaned or _PUNCT_ONLY_RE.match(cleaned):
        return ""
    core = re.sub(r"[\s.,!?;:，。！？；：、\"'“”‘’\-—~·…()\[\]【】]+", "", cleaned)
    if 0.0 < duration_sec < 1.2 and len(core) <= 1:
        return ""
    return cleaned


def _get_sensevoice_recognizer(model_path: Path, tokens_path: Path) -> Any:
    key = (str(model_path), str(tokens_path))
    with _SENSEVOICE_LOCK:
        cached = _SENSEVOICE_CACHE.get(key)
        if cached is not None:
            return cached
        import sherpa_onnx  # type: ignore

        recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            model=str(model_path),
            tokens=str(tokens_path),
            num_threads=4,
            use_itn=True,
            provider="cpu",
        )
        _SENSEVOICE_CACHE[key] = recognizer
        return recognizer


def _transcribe_sensevoice(wav_path: Path, cfg: EchoBeanConfig) -> tuple[str, str]:
    resolved = resolve_sensevoice_model(cfg.asr_model if cfg.asr_engine == "sensevoice" else "")
    if resolved is None:
        raise RuntimeError(
            "SenseVoice model not found at ~/.cache/echobean/models/sensevoice-small/ (model.int8.onnx + tokens.txt)"
        )
    model_path, tokens_path = resolved
    recognizer = _get_sensevoice_recognizer(model_path, tokens_path)

    with wave.open(str(wav_path), "rb") as wf:
        sample_rate = wf.getframerate()
        raw_bytes = wf.readframes(wf.getnframes())
    samples = np.frombuffer(raw_bytes, dtype=np.int16).astype(np.float32) / 32768.0

    with _SENSEVOICE_LOCK:
        stream = recognizer.create_stream()
        stream.accept_waveform(sample_rate, samples)
        recognizer.decode_stream(stream)
        raw_text = stream.result.text or ""

    return raw_text, model_path.parent.name


def _transcribe_mlx_whisper(wav_path: Path, cfg: EchoBeanConfig) -> tuple[str, str]:
    import mlx_whisper  # type: ignore

    repo = resolve_mlx_whisper_model(cfg.asr_model)
    with _MLX_LOCK:
        result = mlx_whisper.transcribe(
            str(wav_path),
            path_or_hf_repo=repo,
            language="zh",
            initial_prompt=CHINESE_PROMPT,
            condition_on_previous_text=False,
            no_speech_threshold=0.6,
            compression_ratio_threshold=2.2,
            logprob_threshold=-0.8,
        )
    text = (result.get("text") or "").strip() if isinstance(result, dict) else str(result).strip()
    return text, _display_model_name(repo)


def _transcribe_whisper_cli(wav_path: Path, cfg: EchoBeanConfig) -> tuple[str, str]:
    whisper_cli = find_binary("whisper-cli", ("/opt/homebrew/bin/whisper-cli",))
    if not whisper_cli:
        raise RuntimeError("whisper-cli not found at /opt/homebrew/bin/whisper-cli")
    model_path = resolve_whisper_model(cfg.asr_model)
    if not model_path:
        raise RuntimeError(
            "Whisper ggml model not found (checked ~/.cache/echobean/models/ and ~/Desktop/whisper/models/)"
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
    engine_override: str | None = None,
) -> dict[str, Any]:
    """Run 3-layer anti-hallucination + voice enhancement + local ASR pipeline."""
    cfg = cfg or load_config()
    src = Path(audio_path)
    if not src.is_file():
        raise FileNotFoundError(f"Audio file not found: {src}")

    measured_duration = duration_sec if duration_sec > 0 else probe_duration_sec(src)
    engine, selected_model = select_asr_engine(cfg, engine_override=engine_override)
    if engine == "none":
        raise RuntimeError(
            "No local ASR engine available (checked sensevoice, mlx-whisper, whisper-cli, faster-whisper)."
        )

    with tempfile.TemporaryDirectory(prefix="echobean_asr_") as tmpdir:
        raw_wav = Path(tmpdir) / "raw_16k.wav"
        convert_to_wav16k(src, raw_wav)
        energy = inspect_wav_energy(raw_wav)
        if measured_duration <= 0:
            measured_duration = energy["duration_sec"] or probe_duration_sec(raw_wav)

        # Step A: Pre-enhancement silence / energy gate
        is_low_energy = (
            energy["active_speech_sec"] < 0.55
            or (energy["p95_frame_dbfs"] < -38.0 and energy["peak_amp"] < 0.012)
        )
        if is_low_energy:
            return {
                "text": "",
                "engine": engine,
                "model": selected_model,
                "duration_sec": round(float(measured_duration or 0.0), 2),
                "skipped_reason": "low_energy_silence",
            }

        # Step B: Voice enhancement before ASR
        enhanced_wav = Path(tmpdir) / "enhanced_16k.wav"
        enhance_wav16k(raw_wav, enhanced_wav)

        if engine == "sensevoice":
            raw_text, model_name = _transcribe_sensevoice(enhanced_wav, cfg)
        elif engine == "mlx-whisper":
            raw_text, model_name = _transcribe_mlx_whisper(enhanced_wav, cfg)
        elif engine == "whisper-cli":
            raw_text, model_name = _transcribe_whisper_cli(enhanced_wav, cfg)
        elif engine == "faster-whisper":
            raw_text, model_name = _transcribe_faster_whisper(enhanced_wav, cfg)
        else:
            raise RuntimeError(f"Unsupported ASR engine: {engine}")

    # Step C: Post-ASR hallucination filter
    text = clean_transcript(raw_text, duration_sec=float(measured_duration or 0.0))

    return {
        "text": text,
        "engine": engine,
        "model": model_name,
        "duration_sec": round(float(measured_duration or 0.0), 2),
    }
