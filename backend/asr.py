"""Backwards-compatible facade over backend.transcriber ASR provider abstraction."""

from __future__ import annotations

from backend.transcriber import (  # noqa: F401
    CHINESE_PROMPT,
    CLOUD_ASR_PRESETS,
    DEFAULT_MLX_WHISPER_REPO,
    ASRProvider,
    FasterWhisperLocalProvider,
    MLXWhisperLocalProvider,
    OpenAICompatCloudASRProvider,
    SenseVoiceLocalProvider,
    WhisperCppLocalProvider,
    clean_transcript,
    convert_adpcm_to_wav16k,
    convert_pcm16_to_wav16k,
    convert_to_wav16k,
    enhance_wav16k,
    find_binary,
    get_asr_status,
    get_provider,
    inspect_wav_energy,
    is_apple_silicon,
    normalize_engine_name,
    probe_duration_sec,
    resolve_mlx_whisper_model,
    resolve_sensevoice_model,
    resolve_whisper_model,
    select_asr_engine,
    test_asr_connection,
    transcribe_audio,
)
