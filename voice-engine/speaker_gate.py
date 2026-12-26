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
import logging
import os
import threading
import time
from collections import OrderedDict
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import numpy as np

from stt import STT_SAMPLE_RATE, _resolve_default_stt_idle_unload_sec, trim_silence_pcm

logger = logging.getLogger("agy-pet.voice-engine.speaker_gate")

GATE_SAMPLE_RATE = STT_SAMPLE_RATE  # 16000 Hz
MAX_SESSIONS = 16

TEN_VAD_FILENAME = "ten-vad.onnx"
SILERO_VAD_FILENAME = "silero_vad.onnx"
CAMPPLUS_FILENAME = "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"

# Enrollment & verification parameters
# Require >= 1.10s of clean voiced speech before initial enrollment so 2-3 char greetings
# ("你好"/"豆包", ~0.3-0.75s) never create a noisy, high-variance centroid that locks out turn #2.
ENROLL_MIN_SPEECH_SEC = 1.10
ENROLL_MIN_SPEECH_RATIO = 0.22
LOCK_MIN_ENROLLED_SEC = 1.8
VERIFY_MIN_SPEECH_SEC = 0.35
MAX_ENROLLED_SPEECH_SEC = 12.0
REFINE_LOCKED_MIN_SCORE = 0.72
REFINE_PROVISIONAL_MIN_SCORE = 0.32
PROVISIONAL_THRESHOLD_RELAX = 0.05
PROVISIONAL_THRESHOLD_FLOOR = 0.26
PROVISIONAL_AUTO_RESET_STREAK = 2

# Near-field dominant-segment filtering for CAM++ under moderately noisy environments:
# When multiple VAD segments exist and the strongest near-field segment is clear speech,
# drop much quieter far-field background chatter segments before computing speaker embeddings.
NEAR_FIELD_MIN_PEAK_RMS = 0.035
NEAR_FIELD_RELATIVE_RMS_RATIO = 0.30
NEAR_FIELD_MIN_KEPT_SEC = 0.55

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


def _select_near_field_segments(segments: list[np.ndarray], sample_rate: int = GATE_SAMPLE_RATE) -> list[np.ndarray]:
    """Keep near-field dominant speech segments for CAM++ when far-field chatter is mixed in."""
    if len(segments) <= 1:
        return segments
    seg_rms = [float(np.sqrt(np.mean(seg * seg))) if seg.size > 0 else 0.0 for seg in segments]
    peak_rms = max(seg_rms, default=0.0)
    if peak_rms < NEAR_FIELD_MIN_PEAK_RMS:
        return segments
    cutoff = peak_rms * NEAR_FIELD_RELATIVE_RMS_RATIO
    dominant = [seg for seg, r in zip(segments, seg_rms) if r >= cutoff]
    if not dominant:
        return segments
    kept_sec = sum(seg.size for seg in dominant) / float(sample_rate)
    if kept_sec < NEAR_FIELD_MIN_KEPT_SEC:
        return segments
    return dominant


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


@dataclass
class SessionSpeakerLock:
    session_id: str
    state: str = "unlocked"  # unlocked | probing | provisional | locked
    centroid: np.ndarray | None = None
    enrolled_speech_sec: float = 0.0
    rejected_streak: int = 0
    mode: str = "balanced"
    updated_at: float = field(default_factory=time.monotonic)

    def reset(self) -> None:
        self.state = "unlocked"
        self.centroid = None
        self.enrolled_speech_sec = 0.0
        self.rejected_streak = 0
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
            raw_segments: list[np.ndarray] = []

            try:
                vad.reset()
                n = x.size
                for offset in range(0, n, ws):
                    chunk = x[offset : offset + ws]
                    if chunk.size < ws:
                        chunk = np.pad(chunk, (0, ws - chunk.size))
                    vad.accept_waveform(chunk)
                vad.flush()
                while not vad.empty():
                    seg = np.asarray(vad.front.samples, dtype=np.float32)
                    if seg.size > 0:
                        raw_segments.append(seg)
                    vad.pop()
            finally:
                # Always reset recurrent hidden state so requests never leak into one another
                try:
                    vad.reset()
                except Exception:
                    pass

        valid_segments: list[np.ndarray] = []
        for seg in raw_segments:
            if seg.size >= 400 and _median_spectral_flatness(seg) >= BROADBAND_NOISE_SFM_THRESHOLD:
                continue
            valid_segments.append(seg)

        if not valid_segments:
            return VADResult(
                has_speech=False,
                speech_samples=np.zeros(0, dtype=np.float32),
                speech_sec=0.0,
                total_sec=total_sec,
                speech_ratio=0.0,
                segments_count=0,
                backend=backend,
            )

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
            )
        dominant_segs = _select_near_field_segments(valid_segments, GATE_SAMPLE_RATE)
        dominant_samples = (
            speech_samples
            if len(dominant_segs) == len(valid_segments)
            else np.concatenate(dominant_segs).astype(np.float32)
        )
        dominant_speech_sec = float(dominant_samples.size) / float(GATE_SAMPLE_RATE)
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
        max_sessions: int = MAX_SESSIONS,
    ) -> None:
        self.models_dir = Path(models_dir)
        resolved_idle = (
            _resolve_default_stt_idle_unload_sec()
            if idle_unload_sec is None
            else int(idle_unload_sec)
        )
        self._idle_unload_sec = max(15, resolved_idle)
        self._speaker_num_threads = max(1, min(4, int(speaker_num_threads)))
        self._max_sessions = max(1, int(max_sessions))

        self.vad = NeuralVADFilter(self.models_dir, num_threads=vad_num_threads)

        self._speaker_lock = threading.Lock()
        self._extractor: Any = None
        self._loaded_speaker_path: str | None = None

        self._sessions_lock = threading.Lock()
        self._sessions: OrderedDict[str, SessionSpeakerLock] = OrderedDict()

        self._idle_lock = threading.Lock()
        self._last_used: float = 0.0
        self._idle_timer: threading.Timer | None = None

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
        return self.vad.is_loaded() or (self._extractor is not None)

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

    def _touch_idle_timer_locked(self) -> None:
        self._last_used = time.monotonic()
        if self._idle_timer is not None:
            self._idle_timer.cancel()
            self._idle_timer = None
        if not self.model_loaded():
            return
        timer = threading.Timer(self._idle_unload_sec, self._on_idle_timeout)
        timer.daemon = True
        timer.start()
        self._idle_timer = timer

    def _on_idle_timeout(self) -> None:
        with self._idle_lock:
            if not self.model_loaded():
                return
            elapsed = time.monotonic() - self._last_used
            if elapsed < self._idle_unload_sec - 1.0:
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
        with self._speaker_lock:
            self._extractor = None
            self._loaded_speaker_path = None
        if had_models:
            gc.collect()
            logger.info("Unloaded SpeakerGate VAD + CAM++ models cleanly")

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

    def status(self, session_id: str = "") -> dict[str, Any]:
        sid = self._normalize_session_id(session_id)
        vad_avail = self.vad_available()
        spk_avail = self.speaker_available()
        with self._sessions_lock:
            sess = self._sessions.get(sid)
            if sess is not None:
                lock_state = sess.state
                enrolled_sec = round(sess.enrolled_speech_sec, 3)
                rejected_streak = sess.rejected_streak
                mode = sess.mode
            else:
                lock_state = "unlocked"
                enrolled_sec = 0.0
                rejected_streak = 0
                mode = "balanced"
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
        return {
            "ok": True,
            "sessionId": raw_sid,
            "lockState": "unlocked",
            "reset": True,
        }

    def evaluate(
        self,
        samples_16k_f32: np.ndarray,
        *,
        session_id: str = "",
        mode: str = "balanced",
        allow_enroll: bool = True,
        neural_vad: bool = True,
        speaker_lock: bool = True,
        source: str = "",
    ) -> SpeakerGateResult:
        del source  # Reserved for diagnostics/policy extensions
        t0 = time.perf_counter()

        sid = self._normalize_session_id(session_id)
        norm_mode = normalize_lock_mode(mode)
        vad_avail = self.vad_available()
        spk_avail = self.speaker_available()
        available = bool(vad_avail or spk_avail)

        x = np.asarray(samples_16k_f32, dtype=np.float32)
        if x.ndim > 1:
            x = x.mean(axis=-1)
        x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
        total_sec = float(x.size) / float(GATE_SAMPLE_RATE)

        def _snapshot_session() -> tuple[str, float, int]:
            with self._sessions_lock:
                s = self._sessions.get(sid)
                if s is None:
                    return "unlocked", 0.0, 0
                return s.state, s.enrolled_speech_sec, s.rejected_streak

        # Stage 1: Neural VAD
        vad_applied = False
        speaker_eval_samples = x
        speaker_eval_sec = total_sec
        if neural_vad and vad_avail:
            vad_res = self.vad.extract_speech(x)
            vad_applied = vad_res.backend != "none"
            has_speech = vad_res.has_speech
            speech_samples = vad_res.speech_samples
            speech_sec = vad_res.speech_sec
            speech_ratio = vad_res.speech_ratio
            segments_count = vad_res.segments_count
            if vad_res.dominant_samples is not None and vad_res.dominant_samples.size > 0:
                speaker_eval_samples = vad_res.dominant_samples
                speaker_eval_sec = vad_res.dominant_speech_sec
            else:
                speaker_eval_samples = speech_samples
                speaker_eval_sec = speech_sec

            with self._idle_lock:
                self._touch_idle_timer_locked()

            if vad_applied and not has_speech:
                lock_state, enrolled_sec, rejected_streak = _snapshot_session()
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
                )
        else:
            # Either neural_vad was disabled or VAD model is missing on disk.
            if speaker_lock and spk_avail and x.size > 0:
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

        # Stage 2: First-speaker session lock (CAM++)
        if not speaker_lock or not spk_avail or not has_speech:
            lock_state, enrolled_sec, rejected_streak = _snapshot_session()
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
                lock_state=lock_state,
                enrolled_speech_sec=enrolled_sec,
                rejected_streak=rejected_streak,
                mode=norm_mode,
                latency_ms=latency_ms,
            )

        # Peek current session state to decide whether we need an embedding
        with self._sessions_lock:
            existing = self._sessions.get(sid)
            cur_state = existing.state if existing is not None else "unlocked"
            cur_has_centroid = existing is not None and existing.centroid is not None

        need_embedding = False
        if cur_state in ("unlocked", "probing") or not cur_has_centroid:
            if allow_enroll and speaker_eval_sec >= ENROLL_MIN_SPEECH_SEC and speech_ratio >= ENROLL_MIN_SPEECH_RATIO:
                need_embedding = True
        else:
            if speaker_eval_sec >= VERIFY_MIN_SPEECH_SEC:
                need_embedding = True

        emb: np.ndarray | None = None
        if need_embedding:
            emb = self.extract_embedding(speaker_eval_samples)
            with self._idle_lock:
                self._touch_idle_timer_locked()

        allowed = True
        filtered = False
        filter_reason = ""
        speaker_score: float | None = None
        threshold: float | None = None

        with self._sessions_lock:
            sess = self._get_or_create_session_locked(sid, norm_mode)

            if sess.state in ("unlocked", "probing") or sess.centroid is None:
                if allow_enroll:
                    if speaker_eval_sec >= ENROLL_MIN_SPEECH_SEC and speech_ratio >= ENROLL_MIN_SPEECH_RATIO:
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
                # State is provisional or locked
                if speaker_eval_sec < VERIFY_MIN_SPEECH_SEC:
                    # Crisp short vocal utterance ("好/停") passes through without updating centroid
                    allowed = True
                    filtered = False
                    filter_reason = ""
                elif emb is None:
                    # Graceful bypass if extractor failed unexpectedly
                    allowed = True
                    filtered = False
                    filter_reason = ""
                else:
                    base_threshold = threshold_for_duration(norm_mode, speaker_eval_sec)
                    if sess.state == "provisional":
                        threshold = max(PROVISIONAL_THRESHOLD_FLOOR, base_threshold - PROVISIONAL_THRESHOLD_RELAX)
                    else:
                        threshold = base_threshold
                    speaker_score = float(np.dot(emb, sess.centroid))
                    if speaker_score < threshold:
                        sess.rejected_streak += 1
                        sess.updated_at = time.monotonic()
                        # Anti-self-lockout guard: if a noisy single-utterance `provisional` centroid
                        # rejects two consecutive substantive utterances on L2 (`allow_enroll=True`),
                        # re-enroll on the clean substantive utterance instead of locking out the owner.
                        if (
                            sess.state == "provisional"
                            and allow_enroll
                            and sess.rejected_streak >= PROVISIONAL_AUTO_RESET_STREAK
                            and speaker_eval_sec >= ENROLL_MIN_SPEECH_SEC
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
                        sess.maybe_refine(emb, speaker_eval_sec, speaker_score, allow_enroll=allow_enroll)
                        allowed = True
                        filtered = False
                        filter_reason = ""

            lock_state = sess.state
            enrolled_sec = sess.enrolled_speech_sec
            rejected_streak = sess.rejected_streak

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
        )
