#!/usr/bin/env python3
"""Unit tests for gated Target Speaker Extraction (`tse_extractor.py`).

Covers:
  1. Strict gray-zone trigger (`should_trigger_tse`) across clean owner, short audio,
     pure bystander, borderline partial overlap, and simultaneous 0/-3 dB overlap
  2. Silence / empty / NaN handling & clean single-speaker bypass
  3. `require_score_gain=True` post-TSE safety revert
  4. `build_owner_spectral_profile` + `spectral_tse_v1` SI-SDR improvement on
     distinct-pitch simultaneous overlap + <25 ms CPU latency
  5. Pure-NumPy fallback when `scipy` is absent (24 kHz stereo resampling)
  6. Optional `onnx_tse` CPUExecutionProvider backend (raw waveform & STFT contracts)
  7. Optional `sherpa_voxlock` native `sherpa_onnx` backend slot & fallback
"""

from __future__ import annotations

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
SCRIPTS_DIR = BASE_DIR.parent / "scripts"
for p in (str(BASE_DIR), str(SCRIPTS_DIR)):
    if p not in sys.path:
        sys.path.insert(0, p)

import tse_extractor  # noqa: E402
from tse_extractor import (  # noqa: E402
    TSE_SAMPLE_RATE,
    TargetSpeakerExtractor,
    build_owner_spectral_profile,
    should_trigger_tse,
)
import eval_tse_vpio  # noqa: E402


def _make_harmonic_voice(
    f0_hz: float,
    formant_hz: float,
    duration_sec: float = 2.4,
    sr: int = TSE_SAMPLE_RATE,
    syll_hz: float = 3.5,
    phase_offset: float = 0.0,
) -> np.ndarray:
    """Create a voiced speech-like signal with a well-defined F0 and vocal formant peak."""
    n = int(round(duration_sec * sr))
    t = np.arange(n, dtype=np.float64) / float(sr)
    syll = 0.25 + 0.75 * (np.maximum(0.0, np.sin(2.0 * math.pi * syll_hz * t + phase_offset)) ** 1.3)
    f0_track = f0_hz * (1.0 + 0.04 * np.sin(2.0 * math.pi * 0.9 * t + phase_offset))
    ph = np.cumsum(2.0 * math.pi * f0_track / float(sr))
    sig = np.zeros(n, dtype=np.float64)
    k = 1
    while k * f0_hz < min(7200.0, 0.45 * sr):
        fk = k * f0_hz
        # Formant envelope around formant_hz
        env = math.exp(-0.5 * ((fk - formant_hz) / (0.35 * formant_hz)) ** 2) + 0.25 / (k ** 1.1)
        sig += env * np.sin(k * ph)
        k += 1
    sig = (sig / (np.max(np.abs(sig)) + 1e-6)) * syll * 0.45
    return sig.astype(np.float32)


class TestTSEExtractor(unittest.TestCase):
    def setUp(self) -> None:
        self.extractor = TargetSpeakerExtractor()

    def test_should_trigger_tse_gray_zone_rules(self) -> None:
        thr = 0.45
        # 1. Clean single-speaker owner MUST NEVER trigger
        self.assertFalse(should_trigger_tse(0.78, thr, [0.76, 0.80, 0.75], 2.5))
        self.assertFalse(should_trigger_tse(thr + 0.08, thr, [0.55, 0.52], 2.5))
        self.assertFalse(should_trigger_tse(thr + 0.09, thr, [0.10, 0.70], 2.5))

        # 2. Short utterance (<0.80s) MUST NEVER trigger
        self.assertFalse(should_trigger_tse(0.32, thr, [0.35], 0.65))

        # 3. Pure bystander with no owner window hint MUST NEVER trigger
        self.assertFalse(should_trigger_tse(0.08, thr, [0.05, 0.12, 0.10], 2.5))
        self.assertFalse(should_trigger_tse(0.15, thr, [0.18, 0.20], 2.5))

        # 4. Borderline accepted: uniform clean windows do NOT trigger, heterogeneous windows DO
        self.assertFalse(should_trigger_tse(0.49, thr, [0.48, 0.50, 0.49], 2.5))
        self.assertTrue(should_trigger_tse(0.49, thr, [0.70, 0.62, 0.22, 0.18], 2.5))

        # 5. Simultaneous overlap gray zone (0.18 <= score < threshold) triggers
        self.assertTrue(should_trigger_tse(0.36, thr, [0.34, 0.39, 0.31], 2.5))
        self.assertTrue(should_trigger_tse(0.22, thr, None, 2.0))

        # 6. Negative-SIR overlap: low whole score rescued by local owner window hint
        self.assertTrue(should_trigger_tse(0.14, thr, [0.10, 0.35, 0.16], 2.5))

        # 7. None / NaN score never triggers
        self.assertFalse(should_trigger_tse(None, thr, [0.35], 2.5))
        self.assertFalse(should_trigger_tse(float("nan"), thr, [0.35], 2.5))

    def test_silence_empty_and_clean_bypass(self) -> None:
        for wav in (
            np.zeros(0, dtype=np.float32),
            np.zeros(TSE_SAMPLE_RATE * 2, dtype=np.float32),
            np.full(TSE_SAMPLE_RATE, np.nan, dtype=np.float32),
        ):
            res = self.extractor.extract(wav, force=True)
            self.assertFalse(res.applied)
            self.assertEqual(res.backend, "none")

        voice = _make_harmonic_voice(220.0, 1200.0, 2.2)
        profile = build_owner_spectral_profile(voice)
        res = self.extractor.extract(
            voice,
            owner_profile=profile,
            owner_score=0.76,
            threshold=0.45,
            window_scores=[0.74, 0.78],
            force=False,
        )
        self.assertFalse(res.applied)
        self.assertEqual(res.reason, "clean_single_speaker_bypass")
        np.testing.assert_array_equal(res.audio, voice)

    def test_require_score_gain_reverts_on_degradation(self) -> None:
        voice = _make_harmonic_voice(220.0, 1200.0, 2.2)
        profile = build_owner_spectral_profile(voice)
        res = self.extractor.extract(
            voice,
            owner_profile=profile,
            owner_score=0.35,
            threshold=0.45,
            force=True,
            speaker_scorer=lambda _w: 0.28,  # simulated degradation
            require_score_gain=True,
        )
        self.assertFalse(res.applied)
        self.assertIn("reverted", res.reason)
        self.assertAlmostEqual(res.score_gain, -0.07, places=4)
        np.testing.assert_array_equal(res.audio, voice)

    def test_spectral_tse_distinct_pitch_separation_and_latency(self) -> None:
        owner_enroll = _make_harmonic_voice(270.0, 1800.0, 3.0, syll_hz=3.2, phase_offset=0.0)
        owner_test = _make_harmonic_voice(270.0, 1800.0, 2.6, syll_hz=3.4, phase_offset=0.6)
        interferer = _make_harmonic_voice(110.0, 520.0, 2.6, syll_hz=4.1, phase_offset=1.9)
        mix = (owner_test + interferer).astype(np.float32)

        profile = build_owner_spectral_profile(owner_enroll)
        # Profile must be compact and JSON-serializable (no raw audio)
        raw_json = json.dumps(profile)
        self.assertLess(len(raw_json), 16384)
        self.assertAlmostEqual(profile["f0_median_hz"], 270.0, delta=25.0)

        # Warm up and measure latency + SI-SDR gain
        _ = self.extractor.extract(mix, owner_profile=profile, force=True)
        t0 = time.perf_counter()
        res = self.extractor.extract(mix, owner_profile=profile, force=True)
        elapsed_ms = (time.perf_counter() - t0) * 1000.0

        self.assertTrue(res.applied)
        self.assertEqual(res.backend, "spectral_tse_v1")
        self.assertEqual(res.audio.size, mix.size)
        self.assertLess(elapsed_ms, 25.0)

        sisdr_in = eval_tse_vpio.compute_si_sdr_db(mix, owner_test)
        sisdr_out = eval_tse_vpio.compute_si_sdr_db(res.audio, owner_test)
        self.assertGreater(
            sisdr_out - sisdr_in,
            1.5,
            f"Expected >+1.5 dB SI-SDR gain on distinct-F0 overlap, got {sisdr_out - sisdr_in:+.2f} dB",
        )

    def test_pure_numpy_fallback_without_scipy(self) -> None:
        voice_24k = _make_harmonic_voice(240.0, 1500.0, 2.0, sr=24000)
        stereo_24k = np.stack([voice_24k, voice_24k * 0.95], axis=-1)
        profile = build_owner_spectral_profile(voice_24k, sample_rate=24000)

        with mock.patch.object(tse_extractor, "HAS_SCIPY", False), mock.patch.object(
            tse_extractor, "_scipy_resample_poly", None
        ):
            res = self.extractor.extract(
                stereo_24k,
                sample_rate=24000,
                owner_profile=profile,
                force=True,
            )
            self.assertTrue(res.applied)
            self.assertEqual(res.backend, "spectral_tse_v1")
            self.assertEqual(res.audio.size, int(round(2.0 * TSE_SAMPLE_RATE)))
            self.assertIn("scoreGain", res.to_dict())

    def test_optional_onnx_tse_backend_raw_and_stft_contracts(self) -> None:
        mix = _make_harmonic_voice(220.0, 1200.0, 2.0)
        emb = np.ones(192, dtype=np.float32) / math.sqrt(192.0)

        for contract, shape in (("raw", [1, "T"]), ("stft", [1, 2, 257, "frames"])):
            with self.subTest(contract=contract), tempfile.TemporaryDirectory() as td:
                model_path = Path(td) / "tse_model.onnx"
                model_path.write_bytes(b"fake-tse-onnx")
                captured_providers: list[list[str]] = []

                class _FakeInput:
                    def __init__(self, name: str, shp):
                        self.name = name
                        self.shape = shp

                class _FakeSessionOptions:
                    intra_op_num_threads = 1
                    inter_op_num_threads = 1

                class _FakeSession:
                    def __init__(self, path: str, sess_options=None, providers=None) -> None:
                        captured_providers.append(list(providers or []))

                    def get_inputs(self):
                        return [_FakeInput("mix", shape), _FakeInput("emb", [1, 192])]

                    def run(self, _out, feed):
                        x_in = feed["mix"]
                        return [x_in * 0.9]

                fake_ort = types.SimpleNamespace(
                    SessionOptions=_FakeSessionOptions,
                    InferenceSession=_FakeSession,
                )
                with mock.patch.dict(sys.modules, {"onnxruntime": fake_ort}):
                    ext = TargetSpeakerExtractor(models_dir=Path(td))
                    self.assertEqual(ext.backend_name(), "onnx_tse")
                    res = ext.extract(mix, owner_emb=emb, force=True)
                    self.assertTrue(res.applied)
                    self.assertEqual(res.backend, "onnx_tse")
                    self.assertEqual(res.audio.size, mix.size)
                    self.assertEqual(captured_providers, [["CPUExecutionProvider"]])

    def test_optional_sherpa_voxlock_backend_slot(self) -> None:
        mix = _make_harmonic_voice(220.0, 1200.0, 2.0)

        with tempfile.TemporaryDirectory() as td:
            models_dir = Path(td)
            vox_dir = models_dir / "sherpa-onnx-voxlock-int8"
            vox_dir.mkdir(parents=True)
            (vox_dir / "enroll.onnx").write_bytes(b"enroll")
            (vox_dir / "chunk_int8.onnx").write_bytes(b"chunk")
            owner_wav = models_dir / "owner.wav"
            owner_wav.write_bytes(b"RIFF")

            seen_cfg: dict[str, str] = {}

            class _FakeVoxCfg:
                def __init__(self, enroll_model="", chunk_model="", voice_sample=""):
                    seen_cfg["enroll"] = enroll_model
                    seen_cfg["chunk"] = chunk_model
                    seen_cfg["sample"] = voice_sample

            class _FakeModelCfg:
                def __init__(self, voxlock=None, num_threads=1, provider="cpu", debug=False):
                    seen_cfg["provider"] = provider

            class _FakeDenoiserCfg:
                def __init__(self, model=None):
                    self.model = model

            class _FakeDenoiser:
                def __init__(self, cfg):
                    self.cfg = cfg

                def run(self, samples, sr):
                    arr = np.asarray(samples, dtype=np.float32) * 0.85
                    return types.SimpleNamespace(samples=arr, sample_rate=sr)

            fake_sherpa = types.SimpleNamespace(
                OfflineSpeechDenoiserVoxLockModelConfig=_FakeVoxCfg,
                OfflineSpeechDenoiserModelConfig=_FakeModelCfg,
                OfflineSpeechDenoiserConfig=_FakeDenoiserCfg,
                OfflineSpeechDenoiser=_FakeDenoiser,
            )
            with mock.patch.dict(sys.modules, {"sherpa_onnx": fake_sherpa}):
                ext = TargetSpeakerExtractor(models_dir=models_dir)
                self.assertEqual(ext.backend_name(has_owner_wav=True), "sherpa_voxlock")
                res = ext.extract(mix, owner_wav_path=owner_wav, force=True)
                self.assertTrue(res.applied)
                self.assertEqual(res.backend, "sherpa_voxlock")
                self.assertEqual(seen_cfg["provider"], "cpu")
                self.assertTrue(seen_cfg["chunk"].endswith("chunk_int8.onnx"))

    def test_real_voxlock_integration_if_installed(self) -> None:
        """Conditional real-model integration test (skips gracefully on CI without VoxLock)."""
        ext = TargetSpeakerExtractor(num_threads=4)
        vox_dir = ext._resolve_voxlock_dir()
        campplus = eval_tse_vpio._resolve_campplus_model()
        er = eval_tse_vpio.eval_replay_vpio
        refs = dict(er.load_public_voice_refs())
        if vox_dir is None or campplus is None or "neko_sweet" not in refs or "capy_zen" not in refs:
            self.skipTest("sherpa-onnx-voxlock-int8 or public refs / CAM++ not present locally")

        rng = np.random.default_rng(42)
        scorer = eval_tse_vpio.CamPlusScorer(campplus, num_threads=2)
        owner_full = er.load_wav_16k(refs["neko_sweet"])
        bys_full = er.load_wav_16k(refs["capy_zen"])

        enroll_vpio = er.simulate_live_vpio(owner_full[: int(3.4 * TSE_SAMPLE_RATE)], rng)
        owner_emb = scorer.embed(enroll_vpio)
        self.assertIsNotNone(owner_emb)

        owner_eval = eval_tse_vpio._trim_active(owner_full[int(3.4 * TSE_SAMPLE_RATE) :], 2.6)
        bys_eval = eval_tse_vpio._trim_active(bys_full[int(3.4 * TSE_SAMPLE_RATE) :], 2.6)
        mix_vpio, ref_target = eval_tse_vpio._mix_full_overlap(owner_eval, bys_eval, 0.0, rng)

        with tempfile.TemporaryDirectory() as td:
            owner_wav_p = Path(td) / "owner_enroll.wav"
            er.save_wav_16k(owner_wav_p, enroll_vpio)

            raw_cos = scorer.cosine(mix_vpio, owner_emb)
            self.assertIsNotNone(raw_cos)

            res = ext.extract(
                mix_vpio,
                owner_wav_path=owner_wav_p,
                owner_score=raw_cos,
                threshold=0.45,
                force=True,
                speaker_scorer=lambda w: scorer.cosine(w, owner_emb),
            )
            self.assertTrue(res.applied)
            self.assertEqual(res.backend, "sherpa_voxlock")
            self.assertEqual(res.audio.size, mix_vpio.size)
            self.assertIsNotNone(res.output_score)
            self.assertGreater(res.output_score, 0.45)
            self.assertGreater(res.score_gain, 0.10)

            sisdr_delta = (
                eval_tse_vpio.compute_si_sdr_db(res.audio, ref_target)
                - eval_tse_vpio.compute_si_sdr_db(mix_vpio, ref_target)
            )
            self.assertGreater(sisdr_delta, 5.0)
            ext.unload()


if __name__ == "__main__":
    unittest.main()
