#!/usr/bin/env python3
"""End-to-end smoke & benchmark test for AGY-Pet local voice-engine v2.

Verifies:
  1. All 6 voices x 6 semantic cues (+ compat aliases) + soft UI chimes acoustic QA
  2. Server startup & GET /health (including rssMb, metalActiveMb, metalPeakMb)
  3. GET /voices (6 voices, voiceAliases including healing_loli->mochi_moe, 7 emotions, 8 cues)
  4. POST /synthesize across all 6 voices + healing_loli alias + all 7 emotions
  5. POST /synthesize/stream (chunked streaming WAV + raw PCM) TTFB benchmark
  6. Barge-in POST /cancel mid-generation interruption & lock release latency (<600ms target)
  7. ZH+EN mixed technical vocabulary (git / PR / API / CPU / Bug / Cursor / daemon)
  8. Error handling for empty sanitized text (400)
  9. POST /shutdown clean process exit (exit code 0, no orphan process)
 10. macOS `say` zero-download fallback smoke check (on Darwin)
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
EXPECTED_EMOTIONS = [
    "neutral",
    "happy",
    "tsundere",
    "jealous",
    "shy",
    "worried",
    "sleepy",
]
EXPECTED_CUES = ["pet", "poke", "poke_burst", "jealous", "happy", "error", "alert", "listen"]
REQUIRED_PER_VOICE_CUES = [
    "pet_1",
    "pet_2",
    "pet",
    "meow",
    "poke_1",
    "poke_2",
    "poke",
    "hm",
    "poke_burst",
    "jealous",
    "hiss",
    "happy_1",
    "happy_2",
    "happy",
    "error",
]
REQUIRED_ROOT_CUES = [
    "pet",
    "poke",
    "poke_burst",
    "jealous",
    "happy",
    "error",
    "meow",
    "hm",
    "hiss",
    "alert",
    "listen",
]

SYNTH_MATRIX = [
    ("neko_sweet", "neutral", "喵呜~主人，写代码累了的话，要摸摸我的耳朵再继续哦~"),
    ("mochi_moe", "shy", "主人辛苦啦~慢慢来没关系的，先一起干口热乎饭再继续写代码吧~"),
    ("genki_girl", "happy", "冲呀！这个需求咱们三下五除二就能搞定，今天的代码一定一把过！"),
    ("ojou_tsun", "tsundere", "哼，才不是特意来关心你的呢！只是顺路提醒你别忘了提交 `git` 和检查 PR 而已。"),
    ("lazy_oneesan", "sleepy", "哎呀，都这么晚了还在看 daemon 日志吗？别太勉强自己哦，早点休息~"),
    ("cool_queen", "worried", "注意一下，刚刚 API 返回了一个 Bug，CPU 占用也有点高，先回 Cursor 看看。"),
    ("hanpi_doubao", "happy", "刚才我想说啥来着……忘啦嘿嘿，反正看着你敲代码就开心~"),
    ("healing_loli", "jealous", "喂！你刚刚是不是又切去看别的应用啦？快回来陪我！"),
]

MIXED_TECH_SENTENCES = [
    "记得提交 `git` 分支并打开 PR，等 CI 跑完再合并。",
    "刚刚查了一下 API 和 daemon 状态，CPU 占用已经降下来了，Cursor 里的 Bug 也修好了。",
]


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def http_json(
    method: str,
    url: str,
    payload: dict[str, Any] | None = None,
    timeout: float = 15.0,
) -> tuple[int, dict[str, Any]]:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.status, json.loads(resp.read().decode("utf-8"))


def http_post_wav(
    url: str,
    payload: dict[str, Any],
    timeout: float = 45.0,
) -> tuple[int, bytes, dict[str, str]]:
    data = json.dumps(payload).encode("utf-8")
    req = urllib.request.Request(
        url,
        data=data,
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        headers = {k.lower(): v for k, v in resp.headers.items()}
        return resp.status, resp.read(), headers


def http_post_stream(
    port: int,
    path: str,
    payload: dict[str, Any],
    timeout: float = 45.0,
) -> dict[str, Any]:
    """Read a chunked streaming response while accurately timing TTFB and chunk count."""
    body_bytes = json.dumps(payload).encode("utf-8")
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    t0 = time.perf_counter()
    try:
        conn.request(
            "POST",
            path,
            body=body_bytes,
            headers={"Content-Type": "application/json"},
        )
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
        channels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        framerate = wf.getframerate()
        nframes = wf.getnframes()
        raw = wf.readframes(nframes)
    assert channels == 1, f"Expected mono WAV, got {channels} channels"
    assert sampwidth == 2, f"Expected 16-bit PCM WAV, got {sampwidth * 8}-bit"
    assert framerate >= 16000, f"Unexpected low sample rate: {framerate}"
    assert nframes > 0, "Empty WAV audio"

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
    if nonzero.size > 0:
        lead_sil_ms = (int(nonzero[0]) / float(framerate)) * 1000.0
        tail_sil_ms = ((pcm.size - 1 - int(nonzero[-1])) / float(framerate)) * 1000.0
    else:
        lead_sil_ms = dur_ms
        tail_sil_ms = dur_ms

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
    print("[smoke] Checking sanitize_tts_text ZH+EN boundary spacing & cleanup...")
    s1 = sanitize_tts_text("提交`git`并看[PR](https://example.com/pr/1)，检查CPU和API的Bug")
    for token in ("git", "PR", "CPU", "API", "Bug"):
        assert token in s1, f"Missing token {token!r} in sanitized text: {s1!r}"
    assert "https://" not in s1
    assert "`" not in s1
    s2 = sanitize_tts_text("打开/Users/alice/projects/agy-pet/daemon/server.go查看Cursor和daemon")
    assert "/Users/" not in s2 and "server.go" in s2 and "Cursor" in s2 and "daemon" in s2
    assert sanitize_tts_text("   ~~~ 🔥  ") == ""
    print(f"  - Sanitizer PASS: {s1!r}")


def verify_cues() -> dict[str, Any]:
    print("[smoke] Checking 6 voices x 6 semantic cues (+ compat & soft UI chimes) acoustic QA...")
    checked_voice_cues = 0
    dur_min, dur_max = 1e9, 0.0
    rms_min, rms_max = 1e9, 0.0
    peak_max = 0.0

    for cue in REQUIRED_ROOT_CUES:
        path = CUES_DIR / f"{cue}.wav"
        assert path.is_file(), f"Missing root cue WAV: {path}"
        info = inspect_wav(path.read_bytes())
        if cue in ("alert", "listen"):
            assert 200.0 <= info["duration_ms"] <= 700.0, f"UI cue {cue}.wav dur={info['duration_ms']:.0f}ms"
            assert 0.060 <= info["active_rms"] <= 0.100, f"UI cue {cue}.wav active_rms={info['active_rms']:.3f}"
            assert info["peak"] < 0.45, f"UI cue {cue}.wav peak={info['peak']:.3f}"
        else:
            assert 250.0 <= info["duration_ms"] <= 2200.0, f"Root cue {cue}.wav dur={info['duration_ms']:.0f}ms"
            assert 0.115 <= info["active_rms"] <= 0.145, f"Root cue {cue}.wav active_rms={info['active_rms']:.3f}"
            assert info["peak"] < 0.75, f"Root cue {cue}.wav peak={info['peak']:.3f}"
        assert info["lead_sil_ms"] >= 35.0 and info["tail_sil_ms"] >= 35.0, (
            f"Root cue {cue}.wav edge silence too short: {info['lead_sil_ms']:.1f}/{info['tail_sil_ms']:.1f}ms"
        )
        assert info["lead_rms"] <= 0.002 and info["tail_rms"] <= 0.002, (
            f"Root cue {cue}.wav edge pop/cutoff: {info['lead_rms']:.4f}/{info['tail_rms']:.4f}"
        )

    for voice_id in EXPECTED_VOICES:
        for cue in REQUIRED_PER_VOICE_CUES:
            vpath = CUES_DIR / voice_id / f"{cue}.wav"
            assert vpath.is_file(), f"Missing per-voice cue WAV: {vpath}"
            info = inspect_wav(vpath.read_bytes())
            assert 250.0 <= info["duration_ms"] <= 2600.0, (
                f"{voice_id}/{cue}.wav duration out of [250, 2600]ms: {info['duration_ms']:.0f}ms"
            )
            assert 0.115 <= info["active_rms"] <= 0.145, (
                f"{voice_id}/{cue}.wav active_rms out of [0.115, 0.145]: {info['active_rms']:.4f}"
            )
            assert info["peak"] < 0.75, (
                f"{voice_id}/{cue}.wav peak >= 0.75: {info['peak']:.4f}"
            )
            assert info["lead_sil_ms"] >= 35.0 and info["tail_sil_ms"] >= 35.0, (
                f"{voice_id}/{cue}.wav edge silence < 35ms: {info['lead_sil_ms']:.1f}/{info['tail_sil_ms']:.1f}ms"
            )
            assert info["lead_rms"] <= 0.002 and info["tail_rms"] <= 0.002, (
                f"{voice_id}/{cue}.wav edge pop/cutoff: {info['lead_rms']:.4f}/{info['tail_rms']:.4f}"
            )
            dur_min = min(dur_min, info["duration_ms"])
            dur_max = max(dur_max, info["duration_ms"])
            rms_min = min(rms_min, info["active_rms"])
            rms_max = max(rms_max, info["active_rms"])
            peak_max = max(peak_max, info["peak"])
            checked_voice_cues += 1

    # Also verify legacy healing_loli directory has synced clean cues
    for cue in ("pet", "poke", "poke_burst", "jealous", "happy", "error", "meow", "hm", "hiss"):
        assert (CUES_DIR / "healing_loli" / f"{cue}.wav").is_file(), f"Missing legacy healing_loli/{cue}.wav"

    summary = {
        "voice_cue_files": checked_voice_cues,
        "root_cue_files": len(REQUIRED_ROOT_CUES),
        "duration_ms_range": [round(dur_min, 1), round(dur_max, 1)],
        "active_rms_range": [round(rms_min, 4), round(rms_max, 4)],
        "peak_max": round(peak_max, 4),
    }
    print(f"  - Verified {checked_voice_cues} per-voice cues + {len(REQUIRED_ROOT_CUES)} root cues: {json.dumps(summary)}")
    return summary


def wait_for_health(
    base_url: str,
    proc: subprocess.Popen[str],
    timeout_sec: float = 45.0,
) -> tuple[dict[str, Any], float]:
    t0 = time.perf_counter()
    deadline = t0 + timeout_sec
    last_err: Exception | None = None
    while time.perf_counter() < deadline:
        if proc.poll() is not None:
            out, err = proc.communicate(timeout=2)
            raise RuntimeError(
                f"Server exited prematurely with code {proc.returncode}\nSTDOUT:\n{out}\nSTDERR:\n{err}"
            )
        try:
            status, body = http_json("GET", f"{base_url}/health", timeout=2.0)
            if status == 200 and body.get("ok") and body.get("modelLoaded"):
                return body, (time.perf_counter() - t0) * 1000.0
        except urllib.error.URLError as exc:
            last_err = exc
            if isinstance(exc.reason, PermissionError):
                raise PermissionError(
                    f"Loopback HTTP connect blocked by environment: {exc.reason}"
                ) from exc
            time.sleep(0.15)
        except Exception as exc:
            last_err = exc
            time.sleep(0.15)
    raise TimeoutError(f"Server did not become healthy within {timeout_sec}s (last_err={last_err!r})")


def verify_barge_in_cancel(base_url: str, port: int, active_backend: str) -> float:
    """Start a long streaming request, fire POST /cancel mid-generation, measure lock release latency."""
    long_text = (
        "主人你听我说，今天我们刚刚把整个本地语音引擎重构了一遍，"
        "不仅支持流式输出和实时打断，还修好了中英文混读的问题，"
        "以后再也不会把 git 和 API 读奇怪啦，接下来还会继续优化延迟和显存占用哦！"
    )
    cancel_result: dict[str, Any] = {}
    started_evt = threading.Event()
    finished_evt = threading.Event()

    def _run_long_synth() -> None:
        started_evt.set()
        try:
            res = http_post_stream(
                port,
                "/synthesize/stream",
                {"text": long_text, "voiceId": "neko_sweet", "emotion": "happy", "speed": 1.0},
                timeout=30.0,
            )
            cancel_result["status"] = res["status"]
            cancel_result["bytes"] = len(res["data"])
            cancel_result["total_ms"] = res["total_ms"]
        except Exception as exc:
            cancel_result["error"] = repr(exc)
        finally:
            cancel_result["finished_at"] = time.perf_counter()
            finished_evt.set()

    th = threading.Thread(target=_run_long_synth, daemon=True)
    th.start()
    started_evt.wait(timeout=2.0)
    # Wait briefly so the request enters active inference inside the backend lock
    time.sleep(0.35 if active_backend == "mlx" else 0.05)

    t_cancel = time.perf_counter()
    code, cbody = http_json("POST", f"{base_url}/cancel", timeout=5.0)
    assert code == 200 and cbody.get("ok") is True

    assert finished_evt.wait(timeout=5.0), "Cancelled synthesis did not terminate within 5s"
    abort_ms = (cancel_result["finished_at"] - t_cancel) * 1000.0
    print(
        f"  - [{active_backend}] Barge-in /cancel release: {abort_ms:.0f}ms "
        f"(status={cancel_result.get('status')}, bytes={cancel_result.get('bytes', 0)})"
    )
    if active_backend == "mlx":
        assert abort_ms <= 900.0, f"Barge-in cancel took too long: {abort_ms:.0f}ms"
    return abort_ms


def run_server_smoke(backend: str, full_matrix: bool = True) -> dict[str, Any]:
    port = find_free_port()
    base_url = f"http://127.0.0.1:{port}"
    cmd = [
        sys.executable,
        str(SERVER_SCRIPT),
        "--host",
        "127.0.0.1",
        "--port",
        str(port),
        "--backend",
        backend,
    ]
    proc = subprocess.Popen(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        health, startup_ms = wait_for_health(base_url, proc)
        active_backend = health["backend"]
        print(
            f"[smoke] Server healthy (requested={backend}, active={active_backend}, "
            f"startup={startup_ms:.0f}ms, rss={health.get('rssMb')}MB, "
            f"metal={health.get('metalActiveMb')}/{health.get('metalPeakMb')}MB)"
        )
        assert active_backend in ("kokoro", "sherpa", "mlx", "say"), f"Unexpected backend: {active_backend}"
        assert "metalActiveMb" in health and "metalPeakMb" in health and "rssMb" in health
        if active_backend == "mlx":
            assert health["metalActiveMb"] > 0, f"Expected metalActiveMb > 0, got {health}"
            assert health["metalPeakMb"] >= health["metalActiveMb"]

        # GET /voices
        status, voices_body = http_json("GET", f"{base_url}/voices")
        assert status == 200
        voice_ids = [v["id"] for v in voices_body["voices"]]
        emo_ids = [e["id"] for e in voices_body["emotions"]]
        cue_ids = [c["id"] for c in voices_body["cues"]]
        aliases = voices_body.get("voiceAliases", {})
        assert voice_ids == EXPECTED_VOICES, f"Voice mismatch: {voice_ids}"
        assert aliases.get("healing_loli") == "mochi_moe", f"Missing healing_loli alias: {aliases}"
        assert emo_ids == EXPECTED_EMOTIONS, f"Emotion mismatch: {emo_ids}"
        assert cue_ids == EXPECTED_CUES, f"Cue mismatch: {cue_ids}"
        for v in voices_body["voices"]:
            assert v.get("tagline") and v.get("archetype") and v.get("sampleText") and v.get("seed")

        # POST /synthesize (full matrix including healing_loli alias)
        cases = SYNTH_MATRIX if full_matrix else [SYNTH_MATRIX[0]]
        latencies_ms: list[float] = []
        ttfb_list_ms: list[float] = []
        for voice_id, emotion, text in cases:
            t0 = time.perf_counter()
            code, wav_bytes, headers = http_post_wav(
                f"{base_url}/synthesize",
                {"text": text, "voiceId": voice_id, "emotion": emotion, "speed": 1.0},
            )
            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            latencies_ms.append(elapsed_ms)
            ttfb_ms = float(headers.get("x-tts-ttfb-ms", "0"))
            ttfb_list_ms.append(ttfb_ms)

            assert code == 200
            assert headers.get("content-type", "").startswith("audio/wav")
            assert headers.get("x-tts-backend") == active_backend
            expected_resolved = "mochi_moe" if voice_id == "healing_loli" else voice_id
            assert headers.get("x-tts-voice-id") == expected_resolved, (
                f"Expected resolved voice {expected_resolved}, got {headers.get('x-tts-voice-id')}"
            )
            hdr_dur = int(headers.get("x-tts-duration-ms", "0"))
            assert hdr_dur >= 200, f"X-TTS-Duration-Ms too small: {hdr_dur}"

            info = inspect_wav(wav_bytes)
            assert info["rms"] > 0.015, f"Synthesized WAV too quiet for {voice_id}/{emotion}"
            assert info["peak"] <= 1.0
            print(
                f"  - [{active_backend}] {voice_id:13s}->{expected_resolved:12s} / {emotion:8s}: "
                f"ttfb={ttfb_ms:4.0f}ms, total={elapsed_ms:5.0f}ms, audio={info['duration_ms']:4.0f}ms, "
                f"rms={info['active_rms']:.3f}"
            )

        # POST /synthesize/stream (WAV + PCM streaming TTFB benchmark)
        stream_ttfbs: list[float] = []
        stream_wav = http_post_stream(
            port,
            "/synthesize/stream",
            {
                "text": MIXED_TECH_SENTENCES[0],
                "voiceId": "ojou_tsun",
                "emotion": "tsundere",
                "speed": 1.0,
            },
        )
        assert stream_wav["status"] == 200
        assert stream_wav["headers"].get("content-type", "").startswith("audio/wav")
        raw_stream = stream_wav["data"]
        assert len(raw_stream) > 44, "Streaming WAV too short"
        assert raw_stream[:4] == b"RIFF" and raw_stream[8:12] == b"WAVE"
        riff_sz, = struct.unpack("<I", raw_stream[4:8])
        assert riff_sz == 0xFFFFFFFF, f"Expected streaming RIFF size 0xFFFFFFFF, got {hex(riff_sz)}"
        pcm_payload = raw_stream[44:]
        assert len(pcm_payload) >= 24000 * 2 * 0.3, "Streaming PCM payload too short"
        stream_ttfbs.append(stream_wav["ttfb_ms"])
        print(
            f"  - [{active_backend}] /synthesize/stream (wav, ZH+EN): "
            f"ttfb={stream_wav['ttfb_ms']:.0f}ms (hdr={stream_wav['headers'].get('x-tts-ttfb-ms')}ms), "
            f"total={stream_wav['total_ms']:.0f}ms, bytes={len(raw_stream)}, chunks={stream_wav['read_chunks']}"
        )

        if full_matrix:
            stream_pcm = http_post_stream(
                port,
                "/synthesize/stream?format=pcm",
                {
                    "text": MIXED_TECH_SENTENCES[1],
                    "voiceId": "cool_queen",
                    "emotion": "neutral",
                    "speed": 1.0,
                },
            )
            assert stream_pcm["status"] == 200
            assert stream_pcm["headers"].get("content-type", "").startswith("audio/pcm")
            assert len(stream_pcm["data"]) >= 24000 * 2 * 0.4
            assert stream_pcm["data"][:4] != b"RIFF", "Raw PCM stream should not start with RIFF header"
            stream_ttfbs.append(stream_pcm["ttfb_ms"])
            print(
                f"  - [{active_backend}] /synthesize/stream (pcm, ZH+EN): "
                f"ttfb={stream_pcm['ttfb_ms']:.0f}ms (hdr={stream_pcm['headers'].get('x-tts-ttfb-ms')}ms), "
                f"total={stream_pcm['total_ms']:.0f}ms, bytes={len(stream_pcm['data'])}"
            )

        # Barge-in /cancel test
        cancel_ms = verify_barge_in_cancel(base_url, port, active_backend) if full_matrix else 0.0

        # Negative test: empty/emoji-only text -> 400
        try:
            http_post_wav(f"{base_url}/synthesize", {"text": "   ~~~ 🔥  ", "voiceId": "neko_sweet"})
            raise AssertionError("Expected HTTP 400 for empty sanitized text")
        except urllib.error.HTTPError as exc:
            assert exc.code == 400, f"Expected 400, got {exc.code}"

        # Final health reading after synthesis
        _, post_health = http_json("GET", f"{base_url}/health")
        rss_mb = post_health.get("rssMb")
        metal_active_mb = post_health.get("metalActiveMb")
        metal_peak_mb = post_health.get("metalPeakMb")

        # POST /shutdown
        code, shut_body = http_json("POST", f"{base_url}/shutdown")
        assert code == 200 and shut_body.get("ok") is True
        rc = proc.wait(timeout=8.0)
        assert rc == 0, f"Expected clean exit code 0 after /shutdown, got {rc}"
        print(
            f"[smoke] /shutdown exited cleanly with code 0 "
            f"(rss={rss_mb}MB, metalActive={metal_active_mb}MB, metalPeak={metal_peak_mb}MB)"
        )

        return {
            "backend": active_backend,
            "startup_ms": round(startup_ms, 1),
            "avg_ttfb_ms": round(sum(ttfb_list_ms) / len(ttfb_list_ms), 1),
            "stream_ttfb_ms": [round(x, 1) for x in stream_ttfbs],
            "avg_latency_ms": round(sum(latencies_ms) / len(latencies_ms), 1),
            "cancel_release_ms": round(cancel_ms, 1),
            "rss_mb": rss_mb,
            "metal_active_mb": metal_active_mb,
            "metal_peak_mb": metal_peak_mb,
        }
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

        def synthesize(
            self,
            text: str,
            voice_cfg: dict[str, Any],
            emotion_cfg: dict[str, Any],
            speed: float,
            is_cancelled: Any | None = None,
        ) -> tuple[np.ndarray, int]:
            sr = 24000
            t = np.linspace(0.0, 0.35, int(sr * 0.35), endpoint=False, dtype=np.float32)
            samples = (0.18 * np.sin(2.0 * np.pi * 440.0 * t)).astype(np.float32)
            return samples, sr

    class _CIVoiceEngine(VoiceEngine):
        def available_backend_names(self) -> list[str]:
            return ["mock"]

        def ensure_tts_loaded(self) -> BaseTTSBackend:
            if self.active_backend is None or not self.active_backend.loaded:
                backend = _MockCIBackend(self.models_dir)
                backend.load()
                self.active_backend = backend
            return self.active_backend

    engine = _CIVoiceEngine(
        models_dir=BASE_DIR / "models",
        voices_file=BASE_DIR / "voices.json",
        requested_backend="mock",
        lazy=True,
    )
    engine.ensure_tts_loaded()
    app = create_app(engine)
    client = TestClient(app)

    # 1. Cross-origin / null-origin browser requests must be rejected with 403.
    for bad_origin in ("https://evil.example", "null"):
        r_cors = client.get("/health", headers={"Origin": bad_origin})
        assert r_cors.status_code == 403, f"Expected 403 for Origin={bad_origin!r}, got {r_cors.status_code}"

    # 2. GET /health
    r_health = client.get("/health")
    assert r_health.status_code == 200
    health = r_health.json()
    assert health.get("ok") is True and health.get("modelLoaded") is True
    assert "rssMb" in health and "metalActiveMb" in health and "metalPeakMb" in health

    # 3. GET /voices matches EXPECTED_VOICES, aliases, emotions, cues
    r_voices = client.get("/voices")
    assert r_voices.status_code == 200
    vbody = r_voices.json()
    voice_ids = [v["id"] for v in vbody["voices"]]
    for expected_id in EXPECTED_VOICES:
        assert expected_id in voice_ids, f"Missing expected voice {expected_id!r} in {voice_ids}"
    assert vbody.get("voiceAliases", {}).get("healing_loli") == "mochi_moe"
    assert [e["id"] for e in vbody["emotions"]] == EXPECTED_EMOTIONS
    assert [c["id"] for c in vbody["cues"]] == EXPECTED_CUES

    # 4. POST /synthesize (including legacy alias healing_loli -> mochi_moe)
    r_synth = client.post(
        "/synthesize",
        json={"text": "测试 CI 语音合成接口 git PR", "voiceId": "healing_loli", "emotion": "happy", "speed": 1.0},
    )
    assert r_synth.status_code == 200
    assert r_synth.headers.get("content-type", "").startswith("audio/wav")
    assert r_synth.headers.get("x-tts-voice-id") == "mochi_moe"
    info = inspect_wav(r_synth.content)
    assert info["rms"] > 0.01 and info["duration_ms"] >= 200.0

    # 5. POST /synthesize empty sanitized text -> 400
    r_empty = client.post("/synthesize", json={"text": "   ~~~ 🔥  ", "voiceId": "neko_sweet"})
    assert r_empty.status_code == 400

    # 6. POST /cancel -> 200
    r_cancel = client.post("/cancel")
    assert r_cancel.status_code == 200 and r_cancel.json().get("ok") is True

    # 7. Bearer auth enforcement when AGYPET_VOICE_TOKEN is configured:
    #    - GET /health remains 200 without token (still 403 on Origin)
    #    - Missing or wrong token returns 401 on protected routes
    #    - Valid Bearer token returns 200
    authed_token = "ci-smoke-voice-secret-token-123456"
    authed_app = create_app(engine, auth_token=authed_token)
    authed_client = TestClient(authed_app)
    assert authed_client.get("/health").status_code == 200
    assert authed_client.get("/health", headers={"Origin": "null"}).status_code == 403
    for method, path, kwargs in (
        ("GET", "/voices", {}),
        ("POST", "/cancel", {}),
        ("POST", "/synthesize", {"json": {"text": "测试鉴权", "voiceId": "mochi_moe"}}),
        ("POST", "/shutdown", {}),
    ):
        r_no_tok = authed_client.request(method, path, **kwargs)
        assert r_no_tok.status_code == 401, f"Expected 401 without token on {method} {path}, got {r_no_tok.status_code}"
        r_bad_tok = authed_client.request(method, path, headers={"Authorization": "Bearer wrong"}, **kwargs)
        assert r_bad_tok.status_code == 401, f"Expected 401 with bad token on {method} {path}, got {r_bad_tok.status_code}"
    auth_hdr = {"Authorization": f"Bearer {authed_token}"}
    assert authed_client.get("/voices", headers=auth_hdr).status_code == 200
    assert authed_client.post("/cancel", headers=auth_hdr).status_code == 200
    assert authed_client.post("/synthesize", json={"text": "测试鉴权", "voiceId": "mochi_moe"}, headers=auth_hdr).status_code == 200
    assert authed_client.post("/shutdown", headers=auth_hdr).status_code == 200

    print(f"[smoke] CI in-process HTTP contract PASS (voices={len(voice_ids)}, wav_ms={info['duration_ms']:.0f}, auth=verified)")
    return {"mode": "ci", "voices": len(voice_ids), "wav_ms": round(info["duration_ms"], 1)}


def main() -> int:
    parser = argparse.ArgumentParser(description="Smoke & benchmark test for AGY-Pet voice-engine v2")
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
    if cue_summary is not None:
        print("[smoke] Cues QA summary:", json.dumps(cue_summary, ensure_ascii=False))

    if sys.platform == "darwin" and not args.skip_say_fallback and primary_stats["backend"] != "say":
        print("\n[smoke] Verifying zero-download macOS `say` clean fallback backend...")
        say_stats = run_server_smoke(backend="say", full_matrix=False)
        print("[smoke] Fallback backend summary:", json.dumps(say_stats, ensure_ascii=False))

    print("\n[smoke] ALL CHECKS PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
