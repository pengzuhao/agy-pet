#!/usr/bin/env python3
"""Neural VAD + first-speaker session lock gate for AGY-Pet voice-engine.

Runs strictly on CPU via `sherpa-onnx` (NEVER touches MLX `METAL_LOCK`):
  1. `NeuralVADFilter`: TEN-VAD (preferred, window_size=256) with automatic
     fallback to Silero VAD (window_size=512). Filters out non-speech audio
     (silence, impulse SFX, keyboard clicks, white noise) before ASR.
  2. `SpeakerGateManager` + `SessionSpeakerLock`: 3D-Speaker CAM++ 192-dim
     speaker verification with in-memory per-session LRU state
     (`unlocked` -> `probing` -> `provisional` -> `locked`), duration-aware
     cosine thresholds, and anti-poisoning centroid refinement.
"""

from __future__ import annotations

import gc
import json
import logging
import os
import tempfile
import threading
import time
import wave
from collections import OrderedDict
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Sequence
import unicodedata

import numpy as np

from stt import STT_SAMPLE_RATE, _resolve_default_stt_idle_unload_sec, trim_silence_pcm
from tse_extractor import TargetSpeakerExtractor, should_trigger_tse

logger = logging.getLogger("agy-pet.voice-engine.speaker_gate")

GATE_SAMPLE_RATE = STT_SAMPLE_RATE  # 16000 Hz
MAX_SESSIONS = 16

TEN_VAD_FILENAME = "ten-vad.onnx"
SILERO_VAD_FILENAME = "silero_vad.onnx"
CAMPPLUS_FILENAME = "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
OWNER_VOICEPRINT_FILENAME = "owner_voiceprint.json"
OWNER_VOXLOCK_REF_FILENAME = "owner_voxlock_ref.wav"
OWNER_VOICEPRINT_VERSION = 1

# Persistent owner voiceprint enrollment & verification parameters
OWNER_ENROLL_MIN_SPEECH_SEC = 3.0
OWNER_MULTI_WINDOW_MIN_SEC = 5.5
OWNER_VOXLOCK_REF_TARGET_SEC = 4.0
OWNER_VOXLOCK_REF_MAX_SEC = 4.5
OWNER_NEAR_FIELD_MIN_REF_RMS = 0.04
OWNER_NEAR_FIELD_MIN_RATIO = 0.12
OWNER_NEAR_FIELD_SCORE_MARGIN = 0.06
TSE_GATE_MIN_OWNER_FLOOR = 0.24
TSE_BORDERLINE_MARGIN = 0.04

# Temporary guest wake unlock & 30s guest window parameters
GUEST_SESSION_TTL_SEC = 30.0
PENDING_GUEST_TTL_SEC = 5.0
GUEST_WAKE_NEAR_FIELD_RATIO = 0.22
GUEST_WAKE_REPLAY_REJECT_SCORE = 0.80
GUEST_WAKE_REPLAY_REJECT_CONF = 0.65
GUEST_WAKE_LEADING_WINDOW_RUNES = 14

_GUEST_WAKE_LEADING_FILLERS: tuple[str, ...] = (
    "帮我问一下",
    "麻烦问一下",
    "我想问一下",
    "帮我问下",
    "麻烦问下",
    "我想问下",
    "请问一下",
    "请问",
    "你好",
    "您好",
    "哈喽",
    "hello",
    "hey",
    "hi",
    "那个",
    "这个",
    "哎呀",
    "喂",
    "嘿",
    "嗨",
    "哎",
    "诶",
    "欸",
    "嗯",
    "呃",
    "啊",
    "哦",
)

# 1-second sliding-window overlap slicing parameters
OVERLAP_SLICE_WINDOW_SEC = 1.0
OVERLAP_SLICE_HOP_SEC = 0.5
OVERLAP_SLICE_MAX_WINDOWS = 10
OVERLAP_SLICE_MIN_TOTAL_SEC = 1.6
OVERLAP_SLICE_BORDERLINE_MIN_SEC = 2.2
OVERLAP_SLICE_BORDERLINE_MARGIN = 0.08
OVERLAP_SLICE_MIN_KEPT_SEC = 0.75
OVERLAP_SLICE_PAD_SEC = 0.08

# Multi-speaker room chatter detection (used in chat mode under guest_bypass / unlocked)
MULTI_SPEAKER_MIN_SPEECH_SEC = 2.4
MULTI_SPEAKER_WINDOW_SEC = 1.2
MULTI_SPEAKER_MAX_WINDOWS = 4
MULTI_SPEAKER_MIN_WINDOW_RMS = 0.015
MULTI_SPEAKER_SIM_THRESHOLD = 0.28

# Enrollment & verification parameters
# Require >= 1.10s of clean voiced speech before initial enrollment so 2-3 char greetings
# ("你好"/"豆包", ~0.3-0.75s) never create a noisy, high-variance centroid that locks out turn #2.
ENROLL_MIN_SPEECH_SEC = 1.10
ENROLL_MIN_SPEECH_RATIO = 0.22
ENROLL_MIN_RMS = 0.022
ENROLL_MAX_SFM = 0.22
ENROLL_MAX_VOICE_BAND_SFM = 0.28
ENROLL_MIN_VOICE_BAND_RATIO = 0.45
LOCK_MIN_ENROLLED_SEC = 1.8
VERIFY_MIN_SPEECH_SEC = 0.35
MAX_ENROLLED_SPEECH_SEC = 12.0
REFINE_LOCKED_MIN_SCORE = 0.72
REFINE_PROVISIONAL_MIN_SCORE = 0.32
PROVISIONAL_THRESHOLD_RELAX = 0.05
PROVISIONAL_THRESHOLD_FLOOR = 0.26
PROVISIONAL_AUTO_RESET_STREAK = 4
PROVISIONAL_RESET_MIN_RMS = 0.045
PROVISIONAL_RESET_MIN_SNR_RATIO = 2.0

# Near-field dominant-segment filtering for CAM++ under moderately noisy environments:
# When multiple VAD segments exist and the strongest near-field segment is clear speech,
# drop much quieter far-field background chatter segments before computing speaker embeddings
# AND crop the ASR audio around the kept near-field spans with gentle padding.
NEAR_FIELD_MIN_PEAK_RMS = 0.035
NEAR_FIELD_RELATIVE_RMS_RATIO = 0.30
NEAR_FIELD_MIN_KEPT_SEC = 0.55
NEAR_FIELD_CROP_PAD_SEC = 0.20

# Broadband unstructured white-noise spectral flatness guard (speech is ~0.003-0.02; white noise ~0.55)
BROADBAND_NOISE_SFM_THRESHOLD = 0.35

# Duration-aware cosine similarity thresholds: (<1.0s, 1.0-2.5s, >=2.5s)
# Balanced for macOS VPIO mic dynamics while firmly rejecting bystander / other-computer speech (~0.05-0.25).
MODE_THRESHOLDS: dict[str, tuple[float, float, float]] = {
    "balanced": (0.30, 0.40, 0.45),
    "relaxed": (0.24, 0.33, 0.38),
    "strict": (0.38, 0.48, 0.53),
}


def normalize_lock_mode(mode: str | None) -> str:
    norm = (mode or "balanced").strip().lower()
    if norm in MODE_THRESHOLDS:
        return norm
    return "balanced"


def threshold_for_duration(mode: str, speech_sec: float) -> float:
    short_t, mid_t, long_t = MODE_THRESHOLDS[normalize_lock_mode(mode)]
    if speech_sec < 1.0:
        return short_t
    if speech_sec < 2.5:
        return mid_t
    return long_t


def _l2_normalize(vec: np.ndarray) -> np.ndarray | None:
    arr = np.asarray(vec, dtype=np.float32).reshape(-1)
    if arr.size == 0:
        return None
    arr = np.nan_to_num(arr, nan=0.0, posinf=0.0, neginf=0.0)
    norm = float(np.linalg.norm(arr))
    if norm <= 1e-8:
        return None
    return (arr / norm).astype(np.float32)


def _median_spectral_flatness(samples: np.ndarray, frame_len: int = 400) -> float:
    """Return median Wiener entropy (spectral flatness) over 25ms frames."""
    x = np.asarray(samples, dtype=np.float32)
    if x.size < frame_len:
        return 0.0
    n_frames = x.size // frame_len
    frames = x[: n_frames * frame_len].reshape(n_frames, frame_len)
    win = np.hanning(frame_len).astype(np.float32)
    power = np.abs(np.fft.rfft(frames * win, axis=1)) ** 2 + 1e-12
    # Ignore near-silent frames so trailing silence does not skew flatness
    frame_energy = np.mean(power, axis=1)
    max_e = float(np.max(frame_energy))
    if max_e <= 1e-10:
        return 0.0
    active = frame_energy >= max_e * 0.05
    if not np.any(active):
        return 0.0
    p_act = power[active]
    geo = np.exp(np.mean(np.log(p_act), axis=1))
    arith = np.mean(p_act, axis=1)
    return float(np.median(geo / arith))


def _voice_band_metrics(
    samples: np.ndarray,
    sample_rate: int = GATE_SAMPLE_RATE,
    frame_len: int = 320,
) -> tuple[float, float]:
    """Return (voice_band_sfm, voice_band_energy_ratio) over 150-4000 Hz active frames."""
    x = np.asarray(samples, dtype=np.float32)
    if x.size < frame_len or sample_rate <= 0:
        return 0.0, 1.0
    n_frames = x.size // frame_len
    frames = x[: n_frames * frame_len].reshape(n_frames, frame_len)
    win = np.hanning(frame_len).astype(np.float32)
    power = np.abs(np.fft.rfft(frames * win, axis=1)) ** 2 + 1e-12
    frame_energy = np.mean(power, axis=1)
    max_e = float(np.max(frame_energy))
    if max_e <= 1e-10:
        return 1.0, 0.0
    active = frame_energy >= max_e * 0.05
    if not np.any(active):
        return 1.0, 0.0
    p_act = power[active]
    freqs = np.fft.rfftfreq(frame_len, d=1.0 / float(sample_rate))
    vb_mask = (freqs >= 150.0) & (freqs <= 4000.0)
    if not np.any(vb_mask):
        return 0.0, 1.0
    p_vb = p_act[:, vb_mask]
    vb_ratio = float(np.median(np.sum(p_vb, axis=1) / np.sum(p_act, axis=1)))
    geo = np.exp(np.mean(np.log(p_vb), axis=1))
    arith = np.mean(p_vb, axis=1)
    vb_sfm = float(np.median(geo / arith))
    return vb_sfm, vb_ratio


def _is_clean_enroll_audio(
    eval_samples: np.ndarray,
    total_samples: np.ndarray | None = None,
    *,
    require_near_field_snr: bool = False,
    sample_rate: int = GATE_SAMPLE_RATE,
) -> bool:
    """Verify that audio has real speech-like energy, voice-band spectral structure, and
    sufficient SNR before creating or replacing a dynamic session speaker centroid."""
    x = np.asarray(eval_samples, dtype=np.float32)
    if x.size < int(round(VERIFY_MIN_SPEECH_SEC * sample_rate)):
        return False

    eval_rms = float(np.sqrt(np.mean(x * x)))
    min_rms = PROVISIONAL_RESET_MIN_RMS if require_near_field_snr else ENROLL_MIN_RMS
    if eval_rms < min_rms:
        return False

    full_sfm = _median_spectral_flatness(x)
    if full_sfm >= ENROLL_MAX_SFM:
        return False

    vb_sfm, vb_ratio = _voice_band_metrics(x, sample_rate=sample_rate)
    if vb_sfm >= ENROLL_MAX_VOICE_BAND_SFM or vb_ratio < ENROLL_MIN_VOICE_BAND_RATIO:
        return False

    ref = np.asarray(total_samples, dtype=np.float32) if total_samples is not None else x
    frame_len = max(160, int(round(sample_rate * 0.02)))
    n_frames = ref.size // frame_len
    if n_frames >= 5:
        frames = ref[: n_frames * frame_len].reshape(n_frames, frame_len)
        frame_rms = np.sqrt(np.mean(frames * frames, axis=1))
        p15 = float(np.percentile(frame_rms, 15))
        if require_near_field_snr:
            if p15 >= 0.003 and eval_rms < 0.08 and (eval_rms / max(p15, 1e-6)) < PROVISIONAL_RESET_MIN_SNR_RATIO:
                return False
        else:
            if p15 >= 0.004 and eval_rms < 0.06 and (eval_rms / max(p15, 1e-6)) < 1.8:
                return False

    return True


class InsufficientSpeechError(ValueError):
    """Raised when owner enrollment audio has less voiced speech than min_speech_sec."""

    def __init__(self, speech_sec: float, min_speech_sec: float) -> None:
        self.speech_sec = float(speech_sec)
        self.min_speech_sec = float(min_speech_sec)
        super().__init__(
            f"有效语音时长不足（{self.speech_sec:.1f}s < {self.min_speech_sec:.1f}s），请靠近麦克风清晰朗读。"
        )


def resolve_owner_voiceprint_path(voice_data_dir: Path | None = None) -> Path:
    """Resolve persistent owner_voiceprint.json path (AGY_PET_VOICE_DATA_DIR or ~/.config/agy-pet)."""
    if voice_data_dir is not None:
        return Path(voice_data_dir).expanduser() / OWNER_VOICEPRINT_FILENAME
    env_dir = os.environ.get("AGY_PET_VOICE_DATA_DIR", "").strip()
    if env_dir:
        return Path(env_dir).expanduser() / OWNER_VOICEPRINT_FILENAME
    return Path.home() / ".config" / "agy-pet" / OWNER_VOICEPRINT_FILENAME


def _select_voxlock_ref_window(samples_16k_f32: np.ndarray, sample_rate: int = GATE_SAMPLE_RATE) -> np.ndarray:
    """Pick a clean 3.5-4.5s contiguous voiced slice for VoxLock local speaker enrollment."""
    x = np.asarray(samples_16k_f32, dtype=np.float32)
    max_len = int(round(OWNER_VOXLOCK_REF_MAX_SEC * sample_rate))
    target_len = int(round(OWNER_VOXLOCK_REF_TARGET_SEC * sample_rate))
    if x.size <= max_len:
        return x.copy()
    # Slide in 0.25s steps to pick the highest-RMS contiguous 4.0s voiced window
    step = max(1, int(round(0.25 * sample_rate)))
    best_start = 0
    best_energy = -1.0
    for s in range(0, x.size - target_len + 1, step):
        seg = x[s : s + target_len]
        e = float(np.mean(seg * seg))
        if e > best_energy:
            best_energy = e
            best_start = s
    return x[best_start : best_start + target_len].copy()


def _write_wav_16k_mono_atomic_0600(path: Path, samples_16k_f32: np.ndarray, sample_rate: int = GATE_SAMPLE_RATE) -> None:
    """Atomically write 16kHz mono PCM16 WAV with 0600 permissions for local-only VoxLock ref."""
    path.parent.mkdir(parents=True, exist_ok=True)
    x = np.asarray(samples_16k_f32, dtype=np.float32)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
    pcm = (np.clip(x, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()
    tmp_path: str | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="wb",
            dir=str(path.parent),
            prefix=".owner_voxlock_ref.",
            suffix=".tmp",
            delete=False,
        ) as tmp:
            tmp_path = tmp.name
            os.chmod(tmp_path, 0o600)
            with wave.open(tmp, "wb") as wf:
                wf.setnchannels(1)
                wf.setsampwidth(2)
                wf.setframerate(int(sample_rate))
                wf.writeframes(pcm)
            tmp.flush()
            os.fsync(tmp.fileno())
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, path)
        tmp_path = None
    finally:
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def _compute_voiced_rms_stats(samples: np.ndarray, sample_rate: int = GATE_SAMPLE_RATE) -> tuple[float, float]:
    """Compute (rms_ref, rms_p50) over voiced speech samples."""
    x = np.asarray(samples, dtype=np.float32)
    if x.size == 0:
        return 0.0, 0.0
    overall_rms = float(np.sqrt(np.mean(x * x)))
    frame_len = max(160, int(round(sample_rate * 0.05)))  # 50ms frames
    if x.size < frame_len:
        return round(overall_rms, 5), round(overall_rms, 5)
    n_frames = x.size // frame_len
    frames = x[: n_frames * frame_len].reshape(n_frames, frame_len)
    frame_rms = np.sqrt(np.mean(frames * frames, axis=1))
    active = frame_rms[frame_rms >= 0.002]
    src = active if active.size > 0 else frame_rms
    rms_p50 = float(np.percentile(src, 50))
    return round(overall_rms, 5), round(rms_p50, 5)


@dataclass
class OwnerVoiceprintProfile:
    embedding: np.ndarray
    dim: int
    speech_sec: float
    sample_count: int
    rms_ref: float
    rms_p50: float
    created_at: str
    updated_at: str
    model: str = CAMPPLUS_FILENAME

    def to_json_dict(self) -> dict[str, Any]:
        return {
            "version": OWNER_VOICEPRINT_VERSION,
            "model": self.model or CAMPPLUS_FILENAME,
            "dim": int(self.dim),
            "embedding": [float(v) for v in self.embedding.tolist()],
            "speechSec": round(float(self.speech_sec), 3),
            "sampleCount": int(self.sample_count),
            "rmsRef": round(float(self.rms_ref), 5),
            "rmsP50": round(float(self.rms_p50), 5),
            "createdAt": self.created_at,
            "updatedAt": self.updated_at,
        }

    @classmethod
    def from_json_dict(cls, data: dict[str, Any]) -> OwnerVoiceprintProfile | None:
        if not isinstance(data, dict):
            return None
        version = data.get("version")
        if version != OWNER_VOICEPRINT_VERSION:
            return None
        raw_emb = data.get("embedding")
        if not isinstance(raw_emb, list) or len(raw_emb) == 0:
            return None
        try:
            arr = np.asarray(raw_emb, dtype=np.float32)
        except Exception:
            return None
        if arr.ndim != 1 or not np.all(np.isfinite(arr)):
            return None
        dim = int(data.get("dim") or arr.size)
        if dim <= 0 or dim != int(arr.size):
            return None
        normed = _l2_normalize(arr)
        if normed is None:
            return None
        try:
            speech_sec = max(0.0, float(data.get("speechSec") or 0.0))
            sample_count = max(1, int(data.get("sampleCount") or 1))
            rms_ref = max(0.0, float(data.get("rmsRef") or 0.0))
            rms_p50 = max(0.0, float(data.get("rmsP50") or 0.0))
        except (TypeError, ValueError):
            return None
        created_at = str(data.get("createdAt") or "")
        updated_at = str(data.get("updatedAt") or created_at)
        model_name = str(data.get("model") or CAMPPLUS_FILENAME)
        return cls(
            embedding=normed,
            dim=dim,
            speech_sec=speech_sec,
            sample_count=sample_count,
            rms_ref=rms_ref,
            rms_p50=rms_p50,
            created_at=created_at,
            updated_at=updated_at,
            model=model_name,
        )


def _is_ascii_alnum(ch: str) -> bool:
    return ("a" <= ch <= "z") or ("A" <= ch <= "Z") or ("0" <= ch <= "9")


def _is_pure_ascii_alnum(s: str) -> bool:
    return bool(s) and all(_is_ascii_alnum(c) for c in s)


def _normalize_wake_token(s: str) -> str:
    out: list[str] = []
    for ch in (s or "").strip().lower():
        cat = unicodedata.category(ch)
        if cat and cat[0] in ("L", "N"):
            out.append(ch)
    return "".join(out)


def _trim_leading_wake_punct(s: str) -> str:
    idx = 0
    n = len(s)
    while idx < n:
        ch = s[idx]
        cat = unicodedata.category(ch)
        if ch.isspace() or ch in ("\ufe0f", "\u200d") or (cat and cat[0] in ("P", "S")):
            idx += 1
        else:
            break
    return s[idx:]


def _strip_leading_wake_fillers(s: str) -> str:
    cur = (s or "").strip()
    for _ in range(5):
        cur = _trim_leading_wake_punct(cur)
        if not cur:
            return ""
        lower = cur.lower()
        stripped = False
        for filler in _GUEST_WAKE_LEADING_FILLERS:
            if lower.startswith(filler):
                rest = cur[len(filler) :]
                if _is_pure_ascii_alnum(filler) and rest and _is_ascii_alnum(rest[0]):
                    continue
                cur = rest
                stripped = True
                break
        if not stripped:
            break
    return _trim_leading_wake_punct(cur)


def _match_wake_prefix(trimmed: str, norm_alias: str) -> bool:
    """Strictly match `norm_alias` at the beginning of `trimmed` (sentence-start boundary),
    ignoring punctuation/whitespace inside multi-word aliases while enforcing ASCII word boundaries."""
    if not trimmed or not norm_alias:
        return False
    a_idx = 0
    alen = len(norm_alias)
    t_idx = 0
    tlen = len(trimmed)
    while t_idx < tlen and a_idx < alen:
        ch = trimmed[t_idx]
        cat = unicodedata.category(ch)
        if cat and cat[0] in ("L", "N"):
            if ch.lower() != norm_alias[a_idx]:
                return False
            a_idx += 1
            t_idx += 1
        elif ch.isspace() or ch in ("\ufe0f", "\u200d") or (cat and cat[0] in ("P", "S")):
            # Allow punctuation/whitespace only after matching at least the first character
            if a_idx == 0:
                return False
            t_idx += 1
        else:
            return False
    if a_idx < alen:
        return False
    # Enforce trailing ASCII word boundary when alias ends with an ASCII alphanumeric char
    if _is_ascii_alnum(norm_alias[-1]):
        if t_idx < tlen and _is_ascii_alnum(trimmed[t_idx]):
            return False
    return True


def matches_guest_wake(transcript: str, aliases: Sequence[str]) -> tuple[bool, str]:
    """Check whether any alias matches at the sentence-start boundary after stripping leading fillers."""
    if not transcript or not transcript.strip() or not aliases:
        return False, ""
    trimmed = _strip_leading_wake_fillers(transcript)
    if not trimmed:
        return False, ""

    best_alias = ""
    best_len = 0
    for raw_alias in aliases:
        norm_alias = _normalize_wake_token(str(raw_alias))
        alen = len(norm_alias)
        if alen < 2 or alen <= best_len:
            continue
        if _match_wake_prefix(trimmed, norm_alias):
            best_alias = str(raw_alias).strip()
            best_len = alen
    if best_alias:
        return True, best_alias
    return False, ""


def _concat_with_fade(segments: list[np.ndarray], sample_rate: int = GATE_SAMPLE_RATE) -> np.ndarray:
    """Concatenate sliced audio segments with gentle 10ms fade edges to avoid splice clicks."""
    valid = [np.asarray(seg, dtype=np.float32) for seg in segments if seg.size > 0]
    if not valid:
        return np.zeros(0, dtype=np.float32)
    if len(valid) == 1:
        return valid[0].copy()
    fade = max(16, int(round(sample_rate * 0.010)))
    parts: list[np.ndarray] = []
    for idx, seg in enumerate(valid):
        s = seg.copy()
        f = min(fade, s.size // 4)
        if f > 1:
            if idx > 0:
                s[:f] *= np.linspace(0.0, 1.0, f, dtype=np.float32)
            if idx < len(valid) - 1:
                s[-f:] *= np.linspace(1.0, 0.0, f, dtype=np.float32)
        parts.append(s)
    return np.concatenate(parts).astype(np.float32)


def _select_near_field_indices(segments: list[np.ndarray], sample_rate: int = GATE_SAMPLE_RATE) -> list[int]:
    """Return indices of near-field dominant speech segments when far-field chatter is mixed in."""
    if len(segments) <= 1:
        return list(range(len(segments)))
    seg_rms = [float(np.sqrt(np.mean(seg * seg))) if seg.size > 0 else 0.0 for seg in segments]
    peak_rms = max(seg_rms, default=0.0)
    if peak_rms < NEAR_FIELD_MIN_PEAK_RMS:
        return list(range(len(segments)))
    cutoff = peak_rms * NEAR_FIELD_RELATIVE_RMS_RATIO
    dominant_idxs = [idx for idx, r in enumerate(seg_rms) if r >= cutoff]
    if not dominant_idxs:
        return list(range(len(segments)))
    kept_sec = sum(segments[i].size for i in dominant_idxs) / float(sample_rate)
    if kept_sec < NEAR_FIELD_MIN_KEPT_SEC:
        return list(range(len(segments)))
    return dominant_idxs


def _select_near_field_segments(segments: list[np.ndarray], sample_rate: int = GATE_SAMPLE_RATE) -> list[np.ndarray]:
    """Keep near-field dominant speech segments for CAM++ when far-field chatter is mixed in."""
    idxs = _select_near_field_indices(segments, sample_rate)
    return [segments[i] for i in idxs]


def _build_padded_asr_samples(
    full_samples: np.ndarray,
    spans: list[tuple[int, int]],
    *,
    pad_sec: float = NEAR_FIELD_CROP_PAD_SEC,
    sample_rate: int = GATE_SAMPLE_RATE,
) -> np.ndarray:
    """Slice padded near-field spans from `full_samples`, merging overlapping windows."""
    x = np.asarray(full_samples, dtype=np.float32)
    if x.size == 0 or not spans:
        return np.zeros(0, dtype=np.float32)
    pad = max(0, int(round(pad_sec * sample_rate)))
    intervals: list[tuple[int, int]] = []
    for s, e in spans:
        ps = max(0, int(s) - pad)
        pe = min(x.size, int(e) + pad)
        if pe > ps:
            intervals.append((ps, pe))
    if not intervals:
        return np.zeros(0, dtype=np.float32)
    intervals.sort(key=lambda pair: pair[0])
    merged: list[list[int]] = []
    for ps, pe in intervals:
        if merged and ps <= merged[-1][1]:
            merged[-1][1] = max(merged[-1][1], pe)
        else:
            merged.append([ps, pe])
    slices = [x[s:e] for s, e in merged if e > s]
    return _concat_with_fade(slices, sample_rate)


@dataclass
class VADResult:
    has_speech: bool
    speech_samples: np.ndarray
    speech_sec: float
    total_sec: float
    speech_ratio: float
    segments_count: int
    backend: str
    dominant_samples: np.ndarray | None = None
    dominant_speech_sec: float = 0.0
    asr_samples: np.ndarray | None = None
    near_field_cropped: bool = False
    multi_speaker_detected: bool = False
    distinct_speakers: int = 1


@dataclass
class SessionSpeakerLock:
    session_id: str
    state: str = "unlocked"  # unlocked | probing | provisional | locked
    centroid: np.ndarray | None = None
    enrolled_speech_sec: float = 0.0
    rejected_streak: int = 0
    mode: str = "balanced"
    updated_at: float = field(default_factory=time.monotonic)
    guest_centroid: np.ndarray | None = None
    guest_expires_at: float = 0.0
    pending_guest_emb: np.ndarray | None = None
    pending_guest_at: float = 0.0

    def has_active_guest(self, now: float | None = None) -> bool:
        t = time.monotonic() if now is None else now
        return self.guest_centroid is not None and t < self.guest_expires_at

    def clear_guest(self) -> None:
        self.guest_centroid = None
        self.guest_expires_at = 0.0
        self.pending_guest_emb = None
        self.pending_guest_at = 0.0

    def reset(self) -> None:
        self.state = "unlocked"
        self.centroid = None
        self.enrolled_speech_sec = 0.0
        self.rejected_streak = 0
        self.clear_guest()
        self.updated_at = time.monotonic()

    def enroll_initial(self, embedding: np.ndarray, speech_sec: float) -> None:
        self.centroid = embedding.copy()
        self.enrolled_speech_sec = min(MAX_ENROLLED_SPEECH_SEC, float(speech_sec))
        self.rejected_streak = 0
        if self.enrolled_speech_sec >= LOCK_MIN_ENROLLED_SEC:
            self.state = "locked"
        else:
            self.state = "provisional"
        self.updated_at = time.monotonic()

    def maybe_refine(
        self,
        embedding: np.ndarray,
        speech_sec: float,
        score: float,
        allow_enroll: bool,
    ) -> bool:
        """Anti-poisoning weighted L2-normalized centroid refinement."""
        if not allow_enroll or self.centroid is None:
            return False
        if self.enrolled_speech_sec >= MAX_ENROLLED_SPEECH_SEC:
            return False
        min_score = (
            REFINE_PROVISIONAL_MIN_SCORE
            if self.state == "provisional"
            else REFINE_LOCKED_MIN_SCORE
        )
        if score < min_score:
            return False

        remaining = max(0.0, MAX_ENROLLED_SPEECH_SEC - self.enrolled_speech_sec)
        weight = min(float(speech_sec), remaining)
        if weight <= 0.0:
            return False

        combined = self.centroid * self.enrolled_speech_sec + embedding * weight
        normed = _l2_normalize(combined)
        if normed is None:
            return False

        self.centroid = normed
        self.enrolled_speech_sec = min(MAX_ENROLLED_SPEECH_SEC, self.enrolled_speech_sec + weight)
        if self.state == "provisional" and self.enrolled_speech_sec >= LOCK_MIN_ENROLLED_SEC:
            self.state = "locked"
        self.updated_at = time.monotonic()
        return True


@dataclass
class SpeakerGateResult:
    available: bool
    vad_available: bool
    speaker_available: bool
    vad_applied: bool
    has_speech: bool
    speech_samples: np.ndarray
    speech_sec: float
    total_sec: float
    speech_ratio: float
    segments_count: int
    allowed: bool
    filtered: bool
    filter_reason: str
    speaker_score: float | None
    threshold: float | None
    session_id: str
    lock_state: str
    enrolled_speech_sec: float
    rejected_streak: int
    mode: str
    latency_ms: int
    owner_enrolled: bool = False
    owner_speech_sec: float = 0.0
    lock_source: str = "none"  # owner | session | guest | guest_window | none
    guest_wake_candidate: bool = False
    pending_guest_emb: np.ndarray | None = None
    overlap_sliced: bool = False
    tse_applied: bool = False
    tse_backend: str = ""
    tse_latency_ms: int = 0
    asr_samples: np.ndarray | None = None
    near_field_cropped: bool = False
    multi_speaker_detected: bool = False
    distinct_speakers: int = 1

    def to_probe_dict(self) -> dict[str, Any]:
        return {
            "ok": True,
            "available": self.available,
            "hasSpeech": self.has_speech,
            "speechSec": round(self.speech_sec, 3),
            "speechRatio": round(self.speech_ratio, 3),
            "allowed": self.allowed,
            "filtered": self.filtered,
            "filterReason": self.filter_reason,
            "speakerScore": round(self.speaker_score, 4) if self.speaker_score is not None else None,
            "threshold": round(self.threshold, 4) if self.threshold is not None else None,
            "lockState": self.lock_state,
            "enrolledSpeechSec": round(self.enrolled_speech_sec, 3),
            "rejectedStreak": self.rejected_streak,
            "latencyMs": self.latency_ms,
            "ownerEnrolled": self.owner_enrolled,
            "ownerSpeechSec": round(self.owner_speech_sec, 3),
            "lockSource": self.lock_source,
            "overlapSliced": self.overlap_sliced,
        }

    def to_stt_fields(self) -> dict[str, Any]:
        return {
            "filtered": self.filtered,
            "filterReason": self.filter_reason,
            "hasSpeech": self.has_speech,
            "speechSec": round(self.speech_sec, 3),
            "speechRatio": round(self.speech_ratio, 3),
            "speakerScore": round(self.speaker_score, 4) if self.speaker_score is not None else None,
            "threshold": round(self.threshold, 4) if self.threshold is not None else None,
            "lockState": self.lock_state,
            "enrolledSpeechSec": round(self.enrolled_speech_sec, 3),
            "rejectedStreak": self.rejected_streak,
            "ownerEnrolled": self.owner_enrolled,
            "ownerSpeechSec": round(self.owner_speech_sec, 3),
            "lockSource": self.lock_source,
            "overlapSliced": self.overlap_sliced,
            "tseApplied": self.tse_applied,
            "tseBackend": self.tse_backend,
            "tseLatencyMs": self.tse_latency_ms,
            "multiSpeakerDetected": self.multi_speaker_detected,
            "distinctSpeakers": self.distinct_speakers,
        }


class NeuralVADFilter:
    """CPU-only sherpa-onnx TEN-VAD (preferred) / Silero VAD (fallback) filter."""

    def __init__(
        self,
        models_dir: Path,
        *,
        num_threads: int = 1,
        threshold: float = 0.45,
        min_silence_duration: float = 0.25,
        min_speech_duration: float = 0.12,
    ) -> None:
        self.models_dir = Path(models_dir)
        self.num_threads = max(1, min(2, int(num_threads)))
        self.threshold = float(threshold)
        self.min_silence_duration = float(min_silence_duration)
        self.min_speech_duration = float(min_speech_duration)

        self._vad_lock = threading.Lock()
        self._vad: Any = None
        self._window_size: int = 256
        self._loaded_backend: str | None = None
        self._loaded_model_path: str | None = None

    def _resolve_model(self) -> tuple[str, Path] | None:
        env_path = os.environ.get("AGY_PET_VAD_MODEL", "").strip()
        if env_path:
            p = Path(env_path).expanduser()
            if p.is_file():
                backend = "silero_vad" if "silero" in p.name.lower() else "ten_vad"
                return backend, p

        ten_path = self.models_dir / TEN_VAD_FILENAME
        if ten_path.is_file():
            return "ten_vad", ten_path

        silero_path = self.models_dir / SILERO_VAD_FILENAME
        if silero_path.is_file():
            return "silero_vad", silero_path

        return None

    def is_available(self) -> bool:
        return self._resolve_model() is not None

    def backend_name(self) -> str:
        if self._loaded_backend:
            return self._loaded_backend
        resolved = self._resolve_model()
        return resolved[0] if resolved is not None else "none"

    def is_loaded(self) -> bool:
        return self._vad is not None

    def _ensure_loaded_locked(self) -> bool:
        if self._vad is not None:
            return True
        resolved = self._resolve_model()
        if resolved is None:
            return False

        backend, model_path = resolved
        t0 = time.perf_counter()
        try:
            import sherpa_onnx

            if backend == "ten_vad":
                ten_cfg = sherpa_onnx.TenVadModelConfig(
                    model=str(model_path),
                    threshold=self.threshold,
                    min_silence_duration=self.min_silence_duration,
                    min_speech_duration=self.min_speech_duration,
                    window_size=256,
                )
                vad_cfg = sherpa_onnx.VadModelConfig(
                    ten_vad=ten_cfg,
                    sample_rate=GATE_SAMPLE_RATE,
                    num_threads=self.num_threads,
                    provider="cpu",
                    debug=False,
                )
                window_size = 256
            else:
                silero_cfg = sherpa_onnx.SileroVadModelConfig(
                    model=str(model_path),
                    threshold=self.threshold,
                    min_silence_duration=self.min_silence_duration,
                    min_speech_duration=self.min_speech_duration,
                    window_size=512,
                )
                vad_cfg = sherpa_onnx.VadModelConfig(
                    silero_vad=silero_cfg,
                    sample_rate=GATE_SAMPLE_RATE,
                    num_threads=self.num_threads,
                    provider="cpu",
                    debug=False,
                )
                window_size = 512

            self._vad = sherpa_onnx.VoiceActivityDetector(
                vad_cfg, buffer_size_in_seconds=60.0
            )
            self._window_size = window_size
            self._loaded_backend = backend
            self._loaded_model_path = str(model_path)
            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            logger.info(
                "Loaded neural VAD backend=%s from %s in %.1fms (cpu, threads=%d)",
                backend,
                model_path,
                elapsed_ms,
                self.num_threads,
            )
            return True
        except Exception as exc:
            logger.warning("Failed to load neural VAD model %s: %s", model_path, exc)
            self._vad = None
            self._loaded_backend = None
            self._loaded_model_path = None
            return False

    def ensure_loaded(self) -> bool:
        with self._vad_lock:
            return self._ensure_loaded_locked()

    def unload(self) -> None:
        with self._vad_lock:
            self._vad = None
            self._loaded_backend = None
            self._loaded_model_path = None

    def extract_speech(self, samples_16k_f32: np.ndarray) -> VADResult:
        x = np.asarray(samples_16k_f32, dtype=np.float32)
        if x.ndim > 1:
            x = x.mean(axis=-1)
        x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
        total_sec = float(x.size) / float(GATE_SAMPLE_RATE)
        if x.size == 0:
            return VADResult(
                has_speech=False,
                speech_samples=np.zeros(0, dtype=np.float32),
                speech_sec=0.0,
                total_sec=0.0,
                speech_ratio=0.0,
                segments_count=0,
                backend=self.backend_name(),
            )

        with self._vad_lock:
            if not self._ensure_loaded_locked():
                return VADResult(
                    has_speech=True,
                    speech_samples=x.copy(),
                    speech_sec=total_sec,
                    total_sec=total_sec,
                    speech_ratio=1.0 if total_sec > 0.0 else 0.0,
                    segments_count=1,
                    backend="none",
                )

            vad = self._vad
            ws = self._window_size
            backend = self._loaded_backend or "ten_vad"
            raw_segments: list[tuple[int, int, np.ndarray]] = []

            def _drain_vad() -> None:
                while not vad.empty():
                    front = vad.front
                    seg = np.asarray(front.samples, dtype=np.float32)
                    if seg.size > 0:
                        raw_start = int(getattr(front, "start", -1))
                        if 0 <= raw_start < n:
                            span_start = raw_start
                            span_end = min(n, raw_start + seg.size)
                        else:
                            span_start = -1
                            span_end = -1
                        raw_segments.append((span_start, span_end, seg))
                    vad.pop()

            try:
                vad.reset()
                n = x.size
                for offset in range(0, n, ws):
                    chunk = x[offset : offset + ws]
                    if chunk.size < ws:
                        chunk = np.pad(chunk, (0, ws - chunk.size))
                    vad.accept_waveform(chunk)
                    _drain_vad()
                vad.flush()
                _drain_vad()
            finally:
                # Always reset recurrent hidden state so requests never leak into one another
                try:
                    vad.reset()
                except Exception:
                    pass

        valid_entries: list[tuple[int, int, np.ndarray]] = []
        for span_start, span_end, seg in raw_segments:
            if seg.size >= 400 and _median_spectral_flatness(seg) >= BROADBAND_NOISE_SFM_THRESHOLD:
                continue
            valid_entries.append((span_start, span_end, seg))

        if not valid_entries:
            return VADResult(
                has_speech=False,
                speech_samples=np.zeros(0, dtype=np.float32),
                speech_sec=0.0,
                total_sec=total_sec,
                speech_ratio=0.0,
                segments_count=0,
                backend=backend,
            )

        valid_segments = [entry[2] for entry in valid_entries]
        speech_samples = np.concatenate(valid_segments).astype(np.float32)
        speech_sec = float(speech_samples.size) / float(GATE_SAMPLE_RATE)
        speech_ratio = min(1.0, speech_sec / total_sec) if total_sec > 0.0 else 0.0
        has_speech = speech_sec >= 0.08
        if not has_speech:
            return VADResult(
                has_speech=False,
                speech_samples=np.zeros(0, dtype=np.float32),
                speech_sec=0.0,
                total_sec=total_sec,
                speech_ratio=0.0,
                segments_count=0,
                backend=backend,
                dominant_samples=np.zeros(0, dtype=np.float32),
                dominant_speech_sec=0.0,
                asr_samples=np.zeros(0, dtype=np.float32),
                near_field_cropped=False,
            )
        dominant_idxs = _select_near_field_indices(valid_segments, GATE_SAMPLE_RATE)
        dominant_segs = [valid_segments[i] for i in dominant_idxs]
        near_field_cropped = len(dominant_idxs) < len(valid_segments)
        dominant_samples = (
            speech_samples
            if not near_field_cropped
            else np.concatenate(dominant_segs).astype(np.float32)
        )
        dominant_speech_sec = float(dominant_samples.size) / float(GATE_SAMPLE_RATE)

        dominant_spans = [
            (valid_entries[i][0], valid_entries[i][1])
            for i in dominant_idxs
            if valid_entries[i][0] >= 0 and valid_entries[i][1] > valid_entries[i][0]
        ]
        if dominant_spans:
            asr_samples = _build_padded_asr_samples(
                x,
                dominant_spans,
                pad_sec=NEAR_FIELD_CROP_PAD_SEC,
                sample_rate=GATE_SAMPLE_RATE,
            )
        else:
            asr_samples = dominant_samples

        return VADResult(
            has_speech=True,
            speech_samples=speech_samples,
            speech_sec=speech_sec,
            total_sec=total_sec,
            speech_ratio=speech_ratio,
            segments_count=len(valid_segments),
            backend=backend,
            dominant_samples=dominant_samples,
            dominant_speech_sec=dominant_speech_sec,
            asr_samples=asr_samples,
            near_field_cropped=near_field_cropped,
        )


class SpeakerGateManager:
    """Lazy-loading, idle-unloading CPU Neural VAD + CAM++ first-speaker session lock."""

    def __init__(
        self,
        models_dir: Path,
        *,
        idle_unload_sec: int | None = None,
        vad_num_threads: int = 1,
        speaker_num_threads: int = 2,
        tse_num_threads: int | None = None,
        max_sessions: int = MAX_SESSIONS,
        voice_data_dir: Path | None = None,
    ) -> None:
        self.models_dir = Path(models_dir)
        resolved_idle = (
            _resolve_default_stt_idle_unload_sec()
            if idle_unload_sec is None
            else int(idle_unload_sec)
        )
        self._idle_unload_sec = max(15, resolved_idle)
        self._speaker_num_threads = max(1, min(4, int(speaker_num_threads)))
        resolved_tse_threads = (
            self._speaker_num_threads if tse_num_threads is None else int(tse_num_threads)
        )
        self._max_sessions = max(1, int(max_sessions))
        self._owner_path: Path = resolve_owner_voiceprint_path(voice_data_dir)
        self._owner_voxlock_ref_path: Path = self._owner_path.parent / OWNER_VOXLOCK_REF_FILENAME

        self.vad = NeuralVADFilter(self.models_dir, num_threads=vad_num_threads)
        self.tse = TargetSpeakerExtractor(
            models_dir=self.models_dir,
            num_threads=max(1, min(4, resolved_tse_threads)),
            allow_spectral_fallback=False,
        )

        self._speaker_lock = threading.Lock()
        self._extractor: Any = None
        self._loaded_speaker_path: str | None = None

        self._owner_lock = threading.Lock()
        self._owner: OwnerVoiceprintProfile | None = None
        self._load_owner_voiceprint()

        self._sessions_lock = threading.Lock()
        self._sessions: OrderedDict[str, SessionSpeakerLock] = OrderedDict()

        self._idle_lock = threading.Lock()
        self._last_used: float = 0.0
        self._idle_timer: threading.Timer | None = None
        self._replay_lock = threading.Lock()
        self._replay_detector: Any = None
        self._replay_detector_checked: bool = False

    @property
    def owner_voiceprint_path(self) -> Path:
        return self._owner_path

    @property
    def owner_voxlock_ref_path(self) -> Path:
        return self._owner_voxlock_ref_path

    def _load_owner_voiceprint(self) -> None:
        path = self._owner_path
        if not path.is_file():
            return
        try:
            raw = json.loads(path.read_text(encoding="utf-8"))
        except Exception as exc:
            logger.warning("Failed to read owner voiceprint from %s: %s", path, exc)
            return
        profile = OwnerVoiceprintProfile.from_json_dict(raw)
        if profile is None:
            logger.warning("Ignoring invalid owner voiceprint file at %s", path)
            return
        with self._owner_lock:
            self._owner = profile
        logger.info(
            "Loaded persistent owner voiceprint from %s (dim=%d, speechSec=%.2f, samples=%d, rmsRef=%.4f)",
            path,
            profile.dim,
            profile.speech_sec,
            profile.sample_count,
            profile.rms_ref,
        )

    def _save_owner_voiceprint_locked(self, profile: OwnerVoiceprintProfile) -> None:
        path = self._owner_path
        path.parent.mkdir(parents=True, exist_ok=True)
        payload = json.dumps(profile.to_json_dict(), ensure_ascii=False, indent=2) + "\n"
        tmp_path: str | None = None
        try:
            with tempfile.NamedTemporaryFile(
                mode="w",
                encoding="utf-8",
                dir=str(path.parent),
                prefix=".owner_voiceprint.",
                suffix=".tmp",
                delete=False,
            ) as tmp:
                tmp_path = tmp.name
                os.chmod(tmp_path, 0o600)
                tmp.write(payload)
                tmp.flush()
                os.fsync(tmp.fileno())
            os.chmod(tmp_path, 0o600)
            os.replace(tmp_path, path)
            tmp_path = None
        finally:
            if tmp_path is not None:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass

    def _get_owner_snapshot(self) -> OwnerVoiceprintProfile | None:
        with self._owner_lock:
            return self._owner

    def owner_status(self) -> dict[str, Any]:
        spk_avail = self.speaker_available()
        owner = self._get_owner_snapshot()
        return {
            "ok": True,
            "enrolled": owner is not None,
            "available": bool(spk_avail),
            "dim": int(owner.dim) if owner is not None else 0,
            "speechSec": round(float(owner.speech_sec), 3) if owner is not None else 0.0,
            "sampleCount": int(owner.sample_count) if owner is not None else 0,
            "rmsRef": round(float(owner.rms_ref), 5) if owner is not None else 0.0,
            "createdAt": owner.created_at if owner is not None else "",
            "updatedAt": owner.updated_at if owner is not None else "",
            "model": "campplus",
            "voxlockAvailable": bool(self.tse.voxlock_available()),
            "voxlockRefReady": bool(self._owner_voxlock_ref_path.is_file()),
        }

    def enroll_owner(
        self,
        samples_16k_f32: np.ndarray,
        *,
        append: bool = False,
        min_speech_sec: float = OWNER_ENROLL_MIN_SPEECH_SEC,
    ) -> dict[str, Any]:
        if not self.speaker_available():
            raise RuntimeError("Speaker embedding model (CAM++) is not available")
        req_min_sec = max(0.5, float(min_speech_sec))

        x = np.asarray(samples_16k_f32, dtype=np.float32)
        if x.ndim > 1:
            x = x.mean(axis=-1)
        x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
        if x.size == 0:
            raise InsufficientSpeechError(0.0, req_min_sec)

        # Stage 1: Neural VAD + near-field dominant segment selection (fallback to energy trim if VAD absent)
        if self.vad_available():
            vad_res = self.vad.extract_speech(x)
            with self._idle_lock:
                self._touch_idle_timer_locked()
            if not vad_res.has_speech:
                raise InsufficientSpeechError(0.0, req_min_sec)
            eval_samples = (
                vad_res.dominant_samples
                if vad_res.dominant_samples is not None and vad_res.dominant_samples.size > 0
                else vad_res.speech_samples
            )
            eval_sec = float(eval_samples.size) / float(GATE_SAMPLE_RATE)
        else:
            trimmed, _, energy_speech = trim_silence_pcm(x, GATE_SAMPLE_RATE)
            if not energy_speech or trimmed.size == 0:
                raise InsufficientSpeechError(0.0, req_min_sec)
            eval_samples = trimmed
            eval_sec = float(eval_samples.size) / float(GATE_SAMPLE_RATE)

        if eval_sec < req_min_sec:
            raise InsufficientSpeechError(eval_sec, req_min_sec)

        # Stage 2: Extract CAM++ embedding (multi-window average for >= 5.5s speech)
        new_emb: np.ndarray | None = None
        if eval_sec >= OWNER_MULTI_WINDOW_MIN_SEC:
            n_chunks = 3 if eval_sec >= 7.5 else 2
            chunk_embs: list[np.ndarray] = []
            chunk_len = eval_samples.size // n_chunks
            for idx in range(n_chunks):
                start = idx * chunk_len
                end = eval_samples.size if idx == n_chunks - 1 else (idx + 1) * chunk_len
                seg = eval_samples[start:end]
                if seg.size >= int(1.0 * GATE_SAMPLE_RATE):
                    ce = self.extract_embedding(seg)
                    if ce is not None:
                        chunk_embs.append(ce)
            if len(chunk_embs) >= 2:
                new_emb = _l2_normalize(np.mean(np.stack(chunk_embs, axis=0), axis=0))
        if new_emb is None:
            new_emb = self.extract_embedding(eval_samples)
        with self._idle_lock:
            self._touch_idle_timer_locked()
        if new_emb is None:
            raise RuntimeError("Failed to extract speaker embedding from enrollment audio")

        rms_ref, rms_p50 = _compute_voiced_rms_stats(eval_samples, GATE_SAMPLE_RATE)
        now_iso = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        with self._owner_lock:
            existing = self._owner
            if append and existing is not None and existing.embedding.shape == new_emb.shape:
                old_w = max(1.0, float(existing.speech_sec))
                new_w = max(1.0, float(eval_sec))
                merged = _l2_normalize(existing.embedding * old_w + new_emb * new_w)
                if merged is None:
                    merged = new_emb
                total_w = old_w + new_w
                profile = OwnerVoiceprintProfile(
                    embedding=merged,
                    dim=int(merged.size),
                    speech_sec=round(float(existing.speech_sec) + float(eval_sec), 3),
                    sample_count=int(existing.sample_count) + 1,
                    rms_ref=round((existing.rms_ref * old_w + rms_ref * new_w) / total_w, 5),
                    rms_p50=round((existing.rms_p50 * old_w + rms_p50 * new_w) / total_w, 5),
                    created_at=existing.created_at or now_iso,
                    updated_at=now_iso,
                    model=CAMPPLUS_FILENAME,
                )
            else:
                profile = OwnerVoiceprintProfile(
                    embedding=new_emb,
                    dim=int(new_emb.size),
                    speech_sec=round(float(eval_sec), 3),
                    sample_count=1,
                    rms_ref=rms_ref,
                    rms_p50=rms_p50,
                    created_at=now_iso,
                    updated_at=now_iso,
                    model=CAMPPLUS_FILENAME,
                )
            self._save_owner_voiceprint_locked(profile)
            if self.tse.voxlock_available() and eval_samples.size >= int(OWNER_ENROLL_MIN_SPEECH_SEC * GATE_SAMPLE_RATE):
                try:
                    ref_slice = _select_voxlock_ref_window(eval_samples, GATE_SAMPLE_RATE)
                    _write_wav_16k_mono_atomic_0600(self._owner_voxlock_ref_path, ref_slice, GATE_SAMPLE_RATE)
                    # Clear cached VoxLock denoiser so next call loads the fresh owner ref WAV
                    self.tse.unload()
                except Exception as exc:
                    logger.warning("Failed to write local owner VoxLock ref WAV: %s", exc)
            elif not append:
                # Overwriting owner with <3s speech (or without VoxLock): remove stale ref WAV
                # from any previous owner so TSE can never target an outdated voiceprint.
                try:
                    self._owner_voxlock_ref_path.unlink(missing_ok=True)
                except OSError as exc:
                    logger.warning("Failed to unlink stale owner VoxLock ref %s: %s", self._owner_voxlock_ref_path, exc)
                self.tse.unload()
            self._owner = profile

        with self._sessions_lock:
            self._sessions.clear()

        logger.info(
            "Enrolled persistent owner voiceprint (append=%s, dim=%d, speechSec=%.2f, samples=%d, rmsRef=%.4f)",
            append,
            profile.dim,
            profile.speech_sec,
            profile.sample_count,
            profile.rms_ref,
        )
        return self.owner_status()

    def delete_owner(self) -> dict[str, Any]:
        with self._owner_lock:
            try:
                self._owner_path.unlink(missing_ok=True)
            except OSError as exc:
                logger.warning("Failed to unlink owner voiceprint %s: %s", self._owner_path, exc)
            try:
                self._owner_voxlock_ref_path.unlink(missing_ok=True)
            except OSError as exc:
                logger.warning("Failed to unlink owner VoxLock ref %s: %s", self._owner_voxlock_ref_path, exc)
            self._owner = None
        self.tse.unload()
        with self._sessions_lock:
            self._sessions.clear()
        logger.info("Deleted persistent owner voiceprint, VoxLock ref WAV, and reset speaker sessions")
        return {
            "ok": True,
            "enrolled": False,
            "deleted": True,
        }

    def _resolve_speaker_model(self) -> Path | None:
        env_path = os.environ.get("AGY_PET_SPEAKER_MODEL", "").strip()
        if env_path:
            p = Path(env_path).expanduser()
            if p.is_file():
                return p
        cand = self.models_dir / CAMPPLUS_FILENAME
        if cand.is_file():
            return cand
        return None

    def vad_available(self) -> bool:
        return self.vad.is_available()

    def speaker_available(self) -> bool:
        return self._resolve_speaker_model() is not None

    def model_loaded(self) -> bool:
        replay_loaded = bool(
            self._replay_detector is not None
            and hasattr(self._replay_detector, "is_loaded")
            and self._replay_detector.is_loaded()
        )
        return (
            self.vad.is_loaded()
            or (self._extractor is not None)
            or self.tse.is_loaded()
            or replay_loaded
        )

    def _ensure_speaker_loaded_locked(self) -> bool:
        if self._extractor is not None:
            return True
        model_path = self._resolve_speaker_model()
        if model_path is None:
            return False

        t0 = time.perf_counter()
        try:
            import sherpa_onnx

            cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(
                model=str(model_path),
                num_threads=self._speaker_num_threads,
                debug=False,
                provider="cpu",
            )
            self._extractor = sherpa_onnx.SpeakerEmbeddingExtractor(cfg)
            self._loaded_speaker_path = str(model_path)
            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            logger.info(
                "Loaded speaker embedding model CAM++ from %s in %.1fms (cpu, threads=%d, dim=%d)",
                model_path,
                elapsed_ms,
                self._speaker_num_threads,
                getattr(self._extractor, "dim", 0),
            )
            return True
        except Exception as exc:
            logger.warning("Failed to load speaker model %s: %s", model_path, exc)
            self._extractor = None
            self._loaded_speaker_path = None
            return False

    def extract_embedding(self, samples_16k_f32: np.ndarray) -> np.ndarray | None:
        x = np.asarray(samples_16k_f32, dtype=np.float32)
        if x.ndim > 1:
            x = x.mean(axis=-1)
        x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
        if x.size == 0:
            return None

        with self._speaker_lock:
            if not self._ensure_speaker_loaded_locked():
                return None
            try:
                stream = self._extractor.create_stream()
                stream.accept_waveform(GATE_SAMPLE_RATE, x)
                stream.input_finished()
                if not self._extractor.is_ready(stream):
                    return None
                raw = np.asarray(self._extractor.compute(stream), dtype=np.float32)
                return _l2_normalize(raw)
            except Exception as exc:
                logger.warning("CAM++ embedding extraction failed: %s", exc)
                return None

    def _arm_idle_timer_locked(self, delay_sec: float) -> None:
        if self._idle_timer is not None:
            self._idle_timer.cancel()
            self._idle_timer = None
        if not self.model_loaded():
            return
        timer = threading.Timer(max(1.0, float(delay_sec)), self._on_idle_timeout)
        timer.daemon = True
        self._idle_timer = timer
        timer.start()

    def _touch_idle_timer_locked(self) -> None:
        self._last_used = time.monotonic()
        if not self.model_loaded():
            return
        # Reuse existing armed timer to avoid spawning/cancelling OS threads on every evaluate() stage.
        if self._idle_timer is None:
            self._arm_idle_timer_locked(float(self._idle_unload_sec))

    def _on_idle_timeout(self) -> None:
        cur_thread = threading.current_thread()
        with self._idle_lock:
            if self._idle_timer is not None and self._idle_timer is not cur_thread:
                return
            self._idle_timer = None
            if not self.model_loaded():
                return
            elapsed = time.monotonic() - self._last_used
            remaining = float(self._idle_unload_sec) - elapsed
            if remaining > 1.0:
                self._arm_idle_timer_locked(remaining)
                return
        logger.info(
            "SpeakerGate idle for >=%ds; unloading CPU VAD + CAM++ models",
            self._idle_unload_sec,
        )
        self.unload()

    def touch(self) -> dict[str, Any]:
        """Reset idle unload timer (synced with STT keepalive without force-loading)."""
        with self._idle_lock:
            if self.model_loaded():
                self._touch_idle_timer_locked()
            else:
                self._last_used = time.monotonic()
        return self.status()

    def unload(self) -> None:
        with self._idle_lock:
            if self._idle_timer is not None:
                self._idle_timer.cancel()
                self._idle_timer = None
        had_models = self.model_loaded()
        self.vad.unload()
        self.tse.unload()
        with self._replay_lock:
            det = self._replay_detector
        if det is not None and hasattr(det, "unload"):
            det.unload()
        with self._speaker_lock:
            self._extractor = None
            self._loaded_speaker_path = None
        if had_models:
            gc.collect()
            logger.info("Unloaded SpeakerGate VAD + CAM++ + TSE models cleanly")

    def _normalize_session_id(self, session_id: str | None) -> str:
        sid = (session_id or "").strip()
        return sid if sid else "default"

    def _get_or_create_session_locked(self, session_id: str, mode: str) -> SessionSpeakerLock:
        sess = self._sessions.get(session_id)
        if sess is not None:
            self._sessions.move_to_end(session_id)
            sess.mode = mode
            return sess
        sess = SessionSpeakerLock(session_id=session_id, mode=mode)
        self._sessions[session_id] = sess
        while len(self._sessions) > self._max_sessions:
            self._sessions.popitem(last=False)
        return sess

    def _check_guest_wake_replay_blocked(self, samples_16k_f32: np.ndarray) -> bool:
        """Non-blocking soft PA replay guard for guest wake candidates (optional replay_detector)."""
        with self._replay_lock:
            if not self._replay_detector_checked:
                self._replay_detector_checked = True
                try:
                    from replay_detector import ReplayDetector

                    self._replay_detector = ReplayDetector(models_dir=self.models_dir)
                except Exception:
                    self._replay_detector = None
            det = self._replay_detector
        if det is None:
            return False
        try:
            res = det.detect(samples_16k_f32, sample_rate=GATE_SAMPLE_RATE)
            return bool(
                res.replay_score >= GUEST_WAKE_REPLAY_REJECT_SCORE
                and res.confidence >= GUEST_WAKE_REPLAY_REJECT_CONF
            )
        except Exception as exc:
            logger.debug("Guest wake replay guard skipped due to error: %s", exc)
            return False

    def _try_overlap_slice(
        self,
        voiced_samples: np.ndarray,
        target_centroid: np.ndarray,
        mode: str,
    ) -> tuple[tuple[np.ndarray, float, float] | None, list[float]]:
        """1-second sliding-window CAM++ slicing returning ((kept_audio, re_score, re_thresh) | None, window_scores)."""
        x = np.asarray(voiced_samples, dtype=np.float32)
        n = x.size
        min_total = int(round(OVERLAP_SLICE_MIN_TOTAL_SEC * GATE_SAMPLE_RATE))
        win_len = int(round(OVERLAP_SLICE_WINDOW_SEC * GATE_SAMPLE_RATE))
        hop_len = int(round(OVERLAP_SLICE_HOP_SEC * GATE_SAMPLE_RATE))
        if n < min_total or n < win_len:
            return None, []

        starts = list(range(0, n - win_len + 1, hop_len))
        if not starts or starts[-1] + win_len < n:
            tail_start = max(0, n - win_len)
            if not starts or tail_start != starts[-1]:
                starts.append(tail_start)
        if len(starts) > OVERLAP_SLICE_MAX_WINDOWS:
            idxs = np.linspace(0, len(starts) - 1, OVERLAP_SLICE_MAX_WINDOWS, dtype=int)
            starts = [starts[int(i)] for i in idxs]

        win_thresh = max(0.28, threshold_for_duration(mode, OVERLAP_SLICE_WINDOW_SEC) - 0.04)
        kept_intervals: list[tuple[int, int]] = []
        window_scores: list[float] = []
        for s in starts:
            e = min(n, s + win_len)
            emb = self.extract_embedding(x[s:e])
            if emb is None or emb.shape != target_centroid.shape:
                continue
            sc = float(np.dot(emb, target_centroid))
            window_scores.append(sc)
            if sc >= win_thresh:
                kept_intervals.append((s, e))

        if not kept_intervals:
            return None, window_scores

        pad = int(round(OVERLAP_SLICE_PAD_SEC * GATE_SAMPLE_RATE))
        merged: list[list[int]] = []
        for s, e in kept_intervals:
            ps = max(0, s - pad)
            pe = min(n, e + pad)
            if merged and ps <= merged[-1][1]:
                merged[-1][1] = max(merged[-1][1], pe)
            else:
                merged.append([ps, pe])

        kept_audio = _concat_with_fade([x[s:e] for s, e in merged], GATE_SAMPLE_RATE)
        kept_sec = float(kept_audio.size) / float(GATE_SAMPLE_RATE)
        if kept_sec < OVERLAP_SLICE_MIN_KEPT_SEC:
            return None, window_scores

        re_emb = self.extract_embedding(kept_audio)
        if re_emb is None or re_emb.shape != target_centroid.shape:
            return None, window_scores
        re_thresh = threshold_for_duration(mode, kept_sec)
        re_score = float(np.dot(re_emb, target_centroid))
        if re_score < re_thresh:
            return None, window_scores
        return (kept_audio, re_score, re_thresh), window_scores

    def promote_pending_guest(
        self,
        session_id: str,
        *,
        candidate_emb: np.ndarray | None = None,
    ) -> dict[str, Any]:
        """Promote a verified guest-wake candidate embedding into an active 30s guest window."""
        sid = self._normalize_session_id(session_id)
        now = time.monotonic()
        explicit_emb = _l2_normalize(candidate_emb) if candidate_emb is not None else None
        with self._sessions_lock:
            sess = self._sessions.get(sid)
            if explicit_emb is not None:
                if sess is None:
                    sess = self._get_or_create_session_locked(sid, "balanced")
                sess.guest_centroid = explicit_emb.copy()
                sess.guest_expires_at = now + GUEST_SESSION_TTL_SEC
                if sess.pending_guest_emb is not None and (
                    sess.pending_guest_emb.shape == explicit_emb.shape
                    and np.allclose(sess.pending_guest_emb, explicit_emb)
                ):
                    sess.pending_guest_emb = None
                    sess.pending_guest_at = 0.0
                sess.rejected_streak = 0
                sess.updated_at = now
            else:
                if (
                    sess is None
                    or sess.pending_guest_emb is None
                    or (now - sess.pending_guest_at) > PENDING_GUEST_TTL_SEC
                ):
                    if sess is not None:
                        sess.pending_guest_emb = None
                        sess.pending_guest_at = 0.0
                    return {"promoted": False, "lockState": "locked", "lockSource": "owner"}
                sess.guest_centroid = sess.pending_guest_emb.copy()
                sess.guest_expires_at = now + GUEST_SESSION_TTL_SEC
                sess.pending_guest_emb = None
                sess.pending_guest_at = 0.0
                sess.rejected_streak = 0
                sess.updated_at = now
        logger.info("Promoted temporary guest window for session=%s (ttl=%.0fs)", sid, GUEST_SESSION_TTL_SEC)
        return {
            "promoted": True,
            "lockState": "guest_active",
            "lockSource": "guest_window",
            "guestExpiresInSec": GUEST_SESSION_TTL_SEC,
        }

    def clear_pending_guest(
        self,
        session_id: str,
        *,
        candidate_emb: np.ndarray | None = None,
    ) -> None:
        sid = self._normalize_session_id(session_id)
        with self._sessions_lock:
            sess = self._sessions.get(sid)
            if sess is None:
                return
            if candidate_emb is not None and sess.pending_guest_emb is not None:
                if (
                    sess.pending_guest_emb.shape != candidate_emb.shape
                    or not np.allclose(sess.pending_guest_emb, candidate_emb)
                ):
                    return
            sess.pending_guest_emb = None
            sess.pending_guest_at = 0.0

    def status(self, session_id: str = "") -> dict[str, Any]:
        sid = self._normalize_session_id(session_id)
        vad_avail = self.vad_available()
        spk_avail = self.speaker_available()
        owner = self._get_owner_snapshot()
        owner_enrolled = owner is not None
        owner_speech_sec = round(float(owner.speech_sec), 3) if owner is not None else 0.0
        now = time.monotonic()
        with self._sessions_lock:
            sess = self._sessions.get(sid)
            if owner is not None:
                if sess is not None and sess.has_active_guest(now):
                    lock_state = "guest_active"
                    lock_source = "guest_window"
                else:
                    if sess is not None and sess.guest_centroid is not None:
                        sess.guest_centroid = None
                        sess.guest_expires_at = 0.0
                    lock_state = "locked"
                    lock_source = "owner"
                enrolled_sec = owner_speech_sec
                rejected_streak = sess.rejected_streak if sess is not None else 0
                mode = sess.mode if sess is not None else "balanced"
            elif sess is not None:
                lock_state = sess.state
                enrolled_sec = round(sess.enrolled_speech_sec, 3)
                rejected_streak = sess.rejected_streak
                mode = sess.mode
                lock_source = "session" if sess.state != "unlocked" else "none"
            else:
                lock_state = "unlocked"
                enrolled_sec = 0.0
                rejected_streak = 0
                mode = "balanced"
                lock_source = "none"
        return {
            "ok": True,
            "available": bool(vad_avail or spk_avail),
            "vadAvailable": vad_avail,
            "speakerAvailable": spk_avail,
            "vadBackend": self.vad.backend_name() if vad_avail else "none",
            "speakerBackend": "campplus" if spk_avail else "none",
            "modelLoaded": self.model_loaded(),
            "sessionId": sid,
            "lockState": lock_state,
            "enrolledSpeechSec": enrolled_sec,
            "rejectedStreak": rejected_streak,
            "mode": mode,
            "ownerEnrolled": owner_enrolled,
            "ownerSpeechSec": owner_speech_sec,
            "lockSource": lock_source,
        }

    def reset(self, session_id: str = "", reason: str = "") -> dict[str, Any]:
        raw_sid = (session_id or "").strip()
        with self._sessions_lock:
            if not raw_sid:
                self._sessions.clear()
                logger.info("Reset all speaker lock sessions (reason=%s)", reason or "unspecified")
            else:
                sess = self._sessions.pop(raw_sid, None)
                if sess is not None:
                    sess.reset()
                logger.info(
                    "Reset speaker lock session=%s (reason=%s)",
                    raw_sid,
                    reason or "unspecified",
                )
        owner = self._get_owner_snapshot()
        return {
            "ok": True,
            "sessionId": raw_sid,
            "lockState": "locked" if owner is not None else "unlocked",
            "reset": True,
        }

    def _detect_multi_speaker(self, speech_samples: np.ndarray) -> tuple[bool, int]:
        """Detect whether a chat clip contains >=2 distinct speakers via CPU CAM++ window embeddings."""
        x = np.asarray(speech_samples, dtype=np.float32).reshape(-1)
        win_len = int(round(MULTI_SPEAKER_WINDOW_SEC * GATE_SAMPLE_RATE))
        min_len = int(round(MULTI_SPEAKER_MIN_SPEECH_SEC * GATE_SAMPLE_RATE))
        if x.size < min_len or win_len <= 0 or not self.speaker_available():
            return False, 1

        max_possible = max(2, x.size // win_len)
        n_windows = min(MULTI_SPEAKER_MAX_WINDOWS, max_possible)
        if n_windows < 2:
            return False, 1

        max_start = x.size - win_len
        starts = [
            int(round(i * max_start / float(n_windows - 1)))
            for i in range(n_windows)
        ]

        embeddings: list[np.ndarray] = []
        for st in starts:
            seg = x[st : st + win_len]
            if seg.size < win_len:
                continue
            rms = float(np.sqrt(np.mean(seg * seg) + 1e-12))
            if rms < MULTI_SPEAKER_MIN_WINDOW_RMS:
                continue
            emb = self.extract_embedding(seg)
            if emb is not None:
                embeddings.append(emb)

        if len(embeddings) < 2:
            return False, 1

        min_sim = 1.0
        for i in range(len(embeddings)):
            for j in range(i + 1, len(embeddings)):
                sim = float(np.dot(embeddings[i], embeddings[j]))
                if sim < min_sim:
                    min_sim = sim

        if min_sim >= MULTI_SPEAKER_SIM_THRESHOLD:
            return False, 1

        clusters: list[np.ndarray] = []
        for emb in embeddings:
            matched = False
            for idx, center in enumerate(clusters):
                if float(np.dot(emb, center)) >= MULTI_SPEAKER_SIM_THRESHOLD:
                    merged = _l2_normalize(center + emb)
                    if merged is not None:
                        clusters[idx] = merged
                    matched = True
                    break
            if not matched:
                clusters.append(emb)
        return True, max(2, len(clusters))

    def evaluate(
        self,
        samples_16k_f32: np.ndarray,
        *,
        session_id: str = "",
        mode: str = "balanced",
        allow_enroll: bool = True,
        neural_vad: bool = True,
        speaker_lock: bool = True,
        guest_bypass: bool = False,
        allow_guest_wake: bool = False,
        allow_tse: bool = False,
        source: str = "",
    ) -> SpeakerGateResult:
        norm_source = (source or "").strip().lower()
        t0 = time.perf_counter()

        sid = self._normalize_session_id(session_id)
        norm_mode = normalize_lock_mode(mode)
        vad_avail = self.vad_available()
        spk_avail = self.speaker_available()
        available = bool(vad_avail or spk_avail)
        owner = self._get_owner_snapshot()
        owner_enrolled = owner is not None
        owner_speech_sec = float(owner.speech_sec) if owner is not None else 0.0

        x = np.asarray(samples_16k_f32, dtype=np.float32)
        if x.ndim > 1:
            x = x.mean(axis=-1)
        x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
        total_sec = float(x.size) / float(GATE_SAMPLE_RATE)

        def _snapshot_session() -> tuple[str, float, int, str]:
            now = time.monotonic()
            with self._sessions_lock:
                s = self._sessions.get(sid)
                rej = s.rejected_streak if s is not None else 0
                if guest_bypass:
                    enrolled_s = owner_speech_sec if owner_enrolled else (s.enrolled_speech_sec if s is not None else 0.0)
                    return "guest_bypass", enrolled_s, rej, "guest"
                if owner_enrolled:
                    if s is not None and s.has_active_guest(now):
                        return "guest_active", owner_speech_sec, rej, "guest_window"
                    return "locked", owner_speech_sec, rej, "owner"
                if s is None:
                    return "unlocked", 0.0, 0, "none"
                src = "session" if s.state != "unlocked" else "none"
                return s.state, s.enrolled_speech_sec, s.rejected_streak, src

        # Stage 1: Neural VAD (always runs when enabled, even under guest_bypass)
        vad_applied = False
        speaker_eval_samples = x
        speaker_eval_sec = total_sec
        asr_samples: np.ndarray | None = None
        near_field_cropped = False
        if neural_vad and vad_avail:
            vad_res = self.vad.extract_speech(x)
            vad_applied = vad_res.backend != "none"
            has_speech = vad_res.has_speech
            speech_samples = vad_res.speech_samples
            speech_sec = vad_res.speech_sec
            speech_ratio = vad_res.speech_ratio
            segments_count = vad_res.segments_count
            near_field_cropped = bool(vad_res.near_field_cropped)
            if vad_res.dominant_samples is not None and vad_res.dominant_samples.size > 0:
                speaker_eval_samples = vad_res.dominant_samples
                speaker_eval_sec = vad_res.dominant_speech_sec
            else:
                speaker_eval_samples = speech_samples
                speaker_eval_sec = speech_sec
            if vad_applied and has_speech:
                if vad_res.asr_samples is not None and vad_res.asr_samples.size > 0:
                    asr_samples = vad_res.asr_samples
                elif vad_res.dominant_samples is not None and vad_res.dominant_samples.size > 0:
                    asr_samples = vad_res.dominant_samples

            with self._idle_lock:
                self._touch_idle_timer_locked()

            if vad_applied and not has_speech:
                lock_state, enrolled_sec, rejected_streak, lock_source = _snapshot_session()
                latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
                return SpeakerGateResult(
                    available=available,
                    vad_available=vad_avail,
                    speaker_available=spk_avail,
                    vad_applied=True,
                    has_speech=False,
                    speech_samples=np.zeros(0, dtype=np.float32),
                    speech_sec=0.0,
                    total_sec=total_sec,
                    speech_ratio=0.0,
                    segments_count=0,
                    allowed=False,
                    filtered=True,
                    filter_reason="non_speech",
                    speaker_score=None,
                    threshold=None,
                    session_id=sid,
                    lock_state=lock_state,
                    enrolled_speech_sec=enrolled_sec,
                    rejected_streak=rejected_streak,
                    mode=norm_mode,
                    latency_ms=latency_ms,
                    owner_enrolled=owner_enrolled,
                    owner_speech_sec=owner_speech_sec,
                    lock_source=lock_source,
                )
        else:
            # Either neural_vad was disabled or VAD model is missing on disk.
            if speaker_lock and not guest_bypass and spk_avail and x.size > 0:
                trimmed, _, energy_speech = trim_silence_pcm(x, GATE_SAMPLE_RATE)
                if energy_speech and trimmed.size > 0:
                    speech_samples = trimmed
                    speech_sec = float(trimmed.size) / float(GATE_SAMPLE_RATE)
                    speech_ratio = min(1.0, speech_sec / total_sec) if total_sec > 0.0 else 0.0
                    has_speech = True
                    segments_count = 1
                else:
                    speech_samples = np.zeros(0, dtype=np.float32)
                    speech_sec = 0.0
                    speech_ratio = 0.0
                    has_speech = False
                    segments_count = 0
            else:
                speech_samples = x
                speech_sec = total_sec
                speech_ratio = 1.0 if total_sec > 0.0 else 0.0
                has_speech = total_sec > 0.0
                segments_count = 1 if has_speech else 0
            speaker_eval_samples = speech_samples
            speaker_eval_sec = speech_sec

        # Stage 2a: Guest bypass — Neural VAD ran above, now bypass speaker identity verification
        if guest_bypass:
            multi_spk = False
            distinct_spk = 1
            if (
                norm_source == "chat"
                and has_speech
                and speech_sec >= MULTI_SPEAKER_MIN_SPEECH_SEC
                and spk_avail
            ):
                multi_spk, distinct_spk = self._detect_multi_speaker(speech_samples)
            _, enrolled_sec, rejected_streak, _ = _snapshot_session()
            latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
            return SpeakerGateResult(
                available=available,
                vad_available=vad_avail,
                speaker_available=spk_avail,
                vad_applied=vad_applied,
                has_speech=has_speech,
                speech_samples=speech_samples,
                speech_sec=speech_sec,
                total_sec=total_sec,
                speech_ratio=speech_ratio,
                segments_count=segments_count,
                allowed=True,
                filtered=False,
                filter_reason="",
                speaker_score=None,
                threshold=None,
                session_id=sid,
                lock_state="guest_bypass",
                enrolled_speech_sec=enrolled_sec,
                rejected_streak=rejected_streak,
                mode=norm_mode,
                latency_ms=latency_ms,
                owner_enrolled=owner_enrolled,
                owner_speech_sec=owner_speech_sec,
                lock_source="guest",
                asr_samples=asr_samples,
                near_field_cropped=near_field_cropped,
                multi_speaker_detected=multi_spk,
                distinct_speakers=distinct_spk,
            )

        # Stage 2b: Speaker lock disabled or CAM++ unavailable or empty speech
        if not speaker_lock or not spk_avail or not has_speech:
            lock_state, enrolled_sec, rejected_streak, lock_source = _snapshot_session()
            if not speaker_lock and not owner_enrolled:
                lock_source = "none"
            latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
            if speaker_lock and spk_avail and not has_speech:
                return SpeakerGateResult(
                    available=available,
                    vad_available=vad_avail,
                    speaker_available=spk_avail,
                    vad_applied=vad_applied,
                    has_speech=False,
                    speech_samples=np.zeros(0, dtype=np.float32),
                    speech_sec=0.0,
                    total_sec=total_sec,
                    speech_ratio=0.0,
                    segments_count=0,
                    allowed=False,
                    filtered=True,
                    filter_reason="non_speech",
                    speaker_score=None,
                    threshold=None,
                    session_id=sid,
                    lock_state=lock_state,
                    enrolled_speech_sec=enrolled_sec,
                    rejected_streak=rejected_streak,
                    mode=norm_mode,
                    latency_ms=latency_ms,
                    owner_enrolled=owner_enrolled,
                    owner_speech_sec=owner_speech_sec,
                    lock_source=lock_source,
                )
            multi_spk = False
            distinct_spk = 1
            if (
                norm_source == "chat"
                and has_speech
                and speech_sec >= MULTI_SPEAKER_MIN_SPEECH_SEC
                and spk_avail
            ):
                multi_spk, distinct_spk = self._detect_multi_speaker(speech_samples)
            return SpeakerGateResult(
                available=available,
                vad_available=vad_avail,
                speaker_available=spk_avail,
                vad_applied=vad_applied,
                has_speech=has_speech,
                speech_samples=speech_samples,
                speech_sec=speech_sec,
                total_sec=total_sec,
                speech_ratio=speech_ratio,
                segments_count=segments_count,
                allowed=True,
                filtered=False,
                filter_reason="",
                speaker_score=None,
                threshold=None,
                session_id=sid,
                lock_state=lock_state,
                enrolled_speech_sec=enrolled_sec,
                rejected_streak=rejected_streak,
                mode=norm_mode,
                latency_ms=latency_ms,
                owner_enrolled=owner_enrolled,
                owner_speech_sec=owner_speech_sec,
                lock_source=lock_source,
                asr_samples=asr_samples,
                near_field_cropped=near_field_cropped,
                multi_speaker_detected=multi_spk,
                distinct_speakers=distinct_spk,
            )

        # Stage 2c: Persistent Owner Voiceprint verification (locked from t=0s, read-only centroid)
        # Supports: (1) clean owner check (0ms overhead), (2) 1s overlap slicing,
        # (3) L2-only gray-zone gated VoxLock TSE, (4) active 30s guest window, (5) guest wake candidate.
        if owner is not None:
            allowed = True
            filtered = False
            filter_reason = ""
            speaker_score: float | None = None
            threshold: float | None = None
            lock_state_out = "locked"
            lock_source_out = "owner"
            guest_wake_candidate = False
            pending_guest_emb_out: np.ndarray | None = None
            overlap_sliced = False
            tse_applied = False
            tse_backend = ""
            tse_latency_ms = 0
            out_speech_samples = speech_samples

            emb: np.ndarray | None = None
            if speaker_eval_sec >= VERIFY_MIN_SPEECH_SEC:
                emb = self.extract_embedding(speaker_eval_samples)
                with self._idle_lock:
                    self._touch_idle_timer_locked()

            if speaker_eval_sec < VERIFY_MIN_SPEECH_SEC:
                # Fail closed whenever owner voiceprint lock is active: never let unverified
                # <0.35s bursts/coughs bypass CAM++ into ASR or barge-in.
                allowed = False
                filtered = True
                filter_reason = "too_short_unverified"
                with self._sessions_lock:
                    sess = self._get_or_create_session_locked(sid, norm_mode)
                    sess.state = "locked"
                    rejected_streak = sess.rejected_streak
            elif emb is None or emb.shape != owner.embedding.shape:
                allowed = False
                filtered = True
                filter_reason = "embedding_unavailable"
                with self._sessions_lock:
                    sess = self._get_or_create_session_locked(sid, norm_mode)
                    sess.state = "locked"
                    rejected_streak = sess.rejected_streak
            else:
                threshold = threshold_for_duration(norm_mode, speaker_eval_sec)
                raw_score = float(np.dot(emb, owner.embedding))
                speaker_score = raw_score
                utt_rms = (
                    float(np.sqrt(np.mean(speaker_eval_samples * speaker_eval_samples)))
                    if speaker_eval_samples.size > 0
                    else 0.0
                )
                near_field_reject = (
                    owner.rms_ref >= OWNER_NEAR_FIELD_MIN_REF_RMS
                    and utt_rms < OWNER_NEAR_FIELD_MIN_RATIO * owner.rms_ref
                    and raw_score < threshold + OWNER_NEAR_FIELD_SCORE_MARGIN
                )
                owner_passed = (raw_score >= threshold) and (not near_field_reject)

                # Step 2: 1-second sliding-window analysis & overlap slicing (skipped on clean owner speech!)
                voiced_sec = float(speech_samples.size) / float(GATE_SAMPLE_RATE)
                window_scores: list[float] = []
                should_try_slice = voiced_sec >= OVERLAP_SLICE_MIN_TOTAL_SEC and (
                    (not owner_passed)
                    or (
                        voiced_sec >= OVERLAP_SLICE_BORDERLINE_MIN_SEC
                        and raw_score < threshold + OVERLAP_SLICE_BORDERLINE_MARGIN
                    )
                )
                if should_try_slice:
                    sliced, window_scores = self._try_overlap_slice(speech_samples, owner.embedding, norm_mode)
                    with self._idle_lock:
                        self._touch_idle_timer_locked()
                    if sliced is not None:
                        kept_audio, re_score, re_thresh = sliced
                        kept_rms = (
                            float(np.sqrt(np.mean(kept_audio * kept_audio)))
                            if kept_audio.size > 0
                            else 0.0
                        )
                        kept_near_field_reject = (
                            owner.rms_ref >= OWNER_NEAR_FIELD_MIN_REF_RMS
                            and kept_rms < OWNER_NEAR_FIELD_MIN_RATIO * owner.rms_ref
                            and re_score < re_thresh + OWNER_NEAR_FIELD_SCORE_MARGIN
                        )
                        if not kept_near_field_reject:
                            if not owner_passed:
                                owner_passed = True
                                overlap_sliced = True
                                out_speech_samples = kept_audio
                                speaker_score = re_score
                                threshold = re_thresh
                            elif kept_audio.size < int(speech_samples.size * 0.92) and re_score > speaker_score:
                                overlap_sliced = True
                                out_speech_samples = kept_audio
                                speaker_score = re_score
                                threshold = re_thresh

                # Step 3: Strict L2-only gray-zone gated VoxLock TSE for simultaneous overlap
                need_tse_check = (not owner_passed) or (
                    owner_passed
                    and not overlap_sliced
                    and raw_score < threshold + TSE_BORDERLINE_MARGIN
                )
                if (
                    allow_tse
                    and need_tse_check
                    and self.tse.voxlock_available()
                    and self._owner_voxlock_ref_path.is_file()
                    and should_trigger_tse(
                        raw_score,
                        threshold,
                        window_scores,
                        voiced_sec,
                        min_owner_floor=TSE_GATE_MIN_OWNER_FLOOR,
                    )
                ):
                    def _score_against_owner(audio_f32: np.ndarray) -> float | None:
                        e_post = self.extract_embedding(audio_f32)
                        if e_post is None or e_post.shape != owner.embedding.shape:
                            return None
                        return float(np.dot(e_post, owner.embedding))

                    tse_input = speech_samples if speech_samples.size > 0 else x
                    tse_res = self.tse.extract(
                        tse_input,
                        owner_wav_path=self._owner_voxlock_ref_path,
                        owner_embedding=owner.embedding,
                        owner_score=raw_score,
                        threshold=threshold,
                        window_scores=window_scores,
                        force=True,
                        score_fn=_score_against_owner,
                        require_score_gain=True,
                    )
                    with self._idle_lock:
                        self._touch_idle_timer_locked()
                    if tse_res.applied and tse_res.audio.size > 0:
                        post_score = (
                            tse_res.output_score
                            if tse_res.output_score is not None
                            else _score_against_owner(tse_res.audio)
                        )
                        post_sec = float(tse_res.audio.size) / float(GATE_SAMPLE_RATE)
                        post_thresh = threshold_for_duration(norm_mode, post_sec)
                        post_rms = (
                            float(np.sqrt(np.mean(tse_res.audio * tse_res.audio)))
                            if tse_res.audio.size > 0
                            else 0.0
                        )
                        post_near_field_reject = (
                            owner.rms_ref >= OWNER_NEAR_FIELD_MIN_REF_RMS
                            and post_rms < OWNER_NEAR_FIELD_MIN_RATIO * owner.rms_ref
                            and post_score is not None
                            and post_score < post_thresh + OWNER_NEAR_FIELD_SCORE_MARGIN
                        )
                        if (
                            post_score is not None
                            and post_score >= post_thresh
                            and post_score > raw_score
                            and not post_near_field_reject
                        ):
                            owner_passed = True
                            overlap_sliced = False
                            tse_applied = True
                            tse_backend = tse_res.backend
                            tse_latency_ms = int(tse_res.latency_ms)
                            out_speech_samples = tse_res.audio
                            speaker_score = float(post_score)
                            threshold = post_thresh
                            logger.info(
                                "Gated VoxLock L3 TSE rescued overlap (session=%s, raw=%.3f -> post=%.3f, thr=%.3f, %dms)",
                                sid,
                                raw_score,
                                post_score,
                                post_thresh,
                                tse_latency_ms,
                            )

                now = time.monotonic()
                if owner_passed:
                    # Owner ALWAYS passes and is never locked out by any active guest window.
                    with self._sessions_lock:
                        sess = self._get_or_create_session_locked(sid, norm_mode)
                        sess.state = "locked"
                        sess.rejected_streak = 0
                        sess.pending_guest_emb = None
                        sess.pending_guest_at = 0.0
                        sess.updated_at = now
                        rejected_streak = sess.rejected_streak
                    allowed = True
                    filtered = False
                    filter_reason = ""
                    lock_state_out = "locked"
                    lock_source_out = "owner"
                else:
                    # Owner check failed: check active non-expired temporary guest window
                    guest_matched = False
                    guest_score: float | None = None
                    with self._sessions_lock:
                        sess = self._get_or_create_session_locked(sid, norm_mode)
                        sess.state = "locked"
                        if sess.has_active_guest(now) and sess.guest_centroid is not None and sess.guest_centroid.shape == emb.shape:
                            guest_score = float(np.dot(emb, sess.guest_centroid))
                            if guest_score >= threshold:
                                guest_matched = True
                                sess.guest_expires_at = now + GUEST_SESSION_TTL_SEC
                                sess.rejected_streak = 0
                                sess.pending_guest_emb = None
                                sess.pending_guest_at = 0.0
                                sess.updated_at = now
                        elif sess.guest_centroid is not None and now >= sess.guest_expires_at:
                            sess.guest_centroid = None
                            sess.guest_expires_at = 0.0
                        rejected_streak = sess.rejected_streak

                    if guest_matched:
                        allowed = True
                        filtered = False
                        filter_reason = ""
                        speaker_score = guest_score
                        lock_state_out = "guest_active"
                        lock_source_out = "guest_window"
                    else:
                        # Neither owner nor active guest matched; check if eligible as guest wake candidate
                        can_candidate = False
                        if allow_guest_wake:
                            near_field_ok = (
                                owner.rms_ref < OWNER_NEAR_FIELD_MIN_REF_RMS
                                or utt_rms >= GUEST_WAKE_NEAR_FIELD_RATIO * owner.rms_ref
                            )
                            if near_field_ok and not self._check_guest_wake_replay_blocked(speaker_eval_samples):
                                can_candidate = True
                        with self._sessions_lock:
                            sess = self._get_or_create_session_locked(sid, norm_mode)
                            sess.state = "locked"
                            sess.rejected_streak += 1
                            sess.updated_at = now
                            if can_candidate:
                                sess.pending_guest_emb = emb.copy()
                                sess.pending_guest_at = now
                                pending_guest_emb_out = emb.copy()
                                guest_wake_candidate = True
                            else:
                                sess.pending_guest_emb = None
                                sess.pending_guest_at = 0.0
                            rejected_streak = sess.rejected_streak
                        allowed = False
                        filtered = True
                        filter_reason = "speaker_mismatch"
                        lock_state_out = "locked"
                        lock_source_out = "owner"

            latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
            out_speech_sec = (
                float(out_speech_samples.size) / float(GATE_SAMPLE_RATE)
                if (overlap_sliced or tse_applied)
                else speech_sec
            )
            return SpeakerGateResult(
                available=available,
                vad_available=vad_avail,
                speaker_available=spk_avail,
                vad_applied=vad_applied,
                has_speech=has_speech,
                speech_samples=out_speech_samples,
                speech_sec=out_speech_sec,
                total_sec=total_sec,
                speech_ratio=speech_ratio,
                segments_count=segments_count,
                allowed=allowed,
                filtered=filtered,
                filter_reason=filter_reason,
                speaker_score=speaker_score,
                threshold=threshold,
                session_id=sid,
                lock_state=lock_state_out,
                enrolled_speech_sec=owner_speech_sec,
                rejected_streak=rejected_streak,
                mode=norm_mode,
                latency_ms=latency_ms,
                owner_enrolled=True,
                owner_speech_sec=owner_speech_sec,
                lock_source=lock_source_out,
                guest_wake_candidate=guest_wake_candidate,
                pending_guest_emb=pending_guest_emb_out,
                overlap_sliced=overlap_sliced,
                tse_applied=tse_applied,
                tse_backend=tse_backend,
                tse_latency_ms=tse_latency_ms,
                asr_samples=asr_samples,
                near_field_cropped=near_field_cropped,
            )

        # Stage 2d: Dynamic first-speaker session lock (when no owner voiceprint is enrolled)
        # Peek current session state to decide whether we need an embedding
        with self._sessions_lock:
            existing = self._sessions.get(sid)
            cur_state = existing.state if existing is not None else "unlocked"
            cur_has_centroid = existing is not None and existing.centroid is not None

        clean_enroll_ok = False
        need_embedding = False
        if cur_state in ("unlocked", "probing") or not cur_has_centroid:
            if (
                allow_enroll
                and speaker_eval_sec >= ENROLL_MIN_SPEECH_SEC
                and speech_ratio >= ENROLL_MIN_SPEECH_RATIO
            ):
                clean_enroll_ok = _is_clean_enroll_audio(
                    speaker_eval_samples, x, require_near_field_snr=False
                )
                if clean_enroll_ok:
                    need_embedding = True
        else:
            if speaker_eval_sec >= VERIFY_MIN_SPEECH_SEC:
                need_embedding = True

        emb = None
        if need_embedding:
            emb = self.extract_embedding(speaker_eval_samples)
            with self._idle_lock:
                self._touch_idle_timer_locked()

        allowed = True
        filtered = False
        filter_reason = ""
        speaker_score = None
        threshold = None
        overlap_sliced = False
        out_speech_samples = speech_samples

        # Check if locked dynamic session qualifies for overlap slicing before holding sessions_lock during inference
        locked_centroid_snap: np.ndarray | None = None
        with self._sessions_lock:
            existing_s = self._sessions.get(sid)
            if existing_s is not None and existing_s.state == "locked" and existing_s.centroid is not None:
                locked_centroid_snap = existing_s.centroid.copy()

        sliced_dyn_result: tuple[np.ndarray, float, float] | None = None
        if locked_centroid_snap is not None and emb is not None and speaker_eval_sec >= VERIFY_MIN_SPEECH_SEC:
            pre_thresh = threshold_for_duration(norm_mode, speaker_eval_sec)
            pre_score = float(np.dot(emb, locked_centroid_snap))
            voiced_sec = float(speech_samples.size) / float(GATE_SAMPLE_RATE)
            if voiced_sec >= OVERLAP_SLICE_MIN_TOTAL_SEC and (
                pre_score < pre_thresh
                or (
                    voiced_sec >= OVERLAP_SLICE_BORDERLINE_MIN_SEC
                    and pre_score < pre_thresh + OVERLAP_SLICE_BORDERLINE_MARGIN
                )
            ):
                sliced_dyn_result, _ = self._try_overlap_slice(speech_samples, locked_centroid_snap, norm_mode)
                with self._idle_lock:
                    self._touch_idle_timer_locked()

        with self._sessions_lock:
            sess = self._get_or_create_session_locked(sid, norm_mode)

            if sess.state in ("unlocked", "probing") or sess.centroid is None:
                if allow_enroll:
                    if (
                        speaker_eval_sec >= ENROLL_MIN_SPEECH_SEC
                        and speech_ratio >= ENROLL_MIN_SPEECH_RATIO
                        and clean_enroll_ok
                    ):
                        if emb is not None:
                            sess.enroll_initial(emb, speaker_eval_sec)
                            speaker_score = 1.0
                            threshold = threshold_for_duration(norm_mode, speaker_eval_sec)
                        else:
                            sess.state = "probing"
                    else:
                        sess.state = "probing"
                # Always pass-through while unlocked/probing/enrolling
                allowed = True
                filtered = False
                filter_reason = ""
            else:
                # State is provisional or locked — fail closed on unverified short bursts or missing embeddings.
                if speaker_eval_sec < VERIFY_MIN_SPEECH_SEC:
                    allowed = False
                    filtered = True
                    filter_reason = "too_short_unverified"
                elif emb is None or emb.shape != sess.centroid.shape:
                    allowed = False
                    filtered = True
                    filter_reason = "embedding_unavailable"
                else:
                    base_threshold = threshold_for_duration(norm_mode, speaker_eval_sec)
                    if sess.state == "provisional":
                        threshold = max(PROVISIONAL_THRESHOLD_FLOOR, base_threshold - PROVISIONAL_THRESHOLD_RELAX)
                    else:
                        threshold = base_threshold
                    speaker_score = float(np.dot(emb, sess.centroid))
                    if speaker_score < threshold:
                        if sess.state == "locked" and sliced_dyn_result is not None:
                            kept_audio, re_score, re_thresh = sliced_dyn_result
                            sess.rejected_streak = 0
                            sess.updated_at = time.monotonic()
                            allowed = True
                            filtered = False
                            filter_reason = ""
                            overlap_sliced = True
                            out_speech_samples = kept_audio
                            speaker_score = re_score
                            threshold = re_thresh
                        else:
                            sess.rejected_streak += 1
                            sess.updated_at = time.monotonic()
                            # Anti-self-lockout guard: only allow replacing a provisional centroid
                            # after PROVISIONAL_AUTO_RESET_STREAK (4) consecutive rejections AND
                            # when the current utterance passes strict near-field speech quality/SNR,
                            # preventing TV or far-field bystanders from hijacking the session.
                            if (
                                sess.state == "provisional"
                                and allow_enroll
                                and sess.rejected_streak >= PROVISIONAL_AUTO_RESET_STREAK
                                and speaker_eval_sec >= ENROLL_MIN_SPEECH_SEC
                                and _is_clean_enroll_audio(
                                    speaker_eval_samples, x, require_near_field_snr=True
                                )
                            ):
                                logger.info(
                                    "Provisional centroid rejected %d times (score=%.3f < %.3f); re-enrolling session=%s (%.2fs)",
                                    sess.rejected_streak,
                                    speaker_score,
                                    threshold,
                                    sid,
                                    speaker_eval_sec,
                                )
                                sess.enroll_initial(emb, speaker_eval_sec)
                                speaker_score = 1.0
                                allowed = True
                                filtered = False
                                filter_reason = ""
                            else:
                                allowed = False
                                filtered = True
                                filter_reason = "speaker_mismatch"
                    else:
                        sess.rejected_streak = 0
                        sess.updated_at = time.monotonic()
                        if sess.state == "locked" and sliced_dyn_result is not None:
                            kept_audio, re_score, re_thresh = sliced_dyn_result
                            if kept_audio.size < int(speech_samples.size * 0.92) and re_score > speaker_score:
                                overlap_sliced = True
                                out_speech_samples = kept_audio
                                speaker_score = re_score
                                threshold = re_thresh
                        if not overlap_sliced:
                            sess.maybe_refine(emb, speaker_eval_sec, speaker_score, allow_enroll=allow_enroll)
                        allowed = True
                        filtered = False
                        filter_reason = ""

            lock_state = sess.state
            enrolled_sec = sess.enrolled_speech_sec
            rejected_streak = sess.rejected_streak

        latency_ms = int(round((time.perf_counter() - t0) * 1000.0))
        out_speech_sec = float(out_speech_samples.size) / float(GATE_SAMPLE_RATE) if overlap_sliced else speech_sec
        return SpeakerGateResult(
            available=available,
            vad_available=vad_avail,
            speaker_available=spk_avail,
            vad_applied=vad_applied,
            has_speech=has_speech,
            speech_samples=out_speech_samples,
            speech_sec=out_speech_sec,
            total_sec=total_sec,
            speech_ratio=speech_ratio,
            segments_count=segments_count,
            allowed=allowed,
            filtered=filtered,
            filter_reason=filter_reason,
            speaker_score=speaker_score,
            threshold=threshold,
            session_id=sid,
            lock_state=lock_state,
            enrolled_speech_sec=enrolled_sec,
            rejected_streak=rejected_streak,
            mode=norm_mode,
            latency_ms=latency_ms,
            owner_enrolled=False,
            owner_speech_sec=0.0,
            lock_source="session",
            overlap_sliced=overlap_sliced,
            asr_samples=asr_samples,
            near_field_cropped=near_field_cropped,
        )
