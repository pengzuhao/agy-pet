#!/usr/bin/env python3
"""Comprehensive unit & ASGI integration tests for AGY-Pet voice-engine P0/P1 changes.

Covers both positive and negative paths for:
  1. Pure-NumPy frame-level silence trimming (fixing global RMS dilution & max_tokens blowup)
  2. STT 300s default idle unload, env override, keepalive/touch, hotword slimming (<=15)
  3. POST /stt/transcribe (JSON audio_b64 + audioBase64 + binary audio/wav & octet-stream PCM16)
  4. POST /cancel ({target: "all" | "tts" | "stt"}) + STT/TTS cancel generation & METAL_LOCK release
  5. POST /synthesize/stream?format=pcm (24kHz mono 16-bit LE + X-Audio-* headers + chunk cancel)
  6. Base ICL `speed` fix via pitch-preserving WSOLA time-stretching
  7. Custom voice fallback key alignment (kokoro.sid/kokoro.baseSpeed + say.*)
  8. POST /vad/turn_detect (heuristic acoustic prosody + semantic cues + binary PCM + zero-block fallback)

Runnable with either:
  voice-engine/.venv/bin/python -m unittest voice-engine/test_voice_engine.py -v
  uv run pytest voice-engine/test_voice_engine.py -v
"""

from __future__ import annotations

import asyncio
import base64
import io
import json
import os
import sys
import tempfile
import threading
import time
import unittest
import wave
import zlib
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import numpy as np

BASE_DIR = Path(__file__).resolve().parent
if str(BASE_DIR) not in sys.path:
    sys.path.insert(0, str(BASE_DIR))

import server  # noqa: E402
import stt  # noqa: E402
from turn_detect import TurnDetector, _extract_acoustic_features  # noqa: E402


# ---------------------------------------------------------------------------
# Helpers: synthetic audio & zero-dependency ASGI caller
# ---------------------------------------------------------------------------


def make_sine_float(freq_hz: float, duration_sec: float, sr: int = 16000, amp: float = 0.25) -> np.ndarray:
    n = int(round(duration_sec * sr))
    t = np.arange(n, dtype=np.float32) / float(sr)
    return (amp * np.sin(2.0 * np.pi * freq_hz * t)).astype(np.float32)


def float_to_wav_bytes(samples: np.ndarray, sr: int = 16000) -> bytes:
    pcm = (np.clip(samples, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()
    buf = io.BytesIO()
    with wave.open(buf, "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sr)
        wf.writeframes(pcm)
    return buf.getvalue()


def float_to_pcm16_bytes(samples: np.ndarray) -> bytes:
    return (np.clip(samples, -1.0, 1.0) * 32767.0).astype("<i2").tobytes()


async def _call_asgi(
    app,
    method: str,
    path: str,
    *,
    body: bytes = b"",
    headers: dict[str, str] | None = None,
    query_string: str = "",
) -> tuple[int, dict[str, str], bytes]:
    raw_headers = [
        (k.lower().encode("latin-1"), v.encode("latin-1"))
        for k, v in (headers or {}).items()
    ]
    scope = {
        "type": "http",
        "asgi": {"version": "3.0"},
        "http_version": "1.1",
        "method": method.upper(),
        "scheme": "http",
        "path": path,
        "raw_path": path.encode("utf-8"),
        "query_string": query_string.encode("utf-8"),
        "headers": raw_headers,
        "client": ("127.0.0.1", 50000),
        "server": ("127.0.0.1", 17389),
    }

    body_sent = False

    async def receive():
        nonlocal body_sent
        if not body_sent:
            body_sent = True
            return {"type": "http.request", "body": body, "more_body": False}
        await asyncio.sleep(0.01)
        return {"type": "http.disconnect"}

    status_code = 500
    resp_headers: dict[str, str] = {}
    resp_chunks: list[bytes] = []

    async def send(message):
        nonlocal status_code
        if message["type"] == "http.response.start":
            status_code = int(message["status"])
            resp_headers.update(
                {
                    k.decode("latin-1").lower(): v.decode("latin-1")
                    for k, v in message.get("headers", [])
                }
            )
        elif message["type"] == "http.response.body":
            chunk = message.get("body", b"")
            if chunk:
                resp_chunks.append(chunk)

    await app(scope, receive, send)
    return status_code, resp_headers, b"".join(resp_chunks)


def call_asgi(
    app,
    method: str,
    path: str,
    *,
    body: bytes = b"",
    headers: dict[str, str] | None = None,
    query_string: str = "",
) -> tuple[int, dict[str, str], bytes]:
    return asyncio.run(
        _call_asgi(app, method, path, body=body, headers=headers, query_string=query_string)
    )


class _DummyStreamingBackend(server.BaseTTSBackend):
    name = "dummy"

    def __init__(self, chunks: list[tuple[np.ndarray, int]], delay_sec: float = 0.0) -> None:
        super().__init__(BASE_DIR / "models")
        self._chunks = chunks
        self._delay_sec = delay_sec
        self.loaded = True
        self.last_speed: float | None = None
        self.yielded_count = 0

    def is_available(self) -> bool:
        return True

    def load(self) -> None:
        self.loaded = True

    def synthesize(self, text, voice_cfg, emotion_cfg, speed, is_cancelled=None):
        self.last_speed = speed
        parts = [c for c, _ in self._chunks]
        sr = self._chunks[0][1] if self._chunks else 24000
        return np.concatenate(parts), sr

    def synthesize_stream(self, text, voice_cfg, emotion_cfg, speed, is_cancelled=None):
        self.last_speed = speed
        self.yielded_count = 0
        for chunk, sr in self._chunks:
            if is_cancelled and is_cancelled():
                raise server.SynthesisCancelledError("cancelled in dummy backend")
            if self._delay_sec > 0:
                time.sleep(self._delay_sec)
            if is_cancelled and is_cancelled():
                raise server.SynthesisCancelledError("cancelled after delay in dummy backend")
            self.yielded_count += 1
            yield chunk, sr


def _build_test_engine(tmp_dir: Path, backend: server.BaseTTSBackend | None = None) -> server.VoiceEngine:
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
    engine = server.VoiceEngine(
        voices_file=voices_path,
        models_dir=tmp_dir / "models",
        requested_backend="say",
        lazy=True,
    )
    if backend is not None:
        engine.active_backend = backend
        engine.backends[backend.name] = backend
    return engine


# ---------------------------------------------------------------------------
# 1. STT Silence Trimming, Idle Unload, Hotwords & Cancellation Tests
# ---------------------------------------------------------------------------


class TestSTTEngine(unittest.TestCase):
    def test_default_idle_unload_is_300_and_env_override_works(self) -> None:
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("AGY_PET_STT_IDLE_UNLOAD_SEC", None)
            self.assertEqual(stt._resolve_default_stt_idle_unload_sec(), 300)
            eng = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock())
            self.assertEqual(eng.status()["idleUnloadSec"], 300)

        with mock.patch.dict(os.environ, {"AGY_PET_STT_IDLE_UNLOAD_SEC": "420"}):
            self.assertEqual(stt._resolve_default_stt_idle_unload_sec(), 420)
            eng_env = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock())
            self.assertEqual(eng_env.status()["idleUnloadSec"], 420)

    def test_touch_keepalive_resets_idle_timer(self) -> None:
        eng = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock(), idle_unload_sec=300)
        # Simulate loaded model so timer is scheduled
        eng._model = object()
        eng._loaded_backend = "qwen3_asr"
        eng._touch_idle_timer_locked()
        first_timer = eng._idle_timer
        first_used = eng._last_used
        self.assertIsNotNone(first_timer)

        time.sleep(0.02)
        res = eng.touch()
        self.assertTrue(res["ok"])
        self.assertTrue(res["modelLoaded"])
        self.assertEqual(res["idleUnloadSec"], 300)
        # Reuses existing armed timer (no OS thread spawn/cancel churn) while advancing _last_used
        self.assertIs(eng._idle_timer, first_timer)
        self.assertGreater(eng._last_used, first_used)

        # If the armed timer wakes up while _last_used is fresh, it reschedules instead of unloading
        eng._idle_timer = threading.current_thread()  # type: ignore[assignment]
        eng._on_idle_timeout()
        self.assertIsNotNone(eng._model)
        self.assertIsNotNone(eng._idle_timer)
        self.assertIsNot(eng._idle_timer, first_timer)
        first_timer.cancel()
        eng.unload()

    def test_trim_silence_fixes_global_rms_dilution_and_caps_max_tokens(self) -> None:
        """25s silence + 2s speech must NOT be dropped and must trim ~24.6s with small max_tokens."""
        sr = 16000
        lead_sil = np.zeros(int(25.0 * sr), dtype=np.float32)
        speech = make_sine_float(300.0, 2.0, sr=sr, amp=0.04)
        tail_sil = np.zeros(int(0.5 * sr), dtype=np.float32)
        full = np.concatenate([lead_sil, speech, tail_sil])

        trimmed, trimmed_ms, has_speech = stt.trim_silence_pcm(full, sr)
        self.assertTrue(has_speech)
        # Original 27.5s -> should keep ~2.0s + 0.18s lead + 0.18s tail ~= 2.36s, trimmed ~25140ms
        self.assertGreater(trimmed_ms, 24000)
        self.assertLess(trimmed_ms, 25500)
        self.assertGreaterEqual(trimmed.size / sr, 2.2)
        self.assertLessEqual(trimmed.size / sr, 2.6)

        # Verify transcribe passes trimmed samples and small max_tokens (NOT 512!)
        captured: dict[str, object] = {}

        class _FakeQwenModel:
            def generate(self, samples, **kwargs):
                captured["sample_len"] = len(samples)
                captured["max_tokens"] = kwargs["max_tokens"]
                captured["hotwords"] = kwargs["hotwords"]
                captured["system_prompt"] = kwargs["system_prompt"]
                captured["language"] = kwargs["language"]
                return SimpleNamespace(text="大飞鱼你好", language="Chinese")

        eng = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock())
        eng._model = _FakeQwenModel()
        eng._loaded_backend = "qwen3_asr"
        eng._loaded_impl = "mlx"
        eng.ensure_loaded = mock.MagicMock(return_value="qwen3_asr")

        wav_bytes = float_to_wav_bytes(full, sr=sr)
        out = eng.transcribe(wav_bytes, backend="qwen3_asr", prompt="测试上下文")
        self.assertTrue(out["ok"])
        self.assertEqual(out["raw_text"], "大飞鱼你好")
        self.assertEqual(out["text"], "大肥鱼你好")
        self.assertEqual(out["engine"], "qwen3_asr")
        self.assertFalse(out["degraded"])
        self.assertGreater(out["trimmed_ms"], 24000)
        self.assertEqual(out["duration_ms"], 27500)
        self.assertLess(int(captured["max_tokens"]), 150)
        self.assertLessEqual(len(captured["hotwords"]), 15)
        self.assertIn("测试上下文", str(captured["system_prompt"]))
        self.assertEqual(captured["language"], "Chinese")
        eng.unload()

    def test_qwen3_and_sensevoice_language_locking_and_overrides(self) -> None:
        # Default / auto / zh-en / mixed all lock Qwen3-ASR to Chinese and SenseVoice to zh.
        for raw in (None, "", "auto", "zh", "zh-CN", "zh_CN", "zh-en", "mixed", "Chinese", "mandarin"):
            self.assertEqual(stt.resolve_qwen3_language(raw), "Chinese", msg=f"raw={raw!r}")
            self.assertEqual(stt.resolve_sensevoice_language(raw), "zh", msg=f"raw={raw!r}")

        # Explicit non-Mandarin languages pass through unchanged.
        self.assertEqual(stt.resolve_qwen3_language("English"), "English")
        self.assertEqual(stt.resolve_qwen3_language("Cantonese"), "Cantonese")
        self.assertEqual(stt.resolve_sensevoice_language("yue"), "yue")

        # Explicit free-LID escape hatch.
        for raw in ("force_auto", "force-auto", "detect", "none"):
            self.assertIsNone(stt.resolve_qwen3_language(raw), msg=f"raw={raw!r}")
            self.assertEqual(stt.resolve_sensevoice_language(raw), "auto", msg=f"raw={raw!r}")

        # Env override applies when request uses auto/empty, without overriding explicit language.
        with mock.patch.dict(os.environ, {"AGY_PET_STT_LANGUAGE": "force_auto"}):
            self.assertIsNone(stt.resolve_qwen3_language("auto"))
            self.assertEqual(stt.resolve_qwen3_language("zh"), "Chinese")
            self.assertEqual(stt.resolve_sensevoice_language("auto"), "auto")

        # End-to-end LocalSTTEngine.transcribe forwards forced language to model.generate().
        sr = 16000
        wav_bytes = float_to_wav_bytes(make_sine_float(300.0, 0.5, sr=sr, amp=0.15), sr=sr)
        seen_languages: list[object] = []

        class _CaptureLangModel:
            def generate(self, samples, **kwargs):
                seen_languages.append(kwargs.get("language"))
                return SimpleNamespace(text="见不到啊", language=kwargs.get("language") or "Chinese")

        eng = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock())
        eng._model = _CaptureLangModel()
        eng._loaded_backend = "qwen3_asr"
        eng._loaded_impl = "mlx"
        eng.ensure_loaded = mock.MagicMock(return_value="qwen3_asr")

        eng.transcribe(wav_bytes, backend="qwen3_asr", language="auto")
        eng.transcribe(wav_bytes, backend="qwen3_asr", language="zh-en")
        eng.transcribe(wav_bytes, backend="qwen3_asr", language="English")
        eng.transcribe(wav_bytes, backend="qwen3_asr", language="force_auto")
        self.assertEqual(seen_languages, ["Chinese", "Chinese", "English", None])
        eng.unload()

    def test_trim_silence_negative_pure_silence_skips_model_load(self) -> None:
        sr = 16000
        silence = np.zeros(int(3.0 * sr), dtype=np.float32)
        wav_bytes = float_to_wav_bytes(silence, sr=sr)

        eng = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock())
        eng.ensure_loaded = mock.MagicMock(side_effect=AssertionError("should not load model on silence"))

        out = eng.transcribe(wav_bytes)
        self.assertTrue(out["ok"])
        self.assertEqual(out["text"], "")
        self.assertEqual(out["raw_text"], "")
        self.assertEqual(out["trimmed_ms"], 3000)
        self.assertFalse(out["degraded"])
        self.assertTrue(out["filtered"])
        self.assertEqual(out["filterReason"], "energy_gate")
        self.assertEqual(out["filter_reason"], "energy_gate")
        eng.ensure_loaded.assert_not_called()

    def test_hotword_slimming_caps_at_15_and_respects_empty_override(self) -> None:
        default_hw = stt._effective_hotwords(None)
        self.assertLessEqual(len(default_hw), 15)
        self.assertGreater(len(default_hw), 0)

        many = [f"Term{i}" for i in range(40)]
        capped = stt._effective_hotwords(many, pack_id="dafeiyu")
        self.assertEqual(len(capped), 15)
        self.assertEqual(capped[0], "大肥鱼")

        explicit_empty = stt._effective_hotwords([], pack_id="")
        self.assertEqual(explicit_empty, [])

    def test_stt_cancel_exits_early_and_releases_metal_lock(self) -> None:
        sr = 16000
        speech = make_sine_float(260.0, 1.0, sr=sr, amp=0.2)
        wav_bytes = float_to_wav_bytes(speech, sr=sr)
        metal_lock = threading.Lock()
        eng = stt.LocalSTTEngine(Path("/nonexistent"), metal_lock)
        eng.ensure_loaded = mock.MagicMock(side_effect=AssertionError("should cancel before load"))

        gen = eng.cancel_generation()
        eng.bump_cancel()
        with self.assertRaises(stt.STTCancelledError):
            eng.transcribe(wav_bytes, cancel_gen=gen)
        # Lock must remain unlocked
        self.assertTrue(metal_lock.acquire(blocking=False))
        metal_lock.release()


# ---------------------------------------------------------------------------
# 2. Base ICL WSOLA Speed & Custom Voice Fallback Alignment Tests
# ---------------------------------------------------------------------------


class TestSpeedAndCustomVoices(unittest.TestCase):
    def test_wsola_changes_duration_and_preserves_pitch(self) -> None:
        sr = 24000
        freq = 220.0
        tone = make_sine_float(freq, 1.0, sr=sr, amp=0.4)

        fast = server._time_stretch_wsola(tone, speed=1.5, sample_rate=sr)
        slow = server._time_stretch_wsola(tone, speed=0.75, sample_rate=sr)

        # Duration scales inversely with speed
        self.assertAlmostEqual(fast.size / sr, 1.0 / 1.5, delta=0.06)
        self.assertAlmostEqual(slow.size / sr, 1.0 / 0.75, delta=0.08)

        # Dominant FFT frequency remains ~220 Hz (no chipmunk/darth-vader shift!)
        def dominant_hz(x: np.ndarray) -> float:
            win = x * np.hanning(x.size)
            spec = np.abs(np.fft.rfft(win))
            freqs = np.fft.rfftfreq(x.size, d=1.0 / sr)
            return float(freqs[int(np.argmax(spec))])

        self.assertAlmostEqual(dominant_hz(fast), freq, delta=15.0)
        self.assertAlmostEqual(dominant_hz(slow), freq, delta=15.0)

        # Negative / no-op case: speed=1.0 returns unchanged
        same = server._time_stretch_wsola(tone, speed=1.0, sample_rate=sr)
        self.assertEqual(same.size, tone.size)

    def test_base_icl_branch_applies_speed(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            refs_dir = tmp / "refs"
            refs_dir.mkdir(parents=True)
            ref_wav = refs_dir / "demo.wav"
            ref_wav.write_bytes(float_to_wav_bytes(make_sine_float(220.0, 0.5, sr=24000), sr=24000))

            sr = 24000
            chunk_audio = make_sine_float(220.0, 0.6, sr=sr, amp=0.35)

            class _FakeBaseModel:
                config = SimpleNamespace(tts_model_type="base")

                def generate(self, **kwargs):
                    yield SimpleNamespace(audio=chunk_audio, sample_rate=sr)
                    yield SimpleNamespace(audio=chunk_audio, sample_rate=sr)

            backend = server.MlxQwenVoiceDesignBackend(tmp / "models")
            backend._model = _FakeBaseModel()
            backend._model_id = str(tmp / "models" / "qwen3-tts-base")
            backend.loaded = True
            backend._load_ref_audio_mx = mock.MagicMock(return_value=chunk_audio)

            voice_cfg = {"id": "demo", "seed": 1234, "refAudio": "refs/demo.wav", "refText": "hello"}
            emo_cfg = {"gainDb": 0.0}

            with mock.patch.object(server, "_resolve_voice_data_dir", return_value=tmp):
                normal_chunks = list(
                    backend.synthesize_stream("测试语速", voice_cfg, emo_cfg, speed=1.0)
                )
                fast_chunks = list(
                    backend.synthesize_stream("测试语速", voice_cfg, emo_cfg, speed=1.5)
                )
                slow_chunks = list(
                    backend.synthesize_stream("测试语速", voice_cfg, emo_cfg, speed=0.75)
                )

            normal_len = sum(c.size for c, _ in normal_chunks)
            fast_len = sum(c.size for c, _ in fast_chunks)
            slow_len = sum(c.size for c, _ in slow_chunks)

            self.assertLess(fast_len, normal_len * 0.78)
            self.assertGreater(slow_len, normal_len * 1.20)

    def test_custom_voice_fallback_keys_align_with_kokoro_and_say(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            custom_dir = tmp / "custom_voices"
            custom_dir.mkdir(parents=True)
            ref_wav = custom_dir / "my_voice.wav"
            ref_wav.write_bytes(float_to_wav_bytes(make_sine_float(220.0, 0.3, sr=24000), sr=24000))

            # Include both valid custom voice and an illegal path-traversal entry
            outside_wav = tmp / "outside.wav"
            outside_wav.write_bytes(b"RIFF")
            manifest = custom_dir / "voices.json"
            manifest.write_text(
                json.dumps(
                    [
                        {
                            "id": "custom_alpha",
                            "name": "Alpha",
                            "speed": 1.15,
                            "refAudio": str(ref_wav),
                            "refText": "你好世界",
                        },
                        {
                            "id": "evil_escape",
                            "name": "Evil",
                            "refAudio": str(outside_wav),
                        },
                    ]
                ),
                encoding="utf-8",
            )

            engine = _build_test_engine(tmp)
            with mock.patch.object(server, "_custom_voices_dir", return_value=custom_dir.resolve()):
                loaded = engine._load_custom_voices()

            self.assertIn("custom_alpha", loaded)
            self.assertNotIn("evil_escape", loaded)
            cfg = loaded["custom_alpha"]

            # KokoroSherpaBackend reads kokoro.sid and kokoro.baseSpeed
            self.assertIn("kokoro", cfg)
            self.assertIsInstance(cfg["kokoro"]["sid"], int)
            self.assertAlmostEqual(cfg["kokoro"]["baseSpeed"], 1.15, places=3)
            self.assertNotIn("voice", cfg["kokoro"])

            # MacOSSayBackend reads say.voice, say.fallbackVoice, say.rate
            self.assertIn("say", cfg)
            self.assertNotIn("macosSay", cfg)
            self.assertEqual(cfg["say"]["voice"], "Tingting")
            self.assertEqual(cfg["say"]["fallbackVoice"], "Meijia")
            self.assertEqual(cfg["say"]["rate"], 195)


# ---------------------------------------------------------------------------
# 3. TurnDetector Heuristic Tests (Positive + Negative)
# ---------------------------------------------------------------------------


class TestTurnDetector(unittest.TestCase):
    def test_complete_vs_incomplete_turn_heuristic(self) -> None:
        td = TurnDetector(Path("/nonexistent/models"))
        sr = 16000

        # Complete: 1s speech with decaying tail + 1.2s trailing silence + terminal punctuation
        body = make_sine_float(220.0, 0.7, sr=sr, amp=0.25)
        tail = make_sine_float(220.0, 0.3, sr=sr, amp=0.09)
        pause = np.zeros(int(1.2 * sr), dtype=np.float32)
        complete_pcm = float_to_pcm16_bytes(np.concatenate([body, tail, pause]))

        res_done = td.detect(
            complete_pcm,
            sample_rate=sr,
            input_format="pcm16",
            partial_text="帮我查一下今天的日志吧。",
        )
        self.assertEqual(res_done["engine"], "heuristic")
        self.assertTrue(res_done["complete"])
        self.assertGreaterEqual(res_done["probability"], 0.75)
        self.assertLessEqual(res_done["recommended_wait_ms"], 150)

        # Incomplete: abrupt speech (no trailing silence) + trailing conjunction "但是"
        abrupt = make_sine_float(240.0, 0.8, sr=sr, amp=0.22)
        incomplete_pcm = float_to_pcm16_bytes(abrupt)
        res_wait = td.detect(
            incomplete_pcm,
            sample_rate=sr,
            input_format="pcm16",
            partial_text="我觉得这个方案还可以，但是",
        )
        self.assertEqual(res_wait["engine"], "heuristic")
        self.assertFalse(res_wait["complete"])
        self.assertLess(res_wait["probability"], 0.45)
        self.assertGreaterEqual(res_wait["recommended_wait_ms"], 800)

    def test_turn_detector_negative_empty_and_silent(self) -> None:
        td = TurnDetector(Path("/nonexistent/models"))
        res_empty = td.detect(None, partial_text="")
        self.assertFalse(res_empty["complete"])
        self.assertEqual(res_empty["probability"], 0.0)
        self.assertEqual(res_empty["engine"], "heuristic")

        silent = float_to_pcm16_bytes(np.zeros(8000, dtype=np.float32))
        res_sil = td.detect(silent, sample_rate=16000, input_format="pcm16", partial_text="")
        self.assertFalse(res_sil["complete"])
        self.assertEqual(res_sil["probability"], 0.0)
        self.assertEqual(res_sil["engine"], "heuristic")

    def test_vpio_agc_elevated_noise_floor_and_isolated_click_completes(self) -> None:
        """1.5s speech + 1.2s VPIO-AGC elevated noise (~-35 dBFS) + 20ms click -> trailing >= 900ms & complete."""
        td = TurnDetector(Path("/nonexistent/models"))
        sr = 16000
        rng = np.random.default_rng(42)

        # Build 1.5s speech + 1.2s elevated AGC noise (RMS ~0.017, ~-35.4 dBFS)
        speech_body = make_sine_float(220.0, 1.2, sr=sr, amp=0.20)
        speech_tail = make_sine_float(220.0, 0.3, sr=sr, amp=0.09)
        speech = np.concatenate([speech_body, speech_tail]) + rng.normal(
            0.0, 0.016, int(1.5 * sr)
        ).astype(np.float32)

        # Case A: frame-aligned isolated 20ms click inside trailing AGC noise
        tail_noise_a = rng.normal(0.0, 0.017, int(1.2 * sr)).astype(np.float32)
        click_len = int(0.02 * sr)  # 20ms = 320 samples
        click_start = int(0.70 * sr)  # exact 20ms frame boundary
        tail_noise_a[click_start : click_start + click_len] = make_sine_float(
            800.0, 0.02, sr=sr, amp=0.25
        )
        samples_a = np.concatenate([speech, tail_noise_a])

        feat_a = _extract_acoustic_features(samples_a, sr)
        self.assertEqual(feat_a["has_speech"], 1.0)
        self.assertGreaterEqual(feat_a["trailing_silence_ms"], 900.0)

        res_a = td.detect(
            float_to_pcm16_bytes(samples_a),
            sample_rate=sr,
            input_format="pcm16",
            partial_text="帮我查一下今天的日志",
        )
        self.assertTrue(res_a["complete"])
        self.assertGreaterEqual(res_a["probability"], 0.64)

        # Case B: non-frame-aligned 20ms click straddling two 20ms frames + empty partial_text
        tail_noise_b = rng.normal(0.0, 0.017, int(1.2 * sr)).astype(np.float32)
        straddle_start = int(0.71 * sr)  # 10ms into a 20ms frame
        tail_noise_b[straddle_start : straddle_start + click_len] = make_sine_float(
            800.0, 0.02, sr=sr, amp=0.25
        )
        flat_speech = make_sine_float(220.0, 1.5, sr=sr, amp=0.18) + rng.normal(
            0.0, 0.016, int(1.5 * sr)
        ).astype(np.float32)
        samples_b = np.concatenate([flat_speech, tail_noise_b])

        feat_b = _extract_acoustic_features(samples_b, sr)
        self.assertEqual(feat_b["has_speech"], 1.0)
        self.assertGreaterEqual(feat_b["trailing_silence_ms"], 900.0)

        res_b = td.detect(
            float_to_pcm16_bytes(samples_b),
            sample_rate=sr,
            input_format="pcm16",
            partial_text="",
        )
        self.assertTrue(res_b["complete"])
        self.assertGreaterEqual(res_b["probability"], 0.64)

        # Case C: client VAD silence_ms telemetry (>= 350ms) prevents spurious short-pause penalty
        abrupt_speech = float_to_pcm16_bytes(make_sine_float(220.0, 1.0, sr=sr, amp=0.20))
        res_client_sil = td.detect(
            abrupt_speech,
            sample_rate=sr,
            input_format="pcm16",
            partial_text="今天的构建都通过了吗",
            silence_ms=650,
        )
        self.assertTrue(res_client_sil["complete"])
        self.assertGreaterEqual(res_client_sil["probability"], 0.70)

    def test_incomplete_conjunctions_and_comma_hold_with_moderate_pause(self) -> None:
        """Incomplete conjunctions ('因为'/'帮我把'/'但是') or trailing comma must stay complete=False."""
        td = TurnDetector(Path("/nonexistent/models"))
        sr = 16000
        rng = np.random.default_rng(7)
        speech = make_sine_float(230.0, 1.1, sr=sr, amp=0.20)
        moderate_pause = rng.normal(0.0, 0.016, int(0.7 * sr)).astype(np.float32)
        pcm = float_to_pcm16_bytes(np.concatenate([speech, moderate_pause]))

        for text in (
            "因为",
            "我觉得这个问题是因为",
            "帮我把",
            "但是",
            "帮我把那个日志，",
            "check the logs,",
        ):
            with self.subTest(partial_text=text):
                res = td.detect(
                    pcm,
                    sample_rate=sr,
                    input_format="pcm16",
                    partial_text=text,
                    silence_ms=700,
                )
                self.assertFalse(res["complete"], f"expected complete=False for {text!r}, got {res}")
                self.assertGreaterEqual(res["recommended_wait_ms"], 550)

    def test_pure_stationary_vpio_agc_noise_does_not_complete(self) -> None:
        """Pure elevated stationary AGC noise (~-35 dBFS) with empty partial_text must NOT complete."""
        td = TurnDetector(Path("/nonexistent/models"))
        sr = 16000
        rng = np.random.default_rng(123)
        noise = rng.normal(0.0, 0.017, int(2.5 * sr)).astype(np.float32)
        # Even with an isolated 20ms click inside stationary noise
        noise_with_click = noise.copy()
        click_start = int(1.21 * sr)
        noise_with_click[click_start : click_start + int(0.02 * sr)] = make_sine_float(
            900.0, 0.02, sr=sr, amp=0.25
        )

        for label, buf in (("stationary", noise), ("stationary_with_click", noise_with_click)):
            with self.subTest(case=label):
                feat = _extract_acoustic_features(buf, sr)
                self.assertEqual(feat["has_speech"], 0.0)
                res = td.detect(
                    float_to_pcm16_bytes(buf),
                    sample_rate=sr,
                    input_format="pcm16",
                    partial_text="",
                    silence_ms=1200,
                )
                self.assertFalse(res["complete"])
                self.assertEqual(res["probability"], 0.0)

    def test_slow_speaker_internal_pauses_and_auto_period_hold_vs_crisp_question(self) -> None:
        """Slow speakers with internal pauses or auto-inserted '。' on incomplete phrases hold;
        crisp finished questions commit quickly without stalling."""
        td = TurnDetector(Path("/nonexistent/models"))
        sr = 16000

        # Slow/deliberative speech: 0.45s speech + 0.55s internal pause + 0.45s speech + 0.70s trailing pause
        seg1 = make_sine_float(220.0, 0.45, sr=sr, amp=0.22)
        mid_pause = np.zeros(int(0.55 * sr), dtype=np.float32)
        seg2 = make_sine_float(220.0, 0.45, sr=sr, amp=0.20)
        end_pause = np.zeros(int(0.70 * sr), dtype=np.float32)
        slow_pcm = float_to_pcm16_bytes(np.concatenate([seg1, mid_pause, seg2, end_pause]))

        feat = _extract_acoustic_features(np.concatenate([seg1, mid_pause, seg2, end_pause]), sr)
        self.assertGreaterEqual(feat["max_internal_pause_ms"], 450.0)

        res_slow = td.detect(
            slow_pcm,
            sample_rate=sr,
            input_format="pcm16",
            partial_text="刚才那个接口返回有问题",
            silence_ms=700,
        )
        self.assertFalse(res_slow["complete"])
        self.assertGreaterEqual(res_slow["recommended_wait_ms"], 550)

        # Apple SFSpeech auto-inserted '。' on an incomplete starter ("我想问一下。") must still hold!
        normal_speech = make_sine_float(230.0, 0.8, sr=sr, amp=0.22)
        short_pause = np.zeros(int(0.70 * sr), dtype=np.float32)
        res_auto_dot = td.detect(
            float_to_pcm16_bytes(np.concatenate([normal_speech, short_pause])),
            sample_rate=sr,
            input_format="pcm16",
            partial_text="我想问一下。",
            silence_ms=700,
        )
        self.assertFalse(res_auto_dot["complete"])
        self.assertGreaterEqual(res_auto_dot["recommended_wait_ms"], 900)

        # Crisp finished question with decaying tail + 700ms pause completes promptly
        body = make_sine_float(220.0, 0.6, sr=sr, amp=0.24)
        tail = make_sine_float(220.0, 0.25, sr=sr, amp=0.09)
        res_crisp = td.detect(
            float_to_pcm16_bytes(np.concatenate([body, tail, short_pause])),
            sample_rate=sr,
            input_format="pcm16",
            partial_text="今天天气怎么样",
            silence_ms=700,
        )
        self.assertTrue(res_crisp["complete"])
        self.assertGreaterEqual(res_crisp["probability"], 0.82)
        self.assertEqual(res_crisp["recommended_wait_ms"], 0)


# ---------------------------------------------------------------------------
# 4. FastAPI HTTP Endpoint Integration Tests (ASGI)
# ---------------------------------------------------------------------------


class TestFastAPIEndpoints(unittest.TestCase):
    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.tmp = Path(self._td.name)
        chunk = make_sine_float(330.0, 0.25, sr=16000, amp=0.3)
        self.dummy_backend = _DummyStreamingBackend([(chunk, 16000), (chunk, 16000)])
        self.engine = _build_test_engine(self.tmp, backend=self.dummy_backend)
        self.app = server.create_app(self.engine)

    def tearDown(self) -> None:
        self.engine.unload()
        self._td.cleanup()

    def test_stt_keepalive_endpoint(self) -> None:
        code, _, body = call_asgi(self.app, "POST", "/stt/keepalive")
        self.assertEqual(code, 200)
        data = json.loads(body.decode("utf-8"))
        self.assertTrue(data["ok"])
        self.assertEqual(data["idleUnloadSec"], 300)

    def test_bearer_auth_enforced_when_token_configured(self) -> None:
        token = "unit-test-voice-token-abcdef"
        prev = os.environ.get("AGYPET_VOICE_TOKEN")
        os.environ["AGYPET_VOICE_TOKEN"] = token
        try:
            authed_app = server.create_app(self.engine)
        finally:
            if prev is None:
                os.environ.pop("AGYPET_VOICE_TOKEN", None)
            else:
                os.environ["AGYPET_VOICE_TOKEN"] = prev

        # GET /health stays readable without token, but still rejects Origin: null with 403.
        c_health, _, _ = call_asgi(authed_app, "GET", "/health")
        self.assertEqual(c_health, 200)
        c_origin, _, _ = call_asgi(authed_app, "GET", "/health", headers={"origin": "null"})
        self.assertEqual(c_origin, 403)

        # Protected endpoints reject missing and wrong tokens with 401.
        for method, path in (
            ("GET", "/voices"),
            ("GET", "/speaker/status"),
            ("POST", "/speaker/reset"),
            ("POST", "/stt/keepalive"),
            ("POST", "/cancel"),
            ("POST", "/shutdown"),
        ):
            c_missing, _, _ = call_asgi(authed_app, method, path)
            self.assertEqual(c_missing, 401, f"{method} {path} missing token")
            c_wrong, _, _ = call_asgi(
                authed_app, method, path, headers={"authorization": "Bearer wrong-token"}
            )
            self.assertEqual(c_wrong, 401, f"{method} {path} wrong token")
            c_ok, _, _ = call_asgi(
                authed_app, method, path, headers={"authorization": f"Bearer {token}"}
            )
            self.assertEqual(c_ok, 200, f"{method} {path} valid token")

    def test_cancel_endpoint_targets_and_validation(self) -> None:
        # Target = tts
        c1, _, b1 = call_asgi(
            self.app,
            "POST",
            "/cancel",
            body=json.dumps({"target": "tts"}).encode("utf-8"),
            headers={"content-type": "application/json"},
        )
        self.assertEqual(c1, 200)
        d1 = json.loads(b1.decode("utf-8"))
        self.assertEqual(d1["target"], "tts")
        self.assertEqual(d1["tts_generation"], 1)
        self.assertEqual(d1["stt_generation"], 0)

        # Target = stt
        c2, _, b2 = call_asgi(
            self.app,
            "POST",
            "/cancel",
            body=json.dumps({"target": "stt"}).encode("utf-8"),
            headers={"content-type": "application/json"},
        )
        self.assertEqual(c2, 200)
        d2 = json.loads(b2.decode("utf-8"))
        self.assertEqual(d2["target"], "stt")
        self.assertEqual(d2["tts_generation"], 1)
        self.assertEqual(d2["stt_generation"], 1)

        # Target = all (empty body default)
        c3, _, b3 = call_asgi(self.app, "POST", "/cancel")
        self.assertEqual(c3, 200)
        d3 = json.loads(b3.decode("utf-8"))
        self.assertEqual(d3["target"], "all")
        self.assertEqual(d3["tts_generation"], 2)
        self.assertEqual(d3["stt_generation"], 2)
        self.assertEqual(d3["generation"], 2)

        # Negative: invalid target -> 400
        c4, _, _ = call_asgi(
            self.app,
            "POST",
            "/cancel",
            body=json.dumps({"target": "video"}).encode("utf-8"),
            headers={"content-type": "application/json"},
        )
        self.assertEqual(c4, 400)

    def test_stt_transcribe_binary_wav_and_octet_stream_and_json(self) -> None:
        sr = 16000
        speech = np.concatenate(
            [
                np.zeros(int(1.0 * sr), dtype=np.float32),
                make_sine_float(300.0, 0.5, sr=sr, amp=0.15),
                np.zeros(int(1.0 * sr), dtype=np.float32),
            ]
        )
        wav_bytes = float_to_wav_bytes(speech, sr=sr)
        pcm_bytes = float_to_pcm16_bytes(speech)

        seen_langs: list[object] = []

        class _FakeASR:
            def generate(self, samples, **kwargs):
                seen_langs.append(kwargs.get("language"))
                return SimpleNamespace(text="hello API", language="zh,en")

        self.engine.stt._model = _FakeASR()
        self.engine.stt._loaded_backend = "qwen3_asr"
        self.engine.stt._loaded_impl = "mlx"
        self.engine.stt.ensure_loaded = mock.MagicMock(return_value="qwen3_asr")

        # 1) Binary WAV upload
        code, _, body = call_asgi(
            self.app,
            "POST",
            "/stt/transcribe",
            body=wav_bytes,
            headers={"content-type": "audio/wav"},
            query_string="language=zh&hotwords=API,K8s&trim_silence=true",
        )
        self.assertEqual(code, 200)
        res = json.loads(body.decode("utf-8"))
        self.assertEqual(res["text"], "hello API")
        self.assertEqual(res["raw_text"], "hello API")
        self.assertEqual(res["engine"], "qwen3_asr")
        self.assertFalse(res["degraded"])
        self.assertGreater(res["trimmed_ms"], 1400)
        self.assertEqual(res["duration_ms"], 2500)
        self.assertIn("latency_ms", res)

        # 2) Binary raw PCM16 upload via application/octet-stream + headers
        code2, _, body2 = call_asgi(
            self.app,
            "POST",
            "/stt/transcribe",
            body=pcm_bytes,
            headers={
                "content-type": "application/octet-stream",
                "x-audio-sample-rate": "16000",
                "x-stt-language": "auto",
                "x-stt-hotwords": "AGY-Pet,Docker",
            },
        )
        self.assertEqual(code2, 200)
        res2 = json.loads(body2.decode("utf-8"))
        self.assertEqual(res2["text"], "hello API")
        self.assertGreater(res2["trimmed_ms"], 1400)

        # 3) JSON audio_b64 + sample_rate + prompt
        payload = {
            "audio_b64": base64.b64encode(pcm_bytes).decode("ascii"),
            "sample_rate": 16000,
            "hotwords": ["Cursor", "GitHub"],
            "language": "auto",
            "prompt": "写代码",
        }
        code3, _, body3 = call_asgi(
            self.app,
            "POST",
            "/stt/transcribe",
            body=json.dumps(payload).encode("utf-8"),
            headers={"content-type": "application/json"},
        )
        self.assertEqual(code3, 200)
        res3 = json.loads(body3.decode("utf-8"))
        self.assertEqual(res3["text"], "hello API")

        # Header override when query param is omitted must take effect instead of being shadowed by default.
        code_hdr, _, _ = call_asgi(
            self.app,
            "POST",
            "/stt/transcribe",
            body=wav_bytes,
            headers={"content-type": "audio/wav", "x-stt-language": "English"},
        )
        self.assertEqual(code_hdr, 200)
        self.assertEqual(seen_langs, ["Chinese", "Chinese", "Chinese", "English"])

        # 4) Negative: empty binary body -> 400
        code4, _, _ = call_asgi(
            self.app,
            "POST",
            "/stt/transcribe",
            body=b"",
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(code4, 400)

        # 5) Negative: corrupt WAV bytes with audio/wav -> 400
        code5, _, _ = call_asgi(
            self.app,
            "POST",
            "/stt/transcribe",
            body=b"RIFFbadwavdata",
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(code5, 400)

        # 6) Negative: STT cancelled while waiting on METAL_LOCK -> 499 & lock released
        def _cancel_while_locked() -> None:
            time.sleep(0.04)
            self.engine.stt.bump_cancel()
            server.METAL_LOCK.release()

        server.METAL_LOCK.acquire()
        th = threading.Thread(target=_cancel_while_locked, daemon=True)
        th.start()
        code6, _, _ = call_asgi(
            self.app,
            "POST",
            "/stt/transcribe",
            body=wav_bytes,
            headers={"content-type": "audio/wav"},
        )
        th.join(timeout=2.0)
        self.assertEqual(code6, 499)
        self.assertTrue(server.METAL_LOCK.acquire(blocking=False))
        server.METAL_LOCK.release()

    def test_synthesize_stream_pcm_headers_resampling_and_cancel(self) -> None:
        # Positive: format=pcm resamples 16kHz backend chunk to 24kHz mono 16-bit LE and sets X-Audio-* headers
        code, hdrs, body = call_asgi(
            self.app,
            "POST",
            "/synthesize/stream",
            body=json.dumps({"text": "你好主人", "voiceId": "neko_sweet"}).encode("utf-8"),
            headers={"content-type": "application/json"},
            query_string="format=pcm",
        )
        self.assertEqual(code, 200)
        self.assertEqual(hdrs.get("x-audio-sample-rate"), "24000")
        self.assertEqual(hdrs.get("x-audio-channels"), "1")
        self.assertEqual(hdrs.get("x-audio-bits"), "16")
        self.assertNotEqual(body[:4], b"RIFF")
        # 2 * 0.25s = 0.5s @ 24kHz * 2 bytes = 24000 bytes
        self.assertEqual(len(body), 24000)

        # Negative: cancel mid-stream stops before emitting all chunks
        slow_chunk = make_sine_float(330.0, 0.2, sr=24000, amp=0.3)
        slow_backend = _DummyStreamingBackend([(slow_chunk, 24000)] * 8, delay_sec=0.06)
        self.engine.active_backend = slow_backend

        def _trigger_cancel() -> None:
            time.sleep(0.09)
            self.engine.bump_cancel()

        th = threading.Thread(target=_trigger_cancel, daemon=True)
        th.start()
        code_c, _, body_c = call_asgi(
            self.app,
            "POST",
            "/synthesize/stream",
            body=json.dumps({"text": "测试中途取消流式合成", "voiceId": "neko_sweet"}).encode("utf-8"),
            headers={"content-type": "application/json"},
            query_string="format=pcm",
        )
        th.join(timeout=2.0)
        # Either cancelled before first chunk (499) or aborted well before all 8 chunks finished
        if code_c == 200:
            full_bytes = 8 * slow_chunk.size * 2
            self.assertLess(len(body_c), full_bytes)
        else:
            self.assertEqual(code_c, 499)

    def test_synthesize_stream_logs_completion_and_cancel_telemetry(self) -> None:
        # 1) Normal stream completion logs backend, voice, ttfb_ms, total_ms, audio_sec, rtf, chunks, cancelled=False
        with self.assertLogs("agy-pet.voice-engine", level="INFO") as cm:
            code, _, body = call_asgi(
                self.app,
                "POST",
                "/synthesize/stream",
                body=json.dumps({"text": "你好主人", "voiceId": "neko_sweet"}).encode("utf-8"),
                headers={"content-type": "application/json"},
                query_string="format=pcm",
            )
        self.assertEqual(code, 200)
        self.assertEqual(len(body), 24000)
        telemetry_logs = [m for m in cm.output if "TTS stream done:" in m]
        self.assertEqual(len(telemetry_logs), 1, f"expected 1 telemetry log, got: {cm.output}")
        line = telemetry_logs[0]
        for token in (
            "backend=dummy",
            "voice=neko_sweet",
            "ttfb_ms=",
            "total_ms=",
            "audio_sec=0.50",
            "rtf=",
            "chunks=3",
            "cancelled=False",
        ):
            self.assertIn(token, line)
        # Verify final streaming PCM samples have a smooth fade-out toward zero
        pcm_samples = np.frombuffer(body, dtype="<i2").astype(np.float32) / 32768.0
        self.assertLess(abs(float(pcm_samples[-1])), 0.01)

        # 2) Pre-first-chunk cancel logs cancelled=True, chunks=0, audio_sec=0.00
        slow_chunk = make_sine_float(330.0, 0.2, sr=24000, amp=0.3)
        self.engine.active_backend = _DummyStreamingBackend([(slow_chunk, 24000)], delay_sec=0.15)

        def _cancel_early() -> None:
            time.sleep(0.03)
            self.engine.bump_cancel()

        th = threading.Thread(target=_cancel_early, daemon=True)
        th.start()
        with self.assertLogs("agy-pet.voice-engine", level="INFO") as cm_cancel:
            code_c, _, _ = call_asgi(
                self.app,
                "POST",
                "/synthesize/stream",
                body=json.dumps({"text": "提前取消测试", "voiceId": "neko_sweet"}).encode("utf-8"),
                headers={"content-type": "application/json"},
                query_string="format=pcm",
            )
        th.join(timeout=2.0)
        self.assertEqual(code_c, 499)
        cancel_logs = [m for m in cm_cancel.output if "TTS stream done:" in m]
        self.assertEqual(len(cancel_logs), 1, f"expected 1 cancel telemetry log, got: {cm_cancel.output}")
        for token in ("backend=dummy", "voice=neko_sweet", "audio_sec=0.00", "chunks=0", "cancelled=True"):
            self.assertIn(token, cancel_logs[0])

    def test_vad_turn_detect_endpoint_json_binary_and_negative(self) -> None:
        sr = 16000
        audio = np.concatenate(
            [
                make_sine_float(220.0, 0.6, sr=sr, amp=0.25),
                make_sine_float(220.0, 0.2, sr=sr, amp=0.08),
                np.zeros(int(1.0 * sr), dtype=np.float32),
            ]
        )
        pcm_bytes = float_to_pcm16_bytes(audio)

        # 1) JSON
        payload = {
            "audio_b64": base64.b64encode(pcm_bytes).decode("ascii"),
            "sample_rate": sr,
            "partial_text": "今天的构建都通过了吗？",
        }
        code, _, body = call_asgi(
            self.app,
            "POST",
            "/vad/turn_detect",
            body=json.dumps(payload).encode("utf-8"),
            headers={"content-type": "application/json"},
        )
        self.assertEqual(code, 200)
        res = json.loads(body.decode("utf-8"))
        self.assertTrue(res["complete"])
        self.assertEqual(res["engine"], "heuristic")
        self.assertIn("probability", res)
        self.assertIn("recommended_wait_ms", res)

        # 2) Binary PCM16 + query params
        code2, _, body2 = call_asgi(
            self.app,
            "POST",
            "/vad/turn_detect",
            body=float_to_pcm16_bytes(make_sine_float(220.0, 0.5, sr=sr, amp=0.2)),
            headers={"content-type": "application/octet-stream"},
            query_string="sample_rate=16000&partial_text=%E7%84%B6%E5%90%8E",
        )
        self.assertEqual(code2, 200)
        res2 = json.loads(body2.decode("utf-8"))
        self.assertFalse(res2["complete"])
        self.assertEqual(res2["engine"], "heuristic")

        # 3) Negative: invalid base64 -> 400
        code3, _, _ = call_asgi(
            self.app,
            "POST",
            "/vad/turn_detect",
            body=json.dumps({"audio_b64": "!!!not-base64!!!"}).encode("utf-8"),
            headers={"content-type": "application/json"},
        )
        self.assertEqual(code3, 400)

        # 4) JSON audio_base64 raw PCM16 without sample_rate + silence_ms
        code4, _, body4 = call_asgi(
            self.app,
            "POST",
            "/vad/turn_detect",
            body=json.dumps(
                {
                    "audio_base64": base64.b64encode(pcm_bytes).decode("ascii"),
                    "partial_text": "帮我看一下状态",
                    "silence_ms": 1300,
                }
            ).encode("utf-8"),
            headers={"content-type": "application/json"},
        )
        self.assertEqual(code4, 200)
        res4 = json.loads(body4.decode("utf-8"))
        self.assertTrue(res4["complete"])

    def test_host_loopback_check_and_health_token_mismatch(self) -> None:
        token = "stale-check-token-12345"
        authed_app = server.create_app(self.engine, auth_token=token)

        # Non-loopback Host header (DNS rebinding) -> 403
        c_host, _, _ = call_asgi(
            authed_app,
            "GET",
            "/health",
            headers={"host": "evil.example.com:17389"},
        )
        self.assertEqual(c_host, 403)

        # Unauthenticated /health still returns 200 with authRequired=True
        c_unauth, _, b_unauth = call_asgi(authed_app, "GET", "/health")
        self.assertEqual(c_unauth, 200)
        self.assertTrue(json.loads(b_unauth.decode("utf-8"))["authRequired"])

        # Mismatched Bearer token on /health immediately returns 401 (prevents stale worker deadlock)
        c_bad, _, _ = call_asgi(
            authed_app,
            "GET",
            "/health",
            headers={"authorization": "Bearer stale-wrong-token"},
        )
        self.assertEqual(c_bad, 401)

        # Matching Bearer token on /health and /auth/check returns 200
        c_ok, _, _ = call_asgi(
            authed_app,
            "GET",
            "/health",
            headers={"authorization": f"Bearer {token}"},
        )
        self.assertEqual(c_ok, 200)
        c_check_bad, _, _ = call_asgi(authed_app, "GET", "/auth/check")
        self.assertEqual(c_check_bad, 401)
        c_check_ok, _, _ = call_asgi(
            authed_app,
            "GET",
            "/auth/check",
            headers={"authorization": f"Bearer {token}"},
        )
        self.assertEqual(c_check_ok, 200)

    def test_tts_and_stt_unload_endpoints_loaded_and_unloaded_idempotent(self) -> None:
        # 1) POST /tts/unload when backend is loaded
        self.assertIsNotNone(self.engine.active_backend)
        self.assertTrue(self.engine.active_backend.loaded)
        with mock.patch.object(server, "_get_metal_memory_mb", return_value=(12.5, 512.0, 4.0)):
            c1, _, b1 = call_asgi(self.app, "POST", "/tts/unload")
        self.assertEqual(c1, 200)
        d1 = json.loads(b1.decode("utf-8"))
        self.assertTrue(d1["ok"])
        self.assertFalse(d1["modelLoaded"])
        self.assertEqual(d1["metalActiveMb"], 12.5)
        self.assertEqual(d1["metalCacheMb"], 4.0)
        self.assertIsNone(self.engine.active_backend)

        # 2) POST /tts/unload again when no TTS model is loaded (safe & idempotent)
        with mock.patch.object(server, "_get_metal_memory_mb", return_value=(0.0, 512.0, 0.0)):
            c2, _, b2 = call_asgi(self.app, "POST", "/tts/unload")
        self.assertEqual(c2, 200)
        d2 = json.loads(b2.decode("utf-8"))
        self.assertTrue(d2["ok"])
        self.assertFalse(d2["modelLoaded"])
        self.assertEqual(d2["metalActiveMb"], 0.0)
        self.assertEqual(d2["metalCacheMb"], 0.0)

        # 3) POST /stt/unload when STT model is loaded
        self.engine.stt._model = object()
        self.engine.stt._loaded_backend = "qwen3_asr"
        self.engine.stt._loaded_impl = "mlx"
        with mock.patch.object(server, "_get_metal_memory_mb", return_value=(8.0, 960.0, 2.0)):
            c3, _, b3 = call_asgi(self.app, "POST", "/stt/unload")
        self.assertEqual(c3, 200)
        d3 = json.loads(b3.decode("utf-8"))
        self.assertTrue(d3["ok"])
        self.assertFalse(d3["modelLoaded"])
        self.assertIn("idleUnloadSec", d3)
        self.assertIn("available", d3)
        self.assertEqual(d3["metalActiveMb"], 8.0)
        self.assertEqual(d3["metalCacheMb"], 2.0)
        self.assertIsNone(self.engine.stt._model)

        # 4) POST /stt/unload again when no STT model is loaded (safe & idempotent)
        with mock.patch.object(server, "_get_metal_memory_mb", return_value=(0.0, 960.0, 0.0)):
            c4, _, b4 = call_asgi(self.app, "POST", "/stt/unload")
        self.assertEqual(c4, 200)
        d4 = json.loads(b4.decode("utf-8"))
        self.assertTrue(d4["ok"])
        self.assertFalse(d4["modelLoaded"])
        self.assertEqual(d4["metalActiveMb"], 0.0)
        self.assertEqual(d4["metalCacheMb"], 0.0)

    def test_health_and_stt_health_report_memory_visibility_fields(self) -> None:
        with (
            mock.patch.object(server, "_get_metal_memory_mb", return_value=(123.4, 987.6, 32.1)),
            mock.patch.object(server, "get_total_unified_mb", return_value=16384.0),
        ):
            c_h, _, b_h = call_asgi(self.app, "GET", "/health")
            c_s, _, b_s = call_asgi(self.app, "GET", "/stt/health")

        self.assertEqual(c_h, 200)
        dh = json.loads(b_h.decode("utf-8"))
        for key in ("rssMb", "peakRssMb", "metalActiveMb", "metalCacheMb", "metalPeakMb", "totalUnifiedMb"):
            self.assertIn(key, dh, f"/health missing {key}")
            self.assertIsInstance(dh[key], (int, float))
        self.assertEqual(dh["metalActiveMb"], 123.4)
        self.assertEqual(dh["metalCacheMb"], 32.1)
        self.assertEqual(dh["metalPeakMb"], 987.6)
        self.assertEqual(dh["totalUnifiedMb"], 16384.0)
        self.assertIn("ttsIdleUnloadSec", dh)
        self.assertIn("stt", dh)

        self.assertEqual(c_s, 200)
        ds = json.loads(b_s.decode("utf-8"))
        for key in ("rssMb", "peakRssMb", "metalActiveMb", "metalCacheMb", "metalPeakMb", "totalUnifiedMb"):
            self.assertIn(key, ds, f"/stt/health missing {key}")
            self.assertIsInstance(ds[key], (int, float))
        self.assertEqual(ds["metalActiveMb"], 123.4)
        self.assertEqual(ds["metalCacheMb"], 32.1)
        self.assertEqual(ds["metalPeakMb"], 987.6)
        self.assertEqual(ds["totalUnifiedMb"], 16384.0)


# ---------------------------------------------------------------------------
# 5. MLX Memory Release Ordering, Ref Audio LRU & Low-Memory Policy Tests
# ---------------------------------------------------------------------------


class TestMemoryReleaseAndLowMemPolicy(unittest.TestCase):
    def _make_fake_mlx_core(
        self,
        events: list[str],
        lock_to_check: threading.Lock | None = None,
        lock_states: list[bool] | None = None,
    ) -> SimpleNamespace:
        def _sync() -> None:
            events.append("mx.synchronize")
            if lock_to_check is not None and lock_states is not None:
                lock_states.append(lock_to_check.locked())

        def _clear_cache() -> None:
            events.append("mx.clear_cache")
            if lock_to_check is not None and lock_states is not None:
                lock_states.append(lock_to_check.locked())

        return SimpleNamespace(
            synchronize=_sync,
            clear_cache=_clear_cache,
            get_active_memory=lambda: 128 * 1024 * 1024,
            get_cache_memory=lambda: 32 * 1024 * 1024,
            get_peak_memory=lambda: 512 * 1024 * 1024,
        )

    def test_mlx_backend_unload_gc_precedes_sync_and_clear_cache_under_metal_lock(self) -> None:
        events: list[str] = []
        lock_states: list[bool] = []
        metal_lock = threading.Lock()
        backend = server.MlxQwenVoiceDesignBackend(Path("/nonexistent"), metal_lock=metal_lock)
        backend._model = object()
        backend._model_id = "fake-base"
        backend._ref_audio_cache["k1"] = object()
        backend.loaded = True

        fake_mx = self._make_fake_mlx_core(events, lock_to_check=metal_lock, lock_states=lock_states)

        def _fake_gc() -> int:
            self.assertIsNone(backend._model)
            self.assertEqual(len(backend._ref_audio_cache), 0)
            self.assertFalse(backend.loaded)
            events.append("gc.collect")
            return 0

        def _wrapped_clear() -> None:
            events.append("_clear_mlx_cache")
            self.assertTrue(metal_lock.locked())
            fake_mx.clear_cache()

        with (
            mock.patch.dict(sys.modules, {"mlx.core": fake_mx}),
            mock.patch.object(server.gc, "collect", side_effect=_fake_gc),
            mock.patch.object(server, "_clear_mlx_cache", side_effect=_wrapped_clear),
        ):
            backend.unload()

        self.assertEqual(events, ["gc.collect", "mx.synchronize", "_clear_mlx_cache", "mx.clear_cache"])
        self.assertEqual(lock_states, [True, True])
        self.assertFalse(metal_lock.locked())

    def test_mlx_backend_swap_gc_precedes_sync_clear_and_reload(self) -> None:
        events: list[str] = []
        metal_lock = threading.Lock()
        backend = server.MlxQwenVoiceDesignBackend(Path("/nonexistent"), metal_lock=metal_lock)
        backend._model = object()
        backend._model_id = "fake-base"
        backend._ref_audio_cache["k1"] = object()
        backend.loaded = True

        fake_mx = self._make_fake_mlx_core(events)
        new_model = object()

        def _fake_load_model(ref: str):
            events.append(f"load_model:{ref}")
            return new_model

        def _fake_gc() -> int:
            self.assertIsNone(backend._model)
            self.assertEqual(len(backend._ref_audio_cache), 0)
            events.append("gc.collect")
            return 0

        def _wrapped_clear() -> None:
            events.append("_clear_mlx_cache")
            self.assertTrue(metal_lock.locked())
            fake_mx.clear_cache()

        fake_utils = SimpleNamespace(load_model=_fake_load_model)
        with (
            mock.patch.dict(
                sys.modules,
                {
                    "mlx.core": fake_mx,
                    "mlx_audio": SimpleNamespace(),
                    "mlx_audio.tts": SimpleNamespace(),
                    "mlx_audio.tts.utils": fake_utils,
                },
            ),
            mock.patch.object(server.gc, "collect", side_effect=_fake_gc),
            mock.patch.object(server, "_clear_mlx_cache", side_effect=_wrapped_clear),
        ):
            with backend._lock:
                backend._swap_model_locked("/fake/vd", switched_to_vd=True)

        self.assertEqual(
            events,
            ["gc.collect", "mx.synchronize", "_clear_mlx_cache", "mx.clear_cache", "load_model:/fake/vd"],
        )
        self.assertIs(backend._model, new_model)
        self.assertTrue(backend._fallback_switched_to_vd)
        self.assertEqual(len(backend._ref_audio_cache), 0)

    def test_voice_engine_unload_tts_gc_precedes_clear_cache_under_metal_lock(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            backend = _DummyStreamingBackend([(make_sine_float(220.0, 0.1, sr=24000), 24000)])
            engine = _build_test_engine(tmp, backend=backend)

            events: list[str] = []
            lock_states: list[bool] = []
            fake_mx = self._make_fake_mlx_core(
                events, lock_to_check=server.METAL_LOCK, lock_states=lock_states
            )

            def _fake_gc() -> int:
                self.assertIsNone(engine.active_backend)
                events.append("gc.collect")
                return 0

            def _wrapped_clear() -> None:
                events.append("_clear_mlx_cache")
                self.assertTrue(server.METAL_LOCK.locked())
                fake_mx.clear_cache()

            with (
                mock.patch.dict(sys.modules, {"mlx.core": fake_mx}),
                mock.patch.object(server.gc, "collect", side_effect=_fake_gc),
                mock.patch.object(server, "_clear_mlx_cache", side_effect=_wrapped_clear),
            ):
                engine.unload_tts()

            self.assertEqual(
                events,
                ["gc.collect", "mx.synchronize", "_clear_mlx_cache", "mx.clear_cache"],
            )
            self.assertEqual(lock_states, [True, True])
            self.assertFalse(server.METAL_LOCK.locked())

    def test_stt_unload_gc_precedes_sync_and_clear_cache_under_metal_lock(self) -> None:
        events: list[str] = []
        lock_states: list[bool] = []
        metal_lock = threading.Lock()
        eng = stt.LocalSTTEngine(Path("/nonexistent"), metal_lock)
        eng._model = object()
        eng._loaded_backend = "qwen3_asr"
        eng._loaded_impl = "mlx"

        fake_mx = self._make_fake_mlx_core(events, lock_to_check=metal_lock, lock_states=lock_states)

        def _fake_gc() -> int:
            self.assertIsNone(eng._model)
            events.append("gc.collect")
            return 0

        def _wrapped_clear() -> None:
            events.append("_clear_mlx_cache")
            self.assertTrue(metal_lock.locked())
            fake_mx.clear_cache()

        with (
            mock.patch.dict(sys.modules, {"mlx.core": fake_mx}),
            mock.patch.object(stt.gc, "collect", side_effect=_fake_gc),
            mock.patch.object(stt, "_clear_mlx_cache", side_effect=_wrapped_clear),
        ):
            eng.unload()
            # Calling unload again when already unloaded must be a safe no-op
            eng.unload()

        self.assertEqual(events, ["gc.collect", "mx.synchronize", "_clear_mlx_cache", "mx.clear_cache"])
        self.assertEqual(lock_states, [True, True])
        self.assertFalse(metal_lock.locked())

    def test_ref_audio_cache_lru_caps_at_4_entries(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            paths = []
            for idx in range(6):
                p = tmp / f"voice_{idx}.wav"
                p.write_bytes(b"fake")
                paths.append(p)

            load_calls: list[str] = []

            def _fake_load_audio(path_str: str, sample_rate: int = 24000):
                load_calls.append(Path(path_str).name)
                return f"mx_arr:{Path(path_str).name}"

            backend = server.MlxQwenVoiceDesignBackend(tmp)
            fake_utils = SimpleNamespace(load_audio=_fake_load_audio)
            with mock.patch.dict(
                sys.modules,
                {"mlx_audio": SimpleNamespace(), "mlx_audio.utils": fake_utils},
            ):
                for idx in range(4):
                    backend._load_ref_audio_mx(paths[idx])
                self.assertEqual(len(backend._ref_audio_cache), 4)

                # Touch voice_0 so it becomes most recently used (no reload)
                self.assertEqual(backend._load_ref_audio_mx(paths[0]), "mx_arr:voice_0.wav")
                self.assertEqual(len(load_calls), 4)

                # Adding voice_4 evicts voice_1 (LRU), keeping voice_0
                backend._load_ref_audio_mx(paths[4])
                self.assertEqual(len(backend._ref_audio_cache), 4)
                keys = [Path(k[0]).name for k in backend._ref_audio_cache.keys()]
                self.assertEqual(keys, ["voice_2.wav", "voice_3.wav", "voice_0.wav", "voice_4.wav"])

                # Adding voice_5 evicts voice_2
                backend._load_ref_audio_mx(paths[5])
                self.assertEqual(len(backend._ref_audio_cache), 4)
                keys2 = [Path(k[0]).name for k in backend._ref_audio_cache.keys()]
                self.assertEqual(keys2, ["voice_3.wav", "voice_0.wav", "voice_4.wav", "voice_5.wav"])

                # Updating mtime_ns invalidates cached entry for that file without growing cache
                st_before = paths[5].stat()
                os.utime(paths[5], ns=(st_before.st_atime_ns, st_before.st_mtime_ns + 1_000_000))
                calls_before = len(load_calls)
                backend._load_ref_audio_mx(paths[5])
                self.assertEqual(len(load_calls), calls_before + 1)
                self.assertEqual(len(backend._ref_audio_cache), 4)

    def test_low_mem_mode_env_and_default_tts_idle_cap(self) -> None:
        # Existing default constant and CLI arg parsing remain unchanged
        self.assertEqual(server.DEFAULT_TTS_IDLE_UNLOAD_SEC, 180)
        self.assertEqual(server.parse_args([]).tts_idle_unload_sec, 180)
        self.assertEqual(server.parse_args(["--tts-idle-unload-sec", "240"]).tts_idle_unload_sec, 240)
        self.assertEqual(server.parse_args(["--tts-idle-unload-sec", "45"]).tts_idle_unload_sec, 45)

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            # 1) auto on 16GB macOS -> low-mem enabled (caps default 180s to 90s, preserves smaller 45s)
            with (
                mock.patch.dict(os.environ, {"AGY_PET_LOW_MEM": "auto"}),
                mock.patch.object(server.sys, "platform", "darwin"),
                mock.patch.object(server, "get_total_unified_mb", return_value=16384.0),
            ):
                self.assertTrue(server.is_low_mem_mode())
                self.assertEqual(server.resolve_tts_idle_unload_sec(180), server.LOW_MEM_TTS_IDLE_UNLOAD_SEC)
                self.assertEqual(server.resolve_tts_idle_unload_sec(45), 45)
                eng_low = _build_test_engine(tmp)
                self.assertTrue(eng_low._low_mem_mode)
                self.assertEqual(eng_low._tts_idle_unload_sec, server.LOW_MEM_TTS_IDLE_UNLOAD_SEC)
                eng_low.unload()

            # 2) auto on 32GB macOS -> low-mem disabled (keeps 180s)
            with (
                mock.patch.dict(os.environ, {"AGY_PET_LOW_MEM": "auto"}),
                mock.patch.object(server.sys, "platform", "darwin"),
                mock.patch.object(server, "get_total_unified_mb", return_value=32768.0),
            ):
                self.assertFalse(server.is_low_mem_mode())
                self.assertEqual(server.resolve_tts_idle_unload_sec(180), 180)
                eng_hi = _build_test_engine(tmp)
                self.assertFalse(eng_hi._low_mem_mode)
                self.assertEqual(eng_hi._tts_idle_unload_sec, 180)
                eng_hi.unload()

            # 3) explicit AGY_PET_LOW_MEM=1 overrides 32GB detection
            with (
                mock.patch.dict(os.environ, {"AGY_PET_LOW_MEM": "1"}),
                mock.patch.object(server, "get_total_unified_mb", return_value=32768.0),
            ):
                self.assertTrue(server.is_low_mem_mode())
                self.assertEqual(server.resolve_tts_idle_unload_sec(180), server.LOW_MEM_TTS_IDLE_UNLOAD_SEC)

            # 4) explicit AGY_PET_LOW_MEM=0 overrides 16GB detection
            with (
                mock.patch.dict(os.environ, {"AGY_PET_LOW_MEM": "0"}),
                mock.patch.object(server.sys, "platform", "darwin"),
                mock.patch.object(server, "get_total_unified_mb", return_value=16384.0),
            ):
                self.assertFalse(server.is_low_mem_mode())
                self.assertEqual(server.resolve_tts_idle_unload_sec(180), 180)

    def test_low_mem_tts_idle_unload_env_override(self) -> None:
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("AGY_PET_LOW_MEM_TTS_IDLE_UNLOAD_SEC", None)
            self.assertEqual(server.resolve_tts_idle_unload_sec(180, low_mem=True), 90)

        with mock.patch.dict(os.environ, {"AGY_PET_LOW_MEM_TTS_IDLE_UNLOAD_SEC": "120"}):
            self.assertEqual(server.resolve_tts_idle_unload_sec(180, low_mem=True), 120)
            self.assertEqual(server.resolve_tts_idle_unload_sec(45, low_mem=True), 45)
            self.assertEqual(server.resolve_tts_idle_unload_sec(180, low_mem=False), 180)

        with mock.patch.dict(os.environ, {"AGY_PET_LOW_MEM_TTS_IDLE_UNLOAD_SEC": "5"}):
            self.assertEqual(server.resolve_tts_idle_unload_sec(180, low_mem=True), 15)

        with mock.patch.dict(os.environ, {"AGY_PET_LOW_MEM_TTS_IDLE_UNLOAD_SEC": "invalid"}):
            self.assertEqual(server.resolve_tts_idle_unload_sec(180, low_mem=True), 90)

    def test_mlx_tts_cache_limit_resolution_and_configure(self) -> None:
        # STT keeps its 64MB default untouched; TTS uses 256MB in low-mem and 512MB otherwise.
        self.assertEqual(stt.DEFAULT_MLX_CACHE_LIMIT_MB, 64)
        self.assertEqual(server.LOW_MEM_MLX_TTS_CACHE_LIMIT_MB, 256)
        self.assertEqual(server.DEFAULT_MLX_TTS_CACHE_LIMIT_MB, 512)

        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("AGY_PET_MLX_CACHE_LIMIT_MB", None)
            os.environ.pop("AGY_PET_MLX_TTS_CACHE_LIMIT_MB", None)
            self.assertEqual(server.resolve_mlx_tts_cache_limit_mb(low_mem=True), 256)
            self.assertEqual(server.resolve_mlx_tts_cache_limit_mb(low_mem=False), 512)

        with mock.patch.dict(os.environ, {"AGY_PET_MLX_CACHE_LIMIT_MB": "128"}, clear=False):
            os.environ.pop("AGY_PET_MLX_TTS_CACHE_LIMIT_MB", None)
            self.assertEqual(server.resolve_mlx_tts_cache_limit_mb(low_mem=True), 128)
            self.assertEqual(server.resolve_mlx_tts_cache_limit_mb(low_mem=False), 128)

        with mock.patch.dict(
            os.environ,
            {"AGY_PET_MLX_CACHE_LIMIT_MB": "128", "AGY_PET_MLX_TTS_CACHE_LIMIT_MB": "384"},
            clear=False,
        ):
            self.assertEqual(server.resolve_mlx_tts_cache_limit_mb(low_mem=True), 384)

        with mock.patch.dict(os.environ, {"AGY_PET_MLX_CACHE_LIMIT_MB": "not-a-num"}, clear=False):
            os.environ.pop("AGY_PET_MLX_TTS_CACHE_LIMIT_MB", None)
            self.assertEqual(server.resolve_mlx_tts_cache_limit_mb(low_mem=True), 256)
            self.assertEqual(server.resolve_mlx_tts_cache_limit_mb(low_mem=False), 512)

        applied_limits: list[int] = []
        fake_mx = SimpleNamespace(set_cache_limit=lambda b: applied_limits.append(int(b)))
        with (
            mock.patch.dict(sys.modules, {"mlx.core": fake_mx}),
            mock.patch.dict(os.environ, {"AGY_PET_MLX_CACHE_LIMIT_MB": "320"}, clear=False),
        ):
            os.environ.pop("AGY_PET_MLX_TTS_CACHE_LIMIT_MB", None)
            applied_mb = server._configure_mlx_limits()
        self.assertEqual(applied_mb, 320)
        self.assertEqual(applied_limits, [320 * 1024 * 1024])

    def test_mlx_conditional_cache_clear_in_synthesize_stream_and_unconditional_on_unload(self) -> None:
        cache_bytes_box = [128 * 1024 * 1024]
        clear_calls: list[str] = []
        sync_calls: list[str] = []
        limit_calls: list[int] = []

        def _orig_clear_cache() -> None:
            clear_calls.append("clear")

        fake_mx = SimpleNamespace(
            random=SimpleNamespace(seed=lambda s: None),
            set_cache_limit=lambda b: limit_calls.append(int(b)),
            synchronize=lambda: sync_calls.append("sync"),
            clear_cache=_orig_clear_cache,
            get_active_memory=lambda: 2600 * 1024 * 1024,
            get_cache_memory=lambda: cache_bytes_box[0],
            get_peak_memory=lambda: 4100 * 1024 * 1024,
        )

        # Direct helper checks: skips when <= limit, clears when > limit
        with mock.patch.dict(sys.modules, {"mlx.core": fake_mx}):
            cache_bytes_box[0] = 200 * 1024 * 1024
            self.assertFalse(server._maybe_clear_mlx_cache(limit_mb=256))
            cache_bytes_box[0] = 256 * 1024 * 1024
            self.assertFalse(server._maybe_clear_mlx_cache(limit_mb=256))
            self.assertEqual(len(clear_calls), 0)

            cache_bytes_box[0] = 257 * 1024 * 1024
            self.assertTrue(server._maybe_clear_mlx_cache(limit_mb=256))
            self.assertEqual(len(clear_calls), 1)

        clear_calls.clear()
        sync_calls.clear()
        limit_calls.clear()

        # End-to-end synthesize_stream with a fake model mimicking mlx_audio's internal mx.clear_cache()
        sr = 24000
        chunk_audio = make_sine_float(220.0, 0.25, sr=sr, amp=0.3)

        class _FakeICLModel:
            config = SimpleNamespace(tts_model_type="base")

            def generate(self, **kwargs):
                yield SimpleNamespace(audio=chunk_audio, sample_rate=sr)
                # Mirror mlx_audio qwen3_tts._generate_icl calling mx.clear_cache() at end
                sys.modules["mlx.core"].clear_cache()

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            refs_dir = tmp / "refs"
            refs_dir.mkdir(parents=True)
            ref_wav = refs_dir / "demo.wav"
            ref_wav.write_bytes(float_to_wav_bytes(make_sine_float(220.0, 0.2, sr=sr), sr=sr))

            metal_lock = threading.Lock()
            backend = server.MlxQwenVoiceDesignBackend(tmp / "models", metal_lock=metal_lock)
            backend._model = _FakeICLModel()
            backend._model_id = str(tmp / "models" / "qwen3-tts-base")
            backend.loaded = True
            backend._load_ref_audio_mx = mock.MagicMock(return_value=chunk_audio)

            voice_cfg = {"id": "demo", "seed": 1024, "refAudio": "refs/demo.wav", "refText": "hello"}
            emo_cfg = {"gainDb": 0.0}

            fake_mlx_pkg = SimpleNamespace(core=fake_mx)
            with (
                mock.patch.dict(sys.modules, {"mlx": fake_mlx_pkg, "mlx.core": fake_mx}),
                mock.patch.dict(os.environ, {"AGY_PET_LOW_MEM": "1"}, clear=False),
                mock.patch.object(server, "_resolve_voice_data_dir", return_value=tmp),
            ):
                os.environ.pop("AGY_PET_MLX_CACHE_LIMIT_MB", None)
                os.environ.pop("AGY_PET_MLX_TTS_CACHE_LIMIT_MB", None)

                # Case 1: cache (128MB) <= TTS limit (256MB) -> skip clear (0 clears) & restore mx.clear_cache
                cache_bytes_box[0] = 128 * 1024 * 1024
                chunks1 = list(backend.synthesize_stream("第一句测试", voice_cfg, emo_cfg, speed=1.0))
                self.assertEqual(len(chunks1), 1)
                self.assertEqual(len(clear_calls), 0)
                self.assertEqual(limit_calls[-1], 256 * 1024 * 1024)
                self.assertIs(fake_mx.clear_cache, _orig_clear_cache)

                # Case 2: cache (320MB) > TTS limit (256MB) -> single clear (no double-clear)
                cache_bytes_box[0] = 320 * 1024 * 1024
                chunks2 = list(backend.synthesize_stream("第二句测试", voice_cfg, emo_cfg, speed=1.0))
                self.assertEqual(len(chunks2), 1)
                self.assertEqual(len(clear_calls), 1)
                self.assertIs(fake_mx.clear_cache, _orig_clear_cache)

                # Case 3: unload() ALWAYS synchronizes & clears even when cache (32MB) <= limit (256MB)
                cache_bytes_box[0] = 32 * 1024 * 1024
                backend.unload()
                self.assertEqual(sync_calls, ["sync"])
                self.assertEqual(len(clear_calls), 2)

    def test_hotword_echo_hallucination_guard(self) -> None:
        from stt import is_hotword_echo_hallucination

        hw = [
            "大肥鱼", "DeepSeek", "Antigravity", "AGY-Pet",
            "Kubernetes", "K8s", "Docker", "GitHub",
            "PR", "API", "CPU", "RAM", "MLX", "Qwen3", "Daemon",
        ]
        # Positive: exact verbatim single/repeated hotword-list regurgitation
        self.assertTrue(
            is_hotword_echo_hallucination(
                "大肥鱼, DeepSeek, Antigravity, AGY-Pet, Kubernetes, K8s, Docker, GitHub, PR, API, CPU, RAM, MLX, Qwen3, Daemon",
                hw,
            )
        )
        self.assertTrue(
            is_hotword_echo_hallucination(
                "大肥鱼，DeepSeek，Antigravity，Kubernetes。",
                hw,
            )
        )
        # Negative: real human sentences mentioning multiple tech terms must NOT be rejected
        self.assertFalse(is_hotword_echo_hallucination("帮我看看 K8s 和 Docker 的 API 日志", hw))
        self.assertFalse(is_hotword_echo_hallucination("大肥鱼，今天帮我查一下 GitHub PR", hw))
        self.assertFalse(is_hotword_echo_hallucination("你好，你好。", hw))


# ---------------------------------------------------------------------------
# 6. Anti-Hallucination, Fail-Closed Empty Gates & Speaker-Lock Hardening Tests
# ---------------------------------------------------------------------------


class TestVoiceEngineFailClosedAndHardening(unittest.TestCase):
    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.tmp = Path(self._td.name)
        voice_data_dir = self.tmp / "voice_data"
        voice_data_dir.mkdir(parents=True, exist_ok=True)
        chunk = make_sine_float(330.0, 0.25, sr=16000, amp=0.3)
        self.dummy_backend = _DummyStreamingBackend([(chunk, 16000)])
        with mock.patch.dict(os.environ, {"AGY_PET_VOICE_DATA_DIR": str(voice_data_dir)}):
            self.engine = _build_test_engine(self.tmp, backend=self.dummy_backend)
        self.app = server.create_app(self.engine, auth_token="")

    def tearDown(self) -> None:
        self.engine.unload()
        self._td.cleanup()

    def test_empty_energy_and_duration_gates_fail_closed_with_filtered_true(self) -> None:
        sr = 16000
        eng = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock())
        eng.ensure_loaded = mock.MagicMock(return_value="qwen3_asr")

        # 1) Duration gate (<0.12s) -> filtered=True, filter_reason="duration_gate"
        tiny = make_sine_float(300.0, 0.08, sr=sr, amp=0.2)
        res_dur = eng.transcribe(float_to_wav_bytes(tiny, sr=sr))
        self.assertTrue(res_dur["ok"])
        self.assertEqual(res_dur["text"], "")
        self.assertTrue(res_dur["filtered"])
        self.assertEqual(res_dur["filterReason"], "duration_gate")
        self.assertEqual(res_dur["filter_reason"], "duration_gate")

        # 2) Energy gate (pure silence / sub-threshold) -> filtered=True, filter_reason="energy_gate"
        quiet = make_sine_float(300.0, 0.8, sr=sr, amp=0.001)
        res_energy = eng.transcribe(float_to_wav_bytes(quiet, sr=sr))
        self.assertTrue(res_energy["filtered"])
        self.assertEqual(res_energy["filterReason"], "energy_gate")
        self.assertEqual(res_energy["filter_reason"], "energy_gate")
        self.assertEqual(res_energy["text"], "")

        # 3) Qwen3-ASR returning "" or control tags only -> filtered=True, filter_reason="empty_transcript"
        class _EmptyQwenModel:
            def generate(self, samples, **kwargs):
                return SimpleNamespace(text="  <|zh|><|NEUTRAL|>  ", language="Chinese")

        eng._model = _EmptyQwenModel()
        eng._loaded_backend = "qwen3_asr"
        eng._loaded_impl = "mlx"
        speech = make_sine_float(260.0, 0.6, sr=sr, amp=0.18)
        res_empty = eng.transcribe(float_to_wav_bytes(speech, sr=sr), backend="qwen3_asr")
        self.assertTrue(res_empty["filtered"])
        self.assertEqual(res_empty["filterReason"], "empty_transcript")
        self.assertEqual(res_empty["filter_reason"], "empty_transcript")
        self.assertEqual(res_empty["text"], "")

        # 4) HTTP /stt/transcribe failsafe: even if transcribe returns text="" & filtered=False,
        # server.py MUST force filtered=True with filterReason="empty_transcript".
        self.engine.stt.transcribe = mock.MagicMock(
            return_value={
                "ok": True,
                "text": "   ",
                "raw_text": "",
                "rawText": "",
                "language": "Chinese",
                "duration_ms": 600,
                "trimmed_ms": 0,
                "engine": "qwen3_asr",
                "degraded": False,
                "filtered": False,
                "filterReason": "",
                "latency_ms": 5,
                "backend": "qwen3_asr",
                "durationSec": 0.6,
                "latencyMs": 5,
                "emotion": "",
            }
        )
        code, _, body = call_asgi(
            self.app,
            "POST",
            "/stt/transcribe",
            body=float_to_wav_bytes(speech, sr=sr),
            headers={"content-type": "audio/wav"},
        )
        self.assertEqual(code, 200)
        data = json.loads(body.decode("utf-8"))
        self.assertTrue(data["filtered"])
        self.assertEqual(data["filterReason"], "empty_transcript")
        self.assertEqual(data["filter_reason"], "empty_transcript")
        self.assertEqual(data["text"], "")

    def test_hardened_hotword_prompt_leak_and_noise_hallucination_filters(self) -> None:
        hw = [
            "大肥鱼",
            "DeepSeek",
            "Antigravity",
            "AGY-Pet",
            "Kubernetes",
            "K8s",
            "Docker",
            "GitHub",
            "Claude 大小姐",
            "PR",
            "API",
        ]
        # 1-2 pure hotwords + punctuation / commas / repetition MUST be blocked
        for sample in (
            "DeepSeek.",
            "Kubernetes，",
            "Claude 大小姐。",
            "大肥鱼, DeepSeek",
            "K8s，Docker。",
            "GitHub PR",
            "DeepSeek, DeepSeek, DeepSeek",
        ):
            with self.subTest(hotword_echo=sample):
                self.assertTrue(stt.is_hotword_echo_hallucination(sample, hw))

        # System prompt leak fragments MUST be blocked even when hotwords=None
        for leak in (
            "如果音频里没有清晰人声，请直接输出空字符串",
            "没有清晰人声",
            "请直接输出空字符串",
            "技术热词：Kubernetes, Docker",
            "技术热词",
            "请用简体中文普通话逐字忠实转写这段中文",
        ):
            with self.subTest(prompt_leak=leak):
                self.assertTrue(stt.is_prompt_leak_hallucination(leak))
                self.assertTrue(stt.is_hotword_echo_hallucination(leak, None))

        # Legitimate sentences mentioning hotwords or discussing hotwords in full context must NOT be blocked
        for valid in (
            "帮我看看 K8s 和 Docker 的 API 日志",
            "大肥鱼，今天帮我查一下 GitHub PR",
            "帮我修改一下 stt.py 里的技术热词列表，顺便补几个前端框架测试",
        ):
            with self.subTest(valid_sentence=valid):
                self.assertFalse(stt.is_hotword_echo_hallucination(valid, hw))
                self.assertIsNone(stt.detect_asr_hallucination(valid, effective_duration_sec=1.5, active_rms=0.12))

        # Common Chinese/English silence/noise hallucinations + punctuation + weak single-char fillers
        for phrase in (
            "谢谢观看",
            "感谢观看。",
            "感谢收看！",
            "请不吝点赞，订阅频道",
            "字幕",
            "字幕组",
            "中文字幕",
            "订阅频道",
            "Thank you for watching.",
            "thanks for watching!",
            "Subtitles by Amara.org",
            "MBC",
            "Amara.org",
        ):
            with self.subTest(hallucination=phrase):
                self.assertEqual(stt.detect_asr_hallucination(phrase), "noise_hallucination")

        self.assertEqual(stt.detect_asr_hallucination("。。。！？，"), "punctuation_only")
        self.assertEqual(
            stt.detect_asr_hallucination("嗯。", effective_duration_sec=0.35, active_rms=0.04),
            "short_noise_filler",
        )
        self.assertEqual(
            stt.detect_asr_hallucination("啊", effective_duration_sec=1.0, active_rms=0.008),
            "short_noise_filler",
        )
        self.assertEqual(
            stt.detect_asr_hallucination("uh", effective_duration_sec=0.30, active_rms=0.05),
            "short_noise_filler",
        )

        # End-to-end transcribe returns filtered=True & proper filter_reason
        sr = 16000
        speech = make_sine_float(260.0, 0.8, sr=sr, amp=0.15)
        wav_bytes = float_to_wav_bytes(speech, sr=sr)

        output_box = ["谢谢观看。"]

        class _HallucinatingASR:
            def generate(self, samples, **kwargs):
                return SimpleNamespace(text=output_box[0], language="Chinese")

        eng = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock())
        eng._model = _HallucinatingASR()
        eng._loaded_backend = "qwen3_asr"
        eng._loaded_impl = "mlx"
        eng.ensure_loaded = mock.MagicMock(return_value="qwen3_asr")

        r1 = eng.transcribe(wav_bytes, backend="qwen3_asr", hotwords=hw)
        self.assertTrue(r1["filtered"])
        self.assertEqual(r1["filterReason"], "noise_hallucination")
        self.assertEqual(r1["text"], "")

        output_box[0] = "没有清晰人声，直接输出空字符串"
        r2 = eng.transcribe(wav_bytes, backend="qwen3_asr", hotwords=hw)
        self.assertTrue(r2["filtered"])
        self.assertEqual(r2["filterReason"], "prompt_leak_hallucination")

        output_box[0] = "DeepSeek, Kubernetes"
        r3 = eng.transcribe(wav_bytes, backend="qwen3_asr", hotwords=hw)
        self.assertTrue(r3["filtered"])
        self.assertEqual(r3["filterReason"], "hotword_echo_hallucination")

        output_box[0] = "今天天气不错"
        r4 = eng.transcribe(wav_bytes, backend="qwen3_asr", hotwords=hw)
        self.assertFalse(r4["filtered"])
        self.assertEqual(r4["filterReason"], "")
        self.assertEqual(r4["text"], "今天天气不错")
        eng.unload()

    def test_speaker_lock_rejects_short_and_missing_embedding_when_active(self) -> None:
        import speaker_gate

        sr = 16000
        short_clip = make_sine_float(260.0, 0.24, sr=sr, amp=0.16)  # < 0.35s
        normal_clip = make_sine_float(260.0, 1.4, sr=sr, amp=0.16)
        e_owner = np.zeros(192, dtype=np.float32)
        e_owner[0] = 1.0

        # Case A: Persistent owner_enrolled=True (allow_enroll=True on L2)
        with tempfile.TemporaryDirectory() as td:
            mgr = speaker_gate.SpeakerGateManager(Path(td), voice_data_dir=Path(td))
            enroll_clip = make_sine_float(240.0, 4.0, sr=sr, amp=0.18)
            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e_owner),
            ):
                mgr.enroll_owner(enroll_clip, min_speech_sec=3.0)

            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e_owner),
            ):
                r_short = mgr.evaluate(
                    short_clip, session_id="own_s1", allow_enroll=True, neural_vad=False, speaker_lock=True
                )
            self.assertFalse(r_short.allowed)
            self.assertTrue(r_short.filtered)
            self.assertEqual(r_short.filter_reason, "too_short_unverified")

            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=None),
            ):
                r_no_emb = mgr.evaluate(
                    normal_clip, session_id="own_s1", allow_enroll=True, neural_vad=False, speaker_lock=True
                )
            self.assertFalse(r_no_emb.allowed)
            self.assertTrue(r_no_emb.filtered)
            self.assertEqual(r_no_emb.filter_reason, "embedding_unavailable")

        # Case B: Dynamic session lock in locked state (allow_enroll=True on L2)
        with tempfile.TemporaryDirectory() as td:
            mgr = speaker_gate.SpeakerGateManager(Path(td), voice_data_dir=Path(td))
            with mgr._sessions_lock:
                sess = mgr._get_or_create_session_locked("dyn_s1", "balanced")
                sess.enroll_initial(e_owner, speech_sec=2.5)
                self.assertEqual(sess.state, "locked")

            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e_owner),
            ):
                r_dyn_short = mgr.evaluate(
                    short_clip, session_id="dyn_s1", allow_enroll=True, neural_vad=False, speaker_lock=True
                )
            self.assertFalse(r_dyn_short.allowed)
            self.assertTrue(r_dyn_short.filtered)
            self.assertEqual(r_dyn_short.filter_reason, "too_short_unverified")

            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=None),
            ):
                r_dyn_no_emb = mgr.evaluate(
                    normal_clip, session_id="dyn_s1", allow_enroll=True, neural_vad=False, speaker_lock=True
                )
            self.assertFalse(r_dyn_no_emb.allowed)
            self.assertTrue(r_dyn_no_emb.filtered)
            self.assertEqual(r_dyn_no_emb.filter_reason, "embedding_unavailable")

    def test_noise_cannot_self_lock_and_provisional_resists_tv_hijack(self) -> None:
        import speaker_gate

        sr = 16000
        rng = np.random.default_rng(99)
        e_noise = np.zeros(192, dtype=np.float32)
        e_noise[0] = 1.0
        e_other = np.zeros(192, dtype=np.float32)
        e_other[1] = 1.0

        with tempfile.TemporaryDirectory() as td:
            mgr = speaker_gate.SpeakerGateManager(Path(td), voice_data_dir=Path(td))

            # 1) Low-RMS ambient noise, pink noise, and 60Hz hum MUST NOT self-lock dynamic session!
            low_rms_noise = make_sine_float(260.0, 2.2, sr=sr, amp=0.012)  # rms ~ 0.0085 < ENROLL_MIN_RMS
            w = rng.normal(0.0, 1.0, int(2.2 * sr))
            W = np.fft.rfft(w)
            freqs = np.fft.rfftfreq(w.size, d=1.0 / sr)
            W[1:] /= np.sqrt(freqs[1:])
            W[0] = 0.0
            pink_noise = np.fft.irfft(W).astype(np.float32)
            pink_noise *= 0.06 / max(float(np.sqrt(np.mean(pink_noise * pink_noise))), 1e-6)
            hum_60hz = make_sine_float(60.0, 2.2, sr=sr, amp=0.08)

            for label, clip in (
                ("low_rms", low_rms_noise),
                ("pink_noise", pink_noise),
                ("hum_60hz", hum_60hz),
            ):
                with self.subTest(noise_case=label):
                    with (
                        mock.patch.object(mgr, "speaker_available", return_value=True),
                        mock.patch.object(mgr, "vad_available", return_value=False),
                        mock.patch.object(mgr, "extract_embedding", return_value=e_noise),
                    ):
                        r = mgr.evaluate(
                            clip, session_id=f"noise_{label}", allow_enroll=True, neural_vad=False, speaker_lock=True
                        )
                    self.assertEqual(r.lock_state, "probing", f"{label} must never self-lock")
                    self.assertEqual(r.enrolled_speech_sec, 0.0)
                    self.assertIsNone(r.speaker_score)

            # 2) Provisional state: 2-3 rejections or 4+ far-field TV utterances must NOT hijack centroid!
            self.assertGreaterEqual(speaker_gate.PROVISIONAL_AUTO_RESET_STREAK, 4)
            with mgr._sessions_lock:
                sess = mgr._get_or_create_session_locked("tv_guard", "balanced")
                sess.enroll_initial(e_noise, speech_sec=1.3)
                self.assertEqual(sess.state, "provisional")

            far_tv = make_sine_float(260.0, 2.0, sr=sr, amp=0.035)  # rms ~ 0.025 < PROVISIONAL_RESET_MIN_RMS
            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e_other),
            ):
                for idx in range(5):
                    r_tv = mgr.evaluate(
                        far_tv, session_id="tv_guard", allow_enroll=True, neural_vad=False, speaker_lock=True
                    )
                    self.assertTrue(r_tv.filtered, f"far-field TV attempt #{idx + 1} must stay rejected")
                    self.assertEqual(r_tv.lock_state, "provisional")

            # Clean near-field utterance only recovers once rejected_streak reaches threshold (>=4)
            with mgr._sessions_lock:
                sess2 = mgr._get_or_create_session_locked("near_guard", "balanced")
                sess2.enroll_initial(e_noise, speech_sec=1.3)

            near_speech = make_sine_float(260.0, 2.0, sr=sr, amp=0.16)
            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e_other),
            ):
                for _ in range(3):
                    r_pre = mgr.evaluate(
                        near_speech, session_id="near_guard", allow_enroll=True, neural_vad=False, speaker_lock=True
                    )
                    self.assertTrue(r_pre.filtered)
                    self.assertEqual(r_pre.lock_state, "provisional")
                r_4th = mgr.evaluate(
                    near_speech, session_id="near_guard", allow_enroll=True, neural_vad=False, speaker_lock=True
                )
                self.assertTrue(r_4th.allowed)
                self.assertEqual(r_4th.lock_state, "locked")

    def test_guest_wake_strips_hotwords_filters_hallucinations_and_requires_prefix_match(self) -> None:
        import speaker_gate

        aliases = ["大肥鱼", "Claude 大小姐", "Claude", "千问"]
        # Sentence-start prefix match works with optional leading fillers
        self.assertEqual(speaker_gate.matches_guest_wake("嘿，大肥鱼帮我查下天气", aliases), (True, "大肥鱼"))
        self.assertEqual(speaker_gate.matches_guest_wake("Hey, Claude, check this PR", aliases), (True, "Claude"))
        # Mid-sentence substring inside first 14 chars MUST NOT match!
        self.assertEqual(speaker_gate.matches_guest_wake("我昨天用了大肥鱼的接口", aliases), (False, ""))
        self.assertEqual(speaker_gate.matches_guest_wake("听说同事在用千问做项目", aliases), (False, ""))
        self.assertEqual(speaker_gate.matches_guest_wake("clauded speech here", aliases), (False, ""))

        # HTTP /stt/transcribe guest_wake retry MUST NOT pass tech hotwords or pack_id
        sr = 16000
        e_owner = np.zeros(192, dtype=np.float32)
        e_owner[0] = 1.0
        e_guest = np.zeros(192, dtype=np.float32)
        e_guest[1] = 1.0
        enroll_audio = make_sine_float(240.0, 4.0, sr=sr, amp=0.18)
        guest_audio = make_sine_float(280.0, 1.8, sr=sr, amp=0.16)
        guest_wav = float_to_wav_bytes(guest_audio, sr=sr)

        mgr = self.engine.speaker_gate
        with (
            mock.patch.object(mgr, "speaker_available", return_value=True),
            mock.patch.object(mgr, "vad_available", return_value=False),
            mock.patch.object(mgr, "extract_embedding", return_value=e_owner),
        ):
            mgr.enroll_owner(enroll_audio, min_speech_sec=3.0)

        captured_calls: list[dict[str, object]] = []
        wake_text_box = ["大肥鱼, DeepSeek"]

        def _spy_transcribe(
            audio_bytes,
            backend="auto",
            language="zh",
            hotwords=None,
            pack_id="",
            **kwargs,
        ):
            captured_calls.append(
                {
                    "hotwords": hotwords,
                    "pack_id": pack_id,
                    "prompt": kwargs.get("prompt"),
                    "max_hotwords": kwargs.get("max_hotwords"),
                    "speaker_verified": kwargs.get("speaker_verified"),
                }
            )
            txt = wake_text_box[0]
            return {
                "ok": True,
                "text": txt,
                "raw_text": txt,
                "rawText": txt,
                "language": "Chinese",
                "duration_ms": 1800,
                "trimmed_ms": 0,
                "engine": "qwen3_asr",
                "degraded": False,
                "filtered": False,
                "filterReason": "",
                "filter_reason": "",
                "latency_ms": 5,
                "backend": "qwen3_asr",
                "durationSec": 1.8,
                "latencyMs": 5,
                "emotion": "",
            }

        self.engine.stt.transcribe = mock.MagicMock(side_effect=_spy_transcribe)

        with (
            mock.patch.object(mgr, "speaker_available", return_value=True),
            mock.patch.object(mgr, "vad_available", return_value=False),
            mock.patch.object(mgr, "extract_embedding", return_value=e_guest),
            mock.patch.object(mgr, "_check_guest_wake_replay_blocked", return_value=False),
        ):
            # 1) Hotword echo on guest_wake retry must NOT promote guest, and hotwords must be stripped!
            c1, _, b1 = call_asgi(
                self.app,
                "POST",
                "/stt/transcribe",
                body=guest_wav,
                headers={"content-type": "audio/wav"},
                query_string=(
                    "session_id=gw_safe&speaker_lock=true&guest_wake_enabled=true"
                    "&guest_wake_words=%E5%A4%A7%E8%82%A5%E9%B1%BC"
                    "&hotwords=%E5%A4%A7%E8%82%A5%E9%B1%BC,DeepSeek,Kubernetes"
                    "&pack_id=dafeiyu&prompt=extra"
                ),
            )
            self.assertEqual(c1, 200)
            d1 = json.loads(b1.decode("utf-8"))
            self.assertTrue(d1["filtered"])
            self.assertEqual(d1["lockState"], "locked")
            self.assertEqual(len(captured_calls), 1)
            self.assertEqual(captured_calls[0]["hotwords"], [])
            self.assertEqual(captured_calls[0]["pack_id"], "")
            self.assertEqual(captured_calls[0]["prompt"], "")
            self.assertEqual(captured_calls[0]["max_hotwords"], 0)
            self.assertIs(captured_calls[0]["speaker_verified"], False)

            # 2) Mid-sentence mention must NOT promote guest
            wake_text_box[0] = "我昨天用了大肥鱼的接口"
            c2, _, b2 = call_asgi(
                self.app,
                "POST",
                "/stt/transcribe",
                body=guest_wav,
                headers={"content-type": "audio/wav"},
                query_string="session_id=gw_safe&speaker_lock=true&guest_wake_enabled=true&guest_wake_words=%E5%A4%A7%E8%82%A5%E9%B1%BC",
            )
            self.assertEqual(c2, 200)
            self.assertTrue(json.loads(b2.decode("utf-8"))["filtered"])

            # 3) Clean sentence-start wake call DOES promote guest
            wake_text_box[0] = "嘿，大肥鱼帮我看一下天气"
            c3, _, b3 = call_asgi(
                self.app,
                "POST",
                "/stt/transcribe",
                body=guest_wav,
                headers={"content-type": "audio/wav"},
                query_string="session_id=gw_safe&speaker_lock=true&guest_wake_enabled=true&guest_wake_words=%E5%A4%A7%E8%82%A5%E9%B1%BC",
            )
            self.assertEqual(c3, 200)
            d3 = json.loads(b3.decode("utf-8"))
            self.assertFalse(d3["filtered"])
            self.assertEqual(d3["lockState"], "guest_active")
            self.assertEqual(d3["guestWakeMatched"], "大肥鱼")

    def test_near_field_asr_cropping_excludes_far_field_audio(self) -> None:
        import speaker_gate

        sr = 16000
        # 5.0s quiet far-field TV + 0.5s gap + 1.4s loud near-field speech = 6.9s total
        far_field = make_sine_float(220.0, 5.0, sr=sr, amp=0.02)
        gap = np.zeros(int(0.5 * sr), dtype=np.float32)
        near_field = make_sine_float(280.0, 1.4, sr=sr, amp=0.22)
        full_audio = np.concatenate([far_field, gap, near_field]).astype(np.float32)

        near_start = far_field.size + gap.size
        near_end = full_audio.size
        cropped = speaker_gate._build_padded_asr_samples(
            full_audio, [(near_start, near_end)], pad_sec=0.20, sample_rate=sr
        )
        # Should be ~1.6s (1.4s near-field + 0.2s leading pad), NEVER ~6.9s!
        self.assertGreaterEqual(cropped.size, int(1.5 * sr))
        self.assertLess(cropped.size, int(2.2 * sr))

        vad_result = speaker_gate.VADResult(
            has_speech=True,
            speech_samples=np.concatenate([far_field, near_field]),
            speech_sec=6.4,
            total_sec=6.9,
            speech_ratio=6.4 / 6.9,
            segments_count=2,
            backend="ten_vad",
            dominant_samples=near_field,
            dominant_speech_sec=1.4,
            asr_samples=cropped,
            near_field_cropped=True,
        )

        seen_predecoded_lens: list[int] = []

        def _capture_transcribe(*args, **kwargs):
            pre = kwargs.get("predecoded_samples")
            if pre is not None:
                seen_predecoded_lens.append(int(pre.size))
            return {
                "ok": True,
                "text": "近场语音",
                "raw_text": "近场语音",
                "rawText": "近场语音",
                "language": "Chinese",
                "duration_ms": 6900,
                "trimmed_ms": 5000,
                "engine": "qwen3_asr",
                "degraded": False,
                "filtered": False,
                "filterReason": "",
                "filter_reason": "",
                "latency_ms": 6,
                "backend": "qwen3_asr",
                "durationSec": 6.9,
                "latencyMs": 6,
                "emotion": "",
            }

        self.engine.stt.transcribe = mock.MagicMock(side_effect=_capture_transcribe)
        e_owner = np.zeros(192, dtype=np.float32)
        e_owner[0] = 1.0

        with (
            mock.patch.object(self.engine.speaker_gate, "vad_available", return_value=True),
            mock.patch.object(self.engine.speaker_gate, "speaker_available", return_value=True),
            mock.patch.object(self.engine.speaker_gate.vad, "extract_speech", return_value=vad_result),
            mock.patch.object(self.engine.speaker_gate, "extract_embedding", return_value=e_owner),
        ):
            code, _, body = call_asgi(
                self.app,
                "POST",
                "/stt/transcribe",
                body=float_to_wav_bytes(full_audio, sr=sr),
                headers={"content-type": "audio/wav"},
                query_string="session_id=nf_crop&neural_vad=true&speaker_lock=true",
            )

        self.assertEqual(code, 200)
        res = json.loads(body.decode("utf-8"))
        self.assertFalse(res["filtered"])
        self.assertEqual(res["text"], "近场语音")
        self.assertEqual(len(seen_predecoded_lens), 1)
        # ASR MUST receive ONLY the ~1.6s padded near-field slice, NOT the 6.9s full buffer!
        self.assertEqual(seen_predecoded_lens[0], cropped.size)
        self.assertLess(seen_predecoded_lens[0], int(full_audio.size * 0.35))

    def test_short_pet_name_and_tech_term_pass_for_verified_and_strong_speech(self) -> None:
        hw = [
            "Gemini",
            "Gemini 娘",
            "大肥鱼",
            "Claude",
            "Claude 大小姐",
            "DeepSeek",
            "Antigravity",
            "AGY-Pet",
            "Kubernetes",
            "K8s",
            "Docker",
            "GitHub",
            "PR",
            "API",
        ]
        short_valid_calls = (
            "Gemini 娘",
            "大肥鱼",
            "Claude 大小姐。",
            "Docker",
            "GitHub PR",
            "K8s，Docker。",
        )
        unconditional_rejects = (
            "如果音频里没有清晰人声，请直接输出空字符串",
            "没有清晰人声",
            "技术热词：Kubernetes, Docker",
            "DeepSeek, DeepSeek",
            "DeepSeek DeepSeek",
            "DeepSeek, DeepSeek, DeepSeek",
            "Gemini 娘，Gemini 娘",
            "Claude 大小姐，Claude 大小姐",
            "大肥鱼, DeepSeek, Kubernetes",
            "K8s Docker API",
            "Claude 大小姐, Gemini 娘, 大肥鱼",
            "大肥鱼, DeepSeek, Antigravity, Kubernetes",
            "大肥鱼, DeepSeek, Antigravity, Kubernetes 啊",
        )

        # 1) Bare calls (no audio metrics, e.g. guest_wake retry) remain strictly rejected.
        for sample in short_valid_calls:
            with self.subTest(bare_call=sample):
                self.assertTrue(stt.is_hotword_echo_hallucination(sample, hw))

        # 2) Owner-verified speech (CAM++ passed) with real energy/duration allows 1-2 non-repeated hotwords,
        #    even when tightly cropped (low p90/p20 SNR).
        for sample in short_valid_calls:
            with self.subTest(verified_pass=sample):
                self.assertFalse(
                    stt.is_hotword_echo_hallucination(
                        sample,
                        hw,
                        effective_duration_sec=0.90,
                        active_rms=0.25,
                        snr_ratio=1.1,
                        speaker_verified=True,
                    )
                )
                self.assertFalse(
                    stt.is_hotword_echo_hallucination(
                        sample,
                        hw,
                        effective_duration_sec=0.32,
                        active_rms=0.016,
                        snr_ratio=1.2,
                        speaker_verified=True,
                    )
                )

        # 3) Owner-verified speech STILL rejects weak/ultra-short/omitted metrics AND all unconditional hallucinations.
        self.assertTrue(
            stt.is_hotword_echo_hallucination(
                "Gemini 娘", hw, effective_duration_sec=0.25, active_rms=0.05, speaker_verified=True
            )
        )
        self.assertTrue(
            stt.is_hotword_echo_hallucination(
                "Gemini 娘", hw, effective_duration_sec=0.80, active_rms=0.010, speaker_verified=True
            )
        )
        self.assertTrue(stt.is_hotword_echo_hallucination("Gemini 娘", hw, speaker_verified=True))
        for bad in unconditional_rejects:
            with self.subTest(verified_still_rejects=bad):
                self.assertTrue(
                    stt.is_hotword_echo_hallucination(
                        bad,
                        hw,
                        effective_duration_sec=2.0,
                        active_rms=0.35,
                        snr_ratio=8.0,
                        speaker_verified=True,
                    )
                )

        # 4) Unverified speech (PTT / speaker_lock off): strong high-SNR speech passes 1-2 non-repeated hotwords,
        #    while weak RMS, low SNR, or short bursts stay rejected.
        for sample in short_valid_calls:
            with self.subTest(unverified_strong_pass=sample):
                self.assertFalse(
                    stt.is_hotword_echo_hallucination(
                        sample,
                        hw,
                        effective_duration_sec=0.60,
                        active_rms=0.08,
                        snr_ratio=4.5,
                        speaker_verified=False,
                    )
                )
                self.assertFalse(
                    stt.is_hotword_echo_hallucination(
                        sample,
                        hw,
                        effective_duration_sec=0.50,
                        active_rms=0.03,
                        snr_ratio=None,
                        speaker_verified=False,
                    )
                )
        for label, kwargs in (
            ("short_dur", {"effective_duration_sec": 0.40, "active_rms": 0.08, "snr_ratio": 5.0}),
            ("low_rms", {"effective_duration_sec": 0.80, "active_rms": 0.020, "snr_ratio": 5.0}),
            ("low_snr", {"effective_duration_sec": 0.80, "active_rms": 0.08, "snr_ratio": 1.5}),
        ):
            with self.subTest(unverified_weak_reject=label):
                self.assertTrue(
                    stt.is_hotword_echo_hallucination("Gemini 娘", hw, speaker_verified=False, **kwargs)
                )
        for bad in unconditional_rejects:
            with self.subTest(unverified_still_rejects=bad):
                self.assertTrue(
                    stt.is_hotword_echo_hallucination(
                        bad,
                        hw,
                        effective_duration_sec=2.0,
                        active_rms=0.35,
                        snr_ratio=8.0,
                        speaker_verified=False,
                    )
                )

    def test_transcribe_and_http_pass_owner_verified_pet_name_and_block_loops(self) -> None:
        sr = 16000
        # Build realistic padded speech (silence + clear voiced tone + silence => high SNR / None floor)
        padded_speech = np.concatenate(
            [
                np.zeros(int(0.25 * sr), dtype=np.float32),
                make_sine_float(260.0, 0.90, sr=sr, amp=0.22),
                np.zeros(int(0.25 * sr), dtype=np.float32),
            ]
        )
        # Tightly cropped continuous tone (p90/p20 ~ 1.0) simulating near-field cropped owner speech
        cropped_speech = make_sine_float(260.0, 0.90, sr=sr, amp=0.25)
        # Weak short audio simulating faint room noise
        weak_speech = make_sine_float(260.0, 0.35, sr=sr, amp=0.015)

        output_box = ["Gemini 娘"]

        class _MockQwen:
            def generate(self, samples, **kwargs):
                return SimpleNamespace(text=output_box[0], language="Chinese")

        eng = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock())
        eng._model = _MockQwen()
        eng._loaded_backend = "qwen3_asr"
        eng._loaded_impl = "mlx"
        eng.ensure_loaded = mock.MagicMock(return_value="qwen3_asr")

        # 1) Owner-verified tightly cropped speech calling pack pet name MUST pass
        r_owner = eng.transcribe(
            float_to_wav_bytes(cropped_speech, sr=sr),
            backend="qwen3_asr",
            pack_id="gemini-chan",
            speaker_verified=True,
        )
        self.assertFalse(r_owner["filtered"])
        self.assertEqual(r_owner["text"], "Gemini 娘")

        # 2) Strong PTT speech (speaker_verified=False) calling pet name MUST pass
        r_ptt = eng.transcribe(
            float_to_wav_bytes(padded_speech, sr=sr),
            backend="qwen3_asr",
            pack_id="gemini-chan",
            speaker_verified=False,
        )
        self.assertFalse(r_ptt["filtered"])
        self.assertEqual(r_ptt["text"], "Gemini 娘")

        # 3) Weak/short unverified audio echoing pet name MUST be rejected
        r_weak = eng.transcribe(
            float_to_wav_bytes(weak_speech, sr=sr),
            backend="qwen3_asr",
            pack_id="gemini-chan",
            speaker_verified=False,
        )
        self.assertTrue(r_weak["filtered"])
        self.assertEqual(r_weak["filterReason"], "hotword_echo_hallucination")

        # 4) Repeated loop and >=3 hotword regurgitation MUST still be rejected even when speaker_verified=True
        for bad_out in ("Gemini 娘，Gemini 娘", "Gemini, Docker, Kubernetes"):
            output_box[0] = bad_out
            r_bad = eng.transcribe(
                float_to_wav_bytes(padded_speech, sr=sr),
                backend="qwen3_asr",
                pack_id="gemini-chan",
                speaker_verified=True,
            )
            self.assertTrue(r_bad["filtered"], msg=f"expected rejection for {bad_out!r}")
            self.assertEqual(r_bad["filterReason"], "hotword_echo_hallucination")
        eng.unload()

        # 5) End-to-end HTTP /stt/transcribe: CAM++ owner verification passes speaker_verified=True
        #    and preserves "Gemini 娘"; without speaker_lock, speaker_verified=False is passed.
        e_owner = np.zeros(192, dtype=np.float32)
        e_owner[0] = 1.0
        mgr = self.engine.speaker_gate
        with (
            mock.patch.object(mgr, "speaker_available", return_value=True),
            mock.patch.object(mgr, "vad_available", return_value=False),
            mock.patch.object(mgr, "extract_embedding", return_value=e_owner),
        ):
            mgr.enroll_owner(make_sine_float(240.0, 4.0, sr=sr, amp=0.18), min_speech_sec=3.0)

        self.engine.stt._model = _MockQwen()
        self.engine.stt._loaded_backend = "qwen3_asr"
        self.engine.stt._loaded_impl = "mlx"
        self.engine.stt.ensure_loaded = mock.MagicMock(return_value="qwen3_asr")
        output_box[0] = "Gemini 娘"

        seen_verified: list[bool] = []
        orig_transcribe = self.engine.stt.transcribe

        def _wrap_transcribe(*args, **kwargs):
            seen_verified.append(bool(kwargs.get("speaker_verified", False)))
            return orig_transcribe(*args, **kwargs)

        with (
            mock.patch.object(self.engine.stt, "transcribe", side_effect=_wrap_transcribe),
            mock.patch.object(mgr, "speaker_available", return_value=True),
            mock.patch.object(mgr, "vad_available", return_value=False),
            mock.patch.object(mgr, "extract_embedding", return_value=e_owner),
        ):
            c_locked, _, b_locked = call_asgi(
                self.app,
                "POST",
                "/stt/transcribe",
                body=float_to_wav_bytes(cropped_speech, sr=sr),
                headers={"content-type": "audio/wav"},
                query_string="session_id=owner_pet_call&speaker_lock=true&pack_id=gemini-chan",
            )
            c_unlocked, _, b_unlocked = call_asgi(
                self.app,
                "POST",
                "/stt/transcribe",
                body=float_to_wav_bytes(padded_speech, sr=sr),
                headers={"content-type": "audio/wav"},
                query_string="session_id=unlocked_pet_call&speaker_lock=false&pack_id=gemini-chan",
            )

        self.assertEqual(c_locked, 200)
        d_locked = json.loads(b_locked.decode("utf-8"))
        self.assertFalse(d_locked["filtered"])
        self.assertEqual(d_locked["text"], "Gemini 娘")
        self.assertEqual(c_unlocked, 200)
        d_unlocked = json.loads(b_unlocked.decode("utf-8"))
        self.assertFalse(d_unlocked["filtered"])
        self.assertEqual(d_unlocked["text"], "Gemini 娘")
        self.assertEqual(seen_verified, [True, False])


class TestAuditFixes(unittest.TestCase):
    """Regression tests covering P0/P1/P2 audit fixes across voice-engine."""

    def test_mlx_load_holds_metal_lock_and_checks_loaded_inside_lock(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vd_dir = tmp / "qwen3-tts-voicedesign"
            vd_dir.mkdir()
            (vd_dir / "config.json").write_text("{}", encoding="utf-8")
            (vd_dir / "model.safetensors").write_bytes(b"fake")

            metal_lock = threading.Lock()
            backend = server.MlxQwenVoiceDesignBackend(tmp, metal_lock=metal_lock)
            lock_during_load: list[bool] = []
            lock_during_cfg: list[bool] = []

            def _fake_load_model(ref: str):
                lock_during_load.append(metal_lock.locked())
                return SimpleNamespace(config=SimpleNamespace(tts_model_type="voice_design"))

            def _fake_cfg(*args, **kwargs):
                lock_during_cfg.append(metal_lock.locked())
                return 256

            fake_utils = SimpleNamespace(load_model=_fake_load_model)
            with (
                mock.patch.dict(
                    sys.modules,
                    {
                        "mlx_audio": SimpleNamespace(),
                        "mlx_audio.tts": SimpleNamespace(),
                        "mlx_audio.tts.utils": fake_utils,
                    },
                ),
                mock.patch.object(server, "_configure_mlx_limits", side_effect=_fake_cfg),
            ):
                backend.load()

            self.assertEqual(lock_during_cfg, [True])
            self.assertEqual(lock_during_load, [True])
            self.assertFalse(metal_lock.locked())

            # Re-check inside lock: if unloaded while waiting for lock, must raise RuntimeError
            backend._model = SimpleNamespace(config=SimpleNamespace(tts_model_type="voice_design"))
            backend.loaded = True
            fake_mx = SimpleNamespace(
                random=SimpleNamespace(seed=lambda s: None),
                clear_cache=lambda: None,
            )

            def _unload_while_waiting() -> None:
                time.sleep(0.03)
                backend._model = None
                backend.loaded = False
                metal_lock.release()

            metal_lock.acquire()
            th = threading.Thread(target=_unload_while_waiting, daemon=True)
            th.start()
            with mock.patch.dict(sys.modules, {"mlx": SimpleNamespace(core=fake_mx), "mlx.core": fake_mx}):
                with self.assertRaises(RuntimeError):
                    list(
                        backend.synthesize_stream(
                            text="hello",
                            voice_cfg={"id": "neko_sweet", "seed": 1024},
                            emotion_cfg={"gainDb": 0.0, "speedScale": 1.0},
                            speed=1.0,
                        )
                    )
            th.join(timeout=2.0)

    def test_kokoro_rechecks_loaded_inside_lock(self) -> None:
        backend = server.KokoroSherpaBackend(Path("/nonexistent"))
        backend.loaded = True
        backend._tts = SimpleNamespace(num_speakers=10, generate=lambda *a, **kw: None)

        def _unload_holder() -> None:
            time.sleep(0.03)
            backend._tts = None
            backend.loaded = False
            backend._lock.release()

        backend._lock.acquire()
        th = threading.Thread(target=_unload_holder, daemon=True)
        th.start()
        with self.assertRaises(RuntimeError):
            backend.synthesize("hi", {"kokoro": {"sid": 1}}, {"speedScale": 1.0}, 1.0)
        th.join(timeout=2.0)

    def test_unload_tts_defers_while_in_flight_and_returns_409_busy(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            voices_path = tmp / "voices.json"
            voices_path.write_text(
                json.dumps(
                    {
                        "defaultVoiceId": "neko_sweet",
                        "voices": [{"id": "neko_sweet", "name": "Test", "seed": 1024}],
                        "emotions": {"neutral": {"gainDb": 0.0, "speedScale": 1.0}},
                    }
                ),
                encoding="utf-8",
            )
            eng = server.VoiceEngine(voices_path, tmp, requested_backend="say", lazy=True)
            dummy = _DummyStreamingBackend([(make_sine_float(240.0, 0.2, sr=24000), 24000)])
            eng.active_backend = dummy
            app = server.create_app(eng, auth_token="")

            eng.begin_tts_use()
            try:
                # Direct unload_tts with short timeout refuses while in-flight
                self.assertFalse(eng.unload_tts(wait_timeout_sec=0.05))
                self.assertIs(eng.active_backend, dummy)
                self.assertTrue(dummy.loaded)

                # HTTP /tts/unload returns graceful 409 busy when still in flight
                with mock.patch.object(eng, "unload_tts", return_value=False):
                    code_busy, _, body_busy = call_asgi(app, "POST", "/tts/unload")
                self.assertEqual(code_busy, 409)
                d_busy = json.loads(body_busy.decode("utf-8"))
                self.assertFalse(d_busy["ok"])
                self.assertTrue(d_busy["busy"])
                self.assertTrue(d_busy["modelLoaded"])
            finally:
                eng.end_tts_use()

            # Once drained, unload_tts succeeds
            self.assertTrue(eng.unload_tts(wait_timeout_sec=0.5))
            self.assertIsNone(eng.active_backend)

    def test_stt_in_flight_blocks_unload_and_load_lock_serializes_concurrent_loads(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            qdir = tmp / "qwen3-asr-0.6b-8bit"
            qdir.mkdir()
            (qdir / "config.json").write_text("{}", encoding="utf-8")
            (qdir / "model.safetensors").write_bytes(b"fake")

            load_count = 0
            load_entered = threading.Event()

            def _slow_load_stt(ref: str):
                nonlocal load_count
                load_count += 1
                load_entered.set()
                time.sleep(0.08)
                return SimpleNamespace(generate=lambda *a, **kw: SimpleNamespace(text="你好测试", language="Chinese"))

            eng = stt.LocalSTTEngine(tmp, threading.Lock(), idle_unload_sec=15)
            fake_stt_mod = SimpleNamespace(load=_slow_load_stt)
            with mock.patch.dict(
                sys.modules,
                {"mlx_audio": SimpleNamespace(), "mlx_audio.stt": fake_stt_mod},
            ):
                results: list[str] = []

                def _worker() -> None:
                    results.append(eng.ensure_loaded("qwen3_asr"))

                t1 = threading.Thread(target=_worker)
                t2 = threading.Thread(target=_worker)
                t1.start()
                load_entered.wait(timeout=1.0)
                t2.start()
                t1.join(timeout=3.0)
                t2.join(timeout=3.0)

            self.assertEqual(results, ["qwen3_asr", "qwen3_asr"])
            self.assertEqual(load_count, 1, "concurrent ensure_loaded must not double-load")

            # While _in_flight > 0, unload(wait_timeout_sec=0.05) and idle timeout must NOT unload
            eng._in_flight = 1
            eng._last_used = time.monotonic() - 999.0
            self.assertFalse(eng.unload(wait_timeout_sec=0.05))
            self.assertIsNotNone(eng._model)
            eng._idle_timer = threading.current_thread()  # type: ignore[assignment]
            eng._on_idle_timeout()
            self.assertIsNotNone(eng._model)
            eng._in_flight = 0
            self.assertTrue(eng.unload(wait_timeout_sec=0.5))
            self.assertIsNone(eng._model)

    def test_stt_filtered_rollback_only_resets_default_session_not_all(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            voices_path = tmp / "voices.json"
            voices_path.write_text(
                json.dumps(
                    {
                        "defaultVoiceId": "neko_sweet",
                        "voices": [{"id": "neko_sweet", "name": "Test", "seed": 1024}],
                        "emotions": {"neutral": {"gainDb": 0.0, "speedScale": 1.0}},
                    }
                ),
                encoding="utf-8",
            )
            eng = server.VoiceEngine(voices_path, tmp, requested_backend="say", lazy=True)
            app = server.create_app(eng, auth_token="")
            mgr = eng.speaker_gate

            e_other = np.zeros(192, dtype=np.float32)
            e_other[0] = 1.0
            e_def = np.zeros(192, dtype=np.float32)
            e_def[1] = 1.0
            with mgr._sessions_lock:
                other = mgr._get_or_create_session_locked("other_session", "balanced")
                other.enroll_initial(e_other, speech_sec=2.5)

            wav_bytes = float_to_wav_bytes(make_sine_float(260.0, 2.0, sr=16000, amp=0.20), sr=16000)

            class _EmptyQwen:
                def generate(self, samples, **kwargs):
                    return SimpleNamespace(text="", language="Chinese")

            eng.stt._model = _EmptyQwen()
            eng.stt._loaded_backend = "qwen3_asr"
            eng.stt._loaded_impl = "mlx"
            eng.stt.ensure_loaded = mock.MagicMock(return_value="qwen3_asr")

            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e_def),
            ):
                # Omitting session_id normalizes to "default"; empty transcript triggers rollback
                code, _, body = call_asgi(
                    app,
                    "POST",
                    "/stt/transcribe",
                    body=wav_bytes,
                    headers={"content-type": "audio/wav"},
                    query_string="speaker_lock=true&allow_enroll=true",
                )
            self.assertEqual(code, 200)
            data = json.loads(body.decode("utf-8"))
            self.assertTrue(data["filtered"])
            self.assertEqual(data["lockState"], "unlocked")
            # Crucial: "other_session" MUST NOT have been wiped!
            self.assertEqual(mgr.status(session_id="other_session")["lockState"], "locked")
            eng.unload()

    def test_stt_unload_unloads_speaker_gate_and_model_loaded_includes_tse(self) -> None:
        import replay_detector
        import speaker_gate
        import turn_detect

        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            voices_path = tmp / "voices.json"
            voices_path.write_text(
                json.dumps(
                    {
                        "defaultVoiceId": "neko_sweet",
                        "voices": [{"id": "neko_sweet", "name": "Test", "seed": 1024}],
                        "emotions": {"neutral": {"gainDb": 0.0, "speedScale": 1.0}},
                    }
                ),
                encoding="utf-8",
            )
            eng = server.VoiceEngine(voices_path, tmp, requested_backend="say", lazy=True, num_threads=3)
            self.assertEqual(eng.speaker_gate.tse.num_threads, 3)

            # TSE loaded must be reflected in SpeakerGateManager.model_loaded()
            self.assertFalse(eng.speaker_gate.model_loaded())
            eng.speaker_gate.tse._voxlock_cache = ("/tmp/ref.wav", 123, object())
            self.assertTrue(eng.speaker_gate.model_loaded())

            app = server.create_app(eng, auth_token="")
            code, _, _ = call_asgi(app, "POST", "/stt/unload")
            self.assertEqual(code, 200)
            self.assertFalse(eng.speaker_gate.model_loaded())
            self.assertIsNone(eng.speaker_gate.tse._voxlock_cache)

            # TurnDetector & ReplayDetector unload() + TurnDetector SessionOptions threads
            td_det = turn_detect.TurnDetector(tmp)
            td_det._onnx_session = object()
            td_det._onnx_checked = True
            self.assertTrue(td_det.is_loaded())
            td_det.unload()
            self.assertFalse(td_det.is_loaded())
            self.assertFalse(td_det._onnx_checked)

            rp_det = replay_detector.ReplayDetector(tmp)
            rp_det._onnx_session = object()
            self.assertTrue(rp_det.is_loaded())
            rp_det.unload()
            self.assertFalse(rp_det.is_loaded())

            # TurnDetector._ensure_onnx_session configures intra=1, inter=1
            fake_model = tmp / "smart-turn-v3.onnx"
            fake_model.write_bytes(b"fake")
            captured_opts: list[Any] = []

            class _FakeOpts:
                def __init__(self) -> None:
                    self.intra_op_num_threads = 0
                    self.inter_op_num_threads = 0

            def _fake_session(path, sess_options=None, providers=None):
                captured_opts.append(sess_options)
                return object()

            fake_ort = SimpleNamespace(SessionOptions=_FakeOpts, InferenceSession=_fake_session)
            with mock.patch.dict(sys.modules, {"onnxruntime": fake_ort}):
                td_det._ensure_onnx_session()
            self.assertEqual(len(captured_opts), 1)
            self.assertEqual(captured_opts[0].intra_op_num_threads, 1)
            self.assertEqual(captured_opts[0].inter_op_num_threads, 1)

    def test_guest_wake_candidate_emb_isolated_from_concurrent_overwrite(self) -> None:
        import speaker_gate

        with tempfile.TemporaryDirectory() as td:
            mgr = speaker_gate.SpeakerGateManager(Path(td), voice_data_dir=Path(td))
            e_owner = np.zeros(192, dtype=np.float32)
            e_owner[0] = 1.0
            e_guest_a = np.zeros(192, dtype=np.float32)
            e_guest_a[1] = 1.0
            e_guest_b = np.zeros(192, dtype=np.float32)
            e_guest_b[2] = 1.0

            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e_owner),
            ):
                mgr.enroll_owner(make_sine_float(240.0, 4.0, sr=16000, amp=0.18), min_speech_sec=3.0)

            clip = make_sine_float(240.0, 1.5, sr=16000, amp=0.15)
            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "_check_guest_wake_replay_blocked", return_value=False),
            ):
                with mock.patch.object(mgr, "extract_embedding", return_value=e_guest_a):
                    res_a = mgr.evaluate(clip, session_id="race_s", neural_vad=False, speaker_lock=True, allow_guest_wake=True)
                # Concurrent request B overwrites sess.pending_guest_emb before A finishes ASR
                with mock.patch.object(mgr, "extract_embedding", return_value=e_guest_b):
                    res_b = mgr.evaluate(clip, session_id="race_s", neural_vad=False, speaker_lock=True, allow_guest_wake=True)

            self.assertTrue(res_a.guest_wake_candidate)
            self.assertIsNotNone(res_a.pending_guest_emb)
            self.assertTrue(res_b.guest_wake_candidate)
            # Promoting with A's carried candidate_emb must install A (NOT hijacked by B!)
            promo = mgr.promote_pending_guest("race_s", candidate_emb=res_a.pending_guest_emb)
            self.assertTrue(promo["promoted"])
            with mgr._sessions_lock:
                sess = mgr._sessions["race_s"]
                self.assertTrue(np.allclose(sess.guest_centroid, e_guest_a))

    def test_coprime_sample_rate_guard_and_wav_sr_validation(self) -> None:
        import replay_detector
        import tse_extractor

        sig = make_sine_float(300.0, 0.25, sr=44101, amp=0.2)
        t0 = time.perf_counter()
        out_srv = server._resample_mono_float(sig, 44101, 24000)
        out_stt, _ = stt._decode_audio_to_16k_mono(float_to_wav_bytes(sig, sr=44101))
        out_rp = replay_detector._resample_to_16k(sig, 44101)
        out_tse = tse_extractor._sanitize_audio_16k(sig, sample_rate=44101)
        elapsed = time.perf_counter() - t0

        self.assertLess(elapsed, 2.0, f"coprime resampling took too long: {elapsed:.2f}s")
        self.assertGreater(out_srv.size, 5000)
        self.assertGreater(out_stt.size, 3500)
        self.assertGreater(out_rp.size, 3500)
        self.assertGreater(out_tse.size, 3500)

        # WAV with sr > 192000 must raise ValueError
        bad_wav = float_to_wav_bytes(np.zeros(100, dtype=np.float32), sr=250000)
        with self.assertRaises(ValueError):
            stt._decode_audio_to_16k_mono(bad_wav)

    def test_vpio_agc_trim_silence_and_long_audio_pause_splitting(self) -> None:
        sr = 16000
        rng = np.random.default_rng(77)

        # 1) Pure stationary elevated VPIO-AGC broadband noise + isolated 20ms click -> rejected
        pure_agc = rng.normal(0.0, 0.017, int(2.0 * sr)).astype(np.float32)
        pure_agc[8000 : 8000 + 320] = make_sine_float(900.0, 0.02, sr=sr, amp=0.20)
        trimmed_noise, _, has_sp_noise = stt.trim_silence_pcm(pure_agc, sr)
        self.assertFalse(has_sp_noise)
        self.assertEqual(trimmed_noise.size, 0)

        # 2) Real speech + 1.5s trailing elevated VPIO-AGC noise -> trims trailing noise cleanly
        speech_plus_agc = np.concatenate(
            [
                make_sine_float(260.0, 1.0, sr=sr, amp=0.18),
                rng.normal(0.0, 0.015, int(1.5 * sr)).astype(np.float32),
            ]
        )
        trimmed_sp, trimmed_ms, has_sp = stt.trim_silence_pcm(speech_plus_agc, sr)
        self.assertTrue(has_sp)
        self.assertGreater(trimmed_ms, 800)
        self.assertLess(trimmed_sp.size / float(sr), 1.6)

        # 3) >25s audio splits at the quiet pause within ±1.5s of 25.0s
        loud_a = make_sine_float(240.0, 24.1, sr=sr, amp=0.20)
        pause = np.zeros(int(0.4 * sr), dtype=np.float32)  # quiet gap at 24.1..24.5s (within ±1.5s of 25s)
        loud_b = make_sine_float(240.0, 5.5, sr=sr, amp=0.20)
        long_audio = np.concatenate([loud_a, pause, loud_b])
        segs = stt._split_long_audio_at_pauses(long_audio, sr, max_seg_sec=25.0, search_radius_sec=1.5)
        self.assertEqual(len(segs), 2)
        split_sec = segs[0].size / float(sr)
        self.assertGreaterEqual(split_sec, 24.05)
        self.assertLessEqual(split_sec, 24.55)

    def test_neural_vad_drains_inside_feed_loop(self) -> None:
        import speaker_gate

        class _MockStreamingVAD:
            def __init__(self) -> None:
                self._buf: list[Any] = []
                self.max_pending = 0
                self.chunks = 0

            def reset(self) -> None:
                self._buf.clear()
                self.chunks = 0

            def accept_waveform(self, chunk: np.ndarray) -> None:
                self.chunks += 1
                if self.chunks % 10 == 0:
                    self._buf.append(SimpleNamespace(samples=make_sine_float(240.0, 0.16, sr=16000, amp=0.2), start=0))
                    self.max_pending = max(self.max_pending, len(self._buf))

            def flush(self) -> None:
                pass

            def empty(self) -> bool:
                return len(self._buf) == 0

            @property
            def front(self) -> Any:
                return self._buf[0]

            def pop(self) -> None:
                self._buf.pop(0)

        vad = speaker_gate.NeuralVADFilter(Path("/nonexistent"))
        mock_vad = _MockStreamingVAD()
        vad._vad = mock_vad
        vad._window_size = 256
        vad._loaded_backend = "ten_vad"
        res = vad.extract_speech(np.zeros(256 * 50, dtype=np.float32))
        self.assertEqual(mock_vad.max_pending, 1, "VAD queue must be drained inside feed loop")
        self.assertEqual(res.segments_count, 5)

    def test_p2_polish_seed_determinism_voxlock_unlink_snapshot_guest_and_say_timeout(self) -> None:
        import speaker_gate
        from turn_detect import TurnDetector

        # 1) Custom voice seed deterministic via crc32
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            voices_path = tmp / "voices.json"
            voices_path.write_text(
                json.dumps(
                    {
                        "defaultVoiceId": "neko_sweet",
                        "voices": [{"id": "neko_sweet", "name": "Test", "seed": 1024}],
                        "emotions": {"neutral": {"gainDb": 0.0, "speedScale": 1.0}},
                    }
                ),
                encoding="utf-8",
            )
            custom_dir = (tmp / "custom_voices").resolve()
            custom_dir.mkdir()
            ref_wav = custom_dir / "c1.wav"
            ref_wav.write_bytes(b"fake")
            (custom_dir / "voices.json").write_text(
                json.dumps([{"id": "custom_alpha", "name": "Alpha", "refAudio": str(ref_wav)}]),
                encoding="utf-8",
            )
            eng = server.VoiceEngine(voices_path, tmp, requested_backend="say", lazy=True)
            with mock.patch.object(server, "_custom_voices_dir", return_value=custom_dir):
                loaded = eng._load_custom_voices()
            expected_seed = 1024 + (zlib.crc32(b"custom_alpha") % 9000)
            self.assertEqual(loaded["custom_alpha"]["seed"], expected_seed)

        # 2) MacOSSayBackend passes timeout=5 on load and timeout=20 on synthesize
        say_b = server.MacOSSayBackend(Path("/nonexistent"))
        seen_timeouts: list[Any] = []

        def _fake_run(cmd, **kwargs):
            seen_timeouts.append(kwargs.get("timeout"))
            if "-o" in cmd:
                out_path = cmd[cmd.index("-o") + 1]
                Path(out_path).write_bytes(float_to_wav_bytes(make_sine_float(240.0, 0.2, sr=24000), sr=24000))
            return SimpleNamespace(returncode=0, stdout="Tingting zh_CN\n", stderr=b"")

        with (
            mock.patch.object(say_b, "is_available", return_value=True),
            mock.patch.object(server.subprocess, "run", side_effect=_fake_run),
        ):
            say_b.load()
            say_b.synthesize("你好", {"say": {"voice": "Tingting"}}, {"speedScale": 1.0, "gainDb": 0.0}, 1.0)
        self.assertEqual(seen_timeouts, [5, 20])

        # 3) Overwrite enroll <3s unlinks stale owner_voxlock_ref.wav; _snapshot_session preserves guest_active
        with tempfile.TemporaryDirectory() as td:
            mgr = speaker_gate.SpeakerGateManager(Path(td), voice_data_dir=Path(td))
            mgr._owner_voxlock_ref_path.parent.mkdir(parents=True, exist_ok=True)
            mgr._owner_voxlock_ref_path.write_bytes(b"stale-ref")
            e1 = np.zeros(192, dtype=np.float32)
            e1[0] = 1.0
            with (
                mock.patch.object(mgr, "speaker_available", return_value=True),
                mock.patch.object(mgr, "vad_available", return_value=False),
                mock.patch.object(mgr, "extract_embedding", return_value=e1),
                mock.patch.object(mgr.tse, "voxlock_available", return_value=True),
            ):
                mgr.enroll_owner(make_sine_float(240.0, 1.5, sr=16000, amp=0.18), append=False, min_speech_sec=1.0)
            self.assertFalse(mgr._owner_voxlock_ref_path.exists(), "stale VoxLock ref WAV must be unlinked on <3s overwrite")

            # Active guest preserved on non-speech evaluation via _snapshot_session()
            e_guest = np.zeros(192, dtype=np.float32)
            e_guest[3] = 1.0
            mgr.promote_pending_guest("g_snap", candidate_emb=e_guest)
            with mock.patch.object(mgr, "vad_available", return_value=False):
                res_sil = mgr.evaluate(
                    np.zeros(16000, dtype=np.float32),
                    session_id="g_snap",
                    neural_vad=False,
                    speaker_lock=True,
                )
            self.assertEqual(res_sil.lock_state, "guest_active")
            self.assertEqual(res_sil.lock_source, "guest_window")

        # 4) TurnDetector uses fused trailing_ms instead of raw client_silence_ms when silence_ms is omitted
        td_det = TurnDetector(Path("/nonexistent"))
        # Rising tail energy + 1.5s acoustic trailing silence (client silence_ms=None) must NOT get -0.10 penalty
        clip_rising = np.concatenate(
            [
                make_sine_float(240.0, 0.6, sr=16000, amp=0.08),
                make_sine_float(240.0, 0.3, sr=16000, amp=0.16),
                np.zeros(int(1.5 * 16000), dtype=np.float32),
            ]
        )
        r_no_client = td_det.detect(float_to_wav_bytes(clip_rising, sr=16000), partial_text="好的没问题", silence_ms=None)
        r_with_client = td_det.detect(float_to_wav_bytes(clip_rising, sr=16000), partial_text="好的没问题", silence_ms=1500)
        self.assertEqual(r_no_client["probability"], r_with_client["probability"])

    def test_pre_vad_snr_and_skip_double_trim_plus_stream_gen_close(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            voices_path = tmp / "voices.json"
            voices_path.write_text(
                json.dumps(
                    {
                        "defaultVoiceId": "neko_sweet",
                        "voices": [{"id": "neko_sweet", "name": "Test", "seed": 1024}],
                        "emotions": {"neutral": {"gainDb": 0.0, "speedScale": 1.2}},
                    }
                ),
                encoding="utf-8",
            )
            eng = server.VoiceEngine(voices_path, tmp, requested_backend="say", lazy=True)
            app = server.create_app(eng, auth_token="")

            # 1) Pre-VAD snr_ratio computed on raw decoded_samples & trim_silence=False when vad_applied=True
            sr = 16000
            rng = np.random.default_rng(11)
            raw_audio = np.concatenate(
                [
                    rng.normal(0.0, 0.005, int(0.8 * sr)).astype(np.float32),
                    make_sine_float(260.0, 0.9, sr=sr, amp=0.20),
                    rng.normal(0.0, 0.005, int(0.8 * sr)).astype(np.float32),
                ]
            )
            expected_snr = stt.estimate_audio_snr_ratio(raw_audio, sr)
            self.assertIsNotNone(expected_snr)
            self.assertGreater(expected_snr, 5.0)

            cropped = make_sine_float(260.0, 0.9, sr=sr, amp=0.20)
            import speaker_gate

            fake_gate = speaker_gate.SpeakerGateResult(
                available=True,
                vad_available=True,
                speaker_available=False,
                vad_applied=True,
                has_speech=True,
                speech_samples=cropped,
                speech_sec=0.9,
                total_sec=2.5,
                speech_ratio=0.36,
                segments_count=1,
                allowed=True,
                filtered=False,
                filter_reason="",
                speaker_score=None,
                threshold=None,
                session_id="s_vad",
                lock_state="unlocked",
                enrolled_speech_sec=0.0,
                rejected_streak=0,
                mode="balanced",
                latency_ms=3,
                asr_samples=cropped,
            )
            captured_kwargs: dict[str, Any] = {}

            def _fake_transcribe(*args, **kwargs):
                captured_kwargs.update(kwargs)
                return {
                    "ok": True,
                    "text": "测试通过",
                    "raw_text": "测试通过",
                    "rawText": "测试通过",
                    "language": "zh",
                    "duration_ms": 2500,
                    "trimmed_ms": 1600,
                    "engine": "qwen3_asr",
                    "degraded": False,
                    "filtered": False,
                    "filterReason": "",
                    "filter_reason": "",
                    "latency_ms": 5,
                    "backend": "qwen3_asr",
                    "durationSec": 2.5,
                    "latencyMs": 5,
                    "emotion": "",
                }

            with (
                mock.patch.object(eng.speaker_gate, "evaluate", return_value=fake_gate),
                mock.patch.object(eng.stt, "transcribe", side_effect=_fake_transcribe),
            ):
                code, _, _ = call_asgi(
                    app,
                    "POST",
                    "/stt/transcribe",
                    body=float_to_wav_bytes(raw_audio, sr=sr),
                    headers={"content-type": "audio/wav"},
                    query_string="session_id=s_vad&neural_vad=true&trim_silence=true",
                )
            self.assertEqual(code, 200)
            self.assertFalse(captured_kwargs["trim_silence"])
            self.assertAlmostEqual(captured_kwargs["snr_ratio"], expected_snr, delta=0.5)

            # 2) _producer() closes generator in finally: on error/cancel
            gen_closed = threading.Event()

            class _ClosingBackend(server.BaseTTSBackend):
                name = "dummy"

                def __init__(self) -> None:
                    super().__init__(tmp)
                    self.loaded = True

                def is_available(self) -> bool:
                    return True

                def load(self) -> None:
                    self.loaded = True

                def synthesize(self, *args, **kwargs):
                    return np.zeros(2400, dtype=np.float32), 24000

                def synthesize_stream(self, text, voice_cfg, emotion_cfg, speed, is_cancelled=None):
                    def _gen():
                        try:
                            yield make_sine_float(240.0, 0.25, sr=24000, amp=0.2), 24000
                            raise RuntimeError("boom mid-stream")
                        finally:
                            gen_closed.set()

                    return _gen()

            eng.active_backend = _ClosingBackend()
            call_asgi(
                app,
                "POST",
                "/synthesize/stream",
                body=json.dumps({"text": "测试关闭", "voiceId": "neko_sweet"}).encode("utf-8"),
                headers={"content-type": "application/json"},
                query_string="format=pcm",
            )
            self.assertTrue(gen_closed.wait(timeout=2.0), "stream generator must be closed in finally:")
            eng.unload()


if __name__ == "__main__":
    unittest.main(verbosity=2)
