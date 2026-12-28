#!/usr/bin/env python3
"""Gated Target Speaker Extraction (TSE) module for simultaneous overlapping speech.

Evaluates and executes L3 Target Speaker Extraction on 16 kHz mono audio strictly
on CPU (never touching MLX / METAL_LOCK):
  1. Strict gray-zone trigger (`should_trigger_tse`): NEVER runs on clean
     single-speaker owner speech (`owner_score >= threshold + 0.08`), ultra-short
     utterances (`< 0.80 s`), or pure bystander audio with no owner presence.
  2. Pluggable neural backends (optional, CPU-only):
     - `sherpa_voxlock`: Native `sherpa_onnx.OfflineSpeechDenoiser` with
       `OfflineSpeechDenoiserVoxLockModelConfig` (`enroll.onnx` + `chunk_int8.onnx`
       + owner reference WAV path) — zero new Python dependencies!
     - `onnx_tse`: Generic CPU `onnxruntime` slot (`AGY_PET_TSE_MODEL` or
       `<models_dir>/tse_model.onnx`) supporting `(mix_wav_or_stft, speaker_emb) -> target_wav`.
  3. Zero-dependency DSP baseline (`spectral_tse_v1`):
     - Enrolled owner long-term spectral envelope + F0 pitch/harmonic profile
       combined with STFT soft Wiener masking (pure NumPy, <10 ms CPU).
     - Serves as an empirical zero-dep baseline to quantify the physics ceiling
       of monaural DSP vs. neural TSE (VoxLock / WeSep BSRNN / MossFormer2-TSE).
"""

from __future__ import annotations

import logging
import math
import os
import threading
import time
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path
from typing import Any, Callable, Sequence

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
    except Exception:  # pragma: no cover
        HAS_SCIPY = False
        _scipy_resample_poly = None
        return None

logger = logging.getLogger("agy-pet.voice-engine.tse_extractor")

TSE_SAMPLE_RATE = 16000
ONNX_TSE_FILENAME = "tse_model.onnx"
VOXLOCK_DIRNAME = "sherpa-onnx-voxlock-int8"

# Gray-zone gating constants
TSE_MIN_SPEECH_SEC = 0.80
TSE_CLEAN_MARGIN = 0.08          # Never touch audio with owner_score >= threshold + 0.08
TSE_MIN_OWNER_FLOOR = 0.18       # Below this (with no strong window), treat as pure bystander
TSE_WINDOW_HINT_FLOOR = 0.24     # Minimum per-window score suggesting owner presence under heavy overlap

# STFT parameters for spectral_tse_v1 (512-pt Hann, 75% overlap -> exact COLA)
_STFT_NFFT = 512
_STFT_HOP = 128


@dataclass
class TSEResult:
    applied: bool
    backend: str
    audio: np.ndarray
    input_score: float | None = None
    output_score: float | None = None
    score_gain: float = 0.0
    latency_ms: int = 0
    reason: str = ""

    def to_dict(self) -> dict[str, Any]:
        return {
            "applied": bool(self.applied),
            "backend": self.backend,
            "inputScore": round(float(self.input_score), 4) if self.input_score is not None else None,
            "outputScore": round(float(self.output_score), 4) if self.output_score is not None else None,
            "scoreGain": round(float(self.score_gain), 4),
            "latencyMs": int(self.latency_ms),
            "reason": self.reason,
        }


def should_trigger_tse(
    owner_score: float | None,
    threshold: float,
    window_scores: Sequence[float] | None,
    speech_sec: float,
    *,
    min_owner_floor: float = TSE_MIN_OWNER_FLOOR,
    window_hint_floor: float = TSE_WINDOW_HINT_FLOOR,
) -> bool:
    """Strict gray-zone gate deciding whether L3 TSE should run.

    Guarantees:
      - NEVER triggers on clean single-speaker owner speech (`owner_score >= threshold + 0.08`).
      - NEVER triggers on short utterances (`speech_sec < 0.80`).
      - NEVER triggers on pure bystander speech where neither whole-utterance nor
        local sliding windows show plausible owner voice presence.
      - Triggers ONLY when overlap/mixture is suspected (borderline/degraded whole
        score or heterogeneous sliding-window scores with owner presence).
    """
    if speech_sec < TSE_MIN_SPEECH_SEC:
        return False
    if owner_score is None or not math.isfinite(float(owner_score)):
        return False

    score = float(owner_score)
    thr = float(threshold)
    win_vals = [float(w) for w in (window_scores or ()) if math.isfinite(float(w))]
    max_win = max(win_vals) if win_vals else score
    min_win = min(win_vals) if win_vals else score

    # Rule 1: Clean single-speaker owner audio must pass through untouched
    if score >= thr + TSE_CLEAN_MARGIN:
        return False

    # Rule 2: Borderline accepted audio (threshold <= score < threshold + 0.08)
    # Trigger ONLY if sliding windows show strong heterogeneity (partial bystander overlap)
    if score >= thr:
        if len(win_vals) >= 2 and min_win < (thr - 0.06) and max_win >= (thr - 0.05):
            return True
        return False

    # Rule 3: Failed whole-utterance check (score < threshold)
    # Trigger if whole score sits in the overlap gray zone OR a local window hints at owner voice
    if score >= float(min_owner_floor):
        return True
    window_hint_thr = max(float(window_hint_floor), thr - 0.14)
    if win_vals and max_win >= window_hint_thr:
        return True

    return False


def _sanitize_audio_16k(samples: Any, sample_rate: int = TSE_SAMPLE_RATE) -> np.ndarray:
    x = np.asarray(samples, dtype=np.float32)
    if x.ndim == 0:
        return np.zeros(0, dtype=np.float32)
    if x.ndim > 1:
        x = np.mean(x, axis=-1, dtype=np.float32)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0).astype(np.float32, copy=False)
    sr = int(sample_rate)
    if sr != TSE_SAMPLE_RATE and sr > 0 and x.size > 0:
        rp = _get_scipy_resample_poly()
        if rp is not None:
            g = math.gcd(sr, TSE_SAMPLE_RATE)
            up = TSE_SAMPLE_RATE // g
            down = sr // g
            if max(up, down) > 512:
                frac = Fraction(TSE_SAMPLE_RATE, sr).limit_denominator(256)
                up, down = frac.numerator, frac.denominator
            if 0 < up <= 512 and 0 < down <= 512:
                x = rp(x, up, down).astype(np.float32)
            else:
                out_len = max(1, int(round(x.size * float(TSE_SAMPLE_RATE) / float(sr))))
                idx = np.linspace(0.0, x.size - 1.0, num=out_len, dtype=np.float64)
                x = np.interp(idx, np.arange(x.size, dtype=np.float64), x).astype(np.float32)
        else:
            out_len = max(1, int(round(x.size * float(TSE_SAMPLE_RATE) / float(sr))))
            idx = np.linspace(0.0, x.size - 1.0, num=out_len, dtype=np.float64)
            x = np.interp(idx, np.arange(x.size, dtype=np.float64), x).astype(np.float32)
    return x


def _stft(x: np.ndarray, n_fft: int = _STFT_NFFT, hop: int = _STFT_HOP) -> tuple[np.ndarray, int]:
    """Compute Hann-windowed STFT returning complex array of shape [n_frames, n_fft//2 + 1]."""
    orig_len = int(x.size)
    if orig_len == 0:
        return np.zeros((0, n_fft // 2 + 1), dtype=np.complex64), 0
    pad = n_fft
    x_pad = np.pad(x.astype(np.float32, copy=False), (pad, pad), mode="reflect" if orig_len > 1 else "constant")
    n_frames = 1 + max(0, (x_pad.size - n_fft) // hop)
    need_len = (n_frames - 1) * hop + n_fft
    if x_pad.size < need_len:
        x_pad = np.pad(x_pad, (0, need_len - x_pad.size))
    stride = x_pad.strides[0]
    frames = np.lib.stride_tricks.as_strided(
        x_pad, shape=(n_frames, n_fft), strides=(hop * stride, stride)
    ).copy()
    win = np.hanning(n_fft).astype(np.float32)
    spec = np.fft.rfft(frames * win, n=n_fft, axis=1).astype(np.complex64)
    return spec, orig_len


def _istft(spec: np.ndarray, orig_len: int, n_fft: int = _STFT_NFFT, hop: int = _STFT_HOP) -> np.ndarray:
    """Exact weighted overlap-add ISTFT matching `_stft`."""
    if orig_len <= 0 or spec.shape[0] == 0:
        return np.zeros(max(0, orig_len), dtype=np.float32)
    n_frames = spec.shape[0]
    win = np.hanning(n_fft).astype(np.float32)
    frames = np.fft.irfft(spec, n=n_fft, axis=1).astype(np.float32) * win
    out_len = (n_frames - 1) * hop + n_fft
    out = np.zeros(out_len, dtype=np.float32)
    win_sq = np.zeros(out_len, dtype=np.float32)
    w2 = win * win
    for i in range(n_frames):
        s = i * hop
        out[s : s + n_fft] += frames[i]
        win_sq[s : s + n_fft] += w2
    nonzero = win_sq > 1e-8
    out[nonzero] /= win_sq[nonzero]
    pad = n_fft
    return out[pad : pad + orig_len].astype(np.float32)


def _estimate_frame_f0_hz(
    frames: np.ndarray,
    sr: int = TSE_SAMPLE_RATE,
    f0_min: float = 75.0,
    f0_max: float = 420.0,
) -> tuple[np.ndarray, np.ndarray]:
    """Vectorized FFT autocorrelation F0 and periodicity strength per frame."""
    n_frames, frame_len = frames.shape
    if n_frames == 0:
        return np.zeros(0, dtype=np.float32), np.zeros(0, dtype=np.float32)
    ac_nfft = 1024
    centered = frames - np.mean(frames, axis=1, keepdims=True)
    spec = np.fft.rfft(centered, n=ac_nfft, axis=1)
    ac = np.fft.irfft(spec.real * spec.real + spec.imag * spec.imag, n=ac_nfft, axis=1)
    r0 = ac[:, 0] + 1e-12
    lag_min = max(1, int(sr // f0_max))
    lag_max = min(frame_len - 1, int(sr // f0_min))
    search = ac[:, lag_min : lag_max + 1]
    best_rel = np.argmax(search, axis=1)
    best_lags = best_rel + lag_min
    peaks = search[np.arange(n_frames), best_rel] / r0
    f0_hz = float(sr) / np.maximum(best_lags.astype(np.float32), 1.0)
    return f0_hz.astype(np.float32), np.clip(peaks, 0.0, 1.0).astype(np.float32)


def build_owner_spectral_profile(
    samples_list: Sequence[np.ndarray] | np.ndarray,
    *,
    sample_rate: int = TSE_SAMPLE_RATE,
) -> dict[str, Any]:
    """Build a compact (~1 KB) owner spectral & F0 profile from enrolled live audio.

    Stores ONLY summary acoustic statistics (zero raw audio persisted).
    """
    if isinstance(samples_list, np.ndarray):
        clips = [samples_list] if samples_list.ndim <= 1 else [samples_list[i] for i in range(samples_list.shape[0])]
    else:
        clips = list(samples_list)

    all_log_mags: list[np.ndarray] = []
    all_f0: list[np.ndarray] = []
    freqs = np.fft.rfftfreq(_STFT_NFFT, d=1.0 / float(TSE_SAMPLE_RATE))
    speech_bins = (freqs >= 150.0) & (freqs <= 7500.0)

    for clip in clips:
        x = _sanitize_audio_16k(clip, sample_rate)
        if x.size < _STFT_NFFT:
            continue
        spec, _ = _stft(x)
        mag = np.abs(spec).astype(np.float32) + 1e-7
        frame_e = np.sqrt(np.mean(mag[:, speech_bins] ** 2, axis=1))
        peak_e = float(np.percentile(frame_e, 95)) if frame_e.size else 0.0
        if peak_e < 1e-4:
            continue
        active = frame_e >= max(peak_e * 0.12, 1e-4)
        if not np.any(active):
            continue
        # Normalize each active frame's log-magnitude by its own speech-band mean (level-invariant)
        log_m = np.log(mag[active])
        log_m = log_m - np.mean(log_m[:, speech_bins], axis=1, keepdims=True)
        all_log_mags.append(log_m)

        # Estimate F0 on active voiced frames
        pad_x = np.pad(x, (_STFT_NFFT, _STFT_NFFT), mode="reflect")
        n_frames = spec.shape[0]
        stride = pad_x.strides[0]
        raw_frames = np.lib.stride_tricks.as_strided(
            pad_x, shape=(n_frames, _STFT_NFFT), strides=(_STFT_HOP * stride, stride)
        )[active]
        f0_hz, voicing = _estimate_frame_f0_hz(raw_frames, sr=TSE_SAMPLE_RATE)
        voiced = voicing >= 0.48
        if np.any(voiced):
            all_f0.append(f0_hz[voiced])

    if not all_log_mags:
        return {}

    stacked = np.concatenate(all_log_mags, axis=0)
    mean_log_mag = np.mean(stacked, axis=0).astype(np.float32)
    std_log_mag = np.maximum(np.std(stacked, axis=0), 0.35).astype(np.float32)

    if all_f0:
        f0_cat = np.concatenate(all_f0, axis=0)
        f0_med = float(np.median(f0_cat))
        f0_iqr = float(max(18.0, np.percentile(f0_cat, 75) - np.percentile(f0_cat, 25)))
    else:
        f0_med = 180.0
        f0_iqr = 55.0

    # Voiced spectral centroid from mean magnitude profile
    mean_mag = np.exp(mean_log_mag)
    centroid_hz = float(
        np.sum(freqs[speech_bins] * mean_mag[speech_bins])
        / (np.sum(mean_mag[speech_bins]) + 1e-8)
    )

    return {
        "version": 1,
        "sample_rate": TSE_SAMPLE_RATE,
        "n_fft": _STFT_NFFT,
        "mean_log_mag": mean_log_mag.tolist(),
        "std_log_mag": std_log_mag.tolist(),
        "f0_median_hz": round(f0_med, 2),
        "f0_iqr_hz": round(f0_iqr, 2),
        "spectral_centroid_hz": round(centroid_hz, 2),
        "frames_count": int(stacked.shape[0]),
    }


def _smooth_2d_mask(mask: np.ndarray) -> np.ndarray:
    """Fast 3x3 separable box smoothing on TF mask to suppress musical noise."""
    if mask.shape[0] >= 3:
        m = mask.copy()
        m[1:-1, :] = 0.25 * mask[:-2, :] + 0.50 * mask[1:-1, :] + 0.25 * mask[2:, :]
    else:
        m = mask.copy()
    if m.shape[1] >= 3:
        out = m.copy()
        out[:, 1:-1] = 0.25 * m[:, :-2] + 0.50 * m[:, 1:-1] + 0.25 * m[:, 2:]
        return out
    return m


def _run_spectral_tse(
    mixture_16k: np.ndarray,
    owner_profile: dict[str, Any],
) -> np.ndarray:
    """Zero-dep harmonic/spectral soft Wiener target speaker filter (`spectral_tse_v1`)."""
    spec, orig_len = _stft(mixture_16k)
    if orig_len == 0 or spec.shape[0] == 0:
        return mixture_16k.copy()

    n_frames, n_bins = spec.shape
    freqs = np.fft.rfftfreq(_STFT_NFFT, d=1.0 / float(TSE_SAMPLE_RATE)).astype(np.float32)
    speech_bins = (freqs >= 150.0) & (freqs <= 7500.0)

    mean_lm = np.asarray(owner_profile.get("mean_log_mag", []), dtype=np.float32)
    std_lm = np.asarray(owner_profile.get("std_log_mag", []), dtype=np.float32)
    if mean_lm.size != n_bins or std_lm.size != n_bins:
        return mixture_16k.copy()

    f0_med = float(owner_profile.get("f0_median_hz", 180.0))
    f0_iqr = max(18.0, float(owner_profile.get("f0_iqr_hz", 55.0)))

    mag = np.abs(spec).astype(np.float32) + 1e-7
    log_m = np.log(mag)
    log_m_norm = log_m - np.mean(log_m[:, speech_bins], axis=1, keepdims=True)

    # 1. Per-bin spectral envelope affinity: how consistent each TF bin is with owner timbre
    # Positive deviation where mixture has unexpected energy in bands weak for owner -> attenuate;
    # energy aligned with owner's formant/spectral envelope -> preserve.
    z_bin = (log_m_norm - mean_lm[None, :]) / np.maximum(std_lm[None, :], 0.45)
    # Asymmetric Wiener-like penalty: excess energy outside owner's strong bands is likely interferer
    owner_prominence = 1.0 / (1.0 + np.exp(-0.9 * mean_lm))  # higher in owner's formant regions
    bin_match = np.exp(-0.35 * np.maximum(0.0, z_bin - 0.5) ** 2) * (0.45 + 0.55 * owner_prominence[None, :])

    # 2. Frame-level spectral correlation with owner's long-term vocal-tract envelope
    ref_s = mean_lm[speech_bins]
    ref_s = ref_s - np.mean(ref_s)
    ref_norm = float(np.linalg.norm(ref_s)) + 1e-6
    cur_s = log_m_norm[:, speech_bins]
    cur_s = cur_s - np.mean(cur_s, axis=1, keepdims=True)
    cur_norm = np.linalg.norm(cur_s, axis=1) + 1e-6
    spec_corr = np.sum(cur_s * ref_s[None, :], axis=1) / (cur_norm * ref_norm)
    # Map correlation in [0.15, 0.75] -> frame weight in [0.20, 1.0]
    frame_spec_w = np.clip((spec_corr - 0.10) / 0.65, 0.20, 1.0).astype(np.float32)

    # 3. Pitch / harmonic affinity (helps strongly when owner & interferer have distinct F0!)
    pad_x = np.pad(mixture_16k, (_STFT_NFFT, _STFT_NFFT), mode="reflect" if orig_len > 1 else "constant")
    stride = pad_x.strides[0]
    raw_frames = np.lib.stride_tricks.as_strided(
        pad_x, shape=(n_frames, _STFT_NFFT), strides=(_STFT_HOP * stride, stride)
    )
    f0_hz, voicing = _estimate_frame_f0_hz(raw_frames, sr=TSE_SAMPLE_RATE)
    # Log-frequency pitch distance (semitone-like) against owner's enrolled F0 range
    f0_sigma_oct = max(0.18, (f0_iqr / max(f0_med, 60.0)) * 0.95)
    log_dist = np.abs(np.log2(np.maximum(f0_hz, 50.0) / max(f0_med, 50.0)))
    f0_affinity = np.exp(-0.5 * (log_dist / f0_sigma_oct) ** 2).astype(np.float32)
    # Apply F0 gate strongly ONLY on clearly voiced frames (leave unvoiced fricatives to spectral weight)
    voiced_mix = np.clip((voicing - 0.35) / 0.35, 0.0, 1.0).astype(np.float32)
    frame_pitch_w = (1.0 - voiced_mix) * 0.78 + voiced_mix * (0.18 + 0.82 * f0_affinity)

    # 4. Soft harmonic comb mask in 100-3600 Hz centered on owner's median F0 when voiced & near-owner
    harm_mask = np.ones((n_frames, n_bins), dtype=np.float32)
    low_harm_bins = (freqs >= 100.0) & (freqs <= 3600.0)
    f_lh = freqs[low_harm_bins]
    # For frames where dominant pitch is NOT owner's F0 (interferer voiced!), suppress interferer harmonics
    interferer_voiced = (voiced_mix > 0.45) & (f0_affinity < 0.35)
    if np.any(interferer_voiced):
        idx_int = np.flatnonzero(interferer_voiced)
        f0_int = f0_hz[idx_int][:, None]  # [K, 1]
        # Distance to nearest integer multiple of interferer F0 (in cycles)
        cyc = f_lh[None, :] / np.maximum(f0_int, 60.0)
        dist_int = np.abs(cyc - np.round(cyc))
        # Notch interferer's narrow harmonic peaks while leaving between-harmonic regions intact
        notch = 1.0 - 0.65 * np.exp(-0.5 * (dist_int / 0.14) ** 2)
        harm_mask[idx_int[:, None], np.flatnonzero(low_harm_bins)[None, :]] = notch.astype(np.float32)

    # Combine frame posterior + bin spectral affinity + interferer harmonic notch
    frame_w = np.clip(0.55 * frame_spec_w + 0.45 * frame_pitch_w, 0.15, 1.0)
    raw_mask = frame_w[:, None] * (0.40 + 0.60 * bin_match) * harm_mask
    # Wiener-style soft floor [0.12, 1.0] + 3x3 smoothing to keep ASR intelligibility clean
    mask = np.clip(raw_mask, 0.12, 1.0).astype(np.float32)
    mask = _smooth_2d_mask(mask)

    extracted = _istft(spec * mask, orig_len)
    # Match RMS modestly to avoid dramatic gain drop while preserving SNR improvements
    in_rms = float(np.sqrt(np.mean(mixture_16k * mixture_16k))) + 1e-7
    out_rms = float(np.sqrt(np.mean(extracted * extracted))) + 1e-7
    if out_rms > 1e-6:
        scale = min(2.0, in_rms / out_rms)
        extracted = np.clip(extracted * scale, -0.99, 0.99).astype(np.float32)
    return extracted


class TargetSpeakerExtractor:
    """CPU-only gated Target Speaker Extractor with VoxLock, ONNX, and DSP backends."""

    def __init__(
        self,
        models_dir: Path | str | None = None,
        *,
        num_threads: int = 2,
        sample_rate: int = TSE_SAMPLE_RATE,
        allow_spectral_fallback: bool = True,
    ) -> None:
        self.models_dir = Path(models_dir) if models_dir is not None else None
        self.num_threads = max(1, min(4, int(num_threads)))
        self.sample_rate = int(sample_rate)
        self.allow_spectral_fallback = bool(allow_spectral_fallback)

        self._onnx_lock = threading.Lock()
        self._onnx_session: Any = None
        self._onnx_failed: bool = False

        self._voxlock_lock = threading.Lock()
        self._voxlock_cache: tuple[str, int, Any] | None = None  # (voice_sample_path, mtime_ns, denoiser)

    def is_loaded(self) -> bool:
        """Return True when any CPU neural TSE session is currently loaded in memory."""
        return (self._voxlock_cache is not None) or (self._onnx_session is not None)

    def unload(self) -> None:
        """Unload cached CPU neural TSE sessions (e.g., on idle timeout to reclaim ~300 MB RSS)."""
        with self._voxlock_lock:
            self._voxlock_cache = None
        with self._onnx_lock:
            self._onnx_session = None

    def _resolve_voxlock_dir(self) -> Path | None:
        env_dir = os.environ.get("AGY_PET_VOXLOCK_DIR", "").strip()
        if env_dir.lower() in ("none", "off", "0", "false"):
            return None
        candidates: list[Path] = []
        if env_dir:
            candidates.append(Path(env_dir).expanduser())
        if self.models_dir is not None:
            candidates.append(self.models_dir / VOXLOCK_DIRNAME)
            candidates.append(self.models_dir / "voxlock")
        candidates.append(
            Path.home() / "Library/Application Support/AgyPet/models" / VOXLOCK_DIRNAME
        )
        for cand in candidates:
            if not cand.is_dir():
                continue
            enroll = cand / "enroll.onnx"
            chunk = cand / "chunk_int8.onnx"
            if not chunk.is_file():
                chunk = cand / "chunk.onnx"
            if enroll.is_file() and chunk.is_file():
                return cand
        return None

    def voxlock_available(self) -> bool:
        """Return True when VoxLock ONNX weights (`enroll.onnx` + `chunk_int8.onnx`/`chunk.onnx`) are present."""
        return self._resolve_voxlock_dir() is not None

    def _resolve_onnx_model(self) -> Path | None:
        env_path = os.environ.get("AGY_PET_TSE_MODEL", "").strip()
        if env_path:
            p = Path(env_path).expanduser()
            if p.is_file():
                return p
        if self.models_dir is not None:
            cand = self.models_dir / ONNX_TSE_FILENAME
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
                self._onnx_session = ort.InferenceSession(
                    str(model_path),
                    sess_options=opts,
                    providers=["CPUExecutionProvider"],
                )
                logger.info("Loaded optional CPU ONNX TSE model from %s", model_path)
                return True
            except Exception as exc:
                logger.info("Optional ONNX TSE model %s unavailable (%s); falling back", model_path, exc)
                self._onnx_failed = True
                return False

    def backend_name(self, *, has_owner_wav: bool = False) -> str:
        if has_owner_wav and self._resolve_voxlock_dir() is not None:
            return "sherpa_voxlock"
        if self._ensure_onnx_loaded():
            return "onnx_tse"
        return "spectral_tse_v1" if self.allow_spectral_fallback else "none"

    def _run_sherpa_voxlock(self, x_16k: np.ndarray, owner_wav_path: Path | str) -> np.ndarray | None:
        vox_dir = self._resolve_voxlock_dir()
        wav_p = Path(owner_wav_path).expanduser()
        if vox_dir is None or not wav_p.is_file():
            return None
        enroll = vox_dir / "enroll.onnx"
        chunk = vox_dir / "chunk_int8.onnx"
        if not chunk.is_file():
            chunk = vox_dir / "chunk.onnx"
        try:
            import sherpa_onnx

            key = str(wav_p.resolve())
            mtime_ns = wav_p.stat().st_mtime_ns
            with self._voxlock_lock:
                if (
                    self._voxlock_cache is not None
                    and self._voxlock_cache[0] == key
                    and self._voxlock_cache[1] == mtime_ns
                ):
                    denoiser = self._voxlock_cache[2]
                else:
                    vox_cfg = sherpa_onnx.OfflineSpeechDenoiserVoxLockModelConfig(
                        enroll_model=str(enroll),
                        chunk_model=str(chunk),
                        voice_sample=key,
                    )
                    m_cfg = sherpa_onnx.OfflineSpeechDenoiserModelConfig(
                        voxlock=vox_cfg,
                        num_threads=self.num_threads,
                        provider="cpu",
                        debug=False,
                    )
                    denoiser = sherpa_onnx.OfflineSpeechDenoiser(
                        sherpa_onnx.OfflineSpeechDenoiserConfig(model=m_cfg)
                    )
                    self._voxlock_cache = (key, mtime_ns, denoiser)
                out = denoiser.run(x_16k, TSE_SAMPLE_RATE)
            return np.asarray(out.samples, dtype=np.float32)
        except Exception as exc:
            logger.warning("sherpa_voxlock inference failed (%s); falling back", exc)
            return None

    def _run_onnx_tse(
        self,
        x_16k: np.ndarray,
        speaker_emb: np.ndarray | None,
    ) -> np.ndarray | None:
        """Run generic CPU ONNX TSE model accepting `(mix_wav_or_stft, speaker_emb) -> target_wav`."""
        if speaker_emb is None or not self._ensure_onnx_loaded():
            return None
        with self._onnx_lock:
            session = self._onnx_session
        if session is None:
            return None
        try:
            inputs = session.get_inputs()
            if len(inputs) < 2:
                return None
            emb = np.asarray(speaker_emb, dtype=np.float32).reshape(1, -1)
            mix_in = inputs[0]
            emb_in = inputs[1]
            mix_rank = len(mix_in.shape) if getattr(mix_in, "shape", None) is not None else 2
            if mix_rank >= 3:
                # STFT [1, 2, F, T] real/imag contract
                spec, orig_len = _stft(x_16k)
                ri = np.stack([spec.real.T, spec.imag.T], axis=0)[None, ...].astype(np.float32)
                feed = {mix_in.name: ri, emb_in.name: emb}
                out = np.asarray(session.run(None, feed)[0], dtype=np.float32)
                if out.ndim == 4 and out.shape[1] == 2:
                    c_spec = (out[0, 0].T + 1j * out[0, 1].T).astype(np.complex64)
                    return _istft(c_spec, orig_len)
                return out.reshape(-1)[:orig_len].astype(np.float32)
            # Raw waveform [1, T] contract
            feed = {mix_in.name: x_16k.reshape(1, -1).astype(np.float32), emb_in.name: emb}
            out = np.asarray(session.run(None, feed)[0], dtype=np.float32).reshape(-1)
            return out[: x_16k.size].astype(np.float32)
        except Exception as exc:
            logger.warning("ONNX TSE inference failed (%s); falling back", exc)
            return None

    def extract(
        self,
        mixture_f32: np.ndarray,
        *,
        sample_rate: int | None = None,
        owner_emb: np.ndarray | None = None,
        owner_embedding: np.ndarray | None = None,
        owner_profile: dict[str, Any] | None = None,
        owner_wav_path: Path | str | None = None,
        owner_score: float | None = None,
        threshold: float = 0.45,
        window_scores: Sequence[float] | None = None,
        force: bool = False,
        speaker_scorer: Callable[[np.ndarray], float | None] | None = None,
        score_fn: Callable[[np.ndarray], float | None] | None = None,
        require_score_gain: bool = False,
        min_owner_floor: float = TSE_MIN_OWNER_FLOOR,
    ) -> TSEResult:
        """Run gated Target Speaker Extraction on a 16 kHz mixture."""
        t0 = time.perf_counter()
        eff_emb = owner_emb if owner_emb is not None else owner_embedding
        eff_scorer = speaker_scorer if speaker_scorer is not None else score_fn
        sr = self.sample_rate if sample_rate is None else int(sample_rate)
        x = _sanitize_audio_16k(mixture_f32, sr)
        speech_sec = float(x.size) / float(TSE_SAMPLE_RATE)

        if x.size == 0 or float(np.sqrt(np.mean(x * x))) < 1e-5:
            return TSEResult(
                applied=False,
                backend="none",
                audio=x,
                input_score=owner_score,
                output_score=owner_score,
                score_gain=0.0,
                latency_ms=int(round((time.perf_counter() - t0) * 1000.0)),
                reason="silence_or_empty",
            )

        in_score = owner_score
        if in_score is None and eff_scorer is not None:
            in_score = eff_scorer(x)

        if not force:
            if not should_trigger_tse(
                in_score, threshold, window_scores, speech_sec, min_owner_floor=min_owner_floor
            ):
                reason = (
                    "clean_single_speaker_bypass"
                    if (in_score is not None and in_score >= threshold + TSE_CLEAN_MARGIN)
                    else ("short_utterance_bypass" if speech_sec < TSE_MIN_SPEECH_SEC else "outside_overlap_gray_zone")
                )
                return TSEResult(
                    applied=False,
                    backend="none",
                    audio=x,
                    input_score=in_score,
                    output_score=in_score,
                    score_gain=0.0,
                    latency_ms=int(round((time.perf_counter() - t0) * 1000.0)),
                    reason=reason,
                )

        # Tier 1: Optional native sherpa_onnx VoxLock (zero new Python deps)
        extracted: np.ndarray | None = None
        backend = "none"
        if owner_wav_path is not None and self._resolve_voxlock_dir() is not None:
            extracted = self._run_sherpa_voxlock(x, owner_wav_path)
            if extracted is not None:
                backend = "sherpa_voxlock"

        # Tier 2: Optional generic CPU ONNX TSE model
        if extracted is None and eff_emb is not None and self._ensure_onnx_loaded():
            extracted = self._run_onnx_tse(x, eff_emb)
            if extracted is not None:
                backend = "onnx_tse"

        # Tier 3: Zero-dep harmonic/spectral DSP baseline (`spectral_tse_v1`, disabled in live ASR)
        if extracted is None and self.allow_spectral_fallback and owner_profile:
            extracted = _run_spectral_tse(x, owner_profile)
            backend = "spectral_tse_v1"

        if extracted is None:
            return TSEResult(
                applied=False,
                backend="none",
                audio=x,
                input_score=in_score,
                output_score=in_score,
                score_gain=0.0,
                latency_ms=int(round((time.perf_counter() - t0) * 1000.0)),
                reason="no_owner_profile_or_model",
            )

        out_score = eff_scorer(extracted) if eff_scorer is not None else None
        gain = (
            float(out_score - in_score)
            if (out_score is not None and in_score is not None)
            else 0.0
        )

        # Optional post-TSE safety guard: revert if extraction did not improve owner match
        if require_score_gain and out_score is not None and in_score is not None and gain <= 0.0:
            return TSEResult(
                applied=False,
                backend=backend,
                audio=x,
                input_score=in_score,
                output_score=out_score,
                score_gain=gain,
                latency_ms=int(round((time.perf_counter() - t0) * 1000.0)),
                reason=f"{backend}_reverted_no_score_gain",
            )

        latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
        return TSEResult(
            applied=True,
            backend=backend,
            audio=extracted,
            input_score=in_score,
            output_score=out_score,
            score_gain=gain,
            latency_ms=latency_ms,
            reason=f"{backend}_extracted",
        )
