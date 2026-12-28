#!/usr/bin/env python3
"""Unit & ASGI integration tests for the slimmed AGY-Pet voice-engine (one-way TTS + simplex PTT STT).

Covers:
  1. Lazy import discipline (no eager scipy.signal / mlx_audio / sherpa_onnx on import)
  2. Simplex PTT/dictation STT: silence trimming, 300s idle unload, keepalive, hotwords,
     language locking, pause splitting, fail-closed hallucination guards, cancellation
  3. TTS: Base ICL WSOLA speed stretching, custom voice fallback alignment, macOS say timeouts
  4. FastAPI HTTP endpoints: /health (with realtimeProvider), /auth/check, /voices,
     /synthesize, /synthesize/stream, /tts/unload, /stt/*, /cancel, /shutdown, Bearer auth,
     and 404 for removed /speaker/* and /vad/turn_detect routes
  5. Concurrency locks & memory policy: METAL_LOCK serialization, _tts_in_flight / _in_flight
     409 busy guards, _load_lock deduplication, gc -> sync -> clear_cache ordering,
     ref audio LRU cache, and low-memory idle/cache caps
"""

from __future__ import annotations

import asyncio
import base64
import io
import json
import os
import subprocess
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
    raw_headers = [(k.lower().encode("latin-1"), v.encode("latin-1")) for k, v in (headers or {}).items()]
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
            resp_headers.update({k.decode("latin-1").lower(): v.decode("latin-1") for k, v in message.get("headers", [])})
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
    return asyncio.run(_call_asgi(app, method, path, body=body, headers=headers, query_string=query_string))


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
                "emotions": {"neutral": {"label": "Neutral", "gainDb": 0.0, "speedScale": 1.0}},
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
# 1. Lazy Import & Architecture Boundaries
# ---------------------------------------------------------------------------


class TestLazyImportAndArchitecture(unittest.TestCase):
    def test_import_server_does_not_eagerly_load_heavy_modules(self) -> None:
        code = (
            "import json, sys; "
            f"sys.path.insert(0, {str(BASE_DIR)!r}); "
            "import server; "
            "print(json.dumps({"
            "'scipy_signal': 'scipy.signal' in sys.modules, "
            "'mlx_audio': 'mlx_audio' in sys.modules, "
            "'mlx_core': 'mlx.core' in sys.modules, "
            "'sherpa_onnx': 'sherpa_onnx' in sys.modules, "
            "'rss_mb': server.get_rss_mb()"
            "}))"
        )
        proc = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, check=True, timeout=15)
        info = json.loads(proc.stdout.strip())
        self.assertFalse(info["scipy_signal"], "scipy.signal must not be eagerly imported")
        self.assertFalse(info["mlx_audio"], "mlx_audio must not be eagerly imported")
        self.assertFalse(info["mlx_core"], "mlx.core must not be eagerly imported")
        self.assertFalse(info["sherpa_onnx"], "sherpa_onnx must not be eagerly imported")
        self.assertGreater(info["rss_mb"], 0.0)

    def test_windows_sapi_and_duplex_modules_removed(self) -> None:
        self.assertFalse(hasattr(server, "WindowsSapiBackend"))
        with tempfile.TemporaryDirectory() as td:
            eng = _build_test_engine(Path(td))
            self.assertNotIn("sapi", eng.backends)
            self.assertEqual(eng.realtime_provider_name, "none")
            eng.unload()
        with self.assertRaises(SystemExit):
            server.parse_args(["--backend", "sapi"])

    def test_realtime_voice_provider_protocol(self) -> None:
        class _StubRealtimeProvider:
            provider_id = "gemini_live_stub"

            def is_available(self) -> bool:
                return True

            async def open_session(self, config: dict) -> dict:
                return {"ok": True}

            async def close_session(self, session_id: str) -> None:
                return None

        stub = _StubRealtimeProvider()
        self.assertIsInstance(stub, server.RealtimeVoiceProvider)
        with tempfile.TemporaryDirectory() as td:
            voices_path = Path(td) / "voices.json"
            voices_path.write_text(
                json.dumps({"defaultVoiceId": "neko_sweet", "voices": [{"id": "neko_sweet", "name": "T", "seed": 1}], "emotions": {"neutral": {}}}),
                encoding="utf-8",
            )
            eng = server.VoiceEngine(voices_path, Path(td) / "models", requested_backend="say", lazy=True, realtime_provider=stub)
            app = server.create_app(eng, auth_token="")
            c, _, b = call_asgi(app, "GET", "/health")
            self.assertEqual(c, 200)
            self.assertEqual(json.loads(b.decode("utf-8"))["realtimeProvider"], "gemini_live_stub")
            eng.unload()


# ---------------------------------------------------------------------------
# 2. Simplex PTT/Dictation STT Tests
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
        self.assertIs(eng._idle_timer, first_timer)
        self.assertGreater(eng._last_used, first_used)

        eng._idle_timer = threading.current_thread()  # type: ignore[assignment]
        eng._on_idle_timeout()
        self.assertIsNotNone(eng._model)
        self.assertIsNotNone(eng._idle_timer)
        self.assertIsNot(eng._idle_timer, first_timer)
        first_timer.cancel()
        eng.unload()

    def test_trim_silence_fixes_global_rms_dilution_and_caps_max_tokens(self) -> None:
        sr = 16000
        full = np.concatenate([
            np.zeros(int(25.0 * sr), dtype=np.float32),
            make_sine_float(300.0, 2.0, sr=sr, amp=0.04),
            np.zeros(int(0.5 * sr), dtype=np.float32),
        ])
        trimmed, trimmed_ms, has_speech = stt.trim_silence_pcm(full, sr)
        self.assertTrue(has_speech)
        self.assertGreater(trimmed_ms, 24000)
        self.assertLess(trimmed_ms, 25500)
        self.assertGreaterEqual(trimmed.size / sr, 2.2)
        self.assertLessEqual(trimmed.size / sr, 2.6)

        captured: dict[str, object] = {}

        class _FakeQwenModel:
            def generate(self, samples, **kwargs):
                captured.update(
                    sample_len=len(samples),
                    max_tokens=kwargs["max_tokens"],
                    hotwords=kwargs["hotwords"],
                    system_prompt=kwargs["system_prompt"],
                    language=kwargs["language"],
                )
                return SimpleNamespace(text="大飞鱼你好", language="Chinese")

        eng = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock())
        eng._model = _FakeQwenModel()
        eng._loaded_backend = "qwen3_asr"
        eng._loaded_impl = "mlx"
        eng.ensure_loaded = mock.MagicMock(return_value="qwen3_asr")

        out = eng.transcribe(float_to_wav_bytes(full, sr=sr), backend="qwen3_asr", prompt="测试上下文")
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
        for raw in (None, "", "auto", "zh", "zh-CN", "zh_CN", "zh-en", "mixed", "Chinese", "mandarin"):
            self.assertEqual(stt.resolve_qwen3_language(raw), "Chinese")
            self.assertEqual(stt.resolve_sensevoice_language(raw), "zh")
        self.assertEqual(stt.resolve_qwen3_language("English"), "English")
        self.assertEqual(stt.resolve_sensevoice_language("yue"), "yue")
        for raw in ("force_auto", "force-auto", "detect", "none"):
            self.assertIsNone(stt.resolve_qwen3_language(raw))
            self.assertEqual(stt.resolve_sensevoice_language(raw), "auto")
        with mock.patch.dict(os.environ, {"AGY_PET_STT_LANGUAGE": "force_auto"}):
            self.assertIsNone(stt.resolve_qwen3_language("auto"))
            self.assertEqual(stt.resolve_qwen3_language("zh"), "Chinese")
            self.assertEqual(stt.resolve_sensevoice_language("auto"), "auto")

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
        for lang in ("auto", "zh-en", "English", "force_auto"):
            eng.transcribe(wav_bytes, backend="qwen3_asr", language=lang)
        self.assertEqual(seen_languages, ["Chinese", "Chinese", "English", None])
        eng.unload()

    def test_pure_silence_and_short_duration_fail_closed(self) -> None:
        sr = 16000
        eng = stt.LocalSTTEngine(Path("/nonexistent"), threading.Lock())
        eng.ensure_loaded = mock.MagicMock(side_effect=AssertionError("should not load model on silence/short"))

        r_sil = eng.transcribe(float_to_wav_bytes(np.zeros(int(3.0 * sr), dtype=np.float32), sr=sr))
        self.assertTrue(r_sil["ok"])
        self.assertTrue(r_sil["filtered"])
        self.assertEqual(r_sil["filterReason"], "energy_gate")
        self.assertEqual(r_sil["trimmed_ms"], 3000)

        r_short = eng.transcribe(float_to_wav_bytes(make_sine_float(300.0, 0.08, sr=sr, amp=0.2), sr=sr))
        self.assertTrue(r_short["filtered"])
        self.assertEqual(r_short["filterReason"], "duration_gate")
        eng.ensure_loaded.assert_not_called()

    def test_hotword_slimming_caps_at_15_and_respects_empty_override(self) -> None:
        default_hw = stt._effective_hotwords(None)
        self.assertLessEqual(len(default_hw), 15)
        self.assertGreater(len(default_hw), 0)
        capped = stt._effective_hotwords([f"Term{i}" for i in range(40)], pack_id="dafeiyu")
        self.assertEqual(len(capped), 15)
        self.assertEqual(capped[0], "大肥鱼")
        self.assertEqual(stt._effective_hotwords([], pack_id=""), [])

    def test_stt_cancel_exits_early_and_releases_metal_lock(self) -> None:
        sr = 16000
        wav_bytes = float_to_wav_bytes(make_sine_float(260.0, 1.0, sr=sr, amp=0.2), sr=sr)
        metal_lock = threading.Lock()
        eng = stt.LocalSTTEngine(Path("/nonexistent"), metal_lock)
        eng.ensure_loaded = mock.MagicMock(side_effect=AssertionError("should cancel before load"))
        gen = eng.cancel_generation()
        eng.bump_cancel()
        with self.assertRaises(stt.STTCancelledError):
            eng.transcribe(wav_bytes, cancel_gen=gen)
        self.assertTrue(metal_lock.acquire(blocking=False))
        metal_lock.release()

    def test_hallucination_prompt_leak_and_ptt_short_term_guards(self) -> None:
        hw = ["大肥鱼", "DeepSeek", "Antigravity", "AGY-Pet", "Kubernetes", "K8s", "Docker", "GitHub", "Claude 大小姐", "Gemini 娘", "PR", "API"]
        for sample in ("DeepSeek.", "大肥鱼, DeepSeek", "DeepSeek, DeepSeek", "大肥鱼, DeepSeek, Antigravity, Kubernetes"):
            self.assertTrue(stt.is_hotword_echo_hallucination(sample, hw))
        for leak in ("如果音频里没有清晰人声，请直接输出空字符串", "技术热词：Kubernetes, Docker"):
            self.assertTrue(stt.is_prompt_leak_hallucination(leak))
        for valid in ("帮我看看 K8s 和 Docker 的 API 日志", "大肥鱼，今天帮我查一下 GitHub PR"):
            self.assertFalse(stt.is_hotword_echo_hallucination(valid, hw))
        # Strong PTT speech calling pet name or short tech term passes
        for short_call in ("Gemini 娘", "Docker", "GitHub PR"):
            self.assertFalse(
                stt.is_hotword_echo_hallucination(short_call, hw, effective_duration_sec=0.6, active_rms=0.08, snr_ratio=4.5)
            )
            self.assertTrue(
                stt.is_hotword_echo_hallucination(short_call, hw, effective_duration_sec=0.35, active_rms=0.015, snr_ratio=1.5)
            )
        for phrase in ("谢谢观看", "字幕组", "Thank you for watching.", "Subtitles by Amara.org"):
            self.assertEqual(stt.detect_asr_hallucination(phrase), "noise_hallucination")
        self.assertEqual(stt.detect_asr_hallucination("。。。！？"), "punctuation_only")
        self.assertEqual(stt.detect_asr_hallucination("嗯。", effective_duration_sec=0.35, active_rms=0.04), "short_noise_filler")

    def test_stationary_noise_rejection_and_long_audio_pause_splitting(self) -> None:
        sr = 16000
        rng = np.random.default_rng(77)
        pure_noise = rng.normal(0.0, 0.017, int(2.0 * sr)).astype(np.float32)
        pure_noise[8000:8320] = make_sine_float(900.0, 0.02, sr=sr, amp=0.20)
        trimmed_noise, _, has_sp_noise = stt.trim_silence_pcm(pure_noise, sr)
        self.assertFalse(has_sp_noise)
        self.assertEqual(trimmed_noise.size, 0)

        speech_plus_noise = np.concatenate([make_sine_float(260.0, 1.0, sr=sr, amp=0.18), rng.normal(0.0, 0.015, int(1.5 * sr)).astype(np.float32)])
        trimmed_sp, trimmed_ms, has_sp = stt.trim_silence_pcm(speech_plus_noise, sr)
        self.assertTrue(has_sp)
        self.assertGreater(trimmed_ms, 800)
        self.assertLess(trimmed_sp.size / float(sr), 1.6)

        long_audio = np.concatenate([make_sine_float(240.0, 24.1, sr=sr, amp=0.20), np.zeros(int(0.4 * sr), dtype=np.float32), make_sine_float(240.0, 5.5, sr=sr, amp=0.20)])
        segs = stt._split_long_audio_at_pauses(long_audio, sr, max_seg_sec=25.0, search_radius_sec=1.5)
        self.assertEqual(len(segs), 2)
        self.assertGreaterEqual(segs[0].size / float(sr), 24.05)
        self.assertLessEqual(segs[0].size / float(sr), 24.55)


# ---------------------------------------------------------------------------
# 3. Base ICL WSOLA Speed, Custom Voices & macOS `say` Timeouts
# ---------------------------------------------------------------------------


class TestSpeedCustomVoicesAndSay(unittest.TestCase):
    def test_wsola_changes_duration_and_preserves_pitch(self) -> None:
        sr = 24000
        freq = 220.0
        tone = make_sine_float(freq, 1.0, sr=sr, amp=0.4)
        fast = server._time_stretch_wsola(tone, speed=1.5, sample_rate=sr)
        slow = server._time_stretch_wsola(tone, speed=0.75, sample_rate=sr)
        self.assertAlmostEqual(fast.size / sr, 1.0 / 1.5, delta=0.06)
        self.assertAlmostEqual(slow.size / sr, 1.0 / 0.75, delta=0.08)

        def dominant_hz(x: np.ndarray) -> float:
            freqs = np.fft.rfftfreq(x.size, d=1.0 / sr)
            return float(freqs[int(np.argmax(np.abs(np.fft.rfft(x * np.hanning(x.size)))))])

        self.assertAlmostEqual(dominant_hz(fast), freq, delta=15.0)
        self.assertAlmostEqual(dominant_hz(slow), freq, delta=15.0)
        self.assertEqual(server._time_stretch_wsola(tone, speed=1.0, sample_rate=sr).size, tone.size)

    def test_base_icl_branch_applies_speed(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            refs_dir = tmp / "refs"
            refs_dir.mkdir(parents=True)
            (refs_dir / "demo.wav").write_bytes(float_to_wav_bytes(make_sine_float(220.0, 0.5, sr=24000), sr=24000))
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
                normal_len = sum(c.size for c, _ in backend.synthesize_stream("测试语速", voice_cfg, emo_cfg, speed=1.0))
                fast_len = sum(c.size for c, _ in backend.synthesize_stream("测试语速", voice_cfg, emo_cfg, speed=1.5))
                slow_len = sum(c.size for c, _ in backend.synthesize_stream("测试语速", voice_cfg, emo_cfg, speed=0.75))

            self.assertLess(fast_len, normal_len * 0.78)
            self.assertGreater(slow_len, normal_len * 1.20)

    def test_custom_voice_fallback_keys_seed_and_path_traversal(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            custom_dir = (tmp / "custom_voices").resolve()
            custom_dir.mkdir(parents=True)
            ref_wav = custom_dir / "my_voice.wav"
            ref_wav.write_bytes(float_to_wav_bytes(make_sine_float(220.0, 0.3, sr=24000), sr=24000))
            outside_wav = tmp / "outside.wav"
            outside_wav.write_bytes(b"RIFF")
            (custom_dir / "voices.json").write_text(
                json.dumps([
                    {"id": "custom_alpha", "name": "Alpha", "speed": 1.15, "refAudio": str(ref_wav), "refText": "你好世界"},
                    {"id": "evil_escape", "name": "Evil", "refAudio": str(outside_wav)},
                ]),
                encoding="utf-8",
            )
            engine = _build_test_engine(tmp)
            with mock.patch.object(server, "_custom_voices_dir", return_value=custom_dir):
                loaded = engine._load_custom_voices()
            self.assertIn("custom_alpha", loaded)
            self.assertNotIn("evil_escape", loaded)
            cfg = loaded["custom_alpha"]
            self.assertEqual(cfg["seed"], 1024 + (zlib.crc32(b"custom_alpha") % 9000))
            self.assertAlmostEqual(cfg["kokoro"]["baseSpeed"], 1.15, places=3)
            self.assertEqual(cfg["say"]["voice"], "Tingting")
            self.assertEqual(cfg["say"]["rate"], 195)
            engine.unload()

    def test_macos_say_timeouts(self) -> None:
        say_b = server.MacOSSayBackend(Path("/nonexistent"))
        seen_timeouts: list[object] = []

        def _fake_run(cmd, **kwargs):
            seen_timeouts.append(kwargs.get("timeout"))
            if "-o" in cmd:
                Path(cmd[cmd.index("-o") + 1]).write_bytes(float_to_wav_bytes(make_sine_float(240.0, 0.2, sr=24000), sr=24000))
            return SimpleNamespace(returncode=0, stdout="Tingting zh_CN\n", stderr=b"")

        with mock.patch.object(say_b, "is_available", return_value=True), mock.patch.object(server.subprocess, "run", side_effect=_fake_run):
            say_b.load()
            say_b.synthesize("你好", {"say": {"voice": "Tingting"}}, {"speedScale": 1.0, "gainDb": 0.0}, 1.0)
        self.assertEqual(seen_timeouts, [5, 20])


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
        self.app = server.create_app(self.engine, auth_token="")

    def tearDown(self) -> None:
        self.engine.unload()
        self._td.cleanup()

    def test_removed_duplex_endpoints_return_404(self) -> None:
        for method, path in (
            ("GET", "/speaker/status"),
            ("POST", "/speaker/reset"),
            ("POST", "/speaker/probe"),
            ("GET", "/speaker/owner/status"),
            ("POST", "/speaker/owner/enroll"),
            ("POST", "/vad/turn_detect"),
        ):
            code, _, _ = call_asgi(self.app, method, path)
            self.assertEqual(code, 404, f"{method} {path} should be removed (404)")

    def test_stt_keepalive_endpoint(self) -> None:
        code, _, body = call_asgi(self.app, "POST", "/stt/keepalive")
        self.assertEqual(code, 200)
        data = json.loads(body.decode("utf-8"))
        self.assertTrue(data["ok"])
        self.assertEqual(data["idleUnloadSec"], 300)

    def test_bearer_auth_and_host_origin_enforcement(self) -> None:
        token = "unit-test-voice-token-abcdef"
        authed_app = server.create_app(self.engine, auth_token=token)

        # Unauthenticated /health stays 200, but Origin / non-loopback Host -> 403, mismatched token -> 401
        c_health, _, b_health = call_asgi(authed_app, "GET", "/health")
        self.assertEqual(c_health, 200)
        self.assertTrue(json.loads(b_health.decode("utf-8"))["authRequired"])
        self.assertEqual(call_asgi(authed_app, "GET", "/health", headers={"origin": "null"})[0], 403)
        self.assertEqual(call_asgi(authed_app, "GET", "/health", headers={"host": "evil.example.com:17389"})[0], 403)
        self.assertEqual(call_asgi(authed_app, "GET", "/health", headers={"authorization": "Bearer wrong"})[0], 401)
        self.assertEqual(call_asgi(authed_app, "GET", "/health", headers={"authorization": f"Bearer {token}"})[0], 200)

        for method, path in (
            ("GET", "/auth/check"),
            ("GET", "/voices"),
            ("POST", "/stt/keepalive"),
            ("POST", "/cancel"),
            ("POST", "/shutdown"),
        ):
            self.assertEqual(call_asgi(authed_app, method, path)[0], 401)
            self.assertEqual(call_asgi(authed_app, method, path, headers={"authorization": "Bearer wrong"})[0], 401)
            self.assertEqual(call_asgi(authed_app, method, path, headers={"authorization": f"Bearer {token}"})[0], 200)

    def test_cancel_endpoint_targets_and_validation(self) -> None:
        c1, _, b1 = call_asgi(self.app, "POST", "/cancel", body=json.dumps({"target": "tts"}).encode(), headers={"content-type": "application/json"})
        self.assertEqual(c1, 200)
        d1 = json.loads(b1.decode())
        self.assertEqual((d1["target"], d1["tts_generation"], d1["stt_generation"]), ("tts", 1, 0))

        c2, _, b2 = call_asgi(self.app, "POST", "/cancel", body=json.dumps({"target": "stt"}).encode(), headers={"content-type": "application/json"})
        self.assertEqual(c2, 200)
        d2 = json.loads(b2.decode())
        self.assertEqual((d2["target"], d2["tts_generation"], d2["stt_generation"]), ("stt", 1, 1))

        c3, _, b3 = call_asgi(self.app, "POST", "/cancel")
        self.assertEqual(c3, 200)
        d3 = json.loads(b3.decode())
        self.assertEqual((d3["target"], d3["tts_generation"], d3["stt_generation"], d3["generation"]), ("all", 2, 2, 2))

        c4, _, _ = call_asgi(self.app, "POST", "/cancel", body=json.dumps({"target": "video"}).encode(), headers={"content-type": "application/json"})
        self.assertEqual(c4, 400)

    def test_stt_transcribe_wav_pcm_json_fail_closed_and_cancel(self) -> None:
        sr = 16000
        speech = np.concatenate([
            np.zeros(int(1.0 * sr), dtype=np.float32),
            make_sine_float(300.0, 0.5, sr=sr, amp=0.15),
            np.zeros(int(1.0 * sr), dtype=np.float32),
        ])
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

        c1, _, b1 = call_asgi(self.app, "POST", "/stt/transcribe", body=wav_bytes, headers={"content-type": "audio/wav"}, query_string="language=zh&hotwords=API,K8s&trim_silence=true")
        self.assertEqual(c1, 200)
        r1 = json.loads(b1.decode())
        self.assertEqual(r1["text"], "hello API")
        self.assertFalse(r1["filtered"])
        self.assertTrue(r1["hasSpeech"])
        self.assertGreater(r1["trimmed_ms"], 1400)

        c2, _, b2 = call_asgi(self.app, "POST", "/stt/transcribe", body=pcm_bytes, headers={"content-type": "application/octet-stream", "x-audio-sample-rate": "16000", "x-stt-language": "auto", "x-stt-hotwords": "AGY-Pet,Docker"})
        self.assertEqual(c2, 200)
        self.assertEqual(json.loads(b2.decode())["text"], "hello API")

        payload = {"audio_b64": base64.b64encode(pcm_bytes).decode("ascii"), "sample_rate": 16000, "hotwords": ["Cursor", "GitHub"], "language": "auto", "prompt": "写代码"}
        c3, _, b3 = call_asgi(self.app, "POST", "/stt/transcribe", body=json.dumps(payload).encode(), headers={"content-type": "application/json"})
        self.assertEqual(c3, 200)
        self.assertEqual(json.loads(b3.decode())["text"], "hello API")

        c_hdr, _, _ = call_asgi(self.app, "POST", "/stt/transcribe", body=wav_bytes, headers={"content-type": "audio/wav", "x-stt-language": "English"})
        self.assertEqual(c_hdr, 200)
        self.assertEqual(seen_langs, ["Chinese", "Chinese", "Chinese", "English"])

        self.assertEqual(call_asgi(self.app, "POST", "/stt/transcribe", body=b"", headers={"content-type": "audio/wav"})[0], 400)
        self.assertEqual(call_asgi(self.app, "POST", "/stt/transcribe", body=b"RIFFbadwavdata", headers={"content-type": "audio/wav"})[0], 400)

        # Cancel while waiting on METAL_LOCK -> 499 & lock released
        def _cancel_while_locked() -> None:
            time.sleep(0.04)
            self.engine.stt.bump_cancel()
            server.METAL_LOCK.release()

        server.METAL_LOCK.acquire()
        th = threading.Thread(target=_cancel_while_locked, daemon=True)
        th.start()
        c_cancel, _, _ = call_asgi(self.app, "POST", "/stt/transcribe", body=wav_bytes, headers={"content-type": "audio/wav"})
        th.join(timeout=2.0)
        self.assertEqual(c_cancel, 499)
        self.assertTrue(server.METAL_LOCK.acquire(blocking=False))
        server.METAL_LOCK.release()

        # Fail-closed empty transcript guard at HTTP layer
        self.engine.stt.transcribe = mock.MagicMock(return_value={
            "ok": True, "text": "   ", "raw_text": "", "rawText": "", "language": "Chinese",
            "duration_ms": 600, "trimmed_ms": 0, "engine": "qwen3_asr", "degraded": False,
            "filtered": False, "filterReason": "", "latency_ms": 5, "backend": "qwen3_asr",
            "durationSec": 0.6, "latencyMs": 5, "emotion": "",
        })
        c_empty, _, b_empty = call_asgi(self.app, "POST", "/stt/transcribe", body=wav_bytes, headers={"content-type": "audio/wav"})
        self.assertEqual(c_empty, 200)
        d_empty = json.loads(b_empty.decode())
        self.assertTrue(d_empty["filtered"])
        self.assertEqual(d_empty["filterReason"], "empty_transcript")
        self.assertFalse(d_empty["hasSpeech"])

    def test_synthesize_stream_pcm_resampling_telemetry_cancel_and_gen_close(self) -> None:
        with self.assertLogs("agy-pet.voice-engine", level="INFO") as cm:
            code, hdrs, body = call_asgi(
                self.app, "POST", "/synthesize/stream",
                body=json.dumps({"text": "你好主人", "voiceId": "neko_sweet"}).encode(),
                headers={"content-type": "application/json"}, query_string="format=pcm",
            )
        self.assertEqual(code, 200)
        self.assertEqual(hdrs.get("x-audio-sample-rate"), "24000")
        self.assertEqual(hdrs.get("x-audio-channels"), "1")
        self.assertEqual(hdrs.get("x-audio-bits"), "16")
        self.assertEqual(len(body), 24000)
        pcm_samples = np.frombuffer(body, dtype="<i2").astype(np.float32) / 32768.0
        self.assertLess(abs(float(pcm_samples[-1])), 0.01)
        self.assertTrue(any("TTS stream done:" in m and "cancelled=False" in m for m in cm.output))

        # Mid-stream generator close on error
        gen_closed = threading.Event()

        class _ClosingBackend(server.BaseTTSBackend):
            name = "dummy"

            def __init__(self) -> None:
                super().__init__(BASE_DIR / "models")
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

        self.engine.active_backend = _ClosingBackend()
        call_asgi(self.app, "POST", "/synthesize/stream", body=json.dumps({"text": "测试关闭", "voiceId": "neko_sweet"}).encode(), headers={"content-type": "application/json"}, query_string="format=pcm")
        self.assertTrue(gen_closed.wait(timeout=2.0))

        # Pre-first-chunk cancel -> 499 + telemetry
        slow_chunk = make_sine_float(330.0, 0.2, sr=24000, amp=0.3)
        self.engine.active_backend = _DummyStreamingBackend([(slow_chunk, 24000)], delay_sec=0.15)
        th = threading.Thread(target=lambda: (time.sleep(0.03), self.engine.bump_cancel()), daemon=True)
        th.start()
        with self.assertLogs("agy-pet.voice-engine", level="INFO") as cm_c:
            code_c, _, _ = call_asgi(self.app, "POST", "/synthesize/stream", body=json.dumps({"text": "取消测试", "voiceId": "neko_sweet"}).encode(), headers={"content-type": "application/json"}, query_string="format=pcm")
        th.join(timeout=2.0)
        self.assertEqual(code_c, 499)
        self.assertTrue(any("TTS stream done:" in m and "cancelled=True" in m for m in cm_c.output))

    def test_tts_and_stt_unload_endpoints_and_health_fields(self) -> None:
        with mock.patch.object(server, "_get_metal_memory_mb", return_value=(123.4, 987.6, 32.1)), mock.patch.object(server, "get_total_unified_mb", return_value=16384.0):
            c_h, _, b_h = call_asgi(self.app, "GET", "/health")
            c_s, _, b_s = call_asgi(self.app, "GET", "/stt/health")
        self.assertEqual(c_h, 200)
        dh = json.loads(b_h.decode())
        self.assertEqual(dh["realtimeProvider"], "none")
        self.assertNotIn("speakerGate", dh)
        for key in ("rssMb", "peakRssMb", "metalActiveMb", "metalCacheMb", "metalPeakMb", "totalUnifiedMb", "ttsIdleUnloadSec", "stt"):
            self.assertIn(key, dh)
        self.assertEqual(c_s, 200)
        ds = json.loads(b_s.decode())
        for key in ("rssMb", "peakRssMb", "metalActiveMb", "metalCacheMb", "metalPeakMb", "totalUnifiedMb"):
            self.assertIn(key, ds)

        # TTS unload (loaded -> idempotent unloaded)
        self.assertEqual(call_asgi(self.app, "POST", "/tts/unload")[0], 200)
        self.assertIsNone(self.engine.active_backend)
        self.assertEqual(call_asgi(self.app, "POST", "/tts/unload")[0], 200)

        # STT unload (loaded -> idempotent unloaded)
        self.engine.stt._model = object()
        self.engine.stt._loaded_backend = "qwen3_asr"
        self.engine.stt._loaded_impl = "mlx"
        self.assertEqual(call_asgi(self.app, "POST", "/stt/unload")[0], 200)
        self.assertIsNone(self.engine.stt._model)
        self.assertEqual(call_asgi(self.app, "POST", "/stt/unload")[0], 200)


# ---------------------------------------------------------------------------
# 5. Concurrency Locks, Memory Release Ordering & Low-Memory Policy
# ---------------------------------------------------------------------------


class TestConcurrencyAndMemoryPolicy(unittest.TestCase):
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

    def test_mlx_and_stt_unload_gc_precedes_sync_and_clear_under_metal_lock(self) -> None:
        # 1) MLX TTS backend unload
        events: list[str] = []
        lock_states: list[bool] = []
        metal_lock = threading.Lock()
        backend = server.MlxQwenVoiceDesignBackend(Path("/nonexistent"), metal_lock=metal_lock)
        backend._model = object()
        backend._ref_audio_cache[("k1", 0)] = object()
        backend.loaded = True
        fake_mx = self._make_fake_mlx_core(events, lock_to_check=metal_lock, lock_states=lock_states)

        def _fake_gc() -> int:
            self.assertIsNone(backend._model)
            events.append("gc.collect")
            return 0

        with mock.patch.dict(sys.modules, {"mlx.core": fake_mx}), mock.patch.object(server.gc, "collect", side_effect=_fake_gc):
            backend.unload()
        self.assertEqual(events, ["gc.collect", "mx.synchronize", "mx.clear_cache"])
        self.assertEqual(lock_states, [True, True])
        self.assertFalse(metal_lock.locked())

        # 2) STT unload
        events.clear()
        lock_states.clear()
        eng = stt.LocalSTTEngine(Path("/nonexistent"), metal_lock)
        eng._model = object()
        eng._loaded_backend = "qwen3_asr"
        eng._loaded_impl = "mlx"
        with mock.patch.dict(sys.modules, {"mlx.core": fake_mx}), mock.patch.object(stt.gc, "collect", side_effect=lambda: (events.append("gc.collect"), 0)[1]):
            eng.unload()
            eng.unload()
        self.assertEqual(events, ["gc.collect", "mx.synchronize", "mx.clear_cache"])
        self.assertEqual(lock_states, [True, True])

    def test_ref_audio_cache_lru_caps_at_4_entries(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            paths = [tmp / f"voice_{i}.wav" for i in range(6)]
            for p in paths:
                p.write_bytes(b"fake")
            load_calls: list[str] = []
            backend = server.MlxQwenVoiceDesignBackend(tmp)
            fake_utils = SimpleNamespace(load_audio=lambda p, sample_rate=24000: (load_calls.append(Path(p).name), f"mx:{Path(p).name}")[1])
            with mock.patch.dict(sys.modules, {"mlx_audio": SimpleNamespace(), "mlx_audio.utils": fake_utils}):
                for i in range(4):
                    backend._load_ref_audio_mx(paths[i])
                backend._load_ref_audio_mx(paths[0])  # touch LRU
                self.assertEqual(len(load_calls), 4)
                backend._load_ref_audio_mx(paths[4])
                self.assertEqual([Path(k[0]).name for k in backend._ref_audio_cache.keys()], ["voice_2.wav", "voice_3.wav", "voice_0.wav", "voice_4.wav"])
                st_before = paths[4].stat()
                os.utime(paths[4], ns=(st_before.st_atime_ns, st_before.st_mtime_ns + 1_000_000))
                backend._load_ref_audio_mx(paths[4])
                self.assertEqual(len(backend._ref_audio_cache), 4)
                self.assertEqual(len(load_calls), 6)

    def test_low_mem_mode_and_mlx_cache_limit_policy(self) -> None:
        self.assertEqual(server.DEFAULT_TTS_IDLE_UNLOAD_SEC, 180)
        self.assertEqual(stt.DEFAULT_MLX_CACHE_LIMIT_MB, 64)
        with mock.patch.dict(os.environ, {"AGY_PET_LOW_MEM": "auto"}), mock.patch.object(server.sys, "platform", "darwin"), mock.patch.object(server, "get_total_unified_mb", return_value=16384.0):
            self.assertTrue(server.is_low_mem_mode())
            self.assertEqual(server.resolve_tts_idle_unload_sec(180), 90)
            self.assertEqual(server.resolve_mlx_tts_cache_limit_mb(), 256)
        with mock.patch.dict(os.environ, {"AGY_PET_LOW_MEM": "0"}):
            self.assertFalse(server.is_low_mem_mode())
            self.assertEqual(server.resolve_tts_idle_unload_sec(180), 180)
            self.assertEqual(server.resolve_mlx_tts_cache_limit_mb(), 512)

    def test_mlx_load_holds_metal_lock_and_kokoro_rechecks_inside_lock(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vd_dir = tmp / "qwen3-tts-voicedesign"
            vd_dir.mkdir()
            (vd_dir / "config.json").write_text("{}", encoding="utf-8")
            (vd_dir / "model.safetensors").write_bytes(b"fake")
            metal_lock = threading.Lock()
            backend = server.MlxQwenVoiceDesignBackend(tmp, metal_lock=metal_lock)
            lock_during_load: list[bool] = []
            fake_utils = SimpleNamespace(load_model=lambda ref: (lock_during_load.append(metal_lock.locked()), SimpleNamespace(config=SimpleNamespace(tts_model_type="voice_design")))[1])
            with mock.patch.dict(sys.modules, {"mlx_audio": SimpleNamespace(), "mlx_audio.tts": SimpleNamespace(), "mlx_audio.tts.utils": fake_utils}):
                backend.load()
            self.assertEqual(lock_during_load, [True])
            self.assertFalse(metal_lock.locked())

        # Kokoro rechecks loaded inside lock
        kb = server.KokoroSherpaBackend(Path("/nonexistent"))
        kb.loaded = True
        kb._tts = SimpleNamespace(num_speakers=10, generate=lambda *a, **kw: None)
        kb._lock.acquire()
        th = threading.Thread(target=lambda: (time.sleep(0.03), setattr(kb, "_tts", None), setattr(kb, "loaded", False), kb._lock.release()), daemon=True)
        th.start()
        with self.assertRaises(RuntimeError):
            kb.synthesize("hi", {"kokoro": {"sid": 1}}, {"speedScale": 1.0}, 1.0)
        th.join(timeout=2.0)

    def test_unload_tts_409_busy_and_stt_in_flight_and_load_lock(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            dummy = _DummyStreamingBackend([(make_sine_float(240.0, 0.2, sr=24000), 24000)])
            eng = _build_test_engine(tmp, backend=dummy)
            app = server.create_app(eng, auth_token="")
            eng.begin_tts_use()
            try:
                self.assertFalse(eng.unload_tts(wait_timeout_sec=0.05))
                with mock.patch.object(eng, "unload_tts", return_value=False):
                    code_busy, _, body_busy = call_asgi(app, "POST", "/tts/unload")
                self.assertEqual(code_busy, 409)
                self.assertTrue(json.loads(body_busy.decode())["busy"])
            finally:
                eng.end_tts_use()
            self.assertTrue(eng.unload_tts(wait_timeout_sec=0.5))

            # STT concurrent ensure_loaded serialized by _load_lock & _in_flight blocks unload
            qdir = tmp / "models" / "qwen3-asr-0.6b-8bit"
            qdir.mkdir(parents=True)
            (qdir / "config.json").write_text("{}", encoding="utf-8")
            (qdir / "model.safetensors").write_bytes(b"fake")
            load_count = 0
            entered = threading.Event()

            def _slow_load(ref: str):
                nonlocal load_count
                load_count += 1
                entered.set()
                time.sleep(0.08)
                return SimpleNamespace(generate=lambda *a, **kw: SimpleNamespace(text="你好测试", language="Chinese"))

            stt_eng = stt.LocalSTTEngine(tmp / "models", threading.Lock(), idle_unload_sec=15)
            with mock.patch.dict(sys.modules, {"mlx_audio": SimpleNamespace(), "mlx_audio.stt": SimpleNamespace(load=_slow_load)}):
                results: list[str] = []
                t1 = threading.Thread(target=lambda: results.append(stt_eng.ensure_loaded("qwen3_asr")))
                t2 = threading.Thread(target=lambda: results.append(stt_eng.ensure_loaded("qwen3_asr")))
                t1.start()
                entered.wait(timeout=1.0)
                t2.start()
                t1.join(timeout=3.0)
                t2.join(timeout=3.0)
            self.assertEqual(results, ["qwen3_asr", "qwen3_asr"])
            self.assertEqual(load_count, 1)

            stt_eng._in_flight = 1
            self.assertFalse(stt_eng.unload(wait_timeout_sec=0.05))
            stt_eng._in_flight = 0
            self.assertTrue(stt_eng.unload(wait_timeout_sec=0.5))
            eng.unload()

    def test_coprime_sample_rate_guard_and_wav_sr_validation(self) -> None:
        sig = make_sine_float(300.0, 0.25, sr=44101, amp=0.2)
        t0 = time.perf_counter()
        out_srv = server._resample_mono_float(sig, 44101, 24000)
        out_stt, _ = stt._decode_audio_to_16k_mono(float_to_wav_bytes(sig, sr=44101))
        self.assertLess(time.perf_counter() - t0, 2.0)
        self.assertGreater(out_srv.size, 5000)
        self.assertGreater(out_stt.size, 3500)
        with self.assertRaises(ValueError):
            stt._decode_audio_to_16k_mono(float_to_wav_bytes(np.zeros(100, dtype=np.float32), sr=250000))


if __name__ == "__main__":
    unittest.main(verbosity=2)
