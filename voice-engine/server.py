#!/usr/bin/env python3
"""Lean local macOS one-way TTS & simplex PTT/dictation STT sidecar for AGY-Pet.

HTTP contract:
  - GET  /health             -> backend status, RSS/Metal memory (MB), STT status, realtimeProvider
  - GET  /auth/check         -> Bearer token verification probe
  - GET  /voices             -> voice catalog, voiceAliases, emotions, cues
  - POST /synthesize         -> complete mono 16-bit PCM WAV (cancellable)
  - POST /synthesize/stream  -> chunked streaming WAV or raw PCM16 for low-TTFB playback
  - POST /tts/unload         -> explicit TTS weight unload (409 busy if in-flight)
  - GET  /stt/health         -> STT status + RSS/Metal memory (MB)
  - POST /stt/warmup         -> pre-load local ASR model
  - POST /stt/keepalive      -> reset STT idle unload timer
  - POST /stt/unload         -> explicit STT weight unload (409 busy if in-flight)
  - POST /stt/transcribe     -> simplex PTT/dictation transcription (WAV/PCM16/JSON)
  - POST /cancel             -> cancel in-flight TTS and/or STT work
  - POST /shutdown           -> graceful memory release & process exit

Pluggable TTS backends (macOS, auto-selected in priority order):
  1. mlx     (Qwen3-TTS Base ICL / VoiceDesign on Apple Silicon MLX, streaming)
  2. kokoro  (sherpa-onnx Kokoro v1.1 multilingual ZH/EN neural TTS, CPU fallback)
  3. say     (zero-download macOS native Chinese voice fallback)
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import concurrent.futures
import gc
import hmac
import importlib.util
import json
import logging
import os
import resource
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from abc import ABC, abstractmethod
from collections import OrderedDict
from collections.abc import Callable, Iterator
from pathlib import Path
from typing import Any, Protocol, runtime_checkable

# Disable HF Hub tqdm progress bars before any optional MLX/HF import so tqdm
# never spawns a permanent multiprocessing.resource_tracker child process.
os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")

import numpy as np
import soundfile as sf
import uvicorn
from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.responses import JSONResponse, Response, StreamingResponse
from pydantic import BaseModel, Field

from audio_dsp import (
    MLX_REPETITION_PENALTY, MLX_TEMPERATURE, MLX_TOP_K, MLX_TOP_P, OUTPUT_SAMPLE_RATE,
    _StreamingTimeStretcher, _build_streaming_wav_header, _encode_wav_bytes,
    _float_to_pcm16_bytes, _polish_waveform, _resample_mono_float, _soft_limit_chunk,
    _time_stretch_wsola, apply_voice_character_dsp, build_voice_design_instruct,
    resolve_mlx_sampling, sanitize_tts_text,
)
from stt import (
    DEFAULT_STT_IDLE_UNLOAD_SEC, LocalSTTEngine, STTCancelledError,
    _clear_mlx_cache, _configure_tqdm_lock, _get_metal_memory_mb, _synchronize_mlx,
)

DEFAULT_TTS_IDLE_UNLOAD_SEC = 180
LOW_MEM_THRESHOLD_MB = 16384.0
LOW_MEM_TTS_IDLE_UNLOAD_SEC = 90
DEFAULT_MLX_TTS_CACHE_LIMIT_MB = 512
LOW_MEM_MLX_TTS_CACHE_LIMIT_MB = 256
MLX_STREAMING_INTERVAL_SEC = 0.5
MLX_MAX_TOKENS = 2048

BASE_DIR = Path(__file__).resolve().parent
DEFAULT_VOICES_FILE = BASE_DIR / "voices.json"
DEFAULT_VOICE_ALIASES: dict[str, str] = {"healing_loli": "mochi_moe"}

# Process-wide lock serializing MLX Metal GPU execution across TTS and STT.
METAL_LOCK = threading.Lock()

logging.basicConfig(level=logging.INFO, format="%(asctime)s [voice-engine] %(levelname)s %(message)s")
logger = logging.getLogger("agy-pet.voice-engine")


# ---------------------------------------------------------------------------
# Future Native Realtime Voice Provider Hook
# ---------------------------------------------------------------------------


@runtime_checkable
class RealtimeVoiceProvider(Protocol):
    """Reserved integration boundary for future native realtime voice models
    (e.g., Gemini Live, OpenAI Realtime, Qwen-Omni).

    This sidecar intentionally handles one-way TTS and simplex PTT/dictation
    STT only (zero hand-rolled full-duplex acoustic gating or barge-in DSP).
    Future realtime speech-to-speech providers plug in behind this protocol
    and expose their active identifier via `GET /health` (`realtimeProvider`).
    """

    provider_id: str

    def is_available(self) -> bool: ...
    async def open_session(self, config: dict[str, Any]) -> dict[str, Any]: ...
    async def close_session(self, session_id: str) -> None: ...


# ---------------------------------------------------------------------------
# Path, Memory & MLX Policy Helpers (zero eager heavy imports)
# ---------------------------------------------------------------------------


def _resolve_models_dir() -> Path:
    env_dir = os.environ.get("AGY_PET_MODELS_DIR", "").strip()
    return Path(env_dir).expanduser() if env_dir else BASE_DIR / "models"


def _resolve_voice_data_dir() -> Path | None:
    env_dir = os.environ.get("AGY_PET_VOICE_DATA_DIR", "").strip()
    return Path(env_dir).expanduser() if env_dir else None


def _resolve_cues_dir() -> Path:
    data_dir = _resolve_voice_data_dir()
    if data_dir is not None and (data_dir / "cues").is_dir():
        return data_dir / "cues"
    return BASE_DIR / "cues"


def _custom_voices_dir() -> Path:
    return (Path.home() / ".config" / "agy-pet" / "custom_voices").resolve()


DEFAULT_MODELS_DIR = _resolve_models_dir()
DEFAULT_CUES_DIR = _resolve_cues_dir()

_LIBC: Any = None
_LIBC_LOADED: bool = False
_TOTAL_UNIFIED_MB: float | None = None


def _get_libc() -> Any:
    global _LIBC, _LIBC_LOADED
    if not _LIBC_LOADED:
        _LIBC_LOADED = True
        if sys.platform == "darwin":
            try:
                import ctypes

                _LIBC = ctypes.CDLL("/usr/lib/libc.dylib")
            except Exception:
                _LIBC = None
    return _LIBC


def _has_python_module(name: str) -> bool:
    if name in sys.modules:
        return sys.modules[name] is not None
    try:
        return importlib.util.find_spec(name) is not None
    except (ImportError, ValueError, AttributeError):
        return False


def get_peak_rss_mb() -> float:
    usage = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    return round(usage / (1024 * 1024), 1) if sys.platform == "darwin" else round(usage / 1024, 1)


def get_rss_mb() -> float:
    if sys.platform == "darwin":
        try:
            import ctypes

            libc = _get_libc()
            if libc is not None:
                class _MachTaskBasicInfo(ctypes.Structure):
                    _fields_ = [
                        ("virtual_size", ctypes.c_uint64), ("resident_size", ctypes.c_uint64),
                        ("resident_size_max", ctypes.c_uint64), ("user_time", ctypes.c_uint32 * 2),
                        ("system_time", ctypes.c_uint32 * 2), ("policy", ctypes.c_int32), ("suspend_count", ctypes.c_int32),
                    ]

                info = _MachTaskBasicInfo()
                count = ctypes.c_uint32(ctypes.sizeof(info) // ctypes.sizeof(ctypes.c_uint32))
                if libc.task_info(libc.mach_task_self(), 20, ctypes.byref(info), ctypes.byref(count)) == 0:
                    return round(float(info.resident_size) / (1024 * 1024), 1)
        except Exception:
            pass
    return get_peak_rss_mb()


def get_total_unified_mb() -> float:
    global _TOTAL_UNIFIED_MB
    if _TOTAL_UNIFIED_MB is not None:
        return _TOTAL_UNIFIED_MB
    total = 0.0
    try:
        page_size, phys_pages = os.sysconf("SC_PAGE_SIZE"), os.sysconf("SC_PHYS_PAGES")
        if page_size > 0 and phys_pages > 0:
            total = round(float(page_size * phys_pages) / (1024 * 1024), 1)
    except (AttributeError, OSError, ValueError):
        pass
    if total <= 0.0 and sys.platform == "darwin":
        try:
            import ctypes

            libc = _get_libc()
            if libc is not None:
                memsize = ctypes.c_uint64(0)
                size = ctypes.c_size_t(ctypes.sizeof(memsize))
                if libc.sysctlbyname(b"hw.memsize", ctypes.byref(memsize), ctypes.byref(size), None, 0) == 0 and memsize.value > 0:
                    total = round(float(memsize.value) / (1024 * 1024), 1)
        except Exception:
            pass
    _TOTAL_UNIFIED_MB = total
    return total


def is_low_mem_mode() -> bool:
    raw = os.environ.get("AGY_PET_LOW_MEM", "auto").strip().lower()
    if raw in ("1", "true", "yes", "on"):
        return True
    if raw in ("0", "false", "no", "off"):
        return False
    return sys.platform == "darwin" and 0.0 < get_total_unified_mb() <= LOW_MEM_THRESHOLD_MB


def _resolve_low_mem_tts_idle_unload_sec() -> int:
    raw = os.environ.get("AGY_PET_LOW_MEM_TTS_IDLE_UNLOAD_SEC", "").strip()
    if raw:
        try:
            return max(15, int(raw))
        except ValueError:
            pass
    return LOW_MEM_TTS_IDLE_UNLOAD_SEC


def resolve_tts_idle_unload_sec(requested_sec: int | None = None, *, low_mem: bool | None = None) -> int:
    base = DEFAULT_TTS_IDLE_UNLOAD_SEC if requested_sec is None else max(15, int(requested_sec))
    use_low_mem = is_low_mem_mode() if low_mem is None else bool(low_mem)
    return min(base, _resolve_low_mem_tts_idle_unload_sec()) if use_low_mem else base


def resolve_mlx_tts_cache_limit_mb(*, low_mem: bool | None = None) -> int:
    for env_key in ("AGY_PET_MLX_TTS_CACHE_LIMIT_MB", "AGY_PET_MLX_CACHE_LIMIT_MB"):
        raw = os.environ.get(env_key, "").strip()
        if raw:
            try:
                return max(0, int(raw))
            except ValueError:
                pass
    use_low_mem = is_low_mem_mode() if low_mem is None else bool(low_mem)
    return LOW_MEM_MLX_TTS_CACHE_LIMIT_MB if use_low_mem else DEFAULT_MLX_TTS_CACHE_LIMIT_MB


def _configure_mlx_limits(limit_mb: int | None = None) -> int:
    effective_limit_mb = resolve_mlx_tts_cache_limit_mb() if limit_mb is None else max(0, int(limit_mb))
    mx = sys.modules.get("mlx.core")
    if mx is not None:
        try:
            limit_bytes = effective_limit_mb * 1024 * 1024
            if hasattr(mx, "set_cache_limit"):
                mx.set_cache_limit(limit_bytes)
            elif hasattr(mx, "metal") and hasattr(mx.metal, "set_cache_limit"):
                mx.metal.set_cache_limit(limit_bytes)
        except Exception:
            pass
    return effective_limit_mb


def _maybe_clear_mlx_cache(limit_mb: int | None = None) -> bool:
    effective_limit_mb = resolve_mlx_tts_cache_limit_mb() if limit_mb is None else max(0, int(limit_mb))
    _, _, cache_mb = _get_metal_memory_mb(mlx_active=True)
    if cache_mb > float(effective_limit_mb):
        _clear_mlx_cache()
        return True
    return False


# ---------------------------------------------------------------------------
# Pluggable TTS Backends (macOS: MLX Qwen3-TTS, Kokoro, macOS `say`)
# ---------------------------------------------------------------------------


class SynthesisCancelledError(Exception):
    """Raised when an in-flight or queued TTS request is cancelled."""


CancelCheck = Callable[[], bool]


class BaseTTSBackend(ABC):
    name: str = "base"

    def __init__(self, models_dir: Path, num_threads: int = 4) -> None:
        self.models_dir = models_dir
        self.num_threads = num_threads
        self.loaded = False

    @abstractmethod
    def is_available(self) -> bool: ...

    @abstractmethod
    def load(self) -> None: ...

    def unload(self) -> None:
        self.loaded = False

    @abstractmethod
    def synthesize(
        self,
        text: str,
        voice_cfg: dict[str, Any],
        emotion_cfg: dict[str, Any],
        speed: float,
        is_cancelled: CancelCheck | None = None,
    ) -> tuple[np.ndarray, int]: ...

    def synthesize_stream(
        self,
        text: str,
        voice_cfg: dict[str, Any],
        emotion_cfg: dict[str, Any],
        speed: float,
        is_cancelled: CancelCheck | None = None,
    ) -> Iterator[tuple[np.ndarray, int]]:
        samples, sr = self.synthesize(text, voice_cfg, emotion_cfg, speed, is_cancelled=is_cancelled)
        chunk_len = max(1, int(sr * 0.5))
        for start in range(0, samples.size, chunk_len):
            if is_cancelled and is_cancelled():
                raise SynthesisCancelledError("cancelled during stream emission")
            yield samples[start : start + chunk_len], sr


class KokoroSherpaBackend(BaseTTSBackend):
    """Local CPU fallback via sherpa-onnx Kokoro v1.1."""

    name = "kokoro"

    def __init__(self, models_dir: Path, num_threads: int = 4) -> None:
        super().__init__(models_dir, num_threads=num_threads)
        self._tts: Any = None
        self._model_dir: Path | None = None
        self._lock = threading.Lock()

    def _find_model_dir(self) -> Path | None:
        candidates = [self.models_dir / "kokoro-multi-lang-v1_1", self.models_dir / "kokoro-int8-multi-lang-v1_1"]
        if self.models_dir.exists():
            candidates.extend(c for c in sorted(self.models_dir.iterdir()) if c.is_dir() and "kokoro" in c.name.lower() and c not in candidates)
        for cand in candidates:
            if cand.is_dir() and ((cand / "model.onnx").is_file() or (cand / "model.int8.onnx").is_file()) and (cand / "voices.bin").is_file() and (cand / "tokens.txt").is_file():
                return cand
        return None

    def is_available(self) -> bool:
        return _has_python_module("sherpa_onnx") and self._find_model_dir() is not None

    def load(self) -> None:
        import sherpa_onnx

        model_dir = self._find_model_dir()
        if model_dir is None:
            raise RuntimeError(f"Kokoro v1.1 model not found under {self.models_dir}")
        model_file = model_dir / "model.onnx" if (model_dir / "model.onnx").is_file() else model_dir / "model.int8.onnx"
        lexicons = [str(p) for p in (model_dir / "lexicon-us-en.txt", model_dir / "lexicon-zh.txt") if p.is_file()]
        fst_files = [str(model_dir / f) for f in ("phone-zh.fst", "date-zh.fst", "number-zh.fst") if (model_dir / f).is_file()]
        try:
            major_ver = int(str(getattr(sherpa_onnx, "__version__", "0")).split(".")[0])
        except ValueError:
            major_ver = 0

        kokoro_kwargs: dict[str, Any] = {
            "model": str(model_file), "voices": str(model_dir / "voices.bin"),
            "tokens": str(model_dir / "tokens.txt"), "lexicon": ",".join(lexicons), "length_scale": 1.0,
        }
        if major_ver < 2:
            if (model_dir / "espeak-ng-data").is_dir():
                kokoro_kwargs["data_dir"] = str(model_dir / "espeak-ng-data")
            if (model_dir / "dict").is_dir():
                kokoro_kwargs["dict_dir"] = str(model_dir / "dict")
        try:
            kokoro_cfg = sherpa_onnx.OfflineTtsKokoroModelConfig(**kokoro_kwargs)
        except TypeError:
            kokoro_kwargs.pop("dict_dir", None)
            kokoro_cfg = sherpa_onnx.OfflineTtsKokoroModelConfig(**kokoro_kwargs)

        tts_cfg = sherpa_onnx.OfflineTtsConfig(
            model=sherpa_onnx.OfflineTtsModelConfig(kokoro=kokoro_cfg, num_threads=self.num_threads, debug=False, provider="cpu"),
            rule_fsts=",".join(fst_files),
            max_num_sentences=1,
        )
        if not tts_cfg.validate():
            raise RuntimeError(f"Invalid sherpa-onnx Kokoro config for {model_dir}")
        t0 = time.perf_counter()
        self._tts = sherpa_onnx.OfflineTts(tts_cfg)
        self._model_dir = model_dir
        self.loaded = True
        logger.info("Loaded Kokoro TTS (%s) @ %dHz in %.0fms", model_dir.name, self._tts.sample_rate, (time.perf_counter() - t0) * 1000)

    def unload(self) -> None:
        with self._lock:
            self._tts = None
            self.loaded = False
        gc.collect()

    def synthesize(
        self,
        text: str,
        voice_cfg: dict[str, Any],
        emotion_cfg: dict[str, Any],
        speed: float,
        is_cancelled: CancelCheck | None = None,
    ) -> tuple[np.ndarray, int]:
        if not self.loaded or self._tts is None:
            raise RuntimeError("Kokoro backend not loaded")
        if is_cancelled and is_cancelled():
            raise SynthesisCancelledError("cancelled before kokoro synthesis")
        k_cfg = voice_cfg.get("kokoro", {})
        req_sid = int(k_cfg.get("sid", 3))
        eff_speed = max(0.84, min(1.35, float(k_cfg.get("baseSpeed", 1.0)) * float(emotion_cfg.get("speedScale", 1.0)) * speed))
        with self._lock:
            if is_cancelled and is_cancelled():
                raise SynthesisCancelledError("cancelled waiting for kokoro lock")
            if not self.loaded or self._tts is None:
                raise RuntimeError("Kokoro backend not loaded")
            sid = req_sid if 0 <= req_sid < self._tts.num_speakers else 3
            audio = self._tts.generate(text, sid=sid, speed=eff_speed)
        samples = apply_voice_character_dsp(np.asarray(audio.samples, dtype=np.float32), int(audio.sample_rate), voice_cfg)
        return _polish_waveform(samples, int(audio.sample_rate), gain_db=float(emotion_cfg.get("gainDb", 0.0))), int(audio.sample_rate)


class MlxQwenVoiceDesignBackend(BaseTTSBackend):
    """Primary Apple Silicon MLX backend for Qwen3-TTS (Base ICL voice-clone lock or VoiceDesign)."""

    name = "mlx"
    MAX_REF_AUDIO_CACHE_SIZE = 4

    def __init__(self, models_dir: Path, num_threads: int = 4, metal_lock: threading.Lock | None = None) -> None:
        super().__init__(models_dir, num_threads=num_threads)
        self._model: Any = None
        self._model_id: str | None = None
        self._lock = metal_lock or METAL_LOCK
        self._ref_audio_cache: OrderedDict[tuple[str, int], Any] = OrderedDict()
        self._ref_audio_cache_max: int = self.MAX_REF_AUDIO_CACHE_SIZE
        self._fallback_switched_to_vd: bool = False

    def _has_complete_model_dir(self, local_dir: Path) -> bool:
        return local_dir.is_dir() and (local_dir / "config.json").is_file() and (
            (local_dir / "model.safetensors").is_file() or any(local_dir.glob("model-*.safetensors"))
        )

    def _has_voice_refs(self) -> bool:
        candidates = [BASE_DIR / "refs"]
        data_dir = _resolve_voice_data_dir()
        if data_dir is not None:
            candidates.insert(0, data_dir / "refs")
        return any(d.is_dir() and any(d.glob("*.wav")) for d in candidates)

    def _resolve_base_model_path(self) -> str | None:
        base_dir = self.models_dir / "qwen3-tts-base"
        return str(base_dir) if self._has_complete_model_dir(base_dir) else None

    def _resolve_voice_design_model_path(self) -> str | None:
        for subdir in ("qwen3-tts-voicedesign", "qwen3-tts", "mlx-cosyvoice"):
            local_dir = self.models_dir / subdir
            if self._has_complete_model_dir(local_dir):
                return str(local_dir)
        return None

    def _resolve_model_path(self) -> str | None:
        env_model = os.environ.get("AGY_PET_MLX_MODEL", "").strip()
        if env_model:
            return env_model
        base_path = self._resolve_base_model_path()
        if base_path and self._has_voice_refs():
            return base_path
        return self._resolve_voice_design_model_path()

    def _swap_model_locked(self, model_ref: str, *, switched_to_vd: bool) -> None:
        _configure_tqdm_lock()
        from mlx_audio.tts.utils import load_model

        before_active, _, before_cache = _get_metal_memory_mb(mlx_active=self.loaded)
        self._model = None
        self._ref_audio_cache.clear()
        gc.collect()
        _synchronize_mlx()
        _clear_mlx_cache()
        after_active, _, after_cache = _get_metal_memory_mb(mlx_active=True)
        logger.info("Swapping MLX TTS model to %s (metal=%.1f->%.1f, cache=%.1f->%.1f)", model_ref, before_active, after_active, before_cache, after_cache)
        _configure_mlx_limits()
        self._model = load_model(model_ref)
        self._model_id = model_ref
        self._fallback_switched_to_vd = switched_to_vd
        self.loaded = True

    def is_available(self) -> bool:
        return self._resolve_model_path() is not None and _has_python_module("mlx_audio")

    def load(self) -> None:
        model_ref = self._resolve_model_path()
        if not model_ref:
            raise RuntimeError("MLX TTS model not configured under models/")
        _configure_tqdm_lock()
        from mlx_audio.tts.utils import load_model

        t0 = time.perf_counter()
        with self._lock:
            cache_limit_mb = _configure_mlx_limits()
            self._model = load_model(model_ref)
            self._model_id = model_ref
            self.loaded = True
            active_mb, peak_mb, cache_mb = _get_metal_memory_mb(mlx_active=True)
        logger.info("Loaded MLX-Audio backend from %s in %.0fms (metal=%.1f/%.1f/%.1fMB, cacheLimit=%dMB)", model_ref, (time.perf_counter() - t0) * 1000.0, active_mb, cache_mb, peak_mb, cache_limit_mb)

    def unload(self) -> None:
        with self._lock:
            had_state = self._model is not None or bool(self._ref_audio_cache) or self.loaded
            before_active, _, before_cache = _get_metal_memory_mb(mlx_active=had_state)
            self._model = None
            self._model_id = None
            self._ref_audio_cache.clear()
            self._fallback_switched_to_vd = False
            self.loaded = False
        gc.collect()
        with self._lock:
            _synchronize_mlx()
            _clear_mlx_cache()
            after_active, _, after_cache = _get_metal_memory_mb(mlx_active=had_state)
        if had_state:
            logger.info("Unloaded MLX TTS backend (metalActiveMb=%.1f->%.1f, metalCacheMb=%.1f->%.1f)", before_active, after_active, before_cache, after_cache)

    def _is_voice_design_model(self) -> bool:
        model_type = str(getattr(getattr(self._model, "config", None), "tts_model_type", "")).lower()
        return hasattr(self._model, "generate_voice_design") and (model_type == "voice_design" or "voicedesign" in (self._model_id or "").lower())

    def _is_base_clone_model(self) -> bool:
        model_type = str(getattr(getattr(self._model, "config", None), "tts_model_type", "")).lower()
        return model_type == "base" or "base" in (self._model_id or "").lower()

    def _load_ref_audio_mx(self, ref_path: Path) -> Any:
        resolved_str = str(ref_path.resolve())
        try:
            mtime_ns = int(ref_path.stat().st_mtime_ns)
        except OSError:
            mtime_ns = 0
        key = (resolved_str, mtime_ns)
        cached = self._ref_audio_cache.get(key)
        if cached is not None:
            self._ref_audio_cache.move_to_end(key)
            return cached
        from mlx_audio.utils import load_audio

        arr = load_audio(str(ref_path), sample_rate=OUTPUT_SAMPLE_RATE)
        if self._ref_audio_cache_max > 0:
            for sk in [k for k in list(self._ref_audio_cache.keys()) if isinstance(k, tuple) and k and k[0] == resolved_str]:
                self._ref_audio_cache.pop(sk, None)
            while len(self._ref_audio_cache) >= self._ref_audio_cache_max:
                self._ref_audio_cache.popitem(last=False)
            self._ref_audio_cache[key] = arr
        return arr

    def _resolve_ref_path(self, ref_rel: str) -> Path | None:
        if not ref_rel:
            return None
        data_dir = _resolve_voice_data_dir()
        if os.path.isabs(ref_rel):
            candidate = Path(ref_rel)
        elif (BASE_DIR / ref_rel).is_file():
            candidate = BASE_DIR / ref_rel
        elif data_dir is not None and (data_dir / ref_rel).is_file():
            candidate = data_dir / ref_rel
        else:
            candidate = BASE_DIR / ref_rel
        try:
            resolved = candidate.resolve()
            allowed_roots = [(BASE_DIR / "refs").resolve(), _custom_voices_dir()]
            if data_dir is not None:
                allowed_roots.append((data_dir / "refs").resolve())
            if any(resolved == root or root in resolved.parents for root in allowed_roots):
                return resolved
        except Exception:
            pass
        return None

    def synthesize_stream(
        self,
        text: str,
        voice_cfg: dict[str, Any],
        emotion_cfg: dict[str, Any],
        speed: float,
        is_cancelled: CancelCheck | None = None,
    ) -> Iterator[tuple[np.ndarray, int]]:
        if not self.loaded or self._model is None:
            raise RuntimeError("MLX backend not loaded")
        if is_cancelled and is_cancelled():
            raise SynthesisCancelledError("cancelled before lock")

        import mlx.core as mx

        instruct = build_voice_design_instruct(voice_cfg, emotion_cfg, speed=speed)
        voice_seed = int(voice_cfg.get("seed", 1024))
        sampling = resolve_mlx_sampling(voice_cfg, text)
        max_tokens = min(MLX_MAX_TOKENS, max(360, len(text) * 32))
        mlx_cfg = voice_cfg.get("mlxCosyvoice", {})
        ref_rel = str(voice_cfg.get("refAudio") or mlx_cfg.get("refAudio") or "").strip()
        ref_text = str(voice_cfg.get("refText") or mlx_cfg.get("refText") or "").strip()
        ref_path = self._resolve_ref_path(ref_rel)

        with self._lock:
            if is_cancelled and is_cancelled():
                raise SynthesisCancelledError("cancelled while waiting for lock")
            if not self.loaded or self._model is None:
                raise RuntimeError("MLX backend not loaded")

            is_voice_design = self._is_voice_design_model()
            is_base_clone = (not is_voice_design) and self._is_base_clone_model()
            has_ref_file = bool(ref_path and ref_path.is_file())

            if self._fallback_switched_to_vd and has_ref_file:
                base_path = self._resolve_base_model_path()
                if base_path:
                    try:
                        self._swap_model_locked(base_path, switched_to_vd=False)
                        is_voice_design = self._is_voice_design_model()
                        is_base_clone = (not is_voice_design) and self._is_base_clone_model()
                    except Exception as exc:
                        logger.warning("Failed to restore Base model: %s", exc)

            if is_base_clone and not has_ref_file:
                vd_path = self._resolve_voice_design_model_path()
                if vd_path:
                    self._swap_model_locked(vd_path, switched_to_vd=True)
                    is_voice_design = self._is_voice_design_model()
                    is_base_clone = (not is_voice_design) and self._is_base_clone_model()

            tts_cache_limit_mb = _configure_mlx_limits()
            mx.random.seed(voice_seed)
            synth_mode = "voice_design" if is_voice_design else ("base_icl" if (is_base_clone and has_ref_file) else "base_no_ref")
            logger.info("MLX TTS start: voice=%s mode=%s lang=%s max_tokens=%d text=%r", voice_cfg.get("id", "unknown"), synth_mode, sampling["language"], int(max_tokens), text[:120])

            gen: Any = None
            orig_clear_cache = getattr(mx, "clear_cache", None)
            patched_clear_cache = False
            if callable(orig_clear_cache):
                try:
                    mx.clear_cache = lambda: None  # type: ignore[assignment]
                    patched_clear_cache = True
                except (AttributeError, TypeError):
                    pass
            try:
                base_kwargs: dict[str, Any] = {
                    "text": text, "temperature": sampling["temperature"], "top_p": sampling["top_p"],
                    "top_k": sampling["top_k"], "repetition_penalty": sampling["repetition_penalty"],
                    "max_tokens": max_tokens, "stream": True, "streaming_interval": MLX_STREAMING_INTERVAL_SEC,
                }
                if is_voice_design:
                    gen = self._model.generate_voice_design(instruct=instruct, language=sampling["language"], **base_kwargs)
                elif is_base_clone and has_ref_file and ref_path is not None:
                    kwargs = {**base_kwargs, "lang_code": sampling["language"], "ref_audio": self._load_ref_audio_mx(ref_path), "temperature": min(sampling["temperature"], 0.60), "repetition_penalty": max(sampling["repetition_penalty"], 1.15)}
                    if ref_text:
                        kwargs["ref_text"] = ref_text
                    gen = self._model.generate(**kwargs)
                elif is_base_clone:
                    gen = self._model.generate(lang_code=sampling["language"], **base_kwargs)
                else:
                    kwargs = {**base_kwargs, "lang_code": sampling["language"]}
                    if has_ref_file and ref_path is not None:
                        kwargs["ref_audio"] = str(ref_path)
                        if ref_text:
                            kwargs["ref_text"] = ref_text
                    elif instruct:
                        kwargs["instruct"] = instruct
                    gen = self._model.generate(**kwargs)

                dsp_state: dict[str, Any] = {}
                eff_speed = max(0.6, min(1.8, float(speed) * float(voice_cfg.get("speed") or 1.0) * float(emotion_cfg.get("speedScale", 1.0))))
                stretcher = _StreamingTimeStretcher(eff_speed, sample_rate=OUTPUT_SAMPLE_RATE) if ((not is_voice_design) and abs(eff_speed - 1.0) > 0.02) else None
                last_sr = OUTPUT_SAMPLE_RATE

                for result in gen:
                    if is_cancelled and is_cancelled():
                        raise SynthesisCancelledError("cancelled mid-generation")
                    audio_chunk = np.asarray(result.audio, dtype=np.float32)
                    sr = int(getattr(result, "sample_rate", OUTPUT_SAMPLE_RATE))
                    del result
                    if audio_chunk.ndim > 1:
                        audio_chunk = audio_chunk.mean(axis=-1)
                    if audio_chunk.size == 0:
                        continue
                    last_sr = sr
                    audio_chunk = apply_voice_character_dsp(audio_chunk, sr, voice_cfg, dsp_state=dsp_state)
                    if stretcher is not None:
                        audio_chunk = stretcher.process(audio_chunk, sample_rate=sr)
                        if audio_chunk.size == 0:
                            continue
                    if is_cancelled and is_cancelled():
                        raise SynthesisCancelledError("cancelled before chunk yield")
                    yield audio_chunk, sr
                    del audio_chunk

                if stretcher is not None:
                    tail = stretcher.flush()
                    if tail.size > 0:
                        if is_cancelled and is_cancelled():
                            raise SynthesisCancelledError("cancelled before stretch flush")
                        yield tail, last_sr
            finally:
                if gen is not None and hasattr(gen, "close"):
                    try:
                        gen.close()
                    except Exception:
                        pass
                if patched_clear_cache:
                    try:
                        mx.clear_cache = orig_clear_cache  # type: ignore[assignment]
                    except (AttributeError, TypeError):
                        pass
                _maybe_clear_mlx_cache(limit_mb=tts_cache_limit_mb)

    def synthesize(
        self,
        text: str,
        voice_cfg: dict[str, Any],
        emotion_cfg: dict[str, Any],
        speed: float,
        is_cancelled: CancelCheck | None = None,
    ) -> tuple[np.ndarray, int]:
        chunks, sr = [], OUTPUT_SAMPLE_RATE
        for chunk, chunk_sr in self.synthesize_stream(text, voice_cfg, emotion_cfg, speed, is_cancelled=is_cancelled):
            chunks.append(chunk)
            sr = chunk_sr
        if is_cancelled and is_cancelled():
            raise SynthesisCancelledError("cancelled before polish")
        samples = np.concatenate(chunks) if chunks else np.zeros(int(sr * 0.1), dtype=np.float32)
        return _polish_waveform(samples, sr, gain_db=float(emotion_cfg.get("gainDb", 0.0))), sr


class MacOSSayBackend(BaseTTSBackend):
    """Zero-download fallback using macOS native `say`."""

    name = "say"

    def __init__(self, models_dir: Path, num_threads: int = 4) -> None:
        super().__init__(models_dir, num_threads=num_threads)
        self._available_voices: set[str] = set()

    def is_available(self) -> bool:
        return sys.platform == "darwin" and shutil.which("say") is not None

    def load(self) -> None:
        if not self.is_available():
            raise RuntimeError("macOS `say` command is not available on this platform")
        try:
            proc = subprocess.run(["say", "-v", "?"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=False, timeout=5)
        except subprocess.TimeoutExpired as exc:
            raise RuntimeError("macOS say voice listing timed out after 5s") from exc
        self._available_voices = {line.split()[0] for line in proc.stdout.splitlines() if line.split()}
        self.loaded = True
        logger.info("Initialized macOS `say` backend (zh voices: %s)", sorted(v for v in ("Tingting", "Meijia", "Sinji") if v in self._available_voices))

    def _pick_say_voice(self, say_cfg: dict[str, Any]) -> str:
        for cand in (say_cfg.get("voice"), say_cfg.get("fallbackVoice"), "Tingting", "Meijia"):
            if cand and cand in self._available_voices:
                return str(cand)
        return "Tingting"

    def synthesize(
        self,
        text: str,
        voice_cfg: dict[str, Any],
        emotion_cfg: dict[str, Any],
        speed: float,
        is_cancelled: CancelCheck | None = None,
    ) -> tuple[np.ndarray, int]:
        if not self.loaded:
            raise RuntimeError("say backend not loaded")
        if is_cancelled and is_cancelled():
            raise SynthesisCancelledError("cancelled before say synthesis")
        say_cfg = voice_cfg.get("say", {})
        voice_name = self._pick_say_voice(say_cfg)
        rate = int(max(145, min(260, round(float(say_cfg.get("rate", 190)) * float(emotion_cfg.get("speedScale", 1.0)) * speed))))
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
            tmp_path = tmp.name
        try:
            cmd = ["say", "-v", voice_name, "-r", str(rate), "--file-format=WAVE", "--data-format=LEI16@24000", "-o", tmp_path, "-f", "-"]
            try:
                proc = subprocess.run(cmd, input=text.encode("utf-8"), stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=20)
            except subprocess.TimeoutExpired as exc:
                raise RuntimeError("macOS say synthesis timed out after 20s") from exc
            if proc.returncode != 0:
                raise RuntimeError(f"macOS say failed: {proc.stderr.decode('utf-8', errors='ignore')}")
            samples, sr = sf.read(tmp_path, dtype="float32", always_2d=False)
            if samples.ndim > 1:
                samples = samples.mean(axis=1)
        finally:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
        samples = apply_voice_character_dsp(np.asarray(samples, dtype=np.float32), int(sr), voice_cfg)
        return _polish_waveform(samples, int(sr), gain_db=float(emotion_cfg.get("gainDb", 0.0))), int(sr)


# ---------------------------------------------------------------------------
# Engine Manager
# ---------------------------------------------------------------------------


class SynthesizeRequest(BaseModel):
    text: str = Field(..., min_length=1, max_length=2000)
    voiceId: str = Field(default="neko_sweet")
    emotion: str = Field(default="neutral")
    speed: float = Field(default=1.0, ge=0.5, le=2.0)
    streamFormat: str = Field(default="wav", pattern="^(wav|pcm)$")


class VoiceEngine:
    def __init__(
        self,
        voices_file: Path,
        models_dir: Path,
        requested_backend: str = "auto",
        num_threads: int = 4,
        lazy: bool = False,
        tts_idle_unload_sec: int = DEFAULT_TTS_IDLE_UNLOAD_SEC,
        stt_idle_unload_sec: int = DEFAULT_STT_IDLE_UNLOAD_SEC,
        realtime_provider: RealtimeVoiceProvider | None = None,
    ) -> None:
        self.voices_file = voices_file
        self.models_dir = models_dir
        self.voice_data_dir = _resolve_voice_data_dir()
        self.cues_dir = _resolve_cues_dir()
        self.requested_backend = requested_backend
        self.num_threads = num_threads
        self.lazy = bool(lazy)
        self._low_mem_mode = is_low_mem_mode()
        self._tts_idle_unload_sec = resolve_tts_idle_unload_sec(tts_idle_unload_sec, low_mem=self._low_mem_mode)
        self.realtime_provider = realtime_provider
        self.realtime_provider_name: str = realtime_provider.provider_id if realtime_provider is not None else "none"

        with voices_file.open("r", encoding="utf-8") as fh:
            self.catalog: dict[str, Any] = json.load(fh)
        self._merge_local_voices_overlay(voices_file)

        self.default_voice_id: str = self.catalog.get("defaultVoiceId", "neko_sweet")
        self.voices_by_id: dict[str, dict[str, Any]] = {v["id"]: v for v in self.catalog.get("voices", [])}
        self._custom_voices_lock = threading.Lock()
        self._custom_voices_mtime: float = -1.0
        self._custom_voices_by_id: dict[str, dict[str, Any]] = {}
        self._avail_cache_lock = threading.Lock()
        self._avail_cache_ttl, self._avail_cache_ts = 5.0, 0.0
        self._avail_cache_sig: tuple[tuple[str, int], ...] = ()
        self._avail_cache_names: list[str] = []
        self.voice_aliases: dict[str, str] = {**DEFAULT_VOICE_ALIASES, **{str(k): str(v) for k, v in self.catalog.get("voiceAliases", {}).items()}}
        self.emotions_by_id: dict[str, dict[str, Any]] = self.catalog.get("emotions", {})
        self.cues: list[dict[str, Any]] = self.catalog.get("cues", [])
        self.cue_aliases: dict[str, str] = {str(k): str(v) for k, v in self.catalog.get("cueAliases", {}).items()}

        self.backends: dict[str, BaseTTSBackend] = {
            "mlx": MlxQwenVoiceDesignBackend(models_dir, num_threads=num_threads, metal_lock=METAL_LOCK),
            "kokoro": KokoroSherpaBackend(models_dir, num_threads=num_threads),
            "say": MacOSSayBackend(models_dir, num_threads=num_threads),
        }
        self.stt = LocalSTTEngine(models_dir=models_dir, metal_lock=METAL_LOCK, idle_unload_sec=stt_idle_unload_sec, num_threads=num_threads)
        self.active_backend: BaseTTSBackend | None = None
        self._tts_state_lock = threading.Lock()
        self._tts_state_cond = threading.Condition(self._tts_state_lock)
        self._tts_in_flight = 0
        self._tts_last_used = 0.0
        self._tts_idle_timer: threading.Timer | None = None
        self._cancel_lock = threading.Lock()
        self._cancel_gen = 0

        if not self.lazy:
            self.ensure_tts_loaded()
        elif not self.available_backend_names():
            raise RuntimeError("No usable TTS backend available")

    def _merge_local_voices_overlay(self, voices_file: Path) -> None:
        local_file = voices_file.with_name(f"{voices_file.stem}.local{voices_file.suffix}")
        if not local_file.is_file():
            return
        try:
            overlay = json.loads(local_file.read_text(encoding="utf-8"))
            extra = overlay if isinstance(overlay, list) else overlay.get("voices", []) if isinstance(overlay, dict) else []
            if not extra:
                return
            merged = list(self.catalog.get("voices", []))
            idx_by_id = {v["id"]: i for i, v in enumerate(merged) if isinstance(v, dict) and v.get("id")}
            for item in extra:
                if not isinstance(item, dict) or not item.get("id"):
                    continue
                vid = item["id"]
                if vid in idx_by_id:
                    merged[idx_by_id[vid]] = item
                else:
                    idx_by_id[vid] = len(merged)
                    merged.append(item)
            self.catalog["voices"] = merged
        except Exception as exc:
            logger.warning("Failed to load local voices overlay %s: %s", local_file, exc)

    def cancel_generation(self) -> int:
        with self._cancel_lock:
            return self._cancel_gen

    def bump_cancel(self) -> int:
        with self._cancel_lock:
            self._cancel_gen += 1
            return self._cancel_gen

    def available_backend_names(self, *, force_refresh: bool = False) -> list[str]:
        sig = tuple((name, id(b)) for name, b in self.backends.items())
        now = time.monotonic()
        with self._avail_cache_lock:
            if not force_refresh and self._avail_cache_sig == sig and (now - self._avail_cache_ts) < self._avail_cache_ttl:
                return list(self._avail_cache_names)
        names = [name for name, b in self.backends.items() if b.is_available()]
        with self._avail_cache_lock:
            self._avail_cache_sig, self._avail_cache_ts, self._avail_cache_names = sig, now, list(names)
        return names

    def _load_custom_voices(self) -> dict[str, dict[str, Any]]:
        custom_dir = _custom_voices_dir()
        manifest = custom_dir / "voices.json"
        with self._custom_voices_lock:
            try:
                st = manifest.stat()
            except OSError:
                self._custom_voices_mtime, self._custom_voices_by_id = -1.0, {}
                return self._custom_voices_by_id
            if st.st_mtime == self._custom_voices_mtime:
                return self._custom_voices_by_id
            loaded: dict[str, dict[str, Any]] = {}
            try:
                items = json.loads(manifest.read_text(encoding="utf-8"))
                for item in (items if isinstance(items, list) else []):
                    if not isinstance(item, dict):
                        continue
                    vid, ref_audio = str(item.get("id") or "").strip(), str(item.get("refAudio") or "").strip()
                    if not vid or not ref_audio:
                        continue
                    ref_p = Path(ref_audio).resolve()
                    if custom_dir not in ref_p.parents or not ref_p.is_file():
                        continue
                    custom_speed = float(item.get("speed") or 1.0)
                    kokoro_raw = item.get("kokoro") if isinstance(item.get("kokoro"), dict) else {}
                    say_raw = item.get("say") if isinstance(item.get("say"), dict) else item.get("macosSay") if isinstance(item.get("macosSay"), dict) else {}
                    loaded[vid] = {
                        "id": vid, "name": str(item.get("name") or vid), "speed": custom_speed,
                        "seed": 1024 + (zlib.crc32(vid.encode("utf-8")) % 9000),
                        "refAudio": str(ref_p), "refText": str(item.get("refText") or ""),
                        "kokoro": {"sid": int(kokoro_raw.get("sid", 3)), "baseSpeed": float(kokoro_raw.get("baseSpeed", kokoro_raw.get("speed", custom_speed)))},
                        "say": {"voice": str(say_raw.get("voice") or "Tingting"), "fallbackVoice": str(say_raw.get("fallbackVoice") or "Meijia"), "rate": int(say_raw.get("rate") or 195)},
                    }
            except Exception as exc:
                logger.warning("Failed to load custom voices manifest: %s", exc)
            self._custom_voices_mtime, self._custom_voices_by_id = st.st_mtime, loaded
            return loaded

    def resolve_voice_id(self, voice_id: str) -> str:
        mapped = self.voice_aliases.get(voice_id, voice_id)
        return mapped if (mapped in self.voices_by_id or mapped in self._load_custom_voices()) else self.default_voice_id

    def get_voice_cfg(self, resolved_voice_id: str) -> dict[str, Any]:
        if resolved_voice_id in self.voices_by_id:
            return self.voices_by_id[resolved_voice_id]
        return self._load_custom_voices().get(resolved_voice_id, self.voices_by_id[self.default_voice_id])

    def has_usable_backend(self) -> bool:
        return len(self.available_backend_names()) > 0

    def _candidate_order(self) -> list[str]:
        if self.requested_backend == "auto":
            return ["mlx", "kokoro", "say"]
        if self.requested_backend in self.backends:
            return [self.requested_backend] + (["say"] if self.requested_backend != "say" else [])
        raise ValueError(f"Unsupported backend: {self.requested_backend}")

    def preferred_backend_name(self) -> str:
        avail = set(self.available_backend_names())
        return next((n for n in self._candidate_order() if n in avail), "none")

    def _arm_tts_idle_timer_locked(self, delay_sec: float) -> None:
        if self._tts_idle_timer is not None:
            self._tts_idle_timer.cancel()
            self._tts_idle_timer = None
        if self.active_backend is None or not self.active_backend.loaded:
            return
        timer = threading.Timer(max(1.0, float(delay_sec)), self._on_tts_idle_timeout)
        timer.daemon = True
        self._tts_idle_timer = timer
        timer.start()

    def _touch_tts_idle_timer_locked(self) -> None:
        self._tts_last_used = time.monotonic()
        if self._tts_in_flight == 0 and self.active_backend is not None and self.active_backend.loaded and self._tts_idle_timer is None:
            self._arm_tts_idle_timer_locked(float(self._tts_idle_unload_sec))

    def _on_tts_idle_timeout(self) -> None:
        cur_thread = threading.current_thread()
        with self._tts_state_lock:
            if self._tts_idle_timer is not None and self._tts_idle_timer is not cur_thread:
                return
            self._tts_idle_timer = None
            if self.active_backend is None or not self.active_backend.loaded:
                return
            if self._tts_in_flight > 0:
                self._arm_tts_idle_timer_locked(float(self._tts_idle_unload_sec))
                return
            remaining = float(self._tts_idle_unload_sec) - (time.monotonic() - self._tts_last_used)
            if remaining > 1.0:
                self._arm_tts_idle_timer_locked(remaining)
                return
        logger.info("TTS idle for >=%ds; unloading TTS model", self._tts_idle_unload_sec)
        self.unload_tts(wait_timeout_sec=0.0)

    def ensure_tts_loaded(self) -> BaseTTSBackend:
        with self._tts_state_lock:
            if self.active_backend is not None and self.active_backend.loaded:
                self._touch_tts_idle_timer_locked()
                return self.active_backend
            last_err: Exception | None = None
            for name in self._candidate_order():
                backend = self.backends[name]
                if not backend.is_available():
                    continue
                try:
                    backend.load()
                    self.active_backend = backend
                    self._touch_tts_idle_timer_locked()
                    return backend
                except Exception as exc:
                    last_err = exc
                    logger.exception("Failed to load backend '%s': %s", name, exc)
            raise RuntimeError(f"No usable TTS backend available (last error: {last_err})")

    def begin_tts_use(self) -> None:
        with self._tts_state_lock:
            self._tts_in_flight += 1
            self._tts_last_used = time.monotonic()

    def end_tts_use(self) -> None:
        with self._tts_state_lock:
            if self._tts_in_flight > 0:
                self._tts_in_flight -= 1
            if self._tts_in_flight == 0:
                self._tts_state_cond.notify_all()
            self._touch_tts_idle_timer_locked()

    def unload_tts(self, *, wait_timeout_sec: float = 2.0, force: bool = False) -> bool:
        with self._tts_state_lock:
            if self._tts_in_flight > 0 and not force:
                if wait_timeout_sec > 0.0:
                    deadline = time.monotonic() + float(wait_timeout_sec)
                    while self._tts_in_flight > 0:
                        rem = deadline - time.monotonic()
                        if rem <= 0.0:
                            break
                        self._tts_state_cond.wait(timeout=rem)
                if self._tts_in_flight > 0:
                    logger.info("Deferring TTS unload: %d request(s) in flight", self._tts_in_flight)
                    return False
            if self._tts_idle_timer is not None:
                self._tts_idle_timer.cancel()
                self._tts_idle_timer = None
            backend = self.active_backend
            self.active_backend = None
        was_mlx = backend is not None and backend.name == "mlx"
        before_active, _, before_cache = _get_metal_memory_mb(mlx_active=was_mlx)
        backend_name = backend.name if backend is not None else "none"
        if backend is not None:
            backend.unload()
            backend = None
        gc.collect()
        with METAL_LOCK:
            _synchronize_mlx()
            _clear_mlx_cache()
            after_active, _, after_cache = _get_metal_memory_mb(mlx_active=was_mlx)
        if backend_name != "none":
            logger.info("Unloaded TTS backend '%s' (metalActiveMb=%.1f->%.1f, metalCacheMb=%.1f->%.1f)", backend_name, before_active, after_active, before_cache, after_cache)
        return True

    def unload(self) -> None:
        self.stt.unload(wait_timeout_sec=3.0)
        self.unload_tts(wait_timeout_sec=3.0)

    def public_voices(self) -> list[dict[str, Any]]:
        return [
            {
                "id": v["id"], "name": v["name"], "emoji": v.get("emoji", ""), "tagline": v.get("tagline", ""),
                "description": v.get("description", ""), "archetype": v.get("archetype", "moe"),
                "default": bool(v.get("default", False)), "tags": v.get("tags", []),
                "sampleText": v.get("sampleText", ""), "seed": int(v.get("seed", 1024)),
            }
            for v in self.catalog.get("voices", [])
        ]

    def prepare_request(self, text: str, voice_id: str, emotion: str, speed: float) -> tuple[BaseTTSBackend, str, str, dict[str, Any], str, dict[str, Any], float]:
        backend = self.ensure_tts_loaded()
        cleaned = sanitize_tts_text(text)
        if not cleaned:
            raise ValueError("Text is empty after sanitization")
        resolved_voice_id = self.resolve_voice_id(voice_id)
        resolved_emotion = emotion if emotion in self.emotions_by_id else "neutral"
        return backend, cleaned, resolved_voice_id, self.get_voice_cfg(resolved_voice_id), resolved_emotion, self.emotions_by_id[resolved_emotion], max(0.6, min(1.8, float(speed)))

    def synthesize_wav(self, text: str, voice_id: str, emotion: str, speed: float, cancel_gen: int | None = None) -> tuple[bytes, str, int, int, str, str]:
        is_cancelled = (lambda: self.cancel_generation() != cancel_gen) if cancel_gen is not None else None
        if is_cancelled and is_cancelled():
            raise SynthesisCancelledError("cancelled before synthesis")
        self.begin_tts_use()
        try:
            backend, cleaned, resolved_voice_id, voice_cfg, resolved_emotion, emotion_cfg, clamped_speed = self.prepare_request(text, voice_id, emotion, speed)
            t0, ttfb_ms, chunks, sr = time.perf_counter(), 0, [], OUTPUT_SAMPLE_RATE
            for idx, (chunk, chunk_sr) in enumerate(backend.synthesize_stream(cleaned, voice_cfg, emotion_cfg, clamped_speed, is_cancelled=is_cancelled)):
                if idx == 0:
                    ttfb_ms = int(round((time.perf_counter() - t0) * 1000.0))
                chunks.append(chunk)
                sr = chunk_sr
            if is_cancelled and is_cancelled():
                raise SynthesisCancelledError("cancelled after synthesis")
            samples = np.concatenate(chunks) if chunks else np.zeros(int(sr * 0.1), dtype=np.float32)
            polished = _polish_waveform(samples, sr, gain_db=float(emotion_cfg.get("gainDb", 0.0)))
            duration_ms = int(round((polished.size / float(sr)) * 1000.0)) if sr > 0 else 0
            return _encode_wav_bytes(polished, sr), backend.name, duration_ms, ttfb_ms, resolved_voice_id, resolved_emotion
        finally:
            self.end_tts_use()


# ---------------------------------------------------------------------------
# HTTP Auth Helpers & FastAPI App
# ---------------------------------------------------------------------------


def _is_loopback_host_header(host_header: str) -> bool:
    raw = (host_header or "").strip().lower()
    if not raw:
        return True
    if raw.startswith("["):
        end = raw.find("]")
        if end < 0:
            return False
        hostname, rest = raw[1:end], raw[end + 1 :]
        if rest and (not rest.startswith(":") or not rest[1:].isdigit()):
            return False
    else:
        parts = raw.rsplit(":", 1)
        hostname = parts[0] if len(parts) == 2 and parts[1].isdigit() else raw
    return hostname in ("127.0.0.1", "localhost", "::1", "testserver")


def _extract_request_bearer_token(request: Request) -> str:
    auth_hdr = (request.headers.get("authorization") or "").strip()
    if len(auth_hdr) > 7 and auth_hdr[:7].lower() == "bearer ":
        return auth_hdr[7:].strip()
    return (request.headers.get("x-agypet-token") or "").strip()


def _parse_bool_flag(raw: Any, default: bool = True) -> bool:
    if raw is None or raw == "":
        return default
    if isinstance(raw, bool):
        return raw
    norm = str(raw).strip().lower()
    return False if norm in ("0", "false", "no", "off") else True if norm in ("1", "true", "yes", "on") else default


def _parse_hotwords_str(raw: str) -> list[str] | None:
    words = [w.strip() for w in (raw or "").split(",") if w.strip()]
    return words or None


def create_app(engine: VoiceEngine, shutdown_callback: Any | None = None, auth_token: str | None = None) -> FastAPI:
    app = FastAPI(title="AGY-Pet Voice Engine", version="2.1.0")
    expected_token = (auth_token if auth_token is not None else os.environ.get("AGYPET_VOICE_TOKEN", "")).strip()
    if not expected_token and os.environ.get("AGYPET_VOICE_ALLOW_NO_AUTH", "").strip() != "1":
        logger.warning("AGYPET_VOICE_TOKEN is empty; voice-engine HTTP Bearer auth is disabled.")

    @app.middleware("http")
    async def reject_browser_origins_and_enforce_auth(request: Request, call_next: Any) -> Any:
        if (request.headers.get("origin") or "").strip():
            return JSONResponse({"ok": False, "error": "cross-origin requests forbidden"}, status_code=403)
        if not _is_loopback_host_header(request.headers.get("host") or ""):
            return JSONResponse({"ok": False, "error": "non-loopback host forbidden"}, status_code=403)
        if expected_token:
            got_token = _extract_request_bearer_token(request)
            is_health = request.method == "GET" and request.url.path == "/health"
            unauth = (bool(got_token) and not hmac.compare_digest(got_token, expected_token)) if is_health else (not got_token or not hmac.compare_digest(got_token, expected_token))
            if unauth:
                return JSONResponse({"ok": False, "error": "unauthorized"}, status_code=401, headers={"WWW-Authenticate": 'Bearer realm="agy-pet-voice-engine"'})
        return await call_next(request)

    @app.get("/auth/check")
    def auth_check() -> JSONResponse:
        return JSONResponse({"ok": True, "pid": os.getpid(), "authRequired": bool(expected_token)})

    @app.get("/health")
    def health() -> JSONResponse:
        active = engine.active_backend
        backend_name = active.name if active else engine.preferred_backend_name()
        model_loaded = bool(active and active.loaded)
        voice_locked, model_mode = False, backend_name
        if isinstance(active, MlxQwenVoiceDesignBackend) and model_loaded:
            voice_locked, model_mode = (True, "mlx_base_icl") if active._is_base_clone_model() else (False, "mlx_voice_design")
        stt_status = engine.stt.status()
        metal_active_mb, metal_peak_mb, metal_cache_mb = _get_metal_memory_mb(
            mlx_active=(backend_name == "mlx" and model_loaded) or (stt_status["impl"] == "mlx" and stt_status["modelLoaded"])
        )
        return JSONResponse({
            "ok": bool(model_loaded or engine.has_usable_backend()), "pid": os.getpid(), "authRequired": bool(expected_token),
            "lazy": engine.lazy, "backend": backend_name, "modelMode": model_mode, "voiceLocked": voice_locked,
            "modelLoaded": model_loaded, "ttsIdleUnloadSec": engine._tts_idle_unload_sec, "lowMemMode": engine._low_mem_mode,
            "availableBackends": engine.available_backend_names(), "defaultVoiceId": engine.default_voice_id,
            "voiceCount": len(engine.voices_by_id), "realtimeProvider": engine.realtime_provider_name,
            "rssMb": get_rss_mb(), "peakRssMb": get_peak_rss_mb(), "metalActiveMb": metal_active_mb,
            "metalCacheMb": metal_cache_mb, "metalPeakMb": metal_peak_mb, "totalUnifiedMb": get_total_unified_mb(), "stt": stt_status,
        })

    @app.post("/tts/unload")
    async def tts_unload() -> JSONResponse:
        unloaded = await asyncio.to_thread(engine.unload_tts)
        loaded_now = bool(engine.active_backend and engine.active_backend.loaded)
        metal_active_mb, _, metal_cache_mb = _get_metal_memory_mb(mlx_active=loaded_now)
        if not unloaded:
            return JSONResponse({"ok": False, "busy": True, "status": "busy", "modelLoaded": loaded_now, "metalActiveMb": metal_active_mb, "metalCacheMb": metal_cache_mb}, status_code=409)
        return JSONResponse({"ok": True, "modelLoaded": False, "metalActiveMb": metal_active_mb, "metalCacheMb": metal_cache_mb})

    @app.get("/stt/health")
    def stt_health() -> JSONResponse:
        st = engine.stt.status()
        metal_active_mb, metal_peak_mb, metal_cache_mb = _get_metal_memory_mb(mlx_active=(st["impl"] == "mlx" and st["modelLoaded"]))
        return JSONResponse({**st, "rssMb": get_rss_mb(), "peakRssMb": get_peak_rss_mb(), "metalActiveMb": metal_active_mb, "metalCacheMb": metal_cache_mb, "metalPeakMb": metal_peak_mb, "totalUnifiedMb": get_total_unified_mb()})

    @app.post("/stt/warmup")
    async def stt_warmup(request: Request) -> JSONResponse:
        backend = "auto"
        try:
            body = await request.body()
            if body:
                parsed = json.loads(body.decode("utf-8"))
                if isinstance(parsed, dict) and parsed.get("backend"):
                    backend = str(parsed["backend"])
        except Exception:
            pass
        try:
            active = await asyncio.to_thread(engine.stt.ensure_loaded, backend)
            return JSONResponse({"ok": True, "backend": active, **engine.stt.status()})
        except Exception as exc:
            logger.warning("STT warmup skipped/failed: %s", exc)
            return JSONResponse({"ok": False, "error": str(exc), **engine.stt.status()}, status_code=503)

    @app.post("/stt/unload")
    async def stt_unload() -> JSONResponse:
        unloaded = await asyncio.to_thread(engine.stt.unload)
        stt_st = engine.stt.status()
        metal_active_mb, _, metal_cache_mb = _get_metal_memory_mb(mlx_active=(stt_st["impl"] == "mlx" and stt_st["modelLoaded"]))
        if not unloaded:
            return JSONResponse({"ok": False, "busy": True, "status": "busy", **stt_st, "metalActiveMb": metal_active_mb, "metalCacheMb": metal_cache_mb}, status_code=409)
        return JSONResponse({"ok": True, **stt_st, "metalActiveMb": metal_active_mb, "metalCacheMb": metal_cache_mb})

    @app.post("/stt/keepalive")
    async def stt_keepalive() -> JSONResponse:
        return JSONResponse(engine.stt.touch())

    @app.post("/stt/transcribe")
    async def stt_transcribe(
        request: Request,
        backend: str = Query(default="auto"),
        language: str = Query(default=""),
        hotwords: str = Query(default=""),
        packId: str = Query(default=""),
        pack_id: str = Query(default=""),
        sample_rate: int | None = Query(default=None),
        trim_silence: bool | None = Query(default=None),
        prompt: str = Query(default=""),
    ) -> Response:
        content_type = (request.headers.get("content-type") or "").lower()
        req_backend = backend or (request.headers.get("x-stt-backend") or "auto")
        req_language = language.strip() or (request.headers.get("x-stt-language") or "").strip() or (request.headers.get("x-language") or "").strip() or "zh"
        req_pack_id = packId or pack_id or (request.headers.get("x-stt-pack-id") or "")
        req_prompt = prompt or (request.headers.get("x-stt-prompt") or "")
        req_hotwords = _parse_hotwords_str(hotwords or request.headers.get("x-stt-hotwords") or request.headers.get("x-hotwords") or "")
        req_sample_rate = sample_rate
        if req_sample_rate is None:
            raw_sr = (request.headers.get("x-audio-sample-rate") or request.headers.get("x-sample-rate") or "").strip()
            if raw_sr:
                try:
                    req_sample_rate = int(raw_sr)
                except ValueError as exc:
                    raise HTTPException(status_code=400, detail="invalid sample_rate header") from exc
        req_trim_silence = bool(trim_silence) if trim_silence is not None else _parse_bool_flag(request.headers.get("x-stt-trim-silence") or request.headers.get("x-trim-silence"), default=True)

        max_raw_bytes = 24 * 1024 * 1024
        cl_raw = (request.headers.get("content-length") or "").strip()
        if cl_raw:
            try:
                if int(cl_raw) > max_raw_bytes:
                    raise HTTPException(status_code=413, detail="audio payload too large")
            except ValueError as exc:
                raise HTTPException(status_code=400, detail="invalid content-length") from exc

        chunks, total_read = [], 0
        async for chunk in request.stream():
            total_read += len(chunk)
            if total_read > max_raw_bytes:
                raise HTTPException(status_code=413, detail="audio payload too large")
            chunks.append(chunk)
        raw_body = b"".join(chunks)

        input_format = "auto"
        if "application/json" in content_type:
            try:
                payload = json.loads(raw_body.decode("utf-8"))
            except Exception as exc:
                raise HTTPException(status_code=400, detail=f"invalid json: {exc}") from exc
            if not isinstance(payload, dict):
                raise HTTPException(status_code=400, detail="json object expected")
            b64 = str(payload.get("audio_b64") or payload.get("audioBase64") or "").strip()
            if not b64:
                raise HTTPException(status_code=400, detail="audio_b64 or audioBase64 is required")
            try:
                audio_bytes = base64.b64decode(b64)
            except Exception as exc:
                raise HTTPException(status_code=400, detail=f"invalid base64: {exc}") from exc
            req_backend = str(payload["backend"]) if payload.get("backend") else req_backend
            req_language = str(payload["language"]) if payload.get("language") else req_language
            hw = payload.get("hotwords")
            if isinstance(hw, list):
                req_hotwords = [str(w).strip() for w in hw if str(w).strip()]
            elif isinstance(hw, str):
                req_hotwords = _parse_hotwords_str(hw)
            if payload.get("packId") or payload.get("pack_id"):
                req_pack_id = str(payload.get("packId") or payload.get("pack_id"))
            if payload.get("prompt"):
                req_prompt = str(payload["prompt"])
            sr_val = payload.get("sample_rate") if "sample_rate" in payload else payload.get("sampleRate")
            if sr_val is not None:
                try:
                    req_sample_rate = int(sr_val)
                except (TypeError, ValueError) as exc:
                    raise HTTPException(status_code=400, detail="invalid sample_rate") from exc
            if "trim_silence" in payload or "trimSilence" in payload:
                req_trim_silence = _parse_bool_flag(payload.get("trim_silence", payload.get("trimSilence")), default=True)
        else:
            audio_bytes = raw_body
            if not audio_bytes:
                raise HTTPException(status_code=400, detail="empty audio body")
            if any(t in content_type for t in ("audio/wav", "audio/x-wav", "audio/wave")):
                input_format = "wav"
            elif "audio/pcm" in content_type or "application/octet-stream" in content_type:
                input_format = "pcm16"

        if len(audio_bytes) > 16 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="audio payload too large")

        stt_cancel_gen = engine.stt.cancel_generation()
        if await request.is_disconnected():
            return Response(status_code=499)

        try:
            res = await asyncio.to_thread(
                engine.stt.transcribe, audio_bytes, req_backend, req_language, req_hotwords, req_pack_id,
                sample_rate=req_sample_rate, input_format=input_format, prompt=req_prompt,
                trim_silence=req_trim_silence, cancel_gen=stt_cancel_gen,
            )
            stt_filtered = bool(res.get("filtered"))
            stt_filter_reason = str(res.get("filterReason") or res.get("filter_reason") or "")
            final_text = str(res.get("text") or "").strip()
            if not final_text and not stt_filtered:
                stt_filtered, stt_filter_reason = True, stt_filter_reason or "empty_transcript"
            dur_sec = float(res.get("durationSec") or 0.0)
            has_sp = bool(final_text) and not stt_filtered
            out = {
                **res, "filtered": stt_filtered, "filterReason": stt_filter_reason if stt_filtered else "",
                "filter_reason": stt_filter_reason if stt_filtered else "", "hasSpeech": has_sp,
                "speechSec": round(dur_sec, 3) if has_sp else 0.0, "speechRatio": 1.0 if has_sp and dur_sec > 0.0 else 0.0,
            }
            if stt_filtered:
                out.update(text="", raw_text="", rawText="")
            return JSONResponse(out)
        except STTCancelledError:
            return Response(status_code=499)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except RuntimeError as exc:
            logger.warning("STT unavailable: %s", exc)
            raise HTTPException(status_code=503, detail=str(exc)) from exc
        except Exception as exc:
            logger.exception("STT transcription failed: %s", exc)
            raise HTTPException(status_code=500, detail=str(exc)) from exc

    @app.get("/voices")
    def voices() -> JSONResponse:
        return JSONResponse({
            "defaultVoiceId": engine.default_voice_id, "voiceAliases": engine.voice_aliases,
            "voices": engine.public_voices(),
            "emotions": [{"id": eid, "label": ecfg.get("label", eid)} for eid, ecfg in engine.emotions_by_id.items()],
            "cues": engine.cues, "cueAliases": engine.cue_aliases,
        })

    @app.post("/cancel")
    async def cancel_synthesis(request: Request, target: str | None = Query(default=None)) -> JSONResponse:
        cancel_target = (target or "").strip().lower()
        body = await request.body()
        if body:
            try:
                parsed = json.loads(body.decode("utf-8"))
            except Exception as exc:
                raise HTTPException(status_code=400, detail=f"invalid json: {exc}") from exc
            if not isinstance(parsed, dict):
                raise HTTPException(status_code=400, detail="json object expected")
            if parsed.get("target") is not None:
                cancel_target = str(parsed["target"]).strip().lower()
        cancel_target = cancel_target or "all"
        if cancel_target not in ("all", "tts", "stt"):
            raise HTTPException(status_code=400, detail="target must be one of 'all', 'tts', or 'stt'")
        tts_gen = engine.bump_cancel() if cancel_target in ("all", "tts") else engine.cancel_generation()
        stt_gen = engine.stt.bump_cancel() if cancel_target in ("all", "stt") else engine.stt.cancel_generation()
        logger.info("Cancelled voice work (target=%s, tts_gen=%d, stt_gen=%d)", cancel_target, tts_gen, stt_gen)
        return JSONResponse({"ok": True, "target": cancel_target, "generation": tts_gen, "tts_generation": tts_gen, "stt_generation": stt_gen})

    @app.post("/synthesize")
    async def synthesize(req: SynthesizeRequest, request: Request) -> Response:
        t0 = time.perf_counter()
        req_gen = engine.cancel_generation()
        if await request.is_disconnected():
            return Response(status_code=499)
        try:
            wav_bytes, backend_name, duration_ms, ttfb_ms, resolved_voice, resolved_emotion = await asyncio.to_thread(
                engine.synthesize_wav, req.text, req.voiceId, req.emotion, req.speed, req_gen
            )
        except SynthesisCancelledError:
            return Response(status_code=499)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            logger.exception("Synthesis failed: %s", exc)
            raise HTTPException(status_code=500, detail=str(exc)) from exc
        return Response(
            content=wav_bytes, media_type="audio/wav",
            headers={
                "X-TTS-Backend": backend_name, "X-TTS-Duration-Ms": str(duration_ms),
                "X-TTS-Latency-Ms": str(int(round((time.perf_counter() - t0) * 1000.0))),
                "X-TTS-TTFB-Ms": str(ttfb_ms), "X-TTS-Voice-Id": resolved_voice,
                "X-TTS-Emotion": resolved_emotion, "Cache-Control": "no-store",
            },
        )

    @app.post("/synthesize/stream")
    async def synthesize_stream(
        req: SynthesizeRequest,
        request: Request,
        format: str | None = Query(default=None, pattern="^(wav|pcm)$"),
    ) -> Response:
        t0, req_gen = time.perf_counter(), engine.cancel_generation()
        if await request.is_disconnected():
            return Response(status_code=499)
        stream_fmt = format or req.streamFormat or "wav"
        engine.begin_tts_use()
        released_use = False

        def _release_use() -> None:
            nonlocal released_use
            if not released_use:
                released_use = True
                engine.end_tts_use()

        try:
            backend, cleaned, resolved_voice, voice_cfg, resolved_emotion, emotion_cfg, clamped_speed = await asyncio.to_thread(
                engine.prepare_request, req.text, req.voiceId, req.emotion, req.speed
            )
        except ValueError as exc:
            _release_use()
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            _release_use()
            raise HTTPException(status_code=500, detail=str(exc)) from exc

        backend_name, gain_db = backend.name, float(emotion_cfg.get("gainDb", 0.0))
        local_cancel = threading.Event()
        is_cancelled = lambda: local_cancel.is_set() or engine.cancel_generation() != req_gen  # noqa: E731
        loop = asyncio.get_running_loop()
        queue: asyncio.Queue[tuple[str, Any]] = asyncio.Queue(maxsize=256)

        async def _put_item(item: tuple[str, Any], force: bool = False) -> bool:
            if force:
                if queue.full():
                    try:
                        queue.get_nowait()
                    except asyncio.QueueEmpty:
                        pass
                try:
                    queue.put_nowait(item)
                    return True
                except asyncio.QueueFull:
                    return False
            try:
                await asyncio.wait_for(queue.put(item), timeout=0.1)
                return True
            except asyncio.TimeoutError:
                return False

        def _safe_enqueue(item: tuple[str, Any], terminal: bool = False, max_stall_sec: float = 3.0) -> bool:
            deadline = time.monotonic() + max_stall_sec
            while not loop.is_closed():
                if not terminal and is_cancelled():
                    return False
                try:
                    fut = asyncio.run_coroutine_threadsafe(_put_item(item, force=False), loop)
                    if fut.result(timeout=0.5):
                        return True
                except concurrent.futures.TimeoutError:
                    fut.cancel()
                    if not terminal and (is_cancelled() or time.monotonic() >= deadline):
                        return False
                    continue
                except Exception:
                    return False
                if terminal:
                    try:
                        return bool(asyncio.run_coroutine_threadsafe(_put_item(item, force=True), loop).result(timeout=0.5))
                    except Exception:
                        return False
                if time.monotonic() >= deadline:
                    return False
            return False

        def _producer() -> None:
            stream_gen: Any = None
            tail_carry: np.ndarray | None = None
            tail_sr = OUTPUT_SAMPLE_RATE
            try:
                stream_gen = backend.synthesize_stream(cleaned, voice_cfg, emotion_cfg, clamped_speed, is_cancelled=is_cancelled)
                for idx, (chunk, chunk_sr) in enumerate(stream_gen):
                    if is_cancelled():
                        raise SynthesisCancelledError("cancelled before chunk emission")
                    out_sr, out_chunk = (OUTPUT_SAMPLE_RATE, _resample_mono_float(chunk, chunk_sr, OUTPUT_SAMPLE_RATE)) if (stream_fmt == "pcm" and chunk_sr != OUTPUT_SAMPLE_RATE) else (chunk_sr, chunk)
                    conditioned = _soft_limit_chunk(out_chunk, out_sr, gain_db=gain_db, apply_fade_in=(idx == 0))
                    if is_cancelled():
                        raise SynthesisCancelledError("cancelled before pcm enqueue")
                    if conditioned.size == 0:
                        continue
                    if tail_carry is not None and tail_carry.size > 0:
                        if tail_sr == out_sr:
                            conditioned, tail_carry = np.concatenate([tail_carry, conditioned]), None
                        else:
                            flush_bytes, tail_carry = _float_to_pcm16_bytes(tail_carry), None
                            if flush_bytes and not _safe_enqueue(("chunk", (flush_bytes, tail_sr))):
                                raise SynthesisCancelledError("cancelled while enqueueing pcm chunk")
                    fade_hold = min(int(out_sr * 0.012), conditioned.size // 4)
                    if fade_hold > 1 and conditioned.size > fade_hold * 2:
                        emit_part, tail_carry, tail_sr = conditioned[:-fade_hold], conditioned[-fade_hold:].copy(), out_sr
                    else:
                        emit_part, tail_carry, tail_sr = np.zeros(0, dtype=np.float32), conditioned.copy(), out_sr
                    if emit_part.size > 0:
                        pcm_bytes = _float_to_pcm16_bytes(emit_part)
                        if pcm_bytes and not _safe_enqueue(("chunk", (pcm_bytes, out_sr))):
                            raise SynthesisCancelledError("cancelled while enqueueing pcm chunk")
                if tail_carry is not None and tail_carry.size > 0 and not is_cancelled():
                    out = tail_carry.copy()
                    fade_out = min(int(tail_sr * 0.012), out.size)
                    if fade_out > 1:
                        out[-fade_out:] *= 0.5 * (1.0 + np.cos(np.linspace(0.0, np.pi, fade_out, dtype=np.float32)))
                    pcm_bytes = _float_to_pcm16_bytes(out)
                    if pcm_bytes and not _safe_enqueue(("chunk", (pcm_bytes, tail_sr))):
                        raise SynthesisCancelledError("cancelled while enqueueing final pcm chunk")
                _safe_enqueue(("done", None), terminal=True)
            except SynthesisCancelledError as exc:
                _safe_enqueue(("cancelled", exc), terminal=True)
            except Exception as exc:
                _safe_enqueue(("error", exc), terminal=True)
            finally:
                if stream_gen is not None and hasattr(stream_gen, "close"):
                    try:
                        stream_gen.close()
                    except Exception:
                        pass
                _release_use()

        try:
            threading.Thread(target=_producer, name="tts-stream-worker", daemon=True).start()
        except Exception as exc:
            _release_use()
            raise HTTPException(status_code=500, detail=str(exc)) from exc

        def _log_telemetry(ttfb_ms_val: int, pcm_bytes_total: int, chunk_count: int, cancelled_flag: bool, sr_val: int) -> None:
            total_sec = max(0.0, time.perf_counter() - t0)
            audio_sec = (pcm_bytes_total / float(sr_val * 2)) if sr_val > 0 else 0.0
            logger.info(
                "TTS stream done: backend=%s voice=%s ttfb_ms=%d total_ms=%d audio_sec=%.2f rtf=%.2f chunks=%d cancelled=%s",
                backend_name, resolved_voice, ttfb_ms_val, int(round(total_sec * 1000.0)), audio_sec, (total_sec / audio_sec) if audio_sec > 0.0 else 0.0, chunk_count, cancelled_flag,
            )

        first_chunk_bytes: bytes | None = None
        sample_rate = OUTPUT_SAMPLE_RATE
        while True:
            if await request.is_disconnected():
                local_cancel.set()
                _log_telemetry(0, 0, 0, True, sample_rate)
                return Response(status_code=499)
            try:
                kind, payload = await asyncio.wait_for(queue.get(), timeout=0.1)
            except asyncio.TimeoutError:
                continue
            if kind == "chunk":
                first_chunk_bytes, sample_rate = payload
                break
            if kind == "cancelled":
                _log_telemetry(0, 0, 0, True, sample_rate)
                return Response(status_code=499)
            if kind == "error":
                logger.exception("Streaming synthesis failed: %s", payload)
                raise HTTPException(status_code=500, detail=str(payload))
            if kind == "done":
                raise HTTPException(status_code=500, detail="TTS backend produced empty audio")

        ttfb_ms = int(round((time.perf_counter() - t0) * 1000.0))

        async def _body_iterator():
            stream_chunks, stream_pcm_bytes = 0, 0
            stream_cancelled = stream_completed = stream_errored = False
            try:
                if await request.is_disconnected() or is_cancelled():
                    stream_cancelled = True
                    local_cancel.set()
                    return
                if stream_fmt == "wav":
                    if first_chunk_bytes:
                        stream_chunks, stream_pcm_bytes = 1, len(first_chunk_bytes)
                    yield _build_streaming_wav_header(sample_rate=sample_rate) + (first_chunk_bytes or b"")
                elif first_chunk_bytes:
                    stream_chunks, stream_pcm_bytes = 1, len(first_chunk_bytes)
                    yield first_chunk_bytes
                while True:
                    if await request.is_disconnected() or is_cancelled():
                        stream_cancelled = True
                        local_cancel.set()
                        break
                    try:
                        kind, payload = await asyncio.wait_for(queue.get(), timeout=0.1)
                    except asyncio.TimeoutError:
                        continue
                    if kind == "chunk":
                        if is_cancelled():
                            stream_cancelled = True
                            local_cancel.set()
                            break
                        pcm_bytes, _ = payload
                        stream_chunks += 1
                        stream_pcm_bytes += len(pcm_bytes)
                        yield pcm_bytes
                    elif kind == "done":
                        stream_completed = True
                        break
                    elif kind == "cancelled":
                        stream_cancelled = True
                        break
                    elif kind == "error":
                        stream_errored = True
                        logger.error("Streaming synthesis error mid-stream: %s", payload)
                        break
            finally:
                if not stream_completed and not stream_errored:
                    stream_cancelled = True
                local_cancel.set()
                _log_telemetry(ttfb_ms, stream_pcm_bytes, stream_chunks, stream_cancelled, sample_rate)

        media_type = "audio/wav" if stream_fmt == "wav" else f"audio/pcm;rate={sample_rate};channels=1;encoding=signed-integer;bits=16"
        return StreamingResponse(
            _body_iterator(), media_type=media_type,
            headers={
                "X-TTS-Backend": backend_name, "X-TTS-TTFB-Ms": str(ttfb_ms), "X-TTS-Voice-Id": resolved_voice,
                "X-TTS-Emotion": resolved_emotion, "X-TTS-Sample-Rate": str(sample_rate), "X-TTS-Channels": "1",
                "X-TTS-Bits-Per-Sample": "16", "X-TTS-Stream-Format": stream_fmt, "X-Audio-Sample-Rate": str(sample_rate),
                "X-Audio-Channels": "1", "X-Audio-Bits": "16", "Cache-Control": "no-store",
            },
        )

    @app.post("/shutdown")
    async def shutdown() -> JSONResponse:
        logger.info("Received /shutdown request; scheduling graceful exit...")

        async def _graceful_exit() -> None:
            await asyncio.sleep(0.08)
            engine.bump_cancel()
            engine.stt.bump_cancel()
            await asyncio.to_thread(engine.unload)
            if shutdown_callback is not None:
                shutdown_callback()

        asyncio.create_task(_graceful_exit())
        return JSONResponse({"ok": True, "status": "shutting_down"})

    return app


# ---------------------------------------------------------------------------
# CLI & Entrypoint
# ---------------------------------------------------------------------------


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="AGY-Pet local macOS TTS + PTT STT sidecar")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=17389, help="Bind port (default: 17389)")
    parser.add_argument("--backend", default="auto", choices=["auto", "kokoro", "mlx", "say"], help="TTS backend (default: auto)")
    parser.add_argument("--model-dir", type=Path, default=_resolve_models_dir(), help="Local neural models directory")
    parser.add_argument("--voices-file", type=Path, default=DEFAULT_VOICES_FILE, help="Path to voices.json catalog")
    parser.add_argument("--threads", type=int, default=4, help="CPU inference threads (default: 4)")
    parser.add_argument("--lazy", action="store_true", help="Start with 0MB model memory and load TTS/STT lazily on demand")
    parser.add_argument("--tts-idle-unload-sec", type=int, default=DEFAULT_TTS_IDLE_UNLOAD_SEC, help="Unload TTS after N idle seconds (default: 180)")
    parser.add_argument("--stt-idle-unload-sec", type=int, default=DEFAULT_STT_IDLE_UNLOAD_SEC, help=f"Unload STT after N idle seconds (default: {DEFAULT_STT_IDLE_UNLOAD_SEC})")
    parser.add_argument("--parent-pid", type=int, default=0, help="Optional parent agy-petd PID; auto-exits if parent dies")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if not _is_loopback_host_header(args.host) and not os.environ.get("AGYPET_VOICE_TOKEN", "").strip():
        logger.error("Refusing to bind non-loopback host %r without AGYPET_VOICE_TOKEN", args.host)
        return 2

    engine = VoiceEngine(
        voices_file=args.voices_file.resolve(), models_dir=args.model_dir.resolve(),
        requested_backend=args.backend, num_threads=max(1, args.threads), lazy=bool(args.lazy),
        tts_idle_unload_sec=max(15, int(args.tts_idle_unload_sec)), stt_idle_unload_sec=max(15, int(args.stt_idle_unload_sec)),
    )
    server_holder: dict[str, uvicorn.Server] = {}
    app = create_app(engine, shutdown_callback=lambda: setattr(server_holder["server"], "should_exit", True) if "server" in server_holder else None)
    server = uvicorn.Server(uvicorn.Config(app=app, host=args.host, port=args.port, log_level="warning", access_log=False))
    server_holder["server"] = server

    parent_pid = int(getattr(args, "parent_pid", 0) or 0)
    if parent_pid > 1:
        def _watch_parent() -> None:
            while not server.should_exit:
                time.sleep(1.0)
                parent_dead = os.getppid() == 1
                if not parent_dead:
                    try:
                        os.kill(parent_pid, 0)
                    except ProcessLookupError:
                        parent_dead = True
                    except PermissionError:
                        pass
                if parent_dead:
                    logger.info("Parent agy-petd (pid=%d) exited; terminating voice-engine.", parent_pid)
                    server.should_exit = True
                    time.sleep(2.0)
                    os._exit(0)

        threading.Thread(target=_watch_parent, name="parent-pid-watchdog", daemon=True).start()

    metal_active_mb, metal_peak_mb, metal_cache_mb = _get_metal_memory_mb(
        mlx_active=(engine.active_backend is not None and engine.active_backend.name == "mlx")
    )
    logger.info(
        "Starting AGY-Pet voice-engine on http://%s:%d (backend=%s, lazy=%s, ttsIdle=%ds, sttIdle=%ds, rss=%.1fMB, metal=%.1f/%.1f/%.1fMB)",
        args.host, args.port, engine.active_backend.name if engine.active_backend else engine.preferred_backend_name(),
        engine.lazy, engine._tts_idle_unload_sec, engine.stt._idle_unload_sec, get_rss_mb(), metal_active_mb, metal_cache_mb, metal_peak_mb,
    )
    try:
        server.run()
    finally:
        engine.unload()
        logger.info("AGY-Pet voice-engine stopped cleanly.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
