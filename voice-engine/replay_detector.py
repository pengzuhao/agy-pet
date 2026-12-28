#!/usr/bin/env python3
"""CPU-only Physical Access (PA) loudspeaker replay detector under macOS VPIO.

Designed to estimate whether an incoming 16 kHz utterance is live near-field
human speech vs. external device loudspeaker playback (phone, laptop, TV, or
desk speaker across the room) AFTER macOS VoiceProcessingIO (VPIO) processing
(~100 Hz HPF, AGC, and neural noise suppression).

Key design constraints:
  - Zero heavy new dependencies: uses `numpy` (and `scipy` when available, with
    a pure-`numpy` fallback so it never crashes if `scipy` is absent).
  - Strictly CPU-only: never touches MLX or `METAL_LOCK`.
  - Pluggable optional ONNX PA backend (`AGY_PET_REPLAY_MODEL` or
    `<models_dir>/pa_replay.onnx`) executed via `onnxruntime` CPU provider ONLY
    when both the model file and `onnxruntime` are present.
  - Safe by construction: short utterances (<0.8 s active speech) yield low
    confidence so `soft_threshold_boost()` returns 0.0 and never causes false
    rejections on brief commands.
"""

from __future__ import annotations

import gc
import logging
import math
import os
import threading
import time
from dataclasses import dataclass, field
from fractions import Fraction
from pathlib import Path
from typing import Any, Sequence

import numpy as np

# Lazily populated on first non-16kHz resample so `--lazy` startup avoids importing scipy.
HAS_SCIPY: bool | None = None
_scipy_resample_poly: Any = None


def _get_scipy_resample_poly() -> Any:
    global HAS_SCIPY, _scipy_resample_poly
    if HAS_SCIPY is False:
        return None
    if _scipy_resample_poly is not None:
        return _scipy_resample_poly
    try:
        from scipy.signal import resample_poly as _rp

        _scipy_resample_poly = _rp
        HAS_SCIPY = True
        return _rp
    except Exception:  # pragma: no cover - exercised via unit tests mocking absence
        HAS_SCIPY = False
        _scipy_resample_poly = None
        return None

logger = logging.getLogger("agy-pet.voice-engine.replay_detector")

DEFAULT_SAMPLE_RATE = 16000
ONNX_REPLAY_FILENAME = "pa_replay.onnx"

# Frame / analysis parameters (all frequencies strictly above VPIO ~100 Hz HPF)
FRAME_LEN_SEC = 0.025  # 25 ms (400 samples @ 16 kHz)
FRAME_HOP_SEC = 0.010  # 10 ms (160 samples @ 16 kHz -> 100 Hz envelope rate)
MIN_ACTIVE_RMS = 1e-4

# Soft-weighting guardrails (conservative: never hard-rejects alone)
SOFT_BOOST_MIN_CONFIDENCE = 0.60
SOFT_BOOST_MIN_SCORE = 0.72
SOFT_BOOST_MAX_DELTA = 0.08

# Population-level uncalibrated acoustic priors (derived from VPIO-safe speech physics)
# Each entry: (center, scale, direction, weight) where:
#   direction=+1 means higher value -> more likely replay
#   direction=-1 means lower value -> more likely replay
# Centers sit near the boundary between near-field live speech and reverberant loudspeaker replay
# (with conservative bias in the logistic head to keep live false-positives near zero).
_UNCALIBRATED_PRIORS: dict[str, tuple[float, float, float, float]] = {
    # 1. Modulation spectrum / room reverberation (DRR proxy — strongest VPIO-surviving cues)
    "mod_depth_2_12hz": (0.62, 0.15, -1.0, 0.24),     # Room reverb smears 2-12 Hz syllable depth
    "mod_hf_ratio": (0.10, 0.04, +1.0, 0.16),         # Fast (16-32 Hz) / syllable (2-12 Hz) ratio rises
    "env_dynamic_range_db": (22.0, 6.5, -1.0, 0.14),  # Reverb fills intra-syllable valleys
    "decay_asymmetry": (1.35, 0.18, -1.0, 0.12),      # Reverb/AGC blunts sharp onsets vs decays
    # 2. Sub-band high-frequency roll-off & spectral tilt (all >= 200 Hz, above VPIO HPF)
    "spectral_slope": (-3.40, 0.95, -1.0, 0.18),      # dB/kHz tilt over 0.3-7.5 kHz
    "uhf_ratio_db": (-21.0, 5.0, -1.0, 0.12),         # 5.0-7.6 kHz roll-off from speaker + room
    "hf_ratio_db": (-15.5, 4.5, -1.0, 0.06),          # 3.5-7.5 kHz vs 0.3-3.0 kHz
    # 3. Transducer bandpass coloration (low-mid roll-off + 800-2500 Hz concentration)
    "low_mid_ratio_db": (4.0, 5.5, -1.0, 0.10),       # Small speakers roll off 200-550 Hz
    "mid_band_peaking_db": (-5.2, 4.5, +1.0, 0.10),   # 800-2500 Hz concentration vs shoulders
    # 4. Voiced harmonicity / nonlinear distortion
    "hnr_proxy": (0.72, 0.12, -1.0, 0.08),            # Reverb + speaker THD lowers periodicity
    "hf_flatness": (0.33, 0.10, +1.0, 0.04),          # Diffuse upper-band smearing
}

# Calibrated delta weights when an enrolled owner near-field baseline is provided.
# Keyed by (feature_name, baseline_key, scale, direction, weight).
_CALIBRATED_SPECS: tuple[tuple[str, str, float, float, float], ...] = (
    ("mod_depth_2_12hz", "mod_depth_ref", 0.10, -1.0, 0.24),
    ("mod_hf_ratio", "mod_hf_ratio_ref", 0.035, +1.0, 0.14),
    ("env_dynamic_range_db", "env_dr_ref", 5.0, -1.0, 0.12),
    ("decay_asymmetry", "decay_asymmetry_ref", 0.16, -1.0, 0.12),
    ("spectral_slope", "spectral_slope_ref", 0.75, -1.0, 0.18),
    ("uhf_ratio_db", "uhf_ratio_ref", 3.5, -1.0, 0.14),
    ("hf_ratio_db", "hf_ratio_ref", 3.0, -1.0, 0.08),
    ("low_mid_ratio_db", "low_mid_ratio_ref", 3.5, -1.0, 0.16),
    ("mid_band_peaking_db", "mid_band_peaking_ref", 2.8, +1.0, 0.16),
    ("hnr_proxy", "hnr_ref", 0.09, -1.0, 0.10),
    # Small weight on rms_db because real VPIO AGC can equalize or invert level differences
    ("rms_db", "rms_ref", 6.0, -1.0, 0.04),
)


@dataclass
class ReplayResult:
    available: bool
    backend: str
    replay_score: float
    is_likely_replay: bool
    confidence: float
    features: dict[str, float] = field(default_factory=dict)
    latency_ms: int = 0
    reason: str = ""

    def to_dict(self) -> dict[str, Any]:
        return {
            "available": self.available,
            "backend": self.backend,
            "replayScore": round(float(self.replay_score), 4),
            "isLikelyReplay": bool(self.is_likely_replay),
            "confidence": round(float(self.confidence), 4),
            "features": {k: round(float(v), 5) for k, v in self.features.items()},
            "latencyMs": int(self.latency_ms),
            "reason": self.reason,
        }


def soft_threshold_boost(replay_result: ReplayResult | None) -> float:
    """Return a conservative cosine-threshold bump (+0.00 to +0.08) for speaker_gate.

    Designed strictly as a soft-weighting signal, NEVER as a hard solo rejector:
      - Returns 0.0 when detector is unavailable, confidence < 0.60, or
        replay_score < 0.72 (including all short <0.8 s utterances).
      - Smoothly ramps up to +0.08 only on confident, high-score replay detections.
    """
    if replay_result is None or not replay_result.available:
        return 0.0
    conf = float(replay_result.confidence)
    score = float(replay_result.replay_score)
    if not (math.isfinite(conf) and math.isfinite(score)):
        return 0.0
    if conf < SOFT_BOOST_MIN_CONFIDENCE or score < SOFT_BOOST_MIN_SCORE:
        return 0.0

    # Smooth ramp: score 0.72 -> ~0.071, 0.98 -> 1.0; confidence 0.60 -> 0.50, 1.0 -> 1.0
    score_factor = max(0.0, min(1.0, (score - 0.70) / 0.28))
    conf_factor = 0.50 + 0.50 * max(
        0.0,
        min(1.0, (conf - SOFT_BOOST_MIN_CONFIDENCE) / (1.0 - SOFT_BOOST_MIN_CONFIDENCE)),
    )
    boost = SOFT_BOOST_MAX_DELTA * score_factor * conf_factor
    return round(max(0.0, min(SOFT_BOOST_MAX_DELTA, boost)), 4)


def _sigmoid(x: float) -> float:
    if x >= 35.0:
        return 1.0
    if x <= -35.0:
        return 0.0
    return 1.0 / (1.0 + math.exp(-x))


def _resample_to_16k(samples: np.ndarray, sample_rate: int) -> np.ndarray:
    """Resample mono float32 audio to 16 kHz using scipy when present, else numpy interp."""
    sr = int(sample_rate)
    if sr == DEFAULT_SAMPLE_RATE or samples.size == 0:
        return samples.astype(np.float32, copy=False)
    if sr <= 0:
        return samples.astype(np.float32, copy=False)

    rp = _get_scipy_resample_poly()
    if rp is not None:
        g = math.gcd(sr, DEFAULT_SAMPLE_RATE)
        up = DEFAULT_SAMPLE_RATE // g
        down = sr // g
        if max(up, down) > 512:
            frac = Fraction(DEFAULT_SAMPLE_RATE, sr).limit_denominator(256)
            up, down = frac.numerator, frac.denominator
        if 0 < up <= 512 and 0 < down <= 512:
            return rp(samples, up, down).astype(np.float32)

    # Pure-numpy linear interpolation fallback (fast, zero extra deps)
    out_len = max(1, int(round(samples.size * float(DEFAULT_SAMPLE_RATE) / float(sr))))
    old_idx = np.linspace(0.0, samples.size - 1.0, num=out_len, dtype=np.float64)
    return np.interp(old_idx, np.arange(samples.size, dtype=np.float64), samples).astype(
        np.float32
    )


def _sanitize_audio(samples: Any, sample_rate: int) -> np.ndarray:
    x = np.asarray(samples, dtype=np.float32)
    if x.ndim == 0:
        return np.zeros(0, dtype=np.float32)
    if x.ndim > 1:
        x = np.mean(x, axis=-1, dtype=np.float32)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0).astype(np.float32, copy=False)
    if int(sample_rate) != DEFAULT_SAMPLE_RATE and x.size > 0:
        x = _resample_to_16k(x, int(sample_rate))
    return x


def _frame_signal(x: np.ndarray, frame_len: int, hop_len: int) -> np.ndarray:
    if x.size < frame_len:
        return np.zeros((0, frame_len), dtype=np.float32)
    n_frames = 1 + (x.size - frame_len) // hop_len
    stride = x.strides[0]
    shape = (n_frames, frame_len)
    strides = (hop_len * stride, stride)
    return np.lib.stride_tricks.as_strided(x, shape=shape, strides=strides).copy()


def extract_vpio_pa_features(
    samples_16k: np.ndarray,
    sample_rate: int = DEFAULT_SAMPLE_RATE,
) -> tuple[dict[str, float], dict[str, float]]:
    """Extract VPIO-surviving PA acoustic features using pure NumPy FFT/DSP.

    Returns:
      (features, meta) where meta carries duration / activity diagnostics used
      to compute confidence safely.
    """
    x = _sanitize_audio(samples_16k, sample_rate)
    sr = DEFAULT_SAMPLE_RATE
    total_sec = float(x.size) / float(sr)

    frame_len = int(round(FRAME_LEN_SEC * sr))  # 400
    hop_len = int(round(FRAME_HOP_SEC * sr))    # 160
    n_fft = 512

    if x.size < frame_len:
        return {}, {
            "total_sec": total_sec,
            "active_sec": 0.0,
            "active_ratio": 0.0,
            "rms": 0.0,
            "valid": 0.0,
        }

    # Remove DC offset (VPIO already high-passes ~100 Hz; removing residual DC keeps FFT clean)
    x = x - float(np.mean(x))
    overall_rms = float(np.sqrt(np.mean(x * x)))
    if not math.isfinite(overall_rms) or overall_rms < MIN_ACTIVE_RMS:
        return {}, {
            "total_sec": total_sec,
            "active_sec": 0.0,
            "active_ratio": 0.0,
            "rms": overall_rms if math.isfinite(overall_rms) else 0.0,
            "valid": 0.0,
        }

    frames = _frame_signal(x, frame_len, hop_len)
    n_frames = frames.shape[0]
    if n_frames < 5:
        return {}, {
            "total_sec": total_sec,
            "active_sec": 0.0,
            "active_ratio": 0.0,
            "rms": overall_rms,
            "valid": 0.0,
        }

    # Windowed STFT power spectrum
    window = np.hanning(frame_len).astype(np.float32)
    spec = np.fft.rfft(frames * window, n=n_fft, axis=1)
    power = (spec.real * spec.real + spec.imag * spec.imag).astype(np.float64) + 1e-12
    freqs = np.fft.rfftfreq(n_fft, d=1.0 / float(sr))

    # Speech-band frame energy (250-3500 Hz, above VPIO HPF) for activity gating
    core_mask = (freqs >= 250.0) & (freqs <= 3500.0)
    core_energy = np.mean(power[:, core_mask], axis=1)
    frame_rms = np.sqrt(np.mean(frames * frames, axis=1))
    peak_rms = float(np.percentile(frame_rms, 95))
    if peak_rms < MIN_ACTIVE_RMS:
        return {}, {
            "total_sec": total_sec,
            "active_sec": 0.0,
            "active_ratio": 0.0,
            "rms": overall_rms,
            "valid": 0.0,
        }

    # Active speech frames: above both relative floor (-24 dB of P95) and absolute silence floor
    active_thresh = max(peak_rms * 0.08, MIN_ACTIVE_RMS * 2.0)
    active_mask = frame_rms >= active_thresh
    active_frames = int(np.sum(active_mask))
    active_sec = float(active_frames) * FRAME_HOP_SEC
    active_ratio = float(active_frames) / float(max(1, n_frames))

    if active_frames < 4:
        return {}, {
            "total_sec": total_sec,
            "active_sec": active_sec,
            "active_ratio": active_ratio,
            "rms": overall_rms,
            "valid": 0.0,
        }

    p_act = power[active_mask]
    active_rms = float(np.sqrt(np.mean(frame_rms[active_mask] ** 2)))
    rms_db = float(20.0 * math.log10(max(active_rms, 1e-7)))

    # --- 1. Sub-band spectral ratios & high-frequency roll-off (all >= 200 Hz) ---
    b_low_mid = (freqs >= 200.0) & (freqs <= 550.0)
    b_low_sh = (freqs >= 250.0) & (freqs <= 700.0)
    b_core = (freqs >= 300.0) & (freqs <= 3000.0)
    b_mid = (freqs >= 800.0) & (freqs <= 2500.0)
    b_hi_sh = (freqs >= 3000.0) & (freqs <= 7000.0)
    b_hf = (freqs >= 3500.0) & (freqs <= 7500.0)
    b_uhf = (freqs >= 5000.0) & (freqs <= 7600.0)
    b_tilt = (freqs >= 300.0) & (freqs <= 7500.0)

    e_low_mid = float(np.mean(np.sum(p_act[:, b_low_mid], axis=1)))
    e_low_sh = float(np.mean(np.sum(p_act[:, b_low_sh], axis=1)))
    e_core = float(np.mean(np.sum(p_act[:, b_core], axis=1)))
    e_mid = float(np.mean(np.sum(p_act[:, b_mid], axis=1)))
    e_hi_sh = float(np.mean(np.sum(p_act[:, b_hi_sh], axis=1)))
    e_hf = float(np.mean(np.sum(p_act[:, b_hf], axis=1)))
    e_uhf = float(np.mean(np.sum(p_act[:, b_uhf], axis=1)))

    hf_ratio_db = float(10.0 * math.log10((e_hf + 1e-12) / (e_core + 1e-12)))
    uhf_ratio_db = float(10.0 * math.log10((e_uhf + 1e-12) / (e_core + 1e-12)))
    low_mid_ratio_db = float(10.0 * math.log10((e_low_mid + 1e-12) / (e_mid + 1e-12)))

    # Mid-band resonance peaking / bandpass coloration (800-2500 Hz vs lower & upper shoulders)
    mid_band_peaking_db = float(
        10.0 * math.log10((e_mid + 1e-12) / (e_low_sh + e_hi_sh + 1e-12))
    )

    # Spectral slope (dB/kHz) over 0.3-7.5 kHz from mean active log-power spectrum
    mean_spec_db = 10.0 * np.log10(np.mean(p_act, axis=0) + 1e-12)
    f_khz = freqs[b_tilt] / 1000.0
    y_db = mean_spec_db[b_tilt]
    f_c = f_khz - float(np.mean(f_khz))
    y_c = y_db - float(np.mean(y_db))
    denom = float(np.dot(f_c, f_c)) + 1e-12
    spectral_slope = float(np.dot(f_c, y_c) / denom)

    # Upper-band spectral flatness (3.5-7.5 kHz)
    p_hf = p_act[:, b_hf]
    geo_hf = np.exp(np.mean(np.log(p_hf), axis=1))
    arith_hf = np.mean(p_hf, axis=1)
    hf_flatness = float(np.median(geo_hf / (arith_hf + 1e-12)))

    # Mid-band spectral peakiness (800-2500 Hz mean spectrum peak-to-median dB)
    mid_db = mean_spec_db[b_mid]
    mid_spectral_peakiness = float(np.max(mid_db) - np.median(mid_db))

    # --- 2. Modulation spectrum & reverberation (DRR / decay proxy) ---
    # Use the active speech span (from first active frame to last active frame)
    # so leading/trailing silence doesn't distort envelope statistics, while keeping
    # intra-utterance syllable dips intact!
    act_indices = np.flatnonzero(active_mask)
    span_start = int(act_indices[0])
    span_end = int(act_indices[-1]) + 1
    span_power = power[span_start:span_end]
    span_core = core_energy[span_start:span_end]

    # Sub-band envelope modulation depth (averaged across 4 speech sub-bands from 300-4800 Hz)
    mod_bands = (
        (300.0, 750.0),
        (750.0, 1500.0),
        (1500.0, 3000.0),
        (3000.0, 4800.0),
    )
    env_rate = 1.0 / FRAME_HOP_SEC  # 100 Hz
    band_mod_depths: list[float] = []
    band_mod_hf_ratios: list[float] = []
    n_span = span_power.shape[0]

    if n_span >= 16:
        env_win = np.hanning(n_span).astype(np.float64)
        mod_nfft = 1 << int(math.ceil(math.log2(max(64, n_span))))
        mod_freqs = np.fft.rfftfreq(mod_nfft, d=1.0 / env_rate)
        m_syll = (mod_freqs >= 2.0) & (mod_freqs <= 12.0)
        m_fast = (mod_freqs >= 16.0) & (mod_freqs <= 32.0)

        for f_lo, f_hi in mod_bands:
            bm = (freqs >= f_lo) & (freqs <= f_hi)
            # Intensity envelope (power) normalized by its mean (STI modulation index)
            env = np.mean(span_power[:, bm], axis=1)
            env_mean = float(np.mean(env))
            if env_mean <= 1e-12:
                continue
            env_amp = np.sqrt(np.maximum(env, 1e-12))
            env_amp_mean = float(np.mean(env_amp))
            env_norm = (env_amp - env_amp_mean) / (env_amp_mean + 1e-12)
            mspec = np.abs(np.fft.rfft(env_norm * env_win, n=mod_nfft)) ** 2
            e_syll = float(np.sum(mspec[m_syll]))
            e_fast = float(np.sum(mspec[m_fast]))
            # Parseval-normalized RMS modulation index (duration & FFT-size invariant)
            win_norm = float(np.sum(env_win * env_win)) + 1e-12
            mod_idx = math.sqrt(max(0.0, (2.0 * e_syll) / (float(mod_nfft) * win_norm + 1e-12)))
            band_mod_depths.append(mod_idx)
            band_mod_hf_ratios.append(float((e_fast + 1e-12) / (e_syll + 1e-12)))

    mod_depth_2_12hz = (
        float(np.mean(band_mod_depths)) if band_mod_depths else 0.0
    )
    mod_hf_ratio = (
        float(np.mean(band_mod_hf_ratios)) if band_mod_hf_ratios else 0.0
    )

    # Envelope dynamic range & onset/decay slope asymmetry (reverb slows decays!)
    log_env_db = 10.0 * np.log10(np.maximum(span_core, 1e-12))
    if log_env_db.size >= 5:
        # 3-frame moving average (~30 ms) suppresses frame-level jitter
        kernel = np.array([0.25, 0.5, 0.25], dtype=np.float64)
        smooth_db = np.convolve(log_env_db, kernel, mode="valid")
        env_dynamic_range_db = float(
            np.percentile(smooth_db, 90) - np.percentile(smooth_db, 15)
        )
        diffs = np.diff(smooth_db)
        pos = diffs[diffs > 0.25]
        neg = -diffs[diffs < -0.25]
        if pos.size >= 3 and neg.size >= 3:
            mean_onset = float(np.mean(pos))
            mean_decay = float(np.mean(neg))
            decay_asymmetry = float(mean_onset / (mean_decay + 1e-6))
        else:
            decay_asymmetry = 1.0
    else:
        env_dynamic_range_db = 0.0
        decay_asymmetry = 1.0

    # --- 3. Voiced harmonicity (autocorrelation HNR proxy) ---
    # Pitch lags: 80 Hz (200 samples) to 400 Hz (40 samples) at 16 kHz
    lag_min = int(sr // 400)  # 40
    lag_max = int(sr // 80)   # 200
    act_frames = frames[active_mask]
    # Subsample up to 80 evenly spaced active frames to keep CPU latency < 5 ms
    if act_frames.shape[0] > 80:
        idx = np.linspace(0, act_frames.shape[0] - 1, num=80, dtype=np.int64)
        hnr_frames = act_frames[idx]
    else:
        hnr_frames = act_frames

    # Fast FFT-based normalized autocorrelation across all selected frames at once
    ac_nfft = 1024
    f_centered = hnr_frames - np.mean(hnr_frames, axis=1, keepdims=True)
    ac_spec = np.fft.rfft(f_centered, n=ac_nfft, axis=1)
    ac_full = np.fft.irfft(ac_spec.real ** 2 + ac_spec.imag ** 2, n=ac_nfft, axis=1)
    r0 = ac_full[:, 0] + 1e-12
    pitch_peaks = np.max(ac_full[:, lag_min : lag_max + 1], axis=1) / r0
    # Take upper half of active frames (voiced nuclei, excluding unvoiced fricatives)
    voiced_peaks = pitch_peaks[pitch_peaks >= float(np.median(pitch_peaks))]
    hnr_proxy = float(np.clip(np.mean(voiced_peaks), 0.0, 1.0)) if voiced_peaks.size else 0.0

    # Clipping fraction (informational / confidence guard)
    clip_ratio = float(np.mean(np.abs(x) >= 0.995))

    features = {
        "rms_db": rms_db,
        "hf_ratio_db": hf_ratio_db,
        "uhf_ratio_db": uhf_ratio_db,
        "low_mid_ratio_db": low_mid_ratio_db,
        "spectral_slope": spectral_slope,
        "hf_flatness": hf_flatness,
        "mid_band_peaking_db": mid_band_peaking_db,
        "mid_spectral_peakiness": mid_spectral_peakiness,
        "mod_depth_2_12hz": mod_depth_2_12hz,
        "mod_hf_ratio": mod_hf_ratio,
        "env_dynamic_range_db": env_dynamic_range_db,
        "decay_asymmetry": decay_asymmetry,
        "hnr_proxy": hnr_proxy,
        "active_speech_sec": active_sec,
        "active_speech_ratio": active_ratio,
    }
    meta = {
        "total_sec": total_sec,
        "active_sec": active_sec,
        "active_ratio": active_ratio,
        "rms": active_rms,
        "clip_ratio": clip_ratio,
        "valid": 1.0,
    }
    return features, meta


def _compute_confidence(meta: dict[str, float], calibrated: bool) -> float:
    """Compute conservative confidence in [0.0, 1.0].

    Enforces:
      - active_sec < 0.50s -> confidence <= 0.25
      - active_sec < 0.80s -> confidence < 0.52 (strictly below 0.60 soft-boost gate!)
      - active_sec >= 1.8s -> up to 0.92 (uncalibrated) or 0.96 (calibrated)
    """
    if meta.get("valid", 0.0) <= 0.0:
        return 0.0
    active_sec = float(meta.get("active_sec", 0.0))
    if active_sec <= 0.0:
        return 0.0

    if active_sec < 0.50:
        dur_conf = 0.25 * (active_sec / 0.50)
    elif active_sec < 0.80:
        dur_conf = 0.25 + 0.25 * ((active_sec - 0.50) / 0.30)
    elif active_sec < 1.80:
        dur_conf = 0.58 + 0.32 * ((active_sec - 0.80) / 1.00)
    else:
        dur_conf = 0.90 + 0.06 * min(1.0, (active_sec - 1.80) / 2.20)

    # Slight penalty if audio is heavily clipped or nearly all silence
    clip_ratio = float(meta.get("clip_ratio", 0.0))
    if clip_ratio > 0.02:
        dur_conf *= max(0.5, 1.0 - min(0.5, clip_ratio * 4.0))

    cap = 0.96 if calibrated else 0.90
    if active_sec < 0.80:
        cap = min(cap, 0.50)
    return float(max(0.0, min(cap, dur_conf)))


def _score_uncalibrated(features: dict[str, float]) -> tuple[float, list[str]]:
    weighted_sum = 0.0
    total_weight = 0.0
    top_cues: list[tuple[float, str]] = []

    for fname, (center, scale, direction, weight) in _UNCALIBRATED_PRIORS.items():
        if fname not in features:
            continue
        val = float(features[fname])
        if not math.isfinite(val):
            continue
        z = direction * (val - center) / max(scale, 1e-6)
        # Soft-clip individual z-scores so no single quirk (e.g. a bright voice) dominates
        z_clipped = max(-2.5, min(2.5, z))
        weighted_sum += weight * z_clipped
        total_weight += weight
        if z_clipped > 0.55:
            top_cues.append((weight * z_clipped, fname))

    if total_weight <= 0.0:
        return 0.0, []

    avg_z = weighted_sum / total_weight
    # Centered with slight conservative bias (-0.25) to keep live false-positives low
    score = _sigmoid(2.1 * (avg_z - 0.15))
    top_cues.sort(reverse=True)
    return float(score), [name for _, name in top_cues[:3]]


def _score_calibrated(
    features: dict[str, float],
    owner_baseline: dict[str, float],
) -> tuple[float, list[str], int]:
    """Score relative to the enrolled owner's near-field baseline."""
    weighted_sum = 0.0
    total_weight = 0.0
    matched = 0
    top_cues: list[tuple[float, str]] = []

    for fname, bkey, default_scale, direction, weight in _CALIBRATED_SPECS:
        if fname not in features or bkey not in owner_baseline:
            continue
        val = float(features[fname])
        ref = float(owner_baseline[bkey])
        if not (math.isfinite(val) and math.isfinite(ref)):
            continue

        # Accept rms_ref either in linear amplitude (0..1) or dB (<=0)
        if bkey == "rms_ref" and ref > 0.0:
            ref = 20.0 * math.log10(max(ref, 1e-7))

        # Optional per-feature std in baseline (e.g. "<bkey>_std") widens tolerance safely
        std_key = f"{bkey}_std"
        scale = default_scale
        if std_key in owner_baseline:
            ref_std = float(owner_baseline[std_key])
            if math.isfinite(ref_std) and ref_std > 0.0:
                scale = max(default_scale, ref_std * 2.0)

        z = direction * (val - ref) / max(scale, 1e-6)
        z_clipped = max(-2.2, min(2.8, z))
        weighted_sum += weight * z_clipped
        total_weight += weight
        matched += 1
        if z_clipped > 0.65:
            top_cues.append((weight * z_clipped, f"delta_{fname}"))

    if matched == 0 or total_weight <= 0.0:
        return 0.0, [], 0

    avg_z = weighted_sum / total_weight
    # Positive delta from owner's own live baseline strongly indicates acoustic channel change
    score = _sigmoid(2.3 * (avg_z - 0.55))
    top_cues.sort(reverse=True)
    return float(score), [name for _, name in top_cues[:3]], matched


class ReplayDetector:
    """VPIO-aware PA loudspeaker replay detector with optional CPU ONNX slot."""

    def __init__(
        self,
        models_dir: Path | str | None = None,
        *,
        threshold: float = 0.65,
        sample_rate: int = DEFAULT_SAMPLE_RATE,
        num_threads: int = 1,
    ) -> None:
        self.models_dir = Path(models_dir) if models_dir is not None else None
        self.threshold = float(threshold)
        self.sample_rate = int(sample_rate)
        self.num_threads = max(1, min(2, int(num_threads)))

        self._onnx_lock = threading.Lock()
        self._onnx_session: Any = None
        self._onnx_input_name: str | None = None
        self._onnx_loaded_path: str | None = None
        self._onnx_failed: bool = False

    def is_loaded(self) -> bool:
        return self._onnx_session is not None

    def unload(self) -> None:
        with self._onnx_lock:
            had = self._onnx_session is not None
            self._onnx_session = None
            self._onnx_input_name = None
            self._onnx_loaded_path = None
            self._onnx_failed = False
        if had:
            gc.collect()

    def _resolve_onnx_model(self) -> Path | None:
        env_path = os.environ.get("AGY_PET_REPLAY_MODEL", "").strip()
        if env_path:
            p = Path(env_path).expanduser()
            if p.is_file():
                return p
        if self.models_dir is not None:
            cand = self.models_dir / ONNX_REPLAY_FILENAME
            if cand.is_file():
                return cand
        return None

    def _ensure_onnx_loaded(self) -> bool:
        if self._onnx_session is not None:
            return True
        if self._onnx_failed:
            return False
        model_path = self._resolve_onnx_model()
        if model_path is None:
            return False

        with self._onnx_lock:
            if self._onnx_session is not None:
                return True
            if self._onnx_failed:
                return False
            try:
                import onnxruntime as ort  # type: ignore[import-not-found]

                opts = ort.SessionOptions()
                opts.intra_op_num_threads = self.num_threads
                opts.inter_op_num_threads = 1
                session = ort.InferenceSession(
                    str(model_path),
                    sess_options=opts,
                    providers=["CPUExecutionProvider"],
                )
                self._onnx_session = session
                self._onnx_input_name = session.get_inputs()[0].name
                self._onnx_loaded_path = str(model_path)
                logger.info(
                    "Loaded optional ONNX PA replay model from %s (CPUExecutionProvider)",
                    model_path,
                )
                return True
            except Exception as exc:
                logger.info(
                    "Optional ONNX PA replay model %s unavailable (%s); using acoustic_pa_v1",
                    model_path,
                    exc,
                )
                self._onnx_failed = True
                return False

    def backend_name(self) -> str:
        if self._ensure_onnx_loaded():
            return "onnx_pa"
        return "acoustic_pa_v1"

    def _run_onnx_pa(self, x_16k: np.ndarray) -> float | None:
        """Run optional CPU ONNX PA model expecting raw 16k waveform [1, T]."""
        if not self._ensure_onnx_loaded():
            return None
        with self._onnx_lock:
            session = self._onnx_session
            input_name = self._onnx_input_name
        if session is None or not input_name:
            return None
        try:
            # Pad/crop to 4.0 s (64000 samples) if model expects fixed length, else dynamic [1, T]
            inp_shape = session.get_inputs()[0].shape
            wav = x_16k.astype(np.float32, copy=False)
            if len(inp_shape) >= 2 and isinstance(inp_shape[-1], int) and inp_shape[-1] > 0:
                target_len = int(inp_shape[-1])
                if wav.size >= target_len:
                    wav = wav[:target_len]
                else:
                    wav = np.pad(wav, (0, target_len - wav.size))
            feed = {input_name: wav.reshape(1, -1)}
            outputs = session.run(None, feed)
            logits = np.asarray(outputs[0], dtype=np.float32).reshape(-1)
            if logits.size == 1:
                val = float(logits[0])
                return val if 0.0 <= val <= 1.0 else _sigmoid(val)
            if logits.size >= 2:
                # Convention: [bonafide_logit, spoof_logit] -> softmax P(spoof)
                m = float(np.max(logits[:2]))
                e0 = math.exp(float(logits[0]) - m)
                e1 = math.exp(float(logits[1]) - m)
                return float(e1 / (e0 + e1 + 1e-12))
            return None
        except Exception as exc:
            logger.warning("ONNX PA inference failed (%s); falling back to acoustic_pa_v1", exc)
            return None

    def build_owner_baseline(
        self,
        samples_list: Sequence[np.ndarray] | np.ndarray,
        *,
        sample_rate: int | None = None,
    ) -> dict[str, float]:
        """Compute owner near-field acoustic baseline from 1+ enrolled live clips."""
        sr = self.sample_rate if sample_rate is None else int(sample_rate)
        if isinstance(samples_list, np.ndarray):
            clips = [samples_list] if samples_list.ndim <= 1 else [samples_list[i] for i in range(samples_list.shape[0])]
        else:
            clips = list(samples_list)

        feat_rows: list[dict[str, float]] = []
        for clip in clips:
            feats, meta = extract_vpio_pa_features(clip, sample_rate=sr)
            if meta.get("valid", 0.0) > 0.0 and meta.get("active_sec", 0.0) >= 0.4:
                feat_rows.append(feats)

        if not feat_rows:
            return {}

        baseline: dict[str, float] = {}
        mapping = {
            "rms_db": "rms_ref",
            "hf_ratio_db": "hf_ratio_ref",
            "uhf_ratio_db": "uhf_ratio_ref",
            "low_mid_ratio_db": "low_mid_ratio_ref",
            "mid_band_peaking_db": "mid_band_peaking_ref",
            "mod_depth_2_12hz": "mod_depth_ref",
            "mod_hf_ratio": "mod_hf_ratio_ref",
            "decay_asymmetry": "decay_asymmetry_ref",
            "env_dynamic_range_db": "env_dr_ref",
            "hnr_proxy": "hnr_ref",
            "spectral_slope": "spectral_slope_ref",
        }
        for fname, bkey in mapping.items():
            vals = [r[fname] for r in feat_rows if fname in r and math.isfinite(r[fname])]
            if not vals:
                continue
            baseline[bkey] = float(np.median(vals))
            if len(vals) >= 3:
                baseline[f"{bkey}_std"] = float(np.std(vals))
        baseline["clips_count"] = float(len(feat_rows))
        return baseline

    def detect(
        self,
        samples_f32: np.ndarray,
        *,
        sample_rate: int | None = None,
        owner_baseline: dict[str, float] | None = None,
    ) -> ReplayResult:
        """Estimate loudspeaker replay probability for an audio buffer."""
        t0 = time.perf_counter()
        sr = self.sample_rate if sample_rate is None else int(sample_rate)
        x_16k = _sanitize_audio(samples_f32, sr)
        features, meta = extract_vpio_pa_features(x_16k, sample_rate=DEFAULT_SAMPLE_RATE)

        if meta.get("valid", 0.0) <= 0.0:
            latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
            return ReplayResult(
                available=True,
                backend="acoustic_pa_v1",
                replay_score=0.0,
                is_likely_replay=False,
                confidence=0.0,
                features=features,
                latency_ms=latency_ms,
                reason="silence_or_insufficient_signal",
            )

        active_sec = float(meta.get("active_sec", 0.0))

        # Optional ONNX PA backend path (CPU only)
        onnx_score = self._run_onnx_pa(x_16k)
        if onnx_score is not None:
            confidence = _compute_confidence(meta, calibrated=False)
            is_replay = bool(onnx_score >= self.threshold and confidence >= 0.55)
            latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
            reason = (
                "short_utterance_low_confidence"
                if active_sec < 0.80
                else ("onnx_pa_replay_detected" if is_replay else "onnx_pa_live_speech")
            )
            return ReplayResult(
                available=True,
                backend="onnx_pa",
                replay_score=float(max(0.0, min(1.0, onnx_score))),
                is_likely_replay=is_replay,
                confidence=confidence,
                features=features,
                latency_ms=latency_ms,
                reason=reason,
            )

        # Acoustic PA backend
        uncal_score, uncal_cues = _score_uncalibrated(features)
        calibrated = False
        cues = uncal_cues

        if owner_baseline:
            cal_score, cal_cues, matched = _score_calibrated(features, owner_baseline)
            if matched >= 2:
                calibrated = True
                # Blend calibrated relative shift (dominant) with uncalibrated prior
                # Proportional to how many baseline keys were supplied
                cal_blend = min(0.80, 0.35 + 0.10 * matched)
                replay_score = cal_blend * cal_score + (1.0 - cal_blend) * uncal_score
                cues = cal_cues if cal_cues else uncal_cues
            else:
                replay_score = uncal_score
        else:
            replay_score = uncal_score

        confidence = _compute_confidence(meta, calibrated=calibrated)
        replay_score = float(max(0.0, min(1.0, replay_score)))
        is_replay = bool(replay_score >= self.threshold and confidence >= 0.55)

        if active_sec < 0.80:
            reason = f"short_utterance_low_confidence({active_sec:.2f}s)"
        elif is_replay:
            cue_str = ",".join(cues) if cues else "multi_band_reverb"
            prefix = "calibrated_replay" if calibrated else "acoustic_replay"
            reason = f"{prefix}:{cue_str}"
        else:
            reason = "calibrated_live_speech" if calibrated else "acoustic_live_speech"

        latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
        return ReplayResult(
            available=True,
            backend="acoustic_pa_v1",
            replay_score=replay_score,
            is_likely_replay=is_replay,
            confidence=confidence,
            features=features,
            latency_ms=latency_ms,
            reason=reason,
        )
