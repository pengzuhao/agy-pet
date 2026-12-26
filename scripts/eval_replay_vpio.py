#!/usr/bin/env python3
"""Empirical benchmark & macOS recording CLI for VPIO PA replay detection.

Subcommands:
  simulate  Build a reproducible VPIO-emulated live vs. external-loudspeaker
            benchmark from public voice references in `voice-engine/voices.json`
            and report ROC-AUC, EER, FRR@FAR=5%, latency p50/p95, and Cohen's d.
  eval      Run the exact same metrics on real WAV recordings collected in
            `--live-dir` and `--replay-dir` on the user's MacBook.
  record    Record real 16 kHz mono WAV clips (`--label live|replay`) from the
            MacBook microphone so the user can collect a real-room calibration set.

Examples:
  python scripts/eval_replay_vpio.py simulate
  python scripts/eval_replay_vpio.py record --label live --out-dir /tmp/vpio_eval/live --duration 6 --count 5
  python scripts/eval_replay_vpio.py record --label replay --out-dir /tmp/vpio_eval/replay --duration 6 --count 5
  python scripts/eval_replay_vpio.py eval --live-dir /tmp/vpio_eval/live --replay-dir /tmp/vpio_eval/replay
"""

from __future__ import annotations

import argparse
import json
import math
import shutil
import subprocess
import sys
import time
import wave
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from typing import Any

import numpy as np

REPO_ROOT = Path(__file__).resolve().parent.parent
VOICE_ENGINE_DIR = REPO_ROOT / "voice-engine"
if str(VOICE_ENGINE_DIR) not in sys.path:
    sys.path.insert(0, str(VOICE_ENGINE_DIR))

from replay_detector import (  # noqa: E402
    DEFAULT_SAMPLE_RATE,
    ReplayDetector,
    ReplayResult,
    soft_threshold_boost,
)

try:
    from scipy import signal as sp_signal

    HAS_SCIPY = True
except Exception:
    sp_signal = None
    HAS_SCIPY = False


# ---------------------------------------------------------------------------
# Audio I/O helpers
# ---------------------------------------------------------------------------


def load_wav_16k(path: Path) -> np.ndarray:
    """Load WAV file as 16 kHz mono float32 in [-1, 1]."""
    try:
        import soundfile as sf

        data, sr = sf.read(str(path), dtype="float32", always_2d=False)
    except Exception:
        with wave.open(str(path), "rb") as wf:
            sr = wf.getframerate()
            ch = wf.getnchannels()
            sw = wf.getsampwidth()
            raw = wf.readframes(wf.getnframes())
        if sw == 2:
            data = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
        elif sw == 4:
            data = np.frombuffer(raw, dtype="<i4").astype(np.float32) / 2147483648.0
        else:
            raise ValueError(f"Unsupported WAV sample width {sw} in {path}")
        if ch > 1:
            data = data.reshape(-1, ch).mean(axis=1)

    x = np.asarray(data, dtype=np.float32)
    if x.ndim > 1:
        x = x.mean(axis=-1).astype(np.float32)
    if int(sr) != DEFAULT_SAMPLE_RATE and x.size > 0:
        if HAS_SCIPY and sp_signal is not None:
            g = math.gcd(int(sr), DEFAULT_SAMPLE_RATE)
            x = sp_signal.resample_poly(x, DEFAULT_SAMPLE_RATE // g, int(sr) // g).astype(
                np.float32
            )
        else:
            out_len = max(1, int(round(x.size * float(DEFAULT_SAMPLE_RATE) / float(sr))))
            idx = np.linspace(0.0, x.size - 1.0, num=out_len, dtype=np.float64)
            x = np.interp(idx, np.arange(x.size, dtype=np.float64), x).astype(np.float32)
    return np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0).astype(np.float32)


def save_wav_16k(path: Path, samples: np.ndarray, sr: int = DEFAULT_SAMPLE_RATE) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    pcm = (np.clip(samples, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(int(sr))
        wf.writeframes(pcm)


def load_public_voice_refs() -> list[tuple[str, Path]]:
    """Load ONLY public speech refs declared in `voice-engine/voices.json`.

    Never reads `voices.local.json` and never globs `refs/` blindly.
    """
    voices_json = VOICE_ENGINE_DIR / "voices.json"
    cfg = json.loads(voices_json.read_text(encoding="utf-8"))
    refs: list[tuple[str, Path]] = []
    for entry in cfg.get("voices", []):
        vid = str(entry.get("id", "")).strip()
        rel = str(entry.get("refAudio", "")).strip()
        if not vid or not rel:
            continue
        p = (VOICE_ENGINE_DIR / rel).resolve()
        if p.is_file():
            refs.append((vid, p))
    return refs


# ---------------------------------------------------------------------------
# Acoustic channel & macOS VPIO emulation
# ---------------------------------------------------------------------------


def _biquad_peaking(fc: float, gain_db: float, q: float, sr: int) -> tuple[np.ndarray, np.ndarray]:
    a_amp = 10.0 ** (gain_db / 40.0)
    w0 = 2.0 * math.pi * fc / float(sr)
    alpha = math.sin(w0) / (2.0 * max(q, 0.2))
    cos_w0 = math.cos(w0)
    b0 = 1.0 + alpha * a_amp
    b1 = -2.0 * cos_w0
    b2 = 1.0 - alpha * a_amp
    a0 = 1.0 + alpha / a_amp
    a1 = -2.0 * cos_w0
    a2 = 1.0 - alpha / a_amp
    return (
        np.array([b0 / a0, b1 / a0, b2 / a0], dtype=np.float64),
        np.array([1.0, a1 / a0, a2 / a0], dtype=np.float64),
    )


def _apply_sos_or_fft_band(
    x: np.ndarray,
    *,
    hp_hz: float | None = None,
    lp_hz: float | None = None,
    order: int = 4,
    sr: int = DEFAULT_SAMPLE_RATE,
) -> np.ndarray:
    if x.size == 0:
        return x
    y = x.astype(np.float64, copy=True)
    nyq = 0.5 * float(sr)
    if HAS_SCIPY and sp_signal is not None:
        if hp_hz is not None and 10.0 < hp_hz < nyq * 0.95:
            sos = sp_signal.butter(order, hp_hz / nyq, btype="highpass", output="sos")
            y = sp_signal.sosfilt(sos, y)
        if lp_hz is not None and 100.0 < lp_hz < nyq * 0.98:
            sos = sp_signal.butter(order, lp_hz / nyq, btype="lowpass", output="sos")
            y = sp_signal.sosfilt(sos, y)
        return y.astype(np.float32)

    # Pure-numpy FFT filter fallback
    spec = np.fft.rfft(y)
    freqs = np.fft.rfftfreq(y.size, d=1.0 / float(sr))
    gain = np.ones_like(freqs)
    if hp_hz is not None:
        gain /= np.sqrt(1.0 + (hp_hz / np.maximum(freqs, 1.0)) ** (2 * order))
    if lp_hz is not None:
        gain /= np.sqrt(1.0 + (freqs / max(lp_hz, 1.0)) ** (2 * order))
    return np.fft.irfft(spec * gain, n=y.size).astype(np.float32)


def _synth_room_rir(
    rng: np.random.Generator,
    *,
    t60_sec: float,
    drr_db: float,
    sr: int = DEFAULT_SAMPLE_RATE,
    hf_damp: float = 0.45,
) -> np.ndarray:
    """Synthesize a physically plausible room impulse response (direct + early + late)."""
    length = max(int(sr * min(1.0, t60_sec * 1.15)), 512)
    rir = np.zeros(length, dtype=np.float64)
    rir[0] = 1.0

    # Early reflections (5-45 ms)
    n_early = int(rng.integers(5, 11))
    early_delays = rng.integers(int(0.004 * sr), min(length - 1, int(0.048 * sr)), size=n_early)
    for d in early_delays:
        decay = math.exp(-6.9078 * (float(d) / float(sr)) / max(t60_sec, 0.05))
        rir[d] += float(rng.choice([-1.0, 1.0])) * float(rng.uniform(0.12, 0.35)) * decay

    # Late diffuse reverberant tail (exponentially decaying filtered noise)
    tail_start = min(length - 1, int(0.015 * sr))
    t = np.arange(length - tail_start, dtype=np.float64) / float(sr)
    env = np.exp(-6.9078 * t / max(t60_sec, 0.05))
    noise = rng.standard_normal(length - tail_start)
    # Air/wall absorption damps high frequencies in the late tail
    if hf_damp > 0.0 and HAS_SCIPY and sp_signal is not None:
        cutoff = max(1800.0, 6200.0 * (1.0 - 0.55 * hf_damp))
        sos = sp_signal.butter(2, cutoff / (0.5 * sr), btype="lowpass", output="sos")
        noise = sp_signal.sosfilt(sos, noise)
    tail = noise * env
    tail_e = float(np.sum(tail * tail)) + 1e-12
    rir[tail_start:] += tail / math.sqrt(tail_e)

    # Scale non-direct energy to achieve target Direct-to-Reverberant Ratio (DRR)
    reverb_part = rir[1:].copy()
    rev_e = float(np.sum(reverb_part * reverb_part)) + 1e-12
    target_rev_e = 10.0 ** (-drr_db / 10.0)
    rir[1:] = reverb_part * math.sqrt(target_rev_e / rev_e)
    rir /= math.sqrt(float(np.sum(rir * rir)) + 1e-12)
    return rir.astype(np.float32)


def _convolve_same_len(x: np.ndarray, h: np.ndarray) -> np.ndarray:
    if HAS_SCIPY and sp_signal is not None:
        y = sp_signal.fftconvolve(x, h, mode="full")[: x.size]
    else:
        n_fft = 1 << int(math.ceil(math.log2(x.size + h.size)))
        y = np.fft.irfft(np.fft.rfft(x, n=n_fft) * np.fft.rfft(h, n=n_fft), n=n_fft)[: x.size]
    return y.astype(np.float32)


def _add_room_noise(
    x: np.ndarray,
    rng: np.random.Generator,
    snr_db: float,
    sr: int = DEFAULT_SAMPLE_RATE,
) -> np.ndarray:
    rms_sig = float(np.sqrt(np.mean(x * x))) + 1e-8
    # Pinkish office/room noise (more energy in low-mid than flat white noise)
    white = rng.standard_normal(x.size).astype(np.float64)
    spec = np.fft.rfft(white)
    freqs = np.fft.rfftfreq(x.size, d=1.0 / float(sr))
    pink = np.fft.irfft(spec / np.maximum(freqs, 60.0) ** 0.35, n=x.size)
    rms_n = float(np.sqrt(np.mean(pink * pink))) + 1e-8
    target_n = rms_sig * (10.0 ** (-snr_db / 20.0))
    return (x + (pink / rms_n) * target_n).astype(np.float32)


def emulate_macos_vpio(
    x: np.ndarray,
    *,
    sr: int = DEFAULT_SAMPLE_RATE,
    hpf_hz: float = 105.0,
    target_rms_db: float = -18.0,
) -> np.ndarray:
    """Emulate key macOS VoiceProcessingIO (VPIO) front-end effects.

    Applies:
      1. ~105 Hz 4th-order high-pass filter (wipes out sub-bass speaker roll-off cues)
      2. Frame-based AGC with fast attack / medium release targeting ~-18 dBFS
      3. Gentle stationary-floor suppression during pauses (neural denoise proxy)
    """
    if x.size == 0:
        return x
    y = _apply_sos_or_fft_band(x, hp_hz=hpf_hz, lp_hz=None, order=4, sr=sr).astype(np.float64)

    # Frame-based AGC (20 ms blocks)
    block = int(0.020 * sr)  # 320 samples
    target_rms = 10.0 ** (target_rms_db / 20.0)
    gain = 1.0
    out = np.empty_like(y)
    max_gain = 10.0 ** (18.0 / 20.0)  # +18 dB max AGC boost
    min_gain = 10.0 ** (-12.0 / 20.0)

    # Estimate noise floor from lower 15th percentile block RMS
    n_blocks = max(1, (y.size + block - 1) // block)
    block_rms = np.zeros(n_blocks, dtype=np.float64)
    for i in range(n_blocks):
        seg = y[i * block : (i + 1) * block]
        block_rms[i] = math.sqrt(float(np.mean(seg * seg)) + 1e-12)
    floor_rms = float(np.percentile(block_rms, 15))
    speech_gate = max(floor_rms * 2.2, 1e-4)

    for i in range(n_blocks):
        s = i * block
        e = min(y.size, s + block)
        seg = y[s:e]
        r = block_rms[i]
        if r >= speech_gate:
            desired = max(min_gain, min(max_gain, target_rms / max(r, 1e-5)))
            alpha = 0.25 if desired < gain else 0.08
            gain = (1.0 - alpha) * gain + alpha * desired
            atten = 1.0
        else:
            # Mild VPIO noise-suppression gate during silent gaps
            atten = 0.35 + 0.65 * min(1.0, r / max(speech_gate, 1e-6))
        out[s:e] = np.tanh(seg * gain * atten * 0.95) / 0.95

    return np.clip(out, -0.99, 0.99).astype(np.float32)


def simulate_live_vpio(
    clean_16k: np.ndarray,
    rng: np.random.Generator,
    *,
    sr: int = DEFAULT_SAMPLE_RATE,
) -> np.ndarray:
    """Simulate near-field live human speech (30-75 cm in an untreated office) through VPIO."""
    # Realistic home/office room reflection (not anechoic: DRR 7-16 dB, T60 0.18-0.38 s)
    rir = _synth_room_rir(
        rng,
        t60_sec=float(rng.uniform(0.18, 0.38)),
        drr_db=float(rng.uniform(7.0, 16.0)),
        sr=sr,
        hf_damp=0.28,
    )
    y = _convolve_same_len(clean_16k, rir)

    # Natural vocal angle / head-turn spectral variation (±2.0 dB broad tilt)
    if HAS_SCIPY and sp_signal is not None:
        b, a = _biquad_peaking(
            fc=float(rng.uniform(1800.0, 4500.0)),
            gain_db=float(rng.uniform(-2.0, 2.0)),
            q=0.8,
            sr=sr,
        )
        y = sp_signal.lfilter(b, a, y).astype(np.float32)

    # Natural near-field level variation before VPIO AGC
    y = y * float(rng.uniform(0.35, 1.05))
    y = _add_room_noise(y, rng, snr_db=float(rng.uniform(20.0, 35.0)), sr=sr)
    return emulate_macos_vpio(y, sr=sr, hpf_hz=float(rng.uniform(95.0, 120.0)))


def simulate_replay_vpio(
    clean_16k: np.ndarray,
    rng: np.random.Generator,
    *,
    profile: str,
    sr: int = DEFAULT_SAMPLE_RATE,
) -> np.ndarray:
    """Simulate external device loudspeaker playback across a room captured through VPIO."""
    y = clean_16k.astype(np.float32, copy=True)

    if profile == "phone_speaker":
        hp_hz = float(rng.uniform(420.0, 620.0))
        lp_hz = float(rng.uniform(4200.0, 5800.0))
        res_fc = float(rng.uniform(1100.0, 2100.0))
        res_db = float(rng.uniform(3.5, 6.5))
        res_q = float(rng.uniform(2.2, 4.0))
        drive = float(rng.uniform(1.35, 2.2))
        t60 = float(rng.uniform(0.35, 0.60))
        drr = float(rng.uniform(-1.0, 5.0))
        snr = float(rng.uniform(16.0, 28.0))
        hf_damp = 0.60
    elif profile == "laptop_speaker":
        hp_hz = float(rng.uniform(260.0, 420.0))
        lp_hz = float(rng.uniform(5000.0, 6600.0))
        res_fc = float(rng.uniform(900.0, 1800.0))
        res_db = float(rng.uniform(2.5, 5.0))
        res_q = float(rng.uniform(1.8, 3.2))
        drive = float(rng.uniform(1.15, 1.7))
        t60 = float(rng.uniform(0.40, 0.70))
        drr = float(rng.uniform(-2.0, 4.0))
        snr = float(rng.uniform(16.0, 28.0))
        hf_damp = 0.55
    elif profile == "tv_fullrange":
        hp_hz = float(rng.uniform(140.0, 220.0))
        lp_hz = float(rng.uniform(5800.0, 7200.0))
        res_fc = float(rng.uniform(750.0, 1500.0))
        res_db = float(rng.uniform(1.2, 2.8))
        res_q = float(rng.uniform(1.2, 2.2))
        drive = float(rng.uniform(1.02, 1.25))
        t60 = float(rng.uniform(0.45, 0.80))
        drr = float(rng.uniform(-4.0, 2.0))
        snr = float(rng.uniform(15.0, 26.0))
        hf_damp = 0.55
    elif profile == "near_desk_spk":
        # Hard stress test: decent desk speaker / phone placed CLOSE (0.5-0.8 m, high DRR)
        hp_hz = float(rng.uniform(220.0, 380.0))
        lp_hz = float(rng.uniform(5500.0, 7200.0))
        res_fc = float(rng.uniform(900.0, 1900.0))
        res_db = float(rng.uniform(1.5, 3.5))
        res_q = float(rng.uniform(1.5, 2.5))
        drive = float(rng.uniform(1.05, 1.35))
        t60 = float(rng.uniform(0.22, 0.42))
        drr = float(rng.uniform(4.0, 9.0))
        snr = float(rng.uniform(20.0, 32.0))
        hf_damp = 0.40
    else:
        raise ValueError(f"Unknown replay profile: {profile}")

    # 1. Loudspeaker transducer bandwidth & enclosure resonance
    y = _apply_sos_or_fft_band(y, hp_hz=hp_hz, lp_hz=lp_hz, order=3, sr=sr)
    if HAS_SCIPY and sp_signal is not None:
        b, a = _biquad_peaking(fc=res_fc, gain_db=res_db, q=res_q, sr=sr)
        y = sp_signal.lfilter(b, a, y).astype(np.float32)

    # 2. Mild speaker nonlinear harmonic/intermodulation distortion
    peak = float(np.max(np.abs(y))) + 1e-6
    y_norm = y / peak
    y = (np.tanh(drive * y_norm) / math.tanh(drive)) * peak

    # 3. Room propagation RIR (lower DRR, stronger late tail & air absorption)
    rir = _synth_room_rir(rng, t60_sec=t60, drr_db=drr, sr=sr, hf_damp=hf_damp)
    y = _convolve_same_len(y, rir)

    # 4. External device distance attenuation + room ambient noise -> VPIO AGC/HPF
    y = y * float(rng.uniform(0.18, 0.55))
    y = _add_room_noise(y, rng, snr_db=snr, sr=sr)
    return emulate_macos_vpio(y, sr=sr, hpf_hz=float(rng.uniform(95.0, 120.0)))


# ---------------------------------------------------------------------------
# Metrics (pure numpy, zero sklearn dependency)
# ---------------------------------------------------------------------------


def compute_roc_metrics(live_scores: list[float], replay_scores: list[float]) -> dict[str, float]:
    """Compute ROC-AUC, EER, FRR@FAR=5% (replay miss @ 5% live false-reject), etc.

    Convention:
      - Positive class (1) = Replay (external loudspeaker playback)
      - Negative class (0) = Live human speech
      - FAR (False Alarm / Live False-Reject Rate) = P(score >= thr | live)
      - FRR (False Rejection of Replay / Miss Rate) = P(score < thr | replay)
      - TPR (Replay Detection Rate) = 1 - FRR
    """
    neg = np.asarray(live_scores, dtype=np.float64)
    pos = np.asarray(replay_scores, dtype=np.float64)
    if neg.size == 0 or pos.size == 0:
        return {
            "roc_auc": float("nan"),
            "eer": float("nan"),
            "eer_threshold": float("nan"),
            "frr_at_far5": float("nan"),
            "tpr_at_far5": float("nan"),
            "far_at_frr5": float("nan"),
        }

    thresholds = np.unique(np.concatenate([neg, pos, np.array([-0.01, 1.01])]))
    # Sort descending so FPR/TPR go monotonically from (0,0) to (1,1)
    thresholds = thresholds[::-1]
    fpr = np.array([float(np.mean(neg >= t)) for t in thresholds], dtype=np.float64)
    tpr = np.array([float(np.mean(pos >= t)) for t in thresholds], dtype=np.float64)
    fnr = 1.0 - tpr  # FRR on replay class

    # Exact trapezoidal ROC-AUC
    auc = float(np.trapezoid(tpr, fpr))

    # EER: point where fpr == fnr (linear interpolation)
    diff = fpr - fnr
    idx = int(np.argmin(np.abs(diff)))
    eer = float(0.5 * (fpr[idx] + fnr[idx]))
    eer_thr = float(thresholds[idx])
    for i in range(len(diff) - 1):
        if (diff[i] <= 0 <= diff[i + 1]) or (diff[i] >= 0 >= diff[i + 1]):
            d0, d1 = diff[i], diff[i + 1]
            if abs(d1 - d0) > 1e-12:
                alpha = -d0 / (d1 - d0)
                eer = float(fpr[i] + alpha * (fpr[i + 1] - fpr[i]))
                eer_thr = float(thresholds[i] + alpha * (thresholds[i + 1] - thresholds[i]))
            break

    # FRR @ FAR <= 5% (highest TPR / lowest FRR with live false-alarm rate <= 0.05)
    valid_far5 = np.flatnonzero(fpr <= 0.05)
    if valid_far5.size > 0:
        best_i = int(valid_far5[-1])
        frr_at_far5 = float(fnr[best_i])
        tpr_at_far5 = float(tpr[best_i])
    else:
        frr_at_far5 = 1.0
        tpr_at_far5 = 0.0

    # FAR @ FRR <= 5%
    valid_frr5 = np.flatnonzero(fnr <= 0.05)
    far_at_frr5 = float(fpr[int(valid_frr5[0])]) if valid_frr5.size > 0 else 1.0

    return {
        "roc_auc": auc,
        "eer": eer,
        "eer_threshold": eer_thr,
        "frr_at_far5": frr_at_far5,
        "tpr_at_far5": tpr_at_far5,
        "far_at_frr5": far_at_frr5,
    }


def compute_cohens_d(
    live_feats: list[dict[str, float]],
    replay_feats: list[dict[str, float]],
) -> dict[str, dict[str, float]]:
    """Compute Cohen's d = (mean_replay - mean_live) / pooled_std per feature."""
    keys = sorted(
        {
            k
            for row in (live_feats + replay_feats)
            for k in row.keys()
            if not k.startswith("active_speech")
        }
    )
    out: dict[str, dict[str, float]] = {}
    for k in keys:
        lv = np.array([r[k] for r in live_feats if k in r and math.isfinite(r[k])], dtype=np.float64)
        rv = np.array([r[k] for r in replay_feats if k in r and math.isfinite(r[k])], dtype=np.float64)
        if lv.size < 2 or rv.size < 2:
            continue
        m_l, m_r = float(np.mean(lv)), float(np.mean(rv))
        v_l, v_r = float(np.var(lv, ddof=1)), float(np.var(rv, ddof=1))
        pooled = math.sqrt(max(((lv.size - 1) * v_l + (rv.size - 1) * v_r) / max(1, lv.size + rv.size - 2), 1e-12))
        d = (m_r - m_l) / pooled
        out[k] = {
            "cohens_d": d,
            "abs_d": abs(d),
            "live_mean": m_l,
            "live_std": math.sqrt(max(v_l, 0.0)),
            "replay_mean": m_r,
            "replay_std": math.sqrt(max(v_r, 0.0)),
        }
    return out


@dataclass
class SampleEval:
    label: str  # "live" or "replay"
    profile: str
    voice_id: str
    result: ReplayResult
    elapsed_ms: float
    boost: float


def _summarize_samples(samples: list[SampleEval]) -> dict[str, Any]:
    live = [s for s in samples if s.label == "live"]
    replay = [s for s in samples if s.label == "replay"]
    latencies = [s.elapsed_ms for s in samples]

    overall = compute_roc_metrics(
        [s.result.replay_score for s in live],
        [s.result.replay_score for s in replay],
    )
    profiles = sorted({s.profile for s in replay})
    by_profile: dict[str, Any] = {}
    for prof in profiles:
        prof_rep = [s for s in replay if s.profile == prof]
        m = compute_roc_metrics(
            [s.result.replay_score for s in live],
            [s.result.replay_score for s in prof_rep],
        )
        m["count"] = len(prof_rep)
        m["mean_score"] = float(np.mean([s.result.replay_score for s in prof_rep]))
        m["soft_boost_rate"] = float(np.mean([s.boost > 0.0 for s in prof_rep]))
        m["mean_boost"] = float(np.mean([s.boost for s in prof_rep]))
        by_profile[prof] = m

    feature_sep = compute_cohens_d(
        [s.result.features for s in live],
        [s.result.features for s in replay],
    )

    return {
        "counts": {"live": len(live), "replay": len(replay)},
        "overall": overall,
        "live_mean_score": float(np.mean([s.result.replay_score for s in live])) if live else 0.0,
        "replay_mean_score": float(np.mean([s.result.replay_score for s in replay])) if replay else 0.0,
        "live_soft_boost_rate": float(np.mean([s.boost > 0.0 for s in live])) if live else 0.0,
        "replay_soft_boost_rate": float(np.mean([s.boost > 0.0 for s in replay])) if replay else 0.0,
        "live_mean_boost": float(np.mean([s.boost for s in live])) if live else 0.0,
        "replay_mean_boost": float(np.mean([s.boost for s in replay])) if replay else 0.0,
        "by_profile": by_profile,
        "latency_ms": {
            "p50": float(np.percentile(latencies, 50)) if latencies else 0.0,
            "p95": float(np.percentile(latencies, 95)) if latencies else 0.0,
            "max": float(np.max(latencies)) if latencies else 0.0,
        },
        "feature_separation": feature_sep,
    }


def _print_report(title: str, summary: dict[str, Any]) -> None:
    ov = summary["overall"]
    lat = summary["latency_ms"]
    cnt = summary["counts"]
    print(f"\n=== {title} ===")
    print(
        f"Samples: live={cnt['live']}, replay={cnt['replay']} | "
        f"Latency p50={lat['p50']:.2f}ms, p95={lat['p95']:.2f}ms, max={lat['max']:.2f}ms"
    )
    print(
        f"ROC-AUC: {ov['roc_auc']:.4f} | EER: {ov['eer'] * 100:.2f}% (thr={ov['eer_threshold']:.3f}) | "
        f"FRR@FAR=5%: {ov['frr_at_far5'] * 100:.2f}% (TPR={ov['tpr_at_far5'] * 100:.2f}%)"
    )
    print(
        f"Mean Score: live={summary['live_mean_score']:.3f} vs replay={summary['replay_mean_score']:.3f} | "
        f"Soft-Boost (>0) Rate: live={summary['live_soft_boost_rate'] * 100:.1f}% "
        f"(avg +{summary['live_mean_boost']:.4f}) vs replay={summary['replay_soft_boost_rate'] * 100:.1f}% "
        f"(avg +{summary['replay_mean_boost']:.4f})"
    )

    if len(summary["by_profile"]) > 1:
        print("\nPer-Device Breakdown (vs all live clips):")
        print(f"  {'Profile':16s} {'N':>4s} {'AUC':>7s} {'EER':>7s} {'FRR@5%':>8s} {'MeanScr':>8s} {'Boost%':>8s}")
        for prof, m in summary["by_profile"].items():
            print(
                f"  {prof:16s} {m['count']:4d} {m['roc_auc']:7.4f} {m['eer']*100:6.2f}% "
                f"{m['frr_at_far5']*100:7.2f}% {m['mean_score']:8.3f} {m['soft_boost_rate']*100:7.1f}%"
            )

    print("\nFeature Separation (Cohen's d, sorted by |d|):")
    print(f"  {'Feature':24s} {'Cohen d':>8s} {'Live mean±std':>18s} {'Replay mean±std':>18s}")
    ordered = sorted(
        summary["feature_separation"].items(),
        key=lambda kv: kv[1]["abs_d"],
        reverse=True,
    )
    for fname, st in ordered:
        l_str = f"{st['live_mean']:+.2f}±{st['live_std']:.2f}"
        r_str = f"{st['replay_mean']:+.2f}±{st['replay_std']:.2f}"
        print(f"  {fname:24s} {st['cohens_d']:+8.2f} {l_str:>18s} {r_str:>18s}")


# ---------------------------------------------------------------------------
# Subcommand: simulate
# ---------------------------------------------------------------------------


def _slice_utterances(x: np.ndarray, sr: int = DEFAULT_SAMPLE_RATE) -> list[np.ndarray]:
    """Slice a 5-12 s reference WAV into realistic 2.2-3.0 s utterances."""
    clip_len = int(2.6 * sr)
    hop = int(2.2 * sr)
    if x.size <= clip_len:
        return [x]
    clips: list[np.ndarray] = []
    pos = 0
    while pos + int(1.6 * sr) <= x.size:
        seg = x[pos : min(x.size, pos + clip_len)]
        # Skip low-energy trailing segments
        if float(np.sqrt(np.mean(seg * seg))) >= 0.01:
            clips.append(seg)
        pos += hop
    return clips or [x]


def cmd_simulate(args: argparse.Namespace) -> int:
    refs = load_public_voice_refs()
    if not refs:
        print("ERROR: No public voice refs found in voice-engine/voices.json", file=sys.stderr)
        return 1

    rng = np.random.default_rng(int(args.seed))
    detector = ReplayDetector()
    profiles = ("phone_speaker", "laptop_speaker", "tv_fullrange", "near_desk_spk")

    uncal_evals: list[SampleEval] = []
    cal_evals: list[SampleEval] = []

    print(f"Loaded {len(refs)} public voice references from voice-engine/voices.json (seed={args.seed})")

    for vid, path in refs:
        wav = load_wav_16k(path)
        clips = _slice_utterances(wav)
        if not clips:
            continue

        # Generate 2 live VPIO enrollment clips from clip[0] to build owner baseline (held out from eval!)
        enroll_clips = [simulate_live_vpio(clips[0], rng) for _ in range(2)]
        owner_baseline = detector.build_owner_baseline(enroll_clips)

        # Evaluate on remaining clips (or all clips with independent live channel draws if only 1)
        eval_clips = clips[1:] if len(clips) > 1 else clips

        for seg in eval_clips:
            # 2 independent live realizations per utterance segment
            for _ in range(2):
                live_vpio = simulate_live_vpio(seg, rng)

                t0 = time.perf_counter()
                res_u = detector.detect(live_vpio)
                dt_u = (time.perf_counter() - t0) * 1000.0
                uncal_evals.append(
                    SampleEval("live", "live_nearfield", vid, res_u, dt_u, soft_threshold_boost(res_u))
                )

                t0 = time.perf_counter()
                res_c = detector.detect(live_vpio, owner_baseline=owner_baseline)
                dt_c = (time.perf_counter() - t0) * 1000.0
                cal_evals.append(
                    SampleEval("live", "live_nearfield", vid, res_c, dt_c, soft_threshold_boost(res_c))
                )

            # 1 realization per external device profile per utterance segment
            for prof in profiles:
                rep_vpio = simulate_replay_vpio(seg, rng, profile=prof)

                t0 = time.perf_counter()
                res_u = detector.detect(rep_vpio)
                dt_u = (time.perf_counter() - t0) * 1000.0
                uncal_evals.append(
                    SampleEval("replay", prof, vid, res_u, dt_u, soft_threshold_boost(res_u))
                )

                t0 = time.perf_counter()
                res_c = detector.detect(rep_vpio, owner_baseline=owner_baseline)
                dt_c = (time.perf_counter() - t0) * 1000.0
                cal_evals.append(
                    SampleEval("replay", prof, vid, res_c, dt_c, soft_threshold_boost(res_c))
                )

    uncal_summary = _summarize_samples(uncal_evals)
    cal_summary = _summarize_samples(cal_evals)

    _print_report("Simulated VPIO Replay Benchmark — Uncalibrated (acoustic_pa_v1)", uncal_summary)
    _print_report("Simulated VPIO Replay Benchmark — Owner-Calibrated (acoustic_pa_v1)", cal_summary)

    if args.json_out:
        out_path = Path(args.json_out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "mode": "simulate",
            "seed": int(args.seed),
            "voices_count": len(refs),
            "backend": detector.backend_name(),
            "uncalibrated": uncal_summary,
            "calibrated": cal_summary,
        }
        out_path.write_text(json.dumps(payload, indent=2), encoding="utf-8")
        print(f"\nSaved JSON report to {out_path}")

    return 0


# ---------------------------------------------------------------------------
# Subcommand: eval
# ---------------------------------------------------------------------------


def _list_wavs(directory: Path) -> list[Path]:
    if not directory.is_dir():
        return []
    return sorted(
        p for p in directory.iterdir() if p.is_file() and p.suffix.lower() in {".wav", ".flac"}
    )


def cmd_eval(args: argparse.Namespace) -> int:
    live_dir = Path(args.live_dir).expanduser()
    replay_dir = Path(args.replay_dir).expanduser()
    live_files = _list_wavs(live_dir)
    replay_files = _list_wavs(replay_dir)

    if not live_files or not replay_files:
        print(
            f"ERROR: Need WAV files in both --live-dir ({len(live_files)}) and --replay-dir ({len(replay_files)})",
            file=sys.stderr,
        )
        return 1

    detector = ReplayDetector(models_dir=Path(args.models_dir) if args.models_dir else None)

    owner_baseline: dict[str, float] | None = None
    cal_paths: set[Path] = set()
    if args.calibrate_from:
        cal_src = Path(args.calibrate_from).expanduser()
        files = _list_wavs(cal_src) if cal_src.is_dir() else ([cal_src] if cal_src.is_file() else [])
        cal_paths = {p.resolve() for p in files}
        if files:
            owner_baseline = detector.build_owner_baseline([load_wav_16k(p) for p in files])
            print(f"Built owner baseline from {len(files)} file(s): {sorted(owner_baseline.keys())}")

    uncal_evals: list[SampleEval] = []
    cal_evals: list[SampleEval] = []

    live_wavs = [(p, load_wav_16k(p)) for p in live_files]
    replay_wavs = [(p, load_wav_16k(p)) for p in replay_files]

    for idx, (p, wav) in enumerate(live_wavs):
        t0 = time.perf_counter()
        res_u = detector.detect(wav)
        dt_u = (time.perf_counter() - t0) * 1000.0
        uncal_evals.append(SampleEval("live", "real_live", p.stem, res_u, dt_u, soft_threshold_boost(res_u)))

        # Calibrated evaluation: use explicit baseline or leave-one-out if >=3 live clips
        bl = owner_baseline
        if bl is None and len(live_wavs) >= 3:
            others = [w for j, (_, w) in enumerate(live_wavs) if j != idx]
            bl = detector.build_owner_baseline(others)
        if bl and p.resolve() not in cal_paths:
            t0 = time.perf_counter()
            res_c = detector.detect(wav, owner_baseline=bl)
            dt_c = (time.perf_counter() - t0) * 1000.0
            cal_evals.append(SampleEval("live", "real_live", p.stem, res_c, dt_c, soft_threshold_boost(res_c)))

    full_live_bl = owner_baseline or (
        detector.build_owner_baseline([w for _, w in live_wavs]) if len(live_wavs) >= 2 else None
    )
    for p, wav in replay_wavs:
        t0 = time.perf_counter()
        res_u = detector.detect(wav)
        dt_u = (time.perf_counter() - t0) * 1000.0
        uncal_evals.append(SampleEval("replay", "real_replay", p.stem, res_u, dt_u, soft_threshold_boost(res_u)))

        if full_live_bl:
            t0 = time.perf_counter()
            res_c = detector.detect(wav, owner_baseline=full_live_bl)
            dt_c = (time.perf_counter() - t0) * 1000.0
            cal_evals.append(SampleEval("replay", "real_replay", p.stem, res_c, dt_c, soft_threshold_boost(res_c)))

    uncal_summary = _summarize_samples(uncal_evals)
    _print_report(f"Real Recording Eval — Uncalibrated ({detector.backend_name()})", uncal_summary)

    cal_summary = None
    if cal_evals and any(s.label == "live" for s in cal_evals):
        cal_summary = _summarize_samples(cal_evals)
        _print_report(f"Real Recording Eval — Owner-Calibrated ({detector.backend_name()})", cal_summary)

    if args.json_out:
        out_path = Path(args.json_out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(
            json.dumps(
                {
                    "mode": "eval",
                    "live_dir": str(live_dir),
                    "replay_dir": str(replay_dir),
                    "uncalibrated": uncal_summary,
                    "calibrated": cal_summary,
                },
                indent=2,
            ),
            encoding="utf-8",
        )
        print(f"\nSaved JSON report to {out_path}")

    return 0


# ---------------------------------------------------------------------------
# Subcommand: record
# ---------------------------------------------------------------------------


def _record_with_sounddevice(out_path: Path, duration: float, device: str | None) -> None:
    import sounddevice as sd

    n_samples = int(round(duration * DEFAULT_SAMPLE_RATE))
    dev_arg: Any = None
    if device:
        try:
            dev_arg = int(device)
        except ValueError:
            dev_arg = device
    audio = sd.rec(
        n_samples,
        samplerate=DEFAULT_SAMPLE_RATE,
        channels=1,
        dtype="float32",
        device=dev_arg,
    )
    sd.wait()
    save_wav_16k(out_path, audio.reshape(-1), sr=DEFAULT_SAMPLE_RATE)


def _record_with_rec(out_path: Path, duration: float, device: str | None) -> None:
    cmd = ["rec", "-q", "-c", "1", "-r", str(DEFAULT_SAMPLE_RATE), "-b", "16", str(out_path), "trim", "0", str(duration)]
    env = None
    if device:
        import os

        env = dict(os.environ)
        env["AUDIODEV"] = device
    subprocess.run(cmd, check=True, env=env)


def _record_with_ffmpeg(out_path: Path, duration: float, device: str | None) -> None:
    dev_spec = f":{device}" if device else ":0"
    cmd = [
        "ffmpeg",
        "-hide_banner",
        "-loglevel",
        "error",
        "-y",
        "-f",
        "avfoundation",
        "-i",
        dev_spec,
        "-t",
        str(duration),
        "-ac",
        "1",
        "-ar",
        str(DEFAULT_SAMPLE_RATE),
        "-c:a",
        "pcm_s16le",
        str(out_path),
    ]
    subprocess.run(cmd, check=True)


def cmd_record(args: argparse.Namespace) -> int:
    out_dir = Path(args.out_dir).expanduser()
    out_dir.mkdir(parents=True, exist_ok=True)
    duration = max(1.0, float(args.duration))
    count = max(1, int(args.count))

    backend = args.backend
    if backend == "auto":
        try:
            import sounddevice  # noqa: F401

            backend = "sounddevice"
        except Exception:
            if shutil.which("rec"):
                backend = "rec"
            elif shutil.which("ffmpeg"):
                backend = "ffmpeg"
            else:
                print(
                    "ERROR: No recording backend found (need sounddevice, sox/rec, or ffmpeg).",
                    file=sys.stderr,
                )
                return 1

    print(
        f"Recording {count} x {duration:.1f}s '{args.label}' clip(s) into {out_dir} "
        f"(backend={backend}, 16 kHz mono WAV)"
    )
    print(
        "Tip: For macOS VPIO parity, enable macOS Mic Mode -> 'Voice Isolation' (or run "
        "AGY-Pet voice capture) during recording so HPF/AGC/denoise match live calls."
    )
    if args.label == "live":
        print("Guidance: Speak naturally 30-50 cm in front of your MacBook microphone.")
    else:
        print("Guidance: Play human speech from a phone, another laptop, or TV across the desk/room.")

    detector = ReplayDetector()
    stamp = datetime.now().strftime("%Y%m%d_%H%M%S")

    for i in range(1, count + 1):
        out_path = out_dir / f"{args.label}_{stamp}_{i:02d}.wav"
        print(f"\n[{i}/{count}] Starting in 1.5s -> {out_path.name} ...")
        time.sleep(1.5)
        print(f"[{i}/{count}] RECORDING ({duration:.1f}s)...")
        if backend == "sounddevice":
            _record_with_sounddevice(out_path, duration, args.device)
        elif backend == "rec":
            _record_with_rec(out_path, duration, args.device)
        else:
            _record_with_ffmpeg(out_path, duration, args.device)

        wav = load_wav_16k(out_path)
        res = detector.detect(wav)
        rms = float(np.sqrt(np.mean(wav * wav))) if wav.size else 0.0
        print(
            f"[{i}/{count}] Saved {out_path} | rms={rms:.4f} | "
            f"uncal_replay_score={res.replay_score:.3f} (conf={res.confidence:.2f}, {res.reason})"
        )

    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="Empirical VPIO PA replay detection benchmark & macOS recording CLI."
    )
    sub = p.add_subparsers(dest="command", required=True)

    p_sim = sub.add_parser("simulate", help="Run VPIO-emulated live vs. external-device benchmark.")
    p_sim.add_argument("--seed", type=int, default=42, help="Random seed (default: 42).")
    p_sim.add_argument("--json-out", type=str, default="", help="Optional JSON output path.")
    p_sim.set_defaults(func=cmd_simulate)

    p_eval = sub.add_parser("eval", help="Evaluate real WAV recordings from live/replay directories.")
    p_eval.add_argument("--live-dir", required=True, help="Directory of live near-field WAV clips.")
    p_eval.add_argument("--replay-dir", required=True, help="Directory of external-device replay WAV clips.")
    p_eval.add_argument(
        "--calibrate-from",
        default="",
        help="Optional WAV file or directory of enrolled live owner clips for baseline calibration.",
    )
    p_eval.add_argument("--models-dir", default="", help="Optional models dir for pa_replay.onnx.")
    p_eval.add_argument("--json-out", type=str, default="", help="Optional JSON output path.")
    p_eval.set_defaults(func=cmd_eval)

    p_rec = sub.add_parser("record", help="Record real 16 kHz WAV clips from MacBook microphone.")
    p_rec.add_argument("--label", choices=["live", "replay"], required=True, help="Clip class label.")
    p_rec.add_argument("--out-dir", required=True, help="Output directory for recorded WAVs.")
    p_rec.add_argument("--duration", type=float, default=6.0, help="Duration per clip in seconds (default: 6).")
    p_rec.add_argument("--count", type=int, default=1, help="Number of clips to record (default: 1).")
    p_rec.add_argument("--device", default=None, help="Optional input device name or index.")
    p_rec.add_argument(
        "--backend",
        choices=["auto", "sounddevice", "rec", "ffmpeg"],
        default="auto",
        help="Recording backend (default: auto).",
    )
    p_rec.set_defaults(func=cmd_record)

    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
