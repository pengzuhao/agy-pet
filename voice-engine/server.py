#!/usr/bin/env python3
"""Local on-demand moe emotional TTS server for AGY-Pet.

Implements the HTTP contract:
  - GET  /health             -> backend status, RSS, and Metal active/peak memory (MB)
  - GET  /voices             -> 6-voice catalog, voiceAliases, 7 emotions, semantic cues
  - POST /cancel             -> immediate barge-in cancellation (<600ms lock release)
  - POST /synthesize         -> complete mono 16-bit PCM WAV (internally streaming + cancellable)
  - POST /synthesize/stream  -> chunked streaming audio for low-TTFB playback
  - POST /shutdown           -> graceful memory release & process exit

Streaming wire format (`POST /synthesize/stream`):
  - Default (`streamFormat="wav"` or `?format=wav`):
      `Content-Type: audio/wav`, `Transfer-Encoding: chunked`.
      First chunk starts with a standard 44-byte RIFF/WAVE PCM16 mono header whose
      RIFF size and data subchunk size are set to `0xFFFFFFFF` (standard streaming WAV
      convention for unknown length), immediately followed by raw `pcm_s16le` audio
      samples at `X-TTS-Sample-Rate` Hz (24000 Hz, 1 channel, 16-bit signed little-endian).
      Each subsequent HTTP chunk carries raw `pcm_s16le` frames (~0.5s intervals).
  - Raw PCM (`streamFormat="pcm"` or `?format=pcm`):
      `Content-Type: audio/pcm;rate=24000;channels=1;encoding=signed-integer;bits=16`,
      `Transfer-Encoding: chunked`.
      Every HTTP chunk carries raw `pcm_s16le` frames with no WAV header.

Pluggable TTS backends (auto-selected in priority order):
  1. mlx     (Qwen3-TTS-12Hz-1.7B-VoiceDesign-6bit on Apple Silicon MLX, streaming)
  2. kokoro  (sherpa-onnx Kokoro v1.1 multilingual ZH/EN neural TTS, clean natural output)
  3. say     (zero-download macOS native Chinese voice fallback, clean natural output)
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import concurrent.futures
import gc
import hmac
import importlib.util
import io
import json
import logging
import math
import os
import re
import resource
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import wave
import zlib
from abc import ABC, abstractmethod
from collections import OrderedDict
from collections.abc import Callable, Iterator
from fractions import Fraction
from pathlib import Path
from typing import Any

# Disable HF Hub tqdm progress bars before any optional MLX/HF import so tqdm
# never spawns a permanent multiprocessing.resource_tracker child process.
os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")

import numpy as np
import soundfile as sf
import uvicorn
from fastapi import FastAPI, HTTPException, Query, Request
from fastapi.responses import JSONResponse, Response, StreamingResponse
from pydantic import BaseModel, Field

from speaker_gate import (
    GATE_SAMPLE_RATE,
    InsufficientSpeechError,
    OWNER_ENROLL_MIN_SPEECH_SEC,
    SpeakerGateManager,
    matches_guest_wake,
)
from stt import (
    DEFAULT_MLX_CACHE_LIMIT_MB,
    DEFAULT_STT_IDLE_UNLOAD_SEC,
    LocalSTTEngine,
    STTCancelledError,
    decode_audio_to_16k_mono,
    detect_asr_hallucination,
    estimate_audio_snr_ratio,
    is_hotword_echo_hallucination,
)
from turn_detect import TurnDetector

DEFAULT_TTS_IDLE_UNLOAD_SEC = 180
LOW_MEM_THRESHOLD_MB = 16384.0
LOW_MEM_TTS_IDLE_UNLOAD_SEC = 90
DEFAULT_MLX_TTS_CACHE_LIMIT_MB = 512
LOW_MEM_MLX_TTS_CACHE_LIMIT_MB = 256

BASE_DIR = Path(__file__).resolve().parent
DEFAULT_VOICES_FILE = BASE_DIR / "voices.json"


def _resolve_models_dir() -> Path:
    env_dir = os.environ.get("AGY_PET_MODELS_DIR", "").strip()
    if env_dir:
        return Path(env_dir).expanduser()
    return BASE_DIR / "models"


def _resolve_voice_data_dir() -> Path | None:
    env_dir = os.environ.get("AGY_PET_VOICE_DATA_DIR", "").strip()
    if env_dir:
        return Path(env_dir).expanduser()
    return None


def _resolve_cues_dir() -> Path:
    data_dir = _resolve_voice_data_dir()
    if data_dir is not None and (data_dir / "cues").is_dir():
        return data_dir / "cues"
    return BASE_DIR / "cues"


DEFAULT_MODELS_DIR = _resolve_models_dir()
DEFAULT_CUES_DIR = _resolve_cues_dir()
OUTPUT_SAMPLE_RATE = 24000

# Process-wide lock serializing MLX Metal GPU execution across TTS and STT
# so Qwen3-TTS and Qwen3-ASR never collide on unified GPU memory.
METAL_LOCK = threading.Lock()

# Converged sampling parameters for Qwen3-TTS VoiceDesign voiceprint stability
MLX_STREAMING_INTERVAL_SEC = 0.5
MLX_TEMPERATURE = 0.65
MLX_TOP_P = 0.85
MLX_TOP_K = 30
MLX_REPETITION_PENALTY = 1.12
MLX_MAX_TOKENS = 2048

DEFAULT_VOICE_ALIASES: dict[str, str] = {
    "healing_loli": "mochi_moe",
}

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [voice-engine] %(levelname)s %(message)s",
)
logger = logging.getLogger("agy-pet.voice-engine")


# ---------------------------------------------------------------------------
# Text normalization & audio DSP post-processing
# ---------------------------------------------------------------------------

_FENCED_CODE_RE = re.compile(r"```[\s\S]*?```")
_MD_LINK_RE = re.compile(r"\[([^\]]+)\]\((?:https?://|www\.)[^)]+\)")
_URL_RE = re.compile(r"(?:https?://|www\.)[^\s)\]>]+", flags=re.IGNORECASE)
# Compress deep Unix/Windows paths (3+ segments) to just the trailing filename (ASCII path chars only)
_UNIX_PATH_RE = re.compile(r"(?<![A-Za-z0-9_])(?:/|~/)?(?:[A-Za-z0-9._-]+/){2,}([A-Za-z0-9._-]+)")
_WIN_PATH_RE = re.compile(r"(?<![A-Za-z0-9_])[A-Za-z]:\\(?:[A-Za-z0-9 ._-]+\\){2,}([A-Za-z0-9 ._-]+)")
_MARKDOWN_NOISE_RE = re.compile(r"[`*_#\[\]<>]+")
_SLASH_ACRONYM_RE = re.compile(r"(?<![A-Za-z])([A-Za-z]{2,12})/([A-Za-z]{2,12})(?![A-Za-z])")
_CJK_TO_LATIN_RE = re.compile(r"([\u4e00-\u9fff])([A-Za-z])")
_LATIN_TO_CJK_RE = re.compile(r"([A-Za-z])([\u4e00-\u9fff])")
_MULTI_SPACE_RE = re.compile(r"\s+")
_TILDE_RE = re.compile(r"[~～]+")
_MULTI_COMMA_RE = re.compile(r"[，,]{2,}")
# Remove emoji ranges that TTS frontends may skip poorly or pronounce awkwardly
_EMOJI_RE = re.compile(
    "["
    "\U0001f300-\U0001faff"
    "\U00002600-\U000027bf"
    "\U0001f1e0-\U0001f1ff"
    "]+",
    flags=re.UNICODE,
)


def sanitize_tts_text(text: str) -> str:
    """Clean chat/bubble text for natural ZH+EN mixed neural TTS pronunciation."""
    cleaned = text.strip()
    cleaned = _FENCED_CODE_RE.sub(" ", cleaned)
    cleaned = _MD_LINK_RE.sub(r"\1", cleaned)
    cleaned = _URL_RE.sub(" ", cleaned)
    cleaned = _UNIX_PATH_RE.sub(r" \1 ", cleaned)
    cleaned = _WIN_PATH_RE.sub(r" \1 ", cleaned)
    cleaned = _EMOJI_RE.sub("", cleaned)
    cleaned = _MARKDOWN_NOISE_RE.sub(" ", cleaned)
    cleaned = _SLASH_ACRONYM_RE.sub(r"\1 \2", cleaned)
    # Turn trailing/inline '~' into soft natural pause punctuation instead of '波浪号'
    cleaned = _TILDE_RE.sub("，", cleaned)
    # Add clean word boundaries between Chinese characters and English technical terms
    # so language="auto" pronounces git / PR / API / CPU / Bug / Cursor / daemon naturally.
    cleaned = _CJK_TO_LATIN_RE.sub(r"\1 \2", cleaned)
    cleaned = _LATIN_TO_CJK_RE.sub(r"\1 \2", cleaned)
    cleaned = _MULTI_COMMA_RE.sub("，", cleaned)
    cleaned = _MULTI_SPACE_RE.sub(" ", cleaned).strip()
    cleaned = cleaned.strip("，, ")
    return cleaned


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
    """Check whether a Python package is importable without importing heavy C/Metal extensions."""
    if name in sys.modules:
        return sys.modules[name] is not None
    try:
        return importlib.util.find_spec(name) is not None
    except (ImportError, ValueError, AttributeError):
        return False


def _configure_tqdm_lock() -> None:
    """Use a pure-threading RLock for tqdm so MLX/HF loads never spawn resource_tracker."""
    os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
    if not _has_python_module("tqdm"):
        return
    try:
        import tqdm

        tqdm.tqdm.set_lock(threading.RLock())
    except Exception:
        pass


def get_peak_rss_mb() -> float:
    """Return process peak resident memory in MB (macOS ru_maxrss is in bytes)."""
    usage = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    if sys.platform == "darwin":
        return round(usage / (1024 * 1024), 1)
    return round(usage / 1024, 1)


def get_rss_mb() -> float:
    """Return current resident memory in MB (falls back to peak RSS if unavailable)."""
    if sys.platform == "darwin":
        try:
            import ctypes

            libc = _get_libc()
            if libc is not None:
                class _MachTaskBasicInfo(ctypes.Structure):
                    _fields_ = [
                        ("virtual_size", ctypes.c_uint64),
                        ("resident_size", ctypes.c_uint64),
                        ("resident_size_max", ctypes.c_uint64),
                        ("user_time", ctypes.c_uint32 * 2),
                        ("system_time", ctypes.c_uint32 * 2),
                        ("policy", ctypes.c_int32),
                        ("suspend_count", ctypes.c_int32),
                    ]

                info = _MachTaskBasicInfo()
                count = ctypes.c_uint32(ctypes.sizeof(info) // ctypes.sizeof(ctypes.c_uint32))
                # MACH_TASK_BASIC_INFO = 20
                kr = libc.task_info(
                    libc.mach_task_self(),
                    20,
                    ctypes.byref(info),
                    ctypes.byref(count),
                )
                if kr == 0:
                    return round(float(info.resident_size) / (1024 * 1024), 1)
        except Exception:
            pass
    return get_peak_rss_mb()


def get_total_unified_mb() -> float:
    """Return host physical/unified memory in MB (cached at module level, 0.0 if unavailable)."""
    global _TOTAL_UNIFIED_MB
    if _TOTAL_UNIFIED_MB is not None:
        return _TOTAL_UNIFIED_MB
    total = 0.0
    try:
        page_size = os.sysconf("SC_PAGE_SIZE")
        phys_pages = os.sysconf("SC_PHYS_PAGES")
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
                if (
                    libc.sysctlbyname(
                        b"hw.memsize",
                        ctypes.byref(memsize),
                        ctypes.byref(size),
                        None,
                        0,
                    )
                    == 0
                    and memsize.value > 0
                ):
                    total = round(float(memsize.value) / (1024 * 1024), 1)
        except Exception:
            pass
    _TOTAL_UNIFIED_MB = total
    return total


def is_low_mem_mode() -> bool:
    """Resolve AGY_PET_LOW_MEM (auto/1/0; default auto enables when macOS RAM <= 16GB)."""
    raw = os.environ.get("AGY_PET_LOW_MEM", "auto").strip().lower()
    if raw in ("1", "true", "yes", "on"):
        return True
    if raw in ("0", "false", "no", "off"):
        return False
    if sys.platform != "darwin":
        return False
    total_mb = get_total_unified_mb()
    return total_mb > 0.0 and total_mb <= LOW_MEM_THRESHOLD_MB


def _resolve_low_mem_tts_idle_unload_sec() -> int:
    raw = os.environ.get("AGY_PET_LOW_MEM_TTS_IDLE_UNLOAD_SEC", "").strip()
    if raw:
        try:
            return max(15, int(raw))
        except ValueError:
            pass
    return LOW_MEM_TTS_IDLE_UNLOAD_SEC


def resolve_tts_idle_unload_sec(
    requested_sec: int | None = None,
    *,
    low_mem: bool | None = None,
) -> int:
    """Resolve effective TTS idle unload timeout, applying tighter cap in low-memory mode."""
    base = DEFAULT_TTS_IDLE_UNLOAD_SEC if requested_sec is None else max(15, int(requested_sec))
    use_low_mem = is_low_mem_mode() if low_mem is None else bool(low_mem)
    if use_low_mem:
        return min(base, _resolve_low_mem_tts_idle_unload_sec())
    return base


def resolve_mlx_tts_cache_limit_mb(*, low_mem: bool | None = None) -> int:
    """Resolve MLX Metal buffer cache cap (MB) for TTS inference.

    Uses a higher ceiling than STT's 64MB default so Qwen3-TTS can reuse
    intermediate Metal buffers within and across consecutive clauses instead of
    thrashing allocations, while still bounding unified memory usage.
    Overridable via AGY_PET_MLX_TTS_CACHE_LIMIT_MB or AGY_PET_MLX_CACHE_LIMIT_MB.
    """
    for env_key in ("AGY_PET_MLX_TTS_CACHE_LIMIT_MB", "AGY_PET_MLX_CACHE_LIMIT_MB"):
        raw = os.environ.get(env_key, "").strip()
        if raw:
            try:
                return max(0, int(raw))
            except ValueError:
                pass
    use_low_mem = is_low_mem_mode() if low_mem is None else bool(low_mem)
    return LOW_MEM_MLX_TTS_CACHE_LIMIT_MB if use_low_mem else DEFAULT_MLX_TTS_CACHE_LIMIT_MB


def _synchronize_mlx() -> None:
    """Wait for pending MLX Metal GPU ops to complete before clearing cache."""
    mx = sys.modules.get("mlx.core")
    if mx is None:
        return
    try:
        if hasattr(mx, "synchronize"):
            mx.synchronize()
    except Exception:
        pass


def _configure_mlx_limits(limit_mb: int | None = None) -> int:
    """Cap MLX Metal buffer cache so freed intermediates don't inflate unified memory."""
    effective_limit_mb = (
        resolve_mlx_tts_cache_limit_mb() if limit_mb is None else max(0, int(limit_mb))
    )
    mx = sys.modules.get("mlx.core")
    if mx is None:
        return effective_limit_mb
    try:
        limit_bytes = effective_limit_mb * 1024 * 1024
        if hasattr(mx, "set_cache_limit"):
            mx.set_cache_limit(limit_bytes)
        elif hasattr(mx, "metal") and hasattr(mx.metal, "set_cache_limit"):
            mx.metal.set_cache_limit(limit_bytes)
    except Exception:
        pass
    return effective_limit_mb


def _clear_mlx_cache() -> None:
    """Safely release MLX Metal buffer cache across MLX versions."""
    mx = sys.modules.get("mlx.core")
    if mx is None:
        return
    try:
        if hasattr(mx, "clear_cache"):
            mx.clear_cache()
        elif hasattr(mx, "metal") and hasattr(mx.metal, "clear_cache"):
            mx.metal.clear_cache()
    except Exception:
        pass


def _maybe_clear_mlx_cache(limit_mb: int | None = None) -> bool:
    """Clear MLX Metal cache only when current cache exceeds the configured TTS limit."""
    effective_limit_mb = (
        resolve_mlx_tts_cache_limit_mb() if limit_mb is None else max(0, int(limit_mb))
    )
    _, _, cache_mb = _get_metal_memory_mb(mlx_active=True)
    if cache_mb > float(effective_limit_mb):
        _clear_mlx_cache()
        return True
    return False


def _get_metal_memory_mb(mlx_active: bool = False) -> tuple[float, float, float]:
    """Return (metalActiveMb, metalPeakMb, metalCacheMb) when MLX is loaded, else (0.0, 0.0, 0.0)."""
    mx = sys.modules.get("mlx.core")
    if mx is None:
        return 0.0, 0.0, 0.0
    try:
        active_fn = getattr(mx, "get_active_memory", None)
        peak_fn = getattr(mx, "get_peak_memory", None)
        cache_fn = getattr(mx, "get_cache_memory", None)
        if active_fn is None and hasattr(mx, "metal"):
            active_fn = getattr(mx.metal, "get_active_memory", None)
        if peak_fn is None and hasattr(mx, "metal"):
            peak_fn = getattr(mx.metal, "get_peak_memory", None)
        if cache_fn is None and hasattr(mx, "metal"):
            cache_fn = getattr(mx.metal, "get_cache_memory", None)
        active_mb = round(float(active_fn()) / (1024 * 1024), 1) if active_fn else 0.0
        peak_mb = round(float(peak_fn()) / (1024 * 1024), 1) if peak_fn else 0.0
        cache_mb = round(float(cache_fn()) / (1024 * 1024), 1) if cache_fn else 0.0
        return active_mb, peak_mb, cache_mb
    except Exception:
        return 0.0, 0.0, 0.0


def _float_to_pcm16_bytes(samples: np.ndarray) -> bytes:
    """Convert mono float32 [-1, 1] numpy array to raw 16-bit little-endian PCM bytes."""
    mono = np.asarray(samples, dtype=np.float32)
    if mono.ndim > 1:
        mono = mono.mean(axis=-1)
    mono = np.nan_to_num(mono, nan=0.0, posinf=0.0, neginf=0.0)
    mono = np.clip(mono, -1.0, 1.0)
    return (mono * 32767.0).astype("<i2").tobytes()


def _encode_wav_bytes(samples: np.ndarray, sample_rate: int) -> bytes:
    """Encode mono float32 [-1, 1] numpy array as a complete 16-bit PCM WAV."""
    pcm_bytes = _float_to_pcm16_bytes(samples)
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm_bytes)
    return buf.getvalue()


def _build_streaming_wav_header(
    sample_rate: int,
    channels: int = 1,
    bits_per_sample: int = 16,
) -> bytes:
    """Build a 44-byte RIFF/WAVE header with unknown/streaming sizes (0xFFFFFFFF)."""
    byte_rate = sample_rate * channels * (bits_per_sample // 8)
    block_align = channels * (bits_per_sample // 8)
    return struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        0xFFFFFFFF,
        b"WAVE",
        b"fmt ",
        16,  # PCM format chunk size
        1,  # AudioFormat = 1 (PCM)
        channels,
        sample_rate,
        byte_rate,
        block_align,
        bits_per_sample,
        b"data",
        0xFFFFFFFF,
    )


def _resample_mono_float(samples: np.ndarray, src_sr: int, dst_sr: int) -> np.ndarray:
    """Resample mono float32 waveform to dst_sr using bounded polyphase filtering."""
    x = np.asarray(samples, dtype=np.float32)
    if x.size == 0 or src_sr <= 0 or dst_sr <= 0 or src_sr == dst_sr:
        return x
    g = math.gcd(int(src_sr), int(dst_sr))
    up = int(dst_sr) // g
    down = int(src_sr) // g
    if max(up, down) > 512:
        frac = Fraction(int(dst_sr), int(src_sr)).limit_denominator(256)
        up, down = frac.numerator, frac.denominator
    if 0 < up <= 512 and 0 < down <= 512:
        from scipy.signal import resample_poly

        return resample_poly(x, up, down).astype(np.float32)
    out_len = max(1, int(round(x.size * float(dst_sr) / float(src_sr))))
    idx = np.linspace(0.0, x.size - 1.0, num=out_len, dtype=np.float64)
    return np.interp(idx, np.arange(x.size, dtype=np.float64), x).astype(np.float32)


def _time_stretch_wsola(
    samples: np.ndarray,
    speed: float,
    sample_rate: int = OUTPUT_SAMPLE_RATE,
) -> np.ndarray:
    """Lightweight pure-NumPy pitch-preserving WSOLA time-scale modification.

    Changes speech rate by `speed` (e.g. 1.25 = 25% faster / shorter, 0.8 = slower / longer)
    without pitch distortion. Fast enough (<3ms/sec) for streaming 0.5s chunks.
    """
    x = np.asarray(samples, dtype=np.float32)
    if x.ndim > 1:
        x = x.mean(axis=-1)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
    spd = max(0.5, min(2.0, float(speed)))
    if abs(spd - 1.0) <= 0.02 or x.size < 128 or sample_rate <= 0:
        return x

    # 28ms even window (e.g. 672 samples @ 24kHz) with 50% Hann overlap (exact COLA)
    win_len = max(64, int(round(sample_rate * 0.028)) & ~1)
    if x.size < win_len + 16:
        win_len = max(32, (x.size // 4) * 2)
    if win_len < 32 or x.size <= win_len:
        return x

    hs = win_len // 2
    ha = float(hs) * spd
    delta = max(1, min(hs // 2, int(round(sample_rate * 0.008))))
    win = (0.5 * (1.0 - np.cos(2.0 * np.pi * np.arange(win_len, dtype=np.float32) / float(win_len)))).astype(
        np.float32
    )

    est_out = max(win_len, int(round(x.size / spd)) + win_len)
    out = np.zeros(est_out, dtype=np.float32)
    norm = np.zeros(est_out, dtype=np.float32)

    # Place first analysis frame
    out[:win_len] += x[:win_len] * win
    norm[:win_len] += win
    prev_in = 0
    max_in = x.size - win_len
    last_out_end = win_len

    k = 1
    while True:
        ideal_in = int(round(k * ha))
        if ideal_in > max_in:
            break
        out_pos = k * hs
        if out_pos + win_len > out.size:
            pad_n = out_pos + win_len - out.size + win_len
            out = np.pad(out, (0, pad_n))
            norm = np.pad(norm, (0, pad_n))

        ref_start = prev_in + hs
        ref_end = ref_start + hs
        if ref_end <= x.size:
            ref = x[ref_start:ref_end]
            s_min = max(0, ideal_in - delta)
            s_max = min(max_in, ideal_in + delta)
            if s_max > s_min:
                search = x[s_min : s_max + hs]
                corr = np.correlate(search, ref, mode="valid")
                # Normalize by local RMS to prefer phase alignment over sheer amplitude
                sq = search * search
                csum = np.empty(sq.size + 1, dtype=np.float32)
                csum[0] = 0.0
                np.cumsum(sq, out=csum[1:])
                cand_energy = np.maximum(csum[hs:] - csum[:-hs], 1e-8)
                scores = corr / np.sqrt(cand_energy)
                best_in = s_min + int(np.argmax(scores))
            else:
                best_in = s_min
        else:
            best_in = ideal_in

        out[out_pos : out_pos + win_len] += x[best_in : best_in + win_len] * win
        norm[out_pos : out_pos + win_len] += win
        prev_in = best_in
        last_out_end = out_pos + win_len
        k += 1

    target_len = max(1, min(last_out_end, int(round(x.size / spd))))
    y = out[:target_len]
    w_sum = norm[:target_len]
    nz = w_sum > 1e-4
    y[nz] /= w_sum[nz]
    return np.clip(y, -1.0, 1.0).astype(np.float32)


class _StreamingTimeStretcher:
    """Stateful chunked wrapper around WSOLA with smooth cross-faded chunk boundaries."""

    def __init__(self, speed: float, sample_rate: int = OUTPUT_SAMPLE_RATE) -> None:
        self.speed = max(0.5, min(2.0, float(speed)))
        self.sample_rate = int(sample_rate)
        self.active = abs(self.speed - 1.0) > 0.02
        self._fade_len = max(16, int(round(self.sample_rate * 0.008)))
        self._carry: np.ndarray | None = None

    def process(self, chunk: np.ndarray, sample_rate: int | None = None) -> np.ndarray:
        x = np.asarray(chunk, dtype=np.float32)
        if not self.active or x.size == 0:
            return x
        sr = int(sample_rate or self.sample_rate)
        if sr != self.sample_rate:
            self.sample_rate = sr
            self._fade_len = max(16, int(round(sr * 0.008)))

        stretched = _time_stretch_wsola(x, self.speed, sample_rate=sr)
        if stretched.size == 0:
            return stretched

        if self._carry is not None and self._carry.size > 0:
            ov = min(self._carry.size, stretched.size)
            if ov > 1:
                ramp = np.linspace(0.0, 1.0, ov, dtype=np.float32)
                stretched = stretched.copy()
                stretched[:ov] = self._carry[-ov:] * (1.0 - ramp) + stretched[:ov] * ramp
            self._carry = None

        if stretched.size > self._fade_len * 2:
            self._carry = stretched[-self._fade_len :].copy()
            return stretched[: -self._fade_len]
        return stretched

    def flush(self) -> np.ndarray:
        if self._carry is not None and self._carry.size > 0:
            rem = self._carry
            self._carry = None
            return rem
        return np.zeros(0, dtype=np.float32)


def _soft_limit_chunk(
    samples: np.ndarray,
    sample_rate: int,
    gain_db: float = 0.0,
    apply_fade_in: bool = False,
) -> np.ndarray:
    """Lightweight per-chunk conditioning for low-latency streaming output."""
    x = np.asarray(samples, dtype=np.float32)
    if x.ndim > 1:
        x = x.mean(axis=-1)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
    if x.size == 0:
        return x

    if abs(gain_db) > 0.05:
        x = x * float(10.0 ** (gain_db / 20.0))

    knee = 0.85
    headroom = 0.10
    over = np.abs(x) > knee
    if np.any(over):
        mag = np.abs(x[over])
        limited = knee + headroom * np.tanh((mag - knee) / headroom)
        x = x.copy()
        x[over] = np.sign(x[over]) * limited

    if apply_fade_in:
        fade_in = min(int(sample_rate * 0.005), x.size // 4)
        if fade_in > 1:
            x = x.copy()
            x[:fade_in] *= 0.5 * (1.0 - np.cos(np.linspace(0.0, np.pi, fade_in, dtype=np.float32)))

    return np.clip(x, -1.0, 1.0).astype(np.float32)


def _compress_long_pauses(
    x: np.ndarray,
    sample_rate: int,
    max_pause_sec: float = 0.28,
    keep_pause_sec: float = 0.16,
) -> np.ndarray:
    """Shorten unnaturally long silent gaps (e.g. >280ms) while preserving natural breath cadence."""
    win = max(1, int(sample_rate * 0.02))
    if x.size < win * 4:
        return x
    peak = float(np.max(np.abs(x)))
    if peak <= 1e-4:
        return x

    thresh = max(peak * 0.008, 0.0025)
    n_blocks = x.size // win
    blocks = x[: n_blocks * win].reshape(n_blocks, win)
    silent = np.max(np.abs(blocks), axis=1) < thresh

    max_blocks = max(1, int(round(max_pause_sec / 0.02)))
    keep_blocks = max(1, int(round(keep_pause_sec / 0.02)))
    fade_len = min(int(sample_rate * 0.012), win)

    out_chunks: list[np.ndarray] = []
    idx = 0
    while idx < n_blocks:
        if not silent[idx]:
            end = idx + 1
            while end < n_blocks and not silent[end]:
                end += 1
            out_chunks.append(x[idx * win : end * win])
            idx = end
        else:
            end = idx + 1
            while end < n_blocks and silent[end]:
                end += 1
            run_len = end - idx
            if run_len > max_blocks and idx > 0 and end < n_blocks:
                half = keep_blocks // 2
                left = x[idx * win : (idx + half) * win].copy()
                right = x[(end - (keep_blocks - half)) * win : end * win].copy()
                if fade_len > 1 and left.size >= fade_len and right.size >= fade_len:
                    left[-fade_len:] *= np.linspace(1.0, 0.0, fade_len, dtype=np.float32)
                    right[:fade_len] *= np.linspace(0.0, 1.0, fade_len, dtype=np.float32)
                out_chunks.append(left)
                out_chunks.append(right)
            else:
                out_chunks.append(x[idx * win : end * win])
            idx = end

    rem = x[n_blocks * win :]
    if rem.size > 0:
        out_chunks.append(rem)
    return np.concatenate(out_chunks) if out_chunks else x


def _polish_waveform(
    samples: np.ndarray,
    sample_rate: int,
    gain_db: float = 0.0,
) -> np.ndarray:
    """Trim dead silence, apply anti-pop fades, and normalize loudness transparently."""
    if samples.size == 0:
        return np.zeros(int(sample_rate * 0.1), dtype=np.float32)

    x = np.asarray(samples, dtype=np.float32)
    if x.ndim > 1:
        x = x.mean(axis=-1)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)

    # Trim excessive leading/trailing silence while keeping natural breath padding
    peak = float(np.max(np.abs(x)))
    if peak > 1e-4:
        thresh = max(peak * 0.012, 0.004)
        active = np.flatnonzero(np.abs(x) > thresh)
        if active.size > 0:
            pad_start = int(sample_rate * 0.025)
            pad_end = int(sample_rate * 0.055)
            start = max(0, int(active[0]) - pad_start)
            end = min(x.size, int(active[-1]) + pad_end)
            x = x[start:end].copy()

    x = _compress_long_pauses(x, sample_rate)

    # Target RMS normalization over active frames so pauses don't skew loudness
    active_samples = x[np.abs(x) > 0.005]
    rms_src = active_samples if active_samples.size >= int(sample_rate * 0.05) else x
    rms = float(np.sqrt(np.mean(rms_src * rms_src)) + 1e-8)
    target_rms = 0.145 * (10.0 ** (gain_db / 20.0))
    scale = min(target_rms / rms, 0.88 / max(float(np.max(np.abs(x))), 1e-6))
    x = x * scale

    # Transparent soft-knee peak limiter ONLY above 0.82
    knee = 0.82
    headroom = 0.10
    over = np.abs(x) > knee
    if np.any(over):
        mag = np.abs(x[over])
        limited = knee + headroom * np.tanh((mag - knee) / headroom)
        x[over] = np.sign(x[over]) * limited

    # Cosine fade-in (8ms) and fade-out (18ms) to eliminate clicks/pops
    fade_in = min(int(sample_rate * 0.008), x.size // 4)
    fade_out = min(int(sample_rate * 0.018), x.size // 3)
    if fade_in > 1:
        ramp = 0.5 * (1.0 - np.cos(np.linspace(0.0, np.pi, fade_in, dtype=np.float32)))
        x[:fade_in] *= ramp
    if fade_out > 1:
        ramp = 0.5 * (1.0 + np.cos(np.linspace(0.0, np.pi, fade_out, dtype=np.float32)))
        x[-fade_out:] *= ramp

    return x.astype(np.float32)


def _make_highpass_biquad(cutoff_hz: float, sr: int, q: float = 0.707) -> tuple[np.ndarray, np.ndarray]:
    """Audio EQ Cookbook 2nd-order Butterworth high-pass biquad filter coefficients (b, a)."""
    nyquist = max(1.0, float(sr) * 0.5)
    fc = max(10.0, min(float(cutoff_hz), nyquist * 0.95))
    q_safe = max(0.1, float(q))
    w0 = 2.0 * math.pi * fc / float(sr)
    cos_w0 = math.cos(w0)
    alpha = math.sin(w0) / (2.0 * q_safe)
    b0 = (1.0 + cos_w0) * 0.5
    b1 = -(1.0 + cos_w0)
    b2 = (1.0 + cos_w0) * 0.5
    a0 = 1.0 + alpha
    a1 = -2.0 * cos_w0
    a2 = 1.0 - alpha
    b = np.array([b0 / a0, b1 / a0, b2 / a0], dtype=np.float64)
    a = np.array([1.0, a1 / a0, a2 / a0], dtype=np.float64)
    return b, a


def _make_peaking_biquad(fc: float, sr: int, gain_db: float, q: float = 1.4) -> tuple[np.ndarray, np.ndarray]:
    """Audio EQ Cookbook peaking biquad filter coefficients (b, a)."""
    A = 10.0 ** (gain_db / 40.0)
    w0 = 2.0 * math.pi * fc / float(sr)
    alpha = math.sin(w0) / (2.0 * q)
    cos_w0 = math.cos(w0)
    b0 = 1.0 + alpha * A
    b1 = -2.0 * cos_w0
    b2 = 1.0 - alpha * A
    a0 = 1.0 + alpha / A
    a1 = -2.0 * cos_w0
    a2 = 1.0 - alpha / A
    b = np.array([b0 / a0, b1 / a0, b2 / a0], dtype=np.float64)
    a = np.array([1.0, a1 / a0, a2 / a0], dtype=np.float64)
    return b, a


def _make_highshelf_biquad(fc: float, sr: int, gain_db: float, slope: float = 0.9) -> tuple[np.ndarray, np.ndarray]:
    """Audio EQ Cookbook high-shelf biquad filter coefficients (b, a)."""
    A = 10.0 ** (gain_db / 40.0)
    w0 = 2.0 * math.pi * fc / float(sr)
    cos_w0 = math.cos(w0)
    sin_w0 = math.sin(w0)
    alpha = (sin_w0 / 2.0) * math.sqrt(max(1e-4, (A + 1.0 / A) * (1.0 / slope - 1.0) + 2.0))
    two_sqrtA_alpha = 2.0 * math.sqrt(A) * alpha
    b0 = A * ((A + 1.0) + (A - 1.0) * cos_w0 + two_sqrtA_alpha)
    b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cos_w0)
    b2 = A * ((A + 1.0) + (A - 1.0) * cos_w0 - two_sqrtA_alpha)
    a0 = (A + 1.0) - (A - 1.0) * cos_w0 + two_sqrtA_alpha
    a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cos_w0)
    a2 = (A + 1.0) - (A - 1.0) * cos_w0 - two_sqrtA_alpha
    b = np.array([b0 / a0, b1 / a0, b2 / a0], dtype=np.float64)
    a = np.array([1.0, a1 / a0, a2 / a0], dtype=np.float64)
    return b, a


_CHARACTER_DSP_PRESETS: dict[str, tuple[float, list[tuple[Any, ...]]]] = {
    # Warm goofy Crayon Shin-chan style cartoon nasal EQ:
    # - Focused cheek/low-mid warmth (+1.8 dB @ 260 Hz, Q=1.10) without boosting 110-180 Hz male chest boom
    # - Round muffled nasal resonance (+1.8 dB @ 560 Hz) for classic stuffed-nose cartoon feel
    # - Soften piercing upper-mid sharpness (-2.0 dB @ 2550 Hz)
    # - Gentle high-shelf roll-off (-3.5 dB > 3600 Hz) to remove shrillness while keeping articulation crisp
    "shinchan_nasal": (
        0.94,
        [
            ("peaking", 260.0, 1.8, 1.10),
            ("peaking", 560.0, 1.8, 1.30),
            ("peaking", 2550.0, -2.0, 1.10),
            ("highshelf", 3600.0, -3.5, 0.9),
        ],
    ),
    "female_hanpi_nasal": (
        0.94,
        [
            ("peaking", 260.0, 1.8, 1.10),
            ("peaking", 560.0, 1.8, 1.30),
            ("peaking", 2550.0, -2.0, 1.10),
            ("highshelf", 3600.0, -3.5, 0.9),
        ],
    ),
    # Light tactical headset / walkie-talkie presence for claw_bro (openclaw-lobster)
    "radio_claw": (
        0.94,
        [
            ("highpass", 180.0, 0.707),
            ("peaking", 1650.0, 2.2, 1.3),
            ("peaking", 3100.0, 1.4, 1.5),
            ("highshelf", 5800.0, -2.5, 0.9),
        ],
    ),
    # Warm resonant zen broadcast baritone for capy_zen (capy-monk)
    "warm_zen_baritone": (
        0.94,
        [
            ("peaking", 210.0, 1.8, 1.0),
            ("peaking", 3400.0, -1.5, 1.2),
            ("highshelf", 5500.0, -2.0, 0.9),
        ],
    ),
    # Sincere stage lavalier mic warmth
    "keynote_warm_mic": (
        0.94,
        [
            ("highpass", 120.0, 0.707),
            ("peaking", 1200.0, 1.6, 1.1),
            ("peaking", 3200.0, 1.2, 1.4),
            ("highshelf", 7000.0, -1.5, 0.9),
        ],
    ),
    # Deep commanding keynote stage baritone for rtx_boss (rtx-5090-oven)
    "boss_stage_baritone": (
        0.92,
        [
            ("peaking", 145.0, 2.2, 1.0),
            ("peaking", 500.0, -1.5, 1.2),
            ("peaking", 2400.0, 1.8, 1.3),
        ],
    ),
    # Retro compact CRT chassis speaker bandpass contour for mac_8bit (retro-mac-bot)
    "mac_8bit_crt": (
        0.92,
        [
            ("highpass", 320.0, 0.707),
            ("peaking", 1450.0, 2.4, 1.4),
            ("peaking", 2800.0, 1.5, 1.6),
            ("highshelf", 4600.0, -4.0, 0.9),
        ],
    ),
}


def _build_character_dsp_filters(
    preset: str,
    sample_rate: int,
    initial_sample: float,
) -> tuple[float, list[list[Any]]] | None:
    spec = _CHARACTER_DSP_PRESETS.get(preset)
    if spec is None or sample_rate <= 0:
        return None
    from scipy import signal as sp_signal

    out_gain, bands = spec
    filters: list[list[Any]] = []
    for band in bands:
        kind = band[0]
        if kind == "highpass":
            b, a = _make_highpass_biquad(band[1], sample_rate, q=band[2])
        elif kind == "peaking":
            b, a = _make_peaking_biquad(band[1], sample_rate, gain_db=band[2], q=band[3])
        elif kind == "highshelf":
            b, a = _make_highshelf_biquad(band[1], sample_rate, gain_db=band[2], slope=band[3])
        else:
            continue
        filters.append([b, a, sp_signal.lfilter_zi(b, a) * float(initial_sample)])
    return out_gain, filters


def apply_voice_character_dsp(
    samples: np.ndarray,
    sample_rate: int,
    voice_cfg: dict[str, Any],
    dsp_state: dict[str, Any] | None = None,
) -> np.ndarray:
    """Applies optional character-defining vocal tract / mic / speaker EQ shaping."""
    x = np.asarray(samples, dtype=np.float32)
    if x.size == 0 or sample_rate <= 0 or not isinstance(voice_cfg, dict):
        return x

    preset = str(voice_cfg.get("characterDsp", "")).strip()
    if not preset or preset not in _CHARACTER_DSP_PRESETS:
        return x

    from scipy import signal as sp_signal

    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
    state_key = (preset, int(sample_rate))
    if (
        dsp_state is not None
        and dsp_state.get("key") == state_key
        and "filters" in dsp_state
        and "out_gain" in dsp_state
    ):
        out_gain = float(dsp_state["out_gain"])
        filters = dsp_state["filters"]
    else:
        built = _build_character_dsp_filters(preset, int(sample_rate), float(x[0]))
        if built is None:
            return x
        out_gain, filters = built
        if dsp_state is not None:
            dsp_state["key"] = state_key
            dsp_state["out_gain"] = out_gain
            dsp_state["filters"] = filters

    y = x.astype(np.float64)
    for filt in filters:
        y, filt[2] = sp_signal.lfilter(filt[0], filt[1], y, zi=filt[2])
    y = np.nan_to_num(y * out_gain, nan=0.0, posinf=0.0, neginf=0.0)
    return np.clip(y, -1.0, 1.0).astype(np.float32)


_HAS_CJK_RE = re.compile(r"[\u4e00-\u9fff]")


def resolve_mlx_sampling(voice_cfg: dict[str, Any], text: str) -> dict[str, Any]:
    """Resolve per-voice MLX VoiceDesign sampling & language settings with safe defaults."""
    raw = voice_cfg.get("mlxSampling")
    cfg = raw if isinstance(raw, dict) else {}
    lang = str(cfg.get("language", "auto")).strip().lower() or "auto"
    if lang == "chinese" and not _HAS_CJK_RE.search(text):
        lang = "auto"
    return {
        "language": lang,
        "temperature": float(cfg.get("temperature", MLX_TEMPERATURE)),
        "top_p": float(cfg.get("topP", MLX_TOP_P)),
        "top_k": int(cfg.get("topK", MLX_TOP_K)),
        "repetition_penalty": float(cfg.get("repetitionPenalty", MLX_REPETITION_PENALTY)),
    }


def build_voice_design_instruct(
    voice_cfg: dict[str, Any],
    emotion_cfg: dict[str, Any],
    speed: float = 1.0,
) -> str:
    """Build emotion-decoupled VoiceDesign prompt locking fixed voice base separately from delivery."""
    voice_base = str(
        voice_cfg.get("instruct")
        or voice_cfg.get("mlxCosyvoice", {}).get("instruct")
        or "18岁清甜软萌的二次元年轻少女声线，自然流畅可爱。"
    ).strip().rstrip("。.")
    delivery_lock = str(voice_cfg.get("characterDeliveryLock", "")).strip().rstrip("。.")
    if delivery_lock:
        return f"固定音色基底：{voice_base}。{delivery_lock}。"

    emotion_style = str(
        emotion_cfg.get("emotionStyle")
        or emotion_cfg.get("cosyvoiceInstruct")
        or "情绪平稳自然、神态轻松亲切。"
    ).strip().rstrip("。.")

    parts = [
        f"固定音色基底：{voice_base}。",
        "请严格保持以上声线的年龄感、音域与音质不变，不要因情绪变化而拉尖或改变本色。",
        f"当前情绪演绎：{emotion_style}。",
    ]
    if speed >= 1.18:
        parts.append("语速略微加快，节奏更紧凑。")
    elif speed <= 0.84:
        parts.append("语速略微放缓，吐字更舒缓。")
    return "".join(parts)


# ---------------------------------------------------------------------------
# Pluggable TTS Backends
# ---------------------------------------------------------------------------


class SynthesisCancelledError(Exception):
    """Raised when an in-flight or queued TTS request is superseded by barge-in/cancel."""


CancelCheck = Callable[[], bool]


class BaseTTSBackend(ABC):
    name: str = "base"

    def __init__(self, models_dir: Path, num_threads: int = 4) -> None:
        self.models_dir = models_dir
        self.num_threads = num_threads
        self.loaded = False

    @abstractmethod
    def is_available(self) -> bool:
        """Return True if dependencies & model weights are present locally."""

    @abstractmethod
    def load(self) -> None:
        """Load model weights into memory."""

    def unload(self) -> None:
        """Release model weights and reclaim memory."""
        self.loaded = False

    @abstractmethod
    def synthesize(
        self,
        text: str,
        voice_cfg: dict[str, Any],
        emotion_cfg: dict[str, Any],
        speed: float,
        is_cancelled: CancelCheck | None = None,
    ) -> tuple[np.ndarray, int]:
        """Synthesize text into polished mono float32 samples + sample rate."""

    def synthesize_stream(
        self,
        text: str,
        voice_cfg: dict[str, Any],
        emotion_cfg: dict[str, Any],
        speed: float,
        is_cancelled: CancelCheck | None = None,
    ) -> Iterator[tuple[np.ndarray, int]]:
        """Yield mono float32 audio chunks + sample rate. Non-streaming backends yield in slices."""
        samples, sr = self.synthesize(
            text=text,
            voice_cfg=voice_cfg,
            emotion_cfg=emotion_cfg,
            speed=speed,
            is_cancelled=is_cancelled,
        )
        chunk_len = max(1, int(sr * 0.5))
        for start in range(0, samples.size, chunk_len):
            if is_cancelled and is_cancelled():
                raise SynthesisCancelledError("cancelled during stream emission")
            yield samples[start : start + chunk_len], sr


class KokoroSherpaBackend(BaseTTSBackend):
    """Clean local CPU fallback via sherpa-onnx Kokoro v1.1 (no metallic pitch-shifting)."""

    name = "kokoro"

    def __init__(self, models_dir: Path, num_threads: int = 4) -> None:
        super().__init__(models_dir, num_threads=num_threads)
        self._tts: Any = None
        self._model_dir: Path | None = None
        self._lock = threading.Lock()

    def _find_model_dir(self) -> Path | None:
        candidates = [
            self.models_dir / "kokoro-multi-lang-v1_1",
            self.models_dir / "kokoro-int8-multi-lang-v1_1",
        ]
        if self.models_dir.exists():
            for child in sorted(self.models_dir.iterdir()):
                if child.is_dir() and "kokoro" in child.name.lower() and child not in candidates:
                    candidates.append(child)

        for cand in candidates:
            if not cand.is_dir():
                continue
            has_model = (cand / "model.onnx").is_file() or (cand / "model.int8.onnx").is_file()
            has_voices = (cand / "voices.bin").is_file()
            has_tokens = (cand / "tokens.txt").is_file()
            if has_model and has_voices and has_tokens:
                return cand
        return None

    def is_available(self) -> bool:
        if not _has_python_module("sherpa_onnx"):
            return False
        return self._find_model_dir() is not None

    def load(self) -> None:
        import sherpa_onnx

        model_dir = self._find_model_dir()
        if model_dir is None:
            raise RuntimeError(
                f"Kokoro v1.1 model not found under {self.models_dir}. "
                "Run voice-engine/setup.sh --download-model to install it."
            )

        model_file = (
            model_dir / "model.onnx"
            if (model_dir / "model.onnx").is_file()
            else model_dir / "model.int8.onnx"
        )
        lexicons = [
            str(p)
            for p in (model_dir / "lexicon-us-en.txt", model_dir / "lexicon-zh.txt")
            if p.is_file()
        ]
        data_dir = model_dir / "espeak-ng-data"
        dict_dir = model_dir / "dict"
        fst_files = [
            str(model_dir / fname)
            for fname in ("phone-zh.fst", "date-zh.fst", "number-zh.fst")
            if (model_dir / fname).is_file()
        ]

        major_ver = 0
        try:
            major_ver = int(str(getattr(sherpa_onnx, "__version__", "0")).split(".")[0])
        except ValueError:
            major_ver = 0

        kokoro_kwargs: dict[str, Any] = {
            "model": str(model_file),
            "voices": str(model_dir / "voices.bin"),
            "tokens": str(model_dir / "tokens.txt"),
            "lexicon": ",".join(lexicons),
            "length_scale": 1.0,
        }
        if major_ver < 2:
            if data_dir.is_dir():
                kokoro_kwargs["data_dir"] = str(data_dir)
            if dict_dir.is_dir():
                kokoro_kwargs["dict_dir"] = str(dict_dir)

        try:
            kokoro_cfg = sherpa_onnx.OfflineTtsKokoroModelConfig(**kokoro_kwargs)
        except TypeError:
            kokoro_kwargs.pop("dict_dir", None)
            kokoro_cfg = sherpa_onnx.OfflineTtsKokoroModelConfig(**kokoro_kwargs)

        tts_cfg = sherpa_onnx.OfflineTtsConfig(
            model=sherpa_onnx.OfflineTtsModelConfig(
                kokoro=kokoro_cfg,
                num_threads=self.num_threads,
                debug=False,
                provider="cpu",
            ),
            rule_fsts=",".join(fst_files),
            max_num_sentences=1,
        )
        if not tts_cfg.validate():
            raise RuntimeError(f"Invalid sherpa-onnx Kokoro config for {model_dir}")

        t0 = time.perf_counter()
        self._tts = sherpa_onnx.OfflineTts(tts_cfg)
        self._model_dir = model_dir
        self.loaded = True
        elapsed_ms = (time.perf_counter() - t0) * 1000
        logger.info(
            "Loaded Kokoro fallback TTS (%s) with %d speakers @ %dHz in %.0fms",
            model_dir.name,
            self._tts.num_speakers,
            self._tts.sample_rate,
            elapsed_ms,
        )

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
        base_speed = float(k_cfg.get("baseSpeed", 1.0))
        emo_speed = float(emotion_cfg.get("speedScale", 1.0))
        # Keep fallback speed natural (never drag to slow-motion)
        eff_speed = max(0.84, min(1.35, base_speed * emo_speed * speed))

        with self._lock:
            if is_cancelled and is_cancelled():
                raise SynthesisCancelledError("cancelled waiting for kokoro lock")
            if not self.loaded or self._tts is None:
                raise RuntimeError("Kokoro backend not loaded")
            sid = req_sid if 0 <= req_sid < self._tts.num_speakers else 3
            audio = self._tts.generate(text, sid=sid, speed=eff_speed)

        samples = np.asarray(audio.samples, dtype=np.float32)
        sr = int(audio.sample_rate)
        samples = apply_voice_character_dsp(samples, sr, voice_cfg)
        gain_db = float(emotion_cfg.get("gainDb", 0.0))
        # No ffmpeg asetrate pitch-shifting: keep fallback audio clean and artifact-free.
        return _polish_waveform(samples, sr, gain_db=gain_db), sr


class MlxQwenVoiceDesignBackend(BaseTTSBackend):
    """Primary Apple Silicon MLX backend for Qwen3-TTS (prefers Base ICL voice-clone lock, falls back to VoiceDesign)."""

    name = "mlx"
    MAX_REF_AUDIO_CACHE_SIZE = 4

    def __init__(
        self,
        models_dir: Path,
        num_threads: int = 4,
        metal_lock: threading.Lock | None = None,
    ) -> None:
        super().__init__(models_dir, num_threads=num_threads)
        self._model: Any = None
        self._model_id: str | None = None
        self._lock = metal_lock or METAL_LOCK
        self._ref_audio_cache: OrderedDict[tuple[str, int], Any] = OrderedDict()
        self._ref_audio_cache_max: int = self.MAX_REF_AUDIO_CACHE_SIZE
        self._fallback_switched_to_vd: bool = False

    def _has_complete_model_dir(self, local_dir: Path) -> bool:
        if not local_dir.is_dir():
            return False
        has_cfg = (local_dir / "config.json").is_file()
        has_weights = (local_dir / "model.safetensors").is_file() or any(
            local_dir.glob("model-*.safetensors")
        )
        return has_cfg and has_weights

    def _has_voice_refs(self) -> bool:
        candidates = [BASE_DIR / "refs"]
        data_dir = _resolve_voice_data_dir()
        if data_dir is not None:
            candidates.insert(0, data_dir / "refs")
        return any(d.is_dir() and any(d.glob("*.wav")) for d in candidates)

    def _resolve_base_model_path(self) -> str | None:
        base_dir = self.models_dir / "qwen3-tts-base"
        if self._has_complete_model_dir(base_dir):
            return str(base_dir)
        return None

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
        # Prefer Base voice-cloning model when complete weights + locked refs exist so every
        # voice pack speaks with 100% consistent single-speaker identity across all utterances.
        base_path = self._resolve_base_model_path()
        if base_path and self._has_voice_refs():
            return base_path
        return self._resolve_voice_design_model_path()

    def _swap_model_locked(self, model_ref: str, *, switched_to_vd: bool) -> None:
        """Swap between Base and VoiceDesign weights cleanly under self._lock without doubling Metal RAM."""
        _configure_tqdm_lock()
        from mlx_audio.tts.utils import load_model

        before_active, _, before_cache = _get_metal_memory_mb(mlx_active=self.loaded)
        self._model = None
        self._ref_audio_cache.clear()
        gc.collect()
        _synchronize_mlx()
        _clear_mlx_cache()
        after_active, _, after_cache = _get_metal_memory_mb(mlx_active=True)
        logger.info(
            "Swapping MLX TTS model to %s (released metalActiveMb=%.1f->%.1f, metalCacheMb=%.1f->%.1f)",
            model_ref,
            before_active,
            after_active,
            before_cache,
            after_cache,
        )
        _configure_mlx_limits()
        self._model = load_model(model_ref)
        self._model_id = model_ref
        self._fallback_switched_to_vd = switched_to_vd
        self.loaded = True

    def is_available(self) -> bool:
        if self._resolve_model_path() is None:
            return False
        return _has_python_module("mlx_audio")

    def load(self) -> None:
        model_ref = self._resolve_model_path()
        if not model_ref:
            raise RuntimeError(
                "MLX TTS model not configured. Set AGY_PET_MLX_MODEL or populate models/qwen3-tts-voicedesign/."
            )
        _configure_tqdm_lock()
        from mlx_audio.tts.utils import load_model

        t0 = time.perf_counter()
        with self._lock:
            cache_limit_mb = _configure_mlx_limits()
            self._model = load_model(model_ref)
            self._model_id = model_ref
            self.loaded = True
            active_mb, peak_mb, cache_mb = _get_metal_memory_mb(mlx_active=True)
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        logger.info(
            "Loaded MLX-Audio backend from %s in %.0fms (metal active=%.1fMB, cache=%.1fMB, peak=%.1fMB, cacheLimit=%dMB)",
            model_ref,
            elapsed_ms,
            active_mb,
            cache_mb,
            peak_mb,
            cache_limit_mb,
        )

    def unload(self) -> None:
        with self._lock:
            had_state = (
                self._model is not None
                or bool(self._ref_audio_cache)
                or self.loaded
            )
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
            logger.info(
                "Unloaded MLX TTS backend (metalActiveMb=%.1f->%.1f, metalCacheMb=%.1f->%.1f)",
                before_active,
                after_active,
                before_cache,
                after_cache,
            )

    def _is_voice_design_model(self) -> bool:
        model_type = str(
            getattr(getattr(self._model, "config", None), "tts_model_type", "")
        ).lower()
        return hasattr(self._model, "generate_voice_design") and (
            model_type == "voice_design"
            or "voicedesign" in (self._model_id or "").lower()
        )

    def _is_base_clone_model(self) -> bool:
        model_type = str(
            getattr(getattr(self._model, "config", None), "tts_model_type", "")
        ).lower()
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
            # Drop stale mtime entries for the same file path so edits don't occupy extra slots.
            stale_keys = [
                k for k in list(self._ref_audio_cache.keys())
                if isinstance(k, tuple) and len(k) >= 1 and k[0] == resolved_str
            ]
            for sk in stale_keys:
                self._ref_audio_cache.pop(sk, None)
            while len(self._ref_audio_cache) >= self._ref_audio_cache_max:
                self._ref_audio_cache.popitem(last=False)
            self._ref_audio_cache[key] = arr
        return arr

    def synthesize_stream(
        self,
        text: str,
        voice_cfg: dict[str, Any],
        emotion_cfg: dict[str, Any],
        speed: float,
        is_cancelled: CancelCheck | None = None,
    ) -> Iterator[tuple[np.ndarray, int]]:
        """Stream 0.5s audio chunks with single-speaker ICL lock (Base) or fixed-seed VoiceDesign."""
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
        ref_path: Path | None = None
        if ref_rel:
            data_dir = _resolve_voice_data_dir()
            if os.path.isabs(ref_rel):
                candidate = Path(ref_rel)
            elif (BASE_DIR / ref_rel).is_file():
                # Prefer bundled ref alongside voices.json so refAudio and refText always stay
                # version-locked (prevents stale voice-data/refs/<id>.wav from causing ICL gibberish).
                candidate = BASE_DIR / ref_rel
            elif data_dir is not None and (data_dir / ref_rel).is_file():
                candidate = data_dir / ref_rel
            else:
                candidate = BASE_DIR / ref_rel
            try:
                resolved = candidate.resolve()
                allowed_roots = [
                    (BASE_DIR / "refs").resolve(),
                    _custom_voices_dir(),
                ]
                if data_dir is not None:
                    allowed_roots.append((data_dir / "refs").resolve())
                if any(
                    resolved == root or root in resolved.parents
                    for root in allowed_roots
                ):
                    ref_path = resolved
            except Exception:
                ref_path = None
        with self._lock:
            if is_cancelled and is_cancelled():
                raise SynthesisCancelledError("cancelled while waiting for lock")
            if not self.loaded or self._model is None:
                raise RuntimeError("MLX backend not loaded")

            is_voice_design = self._is_voice_design_model()
            is_base_clone = (not is_voice_design) and self._is_base_clone_model()
            has_ref_file = bool(ref_path and ref_path.is_file())

            # If we previously swapped to VoiceDesign for a voice lacking refs/<id>.wav,
            # restore Base ICL automatically once synthesizing a voice with a valid ref file.
            if self._fallback_switched_to_vd and has_ref_file:
                base_path = self._resolve_base_model_path()
                if base_path:
                    try:
                        logger.info(
                            "Restoring Qwen3-TTS Base model for voice '%s' with ref '%s'",
                            voice_cfg.get("id", "unknown"),
                            ref_path,
                        )
                        self._swap_model_locked(base_path, switched_to_vd=False)
                        is_voice_design = self._is_voice_design_model()
                        is_base_clone = (not is_voice_design) and self._is_base_clone_model()
                    except Exception as exc:
                        logger.warning("Failed to restore Base model (continuing on current model): %s", exc)

            # Reference WAV has not been recorded/built yet for this voice: swap to VoiceDesign
            # BEFORE deferring mx.clear_cache so _swap_model_locked performs a full cache flush.
            if is_base_clone and not has_ref_file:
                logger.warning(
                    "Reference audio '%s' missing for voice '%s'; falling back smoothly from Base ICL",
                    ref_rel or "<unset>",
                    voice_cfg.get("id", "unknown"),
                )
                vd_path = self._resolve_voice_design_model_path()
                if vd_path:
                    self._swap_model_locked(vd_path, switched_to_vd=True)
                    is_voice_design = self._is_voice_design_model()
                    is_base_clone = (not is_voice_design) and self._is_base_clone_model()

            # Re-apply TTS MLX cache limit in case STT reloaded and lowered it to 64MB.
            tts_cache_limit_mb = _configure_mlx_limits()

            # Lock RNG seed per voice to stabilize voiceprint across sentences
            mx.random.seed(voice_seed)
            synth_mode = (
                "voice_design"
                if is_voice_design
                else ("base_icl" if (is_base_clone and has_ref_file and ref_path is not None) else "base_no_ref")
            )
            logger.info(
                "MLX TTS start: voice=%s mode=%s lang=%s temp=%.2f max_tokens=%d ref=%s text=%r",
                voice_cfg.get("id", "unknown"),
                synth_mode,
                sampling["language"],
                float(sampling["temperature"]),
                int(max_tokens),
                ref_path.name if ref_path is not None else "",
                text[:120],
            )
            gen: Any = None
            # Defer mlx_audio's internal unconditional mx.clear_cache() at end-of-generation
            # while holding self._lock (METAL_LOCK) so consecutive clauses reuse Metal buffers;
            # finally: restores mx.clear_cache and conditionally clears if cache > tts_cache_limit_mb.
            orig_clear_cache = getattr(mx, "clear_cache", None)
            patched_clear_cache = False
            if callable(orig_clear_cache):
                try:
                    mx.clear_cache = lambda: None  # type: ignore[assignment]
                    patched_clear_cache = True
                except (AttributeError, TypeError):
                    patched_clear_cache = False
            try:
                if is_voice_design:
                    gen = self._model.generate_voice_design(
                        text=text,
                        instruct=instruct,
                        language=sampling["language"],
                        temperature=sampling["temperature"],
                        top_p=sampling["top_p"],
                        top_k=sampling["top_k"],
                        repetition_penalty=sampling["repetition_penalty"],
                        max_tokens=max_tokens,
                        stream=True,
                        streaming_interval=MLX_STREAMING_INTERVAL_SEC,
                    )
                elif is_base_clone and has_ref_file and ref_path is not None:
                    ref_mx = self._load_ref_audio_mx(ref_path)
                    kwargs: dict[str, Any] = {
                        "text": text,
                        "lang_code": sampling["language"],
                        "ref_audio": ref_mx,
                        "temperature": min(sampling["temperature"], 0.60),
                        "top_p": sampling["top_p"],
                        "top_k": sampling["top_k"],
                        "repetition_penalty": max(sampling["repetition_penalty"], 1.15),
                        "max_tokens": max_tokens,
                        "stream": True,
                        "streaming_interval": MLX_STREAMING_INTERVAL_SEC,
                    }
                    if ref_text:
                        kwargs["ref_text"] = ref_text
                    # Base ICL voice-cloning rejects `instruct`/`voice`; speaker identity is locked via ref_audio+ref_text.
                    gen = self._model.generate(**kwargs)
                elif is_base_clone:
                    # Degrade smoothly to unconditioned Base generation (omitting ref_audio/ref_text/instruct)
                    # when VoiceDesign weights are not installed locally.
                    gen = self._model.generate(
                        text=text,
                        lang_code=sampling["language"],
                        temperature=sampling["temperature"],
                        top_p=sampling["top_p"],
                        top_k=sampling["top_k"],
                        repetition_penalty=sampling["repetition_penalty"],
                        max_tokens=max_tokens,
                        stream=True,
                        streaming_interval=MLX_STREAMING_INTERVAL_SEC,
                    )
                else:
                    kwargs = {
                        "text": text,
                        "lang_code": sampling["language"],
                        "temperature": sampling["temperature"],
                        "top_p": sampling["top_p"],
                        "top_k": sampling["top_k"],
                        "repetition_penalty": sampling["repetition_penalty"],
                        "max_tokens": max_tokens,
                        "stream": True,
                        "streaming_interval": MLX_STREAMING_INTERVAL_SEC,
                    }
                    if has_ref_file and ref_path is not None:
                        kwargs["ref_audio"] = str(ref_path)
                        if ref_text:
                            kwargs["ref_text"] = ref_text
                    elif instruct:
                        kwargs["instruct"] = instruct
                    gen = self._model.generate(**kwargs)

                dsp_state: dict[str, Any] = {}
                # Qwen3-TTS Base ICL (and generic fallback generate) ignores `speed` natively,
                # so apply pitch-preserving WSOLA time-stretching whenever effective speed != 1.0.
                voice_base_speed = float(voice_cfg.get("speed") or 1.0)
                emo_speed = float(emotion_cfg.get("speedScale", 1.0))
                eff_speed = max(0.6, min(1.8, float(speed) * voice_base_speed * emo_speed))
                use_wsola = (not is_voice_design) and abs(eff_speed - 1.0) > 0.02
                stretcher = (
                    _StreamingTimeStretcher(eff_speed, sample_rate=OUTPUT_SAMPLE_RATE)
                    if use_wsola
                    else None
                )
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
                    if is_cancelled and is_cancelled():
                        raise SynthesisCancelledError("cancelled before chunk dsp")
                    audio_chunk = apply_voice_character_dsp(audio_chunk, sr, voice_cfg, dsp_state=dsp_state)
                    if stretcher is not None:
                        audio_chunk = stretcher.process(audio_chunk, sample_rate=sr)
                        if audio_chunk.size == 0:
                            continue
                    if is_cancelled and is_cancelled():
                        raise SynthesisCancelledError("cancelled before chunk yield")
                    yield audio_chunk, sr
                    del audio_chunk
                    if is_cancelled and is_cancelled():
                        raise SynthesisCancelledError("cancelled after chunk yield")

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
        """Collect streaming chunks into a complete polished waveform while supporting mid-sentence cancel."""
        chunks: list[np.ndarray] = []
        sr = OUTPUT_SAMPLE_RATE
        for chunk, chunk_sr in self.synthesize_stream(
            text=text,
            voice_cfg=voice_cfg,
            emotion_cfg=emotion_cfg,
            speed=speed,
            is_cancelled=is_cancelled,
        ):
            chunks.append(chunk)
            sr = chunk_sr

        if is_cancelled and is_cancelled():
            raise SynthesisCancelledError("cancelled before polish")

        samples = (
            np.concatenate(chunks)
            if chunks
            else np.zeros(int(sr * 0.1), dtype=np.float32)
        )
        return _polish_waveform(samples, sr, gain_db=float(emotion_cfg.get("gainDb", 0.0))), sr


class MacOSSayBackend(BaseTTSBackend):
    """Zero-download fallback using macOS native `say` (clean natural voice, no pitch warping)."""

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
            proc = subprocess.run(
                ["say", "-v", "?"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                check=False,
                timeout=5,
            )
        except subprocess.TimeoutExpired as exc:
            raise RuntimeError("macOS say voice listing timed out after 5s") from exc
        voices: set[str] = set()
        for line in proc.stdout.splitlines():
            parts = line.split()
            if parts:
                voices.add(parts[0])
        self._available_voices = voices
        self.loaded = True
        logger.info(
            "Initialized macOS `say` fallback backend (zh voices available: %s)",
            sorted(v for v in ("Tingting", "Meijia", "Sinji") if v in voices),
        )

    def _pick_say_voice(self, say_cfg: dict[str, Any]) -> str:
        for candidate in (
            say_cfg.get("voice"),
            say_cfg.get("fallbackVoice"),
            "Tingting",
            "Meijia",
        ):
            if candidate and candidate in self._available_voices:
                return str(candidate)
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
        base_rate = float(say_cfg.get("rate", 190))
        emo_speed = float(emotion_cfg.get("speedScale", 1.0))
        rate = int(max(145, min(260, round(base_rate * emo_speed * speed))))

        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tmp:
            tmp_path = tmp.name

        try:
            cmd = [
                "say",
                "-v",
                voice_name,
                "-r",
                str(rate),
                "--file-format=WAVE",
                "--data-format=LEI16@24000",
                "-o",
                tmp_path,
                "-f",
                "-",
            ]
            try:
                proc = subprocess.run(
                    cmd,
                    input=text.encode("utf-8"),
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    check=False,
                    timeout=20,
                )
            except subprocess.TimeoutExpired as exc:
                raise RuntimeError("macOS say synthesis timed out after 20s") from exc
            if proc.returncode != 0:
                raise RuntimeError(
                    f"macOS say failed: {proc.stderr.decode('utf-8', errors='ignore')}"
                )
            samples, sr = sf.read(tmp_path, dtype="float32", always_2d=False)
            if samples.ndim > 1:
                samples = samples.mean(axis=1)
        finally:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass

        samples = apply_voice_character_dsp(
            np.asarray(samples, dtype=np.float32),
            int(sr),
            voice_cfg,
        )
        return _polish_waveform(
            samples,
            int(sr),
            gain_db=float(emotion_cfg.get("gainDb", 0.0)),
        ), int(sr)


def _custom_voices_dir() -> Path:
    if sys.platform == "win32":
        app_data = os.environ.get("APPDATA", "").strip()
        if app_data:
            return (Path(app_data) / "agy-pet" / "custom_voices").resolve()
    return (Path.home() / ".config" / "agy-pet" / "custom_voices").resolve()


class WindowsSapiBackend(BaseTTSBackend):
    """Zero-download Windows fallback using built-in PowerShell System.Speech.Synthesis."""

    name = "sapi"

    def is_available(self) -> bool:
        return sys.platform == "win32" and shutil.which("powershell") is not None

    def load(self) -> None:
        if not self.is_available():
            raise RuntimeError("Windows SAPI PowerShell TTS is unavailable")
        self.loaded = True

    def synthesize(
        self,
        text: str,
        voice_cfg: dict[str, Any],
        emotion_cfg: dict[str, Any],
        speed: float,
        is_cancelled: CancelCheck | None = None,
    ) -> tuple[np.ndarray, int]:
        if is_cancelled and is_cancelled():
            raise SynthesisCancelledError("cancelled before sapi synthesis")
        if not self.loaded:
            self.load()
        rate = int(max(-5, min(5, round((speed - 1.0) * 6.0))))
        with tempfile.NamedTemporaryFile(suffix=".wav", delete=False) as tf:
            tmp_path = tf.name
        try:
            ps_script = (
                "Add-Type -AssemblyName System.Speech; "
                "$s = New-Object System.Speech.Synthesis.SpeechSynthesizer; "
                "$s.Rate = [int]$env:AGY_SAPI_RATE; "
                "$s.SetOutputToWaveFile($env:AGY_SAPI_OUT); "
                "$s.Speak([Console]::In.ReadToEnd()); "
                "$s.Dispose()"
            )
            env = {**os.environ, "AGY_SAPI_RATE": str(rate), "AGY_SAPI_OUT": tmp_path}
            proc = subprocess.run(
                ["powershell", "-NoProfile", "-NonInteractive", "-Command", ps_script],
                input=text.encode("utf-8"),
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                check=False,
                timeout=20,
            )
            if proc.returncode != 0:
                raise RuntimeError(f"Windows SAPI failed: {proc.stderr.decode('utf-8', errors='ignore')}")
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
# Engine Manager & FastAPI App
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
    ) -> None:
        self.voices_file = voices_file
        self.models_dir = models_dir
        self.voice_data_dir = _resolve_voice_data_dir()
        self.cues_dir = _resolve_cues_dir()
        self.requested_backend = requested_backend
        self.num_threads = num_threads
        self.lazy = bool(lazy)
        self._low_mem_mode = is_low_mem_mode()
        self._tts_idle_unload_sec = resolve_tts_idle_unload_sec(
            tts_idle_unload_sec,
            low_mem=self._low_mem_mode,
        )

        with voices_file.open("r", encoding="utf-8") as fh:
            self.catalog: dict[str, Any] = json.load(fh)

        # Merge optional gitignored sibling voices.local.json overlay for private local voices.
        local_voices_file = voices_file.with_name(f"{voices_file.stem}.local{voices_file.suffix}")
        if local_voices_file.is_file():
            try:
                with local_voices_file.open("r", encoding="utf-8") as lfh:
                    local_overlay = json.load(lfh)
                extra_voices = (
                    local_overlay
                    if isinstance(local_overlay, list)
                    else local_overlay.get("voices", [])
                    if isinstance(local_overlay, dict)
                    else []
                )
                if extra_voices:
                    merged = list(self.catalog.get("voices", []))
                    idx_by_id = {v["id"]: i for i, v in enumerate(merged) if isinstance(v, dict) and v.get("id")}
                    for item in extra_voices:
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
                logger.warning("Failed to load local voices overlay %s: %s", local_voices_file, exc)

        self.default_voice_id: str = self.catalog.get("defaultVoiceId", "neko_sweet")
        self.voices_by_id: dict[str, dict[str, Any]] = {
            v["id"]: v for v in self.catalog.get("voices", [])
        }
        self._custom_voices_lock = threading.Lock()
        self._custom_voices_mtime: float = -1.0
        self._custom_voices_by_id: dict[str, dict[str, Any]] = {}
        self._avail_cache_lock = threading.Lock()
        self._avail_cache_ttl: float = 5.0
        self._avail_cache_ts: float = 0.0
        self._avail_cache_sig: tuple[tuple[str, int], ...] = ()
        self._avail_cache_names: list[str] = []
        self.voice_aliases: dict[str, str] = {
            **DEFAULT_VOICE_ALIASES,
            **{str(k): str(v) for k, v in self.catalog.get("voiceAliases", {}).items()},
        }
        self.emotions_by_id: dict[str, dict[str, Any]] = self.catalog.get("emotions", {})
        self.cues: list[dict[str, Any]] = self.catalog.get("cues", [])
        self.cue_aliases: dict[str, str] = {
            str(k): str(v) for k, v in self.catalog.get("cueAliases", {}).items()
        }

        self.backends: dict[str, BaseTTSBackend] = {
            "mlx": MlxQwenVoiceDesignBackend(
                models_dir, num_threads=num_threads, metal_lock=METAL_LOCK
            ),
            "kokoro": KokoroSherpaBackend(models_dir, num_threads=num_threads),
            "say": MacOSSayBackend(models_dir, num_threads=num_threads),
            "sapi": WindowsSapiBackend(models_dir, num_threads=num_threads),
        }
        self.stt = LocalSTTEngine(
            models_dir=models_dir,
            metal_lock=METAL_LOCK,
            idle_unload_sec=stt_idle_unload_sec,
            num_threads=num_threads,
        )
        self.speaker_gate = SpeakerGateManager(
            models_dir=models_dir,
            idle_unload_sec=stt_idle_unload_sec,
            speaker_num_threads=max(1, min(2, num_threads)),
            tse_num_threads=max(1, min(4, num_threads)),
        )
        self.turn_detector = TurnDetector(models_dir=models_dir)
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
            if (
                not force_refresh
                and self._avail_cache_sig == sig
                and (now - self._avail_cache_ts) < self._avail_cache_ttl
            ):
                return list(self._avail_cache_names)
        names = [name for name, b in self.backends.items() if b.is_available()]
        with self._avail_cache_lock:
            self._avail_cache_sig = sig
            self._avail_cache_ts = now
            self._avail_cache_names = list(names)
        return names

    def _load_custom_voices(self) -> dict[str, dict[str, Any]]:
        custom_dir = _custom_voices_dir()
        manifest = custom_dir / "voices.json"
        with self._custom_voices_lock:
            try:
                st = manifest.stat()
            except OSError:
                self._custom_voices_mtime = -1.0
                self._custom_voices_by_id = {}
                return self._custom_voices_by_id
            if st.st_mtime == self._custom_voices_mtime:
                return self._custom_voices_by_id
            loaded: dict[str, dict[str, Any]] = {}
            try:
                items = json.loads(manifest.read_text(encoding="utf-8"))
                if isinstance(items, list):
                    for item in items:
                        if not isinstance(item, dict):
                            continue
                        vid = str(item.get("id") or "").strip()
                        ref_audio = str(item.get("refAudio") or "").strip()
                        if not vid or not ref_audio:
                            continue
                        ref_p = Path(ref_audio).resolve()
                        if custom_dir not in ref_p.parents or not ref_p.is_file():
                            continue
                        custom_speed = float(item.get("speed") or 1.0)
                        kokoro_raw = item.get("kokoro") if isinstance(item.get("kokoro"), dict) else {}
                        say_raw = (
                            item.get("say")
                            if isinstance(item.get("say"), dict)
                            else item.get("macosSay")
                            if isinstance(item.get("macosSay"), dict)
                            else {}
                        )
                        loaded[vid] = {
                            "id": vid,
                            "name": str(item.get("name") or vid),
                            "speed": custom_speed,
                            "seed": 1024 + (zlib.crc32(vid.encode("utf-8")) % 9000),
                            "refAudio": str(ref_p),
                            "refText": str(item.get("refText") or ""),
                            "kokoro": {
                                "sid": int(kokoro_raw.get("sid", 3)),
                                "baseSpeed": float(
                                    kokoro_raw.get("baseSpeed", kokoro_raw.get("speed", custom_speed))
                                ),
                            },
                            "say": {
                                "voice": str(say_raw.get("voice") or "Tingting"),
                                "fallbackVoice": str(say_raw.get("fallbackVoice") or "Meijia"),
                                "rate": int(say_raw.get("rate") or 195),
                            },
                        }
            except Exception as exc:
                logger.warning("Failed to load custom voices manifest: %s", exc)
            self._custom_voices_mtime = st.st_mtime
            self._custom_voices_by_id = loaded
            return loaded

    def resolve_voice_id(self, voice_id: str) -> str:
        """Resolve canonical voice ID with transparent backwards-compatible aliasing + custom voices."""
        mapped = self.voice_aliases.get(voice_id, voice_id)
        if mapped in self.voices_by_id:
            return mapped
        if mapped in self._load_custom_voices():
            return mapped
        return self.default_voice_id

    def get_voice_cfg(self, resolved_voice_id: str) -> dict[str, Any]:
        if resolved_voice_id in self.voices_by_id:
            return self.voices_by_id[resolved_voice_id]
        custom = self._load_custom_voices()
        if resolved_voice_id in custom:
            return custom[resolved_voice_id]
        return self.voices_by_id[self.default_voice_id]

    def has_usable_backend(self) -> bool:
        return len(self.available_backend_names()) > 0

    def _candidate_order(self) -> list[str]:
        if self.requested_backend == "auto":
            return ["mlx", "kokoro", "say", "sapi"]
        if self.requested_backend in self.backends:
            order = [self.requested_backend]
            for fb in ("say", "sapi"):
                if fb != self.requested_backend and fb not in order:
                    order.append(fb)
            return order
        raise ValueError(f"Unsupported backend: {self.requested_backend}")

    def preferred_backend_name(self) -> str:
        avail = set(self.available_backend_names())
        for name in self._candidate_order():
            if name in avail:
                return name
        return "none"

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
        if self._tts_in_flight > 0 or self.active_backend is None or not self.active_backend.loaded:
            return
        if self._tts_idle_timer is None:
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
            elapsed = time.monotonic() - self._tts_last_used
            remaining = float(self._tts_idle_unload_sec) - elapsed
            if remaining > 1.0:
                self._arm_tts_idle_timer_locked(remaining)
                return
        logger.info(
            "TTS idle for >=%ds; unloading TTS model to reclaim memory",
            self._tts_idle_unload_sec,
        )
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
                    if name == self.requested_backend:
                        logger.warning(
                            "Requested backend '%s' is not available locally; falling back...",
                            name,
                        )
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
                    logger.info(
                        "Deferring TTS unload: %d synthesis request(s) still in flight",
                        self._tts_in_flight,
                    )
                    return False
            if self._tts_idle_timer is not None:
                self._tts_idle_timer.cancel()
                self._tts_idle_timer = None
            backend = self.active_backend
            self.active_backend = None
        was_mlx = backend is not None and backend.name == "mlx"
        before_active, _, before_cache = _get_metal_memory_mb(mlx_active=was_mlx)
        if backend is not None:
            backend_name = backend.name
            logger.info(
                "Unloading TTS backend '%s' and releasing memory (metalActiveMb=%.1f, metalCacheMb=%.1f)...",
                backend_name,
                before_active,
                before_cache,
            )
            backend.unload()
            backend = None
        else:
            backend_name = "none"
        gc.collect()
        with METAL_LOCK:
            _synchronize_mlx()
            _clear_mlx_cache()
            after_active, _, after_cache = _get_metal_memory_mb(mlx_active=was_mlx)
        if backend_name != "none":
            logger.info(
                "Unloaded TTS backend '%s' cleanly (metalActiveMb=%.1f->%.1f, metalCacheMb=%.1f->%.1f)",
                backend_name,
                before_active,
                after_active,
                before_cache,
                after_cache,
            )
        return True

    def unload(self) -> None:
        self.stt.unload(wait_timeout_sec=3.0)
        self.speaker_gate.unload()
        self.turn_detector.unload()
        self.unload_tts(wait_timeout_sec=3.0)

    def public_voices(self) -> list[dict[str, Any]]:
        result: list[dict[str, Any]] = []
        for v in self.catalog.get("voices", []):
            result.append(
                {
                    "id": v["id"],
                    "name": v["name"],
                    "emoji": v.get("emoji", ""),
                    "tagline": v.get("tagline", ""),
                    "description": v.get("description", ""),
                    "archetype": v.get("archetype", "moe"),
                    "default": bool(v.get("default", False)),
                    "tags": v.get("tags", []),
                    "sampleText": v.get("sampleText", ""),
                    "seed": int(v.get("seed", 1024)),
                }
            )
        return result

    def prepare_request(
        self,
        text: str,
        voice_id: str,
        emotion: str,
        speed: float,
    ) -> tuple[BaseTTSBackend, str, str, dict[str, Any], str, dict[str, Any], float]:
        backend = self.ensure_tts_loaded()

        cleaned = sanitize_tts_text(text)
        if not cleaned:
            raise ValueError("Text is empty after sanitization")

        resolved_voice_id = self.resolve_voice_id(voice_id)
        resolved_emotion = emotion if emotion in self.emotions_by_id else "neutral"
        voice_cfg = self.get_voice_cfg(resolved_voice_id)
        emotion_cfg = self.emotions_by_id[resolved_emotion]
        clamped_speed = max(0.6, min(1.8, float(speed)))
        return backend, cleaned, resolved_voice_id, voice_cfg, resolved_emotion, emotion_cfg, clamped_speed

    def synthesize_wav(
        self,
        text: str,
        voice_id: str,
        emotion: str,
        speed: float,
        cancel_gen: int | None = None,
    ) -> tuple[bytes, str, int, int, str, str]:
        is_cancelled = (
            (lambda: self.cancel_generation() != cancel_gen)
            if cancel_gen is not None
            else None
        )
        if is_cancelled and is_cancelled():
            raise SynthesisCancelledError("cancelled before synthesis")

        self.begin_tts_use()
        try:
            backend, cleaned, resolved_voice_id, voice_cfg, resolved_emotion, emotion_cfg, clamped_speed = (
                self.prepare_request(text, voice_id, emotion, speed)
            )

            t0 = time.perf_counter()
            ttfb_ms = 0
            chunks: list[np.ndarray] = []
            sr = OUTPUT_SAMPLE_RATE
            for idx, (chunk, chunk_sr) in enumerate(
                backend.synthesize_stream(
                    text=cleaned,
                    voice_cfg=voice_cfg,
                    emotion_cfg=emotion_cfg,
                    speed=clamped_speed,
                    is_cancelled=is_cancelled,
                )
            ):
                if idx == 0:
                    ttfb_ms = int(round((time.perf_counter() - t0) * 1000.0))
                chunks.append(chunk)
                sr = chunk_sr

            if is_cancelled and is_cancelled():
                raise SynthesisCancelledError("cancelled after synthesis")

            samples = (
                np.concatenate(chunks)
                if chunks
                else np.zeros(int(sr * 0.1), dtype=np.float32)
            )
            polished = _polish_waveform(
                samples, sr, gain_db=float(emotion_cfg.get("gainDb", 0.0))
            )
            wav_bytes = _encode_wav_bytes(polished, sr)
            duration_ms = int(round((polished.size / float(sr)) * 1000.0)) if sr > 0 else 0
            return (
                wav_bytes,
                backend.name,
                duration_ms,
                ttfb_ms,
                resolved_voice_id,
                resolved_emotion,
            )
        finally:
            self.end_tts_use()


def _is_loopback_host_header(host_header: str) -> bool:
    raw = (host_header or "").strip().lower()
    if not raw:
        return True
    if raw.startswith("["):
        end = raw.find("]")
        if end < 0:
            return False
        hostname = raw[1:end]
        rest = raw[end + 1 :]
        if rest and (not rest.startswith(":") or not rest[1:].isdigit()):
            return False
    else:
        parts = raw.rsplit(":", 1)
        if len(parts) == 2 and parts[1].isdigit():
            hostname = parts[0]
        else:
            hostname = raw
    return hostname in ("127.0.0.1", "localhost", "::1", "testserver")


def _extract_request_bearer_token(request: Request) -> str:
    got_token = ""
    auth_hdr = (request.headers.get("authorization") or "").strip()
    if len(auth_hdr) > 7 and auth_hdr[:7].lower() == "bearer ":
        got_token = auth_hdr[7:].strip()
    if not got_token:
        got_token = (request.headers.get("x-agypet-token") or "").strip()
    return got_token


def create_app(
    engine: VoiceEngine,
    shutdown_callback: Any | None = None,
    auth_token: str | None = None,
) -> FastAPI:
    app = FastAPI(title="AGY-Pet Voice Engine", version="2.0.0")
    expected_token = (
        auth_token if auth_token is not None else os.environ.get("AGYPET_VOICE_TOKEN", "")
    ).strip()
    if not expected_token and os.environ.get("AGYPET_VOICE_ALLOW_NO_AUTH", "").strip() != "1":
        logger.warning(
            "AGYPET_VOICE_TOKEN is empty; voice-engine HTTP Bearer auth is disabled "
            "(set AGYPET_VOICE_TOKEN in production or AGYPET_VOICE_ALLOW_NO_AUTH=1 for local dev/tests)."
        )

    @app.middleware("http")
    async def reject_browser_origins_and_enforce_auth(request: Request, call_next: Any) -> Any:
        # voice-engine is an internal loopback worker called only by agy-petd, never browsers.
        if (request.headers.get("origin") or "").strip():
            return JSONResponse({"ok": False, "error": "cross-origin requests forbidden"}, status_code=403)
        if not _is_loopback_host_header(request.headers.get("host") or ""):
            return JSONResponse({"ok": False, "error": "non-loopback host forbidden"}, status_code=403)
        if expected_token:
            got_token = _extract_request_bearer_token(request)
            is_health = request.method == "GET" and request.url.path == "/health"
            if is_health:
                # Keep unauthenticated /health readable for probes, but reject mismatched tokens
                # immediately so a restarted daemon detects a stale worker instead of deadlocking.
                if got_token and not hmac.compare_digest(got_token, expected_token):
                    return JSONResponse(
                        {"ok": False, "error": "unauthorized"},
                        status_code=401,
                        headers={"WWW-Authenticate": 'Bearer realm="agy-pet-voice-engine"'},
                    )
            else:
                if not got_token or not hmac.compare_digest(got_token, expected_token):
                    return JSONResponse(
                        {"ok": False, "error": "unauthorized"},
                        status_code=401,
                        headers={"WWW-Authenticate": 'Bearer realm="agy-pet-voice-engine"'},
                    )
        return await call_next(request)

    @app.get("/auth/check")
    def auth_check() -> JSONResponse:
        return JSONResponse(
            {
                "ok": True,
                "pid": os.getpid(),
                "authRequired": bool(expected_token),
            }
        )

    @app.get("/health")
    def health() -> JSONResponse:
        active = engine.active_backend
        backend_name = active.name if active else engine.preferred_backend_name()
        model_loaded = bool(active and active.loaded)
        voice_locked = False
        model_mode = backend_name
        if isinstance(active, MlxQwenVoiceDesignBackend) and model_loaded:
            if active._is_base_clone_model():
                voice_locked = True
                model_mode = "mlx_base_icl"
            else:
                model_mode = "mlx_voice_design"
        stt_status = engine.stt.status()
        metal_active_mb, metal_peak_mb, metal_cache_mb = _get_metal_memory_mb(
            mlx_active=(
                (backend_name == "mlx" and model_loaded)
                or (stt_status["impl"] == "mlx" and stt_status["modelLoaded"])
            )
        )
        return JSONResponse(
            {
                "ok": bool(model_loaded or engine.has_usable_backend()),
                "pid": os.getpid(),
                "authRequired": bool(expected_token),
                "lazy": engine.lazy,
                "backend": backend_name,
                "modelMode": model_mode,
                "voiceLocked": voice_locked,
                "modelLoaded": model_loaded,
                "ttsIdleUnloadSec": engine._tts_idle_unload_sec,
                "lowMemMode": engine._low_mem_mode,
                "availableBackends": engine.available_backend_names(),
                "defaultVoiceId": engine.default_voice_id,
                "voiceCount": len(engine.voices_by_id),
                "rssMb": get_rss_mb(),
                "peakRssMb": get_peak_rss_mb(),
                "metalActiveMb": metal_active_mb,
                "metalCacheMb": metal_cache_mb,
                "metalPeakMb": metal_peak_mb,
                "totalUnifiedMb": get_total_unified_mb(),
                "stt": stt_status,
                "speakerGate": engine.speaker_gate.status(),
            }
        )

    @app.post("/tts/unload")
    async def tts_unload() -> JSONResponse:
        unloaded = await asyncio.to_thread(engine.unload_tts)
        active = engine.active_backend
        loaded_now = bool(active and active.loaded)
        metal_active_mb, _, metal_cache_mb = _get_metal_memory_mb(mlx_active=loaded_now)
        if not unloaded:
            return JSONResponse(
                {
                    "ok": False,
                    "busy": True,
                    "status": "busy",
                    "modelLoaded": loaded_now,
                    "metalActiveMb": metal_active_mb,
                    "metalCacheMb": metal_cache_mb,
                },
                status_code=409,
            )
        return JSONResponse(
            {
                "ok": True,
                "modelLoaded": False,
                "metalActiveMb": metal_active_mb,
                "metalCacheMb": metal_cache_mb,
            }
        )

    @app.get("/stt/health")
    def stt_health() -> JSONResponse:
        st = engine.stt.status()
        metal_active_mb, metal_peak_mb, metal_cache_mb = _get_metal_memory_mb(
            mlx_active=(st["impl"] == "mlx" and st["modelLoaded"])
        )
        return JSONResponse(
            {
                **st,
                "rssMb": get_rss_mb(),
                "peakRssMb": get_peak_rss_mb(),
                "metalActiveMb": metal_active_mb,
                "metalCacheMb": metal_cache_mb,
                "metalPeakMb": metal_peak_mb,
                "totalUnifiedMb": get_total_unified_mb(),
            }
        )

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
            return JSONResponse(
                {"ok": False, "error": str(exc), **engine.stt.status()},
                status_code=503,
            )

    @app.post("/stt/unload")
    async def stt_unload() -> JSONResponse:
        def _unload_stt_and_gate() -> bool:
            ok_stt = engine.stt.unload()
            engine.speaker_gate.unload()
            return ok_stt

        unloaded = await asyncio.to_thread(_unload_stt_and_gate)
        stt_st = engine.stt.status()
        metal_active_mb, _, metal_cache_mb = _get_metal_memory_mb(
            mlx_active=(stt_st["impl"] == "mlx" and stt_st["modelLoaded"])
        )
        if not unloaded:
            return JSONResponse(
                {
                    "ok": False,
                    "busy": True,
                    "status": "busy",
                    **stt_st,
                    "metalActiveMb": metal_active_mb,
                    "metalCacheMb": metal_cache_mb,
                },
                status_code=409,
            )
        return JSONResponse(
            {
                "ok": True,
                **stt_st,
                "metalActiveMb": metal_active_mb,
                "metalCacheMb": metal_cache_mb,
            }
        )

    @app.post("/stt/keepalive")
    async def stt_keepalive() -> JSONResponse:
        res = engine.stt.touch()
        engine.speaker_gate.touch()
        return JSONResponse(res)

    def _parse_bool_flag(raw: Any, default: bool = True) -> bool:
        if raw is None or raw == "":
            return default
        if isinstance(raw, bool):
            return raw
        norm = str(raw).strip().lower()
        if norm in ("0", "false", "no", "off"):
            return False
        if norm in ("1", "true", "yes", "on"):
            return True
        return default

    def _parse_hotwords_str(raw: str) -> list[str] | None:
        if not raw or not raw.strip():
            return None
        words = [w.strip() for w in raw.split(",") if w.strip()]
        return words if words else None

    @app.get("/speaker/owner/status")
    def speaker_owner_status() -> JSONResponse:
        return JSONResponse(engine.speaker_gate.owner_status())

    @app.post("/speaker/owner/enroll")
    async def speaker_owner_enroll(
        request: Request,
        sample_rate: int | None = Query(default=None),
        sampleRate: int | None = Query(default=None),
        append: bool | None = Query(default=None),
        min_speech_sec: float | None = Query(default=None),
        minSpeechSec: float | None = Query(default=None),
    ) -> JSONResponse:
        content_type = (request.headers.get("content-type") or "").lower()
        req_sample_rate: int | None = sample_rate if sample_rate is not None else sampleRate
        if req_sample_rate is None:
            raw_sr = (
                request.headers.get("x-audio-sample-rate")
                or request.headers.get("x-sample-rate")
                or ""
            ).strip()
            if raw_sr:
                try:
                    req_sample_rate = int(raw_sr)
                except ValueError as exc:
                    raise HTTPException(status_code=400, detail="invalid sample_rate header") from exc
        if req_sample_rate is None:
            req_sample_rate = 16000

        req_append = (
            bool(append)
            if append is not None
            else _parse_bool_flag(request.headers.get("x-speaker-append"), default=False)
        )
        req_min_speech_sec = (
            float(min_speech_sec)
            if min_speech_sec is not None
            else (
                float(minSpeechSec)
                if minSpeechSec is not None
                else OWNER_ENROLL_MIN_SPEECH_SEC
            )
        )
        raw_min_hdr = (request.headers.get("x-speaker-min-speech-sec") or "").strip()
        if min_speech_sec is None and minSpeechSec is None and raw_min_hdr:
            try:
                req_min_speech_sec = float(raw_min_hdr)
            except ValueError as exc:
                raise HTTPException(status_code=400, detail="invalid min_speech_sec header") from exc

        max_raw_bytes = 24 * 1024 * 1024
        cl_raw = (request.headers.get("content-length") or "").strip()
        if cl_raw:
            try:
                if int(cl_raw) > max_raw_bytes:
                    raise HTTPException(status_code=413, detail="audio payload too large")
            except ValueError as exc:
                raise HTTPException(status_code=400, detail="invalid content-length") from exc

        chunks: list[bytes] = []
        total_read = 0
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
            b64 = str(
                payload.get("audioBase64")
                or payload.get("audio_base64")
                or payload.get("audio_b64")
                or ""
            ).strip()
            if not b64:
                raise HTTPException(status_code=400, detail="audioBase64 or audio_base64 is required")
            try:
                audio_bytes = base64.b64decode(b64)
            except Exception as exc:
                raise HTTPException(status_code=400, detail=f"invalid base64: {exc}") from exc
            sr_val = payload.get("sample_rate") if "sample_rate" in payload else payload.get("sampleRate")
            if sr_val is not None:
                try:
                    req_sample_rate = int(sr_val)
                except (TypeError, ValueError) as exc:
                    raise HTTPException(status_code=400, detail="invalid sample_rate") from exc
            if "append" in payload:
                req_append = _parse_bool_flag(payload["append"], default=False)
            ms_val = payload.get("min_speech_sec") if "min_speech_sec" in payload else payload.get("minSpeechSec")
            if ms_val is not None:
                try:
                    req_min_speech_sec = float(ms_val)
                except (TypeError, ValueError) as exc:
                    raise HTTPException(status_code=400, detail="invalid min_speech_sec") from exc
        else:
            audio_bytes = raw_body
            if not audio_bytes:
                raise HTTPException(status_code=400, detail="empty audio body")
            if "audio/wav" in content_type or "audio/x-wav" in content_type or "audio/wave" in content_type:
                input_format = "wav"
            elif "audio/pcm" in content_type or "application/octet-stream" in content_type:
                input_format = "pcm16"

        if len(audio_bytes) > 16 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="audio payload too large")

        try:
            samples, _ = await asyncio.to_thread(
                decode_audio_to_16k_mono,
                audio_bytes,
                req_sample_rate,
                input_format,
            )
            status_res = await asyncio.to_thread(
                engine.speaker_gate.enroll_owner,
                samples,
                append=req_append,
                min_speech_sec=req_min_speech_sec,
            )
            return JSONResponse(status_res)
        except InsufficientSpeechError as exc:
            return JSONResponse(
                {
                    "ok": False,
                    "code": "insufficient_speech",
                    "error": str(exc),
                    "speechSec": round(exc.speech_sec, 3),
                },
                status_code=400,
            )
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except RuntimeError as exc:
            return JSONResponse(
                {"ok": False, "code": "speaker_unavailable", "error": str(exc)},
                status_code=503,
            )
        except Exception as exc:
            logger.exception("Owner voiceprint enrollment failed: %s", exc)
            raise HTTPException(status_code=500, detail=str(exc)) from exc

    @app.delete("/speaker/owner")
    @app.post("/speaker/owner/delete")
    def speaker_owner_delete() -> JSONResponse:
        return JSONResponse(engine.speaker_gate.delete_owner())

    @app.get("/speaker/status")
    def speaker_status(
        session_id: str = Query(default=""),
        sessionId: str = Query(default=""),
    ) -> JSONResponse:
        sid = session_id or sessionId
        return JSONResponse(engine.speaker_gate.status(session_id=sid))

    @app.post("/speaker/reset")
    async def speaker_reset(
        request: Request,
        session_id: str = Query(default=""),
        sessionId: str = Query(default=""),
        reason: str = Query(default=""),
    ) -> JSONResponse:
        req_sid = session_id or sessionId
        req_reason = reason
        body = await request.body()
        if body:
            try:
                parsed = json.loads(body.decode("utf-8"))
            except Exception as exc:
                raise HTTPException(status_code=400, detail=f"invalid json: {exc}") from exc
            if not isinstance(parsed, dict):
                raise HTTPException(status_code=400, detail="json object expected")
            if "session_id" in parsed or "sessionId" in parsed:
                val = parsed.get("session_id")
                if val is None:
                    val = parsed.get("sessionId")
                req_sid = str(val or "").strip()
            if parsed.get("reason") is not None:
                req_reason = str(parsed.get("reason") or "").strip()
        return JSONResponse(engine.speaker_gate.reset(session_id=req_sid, reason=req_reason))

    @app.post("/speaker/probe")
    async def speaker_probe(
        request: Request,
        session_id: str = Query(default=""),
        sessionId: str = Query(default=""),
        sample_rate: int | None = Query(default=None),
        mode: str = Query(default=""),
        lock_mode: str = Query(default=""),
        lockMode: str = Query(default=""),
        allow_enroll: bool | None = Query(default=None),
        allowEnroll: bool | None = Query(default=None),
        neural_vad: bool | None = Query(default=None),
        neuralVad: bool | None = Query(default=None),
        speaker_lock: bool | None = Query(default=None),
        speakerLock: bool | None = Query(default=None),
        guest_bypass: bool | None = Query(default=None),
        guestBypass: bool | None = Query(default=None),
    ) -> JSONResponse:
        content_type = (request.headers.get("content-type") or "").lower()
        req_session_id = (
            session_id
            or sessionId
            or request.headers.get("x-stt-session-id")
            or request.headers.get("x-speaker-session-id")
            or ""
        )
        req_mode = (
            mode
            or lock_mode
            or lockMode
            or request.headers.get("x-stt-lock-mode")
            or request.headers.get("x-speaker-mode")
            or "balanced"
        )
        req_allow_enroll = (
            bool(allow_enroll)
            if allow_enroll is not None
            else (
                bool(allowEnroll)
                if allowEnroll is not None
                else _parse_bool_flag(
                    request.headers.get("x-stt-allow-enroll")
                    or request.headers.get("x-speaker-allow-enroll"),
                    default=False,
                )
            )
        )
        req_neural_vad = (
            bool(neural_vad)
            if neural_vad is not None
            else (
                bool(neuralVad)
                if neuralVad is not None
                else _parse_bool_flag(request.headers.get("x-stt-neural-vad"), default=True)
            )
        )
        req_speaker_lock = (
            bool(speaker_lock)
            if speaker_lock is not None
            else (
                bool(speakerLock)
                if speakerLock is not None
                else _parse_bool_flag(request.headers.get("x-stt-speaker-lock"), default=True)
            )
        )
        req_guest_bypass = (
            bool(guest_bypass)
            if guest_bypass is not None
            else (
                bool(guestBypass)
                if guestBypass is not None
                else _parse_bool_flag(
                    request.headers.get("x-stt-guest-bypass")
                    or request.headers.get("x-speaker-guest-bypass"),
                    default=False,
                )
            )
        )
        req_sample_rate: int | None = sample_rate
        if req_sample_rate is None:
            raw_sr = (
                request.headers.get("x-audio-sample-rate")
                or request.headers.get("x-sample-rate")
                or ""
            ).strip()
            if raw_sr:
                try:
                    req_sample_rate = int(raw_sr)
                except ValueError as exc:
                    raise HTTPException(status_code=400, detail="invalid sample_rate header") from exc

        max_raw_bytes = 24 * 1024 * 1024
        cl_raw = (request.headers.get("content-length") or "").strip()
        if cl_raw:
            try:
                if int(cl_raw) > max_raw_bytes:
                    raise HTTPException(status_code=413, detail="audio payload too large")
            except ValueError as exc:
                raise HTTPException(status_code=400, detail="invalid content-length") from exc

        chunks: list[bytes] = []
        total_read = 0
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
            b64 = str(
                payload.get("audio_b64")
                or payload.get("audioBase64")
                or payload.get("audio_base64")
                or ""
            ).strip()
            if not b64:
                raise HTTPException(status_code=400, detail="audio_b64 or audioBase64 is required")
            try:
                audio_bytes = base64.b64decode(b64)
            except Exception as exc:
                raise HTTPException(status_code=400, detail=f"invalid base64: {exc}") from exc
            sr_val = payload.get("sample_rate") if "sample_rate" in payload else payload.get("sampleRate")
            if sr_val is not None:
                try:
                    req_sample_rate = int(sr_val)
                except (TypeError, ValueError) as exc:
                    raise HTTPException(status_code=400, detail="invalid sample_rate") from exc
            if payload.get("session_id") or payload.get("sessionId"):
                req_session_id = str(payload.get("session_id") or payload.get("sessionId"))
            if payload.get("mode") or payload.get("lock_mode") or payload.get("lockMode"):
                req_mode = str(payload.get("mode") or payload.get("lock_mode") or payload.get("lockMode"))
            if "allow_enroll" in payload:
                req_allow_enroll = _parse_bool_flag(payload["allow_enroll"], default=False)
            elif "allowEnroll" in payload:
                req_allow_enroll = _parse_bool_flag(payload["allowEnroll"], default=False)
            if "neural_vad" in payload:
                req_neural_vad = _parse_bool_flag(payload["neural_vad"], default=True)
            elif "neuralVad" in payload:
                req_neural_vad = _parse_bool_flag(payload["neuralVad"], default=True)
            if "speaker_lock" in payload:
                req_speaker_lock = _parse_bool_flag(payload["speaker_lock"], default=True)
            elif "speakerLock" in payload:
                req_speaker_lock = _parse_bool_flag(payload["speakerLock"], default=True)
            if "guest_bypass" in payload:
                req_guest_bypass = _parse_bool_flag(payload["guest_bypass"], default=False)
            elif "guestBypass" in payload:
                req_guest_bypass = _parse_bool_flag(payload["guestBypass"], default=False)
        else:
            audio_bytes = raw_body
            if not audio_bytes:
                raise HTTPException(status_code=400, detail="empty audio body")
            if "audio/wav" in content_type or "audio/x-wav" in content_type or "audio/wave" in content_type:
                input_format = "wav"
            elif "audio/pcm" in content_type or "application/octet-stream" in content_type:
                input_format = "pcm16"

        if len(audio_bytes) > 16 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="audio payload too large")

        try:
            samples, _ = await asyncio.to_thread(
                decode_audio_to_16k_mono,
                audio_bytes,
                req_sample_rate,
                input_format,
            )
            gate_res = await asyncio.to_thread(
                engine.speaker_gate.evaluate,
                samples,
                session_id=req_session_id,
                mode=req_mode,
                allow_enroll=req_allow_enroll,
                neural_vad=req_neural_vad,
                speaker_lock=req_speaker_lock,
                guest_bypass=req_guest_bypass,
            )
            return JSONResponse(gate_res.to_probe_dict())
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            logger.exception("Speaker probe failed: %s", exc)
            raise HTTPException(status_code=500, detail=str(exc)) from exc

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
        session_id: str = Query(default=""),
        sessionId: str = Query(default=""),
        source: str = Query(default=""),
        neural_vad: bool | None = Query(default=None),
        neuralVad: bool | None = Query(default=None),
        speaker_lock: bool | None = Query(default=None),
        speakerLock: bool | None = Query(default=None),
        lock_mode: str = Query(default=""),
        lockMode: str = Query(default=""),
        allow_enroll: bool | None = Query(default=None),
        allowEnroll: bool | None = Query(default=None),
        guest_bypass: bool | None = Query(default=None),
        guestBypass: bool | None = Query(default=None),
        guest_wake_enabled: bool | None = Query(default=None),
        guestWakeEnabled: bool | None = Query(default=None),
        guest_wake_words: str = Query(default=""),
        guestWakeWords: str = Query(default=""),
        overlap_sep: bool | None = Query(default=None),
        overlapSep: bool | None = Query(default=None),
    ) -> Response:
        content_type = (request.headers.get("content-type") or "").lower()
        req_backend = backend or (request.headers.get("x-stt-backend") or "auto")
        req_language = (
            language.strip()
            or (request.headers.get("x-stt-language") or "").strip()
            or (request.headers.get("x-language") or "").strip()
            or "zh"
        )
        req_pack_id = packId or pack_id or (request.headers.get("x-stt-pack-id") or "")
        req_prompt = prompt or (request.headers.get("x-stt-prompt") or "")
        req_session_id = (
            session_id or sessionId or (request.headers.get("x-stt-session-id") or "")
        )
        req_source = source or (request.headers.get("x-stt-source") or "")
        req_lock_mode = (
            lock_mode or lockMode or (request.headers.get("x-stt-lock-mode") or "balanced")
        )
        req_neural_vad = (
            bool(neural_vad)
            if neural_vad is not None
            else (
                bool(neuralVad)
                if neuralVad is not None
                else _parse_bool_flag(request.headers.get("x-stt-neural-vad"), default=False)
            )
        )
        req_speaker_lock = (
            bool(speaker_lock)
            if speaker_lock is not None
            else (
                bool(speakerLock)
                if speakerLock is not None
                else _parse_bool_flag(request.headers.get("x-stt-speaker-lock"), default=False)
            )
        )
        req_allow_enroll = (
            bool(allow_enroll)
            if allow_enroll is not None
            else (
                bool(allowEnroll)
                if allowEnroll is not None
                else _parse_bool_flag(request.headers.get("x-stt-allow-enroll"), default=True)
            )
        )
        req_guest_bypass = (
            bool(guest_bypass)
            if guest_bypass is not None
            else (
                bool(guestBypass)
                if guestBypass is not None
                else _parse_bool_flag(request.headers.get("x-stt-guest-bypass"), default=False)
            )
        )
        req_guest_wake_enabled = (
            bool(guest_wake_enabled)
            if guest_wake_enabled is not None
            else (
                bool(guestWakeEnabled)
                if guestWakeEnabled is not None
                else _parse_bool_flag(request.headers.get("x-stt-guest-wake-enabled"), default=False)
            )
        )
        hdr_wake_words = request.headers.get("x-stt-guest-wake-words") or ""
        req_guest_wake_words: list[str] = (
            _parse_hotwords_str(guest_wake_words or guestWakeWords or hdr_wake_words) or []
        )
        req_overlap_sep = (
            bool(overlap_sep)
            if overlap_sep is not None
            else (
                bool(overlapSep)
                if overlapSep is not None
                else _parse_bool_flag(request.headers.get("x-stt-overlap-sep"), default=False)
            )
        )

        hdr_hw = request.headers.get("x-stt-hotwords") or request.headers.get("x-hotwords") or ""
        req_hotwords: list[str] | None = _parse_hotwords_str(hotwords or hdr_hw)

        req_sample_rate: int | None = sample_rate
        if req_sample_rate is None:
            raw_sr = (
                request.headers.get("x-audio-sample-rate")
                or request.headers.get("x-sample-rate")
                or ""
            ).strip()
            if raw_sr:
                try:
                    req_sample_rate = int(raw_sr)
                except ValueError as exc:
                    raise HTTPException(status_code=400, detail="invalid sample_rate header") from exc

        if trim_silence is not None:
            req_trim_silence = bool(trim_silence)
        else:
            req_trim_silence = _parse_bool_flag(
                request.headers.get("x-stt-trim-silence") or request.headers.get("x-trim-silence"),
                default=True,
            )

        max_raw_bytes = 24 * 1024 * 1024
        cl_raw = (request.headers.get("content-length") or "").strip()
        if cl_raw:
            try:
                if int(cl_raw) > max_raw_bytes:
                    raise HTTPException(status_code=413, detail="audio payload too large")
            except ValueError as exc:
                raise HTTPException(status_code=400, detail="invalid content-length") from exc

        chunks: list[bytes] = []
        total_read = 0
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
            if payload.get("backend"):
                req_backend = str(payload["backend"])
            if payload.get("language"):
                req_language = str(payload["language"])
            hw = payload.get("hotwords")
            if isinstance(hw, list):
                req_hotwords = [str(w).strip() for w in hw if str(w).strip()]
            elif isinstance(hw, str):
                req_hotwords = _parse_hotwords_str(hw)
            if payload.get("packId") or payload.get("pack_id"):
                req_pack_id = str(payload.get("packId") or payload.get("pack_id"))
            if payload.get("prompt"):
                req_prompt = str(payload["prompt"])
            if payload.get("session_id") or payload.get("sessionId"):
                req_session_id = str(payload.get("session_id") or payload.get("sessionId"))
            if payload.get("source"):
                req_source = str(payload["source"])
            if payload.get("lock_mode") or payload.get("lockMode"):
                req_lock_mode = str(payload.get("lock_mode") or payload.get("lockMode"))
            if "neural_vad" in payload:
                req_neural_vad = _parse_bool_flag(payload["neural_vad"], default=False)
            elif "neuralVad" in payload:
                req_neural_vad = _parse_bool_flag(payload["neuralVad"], default=False)
            if "speaker_lock" in payload:
                req_speaker_lock = _parse_bool_flag(payload["speaker_lock"], default=False)
            elif "speakerLock" in payload:
                req_speaker_lock = _parse_bool_flag(payload["speakerLock"], default=False)
            if "allow_enroll" in payload:
                req_allow_enroll = _parse_bool_flag(payload["allow_enroll"], default=True)
            elif "allowEnroll" in payload:
                req_allow_enroll = _parse_bool_flag(payload["allowEnroll"], default=True)
            if "guest_bypass" in payload:
                req_guest_bypass = _parse_bool_flag(payload["guest_bypass"], default=False)
            elif "guestBypass" in payload:
                req_guest_bypass = _parse_bool_flag(payload["guestBypass"], default=False)
            if "guest_wake_enabled" in payload:
                req_guest_wake_enabled = _parse_bool_flag(payload["guest_wake_enabled"], default=False)
            elif "guestWakeEnabled" in payload:
                req_guest_wake_enabled = _parse_bool_flag(payload["guestWakeEnabled"], default=False)
            gww = payload.get("guest_wake_words") if "guest_wake_words" in payload else payload.get("guestWakeWords")
            if isinstance(gww, list):
                req_guest_wake_words = [str(w).strip() for w in gww if str(w).strip()]
            elif isinstance(gww, str):
                req_guest_wake_words = _parse_hotwords_str(gww) or []
            if "overlap_sep" in payload:
                req_overlap_sep = _parse_bool_flag(payload["overlap_sep"], default=False)
            elif "overlapSep" in payload:
                req_overlap_sep = _parse_bool_flag(payload["overlapSep"], default=False)
            sr_val = payload.get("sample_rate") if "sample_rate" in payload else payload.get("sampleRate")
            if sr_val is not None:
                try:
                    req_sample_rate = int(sr_val)
                except (TypeError, ValueError) as exc:
                    raise HTTPException(status_code=400, detail="invalid sample_rate") from exc
            if "trim_silence" in payload:
                req_trim_silence = _parse_bool_flag(payload["trim_silence"], default=True)
            elif "trimSilence" in payload:
                req_trim_silence = _parse_bool_flag(payload["trimSilence"], default=True)
        else:
            audio_bytes = raw_body
            if not audio_bytes:
                raise HTTPException(status_code=400, detail="empty audio body")
            if "audio/wav" in content_type or "audio/x-wav" in content_type or "audio/wave" in content_type:
                input_format = "wav"
            elif "audio/pcm" in content_type or "application/octet-stream" in content_type:
                input_format = "pcm16"

        if len(audio_bytes) > 16 * 1024 * 1024:
            raise HTTPException(status_code=413, detail="audio payload too large")

        stt_cancel_gen = engine.stt.cancel_generation()
        if await request.is_disconnected():
            return Response(status_code=499)

        gate_enabled = req_neural_vad or req_speaker_lock or req_guest_bypass
        gate_res = None
        predecoded_samples = None
        original_duration_sec: float | None = None
        pre_vad_snr_ratio: float | None = None

        try:
            if gate_enabled:
                decoded_samples, original_duration_sec = await asyncio.to_thread(
                    decode_audio_to_16k_mono,
                    audio_bytes,
                    req_sample_rate,
                    input_format,
                )
                pre_vad_snr_ratio = estimate_audio_snr_ratio(decoded_samples, GATE_SAMPLE_RATE)
                gate_res = await asyncio.to_thread(
                    engine.speaker_gate.evaluate,
                    decoded_samples,
                    session_id=req_session_id,
                    mode=req_lock_mode,
                    allow_enroll=req_allow_enroll,
                    neural_vad=req_neural_vad,
                    speaker_lock=req_speaker_lock,
                    guest_bypass=req_guest_bypass,
                    allow_guest_wake=bool(req_guest_wake_enabled and req_guest_wake_words),
                    allow_tse=bool(req_overlap_sep),
                    source=req_source,
                )
                if gate_res.filtered:
                    if (
                        gate_res.guest_wake_candidate
                        and req_guest_wake_enabled
                        and req_guest_wake_words
                    ):
                        if await request.is_disconnected():
                            engine.speaker_gate.clear_pending_guest(
                                gate_res.session_id,
                                candidate_emb=gate_res.pending_guest_emb,
                            )
                            return Response(status_code=499)
                        wake_samples = (
                            gate_res.asr_samples
                            if gate_res.asr_samples is not None and gate_res.asr_samples.size > 0
                            else decoded_samples
                        )
                        # NEVER pass general tech/pack hotwords or extra prompt on guest_wake retry,
                        # preventing noise -> hotword echo -> self-triggered guest promotion loops.
                        wake_res = await asyncio.to_thread(
                            engine.stt.transcribe,
                            audio_bytes,
                            req_backend,
                            req_language,
                            [],
                            "",
                            sample_rate=req_sample_rate,
                            input_format=input_format,
                            prompt="",
                            trim_silence=(req_trim_silence and not gate_res.vad_applied),
                            cancel_gen=stt_cancel_gen,
                            predecoded_samples=wake_samples,
                            original_duration_sec=original_duration_sec,
                            skip_energy_gate=False,
                            max_hotwords=0,
                            speaker_verified=False,
                            snr_ratio=pre_vad_snr_ratio,
                        )
                        matched_wake = False
                        wake_kw = ""
                        wake_text = str(wake_res.get("text") or "").strip()
                        wake_clean = (
                            not wake_res.get("filtered")
                            and bool(wake_text)
                            and not is_hotword_echo_hallucination(wake_text, req_hotwords)
                            and detect_asr_hallucination(wake_text) is None
                        )
                        if wake_clean:
                            matched_wake, wake_kw = matches_guest_wake(
                                wake_text,
                                req_guest_wake_words,
                            )
                        if matched_wake:
                            promo = engine.speaker_gate.promote_pending_guest(
                                gate_res.session_id,
                                candidate_emb=gate_res.pending_guest_emb,
                            )
                            if promo.get("promoted"):
                                return JSONResponse(
                                    {
                                        **wake_res,
                                        **gate_res.to_stt_fields(),
                                        "filtered": False,
                                        "filterReason": "",
                                        "filter_reason": "",
                                        "lockState": "guest_active",
                                        "lockSource": "guest_window",
                                        "rejectedStreak": 0,
                                        "guestWakeMatched": wake_kw,
                                    }
                                )
                        engine.speaker_gate.clear_pending_guest(
                            gate_res.session_id,
                            candidate_emb=gate_res.pending_guest_emb,
                        )

                    dur_ms = int(round(original_duration_sec * 1000.0))
                    return JSONResponse(
                        {
                            "ok": True,
                            "text": "",
                            "rawText": "",
                            "raw_text": "",
                            "language": "",
                            "emotion": "",
                            **gate_res.to_stt_fields(),
                            "filter_reason": gate_res.filter_reason,
                            "degraded": False,
                            "backend": req_backend,
                            "engine": "speaker_gate",
                            "durationSec": round(original_duration_sec, 3),
                            "duration_ms": dur_ms,
                            "trimmed_ms": dur_ms,
                            "latencyMs": gate_res.latency_ms,
                            "latency_ms": gate_res.latency_ms,
                        }
                    )
                if (gate_res.tse_applied or gate_res.overlap_sliced) and gate_res.speech_samples.size > 0:
                    # Feed ONLY the VoxLock-extracted or sliced owner audio segments to ASR.
                    predecoded_samples = gate_res.speech_samples
                    original_duration_sec = float(gate_res.speech_samples.size) / float(GATE_SAMPLE_RATE)
                elif gate_res.asr_samples is not None and gate_res.asr_samples.size > 0:
                    # Feed ONLY the padded near-field dominant VAD spans to ASR so far-field
                    # TV/colleague chatter dropped during CAM++ verification cannot leak to STT.
                    predecoded_samples = gate_res.asr_samples
                else:
                    predecoded_samples = decoded_samples

            if await request.is_disconnected():
                return Response(status_code=499)

            effective_trim_silence = (
                False if (gate_res is not None and gate_res.vad_applied) else req_trim_silence
            )
            res = await asyncio.to_thread(
                engine.stt.transcribe,
                audio_bytes,
                req_backend,
                req_language,
                req_hotwords,
                req_pack_id,
                sample_rate=req_sample_rate,
                input_format=input_format,
                prompt=req_prompt,
                trim_silence=effective_trim_silence,
                cancel_gen=stt_cancel_gen,
                predecoded_samples=predecoded_samples,
                original_duration_sec=original_duration_sec,
                skip_energy_gate=False,
                speaker_verified=bool(
                    gate_res is not None
                    and not gate_res.filtered
                    and gate_res.speaker_score is not None
                ),
                snr_ratio=pre_vad_snr_ratio,
            )
            stt_filtered = bool(res.get("filtered"))
            stt_filter_reason = str(res.get("filterReason") or res.get("filter_reason") or "")
            final_text = str(res.get("text") or "").strip()
            if not final_text and not stt_filtered:
                stt_filtered = True
                stt_filter_reason = stt_filter_reason or "empty_transcript"
            if gate_res is not None:
                # If ASR rejected or returned empty on the exact turn that freshly enrolled
                # a dynamic session speaker, roll back ONLY that normalized session immediately.
                if (
                    stt_filtered
                    and gate_res.lock_source == "session"
                    and gate_res.speaker_score == 1.0
                ):
                    engine.speaker_gate.reset(
                        gate_res.session_id,
                        reason=f"stt_filtered_rollback:{stt_filter_reason or 'empty'}",
                    )
                    st_after = engine.speaker_gate.status(session_id=gate_res.session_id)
                    gate_fields = {
                        **gate_res.to_stt_fields(),
                        "lockState": st_after["lockState"],
                        "enrolledSpeechSec": st_after["enrolledSpeechSec"],
                        "lockSource": st_after["lockSource"],
                    }
                else:
                    gate_fields = gate_res.to_stt_fields()
                res = {**res, **gate_fields}
                if stt_filtered:
                    res["filtered"] = True
                    res["filterReason"] = stt_filter_reason
                    res["filter_reason"] = stt_filter_reason
                    res["text"] = ""
                    res["raw_text"] = ""
                    res["rawText"] = ""
                else:
                    res["filtered"] = False
                    res["filterReason"] = ""
                    res["filter_reason"] = ""
            else:
                st = engine.speaker_gate.status(session_id=req_session_id)
                dur_sec = float(res.get("durationSec") or 0.0)
                has_sp = bool(final_text) and not stt_filtered
                res = {
                    **res,
                    "filtered": stt_filtered,
                    "filterReason": stt_filter_reason if stt_filtered else "",
                    "filter_reason": stt_filter_reason if stt_filtered else "",
                    "hasSpeech": has_sp,
                    "speechSec": round(dur_sec, 3) if has_sp else 0.0,
                    "speechRatio": 1.0 if has_sp and dur_sec > 0.0 else 0.0,
                    "speakerScore": None,
                    "threshold": None,
                    "lockState": st["lockState"],
                    "enrolledSpeechSec": st["enrolledSpeechSec"],
                    "rejectedStreak": st["rejectedStreak"],
                    "ownerEnrolled": st["ownerEnrolled"],
                    "ownerSpeechSec": st["ownerSpeechSec"],
                    "lockSource": st["lockSource"],
                    "overlapSliced": False,
                    "tseApplied": False,
                    "tseBackend": "",
                    "tseLatencyMs": 0,
                }
                if stt_filtered:
                    res["text"] = ""
                    res["raw_text"] = ""
                    res["rawText"] = ""
            return JSONResponse(res)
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

    @app.post("/vad/turn_detect")
    async def vad_turn_detect(
        request: Request,
        sample_rate: int | None = Query(default=None),
        partial_text: str = Query(default=""),
        silence_ms: int | None = Query(default=None),
    ) -> JSONResponse:
        content_type = (request.headers.get("content-type") or "").lower()
        req_sample_rate: int | None = sample_rate
        if req_sample_rate is None:
            raw_sr = (
                request.headers.get("x-audio-sample-rate")
                or request.headers.get("x-sample-rate")
                or ""
            ).strip()
            if raw_sr:
                try:
                    req_sample_rate = int(raw_sr)
                except ValueError as exc:
                    raise HTTPException(status_code=400, detail="invalid sample_rate header") from exc

        req_silence_ms: int | None = silence_ms
        if req_silence_ms is None:
            raw_sm = (request.headers.get("x-silence-ms") or "").strip()
            if raw_sm:
                try:
                    req_silence_ms = int(raw_sm)
                except ValueError as exc:
                    raise HTTPException(status_code=400, detail="invalid silence_ms header") from exc

        req_partial_text = partial_text or (
            request.headers.get("x-partial-text") or ""
        )

        max_raw_bytes = 8 * 1024 * 1024
        chunks: list[bytes] = []
        total_read = 0
        async for chunk in request.stream():
            total_read += len(chunk)
            if total_read > max_raw_bytes:
                raise HTTPException(status_code=413, detail="audio payload too large")
            chunks.append(chunk)
        raw_body = b"".join(chunks)

        audio_bytes: bytes | None = None
        input_format = "auto"

        if "application/json" in content_type:
            try:
                payload = json.loads(raw_body.decode("utf-8")) if raw_body else {}
            except Exception as exc:
                raise HTTPException(status_code=400, detail=f"invalid json: {exc}") from exc
            if not isinstance(payload, dict):
                raise HTTPException(status_code=400, detail="json object expected")
            b64 = str(
                payload.get("audio_base64")
                or payload.get("audio_b64")
                or payload.get("audioBase64")
                or ""
            ).strip()
            if b64:
                try:
                    audio_bytes = base64.b64decode(b64)
                except Exception as exc:
                    raise HTTPException(status_code=400, detail=f"invalid base64: {exc}") from exc
            sr_val = payload.get("sample_rate") if "sample_rate" in payload else payload.get("sampleRate")
            if sr_val is not None:
                try:
                    req_sample_rate = int(sr_val)
                except (TypeError, ValueError) as exc:
                    raise HTTPException(status_code=400, detail="invalid sample_rate") from exc
            sm_val = payload.get("silence_ms") if "silence_ms" in payload else payload.get("silenceMs")
            if sm_val is not None:
                try:
                    req_silence_ms = int(sm_val)
                except (TypeError, ValueError) as exc:
                    raise HTTPException(status_code=400, detail="invalid silence_ms") from exc
            if "partial_text" in payload:
                req_partial_text = str(payload.get("partial_text") or "")
            elif "partialText" in payload:
                req_partial_text = str(payload.get("partialText") or "")
            req_fmt = str(payload.get("format") or payload.get("audio_format") or "").strip().lower()
            if audio_bytes:
                is_wav = len(audio_bytes) >= 12 and audio_bytes[:4] == b"RIFF" and audio_bytes[8:12] == b"WAVE"
                if req_fmt in ("wav", "audio/wav"):
                    input_format = "wav"
                elif req_fmt in ("pcm", "pcm16", "raw"):
                    input_format = "pcm16"
                    if req_sample_rate is None:
                        req_sample_rate = 16000
                elif is_wav:
                    input_format = "wav"
                else:
                    input_format = "pcm16"
                    if req_sample_rate is None:
                        req_sample_rate = 16000
        else:
            audio_bytes = raw_body if raw_body else None
            if "audio/wav" in content_type or "audio/x-wav" in content_type:
                input_format = "wav"
            else:
                input_format = "pcm16"

        try:
            res = await asyncio.to_thread(
                engine.turn_detector.detect,
                audio_bytes,
                sample_rate=req_sample_rate,
                input_format=input_format,
                partial_text=req_partial_text,
                silence_ms=req_silence_ms,
            )
            return JSONResponse(res)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            logger.exception("Turn detection failed: %s", exc)
            raise HTTPException(status_code=500, detail=str(exc)) from exc

    @app.get("/voices")
    def voices() -> JSONResponse:
        return JSONResponse(
            {
                "defaultVoiceId": engine.default_voice_id,
                "voiceAliases": engine.voice_aliases,
                "voices": engine.public_voices(),
                "emotions": [
                    {"id": eid, "label": ecfg.get("label", eid)}
                    for eid, ecfg in engine.emotions_by_id.items()
                ],
                "cues": engine.cues,
                "cueAliases": engine.cue_aliases,
            }
        )

    @app.post("/cancel")
    async def cancel_synthesis(
        request: Request,
        target: str | None = Query(default=None),
    ) -> JSONResponse:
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

        if not cancel_target:
            cancel_target = "all"
        if cancel_target not in ("all", "tts", "stt"):
            raise HTTPException(
                status_code=400,
                detail="target must be one of 'all', 'tts', or 'stt'",
            )

        tts_gen = engine.cancel_generation()
        stt_gen = engine.stt.cancel_generation()
        if cancel_target in ("all", "tts"):
            tts_gen = engine.bump_cancel()
        if cancel_target in ("all", "stt"):
            stt_gen = engine.stt.bump_cancel()

        logger.info(
            "Cancelled in-flight/queued voice work (target=%s, tts_gen=%d, stt_gen=%d)",
            cancel_target,
            tts_gen,
            stt_gen,
        )
        return JSONResponse(
            {
                "ok": True,
                "target": cancel_target,
                "generation": tts_gen,
                "tts_generation": tts_gen,
                "stt_generation": stt_gen,
            }
        )

    @app.post("/synthesize")
    async def synthesize(req: SynthesizeRequest, request: Request) -> Response:
        t0 = time.perf_counter()
        req_gen = engine.cancel_generation()
        if await request.is_disconnected():
            return Response(status_code=499)
        try:
            (
                wav_bytes,
                backend_name,
                duration_ms,
                ttfb_ms,
                resolved_voice,
                resolved_emotion,
            ) = await asyncio.to_thread(
                engine.synthesize_wav,
                req.text,
                req.voiceId,
                req.emotion,
                req.speed,
                req_gen,
            )
        except SynthesisCancelledError:
            return Response(status_code=499)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            logger.exception("Synthesis failed: %s", exc)
            raise HTTPException(status_code=500, detail=str(exc)) from exc

        synth_ms = int(round((time.perf_counter() - t0) * 1000.0))
        headers = {
            "X-TTS-Backend": backend_name,
            "X-TTS-Duration-Ms": str(duration_ms),
            "X-TTS-Latency-Ms": str(synth_ms),
            "X-TTS-TTFB-Ms": str(ttfb_ms),
            "X-TTS-Voice-Id": resolved_voice,
            "X-TTS-Emotion": resolved_emotion,
            "Cache-Control": "no-store",
        }
        return Response(content=wav_bytes, media_type="audio/wav", headers=headers)

    @app.post("/synthesize/stream")
    async def synthesize_stream(
        req: SynthesizeRequest,
        request: Request,
        format: str | None = Query(default=None, pattern="^(wav|pcm)$"),
    ) -> Response:
        """Stream low-latency chunked audio/wav (or raw audio/pcm) directly from Qwen3-TTS.

        Wire format:
          - `wav` (default): 44-byte RIFF/WAVE header (unknown length `0xFFFFFFFF`,
            mono 16-bit PCM @ `X-TTS-Sample-Rate` Hz) prepended to the first audio chunk,
            followed by raw `pcm_s16le` chunks at ~0.5s intervals.
          - `pcm`: raw `pcm_s16le` chunks with no header.
        """
        t0 = time.perf_counter()
        req_gen = engine.cancel_generation()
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
            (
                backend,
                cleaned,
                resolved_voice,
                voice_cfg,
                resolved_emotion,
                emotion_cfg,
                clamped_speed,
            ) = await asyncio.to_thread(
                engine.prepare_request,
                req.text,
                req.voiceId,
                req.emotion,
                req.speed,
            )
        except ValueError as exc:
            _release_use()
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except Exception as exc:
            _release_use()
            raise HTTPException(status_code=500, detail=str(exc)) from exc

        backend_name = backend.name
        gain_db = float(emotion_cfg.get("gainDb", 0.0))

        local_cancel = threading.Event()

        def is_cancelled() -> bool:
            return local_cancel.is_set() or engine.cancel_generation() != req_gen

        loop = asyncio.get_running_loop()
        # Deep bounded queue (~128s of 0.5s chunks) decouples MLX GPU generation from
        # downstream HTTP backpressure so METAL_LOCK is released as soon as synthesis finishes.
        queue: asyncio.Queue[tuple[str, Any]] = asyncio.Queue(maxsize=256)

        async def _try_put(item: tuple[str, Any]) -> bool:
            try:
                await asyncio.wait_for(queue.put(item), timeout=0.1)
                return True
            except asyncio.TimeoutError:
                return False

        async def _force_put(item: tuple[str, Any]) -> bool:
            try:
                queue.put_nowait(item)
                return True
            except asyncio.QueueFull:
                try:
                    queue.get_nowait()
                except asyncio.QueueEmpty:
                    pass
                try:
                    queue.put_nowait(item)
                    return True
                except asyncio.QueueFull:
                    return False

        def _safe_enqueue(
            item: tuple[str, Any],
            terminal: bool = False,
            max_stall_sec: float = 3.0,
        ) -> bool:
            if loop.is_closed():
                return False
            deadline = time.monotonic() + max_stall_sec
            while not loop.is_closed():
                if not terminal and is_cancelled():
                    return False
                try:
                    fut = asyncio.run_coroutine_threadsafe(_try_put(item), loop)
                except RuntimeError:
                    # Event loop is already closed.
                    return False
                try:
                    if fut.result(timeout=0.5):
                        return True
                except concurrent.futures.TimeoutError:
                    fut.cancel()
                    if not terminal and is_cancelled():
                        return False
                    if not terminal and time.monotonic() >= deadline:
                        logger.warning("Aborting stalled TTS stream enqueue after %.1fs", max_stall_sec)
                        return False
                    continue
                except (concurrent.futures.CancelledError, RuntimeError):
                    return False
                except Exception:
                    return False
                if terminal:
                    try:
                        fut_force = asyncio.run_coroutine_threadsafe(_force_put(item), loop)
                        return bool(fut_force.result(timeout=0.5))
                    except Exception:
                        return False
                if time.monotonic() >= deadline:
                    logger.warning("Aborting TTS stream due to downstream queue stall (%.1fs)", max_stall_sec)
                    return False
            return False

        def _apply_tail_fade_out(samples: np.ndarray, sr_val: int) -> np.ndarray:
            if samples.size <= 1:
                return samples
            out = samples.copy()
            fade_out = min(int(sr_val * 0.012), out.size)
            if fade_out > 1:
                ramp = 0.5 * (1.0 + np.cos(np.linspace(0.0, np.pi, fade_out, dtype=np.float32)))
                out[-fade_out:] *= ramp
            return out

        def _producer() -> None:
            stream_gen: Any = None
            tail_carry: np.ndarray | None = None
            tail_sr = OUTPUT_SAMPLE_RATE
            try:
                stream_gen = backend.synthesize_stream(
                    text=cleaned,
                    voice_cfg=voice_cfg,
                    emotion_cfg=emotion_cfg,
                    speed=clamped_speed,
                    is_cancelled=is_cancelled,
                )
                for idx, (chunk, chunk_sr) in enumerate(stream_gen):
                    if is_cancelled():
                        raise SynthesisCancelledError("cancelled before chunk emission")
                    out_sr = chunk_sr
                    out_chunk = chunk
                    if stream_fmt == "pcm" and out_sr != OUTPUT_SAMPLE_RATE:
                        out_chunk = _resample_mono_float(out_chunk, out_sr, OUTPUT_SAMPLE_RATE)
                        out_sr = OUTPUT_SAMPLE_RATE
                    conditioned = _soft_limit_chunk(
                        out_chunk,
                        out_sr,
                        gain_db=gain_db,
                        apply_fade_in=(idx == 0),
                    )
                    if is_cancelled():
                        raise SynthesisCancelledError("cancelled before pcm enqueue")
                    if conditioned.size == 0:
                        continue

                    if tail_carry is not None and tail_carry.size > 0:
                        if tail_sr == out_sr:
                            conditioned = np.concatenate([tail_carry, conditioned])
                            tail_carry = None
                        else:
                            flush_bytes = _float_to_pcm16_bytes(tail_carry)
                            tail_carry = None
                            if flush_bytes and not _safe_enqueue(("chunk", (flush_bytes, tail_sr))):
                                raise SynthesisCancelledError("cancelled while enqueueing pcm chunk")

                    # Retain only a tiny 12ms tail so we can apply a smooth fade-out on EOF
                    # without adding latency to TTFB.
                    fade_hold = min(int(out_sr * 0.012), conditioned.size // 4)
                    if fade_hold > 1 and conditioned.size > fade_hold * 2:
                        emit_part = conditioned[:-fade_hold]
                        tail_carry = conditioned[-fade_hold:].copy()
                        tail_sr = out_sr
                    else:
                        emit_part = np.zeros(0, dtype=np.float32)
                        tail_carry = conditioned.copy()
                        tail_sr = out_sr

                    if emit_part.size > 0:
                        pcm_bytes = _float_to_pcm16_bytes(emit_part)
                        if pcm_bytes:
                            if not _safe_enqueue(("chunk", (pcm_bytes, out_sr))):
                                raise SynthesisCancelledError("cancelled while enqueueing pcm chunk")

                if tail_carry is not None and tail_carry.size > 0 and not is_cancelled():
                    faded_tail = _apply_tail_fade_out(tail_carry, tail_sr)
                    pcm_bytes = _float_to_pcm16_bytes(faded_tail)
                    if pcm_bytes:
                        if not _safe_enqueue(("chunk", (pcm_bytes, tail_sr))):
                            raise SynthesisCancelledError("cancelled while enqueueing final pcm chunk")
                _safe_enqueue(("done", None), terminal=True)
            except SynthesisCancelledError as exc:
                _safe_enqueue(("cancelled", exc), terminal=True)
            except Exception as exc:
                _safe_enqueue(("error", exc), terminal=True)
            finally:
                # Guarantee generator cleanup runs deterministically so MLX mx.clear_cache
                # monkey-patch is restored and METAL_LOCK is released immediately on cancel/error.
                if stream_gen is not None and hasattr(stream_gen, "close"):
                    try:
                        stream_gen.close()
                    except Exception:
                        pass
                _release_use()

        worker = threading.Thread(target=_producer, name="tts-stream-worker", daemon=True)
        try:
            worker.start()
        except Exception as exc:
            _release_use()
            raise HTTPException(status_code=500, detail=str(exc)) from exc

        def _log_stream_telemetry(
            *,
            ttfb_ms_val: int,
            pcm_bytes_total: int,
            chunk_count: int,
            cancelled_flag: bool,
            sr_val: int,
        ) -> None:
            total_sec = max(0.0, time.perf_counter() - t0)
            total_ms = int(round(total_sec * 1000.0))
            bytes_per_sec = float(sr_val * 2) if sr_val > 0 else 0.0
            audio_sec = (pcm_bytes_total / bytes_per_sec) if bytes_per_sec > 0.0 else 0.0
            rtf = (total_sec / audio_sec) if audio_sec > 0.0 else 0.0
            logger.info(
                "TTS stream done: backend=%s voice=%s ttfb_ms=%d total_ms=%d audio_sec=%.2f rtf=%.2f chunks=%d cancelled=%s",
                backend_name,
                resolved_voice,
                ttfb_ms_val,
                total_ms,
                audio_sec,
                rtf,
                chunk_count,
                cancelled_flag,
            )

        # Wait for the first playable chunk so TTFB is real and pre-first-byte errors return proper status codes
        first_chunk_bytes: bytes | None = None
        sample_rate = OUTPUT_SAMPLE_RATE
        while True:
            if await request.is_disconnected():
                local_cancel.set()
                _log_stream_telemetry(
                    ttfb_ms_val=0,
                    pcm_bytes_total=0,
                    chunk_count=0,
                    cancelled_flag=True,
                    sr_val=sample_rate,
                )
                return Response(status_code=499)
            try:
                kind, payload = await asyncio.wait_for(queue.get(), timeout=0.1)
            except asyncio.TimeoutError:
                continue
            if kind == "chunk":
                first_chunk_bytes, sample_rate = payload
                break
            if kind == "cancelled":
                _log_stream_telemetry(
                    ttfb_ms_val=0,
                    pcm_bytes_total=0,
                    chunk_count=0,
                    cancelled_flag=True,
                    sr_val=sample_rate,
                )
                return Response(status_code=499)
            if kind == "error":
                logger.exception("Streaming synthesis failed: %s", payload)
                raise HTTPException(status_code=500, detail=str(payload))
            if kind == "done":
                raise HTTPException(status_code=500, detail="TTS backend produced empty audio")

        ttfb_ms = int(round((time.perf_counter() - t0) * 1000.0))

        async def _body_iterator():
            stream_chunks = 0
            stream_pcm_bytes = 0
            stream_cancelled = False
            stream_completed = False
            stream_errored = False
            try:
                if await request.is_disconnected() or is_cancelled():
                    stream_cancelled = True
                    local_cancel.set()
                    return
                if stream_fmt == "wav":
                    header = _build_streaming_wav_header(sample_rate=sample_rate)
                    if first_chunk_bytes:
                        stream_chunks += 1
                        stream_pcm_bytes += len(first_chunk_bytes)
                    yield header + (first_chunk_bytes or b"")
                else:
                    if first_chunk_bytes:
                        stream_chunks += 1
                        stream_pcm_bytes += len(first_chunk_bytes)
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
                _log_stream_telemetry(
                    ttfb_ms_val=ttfb_ms,
                    pcm_bytes_total=stream_pcm_bytes,
                    chunk_count=stream_chunks,
                    cancelled_flag=stream_cancelled,
                    sr_val=sample_rate,
                )

        media_type = (
            "audio/wav"
            if stream_fmt == "wav"
            else f"audio/pcm;rate={sample_rate};channels=1;encoding=signed-integer;bits=16"
        )
        headers = {
            "X-TTS-Backend": backend_name,
            "X-TTS-TTFB-Ms": str(ttfb_ms),
            "X-TTS-Voice-Id": resolved_voice,
            "X-TTS-Emotion": resolved_emotion,
            "X-TTS-Sample-Rate": str(sample_rate),
            "X-TTS-Channels": "1",
            "X-TTS-Bits-Per-Sample": "16",
            "X-TTS-Stream-Format": stream_fmt,
            "X-Audio-Sample-Rate": str(sample_rate),
            "X-Audio-Channels": "1",
            "X-Audio-Bits": "16",
            "Cache-Control": "no-store",
        }
        return StreamingResponse(_body_iterator(), media_type=media_type, headers=headers)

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


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="AGY-Pet local moe emotional TTS server")
    parser.add_argument("--host", default="127.0.0.1", help="Bind host (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=17389, help="Bind port (default: 17389)")
    parser.add_argument(
        "--backend",
        default="auto",
        choices=["auto", "kokoro", "mlx", "say", "sapi"],
        help="TTS backend to use (default: auto)",
    )
    parser.add_argument(
        "--model-dir",
        type=Path,
        default=_resolve_models_dir(),
        help="Directory containing local neural TTS models (defaults to AGY_PET_MODELS_DIR or ./models)",
    )
    parser.add_argument(
        "--voices-file",
        type=Path,
        default=DEFAULT_VOICES_FILE,
        help="Path to voices.json preset catalog",
    )
    parser.add_argument(
        "--threads",
        type=int,
        default=4,
        help="CPU inference threads for ONNX Runtime (default: 4)",
    )
    parser.add_argument(
        "--lazy",
        action="store_true",
        help="Start HTTP server with 0MB model memory and load TTS/STT lazily on demand",
    )
    parser.add_argument(
        "--tts-idle-unload-sec",
        type=int,
        default=DEFAULT_TTS_IDLE_UNLOAD_SEC,
        help="Unload TTS model after N seconds of inactivity (default: 180)",
    )
    parser.add_argument(
        "--stt-idle-unload-sec",
        type=int,
        default=DEFAULT_STT_IDLE_UNLOAD_SEC,
        help=f"Unload STT model after N seconds of inactivity (default: {DEFAULT_STT_IDLE_UNLOAD_SEC})",
    )
    parser.add_argument(
        "--parent-pid",
        type=int,
        default=0,
        help="Optional parent agy-petd PID; auto-exits immediately if parent dies",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if not _is_loopback_host_header(args.host) and not os.environ.get("AGYPET_VOICE_TOKEN", "").strip():
        logger.error("Refusing to bind non-loopback host %r without AGYPET_VOICE_TOKEN", args.host)
        return 2
    engine = VoiceEngine(
        voices_file=args.voices_file.resolve(),
        models_dir=args.model_dir.resolve(),
        requested_backend=args.backend,
        num_threads=max(1, args.threads),
        lazy=bool(args.lazy),
        tts_idle_unload_sec=max(15, int(args.tts_idle_unload_sec)),
        stt_idle_unload_sec=max(15, int(args.stt_idle_unload_sec)),
    )

    server_holder: dict[str, uvicorn.Server] = {}

    def _trigger_shutdown() -> None:
        srv = server_holder.get("server")
        if srv is not None:
            srv.should_exit = True

    app = create_app(engine, shutdown_callback=_trigger_shutdown)
    config = uvicorn.Config(
        app=app,
        host=args.host,
        port=args.port,
        log_level="warning",
        access_log=False,
    )
    server = uvicorn.Server(config)
    server_holder["server"] = server

    # Parent-PID watchdog: even if agy-petd is hard-killed (SIGKILL), voice-engine exits within 1s
    # so Python/Metal GPU never remains as an orphan process.
    parent_pid = int(getattr(args, "parent_pid", 0) or 0)
    if parent_pid > 1:
        def _watch_parent() -> None:
            while not server.should_exit:
                time.sleep(1.0)
                parent_dead = False
                if os.name != "nt":
                    if os.getppid() == 1:
                        parent_dead = True
                    else:
                        try:
                            os.kill(parent_pid, 0)
                        except ProcessLookupError:
                            parent_dead = True
                        except PermissionError:
                            pass
                else:
                    try:
                        os.kill(parent_pid, 0)
                    except OSError:
                        parent_dead = True
                if parent_dead:
                    logger.info("Parent agy-petd (pid=%d) exited; terminating voice-engine cleanly.", parent_pid)
                    server.should_exit = True
                    time.sleep(2.0)
                    os._exit(0)

        threading.Thread(target=_watch_parent, name="parent-pid-watchdog", daemon=True).start()

    metal_active_mb, metal_peak_mb, metal_cache_mb = _get_metal_memory_mb(
        mlx_active=(engine.active_backend is not None and engine.active_backend.name == "mlx")
    )
    logger.info(
        "Starting AGY-Pet voice-engine on http://%s:%d (backend=%s, lazy=%s, ttsIdle=%ds, sttIdle=%ds, rss=%.1fMB, metal=%.1f/%.1f/%.1fMB)",
        args.host,
        args.port,
        engine.active_backend.name if engine.active_backend else engine.preferred_backend_name(),
        engine.lazy,
        engine._tts_idle_unload_sec,
        engine.stt._idle_unload_sec,
        get_rss_mb(),
        metal_active_mb,
        metal_cache_mb,
        metal_peak_mb,
    )
    try:
        server.run()
    finally:
        engine.unload()
        logger.info("AGY-Pet voice-engine stopped cleanly.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
