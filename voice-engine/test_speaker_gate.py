#!/usr/bin/env python3
"""Unit & FastAPI TestClient tests for Neural VAD + first-speaker session lock.

Covers:
  1. Non-speech rejection (silence, white noise, impulse SFX, pure tone) + VAD state isolation
  2. First-speaker lock state machine (unlocked -> probing -> provisional -> locked)
  3. Same-speaker pass, different-speaker rejection (speaker_mismatch) & ASR short-circuit
  4. POST /speaker/reset unlocking single & all sessions, allowing a new first speaker
  5. POST /speaker/probe (default allow_enroll=False, WAV/PCM/JSON) & GET /speaker/status
  6. Duration-aware thresholds (balanced/relaxed/strict), short-utterance pass-through (<0.35s),
     anti-poisoning centroid refinement, LRU session eviction
  7. Graceful degradation when ONNX models are absent (no crash, no 503)
  8. CPU-only execution (never touches METAL_LOCK) & idle unload / keepalive sync
"""

from __future__ import annotations

import base64
import io
import json
import math
import os
import sys
import tempfile
import threading
import time
import unittest
import wave
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import numpy as np
import soundfile as sf
from fastapi.testclient import TestClient
from scipy.signal import resample_poly

BASE_DIR = Path(__file__).resolve().parent
if str(BASE_DIR) not in sys.path:
    sys.path.insert(0, str(BASE_DIR))

import server  # noqa: E402
import speaker_gate  # noqa: E402
from speaker_gate import (  # noqa: E402
    CAMPPLUS_FILENAME,
    NeuralVADFilter,
    SessionSpeakerLock,
    SpeakerGateManager,
    TEN_VAD_FILENAME,
    threshold_for_duration,
)


def _find_models_dir() -> Path | None:
    candidates: list[Path] = []
    env_dir = os.environ.get("AGY_PET_MODELS_DIR", "").strip()
    if env_dir:
        candidates.append(Path(env_dir).expanduser())
    candidates.append(BASE_DIR / "models")
    candidates.append(Path("/Users/penghao/Desktop/devops/agy-pet/voice-engine/models"))
    for cand in candidates:
        if (cand / TEN_VAD_FILENAME).is_file() and (cand / CAMPPLUS_FILENAME).is_file():
            return cand
    return None


def _find_refs_dir() -> Path | None:
    candidates = [
        BASE_DIR / "refs",
        Path("/Users/penghao/Desktop/devops/agy-pet/voice-engine/refs"),
    ]
    for cand in candidates:
        if (cand / "neko_sweet.wav").is_file() and (cand / "rtx_boss.wav").is_file():
            return cand
    return None


MODELS_DIR = _find_models_dir()
REFS_DIR = _find_refs_dir()
HAS_REAL_MODELS_AND_REFS = MODELS_DIR is not None and REFS_DIR is not None


def _load_16k(path: Path) -> np.ndarray:
    samples, sr = sf.read(str(path), dtype="float32", always_2d=False)
    if samples.ndim > 1:
        samples = samples.mean(axis=-1)
    samples = np.asarray(samples, dtype=np.float32)
    if int(sr) != 16000:
        g = math.gcd(int(sr), 16000)
        samples = resample_poly(samples, 16000 // g, int(sr) // g).astype(np.float32)
    return samples


def _to_wav_bytes(samples: np.ndarray, sr: int = 16000) -> bytes:
    pcm = (np.clip(samples, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(pcm)
    return buf.getvalue()


def _to_pcm16_bytes(samples: np.ndarray) -> bytes:
    return (np.clip(samples, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()


def _build_engine(tmp_dir: Path, models_dir: Path) -> server.VoiceEngine:
    voices_path = tmp_dir / "voices.json"
    voices_path.write_text(
        json.dumps(
            {
                "defaultVoiceId": "neko_sweet",
                "voices": [
                    {
                        "id": "neko_sweet",
                        "name": "Test Voice",
                        "seed": 1024,
                        "kokoro": {"sid": 11, "baseSpeed": 1.0},
                        "say": {"voice": "Tingting", "fallbackVoice": "Meijia", "rate": 190},
                    }
                ],
                "emotions": {
                    "neutral": {"label": "Neutral", "gainDb": 0.0, "speedScale": 1.0},
                },
                "cues": [],
            }
        ),
        encoding="utf-8",
    )
    return server.VoiceEngine(
        voices_file=voices_path,
        models_dir=models_dir,
        requested_backend="say",
        lazy=True,
    )


# ---------------------------------------------------------------------------
# 1. Pure Unit Tests (Thresholds, Session Lock Logic, LRU, Degradation)
# ---------------------------------------------------------------------------


class TestSpeakerGateUnit(unittest.TestCase):
    def test_duration_aware_thresholds(self) -> None:
        self.assertAlmostEqual(threshold_for_duration("balanced", 0.7), 0.30)
        self.assertAlmostEqual(threshold_for_duration("balanced", 1.5), 0.40)
        self.assertAlmostEqual(threshold_for_duration("balanced", 3.0), 0.45)

        self.assertAlmostEqual(threshold_for_duration("relaxed", 0.5), 0.24)
        self.assertAlmostEqual(threshold_for_duration("relaxed", 1.8), 0.33)
        self.assertAlmostEqual(threshold_for_duration("relaxed", 2.5), 0.38)

        self.assertAlmostEqual(threshold_for_duration("strict", 0.9), 0.38)
        self.assertAlmostEqual(threshold_for_duration("strict", 1.0), 0.48)
        self.assertAlmostEqual(threshold_for_duration("strict", 4.0), 0.53)

        # Invalid mode falls back to balanced
        self.assertAlmostEqual(threshold_for_duration("unknown_mode", 1.5), 0.40)

    def test_anti_poisoning_centroid_refinement_and_upgrade(self) -> None:
        lock = SessionSpeakerLock(session_id="s1")
        e0 = np.zeros(192, dtype=np.float32)
        e0[0] = 1.0
        lock.enroll_initial(e0, speech_sec=0.7)
        self.assertEqual(lock.state, "provisional")
        self.assertAlmostEqual(lock.enrolled_speech_sec, 0.7, places=3)

        # Provisional requires score >= 0.32; low bystander score=0.25 should NOT refine
        e_noise = np.zeros(192, dtype=np.float32)
        e_noise[0] = 0.25
        e_noise[1] = math.sqrt(1.0 - 0.0625)
        self.assertFalse(lock.maybe_refine(e_noise, speech_sec=1.2, score=0.25, allow_enroll=True))
        self.assertEqual(lock.state, "provisional")
        self.assertAlmostEqual(lock.enrolled_speech_sec, 0.7, places=3)

        # Provisional with genuine owner second utterance (score=0.38 >= 0.32, 1.15s) refines & upgrades to locked (>=1.8s)
        e_good = np.zeros(192, dtype=np.float32)
        e_good[0] = 0.38
        e_good[1] = math.sqrt(1.0 - 0.38**2)
        self.assertTrue(lock.maybe_refine(e_good, speech_sec=1.15, score=0.38, allow_enroll=True))
        self.assertEqual(lock.state, "locked")
        self.assertAlmostEqual(lock.enrolled_speech_sec, 1.85, places=3)
        self.assertAlmostEqual(float(np.linalg.norm(lock.centroid)), 1.0, places=5)

        # Locked requires score >= 0.72; score=0.65 passes verification but does NOT update centroid
        prev_centroid = lock.centroid.copy()
        self.assertFalse(lock.maybe_refine(e_noise, speech_sec=2.0, score=0.65, allow_enroll=True))
        np.testing.assert_allclose(lock.centroid, prev_centroid)

        # allow_enroll=False never refines
        self.assertFalse(lock.maybe_refine(e_good, speech_sec=2.0, score=0.99, allow_enroll=False))

        # Capped at 12.0s
        self.assertTrue(lock.maybe_refine(e_good, speech_sec=20.0, score=0.99, allow_enroll=True))
        self.assertAlmostEqual(lock.enrolled_speech_sec, 12.0, places=3)
        self.assertFalse(lock.maybe_refine(e_good, speech_sec=1.0, score=0.99, allow_enroll=True))

    def test_provisional_state_relaxes_threshold_for_single_short_enroll(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            mgr = SpeakerGateManager(Path(td))
            e0 = np.zeros(192, dtype=np.float32)
            e0[0] = 1.0
            e_shifted = np.zeros(192, dtype=np.float32)
            e_shifted[0] = 0.41  # below locked balanced long threshold (0.45), above provisional relaxed (0.40)
            e_shifted[1] = math.sqrt(1.0 - 0.41**2)

            with mgr._sessions_lock:
                sess = mgr._get_or_create_session_locked("prov_s1", "balanced")
                sess.enroll_initial(e0, speech_sec=0.7)
                self.assertEqual(sess.state, "provisional")

            speech = (0.15 * np.sin(2 * np.pi * 240.0 * np.arange(16000 * 3) / 16000.0)).astype(np.float32)
            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e_shifted),
            ):
                res = mgr.evaluate(speech, session_id="prov_s1", mode="balanced", neural_vad=False, speaker_lock=True)
            self.assertTrue(res.allowed, f"provisional should relax threshold to avoid self-lockout: {res}")
            self.assertFalse(res.filtered)
            self.assertAlmostEqual(res.threshold, 0.40, places=3)
            self.assertEqual(res.lock_state, "locked")

    def test_short_greeting_does_not_enroll_and_noisy_provisional_auto_recovers(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            mgr = SpeakerGateManager(Path(td))
            e_bad = np.zeros(192, dtype=np.float32)
            e_bad[0] = 1.0
            e_owner = np.zeros(192, dtype=np.float32)
            e_owner[1] = 1.0  # orthogonal to poisoned centroid

            # 1) 0.75s short greeting ("你好"/"豆包") must stay probing and NEVER lock a weak centroid
            short_greet = (0.15 * np.sin(2 * np.pi * 240.0 * np.arange(int(0.75 * 16000)) / 16000.0)).astype(np.float32)
            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e_bad),
            ):
                r_short = mgr.evaluate(short_greet, session_id="short_s1", allow_enroll=True, neural_vad=False, speaker_lock=True)
            self.assertTrue(r_short.allowed)
            self.assertEqual(r_short.lock_state, "probing")
            self.assertEqual(r_short.enrolled_speech_sec, 0.0)

            # 2) If a noisy 1.2s clip creates a bad provisional centroid and rejects twice consecutively,
            # the 2nd substantive L2 utterance re-enrolls cleanly instead of permanently locking out the owner.
            with mgr._sessions_lock:
                sess = mgr._get_or_create_session_locked("recover_s1", "balanced")
                sess.enroll_initial(e_bad, speech_sec=1.2)
                self.assertEqual(sess.state, "provisional")

            substantive = (0.15 * np.sin(2 * np.pi * 260.0 * np.arange(int(2.2 * 16000)) / 16000.0)).astype(np.float32)
            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e_owner),
            ):
                r_fail1 = mgr.evaluate(substantive, session_id="recover_s1", allow_enroll=True, neural_vad=False, speaker_lock=True)
                self.assertTrue(r_fail1.filtered)
                self.assertEqual(r_fail1.rejected_streak, 1)

                r_recover = mgr.evaluate(substantive, session_id="recover_s1", allow_enroll=True, neural_vad=False, speaker_lock=True)
                self.assertTrue(r_recover.allowed)
                self.assertFalse(r_recover.filtered)
                self.assertEqual(r_recover.lock_state, "locked")
                self.assertEqual(r_recover.rejected_streak, 0)

    def test_near_field_dominant_segment_selection_drops_far_field_chatter(self) -> None:
        far_quiet = np.full(int(1.0 * 16000), 0.015, dtype=np.float32)
        near_loud = np.full(int(1.4 * 16000), 0.16, dtype=np.float32)
        selected = speaker_gate._select_near_field_segments([far_quiet, near_loud, far_quiet], 16000)
        self.assertEqual(len(selected), 1)
        self.assertEqual(selected[0].size, near_loud.size)

    def test_lru_session_eviction(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            mgr = SpeakerGateManager(Path(td), max_sessions=3)
            with mgr._sessions_lock:
                for sid in ("s1", "s2", "s3", "s4"):
                    mgr._get_or_create_session_locked(sid, "balanced")
                keys = list(mgr._sessions.keys())
            self.assertEqual(keys, ["s2", "s3", "s4"])

    def test_silero_vad_fallback_detection(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            (tmp / "silero_vad.onnx").write_bytes(b"placeholder")
            vad = NeuralVADFilter(tmp)
            self.assertTrue(vad.is_available())
            self.assertEqual(vad.backend_name(), "silero_vad")

            # Adding ten-vad.onnx takes priority over silero_vad.onnx
            (tmp / "ten-vad.onnx").write_bytes(b"placeholder")
            self.assertEqual(vad.backend_name(), "ten_vad")

    def test_graceful_bypass_when_models_absent(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            empty_models = tmp / "empty_models"
            empty_models.mkdir()

            engine = _build_engine(tmp, empty_models)
            try:
                app = server.create_app(engine, auth_token="")
                client = TestClient(app)

                st = client.get("/speaker/status?session_id=s_missing")
                self.assertEqual(st.status_code, 200)
                st_data = st.json()
                self.assertTrue(st_data["ok"])
                self.assertFalse(st_data["available"])
                self.assertFalse(st_data["vadAvailable"])
                self.assertFalse(st_data["speakerAvailable"])
                self.assertEqual(st_data["vadBackend"], "none")
                self.assertEqual(st_data["speakerBackend"], "none")
                self.assertEqual(st_data["lockState"], "unlocked")

                # Probe gracefully bypasses without 503
                tone = (0.2 * np.sin(2 * np.pi * 260 * np.arange(16000) / 16000)).astype(np.float32)
                probe = client.post(
                    "/speaker/probe?session_id=s_missing",
                    content=_to_wav_bytes(tone),
                    headers={"content-type": "audio/wav"},
                )
                self.assertEqual(probe.status_code, 200)
                pdata = probe.json()
                self.assertTrue(pdata["ok"])
                self.assertFalse(pdata["available"])
                self.assertTrue(pdata["allowed"])
                self.assertFalse(pdata["filtered"])
                self.assertEqual(pdata["filterReason"], "")

                # /stt/transcribe with neural_vad=true&speaker_lock=true also degrades cleanly to ASR
                class _FakeASR:
                    def generate(self, samples, **kwargs):
                        return SimpleNamespace(text="降级通过", language="zh")

                engine.stt._model = _FakeASR()
                engine.stt._loaded_backend = "qwen3_asr"
                engine.stt._loaded_impl = "mlx"
                engine.stt.ensure_loaded = mock.MagicMock(return_value="qwen3_asr")

                resp = client.post(
                    "/stt/transcribe?session_id=s_missing&neural_vad=true&speaker_lock=true",
                    content=_to_wav_bytes(tone),
                    headers={"content-type": "audio/wav"},
                )
                self.assertEqual(resp.status_code, 200)
                rdata = resp.json()
                self.assertEqual(rdata["text"], "降级通过")
                self.assertFalse(rdata["filtered"])
                self.assertEqual(rdata["filterReason"], "")
            finally:
                engine.unload()


# ---------------------------------------------------------------------------
# 2. Real ONNX Model + Real Speaker Voice Integration Tests
# ---------------------------------------------------------------------------


@unittest.skipUnless(
    HAS_REAL_MODELS_AND_REFS,
    "Requires downloaded TEN-VAD + CAM++ models and voice-engine/refs/*.wav",
)
class TestSpeakerGateRealModels(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        assert MODELS_DIR is not None and REFS_DIR is not None
        cls.neko_16k = _load_16k(REFS_DIR / "neko_sweet.wav")
        cls.boss_16k = _load_16k(REFS_DIR / "rtx_boss.wav")

    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.tmp = Path(self._td.name)
        assert MODELS_DIR is not None
        self.engine = _build_engine(self.tmp, MODELS_DIR)
        self.app = server.create_app(self.engine, auth_token="")
        self.client = TestClient(self.app)

    def tearDown(self) -> None:
        self.engine.unload()
        self._td.cleanup()

    def test_non_speech_rejection_and_vad_state_isolation(self) -> None:
        mgr = self.engine.speaker_gate
        rng = np.random.default_rng(42)

        # 1) Pure silence
        res_sil = mgr.evaluate(np.zeros(32000, dtype=np.float32), session_id="vad_t", speaker_lock=False)
        self.assertTrue(res_sil.filtered)
        self.assertEqual(res_sil.filter_reason, "non_speech")
        self.assertFalse(res_sil.has_speech)

        # 2) Broadband white noise (multiple amplitudes)
        for amp in (0.01, 0.05, 0.15):
            noise = rng.normal(0.0, amp, 32000).astype(np.float32)
            res_noise = mgr.evaluate(noise, session_id="vad_t", speaker_lock=False)
            self.assertTrue(res_noise.filtered, f"white noise amp={amp} must be rejected")
            self.assertEqual(res_noise.filter_reason, "non_speech")
            self.assertFalse(res_noise.has_speech)

        # 3) Impulse SFX / gunshots
        sfx = np.zeros(32000, dtype=np.float32)
        sfx[4000:4400] = rng.normal(0.0, 0.7, 400).astype(np.float32)
        sfx[14000:14400] = rng.normal(0.0, 0.7, 400).astype(np.float32)
        res_sfx = mgr.evaluate(sfx, session_id="vad_t", speaker_lock=False)
        self.assertTrue(res_sfx.filtered)
        self.assertEqual(res_sfx.filter_reason, "non_speech")

        # 4) Pure 440Hz tone
        tone = (0.25 * np.sin(2 * np.pi * 440.0 * np.arange(32000) / 16000.0)).astype(np.float32)
        res_tone = mgr.evaluate(tone, session_id="vad_t", speaker_lock=False)
        self.assertTrue(res_tone.filtered)
        self.assertEqual(res_tone.filter_reason, "non_speech")

        # 5) Real speech passes, and immediately following silence does NOT inherit VAD state
        res_speech = mgr.evaluate(self.neko_16k[:32000], session_id="vad_t", speaker_lock=False)
        self.assertTrue(res_speech.allowed)
        self.assertFalse(res_speech.filtered)
        self.assertTrue(res_speech.has_speech)
        self.assertGreater(res_speech.speech_sec, 0.8)

        res_after = mgr.evaluate(np.zeros(24000, dtype=np.float32), session_id="vad_t", speaker_lock=False)
        self.assertTrue(res_after.filtered)
        self.assertEqual(res_after.filter_reason, "non_speech")

    def test_enrollment_lifecycle_probing_provisional_locked_and_short_passthrough(self) -> None:
        mgr = self.engine.speaker_gate
        # First get clean voiced speech of neko_sweet so slice durations are deterministic
        vad_neko = mgr.vad.extract_speech(self.neko_16k)
        self.assertTrue(vad_neko.has_speech)
        sp = vad_neko.speech_samples
        self.assertGreater(sp.size, int(5.0 * 16000))

        # 1a) Short vocal clip (VAD speech_sec < 1.10s, e.g. 2-3 char greeting) -> probing, allowed pass-through
        short_clip = np.concatenate(
            [np.zeros(4000, dtype=np.float32), sp[: int(0.65 * 16000)], np.zeros(4000, dtype=np.float32)]
        )
        r1 = mgr.evaluate(short_clip, session_id="life1", allow_enroll=True)
        self.assertTrue(r1.allowed)
        self.assertTrue(r1.has_speech)
        self.assertLess(r1.speech_sec, 1.10)
        self.assertEqual(r1.lock_state, "probing")
        self.assertEqual(r1.enrolled_speech_sec, 0.0)

        # 1b) Low speech_ratio (< 0.22) despite speech_sec >= 1.10 -> still probing, does NOT lock
        low_ratio_clip = np.concatenate(
            [np.zeros(48000, dtype=np.float32), sp[: int(1.25 * 16000)], np.zeros(64000, dtype=np.float32)]
        )
        r1b = mgr.evaluate(low_ratio_clip, session_id="life1", allow_enroll=True)
        self.assertTrue(r1b.allowed)
        self.assertTrue(r1b.has_speech)
        self.assertLess(r1b.speech_ratio, 0.22)
        self.assertEqual(r1b.lock_state, "probing")
        self.assertEqual(r1b.enrolled_speech_sec, 0.0)

        # 2) Medium clip (~1.35s voiced) -> provisional
        med_clip = sp[6000 : 6000 + int(1.35 * 16000)]
        r2 = mgr.evaluate(med_clip, session_id="life1", allow_enroll=True)
        self.assertTrue(r2.allowed)
        self.assertEqual(r2.lock_state, "provisional")
        self.assertGreaterEqual(r2.enrolled_speech_sec, 1.10)
        self.assertLess(r2.enrolled_speech_sec, 1.8)

        # 3) Second clip from same speaker (~1.8s voiced) -> passes & upgrades to locked!
        clip3 = sp[int(2.0 * 16000) : int(3.9 * 16000)]
        r3 = mgr.evaluate(clip3, session_id="life1", allow_enroll=True)
        self.assertTrue(r3.allowed)
        self.assertFalse(r3.filtered)
        self.assertIsNotNone(r3.speaker_score)
        self.assertGreaterEqual(r3.speaker_score, r3.threshold)
        self.assertEqual(r3.lock_state, "locked")
        self.assertGreaterEqual(r3.enrolled_speech_sec, 2.0)

        # 4) Different speaker (rtx_boss) -> rejected with speaker_mismatch
        r4 = mgr.evaluate(self.boss_16k[: int(3.0 * 16000)], session_id="life1", allow_enroll=True)
        self.assertFalse(r4.allowed)
        self.assertTrue(r4.filtered)
        self.assertEqual(r4.filter_reason, "speaker_mismatch")
        self.assertEqual(r4.rejected_streak, 1)
        self.assertIsNotNone(r4.speaker_score)
        self.assertLess(r4.speaker_score, r4.threshold)

        # 5) Crisp short vocal fragment (<0.35s) passes through without updating centroid
        prev_enrolled = r4.enrolled_speech_sec
        tiny_clip = sp[: int(0.24 * 16000)]
        r5 = mgr.evaluate(tiny_clip, session_id="life1", allow_enroll=True, neural_vad=False)
        self.assertTrue(r5.has_speech)
        self.assertLess(r5.speech_sec, 0.35)
        self.assertTrue(r5.allowed)
        self.assertFalse(r5.filtered)
        self.assertIsNone(r5.speaker_score)
        self.assertAlmostEqual(r5.enrolled_speech_sec, prev_enrolled, places=3)

    def test_http_endpoints_short_circuit_asr_and_reset_re_enrolls_new_speaker(self) -> None:
        asr_calls: list[int] = []

        def _fake_transcribe(*args, **kwargs):
            asr_calls.append(1)
            return {
                "ok": True,
                "text": "识别成功",
                "raw_text": "识别成功",
                "rawText": "识别成功",
                "language": "zh",
                "duration_ms": 2500,
                "trimmed_ms": 100,
                "engine": "qwen3_asr",
                "degraded": False,
                "latency_ms": 12,
                "backend": "qwen3_asr",
                "durationSec": 2.5,
                "latencyMs": 12,
                "emotion": "",
            }

        self.engine.stt.transcribe = mock.MagicMock(side_effect=_fake_transcribe)

        mid_neko = self.neko_16k.size // 2
        neko_a = self.neko_16k[:mid_neko]
        neko_b = self.neko_16k[mid_neko:]
        boss_a = self.boss_16k[: int(3.2 * 16000)]

        # 1) Initial /speaker/status reports available & unlocked, lazy-loaded (modelLoaded=False)
        st0 = self.client.get("/speaker/status?session_id=chat_1")
        self.assertEqual(st0.status_code, 200)
        d0 = st0.json()
        self.assertTrue(d0["ok"])
        self.assertTrue(d0["available"])
        self.assertTrue(d0["vadAvailable"])
        self.assertTrue(d0["speakerAvailable"])
        self.assertEqual(d0["vadBackend"], "ten_vad")
        self.assertEqual(d0["speakerBackend"], "campplus")
        self.assertFalse(d0["modelLoaded"])
        self.assertEqual(d0["lockState"], "unlocked")

        # 2) POST /speaker/probe defaults to allow_enroll=False -> does NOT lock session!
        pr0 = self.client.post(
            "/speaker/probe?session_id=chat_1",
            content=_to_wav_bytes(neko_a),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(pr0.status_code, 200)
        pd0 = pr0.json()
        self.assertTrue(pd0["ok"])
        self.assertTrue(pd0["hasSpeech"])
        self.assertTrue(pd0["allowed"])
        self.assertFalse(pd0["filtered"])
        self.assertEqual(pd0["lockState"], "unlocked")

        # 3) First /stt/transcribe with neural_vad=true & speaker_lock=true enrolls neko_sweet -> locked
        tr1 = self.client.post(
            "/stt/transcribe",
            content=_to_wav_bytes(neko_a),
            headers={
                "content-type": "audio/wav",
                "x-stt-session-id": "chat_1",
                "x-stt-neural-vad": "true",
                "x-stt-speaker-lock": "true",
                "x-stt-lock-mode": "balanced",
            },
        )
        self.assertEqual(tr1.status_code, 200)
        t1 = tr1.json()
        self.assertEqual(t1["text"], "识别成功")
        self.assertFalse(t1["filtered"])
        self.assertEqual(t1["filterReason"], "")
        self.assertEqual(t1["lockState"], "locked")
        self.assertEqual(len(asr_calls), 1)

        # 4) Same speaker (neko_b) passes and invokes ASR
        tr2 = self.client.post(
            "/stt/transcribe?session_id=chat_1&neural_vad=true&speaker_lock=true",
            content=_to_pcm16_bytes(neko_b),
            headers={"content-type": "audio/pcm", "x-audio-sample-rate": "16000"},
        )
        self.assertEqual(tr2.status_code, 200)
        t2 = tr2.json()
        self.assertEqual(t2["text"], "识别成功")
        self.assertFalse(t2["filtered"])
        self.assertGreaterEqual(t2["speakerScore"], t2["threshold"])
        self.assertEqual(t2["rejectedStreak"], 0)
        self.assertEqual(len(asr_calls), 2)

        # 5) Different speaker (rtx_boss) is rejected & SHORT-CIRCUITS ASR!
        tr3 = self.client.post(
            "/stt/transcribe",
            json={
                "audio_b64": base64.b64encode(_to_wav_bytes(boss_a)).decode("ascii"),
                "session_id": "chat_1",
                "neural_vad": True,
                "speaker_lock": True,
            },
        )
        self.assertEqual(tr3.status_code, 200)
        t3 = tr3.json()
        self.assertTrue(t3["ok"])
        self.assertEqual(t3["text"], "")
        self.assertEqual(t3["rawText"], "")
        self.assertTrue(t3["filtered"])
        self.assertEqual(t3["filterReason"], "speaker_mismatch")
        self.assertEqual(t3["engine"], "speaker_gate")
        self.assertEqual(t3["rejectedStreak"], 1)
        self.assertFalse(t3["degraded"])
        self.assertEqual(len(asr_calls), 2)  # ASR was NOT called!

        # 6) Non-speech short-circuits ASR too
        rng = np.random.default_rng(7)
        tr_noise = self.client.post(
            "/stt/transcribe?session_id=chat_1&neural_vad=true&speaker_lock=true",
            content=_to_wav_bytes(rng.normal(0.0, 0.05, 32000).astype(np.float32)),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(tr_noise.status_code, 200)
        tn = tr_noise.json()
        self.assertTrue(tn["filtered"])
        self.assertEqual(tn["filterReason"], "non_speech")
        self.assertEqual(tn["engine"], "speaker_gate")
        self.assertEqual(len(asr_calls), 2)  # ASR still NOT called!

        # 7) POST /speaker/probe JSON with rtx_boss while locked -> filtered=True
        pr_boss = self.client.post(
            "/speaker/probe",
            json={
                "audioBase64": base64.b64encode(_to_wav_bytes(boss_a)).decode("ascii"),
                "sessionId": "chat_1",
                "mode": "balanced",
            },
        )
        self.assertEqual(pr_boss.status_code, 200)
        pb = pr_boss.json()
        self.assertFalse(pb["allowed"])
        self.assertTrue(pb["filtered"])
        self.assertEqual(pb["filterReason"], "speaker_mismatch")

        # 8) POST /speaker/reset unlocks chat_1 and lets rtx_boss lock as the new first speaker
        rst = self.client.post("/speaker/reset", json={"session_id": "chat_1", "reason": "user_switch"})
        self.assertEqual(rst.status_code, 200)
        self.assertEqual(
            rst.json(),
            {"ok": True, "sessionId": "chat_1", "lockState": "unlocked", "reset": True},
        )

        tr4 = self.client.post(
            "/stt/transcribe?session_id=chat_1&neural_vad=true&speaker_lock=true",
            content=_to_wav_bytes(boss_a),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(tr4.status_code, 200)
        t4 = tr4.json()
        self.assertFalse(t4["filtered"])
        self.assertEqual(t4["lockState"], "locked")
        self.assertEqual(len(asr_calls), 3)

        # Now neko_a is rejected against the newly locked rtx_boss!
        tr5 = self.client.post(
            "/stt/transcribe?session_id=chat_1&neural_vad=true&speaker_lock=true",
            content=_to_wav_bytes(neko_a),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(tr5.status_code, 200)
        t5 = tr5.json()
        self.assertTrue(t5["filtered"])
        self.assertEqual(t5["filterReason"], "speaker_mismatch")
        self.assertEqual(len(asr_calls), 3)

        # 9) Empty session_id reset clears all sessions
        rst_all = self.client.post("/speaker/reset", json={})
        self.assertEqual(rst_all.status_code, 200)
        self.assertEqual(rst_all.json()["lockState"], "unlocked")
        st_after = self.client.get("/speaker/status?session_id=chat_1").json()
        self.assertEqual(st_after["lockState"], "unlocked")

    def test_never_touches_metal_lock_and_keepalive_unload_lifecycle(self) -> None:
        # Hold METAL_LOCK while running full TEN-VAD + CAM++ evaluation on another thread.
        # If speaker_gate ever touched METAL_LOCK, this would deadlock.
        server.METAL_LOCK.acquire()
        done_evt = threading.Event()
        result_box: list[speaker_gate.SpeakerGateResult] = []

        def _worker() -> None:
            res = self.engine.speaker_gate.evaluate(
                self.neko_16k[:32000],
                session_id="cpu_only",
                allow_enroll=True,
                neural_vad=True,
                speaker_lock=True,
            )
            result_box.append(res)
            done_evt.set()

        try:
            th = threading.Thread(target=_worker, daemon=True)
            th.start()
            self.assertTrue(done_evt.wait(timeout=5.0), "speaker_gate must never wait on METAL_LOCK")
        finally:
            server.METAL_LOCK.release()

        self.assertEqual(len(result_box), 1)
        self.assertTrue(result_box[0].allowed)
        self.assertTrue(self.engine.speaker_gate.model_loaded())

        # /stt/keepalive syncs speaker_gate.touch()
        prev_used = self.engine.speaker_gate._last_used
        time.sleep(0.02)
        ka = self.client.post("/stt/keepalive")
        self.assertEqual(ka.status_code, 200)
        self.assertGreater(self.engine.speaker_gate._last_used, prev_used)

        # engine.unload() unloads both VAD and CAM++ cleanly
        self.engine.unload()
        self.assertFalse(self.engine.speaker_gate.model_loaded())
        self.assertFalse(self.engine.speaker_gate.vad.is_loaded())
        self.assertIsNone(self.engine.speaker_gate._extractor)


if __name__ == "__main__":
    unittest.main(verbosity=2)
