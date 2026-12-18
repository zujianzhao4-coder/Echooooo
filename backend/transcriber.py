"""Pluggable ASR provider abstraction layer (local zero-cost + low-cost OpenAI-compatible cloud)."""

from __future__ import annotations

import importlib.util
import math
import os
import platform
import re
import shutil
import subprocess
import sys
import threading
import time
import wave
from abc import ABC, abstractmethod
from dataclasses import replace
from pathlib import Path
from typing import Any
from urllib.parse import urlparse

import httpx
import numpy as np

from backend.config import (
    EchoBeanConfig,
    SECRET_MASK,
    get_data_dir,
    load_config,
    resolve_path,
    temporary_directory,
)

CHINESE_PROMPT = "以下是普通话简体中文对话记录。"
DEFAULT_MLX_WHISPER_REPO = "mlx-community/whisper-large-v3-turbo-q4"

CLOUD_ASR_PRESETS: dict[str, dict[str, str]] = {
    "siliconflow": {
        "id": "siliconflow",
        "name": "SiliconFlow (SenseVoiceSmall · 极低成本)",
        "base_url": "https://api.siliconflow.cn/v1",
        "model": "FunAudioLLM/SenseVoiceSmall",
    },
    "groq": {
        "id": "groq",
        "name": "Groq (Whisper Large-v3-Turbo · 极速)",
        "base_url": "https://api.groq.com/openai/v1",
        "model": "whisper-large-v3-turbo",
    },
    "openai": {
        "id": "openai",
        "name": "OpenAI (gpt-4o-mini-transcribe / whisper-1)",
        "base_url": "https://api.openai.com/v1",
        "model": "gpt-4o-mini-transcribe",
    },
    "custom": {
        "id": "custom",
        "name": "自定义 OpenAI-Compatible 网关",
        "base_url": "",
        "model": "",
    },
}

_ENGINE_ALIASES: dict[str, str] = {
    "auto": "auto",
    "sensevoice": "sensevoice",
    "sensevoice-small": "sensevoice",
    "sensevoice_local": "sensevoice",
    "mlx-whisper": "mlx-whisper",
    "mlx_whisper": "mlx-whisper",
    "mlx": "mlx-whisper",
    "whisper-cli": "whisper-cli",
    "whisper_cpp": "whisper-cli",
    "whisper-cpp": "whisper-cli",
    "whisper.cpp": "whisper-cli",
    "faster-whisper": "faster-whisper",
    "faster_whisper": "faster-whisper",
    "cloud": "cloud",
    "cloud_openai_compat": "cloud",
    "openai_compat": "cloud",
    "siliconflow": "cloud",
    "groq": "cloud",
    "openai": "cloud",
}

_SENSEVOICE_LOCK = threading.Lock()
_SENSEVOICE_CACHE: dict[tuple[str, str, str], Any] = {}
_FASTER_WHISPER_LOCK = threading.Lock()
_FASTER_WHISPER_CACHE: dict[str, Any] = {}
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
    re.compile(r"詞者\s*輾雲"),
)


def _cache_models_dir() -> Path:
    env_dir = os.environ.get("ECHOBEAN_MODELS_DIR", "").strip()
    if env_dir:
        return Path(env_dir).expanduser()
    echooooo_dir = Path.home() / ".cache" / "echooooo" / "models"
    legacy_dir = Path.home() / ".cache" / "echobean" / "models"
    if (echooooo_dir / "sensevoice-small" / "model.int8.onnx").is_file():
        return echooooo_dir
    if (legacy_dir / "sensevoice-small" / "model.int8.onnx").is_file():
        return legacy_dir
    return echooooo_dir


def find_binary(name: str, extra_paths: tuple[str, ...] = ()) -> str | None:
    """Locate a CLI binary, preferring bundled runtime binaries before PATH/Homebrew."""
    bundled_dirs: list[Path] = []
    env_bin_dir = os.environ.get("ECHOBEAN_BUNDLED_BIN_DIR", "").strip()
    if env_bin_dir:
        for part in env_bin_dir.split(os.pathsep):
            clean_part = part.strip()
            if clean_part:
                bundled_dirs.append(Path(clean_part).expanduser())

    exe_parent = Path(sys.executable).parent
    runtime_bin = get_data_dir() / "runtime" / "bin"
    bundled_dirs.extend([exe_parent / "bin", exe_parent, runtime_bin])

    for directory in bundled_dirs:
        candidate = directory / name
        if candidate.is_file():
            return str(candidate)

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
    if name == "ffmpeg":
        try:
            import imageio_ffmpeg  # type: ignore[import-not-found]

            ff_exe = imageio_ffmpeg.get_ffmpeg_exe()
            if ff_exe and Path(ff_exe).is_file():
                return str(ff_exe)
        except Exception:
            pass
    return None


def is_apple_silicon() -> bool:
    return platform.system() == "Darwin" and platform.machine().lower() in ("arm64", "aarch64")


def _has_module(mod_name: str) -> bool:
    return importlib.util.find_spec(mod_name) is not None


def normalize_engine_name(raw: str | None) -> str:
    cleaned = (raw or "auto").strip().lower()
    return _ENGINE_ALIASES.get(cleaned, cleaned or "auto")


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
        try:
            if not tok.is_file() or tok.stat().st_size <= 0:
                continue
            for model_name in ("model.int8.onnx", "model.onnx"):
                model_path = folder / model_name
                if model_path.is_file() and model_path.stat().st_size > 0:
                    return model_path, tok
        except OSError:
            continue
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
    # Prefer ~/.cache/echooooo/models over ~/Desktop/whisper/models to avoid macOS TCC Desktop prompts
    search_folders = [cache_models]
    if not os.environ.get("ECHOBEAN_MODELS_DIR", "").strip():
        legacy_models = Path.home() / ".cache" / "echobean" / "models"
        if legacy_models not in search_folders:
            search_folders.append(legacy_models)
    search_folders.append(desktop_models)
    for folder in search_folders:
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


def _same_url_origin(a: str, b: str) -> bool:
    pa = urlparse((a or "").strip())
    pb = urlparse((b or "").strip())
    return (pa.scheme or "").lower() == (pb.scheme or "").lower() and (pa.netloc or "").lower() == (pb.netloc or "").lower()


def _resolve_cloud_settings(
    cfg: EchoBeanConfig,
    *,
    preset_override: str | None = None,
    base_url_override: str | None = None,
    model_override: str | None = None,
    api_key_override: str | None = None,
) -> tuple[str, str, str, str]:
    preset_key = (preset_override or cfg.asr_cloud_preset or "siliconflow").strip().lower()
    preset = CLOUD_ASR_PRESETS.get(preset_key, CLOUD_ASR_PRESETS["custom"])

    saved_base_url = (cfg.asr_cloud_base_url or preset["base_url"]).strip().rstrip("/")
    override_base = (base_url_override or "").strip().rstrip("/")
    base_url = override_base or saved_base_url
    model = (model_override or cfg.asr_cloud_model or preset["model"]).strip()

    explicit_key = (
        api_key_override.strip()
        if (api_key_override is not None and api_key_override.strip() and api_key_override.strip() != SECRET_MASK)
        else ""
    )
    if explicit_key:
        key = explicit_key
    elif override_base and not _same_url_origin(override_base, saved_base_url):
        # Never forward stored ASR API key to a different caller-supplied host
        key = ""
    else:
        key = (cfg.asr_cloud_api_key or "").strip() or os.environ.get("ECHOBEAN_ASR_API_KEY", "").strip()
    return preset_key, base_url, model, key


class ASRProvider(ABC):
    """Abstract base class for pluggable local and cloud ASR providers."""

    provider_id: str

    @abstractmethod
    def is_available(self, cfg: EchoBeanConfig) -> bool:
        raise NotImplementedError

    @abstractmethod
    def model_display(self, cfg: EchoBeanConfig) -> str:
        raise NotImplementedError

    @abstractmethod
    def transcribe_wav(self, wav_path: Path, cfg: EchoBeanConfig, *, prompt: str | None = None) -> tuple[str, str]:
        """Return (raw_text, model_display_name) from an enhanced 16kHz mono WAV file."""
        raise NotImplementedError


def _resolve_asr_language(cfg: EchoBeanConfig) -> str:
    rec_lang = (getattr(cfg, "recognition_language", "auto") or "auto").strip().lower()
    if rec_lang in ("zh", "en", "ja", "ko"):
        return rec_lang
    lang = (getattr(cfg, "asr_language", "zh-en") or "zh-en").strip().lower()
    return lang if lang in ("zh", "en", "ja", "ko", "zh-en") else "zh-en"


def _build_asr_prompt(cfg: EchoBeanConfig, hotwords: list[str] | None = None) -> str:
    """Build Whisper/cloud ASR initial prompt combining base language hint + learned glossary."""
    lang = _resolve_asr_language(cfg)
    parts: list[str] = []
    if lang in ("zh", "zh-en"):
        parts.append(CHINESE_PROMPT)
    clean_words = [str(w).strip() for w in (hotwords or []) if str(w).strip()][:40]
    if clean_words:
        # Keep prompt concise (< 400 chars) so Whisper doesn't hallucinate or exceed token limit
        joined = ", ".join(clean_words)
        if len(joined) > 320:
            joined = joined[:320].rsplit(",", 1)[0].strip()
        if joined:
            parts.append(f"常用专有名词：{joined}。")
    return " ".join(parts).strip()


def _get_sensevoice_recognizer(model_path: Path, tokens_path: Path, language: str = "auto") -> Any:
    key = (str(model_path), str(tokens_path), language)
    with _SENSEVOICE_LOCK:
        cached = _SENSEVOICE_CACHE.get(key)
        if cached is not None:
            return cached
        import sherpa_onnx  # type: ignore

        recognizer = sherpa_onnx.OfflineRecognizer.from_sense_voice(
            model=str(model_path),
            tokens=str(tokens_path),
            num_threads=4,
            language=language,
            use_itn=True,
            provider="cpu",
        )
        _SENSEVOICE_CACHE[key] = recognizer
        return recognizer


class SenseVoiceLocalProvider(ASRProvider):
    """Local zero-cost Alibaba SenseVoiceSmall (sherpa-onnx) with chunked low-memory decoding."""

    provider_id = "sensevoice"

    def is_available(self, cfg: EchoBeanConfig) -> bool:
        explicit = normalize_engine_name(cfg.asr_engine) == "sensevoice"
        return _has_module("sherpa_onnx") and (
            resolve_sensevoice_model(cfg.asr_model if explicit else "") is not None
        )

    def model_display(self, cfg: EchoBeanConfig) -> str:
        explicit = normalize_engine_name(cfg.asr_engine) == "sensevoice"
        sv = resolve_sensevoice_model(cfg.asr_model if explicit else "")
        return sv[0].parent.name if sv else ""

    def transcribe_wav(self, wav_path: Path, cfg: EchoBeanConfig, *, prompt: str | None = None) -> tuple[str, str]:
        del prompt  # SenseVoice ONNX does not consume text prompts; glossary applies post-ASR.
        explicit = normalize_engine_name(cfg.asr_engine) == "sensevoice"
        resolved = resolve_sensevoice_model(cfg.asr_model if explicit else "")
        if resolved is None:
            sv_dir = _cache_models_dir() / "sensevoice-small"
            raise RuntimeError(
                f"SenseVoice model not found at {sv_dir}/ (model.int8.onnx + tokens.txt)"
            )
        model_path, tokens_path = resolved
        lang = _resolve_asr_language(cfg)
        sv_lang = "auto" if lang == "zh-en" else lang
        recognizer = _get_sensevoice_recognizer(model_path, tokens_path, language=sv_lang)

        with wave.open(str(wav_path), "rb") as wf:
            sample_rate = wf.getframerate() or 16000
            raw_bytes = wf.readframes(wf.getnframes())
        samples = np.frombuffer(raw_bytes, dtype=np.int16).astype(np.float32) / 32768.0
        if samples.size == 0:
            return "", model_path.parent.name

        # Split audio longer than 25s at low-energy boundaries so self-attention RSS stays bounded
        chunk_max = 25 * sample_rate
        min_split = 15 * sample_rate
        win = max(1, int(0.4 * sample_rate))
        hop = max(1, win // 2)
        parts: list[str] = []

        with _SENSEVOICE_LOCK:
            pos = 0
            while pos < samples.size:
                end = min(samples.size, pos + chunk_max)
                if end < samples.size and (end - pos) > min_split:
                    best_idx = end
                    best_rms = 1e9
                    for idx in range(pos + min_split, max(pos + min_split + 1, end - win), hop):
                        seg = samples[idx : idx + win]
                        rms = float(np.sqrt(np.mean(seg * seg)))
                        if rms < best_rms:
                            best_rms = rms
                            best_idx = idx + hop
                    end = best_idx
                seg = samples[pos:end]
                pos = end
                if seg.size == 0 or float(np.sqrt(np.mean(seg * seg))) < 1e-4:
                    continue
                stream = recognizer.create_stream()
                stream.accept_waveform(sample_rate, seg)
                recognizer.decode_stream(stream)
                txt = (stream.result.text or "").strip()
                if txt:
                    parts.append(txt)

        return " ".join(parts).strip(), model_path.parent.name


class MLXWhisperLocalProvider(ASRProvider):
    """Apple Silicon local MLX Whisper (large-v3-turbo-q4) provider."""

    provider_id = "mlx-whisper"

    def is_available(self, cfg: EchoBeanConfig) -> bool:
        return is_apple_silicon() and _has_module("mlx_whisper")

    def model_display(self, cfg: EchoBeanConfig) -> str:
        if not self.is_available(cfg):
            return ""
        return _display_model_name(resolve_mlx_whisper_model(cfg.asr_model))

    def transcribe_wav(self, wav_path: Path, cfg: EchoBeanConfig, *, prompt: str | None = None) -> tuple[str, str]:
        import mlx_whisper  # type: ignore

        repo = resolve_mlx_whisper_model(cfg.asr_model)
        lang = _resolve_asr_language(cfg)
        mlx_kwargs: dict[str, Any] = {
            "path_or_hf_repo": repo,
            "condition_on_previous_text": False,
            "no_speech_threshold": 0.6,
            "compression_ratio_threshold": 2.2,
            "logprob_threshold": -0.8,
        }
        if lang in ("zh", "en", "ja", "ko"):
            mlx_kwargs["language"] = lang
        eff_prompt = (prompt or "").strip() or (CHINESE_PROMPT if lang == "zh" else "")
        if eff_prompt:
            mlx_kwargs["initial_prompt"] = eff_prompt
        with _MLX_LOCK:
            result = mlx_whisper.transcribe(str(wav_path), **mlx_kwargs)
        text = (result.get("text") or "").strip() if isinstance(result, dict) else str(result).strip()
        return text, _display_model_name(repo)


class WhisperCppLocalProvider(ASRProvider):
    """Metal-accelerated Homebrew whisper-cli provider."""

    provider_id = "whisper-cli"

    def is_available(self, cfg: EchoBeanConfig) -> bool:
        whisper_cli = find_binary("whisper-cli", ("/opt/homebrew/bin/whisper-cli",))
        explicit = normalize_engine_name(cfg.asr_engine) == "whisper-cli"
        ggml_model = resolve_whisper_model(cfg.asr_model if explicit else "")
        return bool(whisper_cli and ggml_model)

    def model_display(self, cfg: EchoBeanConfig) -> str:
        explicit = normalize_engine_name(cfg.asr_engine) == "whisper-cli"
        ggml_model = resolve_whisper_model(cfg.asr_model if explicit else "")
        return ggml_model.name if ggml_model else ""

    def transcribe_wav(self, wav_path: Path, cfg: EchoBeanConfig, *, prompt: str | None = None) -> tuple[str, str]:
        whisper_cli = find_binary("whisper-cli", ("/opt/homebrew/bin/whisper-cli",))
        if not whisper_cli:
            raise RuntimeError("whisper-cli not found at /opt/homebrew/bin/whisper-cli")
        explicit = normalize_engine_name(cfg.asr_engine) == "whisper-cli"
        model_path = resolve_whisper_model(cfg.asr_model if explicit else "")
        if not model_path:
            raise RuntimeError(
                "Whisper ggml model not found (checked ~/.cache/echooooo/models/ and ~/Desktop/whisper/models/)"
            )

        lang = _resolve_asr_language(cfg)
        whisper_lang = "auto" if lang == "zh-en" else lang
        cmd = [
            whisper_cli,
            "-m",
            str(model_path),
            "-f",
            str(wav_path),
            "-l",
            whisper_lang,
            "-nt",
        ]
        eff_prompt = (prompt or "").strip() or (CHINESE_PROMPT if lang == "zh" else "")
        if eff_prompt:
            cmd.extend(["--prompt", eff_prompt])
        proc = subprocess.run(
            cmd,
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


def _get_faster_whisper_model(model_name: str) -> Any:
    with _FASTER_WHISPER_LOCK:
        cached = _FASTER_WHISPER_CACHE.get(model_name)
        if cached is not None:
            return cached
        from faster_whisper import WhisperModel  # type: ignore

        model = WhisperModel(model_name, device="cpu", compute_type="int8")
        _FASTER_WHISPER_CACHE[model_name] = model
        return model


class FasterWhisperLocalProvider(ASRProvider):
    """CPU CTranslate2 faster-whisper fallback provider."""

    provider_id = "faster-whisper"

    def is_available(self, cfg: EchoBeanConfig) -> bool:
        return _has_module("faster_whisper")

    def model_display(self, cfg: EchoBeanConfig) -> str:
        return (cfg.asr_model or "small") if self.is_available(cfg) else ""

    def transcribe_wav(self, wav_path: Path, cfg: EchoBeanConfig, *, prompt: str | None = None) -> tuple[str, str]:
        model_name = cfg.asr_model or "small"
        model = _get_faster_whisper_model(model_name)
        lang = _resolve_asr_language(cfg)
        fw_kwargs: dict[str, Any] = {}
        if lang in ("zh", "en", "ja", "ko"):
            fw_kwargs["language"] = lang
        eff_prompt = (prompt or "").strip() or (CHINESE_PROMPT if lang == "zh" else "")
        if eff_prompt:
            fw_kwargs["initial_prompt"] = eff_prompt
        with _FASTER_WHISPER_LOCK:
            segments, _ = model.transcribe(str(wav_path), **fw_kwargs)
            text = " ".join(seg.text.strip() for seg in segments if seg.text.strip()).strip()
        return text, model_name


class OpenAICompatCloudASRProvider(ASRProvider):
    """Low-cost OpenAI-compatible /audio/transcriptions cloud provider (SiliconFlow / Groq / OpenAI)."""

    provider_id = "cloud"

    def is_available(self, cfg: EchoBeanConfig) -> bool:
        _, base_url, model, api_key = _resolve_cloud_settings(cfg)
        return bool(base_url and model and api_key)

    def model_display(self, cfg: EchoBeanConfig) -> str:
        preset_key, _, model, _ = _resolve_cloud_settings(cfg)
        return f"{preset_key}:{model}" if model else preset_key

    def transcribe_wav(self, wav_path: Path, cfg: EchoBeanConfig, *, prompt: str | None = None) -> tuple[str, str]:
        preset_key, base_url, model, api_key = _resolve_cloud_settings(cfg)
        if not api_key:
            raise RuntimeError("Cloud ASR API Key is empty (configure asr_cloud_api_key or ECHOBEAN_ASR_API_KEY)")
        if not base_url:
            raise RuntimeError("Cloud ASR base_url is empty")
        if not model:
            raise RuntimeError("Cloud ASR model is empty")

        url = f"{base_url}/audio/transcriptions"
        headers = {"Authorization": f"Bearer {api_key}"}
        lang = _resolve_asr_language(cfg)
        data = {
            "model": model,
            "response_format": "json",
        }
        if lang in ("zh", "en", "ja", "ko"):
            data["language"] = lang
        eff_prompt = (prompt or "").strip()
        if eff_prompt and ("whisper" in model.lower() or "gpt-4o" in model.lower() or preset_key in ("openai", "groq")):
            data["prompt"] = eff_prompt
        with wav_path.open("rb") as fh:
            files = {"file": (wav_path.name, fh, "audio/wav")}
            resp = httpx.post(url, data=data, files=files, headers=headers, timeout=60.0)
        resp.raise_for_status()
        payload = resp.json() if resp.headers.get("content-type", "").startswith("application/json") else {}
        text = (payload.get("text") or "").strip() if isinstance(payload, dict) else resp.text.strip()
        return text, f"{preset_key}:{model}"


_PROVIDERS: dict[str, ASRProvider] = {
    "sensevoice": SenseVoiceLocalProvider(),
    "mlx-whisper": MLXWhisperLocalProvider(),
    "whisper-cli": WhisperCppLocalProvider(),
    "faster-whisper": FasterWhisperLocalProvider(),
    "cloud": OpenAICompatCloudASRProvider(),
}

_LOCAL_PRIORITY = ("sensevoice", "mlx-whisper", "whisper-cli", "faster-whisper")


def get_provider(engine_id: str) -> ASRProvider | None:
    return _PROVIDERS.get(normalize_engine_name(engine_id))


def select_asr_engine(
    cfg: EchoBeanConfig | None = None,
    *,
    engine_override: str | None = None,
) -> tuple[str, str]:
    """Select active ASR provider and return (engine_id, model_display)."""
    cfg = cfg or load_config()
    raw_override = (engine_override or "").strip().lower()
    if raw_override in ("siliconflow", "groq", "openai"):
        cfg = replace(cfg, asr_cloud_preset=raw_override)

    requested = normalize_engine_name(engine_override or cfg.asr_engine or "auto")
    effective_mode = (cfg.asr_mode or "local").strip().lower()

    if requested == "cloud" or (not engine_override and effective_mode == "cloud" and requested == "auto"):
        cloud_p = _PROVIDERS["cloud"]
        return ("cloud", cloud_p.model_display(cfg))

    if requested != "auto":
        provider = _PROVIDERS.get(requested)
        if provider is None:
            return (requested, "")
        return (requested, provider.model_display(cfg) if provider.is_available(cfg) else "")

    # Auto local priority: sensevoice -> mlx-whisper -> whisper-cli -> faster-whisper
    for pid in _LOCAL_PRIORITY:
        provider = _PROVIDERS[pid]
        if provider.is_available(cfg):
            return (pid, provider.model_display(cfg))

    # Fallback if cloud key configured and no local engine available
    cloud_p = _PROVIDERS["cloud"]
    if cloud_p.is_available(cfg):
        return ("cloud", cloud_p.model_display(cfg))

    whisper_cli = find_binary("whisper-cli", ("/opt/homebrew/bin/whisper-cli",))
    if whisper_cli:
        return ("whisper-cli", "")
    return ("none", "")


def get_asr_status(cfg: EchoBeanConfig | None = None) -> dict[str, Any]:
    """Return ASR & ffmpeg readiness info for /api/health."""
    cfg = cfg or load_config()
    ffmpeg_bin = find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    engine, model_name = select_asr_engine(cfg)
    provider = _PROVIDERS.get(engine)
    ready = bool(provider and provider.is_available(cfg) and ffmpeg_bin)
    return {
        "asr_mode": cfg.asr_mode,
        "asr_engine": engine,
        "asr_ready": ready,
        "asr_model": model_name,
        "asr_cloud_preset": cfg.asr_cloud_preset,
        "ffmpeg_ready": bool(ffmpeg_bin),
        "apple_silicon": is_apple_silicon(),
        "cloud_presets": list(CLOUD_ASR_PRESETS.values()),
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


def convert_pcm16_to_wav16k(
    pcm_path: Path,
    output_wav: Path,
    *,
    sample_rate: int = 16000,
    channels: int = 1,
) -> None:
    """Wrap raw signed 16-bit little-endian PCM bytes into standard 16kHz mono WAV."""
    ffmpeg_bin = find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",))
    if not ffmpeg_bin:
        raise RuntimeError("ffmpeg not found; install via `brew install ffmpeg`.")
    sr = max(8000, min(48000, int(sample_rate or 16000)))
    ch = max(1, min(2, int(channels or 1)))
    proc = subprocess.run(
        [
            ffmpeg_bin,
            "-y",
            "-f",
            "s16le",
            "-ar",
            str(sr),
            "-ac",
            str(ch),
            "-i",
            str(pcm_path),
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
        raise RuntimeError(f"ffmpeg pcm16 conversion failed: {err}")


_IMA_INDEX_TABLE = (-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8)
_IMA_STEP_TABLE = (
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
    34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
    157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
    724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
    3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767,
)


def _decode_raw_ima_adpcm_to_pcm16(raw_bytes: bytes, *, low_nibble_first: bool = True) -> bytes:
    """Decode raw 4-bit IMA/DVI ADPCM nibbles into signed 16-bit little-endian PCM bytes."""
    if not raw_bytes:
        return b""
    predictor = 0
    step_index = 0
    shifts = (0, 4) if low_nibble_first else (4, 0)
    out = np.empty(len(raw_bytes) * 2, dtype=np.int16)
    idx = 0
    for byte in raw_bytes:
        for shift in shifts:
            nibble = (byte >> shift) & 0x0F
            step = _IMA_STEP_TABLE[step_index]
            diff = step >> 3
            if nibble & 4:
                diff += step
            if nibble & 2:
                diff += step >> 1
            if nibble & 1:
                diff += step >> 2
            predictor = predictor - diff if (nibble & 8) else predictor + diff
            if predictor > 32767:
                predictor = 32767
            elif predictor < -32768:
                predictor = -32768
            step_index += _IMA_INDEX_TABLE[nibble]
            if step_index < 0:
                step_index = 0
            elif step_index > 88:
                step_index = 88
            out[idx] = predictor
            idx += 1
    return out.tobytes()


def convert_adpcm_to_wav16k(
    adpcm_path: Path,
    output_wav: Path,
    *,
    sample_rate: int = 16000,
    channels: int = 1,
) -> None:
    """Convert WAV-wrapped ADPCM or raw headerless IMA ADPCM into standard 16kHz mono WAV."""
    raw = adpcm_path.read_bytes()
    if not raw:
        raise RuntimeError("ADPCM input payload is empty")

    # 1. Containerized ADPCM (e.g. RIFF/WAVE adpcm_ima_wav / adpcm_ms, QuickTime IMA)
    is_container = (
        raw.startswith((b"RIFF", b"FORM", b"OggS", b"fLaC"))
        or (len(raw) >= 8 and raw[4:8] == b"ftyp")
    )
    if is_container:
        convert_to_wav16k(adpcm_path, output_wav)
        return

    # 2. Headerless raw 4-bit IMA-ADPCM: decode directly without wasting an ffmpeg probe subprocess
    pcm_bytes = _decode_raw_ima_adpcm_to_pcm16(raw, low_nibble_first=True)
    sr = max(8000, min(48000, int(sample_rate or 16000)))
    ch = max(1, min(2, int(channels or 1)))
    if sr == 16000 and ch == 1:
        output_wav.parent.mkdir(parents=True, exist_ok=True)
        with wave.open(str(output_wav), "wb") as wf:
            wf.setnchannels(1)
            wf.setsampwidth(2)
            wf.setframerate(16000)
            wf.writeframes(pcm_bytes)
        return

    with temporary_directory(prefix="echobean_adpcm_") as tmpdir:
        pcm_tmp = Path(tmpdir) / "decoded.pcm"
        pcm_tmp.write_bytes(pcm_bytes)
        convert_pcm16_to_wav16k(
            pcm_tmp,
            output_wav,
            sample_rate=sr,
            channels=ch,
        )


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


def transcribe_audio(
    audio_path: str | Path,
    *,
    cfg: EchoBeanConfig | None = None,
    duration_sec: float = 0.0,
    engine_override: str | None = None,
    force_transcribe: bool = False,
    hotwords: list[str] | None = None,
) -> dict[str, Any]:
    """Run 3-layer anti-hallucination + voice enhancement + pluggable ASR provider."""
    cfg = cfg or load_config()
    src = Path(audio_path)
    if not src.is_file():
        raise FileNotFoundError(f"Audio file not found: {src}")

    measured_duration = duration_sec if duration_sec > 0 else probe_duration_sec(src)
    engine, selected_model = select_asr_engine(cfg, engine_override=engine_override)
    provider = _PROVIDERS.get(engine)
    if engine == "none" or provider is None:
        raise RuntimeError(
            "No ASR provider available (checked sensevoice, mlx-whisper, whisper-cli, faster-whisper, cloud)."
        )

    with temporary_directory(prefix="echobean_asr_") as tmpdir:
        raw_wav = Path(tmpdir) / "raw_16k.wav"
        convert_to_wav16k(src, raw_wav)
        energy = inspect_wav_energy(raw_wav)
        if measured_duration <= 0:
            measured_duration = energy["duration_sec"] or probe_duration_sec(raw_wav)

        # Step A: Pre-enhancement silence / energy gate (bypassed for manual/forced retranscribe)
        if not force_transcribe:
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

        eff_hotwords = hotwords
        if eff_hotwords is None and getattr(cfg, "glossary_enabled", True):
            try:
                from backend import storage as _storage

                eff_hotwords = _storage.get_glossary_prompt_terms(limit=40)
            except Exception:
                eff_hotwords = []
        prompt_text = _build_asr_prompt(cfg, eff_hotwords) if eff_hotwords else ""
        if prompt_text:
            raw_text, model_name = provider.transcribe_wav(enhanced_wav, cfg, prompt=prompt_text)
        else:
            raw_text, model_name = provider.transcribe_wav(enhanced_wav, cfg)

    # Step C: Post-ASR hallucination filter
    text = clean_transcript(raw_text, duration_sec=float(measured_duration or 0.0))

    return {
        "text": text,
        "engine": engine,
        "model": model_name,
        "duration_sec": round(float(measured_duration or 0.0), 2),
    }


def test_asr_connection(
    cfg: EchoBeanConfig | None = None,
    *,
    mode_override: str | None = None,
    engine_override: str | None = None,
    preset_override: str | None = None,
    base_url_override: str | None = None,
    model_override: str | None = None,
    api_key_override: str | None = None,
) -> dict[str, Any]:
    """Validate selected local or cloud ASR provider and return diagnostic status + latency."""
    cfg = cfg or load_config()
    eff_mode = (mode_override or cfg.asr_mode or "local").strip().lower()
    preset_key, base_url, cloud_model, api_key = _resolve_cloud_settings(
        cfg,
        preset_override=preset_override,
        base_url_override=base_url_override,
        model_override=model_override,
        api_key_override=api_key_override,
    )
    eff_cfg = replace(
        cfg,
        asr_mode=eff_mode,
        asr_cloud_preset=preset_key,
        asr_cloud_base_url=base_url,
        asr_cloud_model=cloud_model,
        asr_cloud_api_key=api_key,
    )
    engine, model_disp = select_asr_engine(eff_cfg, engine_override=engine_override)
    provider = _PROVIDERS.get(engine)
    t0 = time.monotonic()

    def _latency() -> int:
        return max(0, int((time.monotonic() - t0) * 1000))

    if provider is None or engine == "none":
        return {
            "ok": False,
            "asr_mode": eff_mode,
            "asr_engine": engine,
            "asr_model": "",
            "message": "",
            "latency_ms": _latency(),
            "error": "未检测到可用的本地或云端 ASR 引擎",
        }

    if engine == "cloud":
        if not api_key:
            return {
                "ok": False,
                "asr_mode": "cloud",
                "asr_engine": "cloud",
                "asr_model": model_disp,
                "message": "",
                "latency_ms": _latency(),
                "error": "未配置云端 ASR API Key",
            }
        try:
            with temporary_directory(prefix="echobean_asr_test_") as tmpdir:
                test_wav = Path(tmpdir) / "probe.wav"
                sr = 16000
                t_arr = np.linspace(0, 0.5, int(sr * 0.5), endpoint=False)
                pcm = (0.15 * np.sin(2 * np.pi * 440.0 * t_arr) * 32767.0).astype(np.int16)
                with wave.open(str(test_wav), "wb") as wf:
                    wf.setnchannels(1)
                    wf.setsampwidth(2)
                    wf.setframerate(sr)
                    wf.writeframes(pcm.tobytes())
                raw_text, used_model = provider.transcribe_wav(test_wav, eff_cfg)
            return {
                "ok": True,
                "asr_mode": "cloud",
                "asr_engine": "cloud",
                "asr_model": used_model,
                "message": f"云端端点连通正常（返回: {raw_text or '<empty>'}）",
                "latency_ms": _latency(),
                "error": "",
            }
        except Exception as exc:
            return {
                "ok": False,
                "asr_mode": "cloud",
                "asr_engine": "cloud",
                "asr_model": model_disp,
                "message": "",
                "latency_ms": _latency(),
                "error": str(exc).strip()[:300],
            }

    ready = provider.is_available(eff_cfg) and bool(find_binary("ffmpeg", ("/opt/homebrew/bin/ffmpeg",)))
    return {
        "ok": ready,
        "asr_mode": "local",
        "asr_engine": engine,
        "asr_model": model_disp,
        "message": f"本地零成本引擎就绪：{engine} ({model_disp})" if ready else "",
        "latency_ms": _latency(),
        "error": "" if ready else f"引擎 {engine} 模型或 ffmpeg 未就绪",
    }
