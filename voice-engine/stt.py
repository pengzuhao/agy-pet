#!/usr/bin/env python3
"""Local on-demand high-accuracy STT engine for AGY-Pet.

Supports pluggable local ASR backends sharing `voice-engine`'s virtualenv and
process-wide MLX Metal lock, with lazy loading and independent idle unloading
so standby memory overhead stays at 0 MB:

  1. qwen3_asr  (mlx-community/Qwen3-ASR-0.6B-8bit via mlx-audio, ~700MB disk,
                 fast on Apple Silicon, strong ZH+EN code-switching & hotwords)
  2. sensevoice (optional ultra-lightweight fallback: MLX SenseVoiceSmall or
                 sherpa-onnx int8 CPU SenseVoiceSmall, ~230MB)
"""

from __future__ import annotations

import gc
import importlib.util
import io
import logging
import math
import os
import re
import sys
import threading
import time
import unicodedata
from collections.abc import Callable
from fractions import Fraction
from pathlib import Path
from typing import Any

import numpy as np
import soundfile as sf

logger = logging.getLogger("agy-pet.voice-engine.stt")

STT_SAMPLE_RATE = 16000


def _resolve_default_stt_idle_unload_sec() -> int:
    raw = os.environ.get("AGY_PET_STT_IDLE_UNLOAD_SEC", "").strip()
    if raw:
        try:
            return max(15, int(raw))
        except ValueError:
            pass
    return 300


DEFAULT_STT_IDLE_UNLOAD_SEC = _resolve_default_stt_idle_unload_sec()
DEFAULT_STT_LANGUAGE = "zh"
DEFAULT_MLX_CACHE_LIMIT_MB = 64
DEFAULT_MAX_HOTWORDS = 15
DEFAULT_TRIM_PAD_MS = 180.0
DEFAULT_SEGMENT_MAX_SEC = 25.0

_FORCE_AUTO_LANGUAGE_ALIASES = frozenset({"force-auto", "detect", "none"})
_AUTO_LANGUAGE_ALIASES = frozenset({"", "auto", "zh-en", "mixed"})
_MANDARIN_LANGUAGE_ALIASES = frozenset(
    {"", "auto", "zh-en", "mixed", "zh", "zh-cn", "zh-hans", "chinese", "mandarin", "cmn"}
)


def _resolve_default_stt_language() -> str:
    raw = os.environ.get("AGY_PET_STT_LANGUAGE", "").strip()
    return raw or DEFAULT_STT_LANGUAGE


def resolve_qwen3_language(language: str | None) -> str | None:
    """Resolve Qwen3-ASR forced language, locking Mandarin+English code-switching by default.

    Qwen3-ASR 0.6B runs free 30-language LID when ``language=None``, which frequently
    misclassifies short Mandarin utterances as Cantonese (e.g. ``見唔到啊！``).
    Forcing ``"Chinese"`` injects ``language Chinese<asr_text>`` while still retaining
    code-switched English technical terms guided by hotwords & system_prompt.
    Callers can explicitly opt into free LID with ``language="force_auto"`` (or env
    ``AGY_PET_STT_LANGUAGE=force_auto``), or pass any supported language such as
    ``"English"`` / ``"Cantonese"`` / ``"Japanese"``.
    """
    raw = (language or "").strip()
    norm = raw.lower().replace("_", "-")
    if norm in _FORCE_AUTO_LANGUAGE_ALIASES:
        return None
    if norm in _AUTO_LANGUAGE_ALIASES:
        raw = _resolve_default_stt_language()
        norm = raw.lower().replace("_", "-")
        if norm in _FORCE_AUTO_LANGUAGE_ALIASES:
            return None
    if norm in _MANDARIN_LANGUAGE_ALIASES:
        return "Chinese"
    return raw


def resolve_sensevoice_language(language: str | None) -> str:
    """Resolve SenseVoice language tag, defaulting to ``"zh"`` unless explicitly overridden."""
    raw = (language or "").strip()
    norm = raw.lower().replace("_", "-")
    if norm in _FORCE_AUTO_LANGUAGE_ALIASES:
        return "auto"
    if norm in _AUTO_LANGUAGE_ALIASES:
        raw = _resolve_default_stt_language()
        norm = raw.lower().replace("_", "-")
        if norm in _FORCE_AUTO_LANGUAGE_ALIASES:
            return "auto"
    if norm in _MANDARIN_LANGUAGE_ALIASES:
        return "zh"
    return norm


class STTCancelledError(Exception):
    """Raised when an in-flight or queued STT transcription is cancelled."""


DEFAULT_SLIM_HOTWORDS: list[str] = [
    "AGY-Pet",
    "Antigravity",
    "GitHub",
    "PR",
    "API",
    "Docker",
    "Kubernetes",
    "K8s",
    "Cursor",
    "Bug",
    "Commit",
    "Deploy",
    "Swift",
    "Go",
    "Python",
]

DEFAULT_TECH_HOTWORDS: list[str] = [
    "Antigravity",
    "AGY-Pet",
    "大肥鱼",
    "DeepSeek",
    "Grok",
    "Grok 娘",
    "Claude",
    "Claude 大小姐",
    "Gemini",
    "Gemini 娘",
    "GPT",
    "GPT 大小姐",
    "G姐",
    "千问娘",
    "Qwen",
    "Qwen3",
    "美女豆姐",
    "豆姐",
    "憨批豆包",
    "豆包",
    "Kubernetes",
    "K8s",
    "Docker",
    "GitHub",
    "PR",
    "API",
    "CPU",
    "RAM",
    "MLX",
    "Daemon",
    "Cursor",
    "Bug",
    "Commit",
    "Deploy",
    "Swift",
    "Go",
    "Python",
    "SSE",
    "Pod",
    "MCP",
]

_PACK_HOTWORD_BOOST: dict[str, tuple[str, ...]] = {
    "dafeiyu": ("大肥鱼", "DeepSeek"),
    "grok-chan": ("Grok", "Grok 娘"),
    "claude-ojou": ("Claude", "Claude 大小姐"),
    "gemini-chan": ("Gemini", "Gemini 娘"),
    "gemini-violet": ("Gemini", "Gemini 娘"),
    "gpt-dragon": ("GPT", "GPT 大小姐", "G姐"),
    "qwen-chan": ("千问娘", "Qwen", "Qwen3"),
    "doujie-heisi": ("美女豆姐", "豆姐"),
    "doubao-hanpi": ("憨批豆包", "豆包"),
}

# Deterministic homophone corrections applied after ASR decoding across all backends.
_STT_CORRECTIONS: tuple[tuple[str, str], ...] = (
    # dafeiyu / DeepSeek
    ("大飞鱼", "大肥鱼"),
    ("大非鱼", "大肥鱼"),
    ("大费鱼", "大肥鱼"),
    ("大废鱼", "大肥鱼"),
    ("大菲鱼", "大肥鱼"),
    ("迪普西克", "DeepSeek"),
    ("迪普希克", "DeepSeek"),
    # grok-chan
    ("格儿呵", "Grok"),
    ("格尔呵", "Grok"),
    ("格而呵", "Grok"),
    ("格洛克", "Grok"),
    ("格罗克", "Grok"),
    ("格若克", "Grok"),
    ("格尔克", "Grok"),
    # claude-ojou
    ("克劳德", "Claude"),
    ("克洛德", "Claude"),
    ("克罗德", "Claude"),
    ("可劳德", "Claude"),
    # gemini-chan / gemini-violet
    ("杰米尼", "Gemini"),
    ("杰米奈", "Gemini"),
    ("吉米尼", "Gemini"),
    ("吉米奈", "Gemini"),
    ("洁米尼", "Gemini"),
    ("伽米尼", "Gemini"),
    ("格米尼", "Gemini"),
    ("哲米尼", "Gemini"),
    # gpt-dragon
    ("吉皮提", "GPT"),
    ("鸡皮提", "GPT"),
    ("基皮提", "GPT"),
    ("记皮提", "GPT"),
    ("极皮提", "GPT"),
    ("鸡屁踢", "GPT"),
    ("吉屁踢", "GPT"),
    # qwen-chan
    ("千文娘", "千问娘"),
    ("千吻娘", "千问娘"),
    ("千闻娘", "千问娘"),
    ("牵问娘", "千问娘"),
    ("浅问娘", "千问娘"),
    ("前问娘", "千问娘"),
    ("钱问娘", "千问娘"),
    ("通义千文", "通义千问"),
    # doujie-heisi
    ("美女逗姐", "美女豆姐"),
    ("美女斗姐", "美女豆姐"),
    ("美女窦姐", "美女豆姐"),
    ("逗姐", "豆姐"),
    ("斗姐", "豆姐"),
    ("窦姐", "豆姐"),
    # doubao-hanpi
    ("憨皮豆包", "憨批豆包"),
    ("汉批豆包", "憨批豆包"),
    ("韩批豆包", "憨批豆包"),
    ("含批豆包", "憨批豆包"),
    ("憨屁豆包", "憨批豆包"),
    ("憨逼豆包", "憨批豆包"),
    ("憨批豆宝", "憨批豆包"),
)

_GOOGLE_PRODUCT_FOLLOW_NEG = (
    r"(?!\s*(?:浏览器|云|搜索|搜|翻译|地图|邮箱|账号|商店|文档|网盘|表格|幻灯片|"
    r"相册|日历|学术|服务|官方|公司|模型|插件|输入法|框架|字体|分析|广告|地球|"
    r"新闻|语音|助手|AI|Gemini|Chrome|Cloud|Drive|Docs|Mail|Maps?|Pay|Play|"
    r"Pixel|Android|YouTube|Flutter))"
)

_CLOUD_TECH_FOLLOW_NEG = (
    r"(?!\s*(?:front|flare|native|run|build|sql|storage|watch|trail|"
    r"formation|init|drive|sync|backup|server|service|computing|platform))"
)

_STT_REGEX_CORRECTIONS: tuple[tuple[re.Pattern[str], str], ...] = (
    # Brand & bilingual core
    (re.compile(r"(?i)(?<![A-Za-z0-9_])agy[\s-]*pet(?![A-Za-z0-9_])"), "AGY-Pet"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])anti\s*gravity(?![A-Za-z0-9_])"), "Antigravity"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])deep\s*(?:seek|sick)(?![A-Za-z0-9_])"), "DeepSeek"),
    # grok-chan
    (re.compile(r"(?i)gru\s*克"), "Grok"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])(?:grock|grook|grok)(?![A-Za-z0-9_])"), "Grok"),
    (re.compile(r"谷歌\s*娘"), "Grok 娘"),
    (
        re.compile(
            r"(?i)(切换到|切到|切换成|换成|换到|召唤|唤醒|叫一下)\s*谷歌"
            + _GOOGLE_PRODUCT_FOLLOW_NEG
        ),
        r"\1Grok",
    ),
    # claude-ojou
    (re.compile(r"(?i)(?<![A-Za-z0-9_])(?:claud|clode|claude)(?![A-Za-z0-9_])"), "Claude"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])cloud\s*大小姐"), "Claude 大小姐"),
    (
        re.compile(
            r"(?i)(切换到|切到|切换成|换成|换到|召唤|唤醒|叫一下)\s*cloud(?![A-Za-z0-9_])"
            + _CLOUD_TECH_FOLLOW_NEG
        ),
        r"\1Claude",
    ),
    # gemini-chan / gemini-violet
    (
        re.compile(r"(?i)(?<![A-Za-z0-9_])(?:gemeni|jemini|geminy|geminai|gemini)(?![A-Za-z0-9_])"),
        "Gemini",
    ),
    # gpt-dragon
    (re.compile(r"(?i)(?<![A-Za-z0-9_])chat\s*gpt(?![A-Za-z0-9_])"), "ChatGPT"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])(?:g\s*p\s*t|j\s*p\s*t)(?![A-Za-z0-9_])"), "GPT"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])gbt\s*大小姐"), "GPT 大小姐"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])g\s*姐"), "G姐"),
    # qwen-chan
    (re.compile(r"(?i)(?<![A-Za-z0-9_])q\s*wen\s*3(?![A-Za-z0-9_])"), "Qwen3"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])q\s*wen(?![A-Za-z0-9_])"), "Qwen"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])q\s*问\s*娘"), "千问娘"),
    (
        re.compile(
            r"(切换到|切到|切换成|换成|换到|召唤|唤醒|叫一下)\s*(?:千文|千闻|千吻|浅问|前问|钱问)(?!\s*(?:字|篇|条|行))"
        ),
        r"\1千问",
    ),
    # doujie-heisi / doubao-hanpi
    (re.compile(r"美女\s*豆姐"), "美女豆姐"),
    (re.compile(r"憨批\s*豆包"), "憨批豆包"),
    (re.compile(r"(切换到|切到|切换成|换成|换到|召唤|唤醒|叫一下)\s*豆宝"), r"\1豆包"),
)

# Active-pack-scoped vocative rules for ambiguous words ("谷歌", "Cloud", "鸡姐", "千文"),
# so general dev/product terms are never rewritten out of context.
_VOCATIVE_PREFIX = r"^((?:嗨|嘿|喂|你好|哈喽|早安|晚安|哎|诶)?[，,、\s]*)"
_VOCATIVE_SUFFIX = r"(?=(?:$|[，,。！!？?\s]|啊|呀|呐|呢|啦|嘛|你|帮我|给我|在吗|出来|过来|快))"

_PACK_VOCATIVE_CORRECTIONS: dict[str, tuple[re.Pattern[str], str]] = {
    "grok-chan": (
        re.compile(
            r"(?i)" + _VOCATIVE_PREFIX + r"谷歌" + _VOCATIVE_SUFFIX + _GOOGLE_PRODUCT_FOLLOW_NEG
        ),
        r"\1Grok",
    ),
    "claude-ojou": (
        re.compile(
            r"(?i)"
            + _VOCATIVE_PREFIX
            + r"cloud(?![A-Za-z0-9_])"
            + _VOCATIVE_SUFFIX
            + _CLOUD_TECH_FOLLOW_NEG
        ),
        r"\1Claude",
    ),
    "gpt-dragon": (
        re.compile(_VOCATIVE_PREFIX + r"(?:鸡姐|基姐|吉姐|机姐)" + _VOCATIVE_SUFFIX),
        r"\1G姐",
    ),
    "qwen-chan": (
        re.compile(
            _VOCATIVE_PREFIX
            + r"(?:千文|千闻|千吻|浅问|前问|钱问)"
            + _VOCATIVE_SUFFIX
            + r"(?!\s*(?:字|篇|条|行))"
        ),
        r"\1千问",
    ),
}

_SPACING_NORMALIZATIONS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"(?i)(?<![A-Za-z0-9_])grok\s*娘"), "Grok 娘"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])claude\s*大小姐"), "Claude 大小姐"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])gemini\s*娘"), "Gemini 娘"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])gemini\s*大小姐"), "Gemini 大小姐"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_])gpt\s*大小姐"), "GPT 大小姐"),
)

# Strip SenseVoice / ASR control tags such as <|zh|><|NEUTRAL|><|Speech|><|woitn|>
_CONTROL_TAG_RE = re.compile(r"<\|[^|>]+\|>")
_MULTI_SPACE_RE = re.compile(r"\s+")


def _configure_mlx_limits() -> None:
    if "mlx.core" not in sys.modules:
        return
    try:
        import mlx.core as mx

        limit_mb = int(os.environ.get("AGY_PET_MLX_CACHE_LIMIT_MB", str(DEFAULT_MLX_CACHE_LIMIT_MB)))
        limit_bytes = max(0, limit_mb) * 1024 * 1024
        if hasattr(mx, "set_cache_limit"):
            mx.set_cache_limit(limit_bytes)
        elif hasattr(mx, "metal") and hasattr(mx.metal, "set_cache_limit"):
            mx.metal.set_cache_limit(limit_bytes)
    except Exception:
        pass


def _synchronize_mlx() -> None:
    mx = sys.modules.get("mlx.core")
    if mx is None:
        return
    try:
        if hasattr(mx, "synchronize"):
            mx.synchronize()
    except Exception:
        pass


def _clear_mlx_cache() -> None:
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


def _configure_tqdm_lock() -> None:
    """Use a threading RLock for tqdm so MLX/HF loads never spawn multiprocessing.resource_tracker."""
    os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
    try:
        if "tqdm" in sys.modules:
            if sys.modules["tqdm"] is None:
                return
        elif importlib.util.find_spec("tqdm") is None:
            return
        import tqdm

        tqdm.tqdm.set_lock(threading.RLock())
    except Exception:
        pass


def _decode_audio_to_16k_mono(
    audio_bytes: bytes,
    sample_rate: int | None = None,
    input_format: str = "auto",
) -> tuple[np.ndarray, float]:
    """Decode WAV or raw PCM16 bytes into mono float32 16kHz numpy array and return (samples, duration_sec)."""
    if not audio_bytes:
        return np.zeros(0, dtype=np.float32), 0.0

    fmt = (input_format or "auto").strip().lower()
    looks_like_wav = (
        len(audio_bytes) >= 12
        and audio_bytes[:4] == b"RIFF"
        and audio_bytes[8:12] == b"WAVE"
    )

    arr: np.ndarray
    sr: int

    if fmt == "wav":
        try:
            with io.BytesIO(audio_bytes) as bio:
                samples, sr_raw = sf.read(bio, dtype="float32", always_2d=False)
            arr = np.asarray(samples, dtype=np.float32)
            sr = int(sr_raw)
        except Exception as exc:
            raise ValueError(f"invalid wav audio: {exc}") from exc
    elif fmt == "pcm16" and not looks_like_wav:
        sr = int(sample_rate or STT_SAMPLE_RATE)
        if sr <= 0 or sr > 192000:
            raise ValueError(f"invalid sample_rate: {sr}")
        usable = len(audio_bytes) - (len(audio_bytes) % 2)
        if usable <= 0:
            return np.zeros(0, dtype=np.float32), 0.0
        arr = np.frombuffer(audio_bytes[:usable], dtype="<i2").astype(np.float32) / 32768.0
    else:
        try:
            with io.BytesIO(audio_bytes) as bio:
                samples, sr_raw = sf.read(bio, dtype="float32", always_2d=False)
            arr = np.asarray(samples, dtype=np.float32)
            sr = int(sr_raw)
        except Exception as exc:
            # Explicit corrupt RIFF header should fail cleanly rather than decode garbage as PCM.
            if audio_bytes[:4] == b"RIFF":
                raise ValueError(f"invalid wav audio: {exc}") from exc
            if fmt == "pcm16" or sample_rate is not None:
                sr = int(sample_rate or STT_SAMPLE_RATE)
                if sr <= 0 or sr > 192000:
                    raise ValueError(f"invalid sample_rate: {sr}")
                usable = len(audio_bytes) - (len(audio_bytes) % 2)
                if usable <= 0:
                    return np.zeros(0, dtype=np.float32), 0.0
                arr = np.frombuffer(audio_bytes[:usable], dtype="<i2").astype(np.float32) / 32768.0
            else:
                raise ValueError(f"unsupported audio format: {exc}") from exc

    if arr.ndim > 1:
        arr = arr.mean(axis=-1)
    arr = np.nan_to_num(arr, nan=0.0, posinf=0.0, neginf=0.0)
    if arr.size == 0:
        return np.zeros(0, dtype=np.float32), 0.0
    if sr <= 0 or sr > 192000:
        raise ValueError(f"invalid sample_rate: {sr}")

    if sr != STT_SAMPLE_RATE:
        g = math.gcd(sr, STT_SAMPLE_RATE)
        up = STT_SAMPLE_RATE // g
        down = sr // g
        if max(up, down) > 512:
            frac = Fraction(STT_SAMPLE_RATE, sr).limit_denominator(256)
            up, down = frac.numerator, frac.denominator
        if 0 < up <= 512 and 0 < down <= 512:
            from scipy.signal import resample_poly

            arr = resample_poly(arr, up, down).astype(np.float32)
        else:
            out_len = max(1, int(round(arr.size * float(STT_SAMPLE_RATE) / float(sr))))
            idx = np.linspace(0.0, arr.size - 1.0, num=out_len, dtype=np.float64)
            arr = np.interp(idx, np.arange(arr.size, dtype=np.float64), arr).astype(np.float32)

    duration_sec = float(arr.size) / float(STT_SAMPLE_RATE)
    return arr, duration_sec


decode_audio_to_16k_mono = _decode_audio_to_16k_mono


def trim_silence_pcm(
    samples: np.ndarray,
    sample_rate: int = STT_SAMPLE_RATE,
    *,
    frame_ms: float = 20.0,
    pad_ms: float = DEFAULT_TRIM_PAD_MS,
    abs_threshold: float = 0.003,
) -> tuple[np.ndarray, int, bool]:
    """Trim leading and trailing silence using lightweight pure-NumPy frame RMS.

    Preserves `pad_ms` (default 180ms) before the first active speech frame and
    after the last active speech frame so word onsets and tails stay intact.
    Returns `(trimmed_samples, trimmed_ms, has_speech)`.
    """
    x = np.asarray(samples, dtype=np.float32)
    if x.size == 0 or sample_rate <= 0:
        return np.zeros(0, dtype=np.float32), 0, False

    total_ms = int(round((x.size / float(sample_rate)) * 1000.0))
    frame_len = max(1, int(round(sample_rate * frame_ms / 1000.0)))
    n_full = x.size // frame_len

    if n_full > 0:
        frames = x[: n_full * frame_len].reshape(n_full, frame_len)
        frame_rms = np.sqrt(np.mean(frames * frames, axis=1))
        rem = x[n_full * frame_len :]
        if rem.size > 0:
            tail_rms = np.array([float(np.sqrt(np.mean(rem * rem)))], dtype=np.float32)
            frame_rms = np.concatenate([frame_rms, tail_rms])
    else:
        frame_rms = np.array([float(np.sqrt(np.mean(x * x)))], dtype=np.float32)

    n_frames = int(frame_rms.size)
    max_rms = float(np.max(frame_rms))
    if max_rms < abs_threshold:
        return np.zeros(0, dtype=np.float32), total_ms, False

    # Estimate sustained speech peak energy using a 3-frame (60ms) rolling minimum
    # when available so isolated 20ms clicks/breaths cannot inflate peak energy or
    # fake speech presence inside an elevated macOS VPIO-AGC noise floor.
    if n_frames >= 3:
        sustained_rms = np.minimum(
            np.minimum(frame_rms[:-2], frame_rms[1:-1]),
            frame_rms[2:],
        )
        peak_speech_rms = float(np.max(sustained_rms))
    elif n_frames == 2:
        peak_speech_rms = float(min(frame_rms[0], frame_rms[1]))
    else:
        peak_speech_rms = max_rms

    if peak_speech_rms < abs_threshold:
        return np.zeros(0, dtype=np.float32), total_ms, False

    p20 = float(np.percentile(frame_rms, 20))
    p10 = float(np.percentile(frame_rms, 10))

    # Reject flat very-low-level ambient hum or stationary broadband VPIO-AGC room noise
    # (~-43..-32 dBFS, linear RMS ~0.007..0.025) while preserving quiet tonal/voiced whispers.
    if p20 > 0.001 and max_rms < 0.006 and max_rms < p20 * 1.4:
        return np.zeros(0, dtype=np.float32), total_ms, False
    if peak_speech_rms < 0.032 and peak_speech_rms < p20 * 1.85:
        if n_full > 0:
            win = np.hanning(frame_len).astype(np.float32)
            power = np.abs(np.fft.rfft(frames * win, axis=1)) ** 2 + 1e-12
            geo = np.exp(np.mean(np.log(power), axis=1))
            arith = np.mean(power, axis=1)
            median_sfm = float(np.median(geo / arith))
            if median_sfm >= 0.15:
                return np.zeros(0, dtype=np.float32), total_ms, False

    # Use lower-percentile noise floor when silence is present in the buffer, combined
    # with a relative margin to sustained peak speech energy. Using max() instead of min()
    # ensures an elevated VPIO-AGC noise floor is never pulled below itself.
    if p20 < peak_speech_rms * 0.45:
        noise_floor = p20
    elif p10 < peak_speech_rms * 0.45:
        noise_floor = p10
    else:
        noise_floor = 0.0

    thresh = max(abs_threshold, noise_floor * 1.85, peak_speech_rms * 0.22)
    active_mask = frame_rms >= thresh

    padded = np.concatenate(([False], active_mask, [False]))
    changes = np.diff(padded.astype(np.int8))
    run_starts = np.flatnonzero(changes == 1)
    run_ends = np.flatnonzero(changes == -1) - 1  # inclusive

    if n_frames >= 2:
        runs = [
            (int(s), int(e))
            for s, e in zip(run_starts, run_ends)
            if (e - s + 1) >= 2
        ]
    else:
        runs = [(int(s), int(e)) for s, e in zip(run_starts, run_ends)]

    if not runs:
        return np.zeros(0, dtype=np.float32), total_ms, False

    pad_samples = max(0, int(round(sample_rate * pad_ms / 1000.0)))
    start_sample = max(0, runs[0][0] * frame_len - pad_samples)
    end_sample = min(x.size, (runs[-1][1] + 1) * frame_len + pad_samples)

    trimmed = x[start_sample:end_sample].copy()
    trimmed_ms = max(0, int(round(((x.size - trimmed.size) / float(sample_rate)) * 1000.0)))
    return trimmed, trimmed_ms, True


_HOTWORD_SPLIT_RE = re.compile(r"[，,、;；。！？!?\s]+")
_HOTWORD_CLAUSE_SPLIT_RE = re.compile(r"[，,、;；。！？!?]+")

# Unmistakable system-prompt leakage phrases (Qwen3-ASR / instruction-following ASR).
_PROMPT_LEAK_SUBSTRINGS: tuple[str, ...] = (
    "请用简体中文普通话",
    "逐字忠实转写",
    "中英混说口语",
    "保留英文技术术语",
    "不要转成粤语",
    "不要翻译或改写",
    "没有清晰人声",
    "直接输出空字符串",
    "输出空字符串",
    "绝对不要复述热词",
    "复述热词表",
    "简体中文普通话逐字",
    "转写这段中文",
    "如果没有清晰",
    "output empty string",
    "do not repeat hotwords",
)

# Shorter prompt-label tokens that are prompt leaks when standalone/short or colon-prefixed.
_PROMPT_LABEL_SUBSTRINGS: tuple[str, ...] = (
    "技术热词",
    "热词表",
    "上下文提示",
)

# Common silence / noise ASR hallucination phrases (Chinese & English).
_SILENCE_HALLUCINATION_EXACT_ZH: frozenset[str] = frozenset(
    {
        "谢谢观看",
        "感谢观看",
        "感谢收看",
        "谢谢收看",
        "感谢大家观看",
        "感谢大家的观看",
        "谢谢大家观看",
        "谢谢大家的观看",
        "感谢您的观看",
        "谢谢您的观看",
        "请不吝点赞",
        "点赞订阅",
        "点赞关注",
        "订阅频道",
        "请订阅频道",
        "欢迎订阅",
        "记得点赞",
        "点赞投币收藏",
        "一键三连",
        "关注转发",
        "打赏支持",
        "感谢支持",
        "字幕",
        "字幕组",
        "中文字幕",
        "字幕提供",
        "字幕制作",
        "字幕由",
        "优优独播剧场",
        "明镜与点点栏目",
        "明镜电视",
        "未完待续",
        "音乐",
        "纯音乐",
        "背景音乐",
        "掌声",
        "笑声",
        "本期视频到此结束",
        "视频到此结束",
        "下期再见",
        "我们下期再见",
    }
)

_SILENCE_HALLUCINATION_SUBSTRINGS_ZH: tuple[str, ...] = (
    "请不吝点赞",
    "明镜与点点",
    "优优独播剧场",
    "字幕组",
    "字幕提供",
    "字幕制作",
    "中文字幕由",
    "感谢收看本",
    "感谢观看本",
    "谢谢观看本",
    "订阅我的频道",
    "订阅本频道",
    "点赞订阅转发",
    "点赞投币收藏",
)

_SILENCE_HALLUCINATION_EXACT_EN: frozenset[str] = frozenset(
    {
        "thank you for watching",
        "thanks for watching",
        "thank you for listening",
        "thanks for listening",
        "please subscribe",
        "like and subscribe",
        "subscribe to my channel",
        "subscribe to the channel",
        "subtitles",
        "subtitles by",
        "captioned by",
        "transcribed by",
        "mbc",
        "mbc news",
        "amara.org",
        "amara",
        "www.mooji.org",
        "mooji.org",
        "music",
        "applause",
        "laughter",
        "silence",
    }
)

_SILENCE_HALLUCINATION_SUBSTRINGS_EN: tuple[str, ...] = (
    "thank you for watching",
    "thanks for watching",
    "thank you for listening",
    "thanks for listening",
    "subtitles by",
    "captioned by",
    "transcribed by",
    "amara.org",
    "mbc news",
    "subscribe to my channel",
    "subscribe to the channel",
    "don't forget to subscribe",
    "like and subscribe",
    "www.mooji.org",
)

# Meaningless single-token vocal fillers/noises rejected under very short duration or low SNR.
_MEANINGLESS_FILLERS_ZH: frozenset[str] = frozenset(
    {
        "嗯",
        "呃",
        "额",
        "啊",
        "哦",
        "噢",
        "喔",
        "哎",
        "诶",
        "欸",
        "唉",
        "哼",
        "呵",
        "哈",
        "唔",
        "呜",
        "呀",
        "哇",
        "哟",
        "呦",
        "呐",
        "呢",
        "吧",
        "嘛",
        "啦",
        "咯",
        "哒",
        "嘟",
        "嘶",
        "噗",
        "咳",
    }
)

_MEANINGLESS_FILLERS_EN: frozenset[str] = frozenset(
    {
        "a",
        "o",
        "e",
        "i",
        "u",
        "m",
        "mm",
        "mmm",
        "hm",
        "hmm",
        "uh",
        "um",
        "ah",
        "oh",
        "eh",
        "er",
        "huh",
        "you",
    }
)


def _strip_punct_and_symbols(text: str) -> str:
    """Keep only letters and numbers (preserving internal spaces for English phrases)."""
    out: list[str] = []
    for ch in text or "":
        cat = unicodedata.category(ch)
        if cat and cat[0] in ("L", "N"):
            out.append(ch)
        elif ch.isspace():
            out.append(" ")
    return _MULTI_SPACE_RE.sub(" ", "".join(out)).strip()


def _compact_alnum(text: str) -> str:
    return "".join(
        ch for ch in (text or "").lower()
        if (unicodedata.category(ch)[:1] in ("L", "N"))
    )


def _normalize_en_phrase(text: str) -> str:
    """Normalize English hallucination phrases while preserving dots in domains like amara.org."""
    cleaned = re.sub(r"[^a-z0-9.\s']+", " ", (text or "").lower())
    cleaned = _MULTI_SPACE_RE.sub(" ", cleaned).strip(" .'")
    return cleaned


def is_prompt_leak_hallucination(text: str) -> bool:
    """Detect ASR system-prompt leakage (e.g. '没有清晰人声', '输出空字符串', '技术热词')."""
    raw = (text or "").strip()
    if not raw:
        return False
    lower = raw.lower()
    compact = _compact_alnum(raw)
    for phrase in _PROMPT_LEAK_SUBSTRINGS:
        if phrase in lower or _compact_alnum(phrase) in compact:
            return True
    for label in _PROMPT_LABEL_SUBSTRINGS:
        if label in lower:
            if len(compact) <= 28 or re.search(rf"{re.escape(label)}\s*[:：]", raw):
                return True
    return False


def _allow_short_hotword_utterance(
    *,
    effective_duration_sec: float | None,
    active_rms: float | None,
    snr_ratio: float | None,
    speaker_verified: bool,
) -> bool:
    """Return True when speaker/audio context proves clear speech strong enough
    to allow 1-2 non-repeated pure hotwords (e.g. calling the pet by name or
    speaking a short tech term like 'Docker' / 'GitHub PR').
    """
    if effective_duration_sec is None or active_rms is None:
        return False
    if speaker_verified:
        return effective_duration_sec >= 0.30 and active_rms >= 0.015
    return (
        effective_duration_sec >= 0.45
        and active_rms >= 0.025
        and (snr_ratio is None or snr_ratio >= 2.0)
    )


def is_hotword_echo_hallucination(
    text: str,
    hotwords: list[str] | None,
    *,
    effective_duration_sec: float | None = None,
    active_rms: float | None = None,
    snr_ratio: float | None = None,
    speaker_verified: bool = False,
) -> bool:
    """Detect ASR prompt/hotword-echo hallucinations where weak/noisy audio causes the model
    to regurgitate system prompt fragments or injected hotwords.

    Unconditionally rejects:
      - system prompt leakage (`is_prompt_leak_hallucination`),
      - >=3 distinct hotword list regurgitation or >=3 pure hotword clauses/tokens,
      - repeated single-hotword loops (e.g. 'DeepSeek, DeepSeek' or 'DeepSeek, DeepSeek, DeepSeek').

    For 1-2 non-repeated pure hotwords (e.g. 'Gemini 娘', '大肥鱼', 'Claude 大小姐。',
    'Docker', 'GitHub PR'), allows pass-through when speaker/audio context proves real
    speech (owner voiceprint verified by CAM++ with real speech energy/duration, or clearly
    strong high-SNR speech when unverified), while keeping strict rejection for weak/low-RMS/
    low-SNR/very-short audio or calls without audio metrics (such as guest_wake retry).

    Conservative by design: normal sentences mentioning several tech terms (e.g.
    '帮我看看 K8s 和 Docker 的 API 日志') have substantial non-hotword tokens and are NEVER flagged.
    """
    raw = (text or "").strip()
    if not raw:
        return False

    if is_prompt_leak_hallucination(raw):
        return True

    if not hotwords:
        return False

    hw_norm: set[str] = set()
    hw_compact: set[str] = set()
    for w in hotwords:
        if not isinstance(w, str):
            continue
        nw = _MULTI_SPACE_RE.sub(" ", w.strip().lower())
        if nw:
            hw_norm.add(nw)
            c = _compact_alnum(nw)
            if c:
                hw_compact.add(c)
    if not hw_norm:
        return False

    allow_short = _allow_short_hotword_utterance(
        effective_duration_sec=effective_duration_sec,
        active_rms=active_rms,
        snr_ratio=snr_ratio,
        speaker_verified=speaker_verified,
    )

    def _matches_hw(segment: str) -> bool:
        if segment in hw_norm:
            return True
        comp = _compact_alnum(segment)
        return bool(comp) and comp in hw_compact

    def _hw_key(segment: str) -> str:
        return _compact_alnum(segment) or segment

    # 1) Clause-level check (preserving multi-word hotwords like 'Claude 大小姐' or 'Gemini 娘').
    clauses = [
        _MULTI_SPACE_RE.sub(" ", c.strip().lower())
        for c in _HOTWORD_CLAUSE_SPLIT_RE.split(raw)
        if c.strip()
    ]
    if clauses and all(_matches_hw(c) for c in clauses):
        distinct_clauses = {_hw_key(c) for c in clauses}
        # Unconditionally reject >=3 hotword clauses or repeated same-hotword loops.
        if len(clauses) >= 3 or len(distinct_clauses) < len(clauses):
            return True
        # 1-2 distinct non-repeated hotwords: allow only when audio/speaker context proves real speech.
        return not allow_short

    # 2) Token-level check (handles space-separated 1-2 pure hotwords, repeated hotwords,
    # and >=3 hotword list regurgitation).
    tokens = [t.strip().lower() for t in _HOTWORD_SPLIT_RE.split(raw) if t.strip()]
    if not tokens:
        return False

    matched_tokens = 0
    matched_distinct: set[str] = set()
    matched_chars = 0
    total_chars = 0
    for tok in tokens:
        total_chars += len(tok)
        if _matches_hw(tok):
            matched_tokens += 1
            matched_distinct.add(_hw_key(tok))
            matched_chars += len(tok)

    # Pure hotword tokens (100% of tokens match hotwords)
    if matched_tokens == len(tokens) and matched_tokens >= 1:
        # Unconditionally reject >=3 pure hotword tokens or repeated same-hotword loops.
        if matched_tokens >= 3 or len(matched_distinct) < matched_tokens:
            return True
        # 1-2 distinct non-repeated hotwords (e.g. 'GitHub PR')
        return not allow_short

    if len(hw_norm) < 3 or len(tokens) < 3 or len(matched_distinct) < 3:
        return False

    token_ratio = matched_tokens / float(len(tokens))
    char_ratio = matched_chars / float(max(1, total_chars))
    non_hw_chars = total_chars - matched_chars

    # Pure / near-pure hotword list regurgitation (single or repeated)
    if len(matched_distinct) >= 4 and token_ratio >= 0.78 and char_ratio >= 0.78:
        return True
    if len(matched_distinct) >= 3 and non_hw_chars <= 3 and token_ratio >= 0.75:
        return True
    return False


def detect_asr_hallucination(
    text: str,
    *,
    effective_duration_sec: float | None = None,
    active_rms: float | None = None,
    snr_ratio: float | None = None,
) -> str | None:
    """Detect general silence/noise ASR hallucinations, prompt leaks, pure punctuation,
    and meaningless single-char vocal noise fillers under very short duration or low SNR.

    Returns a non-empty filter_reason string if the transcript must be rejected, else None.
    """
    raw = (text or "").strip()
    if not raw:
        return "empty_transcript"

    stripped = _strip_punct_and_symbols(raw)
    if not stripped:
        return "punctuation_only"

    if is_prompt_leak_hallucination(raw):
        return "prompt_leak_hallucination"

    compact_zh = _compact_alnum(raw)
    if compact_zh in _SILENCE_HALLUCINATION_EXACT_ZH:
        return "noise_hallucination"
    for sub in _SILENCE_HALLUCINATION_SUBSTRINGS_ZH:
        if sub in raw or sub in compact_zh:
            return "noise_hallucination"

    norm_en = _normalize_en_phrase(raw)
    if norm_en in _SILENCE_HALLUCINATION_EXACT_EN:
        return "noise_hallucination"
    for sub in _SILENCE_HALLUCINATION_SUBSTRINGS_EN:
        if sub in norm_en:
            return "noise_hallucination"

    is_very_short = effective_duration_sec is not None and effective_duration_sec < 0.65
    is_low_rms = active_rms is not None and active_rms < 0.015
    is_low_snr = (
        snr_ratio is not None
        and snr_ratio < 2.0
        and (active_rms is None or active_rms < 0.025)
    )
    weak_audio = is_very_short or is_low_rms or is_low_snr

    lower_stripped = stripped.lower()
    if compact_zh in _MEANINGLESS_FILLERS_ZH or lower_stripped in _MEANINGLESS_FILLERS_EN:
        if weak_audio or (effective_duration_sec is None and active_rms is None and snr_ratio is None):
            return "short_noise_filler"

    # Reject any isolated 1-char CJK or 1-2 char ASCII artifact under ultra-short + ultra-low energy.
    if (
        effective_duration_sec is not None
        and effective_duration_sec < 0.40
        and active_rms is not None
        and active_rms < 0.010
    ):
        if len(compact_zh) <= 1 or (lower_stripped.isascii() and len(lower_stripped) <= 2):
            return "short_noise_filler"

    return None


def _estimate_audio_snr_ratio(samples: np.ndarray, sample_rate: int = STT_SAMPLE_RATE) -> float | None:
    """Estimate frame-level p90/p20 RMS ratio when a non-zero noise floor exists."""
    x = np.asarray(samples, dtype=np.float32)
    frame_len = max(160, int(round(sample_rate * 0.02)))
    n_frames = x.size // frame_len
    if n_frames < 5:
        return None
    frames = x[: n_frames * frame_len].reshape(n_frames, frame_len)
    frame_rms = np.sqrt(np.mean(frames * frames, axis=1))
    p20 = float(np.percentile(frame_rms, 20))
    if p20 < 0.002:
        return None
    p90 = float(np.percentile(frame_rms, 90))
    return p90 / max(p20, 1e-6)


estimate_audio_snr_ratio = _estimate_audio_snr_ratio


def _split_long_audio_at_pauses(
    samples: np.ndarray,
    sample_rate: int = STT_SAMPLE_RATE,
    *,
    max_seg_sec: float = DEFAULT_SEGMENT_MAX_SEC,
    search_radius_sec: float = 1.5,
    min_seg_sec: float = 0.10,
) -> list[np.ndarray]:
    """Split >25s speech at the lowest-RMS pause within ±1.5s of each boundary."""
    x = np.asarray(samples, dtype=np.float32)
    n = int(x.size)
    max_samples = max(1, int(round(sample_rate * max_seg_sec)))
    min_samples = max(1, int(round(sample_rate * min_seg_sec)))
    if n <= max_samples:
        return [x] if n >= min_samples else []

    radius = max(0, int(round(sample_rate * search_radius_sec)))
    frame_len = max(160, int(round(sample_rate * 0.02)))  # 20ms frames
    segments: list[np.ndarray] = []
    offset = 0
    while offset < n:
        remaining = n - offset
        if remaining <= max_samples:
            if remaining >= min_samples:
                segments.append(x[offset:n])
            break
        target = offset + max_samples
        win_start = max(offset + min_samples, target - radius)
        win_end = min(n - min_samples, target + radius)
        split_idx = target
        if win_end - win_start >= frame_len:
            window = x[win_start:win_end]
            n_frames = window.size // frame_len
            if n_frames >= 1:
                frames = window[: n_frames * frame_len].reshape(n_frames, frame_len)
                frame_rms = np.sqrt(np.mean(frames * frames, axis=1))
                if n_frames >= 3:
                    smooth = (frame_rms[:-2] + frame_rms[1:-1] + frame_rms[2:]) / 3.0
                    best_frame = int(np.argmin(smooth)) + 1
                else:
                    best_frame = int(np.argmin(frame_rms))
                split_idx = win_start + best_frame * frame_len + (frame_len // 2)
        if split_idx <= offset:
            split_idx = target
        seg = x[offset:split_idx]
        if seg.size >= min_samples:
            segments.append(seg)
        offset = split_idx
    return segments


def _clean_transcript(text: str, pack_id: str = "") -> str:
    cleaned = _CONTROL_TAG_RE.sub("", text or "")
    cleaned = _MULTI_SPACE_RE.sub(" ", cleaned).strip()
    for wrong, right in _STT_CORRECTIONS:
        cleaned = cleaned.replace(wrong, right)
    for pattern, repl in _STT_REGEX_CORRECTIONS:
        cleaned = pattern.sub(repl, cleaned)
    vocative = _PACK_VOCATIVE_CORRECTIONS.get((pack_id or "").strip().lower())
    if vocative is not None:
        cleaned = vocative[0].sub(vocative[1], cleaned)
    for pattern, repl in _SPACING_NORMALIZATIONS:
        cleaned = pattern.sub(repl, cleaned)
    return cleaned


def _effective_hotwords(
    hotwords: list[str] | None,
    pack_id: str = "",
    max_hotwords: int | None = None,
) -> list[str]:
    if max_hotwords is None:
        raw_cap = os.environ.get("AGY_PET_STT_MAX_HOTWORDS", "").strip()
        try:
            cap = max(0, int(raw_cap)) if raw_cap else DEFAULT_MAX_HOTWORDS
        except ValueError:
            cap = DEFAULT_MAX_HOTWORDS
    else:
        cap = max(0, int(max_hotwords))

    if cap == 0:
        return []

    result: list[str] = []
    seen: set[str] = set()
    boost = _PACK_HOTWORD_BOOST.get((pack_id or "").strip().lower(), ())
    base: list[str] | tuple[str, ...] = DEFAULT_SLIM_HOTWORDS if hotwords is None else hotwords
    for raw in (*boost, *base):
        if not isinstance(raw, str):
            continue
        w = raw.strip()
        if not w:
            continue
        key = w.lower()
        if key in seen:
            continue
        seen.add(key)
        result.append(w)
        if len(result) >= cap:
            break
    return result


def _has_complete_mlx_dir(path: Path) -> bool:
    if not path.is_dir():
        return False
    has_cfg = (path / "config.json").is_file()
    has_weights = (path / "model.safetensors").is_file() or any(
        path.glob("model-*.safetensors")
    )
    return has_cfg and has_weights


def _find_sherpa_sensevoice_dir(models_dir: Path) -> tuple[Path, Path] | None:
    if not models_dir.is_dir():
        return None
    for child in sorted(models_dir.iterdir()):
        if not child.is_dir() or "sense" not in child.name.lower():
            continue
        tokens = child / "tokens.txt"
        if not tokens.is_file():
            continue
        for fname in ("model.int8.onnx", "model.onnx"):
            cand = child / fname
            if cand.is_file():
                return child, cand
    return None


class LocalSTTEngine:
    """Lazy-loading, idle-unloading local STT manager sharing MLX Metal lock with TTS."""

    def __init__(
        self,
        models_dir: Path,
        metal_lock: threading.Lock,
        idle_unload_sec: int | None = None,
        num_threads: int = 4,
    ) -> None:
        self.models_dir = models_dir
        self._metal_lock = metal_lock
        self._load_lock = threading.RLock()
        self._state_lock = threading.Lock()
        self._state_cond = threading.Condition(self._state_lock)
        resolved_idle = (
            _resolve_default_stt_idle_unload_sec()
            if idle_unload_sec is None
            else int(idle_unload_sec)
        )
        self._idle_unload_sec = max(15, resolved_idle)
        self._num_threads = max(1, int(num_threads))

        self._model: Any = None
        self._loaded_backend: str | None = None
        self._loaded_model_ref: str | None = None
        self._loaded_impl: str | None = None  # "mlx" | "sherpa"
        self._in_flight: int = 0
        self._last_used: float = 0.0
        self._idle_timer: threading.Timer | None = None
        self._cancel_lock = threading.Lock()
        self._cancel_gen: int = 0

    def cancel_generation(self) -> int:
        with self._cancel_lock:
            return self._cancel_gen

    def bump_cancel(self) -> int:
        with self._cancel_lock:
            self._cancel_gen += 1
            return self._cancel_gen

    def touch(self) -> dict[str, Any]:
        """Reset STT idle unload timer (chat-mode keepalive without force-loading)."""
        with self._state_lock:
            if self._model is not None:
                self._touch_idle_timer_locked()
            else:
                self._last_used = time.monotonic()
            avail = self.available_backends()
            return {
                "ok": True,
                "available": len(avail) > 0,
                "backend": self._loaded_backend or (avail[0] if avail else "none"),
                "modelLoaded": self._model is not None,
                "idleUnloadSec": self._idle_unload_sec,
            }

    keepalive = touch

    def _resolve_qwen3_path(self) -> str | None:
        env_model = os.environ.get("AGY_PET_STT_QWEN3_MODEL", "").strip()
        if env_model:
            p = Path(env_model)
            return str(p) if _has_complete_mlx_dir(p) else env_model
        for name in ("qwen3-asr-0.6b-8bit", "qwen3-asr-0.6b-4bit", "qwen3-asr"):
            cand = self.models_dir / name
            if _has_complete_mlx_dir(cand):
                return str(cand)
        return None

    def _resolve_sensevoice_mlx_path(self) -> str | None:
        env_model = os.environ.get("AGY_PET_STT_SENSEVOICE_MODEL", "").strip()
        if env_model:
            p = Path(env_model)
            return str(p) if _has_complete_mlx_dir(p) else env_model
        for name in ("sensevoice-small", "SenseVoiceSmall", "sensevoice"):
            cand = self.models_dir / name
            if _has_complete_mlx_dir(cand):
                return str(cand)
        return None

    def available_backends(self) -> list[str]:
        out: list[str] = []
        if self._resolve_qwen3_path() is not None:
            out.append("qwen3_asr")
        if (
            self._resolve_sensevoice_mlx_path() is not None
            or _find_sherpa_sensevoice_dir(self.models_dir) is not None
        ):
            out.append("sensevoice")
        return out

    def _pick_backend(self, requested: str) -> str | None:
        req = (requested or "auto").strip().lower()
        avail = self.available_backends()
        if not avail:
            return None
        if req in ("auto", "default", ""):
            return avail[0]
        if req in ("qwen3_asr", "qwen3", "qwen3_asr_0.6b"):
            return "qwen3_asr" if "qwen3_asr" in avail else avail[0]
        if req in ("sensevoice", "sensevoice_small"):
            return "sensevoice" if "sensevoice" in avail else avail[0]
        return avail[0]

    def status(self) -> dict[str, Any]:
        with self._state_lock:
            avail = self.available_backends()
            return {
                "available": len(avail) > 0,
                "availableBackends": avail,
                "backend": self._loaded_backend or (avail[0] if avail else "none"),
                "impl": self._loaded_impl or "none",
                "modelLoaded": self._model is not None,
                "modelPath": self._loaded_model_ref or "",
                "idleUnloadSec": self._idle_unload_sec,
            }

    def _arm_idle_timer_locked(self, delay_sec: float) -> None:
        if self._idle_timer is not None:
            self._idle_timer.cancel()
            self._idle_timer = None
        if self._model is None:
            return
        timer = threading.Timer(max(1.0, float(delay_sec)), self._on_idle_timeout)
        timer.daemon = True
        self._idle_timer = timer
        timer.start()

    def _touch_idle_timer_locked(self) -> None:
        self._last_used = time.monotonic()
        if self._model is None:
            return
        # Reuse existing armed timer to avoid per-request OS thread spawn/cancel churn;
        # `_on_idle_timeout` checks `_last_used` and reschedules for any remaining idle window.
        if self._idle_timer is None:
            self._arm_idle_timer_locked(float(self._idle_unload_sec))

    def _on_idle_timeout(self) -> None:
        cur_thread = threading.current_thread()
        with self._state_lock:
            if self._idle_timer is not None and self._idle_timer is not cur_thread:
                return
            self._idle_timer = None
            if self._model is None:
                return
            if self._in_flight > 0:
                self._arm_idle_timer_locked(float(self._idle_unload_sec))
                return
            elapsed = time.monotonic() - self._last_used
            remaining = float(self._idle_unload_sec) - elapsed
            if remaining > 1.0:
                self._arm_idle_timer_locked(remaining)
                return
        logger.info(
            "STT idle for >=%ds; unloading local ASR model to reclaim memory",
            self._idle_unload_sec,
        )
        self.unload(wait_timeout_sec=0.0)

    def unload(self, *, wait_timeout_sec: float = 2.0, force: bool = False) -> bool:
        with self._load_lock:
            with self._state_lock:
                if self._in_flight > 0 and not force:
                    if wait_timeout_sec > 0.0:
                        deadline = time.monotonic() + float(wait_timeout_sec)
                        while self._in_flight > 0:
                            rem = deadline - time.monotonic()
                            if rem <= 0.0:
                                break
                            self._state_cond.wait(timeout=rem)
                    if self._in_flight > 0:
                        if self._model is not None and self._idle_timer is None:
                            self._arm_idle_timer_locked(float(self._idle_unload_sec))
                        logger.info(
                            "Deferring STT unload: %d transcription(s) still in flight",
                            self._in_flight,
                        )
                        return False
                if self._idle_timer is not None:
                    self._idle_timer.cancel()
                    self._idle_timer = None
                was_mlx = self._loaded_impl == "mlx"
                had_model = self._model is not None
                before_active, _, before_cache = (
                    _get_metal_memory_mb(mlx_active=was_mlx) if had_model else (0.0, 0.0, 0.0)
                )
                self._model = None
                self._loaded_backend = None
                self._loaded_model_ref = None
                self._loaded_impl = None

            if had_model:
                gc.collect()
                if was_mlx:
                    with self._metal_lock:
                        _synchronize_mlx()
                        _clear_mlx_cache()
                        after_active, _, after_cache = _get_metal_memory_mb(mlx_active=True)
                    logger.info(
                        "Unloaded local STT model cleanly (metalActiveMb=%.1f->%.1f, metalCacheMb=%.1f->%.1f)",
                        before_active,
                        after_active,
                        before_cache,
                        after_cache,
                    )
                else:
                    logger.info("Unloaded local STT model cleanly")
            return True

    def ensure_loaded(self, requested_backend: str = "auto") -> str:
        target = self._pick_backend(requested_backend)
        if target is None:
            raise RuntimeError(
                "No local STT model installed under voice-engine/models/ "
                "(expected qwen3-asr-0.6b-8bit or sensevoice-small)"
            )

        with self._state_lock:
            if self._model is not None and self._loaded_backend == target:
                self._touch_idle_timer_locked()
                return target

        with self._load_lock:
            with self._state_lock:
                if self._model is not None and self._loaded_backend == target:
                    self._touch_idle_timer_locked()
                    return target

            # Unload any different model first to keep unified memory footprint tight on 16GB Macs.
            if not self.unload(wait_timeout_sec=5.0):
                raise RuntimeError("STT backend switch blocked by active transcription")

            t0 = time.perf_counter()
            if target == "qwen3_asr":
                model_ref = self._resolve_qwen3_path()
                if not model_ref:
                    raise RuntimeError("Qwen3-ASR model directory not found")
                _configure_tqdm_lock()
                with self._metal_lock:
                    from mlx_audio.stt import load as load_stt

                    _configure_mlx_limits()
                    loaded = load_stt(model_ref)
                impl = "mlx"
            elif target == "sensevoice":
                sherpa_found = _find_sherpa_sensevoice_dir(self.models_dir)
                if sherpa_found is not None:
                    model_dir, onnx_file = sherpa_found
                    import sherpa_onnx

                    sv_lang = resolve_sensevoice_language(None)
                    loaded = sherpa_onnx.OfflineRecognizer.from_sense_voice(
                        model=str(onnx_file),
                        tokens=str(model_dir / "tokens.txt"),
                        num_threads=self._num_threads,
                        language="" if sv_lang == "auto" else sv_lang,
                        use_itn=True,
                        provider="cpu",
                    )
                    model_ref = str(model_dir)
                    impl = "sherpa"
                else:
                    model_ref = self._resolve_sensevoice_mlx_path()
                    if not model_ref:
                        raise RuntimeError("SenseVoice model directory not found")
                    _configure_tqdm_lock()
                    with self._metal_lock:
                        from mlx_audio.stt import load as load_stt

                        _configure_mlx_limits()
                        loaded = load_stt(model_ref)
                    impl = "mlx"
            else:
                raise RuntimeError(f"Unsupported STT backend: {target}")

            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            with self._state_lock:
                self._model = loaded
                self._loaded_backend = target
                self._loaded_model_ref = model_ref
                self._loaded_impl = impl
                self._touch_idle_timer_locked()

            logger.info(
                "Loaded local STT backend=%s (%s) from %s in %.0fms",
                target,
                impl,
                model_ref,
                elapsed_ms,
            )
            return target

    def transcribe(
        self,
        audio_bytes: bytes,
        backend: str = "auto",
        language: str = "zh",
        hotwords: list[str] | None = None,
        pack_id: str = "",
        *,
        sample_rate: int | None = None,
        input_format: str = "auto",
        prompt: str = "",
        trim_silence: bool = True,
        cancel_gen: int | None = None,
        is_cancelled: Callable[[], bool] | None = None,
        predecoded_samples: np.ndarray | None = None,
        original_duration_sec: float | None = None,
        skip_energy_gate: bool = False,
        max_hotwords: int | None = None,
        speaker_verified: bool = False,
        snr_ratio: float | None = None,
    ) -> dict[str, Any]:
        t0 = time.perf_counter()

        def _check_cancelled(stage: str) -> None:
            if (is_cancelled is not None and is_cancelled()) or (
                cancel_gen is not None and self.cancel_generation() != cancel_gen
            ):
                raise STTCancelledError(f"STT cancelled ({stage})")

        def _empty_result(
            *,
            engine_name: str,
            duration_sec_val: float,
            trimmed_ms_val: int,
            filter_reason: str = "empty_transcript",
            language_val: str = "",
        ) -> dict[str, Any]:
            latency_ms_val = int(round((time.perf_counter() - t0) * 1000.0))
            duration_ms_val = int(round(duration_sec_val * 1000.0))
            return {
                "ok": True,
                "text": "",
                "raw_text": "",
                "rawText": "",
                "language": language_val,
                "duration_ms": duration_ms_val,
                "trimmed_ms": trimmed_ms_val,
                "engine": engine_name,
                "degraded": False,
                "filtered": True,
                "filterReason": filter_reason,
                "filter_reason": filter_reason,
                "latency_ms": latency_ms_val,
                "backend": engine_name,
                "durationSec": round(duration_sec_val, 3),
                "latencyMs": latency_ms_val,
                "emotion": "",
            }

        _check_cancelled("before_decode")
        if predecoded_samples is not None:
            samples = np.asarray(predecoded_samples, dtype=np.float32)
            if samples.ndim > 1:
                samples = samples.mean(axis=-1)
            samples = np.nan_to_num(samples, nan=0.0, posinf=0.0, neginf=0.0)
            decoded_dur = float(samples.size) / float(STT_SAMPLE_RATE)
            duration_sec = float(original_duration_sec) if original_duration_sec is not None else decoded_dur
            pre_trimmed_ms = max(0, int(round((duration_sec - decoded_dur) * 1000.0)))
        else:
            samples, duration_sec = _decode_audio_to_16k_mono(
                audio_bytes,
                sample_rate=sample_rate,
                input_format=input_format,
            )
            pre_trimmed_ms = 0

        duration_ms = int(round(duration_sec * 1000.0))
        if duration_sec < 0.12 or samples.size == 0:
            return _empty_result(
                engine_name=backend,
                duration_sec_val=duration_sec,
                trimmed_ms_val=duration_ms,
                filter_reason="duration_gate",
            )

        # Frame-level energy silence trimming avoids global RMS dilution on long buffers
        # with leading/trailing silence, and prevents max_tokens blowup on Qwen3-ASR.
        if skip_energy_gate:
            work_samples = samples
            trimmed_ms = pre_trimmed_ms
            has_speech = samples.size > 0
        elif trim_silence:
            work_samples, energy_trimmed_ms, has_speech = trim_silence_pcm(samples, STT_SAMPLE_RATE)
            trimmed_ms = pre_trimmed_ms + energy_trimmed_ms
        else:
            work_samples = samples
            trimmed_ms = pre_trimmed_ms
            if snr_ratio is not None or predecoded_samples is not None:
                # Neural VAD already verified/cropped speech; skip redundant p20 noise-floor rejection.
                has_speech = samples.size > 0
            else:
                _, _, has_speech = trim_silence_pcm(samples, STT_SAMPLE_RATE)

        effective_duration_sec = float(work_samples.size) / float(STT_SAMPLE_RATE)
        if not has_speech:
            return _empty_result(
                engine_name=backend,
                duration_sec_val=duration_sec,
                trimmed_ms_val=trimmed_ms,
                filter_reason="energy_gate",
            )
        if effective_duration_sec < 0.10:
            return _empty_result(
                engine_name=backend,
                duration_sec_val=duration_sec,
                trimmed_ms_val=trimmed_ms,
                filter_reason="duration_gate",
            )

        active_rms = float(np.sqrt(np.mean(work_samples * work_samples))) if work_samples.size > 0 else 0.0
        if not skip_energy_gate and active_rms < 0.0018:
            return _empty_result(
                engine_name=backend,
                duration_sec_val=duration_sec,
                trimmed_ms_val=trimmed_ms,
                filter_reason="energy_gate",
            )
        if snr_ratio is None:
            snr_ratio = _estimate_audio_snr_ratio(samples, STT_SAMPLE_RATE)

        _check_cancelled("before_load")
        with self._load_lock:
            active_backend = self.ensure_loaded(backend)
            with self._state_lock:
                model = self._model
                impl = self._loaded_impl
                if model is None:
                    raise RuntimeError("STT model unexpectedly unloaded")
                self._in_flight += 1
                self._touch_idle_timer_locked()

        try:
            _check_cancelled("after_load")
            effective_hotwords = _effective_hotwords(
                hotwords, pack_id=pack_id, max_hotwords=max_hotwords
            )

            detected_lang = ""
            detected_emotion = ""
            raw_parts: list[str] = []

            # Segment very long active speech (>25s) at the lowest-RMS pause within ±1.5s
            # so cancellation can interrupt between segments without splitting mid-word.
            segments = _split_long_audio_at_pauses(
                work_samples,
                STT_SAMPLE_RATE,
                max_seg_sec=DEFAULT_SEGMENT_MAX_SEC,
                search_radius_sec=1.5,
            )

            if active_backend == "qwen3_asr":
                lang_arg = resolve_qwen3_language(language)

                # Constrain Qwen3-ASR to verbatim code-switching transcription so English
                # technical terms (API, PR, K8s, Docker, Antigravity) stay intact, and never echo hotwords.
                system_prompt = (
                    "请用简体中文普通话逐字忠实转写这段中文或中英混说口语，保留英文技术术语原样，不要转成粤语或繁体，也不要翻译或改写。如果音频里没有清晰人声，请直接输出空字符串，绝对不要复述热词表。"
                )
                extra_prompt = (prompt or "").strip()
                if extra_prompt:
                    system_prompt = f"{system_prompt} 上下文提示：{extra_prompt[:200]}"

                for seg_idx, seg_samples in enumerate(segments):
                    _check_cancelled(f"before_metal_lock_seg_{seg_idx}")
                    seg_dur_sec = float(seg_samples.size) / float(STT_SAMPLE_RATE)
                    max_tokens = min(512, max(64, int(seg_dur_sec * 18) + 48))

                    with self._metal_lock:
                        _check_cancelled(f"inside_metal_lock_seg_{seg_idx}")
                        try:
                            result = model.generate(
                                seg_samples,
                                language=lang_arg,
                                hotwords=effective_hotwords,
                                system_prompt=system_prompt,
                                temperature=0.0,
                                max_tokens=max_tokens,
                                verbose=False,
                            )
                        finally:
                            _clear_mlx_cache()

                    seg_raw = str(getattr(result, "text", "") or "").strip()
                    if seg_raw:
                        raw_parts.append(seg_raw)
                    if not detected_lang:
                        raw_lang = getattr(result, "language", "")
                        if isinstance(raw_lang, list):
                            detected_lang = ",".join(str(x) for x in raw_lang if x)
                        elif raw_lang:
                            detected_lang = str(raw_lang)
                    _check_cancelled(f"after_seg_{seg_idx}")

            elif active_backend == "sensevoice" and impl == "sherpa":
                for seg_idx, seg_samples in enumerate(segments):
                    _check_cancelled(f"before_sherpa_seg_{seg_idx}")
                    stream = model.create_stream()
                    stream.accept_waveform(STT_SAMPLE_RATE, seg_samples)
                    model.decode_stream(stream)
                    res = stream.result
                    seg_raw = str(getattr(res, "text", "") or "").strip()
                    if seg_raw:
                        raw_parts.append(seg_raw)
                    if not detected_lang:
                        detected_lang = str(getattr(res, "lang", "") or "")
                    if not detected_emotion:
                        detected_emotion = str(getattr(res, "emotion", "") or "")
                    _check_cancelled(f"after_sherpa_seg_{seg_idx}")

            elif active_backend == "sensevoice" and impl == "mlx":
                lang_arg = resolve_sensevoice_language(language)
                for seg_idx, seg_samples in enumerate(segments):
                    _check_cancelled(f"before_mlx_sv_seg_{seg_idx}")
                    with self._metal_lock:
                        _check_cancelled(f"inside_mlx_sv_seg_{seg_idx}")
                        try:
                            result = model.generate(
                                seg_samples,
                                language=lang_arg,
                                use_itn=True,
                            )
                        finally:
                            _clear_mlx_cache()
                    seg_raw = str(getattr(result, "text", "") or "").strip()
                    if seg_raw:
                        raw_parts.append(seg_raw)
                    if not detected_lang:
                        detected_lang = str(getattr(result, "language", "") or "")
                    if not detected_emotion:
                        segs = getattr(result, "segments", None) or []
                        if segs and isinstance(segs[0], dict):
                            detected_emotion = str(segs[0].get("emotion", "") or "")
                    _check_cancelled(f"after_mlx_sv_seg_{seg_idx}")
        finally:
            with self._state_lock:
                if self._in_flight > 0:
                    self._in_flight -= 1
                if self._in_flight == 0:
                    self._state_cond.notify_all()
                if self._model is not None:
                    self._touch_idle_timer_locked()

        raw_text = " ".join(raw_parts).strip()
        text = _clean_transcript(raw_text, pack_id=pack_id)

        if not text:
            return _empty_result(
                engine_name=active_backend,
                duration_sec_val=duration_sec,
                trimmed_ms_val=trimmed_ms,
                filter_reason="empty_transcript",
                language_val=detected_lang,
            )

        hallucination_reason: str | None = None
        if is_prompt_leak_hallucination(text):
            hallucination_reason = "prompt_leak_hallucination"
        elif is_hotword_echo_hallucination(
            text,
            effective_hotwords,
            effective_duration_sec=effective_duration_sec,
            active_rms=active_rms,
            snr_ratio=snr_ratio,
            speaker_verified=speaker_verified,
        ):
            hallucination_reason = "hotword_echo_hallucination"
        else:
            hallucination_reason = detect_asr_hallucination(
                text,
                effective_duration_sec=effective_duration_sec,
                active_rms=active_rms,
                snr_ratio=snr_ratio,
            )

        if hallucination_reason is not None:
            logger.warning(
                "STT rejected %s (%.2fs audio, rms=%.4f, %d chars) via %s: %r",
                hallucination_reason,
                duration_sec,
                active_rms,
                len(text),
                active_backend,
                text[:120],
            )
            return _empty_result(
                engine_name=active_backend,
                duration_sec_val=duration_sec,
                trimmed_ms_val=trimmed_ms,
                filter_reason=hallucination_reason,
                language_val=detected_lang,
            )

        latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
        logger.info(
            "STT transcribed %.2fs audio (effective=%.2fs, trimmed=%dms) in %dms via %s (%d chars)",
            duration_sec,
            effective_duration_sec,
            trimmed_ms,
            latency_ms,
            active_backend,
            len(text),
        )
        return {
            "ok": True,
            "text": text,
            "raw_text": raw_text,
            "rawText": raw_text,
            "language": detected_lang,
            "duration_ms": duration_ms,
            "trimmed_ms": trimmed_ms,
            "engine": active_backend,
            "degraded": False,
            "filtered": False,
            "filterReason": "",
            "filter_reason": "",
            "latency_ms": latency_ms,
            # Backwards-compatible aliases
            "backend": active_backend,
            "durationSec": round(duration_sec, 3),
            "latencyMs": latency_ms,
            "emotion": detected_emotion,
        }
