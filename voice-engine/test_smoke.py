#!/usr/bin/env python3
"""End-to-end smoke & CI contract test for AGY-Pet local voice-engine.

Verifies:
  1. Text sanitizer ZH+EN boundary spacing & cleanup
  2. Generic root cues + default `neko_sweet` cues acoustic QA
  3. Server /health (including rssMb, metalActiveMb, metalPeakMb, realtimeProvider)
  4. GET /voices (voice catalog, voiceAliases, emotions, cues)
  5. POST /synthesize & POST /synthesize/stream (WAV + raw PCM)
  6. POST /cancel & POST /shutdown
  7. Bearer auth & Origin / loopback Host protection
"""

from __future__ import annotations

import argparse
import http.client
import io
import json
import socket
import struct
import subprocess
import sys
import threading
import time
import unittest
import urllib.error
import urllib.request
import wave
from pathlib import Path
from typing import Any

import numpy as np

BASE_DIR = Path(__file__).resolve().parent
SERVER_SCRIPT = BASE_DIR / "server.py"
CUES_DIR = BASE_DIR / "cues"

if str(BASE_DIR) not in sys.path:
    sys.path.insert(0, str(BASE_DIR))

from server import BaseTTSBackend, VoiceEngine, create_app, sanitize_tts_text  # noqa: E402

EXPECTED_VOICES = [
    "neko_sweet",
    "mochi_moe",
    "genki_girl",
    "ojou_tsun",
    "lazy_oneesan",
    "cool_queen",
    "hanpi_doubao",
    "nailong_goof",
    "shinchan_classic",
    "claw_bro",
    "capy_zen",
    "rtx_boss",
    "mac_8bit",
]
EXPECTED_EMOTIONS = ["neutral", "happy", "tsundere", "jealous", "shy", "worried", "sleepy"]
EXPECTED_CUES = ["pet", "poke", "poke_burst", "happy", "error", "alert", "listen"]
REQUIRED_PER_VOICE_CUES = [
    "pet_1", "pet_2", "pet", "meow",
    "poke_1", "poke_2", "poke", "hm", "poke_burst",
    "happy_1", "happy_2", "happy", "error",
]
REQUIRED_ROOT_CUES = ["pet", "poke", "poke_burst", "happy", "error", "meow", "hm", "alert", "listen"]

SYNTH_MATRIX = [
    ("neko_sweet", "neutral", "喵呜~主人，写代码累了的话，要摸摸我的耳朵再继续哦~"),
    ("mochi_moe", "shy", "主人辛苦啦~慢慢来没关系的，先一起干口热乎饭再继续写代码吧~"),
    ("genki_girl", "happy", "冲呀！这个需求咱们三下五除二就能搞定，今天的代码一定一把过！"),
    ("ojou_tsun", "tsundere", "哼，才不是特意来关心你的呢！只是顺路提醒你别忘了提交 `git` 和检查 PR 而已。"),
    ("healing_loli", "happy", "回来继续写代码吧，今天也要加油哦！"),
]


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def http_json(method: str, url: str, payload: dict[str, Any] | None = None, timeout: float = 15.0) -> tuple[int, dict[str, Any]]:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status, json.loads(resp.read().decode("utf-8"))


def http_post_wav(url: str, payload: dict[str, Any], timeout: float = 45.0) -> tuple[int, bytes, dict[str, str]]:
    req = urllib.request.Request(
        url, data=json.dumps(payload).encode("utf-8"), headers={"Content-Type": "application/json"}, method="POST"
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status, resp.read(), {k.lower(): v for k, v in resp.headers.items()}


def http_post_stream(port: int, path: str, payload: dict[str, Any], timeout: float = 45.0) -> dict[str, Any]:
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    t0 = time.perf_counter()
    try:
        conn.request("POST", path, body=json.dumps(payload).encode("utf-8"), headers={"Content-Type": "application/json"})
        resp = conn.getresponse()
        headers = {k.lower(): v for k, v in resp.getheaders()}
        first_byte_ms: float | None = None
        chunks: list[bytes] = []
        while True:
            piece = resp.read(4096)
            if not piece:
                break
            if first_byte_ms is None:
                first_byte_ms = (time.perf_counter() - t0) * 1000.0
            chunks.append(piece)
        total_ms = (time.perf_counter() - t0) * 1000.0
        return {
            "status": resp.status,
            "headers": headers,
            "data": b"".join(chunks),
            "ttfb_ms": first_byte_ms if first_byte_ms is not None else total_ms,
            "total_ms": total_ms,
            "read_chunks": len(chunks),
        }
    finally:
        conn.close()


def inspect_wav(wav_bytes: bytes) -> dict[str, float]:
    assert wav_bytes[:4] == b"RIFF" and wav_bytes[8:12] == b"WAVE", "Invalid WAV RIFF header"
    with wave.open(io.BytesIO(wav_bytes), "rb") as wf:
        channels, sampwidth, framerate, nframes = wf.getnchannels(), wf.getsampwidth(), wf.getframerate(), wf.getnframes()
        raw = wf.readframes(nframes)
    assert channels == 1 and sampwidth == 2 and framerate >= 16000 and nframes > 0
    pcm = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
    rms = float(np.sqrt(np.mean(pcm * pcm)))
    active = pcm[np.abs(pcm) > 0.005]
    active_rms = float(np.sqrt(np.mean(active * active))) if active.size else 0.0
    peak = float(np.max(np.abs(pcm)))
    dur_ms = (nframes / float(framerate)) * 1000.0
    edge_n = max(1, int(framerate * 0.030))
    lead_rms = float(np.sqrt(np.mean(pcm[:edge_n] ** 2))) if pcm.size >= edge_n else 1.0
    tail_rms = float(np.sqrt(np.mean(pcm[-edge_n:] ** 2))) if pcm.size >= edge_n else 1.0
    nonzero = np.flatnonzero(np.abs(pcm) > 0.002)
    lead_sil_ms = (int(nonzero[0]) / float(framerate)) * 1000.0 if nonzero.size else dur_ms
    tail_sil_ms = ((pcm.size - 1 - int(nonzero[-1])) / float(framerate)) * 1000.0 if nonzero.size else dur_ms
    return {
        "sample_rate": float(framerate),
        "duration_ms": dur_ms,
        "rms": rms,
        "active_rms": active_rms,
        "peak": peak,
        "lead_sil_ms": lead_sil_ms,
        "tail_sil_ms": tail_sil_ms,
        "lead_rms": lead_rms,
        "tail_rms": tail_rms,
        "bytes": float(len(wav_bytes)),
    }


def verify_sanitizer() -> None:
    s1 = sanitize_tts_text("提交`git`并看[PR](https://example.com/pr/1)，检查CPU和API的Bug")
    for token in ("git", "PR", "CPU", "API", "Bug"):
        assert token in s1, f"Missing token {token!r} in sanitized text: {s1!r}"
    assert "https://" not in s1 and "`" not in s1
    s2 = sanitize_tts_text("打开/Users/alice/projects/agy-pet/daemon/server.go查看Cursor和daemon")
    assert "/Users/" not in s2 and "server.go" in s2 and "Cursor" in s2 and "daemon" in s2
    assert sanitize_tts_text("   ~~~ 🔥  ") == ""


def verify_cues() -> dict[str, Any]:
    """Validate generic root cues plus default `neko_sweet` (and any other bundled voice cue dirs)."""
    checked_voice_cues = 0
    for cue in REQUIRED_ROOT_CUES:
        path = CUES_DIR / f"{cue}.wav"
        assert path.is_file(), f"Missing root cue WAV: {path}"
        info = inspect_wav(path.read_bytes())
        if cue in ("alert", "listen"):
            assert 200.0 <= info["duration_ms"] <= 700.0
            assert 0.060 <= info["active_rms"] <= 0.100
            assert info["peak"] < 0.45
        else:
            assert 250.0 <= info["duration_ms"] <= 2200.0
            assert 0.115 <= info["active_rms"] <= 0.145
            assert info["peak"] < 0.75
        assert info["lead_sil_ms"] >= 35.0 and info["tail_sil_ms"] >= 35.0
        assert info["lead_rms"] <= 0.002 and info["tail_rms"] <= 0.002

    assert (CUES_DIR / "neko_sweet").is_dir(), "Missing default neko_sweet cue directory"
    for voice_id in EXPECTED_VOICES:
        vdir = CUES_DIR / voice_id
        if not vdir.is_dir():
            continue
        for cue in REQUIRED_PER_VOICE_CUES:
            vpath = vdir / f"{cue}.wav"
            assert vpath.is_file(), f"Missing per-voice cue WAV: {vpath}"
            info = inspect_wav(vpath.read_bytes())
            assert 250.0 <= info["duration_ms"] <= 2600.0
            assert 0.115 <= info["active_rms"] <= 0.145
            assert info["peak"] < 0.75
            assert info["lead_sil_ms"] >= 35.0 and info["tail_sil_ms"] >= 35.0
            assert info["lead_rms"] <= 0.002 and info["tail_rms"] <= 0.002
            checked_voice_cues += 1

    return {"voice_cue_files": checked_voice_cues, "root_cue_files": len(REQUIRED_ROOT_CUES)}


def wait_for_health(base_url: str, proc: subprocess.Popen[str], timeout_sec: float = 45.0) -> tuple[dict[str, Any], float]:
    t0 = time.perf_counter()
    deadline = t0 + timeout_sec
    last_err: Exception | None = None
    while time.perf_counter() < deadline:
        if proc.poll() is not None:
            out, err = proc.communicate(timeout=2)
            raise RuntimeError(f"Server exited prematurely ({proc.returncode})\nSTDOUT:\n{out}\nSTDERR:\n{err}")
        try:
            status, body = http_json("GET", f"{base_url}/health", timeout=2.0)
            if status == 200 and body.get("ok") and body.get("modelLoaded"):
                return body, (time.perf_counter() - t0) * 1000.0
        except Exception as exc:
            last_err = exc
            time.sleep(0.15)
    raise TimeoutError(f"Server did not become healthy within {timeout_sec}s (last_err={last_err!r})")


def run_server_smoke(backend: str, full_matrix: bool = True) -> dict[str, Any]:
    port = find_free_port()
    base_url = f"http://127.0.0.1:{port}"
    proc = subprocess.Popen(
        [sys.executable, str(SERVER_SCRIPT), "--host", "127.0.0.1", "--port", str(port), "--backend", backend],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    try:
        health, startup_ms = wait_for_health(base_url, proc)
        active_backend = health["backend"]
        assert active_backend in ("kokoro", "mlx", "say")
        assert health.get("realtimeProvider") == "none"

        status, voices_body = http_json("GET", f"{base_url}/voices")
        assert status == 200
        assert [v["id"] for v in voices_body["voices"]] == EXPECTED_VOICES
        assert voices_body.get("voiceAliases", {}).get("healing_loli") == "mochi_moe"
        assert [e["id"] for e in voices_body["emotions"]] == EXPECTED_EMOTIONS
        assert [c["id"] for c in voices_body["cues"]] == EXPECTED_CUES

        cases = SYNTH_MATRIX if full_matrix else [SYNTH_MATRIX[0]]
        for voice_id, emotion, text in cases:
            code, wav_bytes, headers = http_post_wav(f"{base_url}/synthesize", {"text": text, "voiceId": voice_id, "emotion": emotion, "speed": 1.0})
            assert code == 200 and headers.get("content-type", "").startswith("audio/wav")
            expected_resolved = "mochi_moe" if voice_id == "healing_loli" else voice_id
            assert headers.get("x-tts-voice-id") == expected_resolved
            info = inspect_wav(wav_bytes)
            assert info["rms"] > 0.015 and info["peak"] <= 1.0

        stream_wav = http_post_stream(port, "/synthesize/stream", {"text": "记得提交 git 分支并打开 PR。", "voiceId": "neko_sweet", "emotion": "neutral", "speed": 1.0})
        assert stream_wav["status"] == 200 and len(stream_wav["data"]) > 44
        assert stream_wav["data"][:4] == b"RIFF" and struct.unpack("<I", stream_wav["data"][4:8])[0] == 0xFFFFFFFF

        code, shut_body = http_json("POST", f"{base_url}/shutdown")
        assert code == 200 and shut_body.get("ok") is True
        assert proc.wait(timeout=8.0) == 0
        return {"backend": active_backend, "startup_ms": round(startup_ms, 1)}
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                proc.kill()


def run_ci_http_contract() -> dict[str, Any]:
    """Lightweight in-process FastAPI contract smoke test for CI (no model downloads)."""
    from fastapi.testclient import TestClient

    class _MockCIBackend(BaseTTSBackend):
        name = "mock"

        def is_available(self) -> bool:
            return True

        def load(self) -> None:
            self.loaded = True

        def synthesize(self, text, voice_cfg, emotion_cfg, speed, is_cancelled=None):
            sr = 24000
            t = np.linspace(0.0, 0.35, int(sr * 0.35), endpoint=False, dtype=np.float32)
            return (0.18 * np.sin(2.0 * np.pi * 440.0 * t)).astype(np.float32), sr

    class _CIVoiceEngine(VoiceEngine):
        def available_backend_names(self, *, force_refresh: bool = False) -> list[str]:
            return ["mock"]

        def ensure_tts_loaded(self) -> BaseTTSBackend:
            if self.active_backend is None or not self.active_backend.loaded:
                backend = _MockCIBackend(self.models_dir)
                backend.load()
                self.active_backend = backend
            return self.active_backend

    engine = _CIVoiceEngine(models_dir=BASE_DIR / "models", voices_file=BASE_DIR / "voices.json", requested_backend="mock", lazy=True)
    engine.ensure_tts_loaded()
    app = create_app(engine, auth_token="")
    client = TestClient(app)

    for bad_origin in ("https://evil.example", "null"):
        assert client.get("/health", headers={"Origin": bad_origin}).status_code == 403

    r_health = client.get("/health")
    assert r_health.status_code == 200
    health = r_health.json()
    assert health.get("ok") is True and health.get("modelLoaded") is True
    assert health.get("realtimeProvider") == "none"
    assert "speakerGate" not in health
    assert "rssMb" in health and "metalActiveMb" in health and "metalPeakMb" in health

    r_voices = client.get("/voices")
    assert r_voices.status_code == 200
    vbody = r_voices.json()
    voice_ids = [v["id"] for v in vbody["voices"]]
    for expected_id in EXPECTED_VOICES:
        assert expected_id in voice_ids
    assert vbody.get("voiceAliases", {}).get("healing_loli") == "mochi_moe"
    assert [e["id"] for e in vbody["emotions"]] == EXPECTED_EMOTIONS
    assert [c["id"] for c in vbody["cues"]] == EXPECTED_CUES

    r_synth = client.post("/synthesize", json={"text": "测试 CI 语音合成接口 git PR", "voiceId": "healing_loli", "emotion": "happy", "speed": 1.0})
    assert r_synth.status_code == 200 and r_synth.headers.get("x-tts-voice-id") == "mochi_moe"
    info = inspect_wav(r_synth.content)
    assert info["rms"] > 0.01 and info["duration_ms"] >= 200.0

    assert client.post("/synthesize", json={"text": "   ~~~ 🔥  ", "voiceId": "neko_sweet"}).status_code == 400
    assert client.post("/cancel").status_code == 200

    authed_token = "ci-smoke-voice-secret-token-123456"
    authed_client = TestClient(create_app(engine, auth_token=authed_token))
    assert authed_client.get("/health").status_code == 200
    assert authed_client.get("/health", headers={"Origin": "null"}).status_code == 403
    for method, path, kwargs in (
        ("GET", "/voices", {}),
        ("POST", "/cancel", {}),
        ("POST", "/synthesize", {"json": {"text": "测试鉴权", "voiceId": "mochi_moe"}}),
        ("POST", "/shutdown", {}),
    ):
        assert authed_client.request(method, path, **kwargs).status_code == 401
        assert authed_client.request(method, path, headers={"Authorization": "Bearer wrong"}, **kwargs).status_code == 401
        assert authed_client.request(method, path, headers={"Authorization": f"Bearer {authed_token}"}, **kwargs).status_code == 200

    engine.unload()
    return {"mode": "ci", "voices": len(voice_ids), "wav_ms": round(info["duration_ms"], 1)}


class TestSmokeCI(unittest.TestCase):
    def test_sanitizer_and_cues_and_ci_http_contract(self) -> None:
        verify_sanitizer()
        if CUES_DIR.is_dir():
            verify_cues()
        stats = run_ci_http_contract()
        self.assertEqual(stats["mode"], "ci")
        self.assertGreaterEqual(stats["voices"], len(EXPECTED_VOICES))


def main() -> int:
    parser = argparse.ArgumentParser(description="Smoke & CI contract test for AGY-Pet voice-engine")
    parser.add_argument("--backend", default="auto", help="Primary backend to test (default: auto)")
    parser.add_argument("--skip-cues", action="store_true", help="Skip verifying cues/*.wav")
    parser.add_argument("--skip-say-fallback", action="store_true", help="Skip macOS say fallback check")
    parser.add_argument("--ci", action="store_true", help="Run lightweight CI smoke checks without large model downloads")
    args = parser.parse_args()

    verify_sanitizer()
    cue_summary = None if args.skip_cues else verify_cues()
    if args.ci:
        ci_stats = run_ci_http_contract()
        print("\n[smoke] CI summary:", json.dumps(ci_stats, ensure_ascii=False))
        if cue_summary is not None:
            print("[smoke] Cues QA summary:", json.dumps(cue_summary, ensure_ascii=False))
        print("\n[smoke] ALL CI CHECKS PASSED!")
        return 0

    primary_stats = run_server_smoke(backend=args.backend, full_matrix=True)
    print("\n[smoke] Primary backend summary:", json.dumps(primary_stats, ensure_ascii=False))
    if sys.platform == "darwin" and not args.skip_say_fallback and primary_stats["backend"] != "say":
        say_stats = run_server_smoke(backend="say", full_matrix=False)
        print("[smoke] Fallback backend summary:", json.dumps(say_stats, ensure_ascii=False))
    print("\n[smoke] ALL CHECKS PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
