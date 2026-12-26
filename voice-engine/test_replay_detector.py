#!/usr/bin/env python3
"""Unit tests for CPU-only VPIO PA replay detector (`replay_detector.py`).

Covers:
  1. Edge cases: empty audio, silence, near-zero noise, NaN/Inf, stereo & 48kHz resampling
  2. Short-utterance safety: <0.5s and <0.8s audio yields low confidence and zero soft boost
  3. `soft_threshold_boost` gating (`confidence >= 0.60`, `replay_score >= 0.72`, cap `+0.08`)
  4. Live vs. simulated phone/laptop VPIO playback separation (uncalibrated & calibrated)
  5. Partial `owner_baseline` dicts (e.g. only `rms_ref`, `hf_ratio_ref`, `mod_depth_ref`)
  6. CPU latency budget (<25 ms per utterance)
  7. Pure-NumPy fallback when `scipy` is absent
  8. Optional ONNX PA slot: graceful fallback & mocked CPUExecutionProvider invocation
  9. End-to-end `scripts/eval_replay_vpio.py eval` subcommand smoke check
"""

from __future__ import annotations

import contextlib
import io
import json
import math
import os
import sys
import tempfile
import time
import types
import unittest
from pathlib import Path
from unittest import mock

import numpy as np

BASE_DIR = Path(__file__).resolve().parent
REPO_ROOT = BASE_DIR.parent
SCRIPTS_DIR = REPO_ROOT / "scripts"

for p in (str(BASE_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import replay_detector  # noqa: E402
from replay_detector import (  # noqa: E402
    DEFAULT_SAMPLE_RATE,
    ReplayDetector,
    ReplayResult,
    soft_threshold_boost,
)
import eval_replay_vpio  # noqa: E402


def _make_synthetic_speech(duration_sec: float = 2.5, sr: int = DEFAULT_SAMPLE_RATE, seed: int = 7) -> np.ndarray:
    """Create a voiced, syllable-modulated synthetic speech-like signal (for fallback tests)."""
    rng = np.random.default_rng(seed)
    n = int(round(duration_sec * sr))
    t = np.arange(n, dtype=np.float64) / float(sr)
    # 4 Hz syllable modulation with crisp pauses between syllables
    syll = np.maximum(0.0, np.sin(2.0 * math.pi * 3.8 * t)) ** 1.6
    # Harmonic glottal series (F0 ~ 165 Hz) up to 7 kHz + fricative bursts
    f0 = 165.0 + 18.0 * np.sin(2.0 * math.pi * 1.1 * t)
    phase = np.cumsum(2.0 * math.pi * f0 / float(sr))
    sig = np.zeros(n, dtype=np.float64)
    for k in range(1, 36):
        amp = 1.0 / (k ** 1.15)
        sig += amp * np.sin(k * phase)
    fric = rng.standard_normal(n) * 0.12 * (np.sin(2.0 * math.pi * 7.5 * t) > 0.65)
    y = (sig / (np.max(np.abs(sig)) + 1e-6)) * syll * 0.5 + fric * syll
    return y.astype(np.float32)


def _load_public_test_clips() -> list[tuple[str, np.ndarray]]:
    """Load 2-3 public voice clips from voices.json if present, else synthetic."""
    refs = eval_replay_vpio.load_public_voice_refs()
    chosen = [r for r in refs if r[0] in {"neko_sweet", "rtx_boss", "genki_girl"}]
    if not chosen and refs:
        chosen = refs[:3]
    if chosen:
        return [(vid, eval_replay_vpio.load_wav_16k(path)) for vid, path in chosen]
    return [("synthetic_a", _make_synthetic_speech(6.0, seed=11))]


class TestReplayDetector(unittest.TestCase):
    def setUp(self) -> None:
        self.detector = ReplayDetector()

    def test_silence_empty_and_nan_inputs(self) -> None:
        cases = [
            ("empty", np.zeros(0, dtype=np.float32)),
            ("silence", np.zeros(DEFAULT_SAMPLE_RATE * 2, dtype=np.float32)),
            ("tiny_noise", np.full(DEFAULT_SAMPLE_RATE * 2, 1e-6, dtype=np.float32)),
            ("all_nan", np.full(DEFAULT_SAMPLE_RATE, np.nan, dtype=np.float32)),
            ("inf_mix", np.array([np.inf, -np.inf, np.nan] * 4000, dtype=np.float32)),
        ]
        for name, wav in cases:
            with self.subTest(case=name):
                res = self.detector.detect(wav)
                self.assertTrue(res.available)
                self.assertEqual(res.backend, "acoustic_pa_v1")
                self.assertEqual(res.replay_score, 0.0)
                self.assertFalse(res.is_likely_replay)
                self.assertEqual(res.confidence, 0.0)
                self.assertEqual(soft_threshold_boost(res), 0.0)
                self.assertTrue(math.isfinite(res.replay_score))

        # Audio with sparse NaNs mixed into valid speech should sanitize cleanly
        speech = _make_synthetic_speech(2.2)
        speech[100:120] = np.nan
        speech[500] = np.inf
        res_clean = self.detector.detect(speech)
        self.assertTrue(math.isfinite(res_clean.replay_score))
        self.assertGreater(res_clean.confidence, 0.5)

    def test_short_audio_low_confidence_and_zero_boost(self) -> None:
        rng = np.random.default_rng(123)
        base = _make_synthetic_speech(2.5)
        # Make an aggressive phone-like replay and truncate to <0.5s and <0.8s
        replay_full = eval_replay_vpio.simulate_replay_vpio(base, rng, profile="phone_speaker")

        short_04 = replay_full[: int(0.40 * DEFAULT_SAMPLE_RATE)]
        res_04 = self.detector.detect(short_04)
        self.assertLessEqual(res_04.confidence, 0.25)
        self.assertFalse(res_04.is_likely_replay)
        self.assertEqual(soft_threshold_boost(res_04), 0.0)

        short_07 = replay_full[: int(0.70 * DEFAULT_SAMPLE_RATE)]
        res_07 = self.detector.detect(short_07)
        self.assertLess(res_07.confidence, 0.60)
        self.assertFalse(res_07.is_likely_replay)
        self.assertEqual(soft_threshold_boost(res_07), 0.0)

    def test_soft_threshold_boost_rules(self) -> None:
        self.assertEqual(soft_threshold_boost(None), 0.0)

        unavail = ReplayResult(False, "none", 0.99, True, 0.99)
        self.assertEqual(soft_threshold_boost(unavail), 0.0)

        low_conf = ReplayResult(True, "acoustic_pa_v1", 0.95, False, 0.59)
        self.assertEqual(soft_threshold_boost(low_conf), 0.0)

        low_score = ReplayResult(True, "acoustic_pa_v1", 0.719, False, 0.95)
        self.assertEqual(soft_threshold_boost(low_score), 0.0)

        edge_pass = ReplayResult(True, "acoustic_pa_v1", 0.72, True, 0.60)
        b_edge = soft_threshold_boost(edge_pass)
        self.assertGreater(b_edge, 0.0)
        self.assertLessEqual(b_edge, 0.08)

        mid = ReplayResult(True, "acoustic_pa_v1", 0.85, True, 0.85)
        high = ReplayResult(True, "acoustic_pa_v1", 0.99, True, 1.00)
        b_mid = soft_threshold_boost(mid)
        b_high = soft_threshold_boost(high)
        self.assertLess(b_edge, b_mid)
        self.assertLess(b_mid, b_high)
        self.assertAlmostEqual(b_high, 0.08, places=4)

    def test_live_vs_simulated_phone_and_laptop_playback(self) -> None:
        rng = np.random.default_rng(42)
        clips = _load_public_test_clips()

        live_scores_uncal: list[float] = []
        replay_scores_uncal: list[float] = []
        live_scores_cal: list[float] = []
        replay_scores_cal: list[float] = []
        live_boosts_cal: list[float] = []

        for _, wav in clips:
            segs = eval_replay_vpio._slice_utterances(wav)
            enroll = [eval_replay_vpio.simulate_live_vpio(segs[0], rng) for _ in range(2)]
            baseline = self.detector.build_owner_baseline(enroll)
            self.assertIn("hf_ratio_ref", baseline)
            self.assertIn("mod_depth_ref", baseline)
            self.assertIn("rms_ref", baseline)

            test_seg = segs[1] if len(segs) > 1 else segs[0]
            live_vpio = eval_replay_vpio.simulate_live_vpio(test_seg, rng)
            phone_vpio = eval_replay_vpio.simulate_replay_vpio(test_seg, rng, profile="phone_speaker")
            laptop_vpio = eval_replay_vpio.simulate_replay_vpio(test_seg, rng, profile="laptop_speaker")

            r_live_u = self.detector.detect(live_vpio)
            r_phone_u = self.detector.detect(phone_vpio)
            r_lap_u = self.detector.detect(laptop_vpio)
            live_scores_uncal.append(r_live_u.replay_score)
            replay_scores_uncal.extend([r_phone_u.replay_score, r_lap_u.replay_score])

            r_live_c = self.detector.detect(live_vpio, owner_baseline=baseline)
            r_phone_c = self.detector.detect(phone_vpio, owner_baseline=baseline)
            r_lap_c = self.detector.detect(laptop_vpio, owner_baseline=baseline)
            live_scores_cal.append(r_live_c.replay_score)
            replay_scores_cal.extend([r_phone_c.replay_score, r_lap_c.replay_score])
            live_boosts_cal.append(soft_threshold_boost(r_live_c))

            # Every voice's phone replay must clearly outscore its own live clip when calibrated
            self.assertGreater(r_phone_c.replay_score, r_live_c.replay_score + 0.25)

        self.assertGreater(
            float(np.mean(replay_scores_uncal)),
            float(np.mean(live_scores_uncal)) + 0.20,
        )
        self.assertGreater(
            float(np.mean(replay_scores_cal)),
            float(np.mean(live_scores_cal)) + 0.35,
        )
        # Live human speech must not trigger soft_threshold_boost
        self.assertTrue(all(b == 0.0 for b in live_boosts_cal), f"Unexpected live boosts: {live_boosts_cal}")

    def test_partial_owner_baseline_dict(self) -> None:
        rng = np.random.default_rng(99)
        seg = _make_synthetic_speech(2.6, seed=99)
        live = eval_replay_vpio.simulate_live_vpio(seg, rng)
        phone = eval_replay_vpio.simulate_replay_vpio(seg, rng, profile="phone_speaker")

        res_ref = self.detector.detect(live)
        # Caller supplies only the minimal 3-key baseline (including linear rms_ref > 0)
        partial_bl = {
            "rms_ref": 0.12,
            "hf_ratio_ref": res_ref.features["hf_ratio_db"],
            "mod_depth_ref": res_ref.features["mod_depth_2_12hz"],
        }
        r_live = self.detector.detect(live, owner_baseline=partial_bl)
        r_phone = self.detector.detect(phone, owner_baseline=partial_bl)
        self.assertTrue(r_live.reason.startswith("calibrated_"))
        self.assertGreater(r_phone.replay_score, r_live.replay_score)

    def test_latency_under_25ms(self) -> None:
        wav = _make_synthetic_speech(3.0, seed=5)
        # Warm up
        self.detector.detect(wav)
        times_ms: list[float] = []
        for _ in range(7):
            t0 = time.perf_counter()
            res = self.detector.detect(wav)
            times_ms.append((time.perf_counter() - t0) * 1000.0)
            self.assertLess(res.latency_ms, 25)
        self.assertLess(float(np.median(times_ms)), 25.0)

    def test_stereo_non16k_and_pure_numpy_fallback(self) -> None:
        wav_24k = _make_synthetic_speech(2.2, sr=24000, seed=3)
        stereo_24k = np.stack([wav_24k, wav_24k * 0.9], axis=-1)

        with mock.patch.object(replay_detector, "HAS_SCIPY", False), mock.patch.object(
            replay_detector, "_scipy_resample_poly", None
        ):
            res = self.detector.detect(stereo_24k, sample_rate=24000)
            self.assertTrue(res.available)
            self.assertEqual(res.backend, "acoustic_pa_v1")
            self.assertGreater(res.confidence, 0.5)
            self.assertIn("mod_depth_2_12hz", res.features)
            payload = res.to_dict()
            self.assertIn("replayScore", payload)

    def test_optional_onnx_pa_backend_slot(self) -> None:
        wav = _make_synthetic_speech(2.2, seed=19)

        # 1. Missing model path -> falls back cleanly to acoustic_pa_v1
        with mock.patch.dict(os.environ, {"AGY_PET_REPLAY_MODEL": "/nonexistent/pa_replay.onnx"}):
            det = ReplayDetector()
            res = det.detect(wav)
            self.assertEqual(res.backend, "acoustic_pa_v1")

        # 2. Existing model file + mocked onnxruntime CPUExecutionProvider -> backend == "onnx_pa"
        with tempfile.TemporaryDirectory() as td:
            model_path = Path(td) / "pa_replay.onnx"
            model_path.write_bytes(b"fake-onnx-bytes")
            captured_providers: list[list[str]] = []

            class _FakeInput:
                name = "audio"
                shape = [1, 32000]

            class _FakeSessionOptions:
                intra_op_num_threads = 1
                inter_op_num_threads = 1

            class _FakeSession:
                def __init__(self, path: str, sess_options=None, providers=None) -> None:
                    captured_providers.append(list(providers or []))

                def get_inputs(self):
                    return [_FakeInput()]

                def run(self, output_names, feed):
                    # Return [bonafide_logit=-1.5, spoof_logit=+2.5] -> high replay probability
                    return [np.array([[-1.5, 2.5]], dtype=np.float32)]

            fake_ort = types.SimpleNamespace(
                SessionOptions=_FakeSessionOptions,
                InferenceSession=_FakeSession,
            )
            with mock.patch.dict(sys.modules, {"onnxruntime": fake_ort}):
                det = ReplayDetector(models_dir=Path(td))
                self.assertEqual(det.backend_name(), "onnx_pa")
                res = det.detect(wav)
                self.assertEqual(res.backend, "onnx_pa")
                self.assertGreater(res.replay_score, 0.90)
                self.assertTrue(res.is_likely_replay)
                self.assertEqual(captured_providers, [["CPUExecutionProvider"]])

    def test_eval_cli_real_dir_smoke(self) -> None:
        rng = np.random.default_rng(77)
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            live_dir = base / "live"
            replay_dir = base / "replay"
            out_json = base / "report.json"

            for i in range(4):
                sig = _make_synthetic_speech(2.4, seed=100 + i)
                eval_replay_vpio.save_wav_16k(
                    live_dir / f"live_{i}.wav",
                    eval_replay_vpio.simulate_live_vpio(sig, rng),
                )
                eval_replay_vpio.save_wav_16k(
                    replay_dir / f"replay_{i}.wav",
                    eval_replay_vpio.simulate_replay_vpio(sig, rng, profile="phone_speaker"),
                )

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = eval_replay_vpio.main(
                    [
                        "eval",
                        "--live-dir",
                        str(live_dir),
                        "--replay-dir",
                        str(replay_dir),
                        "--json-out",
                        str(out_json),
                    ]
                )
            self.assertEqual(rc, 0)
            data = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(data["mode"], "eval")
            self.assertGreater(data["uncalibrated"]["overall"]["roc_auc"], 0.80)


if __name__ == "__main__":
    unittest.main()
