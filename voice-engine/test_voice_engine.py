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
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

import numpy as np

BASE_DIR = Path(__file__).resolve().parent
if str(BASE_DIR) not in sys.path:
    sys.path.insert(0, str(BASE_DIR))

import server  # noqa: E402
import stt  # noqa: E402
from turn_detect import TurnDetector  # noqa: E402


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
        self.assertIsNot(eng._idle_timer, first_timer)
        self.assertGreater(eng._last_used, first_used)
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
                return SimpleNamespace(text="大飞鱼你好", language="zh")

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

        class _FakeASR:
            def generate(self, samples, **kwargs):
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


if __name__ == "__main__":
    unittest.main(verbosity=2)
