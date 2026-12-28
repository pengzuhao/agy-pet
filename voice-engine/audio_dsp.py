#!/usr/bin/env python3
"""Pure-NumPy audio DSP, text sanitization, WSOLA speed stretch & character EQ for AGY-Pet TTS.

Strictly avoids eager `scipy.signal` imports so `--lazy` server startup stays ~56 MB RSS.
"""

from __future__ import annotations

import io
import math
import re
import struct
import wave
from fractions import Fraction
from typing import Any

import numpy as np

OUTPUT_SAMPLE_RATE = 24000
MLX_TEMPERATURE = 0.65
MLX_TOP_P = 0.85
MLX_TOP_K = 30
MLX_REPETITION_PENALTY = 1.12

_FENCED_CODE_RE = re.compile(r"```[\s\S]*?```")
_MD_LINK_RE = re.compile(r"\[([^\]]+)\]\((?:https?://|www\.)[^)]+\)")
_URL_RE = re.compile(r"(?:https?://|www\.)[^\s)\]>]+", flags=re.IGNORECASE)
_UNIX_PATH_RE = re.compile(r"(?<![A-Za-z0-9_])(?:/|~/)?(?:[A-Za-z0-9._-]+/){2,}([A-Za-z0-9._-]+)")
_WIN_PATH_RE = re.compile(r"(?<![A-Za-z0-9_])[A-Za-z]:\\(?:[A-Za-z0-9 ._-]+\\){2,}([A-Za-z0-9 ._-]+)")
_MARKDOWN_NOISE_RE = re.compile(r"[`*_#\[\]<>]+")
_SLASH_ACRONYM_RE = re.compile(r"(?<![A-Za-z])([A-Za-z]{2,12})/([A-Za-z]{2,12})(?![A-Za-z])")
_CJK_TO_LATIN_RE = re.compile(r"([\u4e00-\u9fff])([A-Za-z])")
_LATIN_TO_CJK_RE = re.compile(r"([A-Za-z])([\u4e00-\u9fff])")
_MULTI_SPACE_RE = re.compile(r"\s+")
_TILDE_RE = re.compile(r"[~～]+")
_MULTI_COMMA_RE = re.compile(r"[，,]{2,}")
_EMOJI_RE = re.compile("[\U0001f300-\U0001faff\U00002600-\U000027bf\U0001f1e0-\U0001f1ff]+", flags=re.UNICODE)
_HAS_CJK_RE = re.compile(r"[\u4e00-\u9fff]")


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
    cleaned = _TILDE_RE.sub("，", cleaned)
    cleaned = _CJK_TO_LATIN_RE.sub(r"\1 \2", cleaned)
    cleaned = _LATIN_TO_CJK_RE.sub(r"\1 \2", cleaned)
    cleaned = _MULTI_COMMA_RE.sub("，", cleaned)
    return _MULTI_SPACE_RE.sub(" ", cleaned).strip().strip("，, ")


def _float_to_pcm16_bytes(samples: np.ndarray) -> bytes:
    mono = np.asarray(samples, dtype=np.float32)
    if mono.ndim > 1:
        mono = mono.mean(axis=-1)
    mono = np.clip(np.nan_to_num(mono, nan=0.0, posinf=0.0, neginf=0.0), -1.0, 1.0)
    return (mono * 32767.0).astype("<i2").tobytes()


def _encode_wav_bytes(samples: np.ndarray, sample_rate: int) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(_float_to_pcm16_bytes(samples))
    return buf.getvalue()


def _build_streaming_wav_header(sample_rate: int, channels: int = 1, bits_per_sample: int = 16) -> bytes:
    byte_rate = sample_rate * channels * (bits_per_sample // 8)
    block_align = channels * (bits_per_sample // 8)
    return struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF", 0xFFFFFFFF, b"WAVE", b"fmt ", 16, 1,
        channels, sample_rate, byte_rate, block_align, bits_per_sample, b"data", 0xFFFFFFFF,
    )


def _resample_mono_float(samples: np.ndarray, src_sr: int, dst_sr: int) -> np.ndarray:
    """Resample mono float32 waveform to dst_sr using bounded polyphase filtering."""
    x = np.asarray(samples, dtype=np.float32)
    if x.size == 0 or src_sr <= 0 or dst_sr <= 0 or src_sr == dst_sr:
        return x
    g = math.gcd(int(src_sr), int(dst_sr))
    up, down = int(dst_sr) // g, int(src_sr) // g
    if max(up, down) > 512:
        frac = Fraction(int(dst_sr), int(src_sr)).limit_denominator(256)
        up, down = frac.numerator, frac.denominator
    if 0 < up <= 512 and 0 < down <= 512:
        from scipy.signal import resample_poly

        return resample_poly(x, up, down).astype(np.float32)
    out_len = max(1, int(round(x.size * float(dst_sr) / float(src_sr))))
    idx = np.linspace(0.0, x.size - 1.0, num=out_len, dtype=np.float64)
    return np.interp(idx, np.arange(x.size, dtype=np.float64), x).astype(np.float32)


def _time_stretch_wsola(samples: np.ndarray, speed: float, sample_rate: int = OUTPUT_SAMPLE_RATE) -> np.ndarray:
    """Lightweight pure-NumPy pitch-preserving WSOLA time-scale modification."""
    x = np.asarray(samples, dtype=np.float32)
    if x.ndim > 1:
        x = x.mean(axis=-1)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
    spd = max(0.5, min(2.0, float(speed)))
    if abs(spd - 1.0) <= 0.02 or x.size < 128 or sample_rate <= 0:
        return x

    win_len = max(64, int(round(sample_rate * 0.028)) & ~1)
    if x.size < win_len + 16:
        win_len = max(32, (x.size // 4) * 2)
    if win_len < 32 or x.size <= win_len:
        return x

    hs = win_len // 2
    ha = float(hs) * spd
    delta = max(1, min(hs // 2, int(round(sample_rate * 0.008))))
    win = (0.5 * (1.0 - np.cos(2.0 * np.pi * np.arange(win_len, dtype=np.float32) / float(win_len)))).astype(np.float32)

    est_out = max(win_len, int(round(x.size / spd)) + win_len)
    out = np.zeros(est_out, dtype=np.float32)
    norm = np.zeros(est_out, dtype=np.float32)
    out[:win_len] += x[:win_len] * win
    norm[:win_len] += win
    prev_in, max_in, last_out_end, k = 0, x.size - win_len, win_len, 1

    while True:
        ideal_in = int(round(k * ha))
        if ideal_in > max_in:
            break
        out_pos = k * hs
        if out_pos + win_len > out.size:
            pad_n = out_pos + win_len - out.size + win_len
            out = np.pad(out, (0, pad_n))
            norm = np.pad(norm, (0, pad_n))

        ref_start, ref_end = prev_in + hs, prev_in + win_len
        if ref_end <= x.size:
            ref = x[ref_start:ref_end]
            s_min, s_max = max(0, ideal_in - delta), min(max_in, ideal_in + delta)
            if s_max > s_min:
                search = x[s_min : s_max + hs]
                corr = np.correlate(search, ref, mode="valid")
                csum = np.empty(search.size + 1, dtype=np.float32)
                csum[0] = 0.0
                np.cumsum(search * search, out=csum[1:])
                best_in = s_min + int(np.argmax(corr / np.sqrt(np.maximum(csum[hs:] - csum[:-hs], 1e-8))))
            else:
                best_in = s_min
        else:
            best_in = ideal_in

        out[out_pos : out_pos + win_len] += x[best_in : best_in + win_len] * win
        norm[out_pos : out_pos + win_len] += win
        prev_in, last_out_end, k = best_in, out_pos + win_len, k + 1

    target_len = max(1, min(last_out_end, int(round(x.size / spd))))
    y, w_sum = out[:target_len], norm[:target_len]
    nz = w_sum > 1e-4
    y[nz] /= w_sum[nz]
    return np.clip(y, -1.0, 1.0).astype(np.float32)


class _StreamingTimeStretcher:
    """Stateful chunked wrapper around WSOLA with cross-faded chunk boundaries."""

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
    x = np.asarray(samples, dtype=np.float32)
    if x.ndim > 1:
        x = x.mean(axis=-1)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
    if x.size == 0:
        return x
    if abs(gain_db) > 0.05:
        x = x * float(10.0 ** (gain_db / 20.0))
    knee, headroom = 0.85, 0.10
    over = np.abs(x) > knee
    if np.any(over):
        x = x.copy()
        x[over] = np.sign(x[over]) * (knee + headroom * np.tanh((np.abs(x[over]) - knee) / headroom))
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
    win = max(1, int(sample_rate * 0.02))
    if x.size < win * 4:
        return x
    peak = float(np.max(np.abs(x)))
    if peak <= 1e-4:
        return x
    n_blocks = x.size // win
    silent = np.max(np.abs(x[: n_blocks * win].reshape(n_blocks, win)), axis=1) < max(peak * 0.008, 0.0025)
    max_blocks = max(1, int(round(max_pause_sec / 0.02)))
    keep_blocks = max(1, int(round(keep_pause_sec / 0.02)))
    fade_len = min(int(sample_rate * 0.012), win)

    out_chunks: list[np.ndarray] = []
    idx = 0
    while idx < n_blocks:
        end = idx + 1
        while end < n_blocks and silent[end] == silent[idx]:
            end += 1
        if silent[idx] and (end - idx) > max_blocks and idx > 0 and end < n_blocks:
            half = keep_blocks // 2
            left = x[idx * win : (idx + half) * win].copy()
            right = x[(end - (keep_blocks - half)) * win : end * win].copy()
            if fade_len > 1 and left.size >= fade_len and right.size >= fade_len:
                left[-fade_len:] *= np.linspace(1.0, 0.0, fade_len, dtype=np.float32)
                right[:fade_len] *= np.linspace(0.0, 1.0, fade_len, dtype=np.float32)
            out_chunks.extend((left, right))
        else:
            out_chunks.append(x[idx * win : end * win])
        idx = end
    rem = x[n_blocks * win :]
    if rem.size > 0:
        out_chunks.append(rem)
    return np.concatenate(out_chunks) if out_chunks else x


def _polish_waveform(samples: np.ndarray, sample_rate: int, gain_db: float = 0.0) -> np.ndarray:
    """Trim dead silence, apply anti-pop fades, and normalize loudness transparently."""
    if samples.size == 0:
        return np.zeros(int(sample_rate * 0.1), dtype=np.float32)
    x = np.asarray(samples, dtype=np.float32)
    if x.ndim > 1:
        x = x.mean(axis=-1)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)

    peak = float(np.max(np.abs(x)))
    if peak > 1e-4:
        active = np.flatnonzero(np.abs(x) > max(peak * 0.012, 0.004))
        if active.size > 0:
            x = x[max(0, int(active[0]) - int(sample_rate * 0.025)) : min(x.size, int(active[-1]) + int(sample_rate * 0.055))].copy()

    x = _compress_long_pauses(x, sample_rate)
    active_samples = x[np.abs(x) > 0.005]
    rms_src = active_samples if active_samples.size >= int(sample_rate * 0.05) else x
    rms = float(np.sqrt(np.mean(rms_src * rms_src)) + 1e-8)
    target_rms = 0.145 * (10.0 ** (gain_db / 20.0))
    x = x * min(target_rms / rms, 0.88 / max(float(np.max(np.abs(x))), 1e-6))

    knee, headroom = 0.82, 0.10
    over = np.abs(x) > knee
    if np.any(over):
        x[over] = np.sign(x[over]) * (knee + headroom * np.tanh((np.abs(x[over]) - knee) / headroom))

    fade_in = min(int(sample_rate * 0.008), x.size // 4)
    fade_out = min(int(sample_rate * 0.018), x.size // 3)
    if fade_in > 1:
        x[:fade_in] *= 0.5 * (1.0 - np.cos(np.linspace(0.0, np.pi, fade_in, dtype=np.float32)))
    if fade_out > 1:
        x[-fade_out:] *= 0.5 * (1.0 + np.cos(np.linspace(0.0, np.pi, fade_out, dtype=np.float32)))
    return x.astype(np.float32)


def _make_biquad(kind: str, fc: float, sr: int, p1: float, p2: float = 0.9) -> tuple[np.ndarray, np.ndarray]:
    nyquist = max(1.0, float(sr) * 0.5)
    w0 = 2.0 * math.pi * max(10.0, min(float(fc), nyquist * 0.95)) / float(sr)
    cos_w0, sin_w0 = math.cos(w0), math.sin(w0)
    if kind == "highpass":
        alpha = sin_w0 / (2.0 * max(0.1, float(p1)))
        b0, b1, b2 = (1.0 + cos_w0) * 0.5, -(1.0 + cos_w0), (1.0 + cos_w0) * 0.5
        a0, a1, a2 = 1.0 + alpha, -2.0 * cos_w0, 1.0 - alpha
    elif kind == "peaking":
        A = 10.0 ** (p1 / 40.0)
        alpha = sin_w0 / (2.0 * p2)
        b0, b1, b2 = 1.0 + alpha * A, -2.0 * cos_w0, 1.0 - alpha * A
        a0, a1, a2 = 1.0 + alpha / A, -2.0 * cos_w0, 1.0 - alpha / A
    else:
        A = 10.0 ** (p1 / 40.0)
        alpha = (sin_w0 / 2.0) * math.sqrt(max(1e-4, (A + 1.0 / A) * (1.0 / p2 - 1.0) + 2.0))
        two_sq_a = 2.0 * math.sqrt(A) * alpha
        b0 = A * ((A + 1.0) + (A - 1.0) * cos_w0 + two_sq_a)
        b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cos_w0)
        b2 = A * ((A + 1.0) + (A - 1.0) * cos_w0 - two_sq_a)
        a0 = (A + 1.0) - (A - 1.0) * cos_w0 + two_sq_a
        a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cos_w0)
        a2 = (A + 1.0) - (A - 1.0) * cos_w0 - two_sq_a
    return np.array([b0 / a0, b1 / a0, b2 / a0], dtype=np.float64), np.array([1.0, a1 / a0, a2 / a0], dtype=np.float64)


_CHARACTER_DSP_PRESETS: dict[str, tuple[float, list[tuple[Any, ...]]]] = {
    "shinchan_nasal": (0.94, [("peaking", 260.0, 1.8, 1.10), ("peaking", 560.0, 1.8, 1.30), ("peaking", 2550.0, -2.0, 1.10), ("highshelf", 3600.0, -3.5, 0.9)]),
    "female_hanpi_nasal": (0.94, [("peaking", 260.0, 1.8, 1.10), ("peaking", 560.0, 1.8, 1.30), ("peaking", 2550.0, -2.0, 1.10), ("highshelf", 3600.0, -3.5, 0.9)]),
    "radio_claw": (0.94, [("highpass", 180.0, 0.707), ("peaking", 1650.0, 2.2, 1.3), ("peaking", 3100.0, 1.4, 1.5), ("highshelf", 5800.0, -2.5, 0.9)]),
    "warm_zen_baritone": (0.94, [("peaking", 210.0, 1.8, 1.0), ("peaking", 3400.0, -1.5, 1.2), ("highshelf", 5500.0, -2.0, 0.9)]),
    "keynote_warm_mic": (0.94, [("highpass", 120.0, 0.707), ("peaking", 1200.0, 1.6, 1.1), ("peaking", 3200.0, 1.2, 1.4), ("highshelf", 7000.0, -1.5, 0.9)]),
    "boss_stage_baritone": (0.92, [("peaking", 145.0, 2.2, 1.0), ("peaking", 500.0, -1.5, 1.2), ("peaking", 2400.0, 1.8, 1.3)]),
    "mac_8bit_crt": (0.92, [("highpass", 320.0, 0.707), ("peaking", 1450.0, 2.4, 1.4), ("peaking", 2800.0, 1.5, 1.6), ("highshelf", 4600.0, -4.0, 0.9)]),
}


def apply_voice_character_dsp(
    samples: np.ndarray,
    sample_rate: int,
    voice_cfg: dict[str, Any],
    dsp_state: dict[str, Any] | None = None,
) -> np.ndarray:
    """Apply optional character EQ shaping (lazy-imports scipy.signal only when needed)."""
    x = np.asarray(samples, dtype=np.float32)
    if x.size == 0 or sample_rate <= 0 or not isinstance(voice_cfg, dict):
        return x
    preset = str(voice_cfg.get("characterDsp", "")).strip()
    spec = _CHARACTER_DSP_PRESETS.get(preset)
    if spec is None:
        return x

    from scipy import signal as sp_signal

    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
    state_key = (preset, int(sample_rate))
    if dsp_state is not None and dsp_state.get("key") == state_key and "filters" in dsp_state:
        out_gain, filters = float(dsp_state["out_gain"]), dsp_state["filters"]
    else:
        out_gain, bands = spec
        filters = []
        for band in bands:
            b, a = _make_biquad(band[0], band[1], int(sample_rate), band[2], band[3] if len(band) > 3 else 0.9)
            filters.append([b, a, sp_signal.lfilter_zi(b, a) * float(x[0])])
        if dsp_state is not None:
            dsp_state.update({"key": state_key, "out_gain": out_gain, "filters": filters})

    y = x.astype(np.float64)
    for filt in filters:
        y, filt[2] = sp_signal.lfilter(filt[0], filt[1], y, zi=filt[2])
    return np.clip(np.nan_to_num(y * out_gain, nan=0.0, posinf=0.0, neginf=0.0), -1.0, 1.0).astype(np.float32)


def resolve_mlx_sampling(voice_cfg: dict[str, Any], text: str) -> dict[str, Any]:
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


def build_voice_design_instruct(voice_cfg: dict[str, Any], emotion_cfg: dict[str, Any], speed: float = 1.0) -> str:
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
