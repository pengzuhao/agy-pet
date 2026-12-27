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
    voice_data_dir = tmp_dir / "voice_data"
    voice_data_dir.mkdir(parents=True, exist_ok=True)
    with mock.patch.dict(os.environ, {"AGY_PET_VOICE_DATA_DIR": str(voice_data_dir)}):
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
            mgr = SpeakerGateManager(Path(td), voice_data_dir=Path(td))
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
            mgr = SpeakerGateManager(Path(td), voice_data_dir=Path(td))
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

            # 2) If a noisy 1.2s clip creates a bad provisional centroid, 2-3 rejections must NOT
            # allow TV/bystanders to hijack it; only PROVISIONAL_AUTO_RESET_STREAK (4) consecutive
            # clean near-field substantive L2 utterances trigger re-enrollment.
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
                for expected_streak in range(1, speaker_gate.PROVISIONAL_AUTO_RESET_STREAK):
                    r_fail = mgr.evaluate(
                        substantive, session_id="recover_s1", allow_enroll=True, neural_vad=False, speaker_lock=True
                    )
                    self.assertTrue(r_fail.filtered)
                    self.assertEqual(r_fail.rejected_streak, expected_streak)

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
            mgr = SpeakerGateManager(Path(td), max_sessions=3, voice_data_dir=Path(td))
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

    def test_owner_voiceprint_atomic_persist_reload_append_and_near_field_guard(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            vdir = Path(td) / "voice_data"
            with mock.patch.dict(os.environ, {"AGY_PET_VOICE_DATA_DIR": str(vdir)}):
                mgr = SpeakerGateManager(Path(td))
                self.assertEqual(mgr.owner_voiceprint_path, vdir / "owner_voiceprint.json")
                self.assertFalse(mgr.owner_status()["enrolled"])

                # Build 6.0s clean speech-like sine wave (RMS ~ 0.14)
                t = np.arange(int(6.0 * 16000), dtype=np.float32) / 16000.0
                speech_6s = (0.20 * np.sin(2 * np.pi * 240.0 * t)).astype(np.float32)
                e1 = np.zeros(192, dtype=np.float32)
                e1[0] = 1.0
                e2 = np.zeros(192, dtype=np.float32)
                e2[0] = 0.96
                e2[1] = math.sqrt(1.0 - 0.96**2)

                extract_calls: list[int] = []

                def _fake_extract(samples: np.ndarray) -> np.ndarray:
                    extract_calls.append(samples.size)
                    return e1 if len(extract_calls) % 2 == 1 else e2

                with (
                    mock.patch.object(mgr, "speaker_available", return_value=True),
                    mock.patch.object(mgr, "vad_available", return_value=False),
                    mock.patch.object(mgr, "extract_embedding", side_effect=_fake_extract),
                ):
                    st = mgr.enroll_owner(speech_6s, append=False, min_speech_sec=3.0)

                # Multi-window extraction for >= 5.5s speech
                self.assertGreaterEqual(len(extract_calls), 2)
                self.assertTrue(st["ok"])
                self.assertTrue(st["enrolled"])
                self.assertEqual(st["dim"], 192)
                self.assertEqual(st["sampleCount"], 1)
                self.assertGreaterEqual(st["speechSec"], 5.5)
                self.assertGreater(st["rmsRef"], 0.10)
                self.assertEqual(st["model"], "campplus")

                # Verify atomic file, 0600 permissions, exact JSON schema, zero raw audio
                vp_path = vdir / "owner_voiceprint.json"
                self.assertTrue(vp_path.is_file())
                mode_bits = vp_path.stat().st_mode & 0o777
                self.assertEqual(mode_bits, 0o600)
                raw = json.loads(vp_path.read_text(encoding="utf-8"))
                self.assertEqual(raw["version"], 1)
                self.assertEqual(raw["model"], CAMPPLUS_FILENAME)
                self.assertEqual(raw["dim"], 192)
                self.assertEqual(len(raw["embedding"]), 192)
                self.assertAlmostEqual(float(np.linalg.norm(np.asarray(raw["embedding"], dtype=np.float32))), 1.0, places=4)
                self.assertIn("rmsRef", raw)
                self.assertIn("rmsP50", raw)
                self.assertIn("createdAt", raw)
                self.assertIn("updatedAt", raw)
                self.assertNotIn("audio", raw)
                self.assertNotIn("pcm", raw)

                # Reload into a brand-new SpeakerGateManager -> immediately locked at t=0s
                mgr2 = SpeakerGateManager(Path(td))
                st2 = mgr2.status(session_id="fresh_session")
                self.assertTrue(st2["ownerEnrolled"])
                self.assertEqual(st2["lockState"], "locked")
                self.assertEqual(st2["lockSource"], "owner")
                self.assertGreaterEqual(st2["ownerSpeechSec"], 5.5)

                # Near-field RMS sanity guard:
                # 1) Far-field very quiet (< 0.12 * rmsRef) with borderline score (< threshold + 0.06) -> REJECTED
                owner_emb = mgr2._get_owner_snapshot().embedding.copy()
                borderline_score = 0.48  # threshold for 3.0s balanced is 0.45; 0.48 < 0.45 + 0.06
                orth = np.zeros(192, dtype=np.float32)
                orth[5] = 1.0
                e_borderline = speaker_gate._l2_normalize(
                    borderline_score * owner_emb + math.sqrt(1.0 - borderline_score**2) * orth
                )
                quiet_3s = (0.015 * np.sin(2 * np.pi * 240.0 * np.arange(int(3.0 * 16000)) / 16000.0)).astype(np.float32)
                with (
                    mock.patch.object(mgr2, "speaker_available", return_value=True),
                    mock.patch.object(mgr2, "vad_available", return_value=False),
                    mock.patch.object(mgr2, "extract_embedding", return_value=e_borderline),
                ):
                    r_far = mgr2.evaluate(quiet_3s, session_id="nf_s1", mode="balanced", neural_vad=False, speaker_lock=True)
                self.assertFalse(r_far.allowed)
                self.assertTrue(r_far.filtered)
                self.assertEqual(r_far.filter_reason, "speaker_mismatch")
                self.assertEqual(r_far.lock_source, "owner")

                # 2) Quiet utterance with CLEAR high cosine score (>= threshold + 0.06) -> ALLOWED
                with (
                    mock.patch.object(mgr2, "speaker_available", return_value=True),
                    mock.patch.object(mgr2, "vad_available", return_value=False),
                    mock.patch.object(mgr2, "extract_embedding", return_value=owner_emb),
                ):
                    r_whisper = mgr2.evaluate(quiet_3s, session_id="nf_s1", mode="balanced", neural_vad=False, speaker_lock=True)
                self.assertTrue(r_whisper.allowed)
                self.assertFalse(r_whisper.filtered)

                # Append mode increments sampleCount & accumulates speechSec
                speech_4s = (0.18 * np.sin(2 * np.pi * 240.0 * np.arange(int(4.0 * 16000)) / 16000.0)).astype(np.float32)
                with (
                    mock.patch.object(mgr2, "speaker_available", return_value=True),
                    mock.patch.object(mgr2, "vad_available", return_value=False),
                    mock.patch.object(mgr2, "extract_embedding", return_value=e2),
                ):
                    st_app = mgr2.enroll_owner(speech_4s, append=True, min_speech_sec=3.0)
                self.assertEqual(st_app["sampleCount"], 2)
                self.assertGreaterEqual(st_app["speechSec"], 9.5)

                # Delete clears file & resets state
                del_res = mgr2.delete_owner()
                self.assertEqual(del_res, {"ok": True, "enrolled": False, "deleted": True})
                self.assertFalse(vp_path.exists())
                self.assertFalse(mgr2.owner_status()["enrolled"])
                self.assertEqual(mgr2.status(session_id="fresh_session")["lockState"], "unlocked")

    def test_matches_guest_wake_leading_window_fillers_and_boundaries(self) -> None:
        aliases = ["Claude 大小姐", "Claude", "大小姐", "千问娘", "千问", "小宠物", "桌宠"]
        ok, kw = speaker_gate.matches_guest_wake("嘿，你好，千问帮我看一下天气", aliases)
        self.assertTrue(ok)
        self.assertEqual(kw, "千问")

        ok2, kw2 = speaker_gate.matches_guest_wake("Hey, Claude 大小姐, check this PR", aliases)
        self.assertTrue(ok2)
        self.assertEqual(kw2, "Claude 大小姐")

        # Beyond leading 14-rune window must NOT match
        ok_late, _ = speaker_gate.matches_guest_wake(
            "今天我们来聊聊人工智能大模型的发展历史和未来趋势顺便提一下千问", aliases
        )
        self.assertFalse(ok_late)

        # ASCII word boundary guard
        ok_word, _ = speaker_gate.matches_guest_wake("unclauded speech here", aliases)
        self.assertFalse(ok_word)

    def test_guest_wake_near_field_and_replay_guards_plus_30s_ttl_and_owner_priority(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            vdir = Path(td) / "voice_data"
            with mock.patch.dict(os.environ, {"AGY_PET_VOICE_DATA_DIR": str(vdir)}):
                mgr = SpeakerGateManager(Path(td))
                e_owner = np.zeros(192, dtype=np.float32)
                e_owner[0] = 1.0
                e_guest = np.zeros(192, dtype=np.float32)
                e_guest[1] = 1.0
                e_other = np.zeros(192, dtype=np.float32)
                e_other[2] = 1.0

                t = np.arange(int(6.0 * 16000), dtype=np.float32) / 16000.0
                owner_enroll = (0.20 * np.sin(2 * np.pi * 240.0 * t)).astype(np.float32)  # rms ~ 0.141
                with (
                    mock.patch.object(mgr, "speaker_available", return_value=True),
                    mock.patch.object(mgr, "vad_available", return_value=False),
                    mock.patch.object(mgr, "extract_embedding", return_value=e_owner),
                ):
                    mgr.enroll_owner(owner_enroll, min_speech_sec=3.0)

                # 1) Far-field quiet guest (< 0.22 * 0.141 = 0.031) is NOT granted guest_wake_candidate
                far_guest = (0.025 * np.sin(2 * np.pi * 260.0 * np.arange(int(2.0 * 16000)) / 16000.0)).astype(np.float32)
                with (
                    mock.patch.object(mgr, "speaker_available", return_value=True),
                    mock.patch.object(mgr, "vad_available", return_value=False),
                    mock.patch.object(mgr, "extract_embedding", return_value=e_guest),
                    mock.patch.object(mgr, "_check_guest_wake_replay_blocked", return_value=False),
                ):
                    r_far = mgr.evaluate(
                        far_guest, session_id="gw1", neural_vad=False, speaker_lock=True, allow_guest_wake=True
                    )
                self.assertTrue(r_far.filtered)
                self.assertFalse(r_far.guest_wake_candidate)

                # 2) Near-field guest blocked when high-confidence replay detector flags it
                near_guest = (0.16 * np.sin(2 * np.pi * 260.0 * np.arange(int(2.0 * 16000)) / 16000.0)).astype(np.float32)
                with (
                    mock.patch.object(mgr, "speaker_available", return_value=True),
                    mock.patch.object(mgr, "vad_available", return_value=False),
                    mock.patch.object(mgr, "extract_embedding", return_value=e_guest),
                    mock.patch.object(mgr, "_check_guest_wake_replay_blocked", return_value=True),
                ):
                    r_rep = mgr.evaluate(
                        near_guest, session_id="gw1", neural_vad=False, speaker_lock=True, allow_guest_wake=True
                    )
                self.assertTrue(r_rep.filtered)
                self.assertFalse(r_rep.guest_wake_candidate)

                # 3) Near-field live guest gets guest_wake_candidate=True, promotes to 30s guest window
                with (
                    mock.patch.object(mgr, "speaker_available", return_value=True),
                    mock.patch.object(mgr, "vad_available", return_value=False),
                    mock.patch.object(mgr, "extract_embedding", return_value=e_guest),
                    mock.patch.object(mgr, "_check_guest_wake_replay_blocked", return_value=False),
                ):
                    r_cand = mgr.evaluate(
                        near_guest, session_id="gw1", neural_vad=False, speaker_lock=True, allow_guest_wake=True
                    )
                self.assertTrue(r_cand.filtered)
                self.assertTrue(r_cand.guest_wake_candidate)

                promo = mgr.promote_pending_guest("gw1")
                self.assertTrue(promo["promoted"])
                self.assertEqual(mgr.status("gw1")["lockState"], "guest_active")
                self.assertEqual(mgr.status("gw1")["lockSource"], "guest_window")

                # 4) Same guest passes follow-up without needing wake word; third speaker still rejected
                with (
                    mock.patch.object(mgr, "speaker_available", return_value=True),
                    mock.patch.object(mgr, "vad_available", return_value=False),
                    mock.patch.object(mgr, "extract_embedding", return_value=e_guest),
                ):
                    r_fu = mgr.evaluate(near_guest, session_id="gw1", neural_vad=False, speaker_lock=True)
                self.assertTrue(r_fu.allowed)
                self.assertFalse(r_fu.filtered)
                self.assertEqual(r_fu.lock_state, "guest_active")
                self.assertEqual(r_fu.lock_source, "guest_window")

                with (
                    mock.patch.object(mgr, "speaker_available", return_value=True),
                    mock.patch.object(mgr, "vad_available", return_value=False),
                    mock.patch.object(mgr, "extract_embedding", return_value=e_other),
                ):
                    r_other = mgr.evaluate(near_guest, session_id="gw1", neural_vad=False, speaker_lock=True)
                self.assertTrue(r_other.filtered)

                # 5) Owner ALWAYS passes during active guest window (never locked out!)
                with (
                    mock.patch.object(mgr, "speaker_available", return_value=True),
                    mock.patch.object(mgr, "vad_available", return_value=False),
                    mock.patch.object(mgr, "extract_embedding", return_value=e_owner),
                ):
                    r_own = mgr.evaluate(near_guest, session_id="gw1", neural_vad=False, speaker_lock=True)
                self.assertTrue(r_own.allowed)
                self.assertEqual(r_own.lock_state, "locked")
                self.assertEqual(r_own.lock_source, "owner")

                # 6) Expiry after 30s TTL revokes guest window automatically
                with mgr._sessions_lock:
                    mgr._sessions["gw1"].guest_expires_at = time.monotonic() - 1.0
                with (
                    mock.patch.object(mgr, "speaker_available", return_value=True),
                    mock.patch.object(mgr, "vad_available", return_value=False),
                    mock.patch.object(mgr, "extract_embedding", return_value=e_guest),
                ):
                    r_exp = mgr.evaluate(near_guest, session_id="gw1", neural_vad=False, speaker_lock=True)
                self.assertTrue(r_exp.filtered)
                self.assertEqual(mgr.status("gw1")["lockState"], "locked")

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

        # 5) Short vocal fragment (<0.35s) while locked MUST fail closed (never bypass CAM++ unverified)
        prev_enrolled = r4.enrolled_speech_sec
        tiny_clip = sp[: int(0.24 * 16000)]
        r5 = mgr.evaluate(tiny_clip, session_id="life1", allow_enroll=True, neural_vad=False)
        self.assertTrue(r5.has_speech)
        self.assertLess(r5.speech_sec, 0.35)
        self.assertFalse(r5.allowed)
        self.assertTrue(r5.filtered)
        self.assertEqual(r5.filter_reason, "too_short_unverified")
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

    def test_owner_enroll_http_insufficient_speech_t0_lock_guest_bypass_and_delete(self) -> None:
        asr_calls: list[int] = []

        def _fake_transcribe(*args, **kwargs):
            asr_calls.append(1)
            return {
                "ok": True,
                "text": "主人识别成功",
                "raw_text": "主人识别成功",
                "rawText": "主人识别成功",
                "language": "zh",
                "duration_ms": 2400,
                "trimmed_ms": 100,
                "engine": "qwen3_asr",
                "degraded": False,
                "latency_ms": 10,
                "backend": "qwen3_asr",
                "durationSec": 2.4,
                "latencyMs": 10,
                "emotion": "",
            }

        self.engine.stt.transcribe = mock.MagicMock(side_effect=_fake_transcribe)

        # Build >= 6.0s clean owner speech from neko_sweet (concatenated twice if shorter than 6.5s)
        vad_neko = self.engine.speaker_gate.vad.extract_speech(self.neko_16k)
        self.assertTrue(vad_neko.has_speech)
        neko_voiced = vad_neko.speech_samples
        neko_enroll_audio = (
            neko_voiced
            if neko_voiced.size >= int(6.5 * 16000)
            else np.concatenate([neko_voiced, neko_voiced])
        )[: int(7.0 * 16000)]
        neko_test = neko_voiced[: int(2.6 * 16000)]
        boss_test = self.boss_16k[: int(3.0 * 16000)]

        # 1) Initial GET /speaker/owner/status -> not enrolled, available=True
        st0 = self.client.get("/speaker/owner/status")
        self.assertEqual(st0.status_code, 200)
        d0 = st0.json()
        self.assertTrue(d0["ok"])
        self.assertFalse(d0["enrolled"])
        self.assertTrue(d0["available"])
        self.assertEqual(d0["model"], "campplus")

        # 2) POST /speaker/owner/enroll with < 3.0s speech -> HTTP 400 insufficient_speech
        short_clip = neko_voiced[: int(1.1 * 16000)]
        bad_enroll = self.client.post(
            "/speaker/owner/enroll?sample_rate=16000&min_speech_sec=3.0",
            content=_to_wav_bytes(short_clip),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(bad_enroll.status_code, 400)
        bad_json = bad_enroll.json()
        self.assertFalse(bad_json["ok"])
        self.assertEqual(bad_json["code"], "insufficient_speech")
        self.assertLess(bad_json["speechSec"], 3.0)

        # 3) POST /speaker/owner/enroll with >= 6s owner speech -> HTTP 200 enrolled=True, persisted on disk
        ok_enroll = self.client.post(
            "/speaker/owner/enroll?sample_rate=16000",
            content=_to_wav_bytes(neko_enroll_audio),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(ok_enroll.status_code, 200)
        en = ok_enroll.json()
        self.assertTrue(en["ok"])
        self.assertTrue(en["enrolled"])
        self.assertEqual(en["dim"], 192)
        self.assertGreaterEqual(en["speechSec"], 5.5)
        self.assertEqual(en["sampleCount"], 1)
        self.assertGreater(en["rmsRef"], 0.0)
        self.assertEqual(en["model"], "campplus")

        vp_path = self.engine.speaker_gate.owner_voiceprint_path
        self.assertTrue(vp_path.is_file())
        saved_before_chat = json.loads(vp_path.read_text(encoding="utf-8"))["embedding"]

        # 4) Brand-new session starts IMMEDIATELY locked from t=0s against owner!
        sp_st = self.client.get("/speaker/status?session_id=brand_new_t0").json()
        self.assertTrue(sp_st["ownerEnrolled"])
        self.assertEqual(sp_st["lockState"], "locked")
        self.assertEqual(sp_st["lockSource"], "owner")
        self.assertGreaterEqual(sp_st["ownerSpeechSec"], 5.5)

        # Bystander rtx_boss on brand-new session at t=0s is IMMEDIATELY rejected (short-circuits ASR)
        r_boss = self.client.post(
            "/stt/transcribe?session_id=brand_new_t0&neural_vad=true&speaker_lock=true",
            content=_to_wav_bytes(boss_test),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_boss.status_code, 200)
        jb = r_boss.json()
        self.assertTrue(jb["filtered"])
        self.assertEqual(jb["filterReason"], "speaker_mismatch")
        self.assertEqual(jb["lockState"], "locked")
        self.assertEqual(jb["lockSource"], "owner")
        self.assertTrue(jb["ownerEnrolled"])
        self.assertEqual(len(asr_calls), 0)

        # Owner neko_sweet on brand-new session at t=0s PASSES & never overwrites persisted centroid
        r_owner = self.client.post(
            "/stt/transcribe?session_id=brand_new_t0&neural_vad=true&speaker_lock=true",
            content=_to_wav_bytes(neko_test),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_owner.status_code, 200)
        jo = r_owner.json()
        self.assertFalse(jo["filtered"])
        self.assertEqual(jo["text"], "主人识别成功")
        self.assertEqual(jo["lockState"], "locked")
        self.assertEqual(jo["lockSource"], "owner")
        self.assertTrue(jo["ownerEnrolled"])
        self.assertEqual(len(asr_calls), 1)
        saved_after_chat = json.loads(vp_path.read_text(encoding="utf-8"))["embedding"]
        self.assertEqual(saved_before_chat, saved_after_chat)

        # 5) guest_bypass=true: bystander speech passes, BUT pure silence/noise is STILL filtered by Neural VAD!
        r_guest_boss = self.client.post(
            "/stt/transcribe?session_id=brand_new_t0&neural_vad=true&speaker_lock=true&guest_bypass=true",
            content=_to_wav_bytes(boss_test),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_guest_boss.status_code, 200)
        jgb = r_guest_boss.json()
        self.assertFalse(jgb["filtered"])
        self.assertEqual(jgb["lockState"], "guest_bypass")
        self.assertEqual(jgb["lockSource"], "guest")
        self.assertTrue(jgb["ownerEnrolled"])
        self.assertEqual(len(asr_calls), 2)

        r_guest_sil = self.client.post(
            "/stt/transcribe?session_id=brand_new_t0&neural_vad=true&speaker_lock=true&guest_bypass=true",
            content=_to_wav_bytes(np.zeros(24000, dtype=np.float32)),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_guest_sil.status_code, 200)
        jgs = r_guest_sil.json()
        self.assertTrue(jgs["filtered"])
        self.assertEqual(jgs["filterReason"], "non_speech")
        self.assertEqual(jgs["lockState"], "guest_bypass")
        self.assertEqual(jgs["lockSource"], "guest")
        self.assertEqual(len(asr_calls), 2)

        # Probe with guest_bypass=true also allows bystander speech
        r_probe_guest = self.client.post(
            "/speaker/probe?session_id=brand_new_t0&guest_bypass=true",
            content=_to_wav_bytes(boss_test),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_probe_guest.status_code, 200)
        jpg = r_probe_guest.json()
        self.assertTrue(jpg["allowed"])
        self.assertFalse(jpg["filtered"])
        self.assertEqual(jpg["lockState"], "guest_bypass")
        self.assertEqual(jpg["lockSource"], "guest")

        # 6) JSON audioBase64 enroll with append=true increments sampleCount
        r_append = self.client.post(
            "/speaker/owner/enroll",
            json={
                "audioBase64": base64.b64encode(_to_wav_bytes(neko_enroll_audio[: int(4.0 * 16000)])).decode("ascii"),
                "sample_rate": 16000,
                "append": True,
                "min_speech_sec": 3.0,
            },
        )
        self.assertEqual(r_append.status_code, 200)
        self.assertEqual(r_append.json()["sampleCount"], 2)

        # 7) DELETE /speaker/owner removes file and restores dynamic first-speaker session lock
        r_del = self.client.delete("/speaker/owner")
        self.assertEqual(r_del.status_code, 200)
        self.assertEqual(r_del.json(), {"ok": True, "enrolled": False, "deleted": True})
        self.assertFalse(vp_path.exists())

        st_after_del = self.client.get("/speaker/status?session_id=dyn_after_del").json()
        self.assertFalse(st_after_del["ownerEnrolled"])
        self.assertEqual(st_after_del["lockState"], "unlocked")

        # Dynamic first-speaker lock: rtx_boss locks dynamically with lockSource="session"
        r_dyn = self.client.post(
            "/stt/transcribe?session_id=dyn_after_del&neural_vad=true&speaker_lock=true",
            content=_to_wav_bytes(boss_test),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_dyn.status_code, 200)
        jdyn = r_dyn.json()
        self.assertFalse(jdyn["filtered"])
        self.assertEqual(jdyn["lockState"], "locked")
        self.assertEqual(jdyn["lockSource"], "session")
        self.assertFalse(jdyn["ownerEnrolled"])

        # POST /speaker/owner/delete alias also works cleanly
        r_del_alias = self.client.post("/speaker/owner/delete")
        self.assertEqual(r_del_alias.status_code, 200)
        self.assertEqual(r_del_alias.json(), {"ok": True, "enrolled": False, "deleted": True})

    def test_http_guest_wake_promote_followup_and_reset_real_models(self) -> None:
        # Enroll neko_sweet as persistent owner
        vad_neko = self.engine.speaker_gate.vad.extract_speech(self.neko_16k)
        neko_voiced = vad_neko.speech_samples
        neko_enroll = (
            neko_voiced
            if neko_voiced.size >= int(6.0 * 16000)
            else np.concatenate([neko_voiced, neko_voiced])
        )[: int(6.5 * 16000)]
        r_en = self.client.post(
            "/speaker/owner/enroll?sample_rate=16000",
            content=_to_wav_bytes(neko_enroll),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_en.status_code, 200)

        transcript_box = ["无关的旁人闲聊内容"]

        def _fake_transcribe(*args, **kwargs):
            txt = transcript_box[0]
            return {
                "ok": True,
                "text": txt,
                "raw_text": txt,
                "rawText": txt,
                "language": "zh",
                "duration_ms": 2500,
                "trimmed_ms": 100,
                "engine": "qwen3_asr",
                "degraded": False,
                "latency_ms": 10,
                "backend": "qwen3_asr",
                "durationSec": 2.5,
                "latencyMs": 10,
                "emotion": "",
            }

        self.engine.stt.transcribe = mock.MagicMock(side_effect=_fake_transcribe)
        boss_clip = self.boss_16k[: int(2.8 * 16000)]
        neko_clip = neko_voiced[: int(2.4 * 16000)]

        # 1) Bystander says non-wake chatter -> rejected (filtered=True, text="")
        r1 = self.client.post(
            "/stt/transcribe?session_id=gw_http&neural_vad=true&speaker_lock=true&guest_wake_enabled=true&guest_wake_words=千问,小宠物",
            content=_to_wav_bytes(boss_clip),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r1.status_code, 200)
        j1 = r1.json()
        self.assertTrue(j1["filtered"])
        self.assertEqual(j1["filterReason"], "speaker_mismatch")
        self.assertEqual(j1["text"], "")

        # 2) Bystander calls wake word -> promoted to 30s guest_active window!
        transcript_box[0] = "嘿，千问帮我看下明天天气"
        r2 = self.client.post(
            "/stt/transcribe?session_id=gw_http&neural_vad=true&speaker_lock=true&guest_wake_enabled=true&guest_wake_words=千问,小宠物",
            content=_to_wav_bytes(boss_clip),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r2.status_code, 200)
        j2 = r2.json()
        self.assertFalse(j2["filtered"])
        self.assertEqual(j2["text"], "嘿，千问帮我看下明天天气")
        self.assertEqual(j2["lockState"], "guest_active")
        self.assertEqual(j2["lockSource"], "guest_window")
        self.assertEqual(j2["guestWakeMatched"], "千问")

        # 3) Follow-up from same guest WITHOUT wake word passes during 30s TTL
        transcript_box[0] = "那后天呢？"
        r3 = self.client.post(
            "/stt/transcribe?session_id=gw_http&neural_vad=true&speaker_lock=true&guest_wake_enabled=true&guest_wake_words=千问,小宠物",
            content=_to_wav_bytes(boss_clip),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r3.status_code, 200)
        j3 = r3.json()
        self.assertFalse(j3["filtered"])
        self.assertEqual(j3["text"], "那后天呢？")
        self.assertEqual(j3["lockState"], "guest_active")
        self.assertEqual(j3["lockSource"], "guest_window")

        # 4) Owner still passes immediately while guest window is active
        transcript_box[0] = "主人插话测试"
        r4 = self.client.post(
            "/stt/transcribe?session_id=gw_http&neural_vad=true&speaker_lock=true&guest_wake_enabled=true&guest_wake_words=千问,小宠物",
            content=_to_wav_bytes(neko_clip),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r4.status_code, 200)
        j4 = r4.json()
        self.assertFalse(j4["filtered"])
        self.assertEqual(j4["lockState"], "locked")
        self.assertEqual(j4["lockSource"], "owner")

        # 5) POST /speaker/reset clears active guest window immediately back to owner-only
        rst = self.client.post("/speaker/reset", json={"session_id": "gw_http", "reason": "manual_lock"})
        self.assertEqual(rst.status_code, 200)
        self.assertEqual(self.client.get("/speaker/status?session_id=gw_http").json()["lockState"], "locked")

        transcript_box[0] = "没喊名字的追问"
        r5 = self.client.post(
            "/stt/transcribe?session_id=gw_http&neural_vad=true&speaker_lock=true&guest_wake_enabled=true&guest_wake_words=千问,小宠物",
            content=_to_wav_bytes(boss_clip),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r5.status_code, 200)
        self.assertTrue(r5.json()["filtered"])

    def test_sliding_window_overlap_slicing_separates_owner_and_bystander(self) -> None:
        # Enroll neko_sweet as persistent owner
        vad_neko = self.engine.speaker_gate.vad.extract_speech(self.neko_16k)
        vad_boss = self.engine.speaker_gate.vad.extract_speech(self.boss_16k)
        neko_v = vad_neko.speech_samples
        boss_v = vad_boss.speech_samples
        neko_enroll = (
            neko_v if neko_v.size >= int(6.0 * 16000) else np.concatenate([neko_v, neko_v])
        )[: int(6.5 * 16000)]

        r_en = self.client.post(
            "/speaker/owner/enroll?sample_rate=16000",
            content=_to_wav_bytes(neko_enroll),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_en.status_code, 200)

        # Build mixed utterance: 2.5s bystander (rtx_boss) + 2.0s owner (neko_sweet) = 4.5s total
        # Same RMS level so near-field segment selector keeps both and sliding-window slicing must isolate owner!
        boss_part = boss_v[: int(2.5 * 16000)].copy()
        neko_part = neko_v[: int(2.0 * 16000)].copy()
        target_rms = 0.12
        boss_part *= target_rms / max(float(np.sqrt(np.mean(boss_part * boss_part))), 1e-6)
        neko_part *= target_rms / max(float(np.sqrt(np.mean(neko_part * neko_part))), 1e-6)
        mixed = np.concatenate([boss_part, neko_part]).astype(np.float32)

        seen_samples_len: list[int] = []

        def _fake_transcribe(*args, **kwargs):
            pre = kwargs.get("predecoded_samples")
            if pre is not None:
                seen_samples_len.append(int(pre.size))
            return {
                "ok": True,
                "text": "只有主人的片段",
                "raw_text": "只有主人的片段",
                "rawText": "只有主人的片段",
                "language": "zh",
                "duration_ms": 2000,
                "trimmed_ms": 0,
                "engine": "qwen3_asr",
                "degraded": False,
                "latency_ms": 11,
                "backend": "qwen3_asr",
                "durationSec": 2.0,
                "latencyMs": 11,
                "emotion": "",
            }

        self.engine.stt.transcribe = mock.MagicMock(side_effect=_fake_transcribe)

        r_mix = self.client.post(
            "/stt/transcribe?session_id=slice_s1&neural_vad=true&speaker_lock=true",
            content=_to_wav_bytes(mixed),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_mix.status_code, 200)
        jm = r_mix.json()
        self.assertFalse(jm["filtered"], f"owner segment inside mixed clip should be rescued by overlap slicing: {jm}")
        self.assertTrue(jm["overlapSliced"], f"expected overlapSliced=True on mixed clip: {jm}")
        self.assertEqual(jm["text"], "只有主人的片段")
        self.assertEqual(len(seen_samples_len), 1)
        # ASR must receive ONLY the sliced owner audio (significantly shorter than full 4.5s mixed audio!)
        self.assertLess(seen_samples_len[0], int(mixed.size * 0.75))
        self.assertGreaterEqual(seen_samples_len[0], int(0.75 * 16000))

    def test_voxlock_l3_gated_simultaneous_overlap_and_ref_lifecycle(self) -> None:
        mgr = self.engine.speaker_gate
        if not mgr.tse.voxlock_available():
            self.skipTest("Requires installed sherpa-onnx-voxlock-int8 weights")

        vad_neko = mgr.vad.extract_speech(self.neko_16k)
        vad_boss = mgr.vad.extract_speech(self.boss_16k)
        neko_v = vad_neko.speech_samples
        boss_v = vad_boss.speech_samples
        # Use second half for enrollment, first half for held-out simultaneous overlap test
        neko_enroll = (
            neko_v[int(2.8 * 16000) :]
            if neko_v.size >= int(8.8 * 16000)
            else np.concatenate([neko_v, neko_v])
        )[: int(6.2 * 16000)]

        # 1) Enroll owner -> creates BOTH owner_voiceprint.json AND owner_voxlock_ref.wav (0600)
        r_en = self.client.post(
            "/speaker/owner/enroll?sample_rate=16000",
            content=_to_wav_bytes(neko_enroll),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_en.status_code, 200)
        en = r_en.json()
        self.assertTrue(en["enrolled"])
        self.assertTrue(en["voxlockAvailable"])
        self.assertTrue(en["voxlockRefReady"])
        self.assertTrue(mgr.owner_voiceprint_path.is_file())
        self.assertTrue(mgr.owner_voxlock_ref_path.is_file())
        self.assertEqual(mgr.owner_voxlock_ref_path.stat().st_mode & 0o777, 0o600)

        asr_samples: list[np.ndarray] = []

        def _fake_transcribe(*args, **kwargs):
            pre = kwargs.get("predecoded_samples")
            if pre is not None:
                asr_samples.append(pre.copy())
            return {
                "ok": True,
                "text": "同秒分离成功",
                "raw_text": "同秒分离成功",
                "rawText": "同秒分离成功",
                "language": "zh",
                "duration_ms": 2500,
                "trimmed_ms": 0,
                "engine": "qwen3_asr",
                "degraded": False,
                "latency_ms": 9,
                "backend": "qwen3_asr",
                "durationSec": 2.5,
                "latencyMs": 9,
                "emotion": "",
            }

        self.engine.stt.transcribe = mock.MagicMock(side_effect=_fake_transcribe)

        # 2) Clean solo owner speech -> 0 ms VoxLock overhead (tse.extract NEVER called!)
        neko_solo = neko_v[: int(2.6 * 16000)].copy()
        with mock.patch.object(mgr.tse, "extract", wraps=mgr.tse.extract) as spy_extract:
            r_clean = self.client.post(
                "/stt/transcribe?session_id=vox_s1&neural_vad=true&speaker_lock=true&overlap_sep=true",
                content=_to_wav_bytes(neko_solo),
                headers={"content-type": "audio/wav"},
            )
            self.assertEqual(r_clean.status_code, 200)
            jc = r_clean.json()
            self.assertFalse(jc["filtered"])
            self.assertFalse(jc["tseApplied"])
            self.assertEqual(spy_extract.call_count, 0)

        # 3) Pure bystander -> rejected, VoxLock does NOT falsely accept
        boss_solo = boss_v[: int(2.6 * 16000)].copy()
        r_byst = self.client.post(
            "/stt/transcribe?session_id=vox_s1&neural_vad=true&speaker_lock=true&overlap_sep=true",
            content=_to_wav_bytes(boss_solo),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_byst.status_code, 200)
        jb = r_byst.json()
        self.assertTrue(jb["filtered"])
        self.assertFalse(jb["tseApplied"])

        # 4) 0 dB simultaneous same-second overlap (owner + bystander at equal RMS) -> VoxLock rescues!
        mix_len = min(neko_solo.size, boss_solo.size, int(2.6 * 16000))
        a = neko_solo[:mix_len].copy()
        b = boss_solo[:mix_len].copy()
        a *= 0.14 / max(float(np.sqrt(np.mean(a * a))), 1e-6)
        b *= 0.14 / max(float(np.sqrt(np.mean(b * b))), 1e-6)
        sim_mix = np.clip(a + b, -0.98, 0.98).astype(np.float32)

        # L1 probe MUST NOT run VoxLock
        with mock.patch.object(mgr.tse, "extract", wraps=mgr.tse.extract) as spy_probe:
            r_pr = self.client.post(
                "/speaker/probe?session_id=vox_s1",
                content=_to_wav_bytes(sim_mix),
                headers={"content-type": "audio/wav"},
            )
            self.assertEqual(r_pr.status_code, 200)
            self.assertEqual(spy_probe.call_count, 0)

        # L2 /stt/transcribe with overlap_sep=true rescues simultaneous 0 dB overlap via VoxLock!
        r_sim = self.client.post(
            "/stt/transcribe?session_id=vox_s1&neural_vad=true&speaker_lock=true&overlap_sep=true&lock_mode=strict",
            content=_to_wav_bytes(sim_mix),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(r_sim.status_code, 200)
        js = r_sim.json()
        self.assertFalse(js["filtered"], f"VoxLock L3 should rescue 0 dB simultaneous overlap: {js}")
        self.assertTrue(js["tseApplied"], f"expected tseApplied=True on 0 dB overlap: {js}")
        self.assertEqual(js["tseBackend"], "sherpa_voxlock")
        self.assertGreater(js["tseLatencyMs"], 0)
        self.assertGreaterEqual(js["speakerScore"], js["threshold"])
        self.assertEqual(js["text"], "同秒分离成功")

        # 5) DELETE /speaker/owner removes BOTH owner_voiceprint.json AND owner_voxlock_ref.wav
        r_del = self.client.delete("/speaker/owner")
        self.assertEqual(r_del.status_code, 200)
        self.assertFalse(mgr.owner_voiceprint_path.exists())
        self.assertFalse(mgr.owner_voxlock_ref_path.exists())
        st_after = self.client.get("/speaker/owner/status").json()
        self.assertFalse(st_after["enrolled"])
        self.assertFalse(st_after["voxlockRefReady"])


class MultiSpeakerDetectionUnitTests(unittest.TestCase):
    def test_detect_multi_speaker_distinguishes_single_vs_two_speakers(self) -> None:
        mgr = SpeakerGateManager(models_dir=Path(tempfile.mkdtemp(prefix="agypet-ms-")))
        # 3.0s speech buffer: first half freq A, second half freq B
        sr = 16000
        t = np.linspace(0, 1.5, int(1.5 * sr), endpoint=False, dtype=np.float32)
        seg_a = (0.15 * np.sin(2.0 * np.pi * 220.0 * t)).astype(np.float32)
        seg_b = (0.15 * np.sin(2.0 * np.pi * 520.0 * t)).astype(np.float32)
        single = np.concatenate([seg_a, seg_a])
        two_speakers = np.concatenate([seg_a, seg_b])

        vec_a = np.zeros(192, dtype=np.float32)
        vec_a[0] = 1.0
        vec_b = np.zeros(192, dtype=np.float32)
        vec_b[1] = 1.0

        def fake_embed(win: np.ndarray) -> np.ndarray:
            # Distinguish seg_a (220Hz) vs seg_b (520Hz) via FFT peak bin
            spec = np.abs(np.fft.rfft(win))
            freqs = np.fft.rfftfreq(win.size, d=1.0 / sr)
            peak_hz = float(freqs[int(np.argmax(spec))])
            return vec_a if peak_hz < 350.0 else vec_b

        with (
            mock.patch.object(mgr, "speaker_available", return_value=True),
            mock.patch.object(mgr, "extract_embedding", side_effect=fake_embed),
        ):
            multi_single, count_single = mgr._detect_multi_speaker(single)
            self.assertFalse(multi_single)
            self.assertEqual(count_single, 1)

            multi_two, count_two = mgr._detect_multi_speaker(two_speakers)
            self.assertTrue(multi_two)
            self.assertGreaterEqual(count_two, 2)

            # Evaluate under guest_bypass with source="chat" surfaces multiSpeakerDetected=True
            res_chat = mgr.evaluate(
                two_speakers,
                session_id="chat-ms-1",
                neural_vad=False,
                speaker_lock=True,
                guest_bypass=True,
                source="chat",
            )
            self.assertFalse(res_chat.filtered)
            self.assertTrue(res_chat.multi_speaker_detected)
            self.assertGreaterEqual(res_chat.distinct_speakers, 2)
            fields = res_chat.to_stt_fields()
            self.assertTrue(fields["multiSpeakerDetected"])
            self.assertGreaterEqual(fields["distinctSpeakers"], 2)

            # Non-chat source (ptt) skips multi-speaker detection
            res_ptt = mgr.evaluate(
                two_speakers,
                session_id="ptt-ms-1",
                neural_vad=False,
                speaker_lock=False,
                guest_bypass=True,
                source="ptt",
            )
            self.assertFalse(res_ptt.multi_speaker_detected)


if __name__ == "__main__":
    unittest.main(verbosity=2)
