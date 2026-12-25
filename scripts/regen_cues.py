#!/usr/bin/env python3
"""Batch regenerate all 6 voices x 6 semantic cues + soft UI chimes with automated acoustic QA.

Usage:
  voice-engine/.venv/bin/python scripts/regen_cues.py
  voice-engine/.venv/bin/python scripts/regen_cues.py --voices neko_sweet,mochi_moe
  voice-engine/.venv/bin/python scripts/regen_cues.py --qa-only
"""

from __future__ import annotations

import argparse
import json
import shutil
import sys
import time
import wave
from pathlib import Path
from typing import Any

import numpy as np

REPO_ROOT = Path(__file__).resolve().parent.parent
VOICE_ENGINE_DIR = REPO_ROOT / "voice-engine"
VOICES_FILE = VOICE_ENGINE_DIR / "voices.json"
MODELS_DIR = VOICE_ENGINE_DIR / "models"
CUES_DIR = VOICE_ENGINE_DIR / "cues"
SAMPLE_RATE = 24000

if str(VOICE_ENGINE_DIR) not in sys.path:
    sys.path.insert(0, str(VOICE_ENGINE_DIR))

from server import (  # noqa: E402
    MLX_STREAMING_INTERVAL_SEC,
    _clear_mlx_cache,
    apply_voice_character_dsp,
    build_voice_design_instruct,
    resolve_mlx_sampling,
)

# 6 voices x 6 semantic slots (9 unique takes per voice + compatibility copies).
# Every line is semantically pure: jealous NEVER says "别戳啦", ojou happy is genuinely pleased,
# error is short & natural without long yawns, and every voice stays 100% in character.
CUE_SCRIPTS: dict[str, dict[str, tuple[str, str]]] = {
    "neko_sweet": {
        "pet_1": ("喵呜~", "shy"),
        "pet_2": ("呼噜，好舒服~", "happy"),
        "poke_1": ("干嘛呀喵？", "shy"),
        "poke_2": ("嗯？叫我吗？", "neutral"),
        "poke_burst": ("别戳啦！", "jealous"),
        "jealous": ("哼，切回来！", "jealous"),
        "happy_1": ("好耶，太棒啦！", "happy"),
        "happy_2": ("搞定啦喵！", "happy"),
        "error": ("呜哇，出错啦。", "worried"),
    },
    "mochi_moe": {
        "pet_1": ("呜咪~", "shy"),
        "pet_2": ("嘿嘿，好舒服~", "happy"),
        "poke_1": ("嗯？找我呀？", "neutral"),
        "poke_2": ("干嘛呀？", "shy"),
        "poke_burst": ("别戳啦，晕乎啦！", "jealous"),
        "jealous": ("哼，不理你啦！", "jealous"),
        "happy_1": ("好耶，加餐啦！", "happy"),
        "happy_2": ("太棒啦！", "happy"),
        "error": ("哎呀，卡住啦。", "worried"),
    },
    "genki_girl": {
        "pet_1": ("嘿嘿！", "happy"),
        "pet_2": ("哇哦，贴贴！", "happy"),
        "poke_1": ("干嘛呀！", "neutral"),
        "poke_2": ("嗯？有事吗！", "neutral"),
        "poke_burst": ("够了哦，别戳啦！", "jealous"),
        "jealous": ("喂，看我呀！", "jealous"),
        "happy_1": ("耶，漂亮！", "happy"),
        "happy_2": ("稳了，一把过！", "happy"),
        "error": ("哎呀，翻车啦！", "worried"),
    },
    "ojou_tsun": {
        "pet_1": ("真是的~", "shy"),
        "pet_2": ("下不为例哦。", "tsundere"),
        "poke_1": ("干嘛呀？", "tsundere"),
        "poke_2": ("有事快说。", "tsundere"),
        "poke_burst": ("够了哦，放手！", "jealous"),
        "jealous": ("哼，切回去！", "jealous"),
        "happy_1": ("太好了呢！", "happy"),
        "happy_2": ("干得漂亮！", "happy"),
        "error": ("唔，报错了。", "worried"),
    },
    "lazy_oneesan": {
        "pet_1": ("嗯哼，乖~", "happy"),
        "pet_2": ("呵呵，真粘人~", "shy"),
        "poke_1": ("嗯？怎么了？", "neutral"),
        "poke_2": ("叫我呀？", "neutral"),
        "poke_burst": ("好啦，别闹了。", "tsundere"),
        "jealous": ("嗯？看谁呢？", "jealous"),
        "happy_1": ("不错哦，真棒~", "happy"),
        "happy_2": ("搞定咯，辛苦啦~", "happy"),
        "error": ("哎呀，出状况了。", "worried"),
    },
    "cool_queen": {
        "pet_1": ("嗯，准了。", "neutral"),
        "pet_2": ("胆子不小。", "tsundere"),
        "poke_1": ("何事？", "neutral"),
        "poke_2": ("嗯？", "neutral"),
        "poke_burst": ("放肆，够了。", "jealous"),
        "jealous": ("盯，切回来。", "jealous"),
        "happy_1": ("做得很好。", "happy"),
        "happy_2": ("嗯，很出色。", "happy"),
        "error": ("啧，有异常。", "worried"),
    },
    "hanpi_doubao": {
        "pet_1": ("嘿嘿嘿~", "happy"),
        "pet_2": ("哦嚯好暖~", "shy"),
        "poke_1": ("阿巴？", "neutral"),
        "poke_2": ("干啥嘞？", "shy"),
        "poke_burst": ("嗷，戳晕啦！", "jealous"),
        "jealous": ("羞羞羞！", "jealous"),
        "happy_1": ("哔哔哔~", "happy"),
        "happy_2": ("哦嚯好耶！", "happy"),
        "error": ("哎呀歪啦。", "worried"),
    },
    "nailong_goof": {
        "pet_1": ("嘿嘿，好舒服呀~", "happy"),
        "pet_2": ("哇，摸头给糖吃吗？", "shy"),
        "poke_1": ("咦？叫我吗？", "neutral"),
        "poke_2": ("干嘛戳我肚皮呀？", "shy"),
        "poke_burst": ("哇哇，别戳啦痒痒！", "jealous"),
        "jealous": ("哼，快回来陪我玩！", "jealous"),
        "happy_1": ("哇哦，太好吃啦！", "happy"),
        "happy_2": ("好耶，搞定啦！", "happy"),
        "error": ("哎呀，出小状况啦。", "worried"),
    },
    "shinchan_classic": {
        "pet_1": ("哦嚯嚯，真舒服~", "happy"),
        "pet_2": ("嘿嘿，再摸一下嘛~", "shy"),
        "poke_1": ("干嘛啦？", "neutral"),
        "poke_2": ("大姐姐找我吗？", "shy"),
        "poke_burst": ("哎哟，别戳啦！", "jealous"),
        "jealous": ("哼，不许看别人哦！", "jealous"),
        "happy_1": ("动感超人，耶！", "happy"),
        "happy_2": ("好耶，太棒啦！", "happy"),
        "error": ("啊嘞，搞砸啦。", "worried"),
    },
    "claw_bro": {
        "pet_1": ("嘿嘿，壳摸亮啦！", "happy"),
        "pet_2": ("再搓两下，满血！", "shy"),
        "poke_1": ("哎哟，别戳壳！", "neutral"),
        "poke_2": ("干嘛，派活吗？", "neutral"),
        "poke_burst": ("再戳我夹鼠标啦！", "jealous"),
        "jealous": ("喂，养我这只虾呀！", "jealous"),
        "happy_1": ("权限拉满，全绿！", "happy"),
        "happy_2": ("稳，一把搞定！", "happy"),
        "error": ("手滑删C盘了，别骂！", "worried"),
    },
    "capy_zen": {
        "pet_1": ("笃，功德加一。", "happy"),
        "pet_2": ("善哉，手感挺好。", "shy"),
        "poke_1": ("施主，莫急。", "neutral"),
        "poke_2": ("嗯，在听呢。", "neutral"),
        "poke_burst": ("心静，手便不抖。", "tsundere"),
        "jealous": ("缘起缘灭，随缘切。", "jealous"),
        "happy_1": ("功德圆满，生产平安。", "happy"),
        "happy_2": ("阿弥陀佛，全绿了。", "happy"),
        "error": ("施主莫慌，重启吧。", "worried"),
    },
    "rtx_boss": {
        "pet_1": ("不错，状态很稳。", "happy"),
        "pet_2": ("有眼光，继续保持。", "happy"),
        "poke_1": ("嗯？有新任务？", "neutral"),
        "poke_2": ("讲重点，我在听。", "tsundere"),
        "poke_burst": ("冷静点，别乱戳！", "jealous"),
        "jealous": ("换别家？格局小了。", "jealous"),
        "happy_1": ("算力拉满，漂亮！", "happy"),
        "happy_2": ("大局已定，收工！", "happy"),
        "error": ("稳住，查一下报错。", "worried"),
    },
    "mac_8bit": {
        "pet_1": ("滴，好感内存加一。", "happy"),
        "pet_2": ("机身温度很舒服。", "shy"),
        "poke_1": ("请勿拍打显像管。", "neutral"),
        "poke_2": ("指令接收中。", "neutral"),
        "poke_burst": ("警告，外壳快散架了！", "jealous"),
        "jealous": ("四零四，找不到新欢。", "jealous"),
        "happy_1": ("滴，软盘编译通过！", "happy"),
        "happy_2": ("任务圆满写入！", "happy"),
        "error": ("警告，内存溢出啦！", "worried"),
    },
}

SLOT_COMPAT_COPIES: dict[str, list[str]] = {
    "pet_1": ["pet", "meow"],
    "poke_1": ["poke", "hm"],
    "jealous": ["hiss"],
    "happy_1": ["happy"],
}

ROOT_VOICE_COMPAT_FILES = [
    "pet.wav",
    "poke.wav",
    "poke_burst.wav",
    "jealous.wav",
    "happy.wav",
    "error.wav",
    "meow.wav",
    "hm.wav",
    "hiss.wav",
]

SLOT_SEED_OFFSETS: dict[str, int] = {
    "pet_1": 11,
    "pet_2": 23,
    "poke_1": 37,
    "poke_2": 53,
    "poke_burst": 71,
    "jealous": 89,
    "happy_1": 107,
    "happy_2": 127,
    "error": 149,
}

# Acoustic QA thresholds for speech cues
MIN_DUR_MS = 280.0
MAX_DUR_MS = 2600.0
TARGET_ACTIVE_RMS = 0.130
MIN_ACTIVE_RMS = 0.115
MAX_ACTIVE_RMS = 0.145
MAX_PEAK = 0.75
MIN_EDGE_SILENCE_MS = 35.0
LEAD_PAD_MS = 42.0
TAIL_PAD_MS = 48.0
FADE_MS = 12.0


def write_wav_mono16(path: Path, samples: np.ndarray, sample_rate: int = SAMPLE_RATE) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    mono = np.asarray(samples, dtype=np.float32)
    if mono.ndim > 1:
        mono = mono.mean(axis=-1)
    mono = np.nan_to_num(mono, nan=0.0, posinf=0.0, neginf=0.0)
    mono = np.clip(mono, -1.0, 1.0)
    pcm16 = (mono * 32767.0).astype("<i2")
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm16.tobytes())


def read_wav_mono(path: Path) -> tuple[np.ndarray, int]:
    with wave.open(str(path), "rb") as wf:
        sr = wf.getframerate()
        n = wf.getnframes()
        ch = wf.getnchannels()
        raw = wf.readframes(n)
    pcm = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
    if ch > 1:
        pcm = pcm.reshape(-1, ch).mean(axis=1)
    return pcm, sr


def process_cue_waveform(
    samples: np.ndarray,
    sample_rate: int = SAMPLE_RATE,
    target_active_rms: float = TARGET_ACTIVE_RMS,
    peak_ceiling: float = 0.71,
    lead_pad_ms: float = LEAD_PAD_MS,
    tail_pad_ms: float = TAIL_PAD_MS,
    fade_ms: float = FADE_MS,
) -> np.ndarray:
    """Trim silence, apply 12ms anti-pop fades, add 42/48ms buffer silence, normalize RMS & limit peak."""
    x = np.asarray(samples, dtype=np.float32)
    if x.ndim > 1:
        x = x.mean(axis=-1)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
    # Remove DC offset
    if x.size > 0:
        x = x - float(np.mean(x))

    peak = float(np.max(np.abs(x))) if x.size else 0.0
    if peak <= 1e-4:
        return np.zeros(int(sample_rate * 0.3), dtype=np.float32)

    # Detect voiced boundaries conservatively so soft consonants/tails are preserved intact
    thresh = max(peak * 0.016, 0.0045)
    active_idx = np.flatnonzero(np.abs(x) > thresh)
    if active_idx.size > 0:
        guard_pre = int(sample_rate * 0.008)
        guard_post = int(sample_rate * 0.014)
        start = max(0, int(active_idx[0]) - guard_pre)
        end = min(x.size, int(active_idx[-1]) + guard_post)
        core = x[start:end].copy()
    else:
        core = x.copy()

    # Smooth 12ms cosine fade-in/fade-out on the voiced core to prevent edge clicks/hard cutoffs
    fade_n = min(int(round(sample_rate * (fade_ms / 1000.0))), max(2, core.size // 4))
    if fade_n > 1:
        core[:fade_n] *= 0.5 * (1.0 - np.cos(np.linspace(0.0, np.pi, fade_n, dtype=np.float32)))
        core[-fade_n:] *= 0.5 * (1.0 + np.cos(np.linspace(0.0, np.pi, fade_n, dtype=np.float32)))

    # Iterative active-RMS normalization + smooth soft-knee peak limiting (< 0.75)
    for _ in range(3):
        voiced = core[np.abs(core) > 0.005]
        rms_src = voiced if voiced.size >= int(sample_rate * 0.04) else core
        cur_rms = float(np.sqrt(np.mean(rms_src * rms_src)) + 1e-8)
        core = core * (target_active_rms / cur_rms)

        knee = peak_ceiling * 0.84
        headroom = peak_ceiling - knee
        over = np.abs(core) > knee
        if np.any(over):
            mag = np.abs(core[over])
            limited = knee + headroom * np.tanh((mag - knee) / max(headroom, 1e-4))
            core[over] = np.sign(core[over]) * limited

    # Final safety clamp strictly below 0.75
    cur_peak = float(np.max(np.abs(core)))
    if cur_peak > peak_ceiling:
        core = core * (peak_ceiling / cur_peak)

    # Re-apply gentle 12ms fades on core after limiting so edges reach exact zero
    if fade_n > 1:
        core[:fade_n] *= 0.5 * (1.0 - np.cos(np.linspace(0.0, np.pi, fade_n, dtype=np.float32)))
        core[-fade_n:] *= 0.5 * (1.0 + np.cos(np.linspace(0.0, np.pi, fade_n, dtype=np.float32)))

    lead_zeros = np.zeros(int(round(sample_rate * (lead_pad_ms / 1000.0))), dtype=np.float32)
    tail_zeros = np.zeros(int(round(sample_rate * (tail_pad_ms / 1000.0))), dtype=np.float32)
    return np.concatenate([lead_zeros, core, tail_zeros]).astype(np.float32)


def measure_cue_qa(
    samples: np.ndarray,
    sample_rate: int = SAMPLE_RATE,
    is_ui_chime: bool = False,
) -> dict[str, Any]:
    """Compute acoustic QA metrics and check pass/fail against spec."""
    dur_ms = (samples.size / float(sample_rate)) * 1000.0 if sample_rate > 0 else 0.0
    peak = float(np.max(np.abs(samples))) if samples.size else 0.0
    active = samples[np.abs(samples) > 0.005]
    active_rms = float(np.sqrt(np.mean(active * active))) if active.size else 0.0
    voiced_ms = (active.size / float(sample_rate)) * 1000.0

    edge_n = max(1, int(sample_rate * 0.030))
    lead_rms = float(np.sqrt(np.mean(samples[:edge_n] ** 2))) if samples.size >= edge_n else 1.0
    tail_rms = float(np.sqrt(np.mean(samples[-edge_n:] ** 2))) if samples.size >= edge_n else 1.0

    # Measure actual leading & trailing silence duration (threshold 0.002)
    nonzero = np.flatnonzero(np.abs(samples) > 0.002)
    if nonzero.size > 0:
        lead_sil_ms = (int(nonzero[0]) / float(sample_rate)) * 1000.0
        tail_sil_ms = ((samples.size - 1 - int(nonzero[-1])) / float(sample_rate)) * 1000.0
    else:
        lead_sil_ms = dur_ms
        tail_sil_ms = dur_ms

    issues: list[str] = []
    if is_ui_chime:
        if not (200.0 <= dur_ms <= 700.0):
            issues.append(f"dur={dur_ms:.0f}ms")
        if not (0.060 <= active_rms <= 0.100):
            issues.append(f"rms={active_rms:.3f}")
        if peak >= 0.45:
            issues.append(f"peak={peak:.3f}")
    else:
        if not (MIN_DUR_MS <= dur_ms <= MAX_DUR_MS):
            issues.append(f"dur={dur_ms:.0f}ms")
        if not (MIN_ACTIVE_RMS <= active_rms <= MAX_ACTIVE_RMS):
            issues.append(f"rms={active_rms:.3f}")
        if peak >= MAX_PEAK:
            issues.append(f"peak={peak:.3f}")
        if voiced_ms < 100.0:
            issues.append(f"voiced={voiced_ms:.0f}ms")

    if lead_sil_ms < MIN_EDGE_SILENCE_MS:
        issues.append(f"leadSil={lead_sil_ms:.1f}ms")
    if tail_sil_ms < MIN_EDGE_SILENCE_MS:
        issues.append(f"tailSil={tail_sil_ms:.1f}ms")
    if lead_rms > 0.002:
        issues.append(f"leadPop={lead_rms:.4f}")
    if tail_rms > 0.002:
        issues.append(f"tailCut={tail_rms:.4f}")

    return {
        "duration_ms": round(dur_ms, 1),
        "voiced_ms": round(voiced_ms, 1),
        "active_rms": round(active_rms, 4),
        "peak": round(peak, 4),
        "lead_sil_ms": round(lead_sil_ms, 1),
        "tail_sil_ms": round(tail_sil_ms, 1),
        "passed": len(issues) == 0,
        "issues": issues,
    }


def _synth_soft_bell_note(
    freq_hz: float,
    dur_sec: float,
    sample_rate: int = SAMPLE_RATE,
    decay: float = 11.0,
) -> np.ndarray:
    """Warm skeuomorphic glass/marimba chime note with smooth envelope (never harsh)."""
    n = int(round(dur_sec * sample_rate))
    t = np.arange(n, dtype=np.float32) / float(sample_rate)
    # Soft fundamental + gentle warm overtones (no metallic upper harmonics)
    wave_sig = (
        1.00 * np.sin(2.0 * np.pi * freq_hz * t)
        + 0.24 * np.sin(2.0 * np.pi * (freq_hz * 2.0) * t) * np.exp(-t * decay * 1.6)
        + 0.06 * np.sin(2.0 * np.pi * (freq_hz * 3.0) * t) * np.exp(-t * decay * 2.4)
    )
    attack_n = max(1, int(sample_rate * 0.012))
    env = np.exp(-t * decay)
    env[:attack_n] *= 0.5 * (1.0 - np.cos(np.linspace(0.0, np.pi, attack_n, dtype=np.float32)))
    fade_out_n = min(int(sample_rate * 0.025), n // 3)
    if fade_out_n > 1:
        env[-fade_out_n:] *= 0.5 * (
            1.0 + np.cos(np.linspace(0.0, np.pi, fade_out_n, dtype=np.float32))
        )
    return (wave_sig * env).astype(np.float32)


def generate_ui_chimes() -> dict[str, dict[str, Any]]:
    """Synthesize gentle, crisp UI skeuomorphic sounds for alert.wav and listen.wav (Active RMS ~0.08)."""
    results: dict[str, dict[str, Any]] = {}

    # alert.wav: warm gentle two-note chime (E5 -> G#5) for approval/notification
    n1 = _synth_soft_bell_note(659.25, 0.20, decay=13.0)
    n2 = _synth_soft_bell_note(830.61, 0.26, decay=10.5)
    offset = int(SAMPLE_RATE * 0.105)
    alert_raw = np.zeros(offset + n2.size, dtype=np.float32)
    alert_raw[: n1.size] += n1 * 0.88
    alert_raw[offset : offset + n2.size] += n2 * 1.0
    alert_proc = process_cue_waveform(
        alert_raw,
        sample_rate=SAMPLE_RATE,
        target_active_rms=0.080,
        peak_ceiling=0.34,
        lead_pad_ms=42.0,
        tail_pad_ms=48.0,
        fade_ms=12.0,
    )
    write_wav_mono16(CUES_DIR / "alert.wav", alert_proc, SAMPLE_RATE)
    results["alert.wav"] = measure_cue_qa(alert_proc, SAMPLE_RATE, is_ui_chime=True)

    # listen.wav: crisp soft ascending marimba pop (C5 -> G5) for mic start
    m1 = _synth_soft_bell_note(523.25, 0.14, decay=18.0)
    m2 = _synth_soft_bell_note(783.99, 0.19, decay=14.0)
    m_off = int(SAMPLE_RATE * 0.072)
    listen_raw = np.zeros(m_off + m2.size, dtype=np.float32)
    listen_raw[: m1.size] += m1 * 0.85
    listen_raw[m_off : m_off + m2.size] += m2 * 1.0
    listen_proc = process_cue_waveform(
        listen_raw,
        sample_rate=SAMPLE_RATE,
        target_active_rms=0.080,
        peak_ceiling=0.34,
        lead_pad_ms=40.0,
        tail_pad_ms=46.0,
        fade_ms=12.0,
    )
    write_wav_mono16(CUES_DIR / "listen.wav", listen_proc, SAMPLE_RATE)
    results["listen.wav"] = measure_cue_qa(listen_proc, SAMPLE_RATE, is_ui_chime=True)

    return results


def _is_chopped_cue(samples: np.ndarray, sample_rate: int = SAMPLE_RATE) -> bool:
    """Detect cues previously hard-truncated near the legacy 1.04s ceiling mid-syllable."""
    if samples.size == 0 or sample_rate <= 0:
        return False
    dur_ms = (samples.size / float(sample_rate)) * 1000.0
    if not (1020.0 <= dur_ms <= 1065.0):
        return False
    i1 = max(0, samples.size - int(sample_rate * 0.22))
    i2 = max(i1 + 1, samples.size - int(sample_rate * 0.07))
    tail_rms = float(np.sqrt(np.mean(samples[i1:i2] ** 2)))
    full_rms = float(np.sqrt(np.mean(samples ** 2))) + 1e-8
    return tail_rms > full_rms * 0.65


def _generate_one_take(
    model: Any,
    text: str,
    instruct: str,
    seed: int,
    voice_cfg: dict[str, Any] | None = None,
    use_base_clone: bool = False,
    ref_audio_mx: Any = None,
    ref_text: str = "",
) -> tuple[np.ndarray, int]:
    import mlx.core as mx

    sampling = resolve_mlx_sampling(voice_cfg or {}, text)
    mx.random.seed(seed)
    chunks: list[np.ndarray] = []
    sr = SAMPLE_RATE
    if use_base_clone and ref_audio_mx is not None:
        kwargs: dict[str, Any] = {
            "text": text,
            "lang_code": sampling["language"],
            "ref_audio": ref_audio_mx,
            "temperature": min(sampling["temperature"], 0.60),
            "top_p": sampling["top_p"],
            "top_k": sampling["top_k"],
            "repetition_penalty": max(sampling["repetition_penalty"], 1.15),
            "max_tokens": 360,
            "stream": True,
            "streaming_interval": MLX_STREAMING_INTERVAL_SEC,
        }
        if ref_text:
            kwargs["ref_text"] = ref_text
        gen = model.generate(**kwargs)
    elif use_base_clone:
        # Reference WAV missing while running Base weights: fall back safely without calling
        # generate_voice_design() on a Base model (which raises ValueError).
        gen = model.generate(
            text=text,
            lang_code=sampling["language"],
            temperature=sampling["temperature"],
            top_p=sampling["top_p"],
            top_k=sampling["top_k"],
            repetition_penalty=sampling["repetition_penalty"],
            max_tokens=360,
            stream=True,
            streaming_interval=MLX_STREAMING_INTERVAL_SEC,
        )
    else:
        gen = model.generate_voice_design(
            text=text,
            instruct=instruct,
            language=sampling["language"],
            temperature=sampling["temperature"],
            top_p=sampling["top_p"],
            top_k=sampling["top_k"],
            repetition_penalty=sampling["repetition_penalty"],
            max_tokens=360,
            stream=True,
            streaming_interval=MLX_STREAMING_INTERVAL_SEC,
        )
    try:
        for res in gen:
            arr = np.asarray(res.audio, dtype=np.float32)
            if arr.ndim > 1:
                arr = arr.mean(axis=-1)
            if arr.size > 0:
                chunks.append(arr)
            sr = int(getattr(res, "sample_rate", SAMPLE_RATE))
    finally:
        if hasattr(gen, "close"):
            try:
                gen.close()
            except Exception:
                pass
        _clear_mlx_cache()

    if not chunks:
        return np.zeros(int(sr * 0.25), dtype=np.float32), sr
    return np.concatenate(chunks), sr


def run_qa_audit(voice_ids: list[str]) -> tuple[list[dict[str, Any]], int]:
    """Audit all generated cue WAV files on disk and return (report_rows, fail_count)."""
    rows: list[dict[str, Any]] = []
    fails = 0

    for ui_name in ("alert.wav", "listen.wav"):
        path = CUES_DIR / ui_name
        if not path.is_file():
            rows.append({"file": f"cues/{ui_name}", "passed": False, "issues": ["missing"]})
            fails += 1
            continue
        pcm, sr = read_wav_mono(path)
        qa = measure_cue_qa(pcm, sr, is_ui_chime=True)
        qa["file"] = f"cues/{ui_name}"
        rows.append(qa)
        if not qa["passed"]:
            fails += 1

    for vid in voice_ids:
        vdir = CUES_DIR / vid
        expected_files = sorted(
            set(list(CUE_SCRIPTS[vid].keys()) + [c for copies in SLOT_COMPAT_COPIES.values() for c in copies])
        )
        for stem in expected_files:
            path = vdir / f"{stem}.wav"
            if not path.is_file():
                rows.append({"file": f"cues/{vid}/{stem}.wav", "passed": False, "issues": ["missing"]})
                fails += 1
                continue
            pcm, sr = read_wav_mono(path)
            qa = measure_cue_qa(pcm, sr, is_ui_chime=False)
            qa["file"] = f"cues/{vid}/{stem}.wav"
            rows.append(qa)
            if not qa["passed"]:
                fails += 1

    return rows, fails


def main() -> int:
    parser = argparse.ArgumentParser(description="Regenerate 6x6 semantic voice cues + UI chimes")
    parser.add_argument(
        "--voices",
        default="",
        help="Comma-separated voice IDs to regenerate (default: all voices)",
    )
    parser.add_argument(
        "--slots",
        default="",
        help="Optional comma-separated slot names to regenerate (e.g. error,happy_1)",
    )
    parser.add_argument(
        "--chopped-only",
        action="store_true",
        help="Only regenerate cues detected as previously hard-chopped near 1.04s",
    )
    parser.add_argument(
        "--qa-only",
        action="store_true",
        help="Only run automated acoustic QA on existing WAV files",
    )
    parser.add_argument(
        "--max-attempts",
        type=int,
        default=4,
        help="Max seed retry attempts per cue to satisfy duration/RMS/peak QA (default: 4)",
    )
    args = parser.parse_args()

    with VOICES_FILE.open("r", encoding="utf-8") as fh:
        catalog = json.load(fh)
    voices_by_id = {v["id"]: v for v in catalog["voices"]}
    emotions_by_id = catalog["emotions"]

    all_voice_ids = [v["id"] for v in catalog["voices"]]
    if args.voices.strip():
        target_voices = [v.strip() for v in args.voices.split(",") if v.strip()]
        for vid in target_voices:
            if vid not in CUE_SCRIPTS:
                raise SystemExit(f"Unknown voice ID: {vid}")
    else:
        target_voices = all_voice_ids

    if args.qa_only:
        rows, fails = run_qa_audit(target_voices)
        print(f"[qa] Audited {len(rows)} files: {len(rows) - fails} passed, {fails} failed")
        for r in rows:
            if not r["passed"]:
                print(f"  FAIL {r['file']}: {r['issues']} (dur={r.get('duration_ms')}ms rms={r.get('active_rms')} peak={r.get('peak')})")
        return 0 if fails == 0 else 1

    t_start = time.perf_counter()
    slot_filter = {s.strip() for s in args.slots.split(",") if s.strip()}
    if not args.chopped_only and not slot_filter:
        print("[regen] Synthesizing soft skeuomorphic UI chimes (alert.wav, listen.wav)...")
        ui_qa = generate_ui_chimes()
        for fname, qa in ui_qa.items():
            status = "PASS" if qa["passed"] else f"WARN({qa['issues']})"
            print(
                f"  - cues/{fname}: {qa['duration_ms']:.0f}ms, rms={qa['active_rms']:.3f}, "
                f"peak={qa['peak']:.3f}, sil={qa['lead_sil_ms']:.0f}/{qa['tail_sil_ms']:.0f}ms [{status}]"
            )

    base_model_dir = MODELS_DIR / "qwen3-tts-base"
    vd_model_dir = MODELS_DIR / "qwen3-tts-voicedesign"
    use_base_clone = base_model_dir.is_dir() and (VOICE_ENGINE_DIR / "refs").is_dir()
    model_dir = base_model_dir if use_base_clone else vd_model_dir
    if not model_dir.is_dir():
        raise SystemExit(f"Qwen3-TTS model not found at {base_model_dir} or {vd_model_dir}")

    print(f"[regen] Loading Qwen3-TTS model ({'base-clone' if use_base_clone else 'voicedesign'}) from {model_dir}...")
    import mlx.core as mx
    from mlx_audio.tts.utils import load_model

    t_load = time.perf_counter()
    model = load_model(str(model_dir))
    print(f"[regen] Model loaded in {(time.perf_counter() - t_load) * 1000:.0f}ms")

    # Build work list before running so progress counts are exact.
    work_items: list[tuple[str, str, str, str]] = []
    for vid in target_voices:
        vdir = CUES_DIR / vid
        for slot, (line, emo_id) in CUE_SCRIPTS[vid].items():
            if slot_filter and slot not in slot_filter:
                continue
            if args.chopped_only:
                existing = vdir / f"{slot}.wav"
                if existing.is_file():
                    pcm_e, sr_e = read_wav_mono(existing)
                    if not _is_chopped_cue(pcm_e, sr_e):
                        continue
            work_items.append((vid, slot, line, emo_id))

    total_takes = len(work_items)
    done_takes = 0
    if total_takes == 0:
        print("[regen] No cues require regeneration.")
        return 0

    ref_cache: dict[str, tuple[Any, str]] = {}
    for vid in target_voices:
        vcfg = voices_by_id[vid]
        vseed = int(vcfg.get("seed", 1024))
        vdir = CUES_DIR / vid
        vdir.mkdir(parents=True, exist_ok=True)
        vid_items = [item for item in work_items if item[0] == vid]
        if not vid_items:
            continue
        print(f"\n[regen] === Voice: {vid} ({vcfg['name']}, seed={vseed}, items={len(vid_items)}) ===")

        ref_mx = None
        ref_text = ""
        if use_base_clone:
            if vid not in ref_cache:
                mlx_cfg = vcfg.get("mlxCosyvoice", {})
                ref_rel = str(vcfg.get("refAudio") or mlx_cfg.get("refAudio") or f"refs/{vid}.wav").strip()
                ref_text = str(vcfg.get("refText") or mlx_cfg.get("refText") or "").strip()
                ref_path = Path(ref_rel) if Path(ref_rel).is_absolute() else (VOICE_ENGINE_DIR / ref_rel)
                if ref_path.is_file():
                    ref_pcm, _ = read_wav_mono(ref_path)
                    ref_mx = mx.array(ref_pcm)
                ref_cache[vid] = (ref_mx, ref_text)
            ref_mx, ref_text = ref_cache[vid]

        for _, slot, line, emo_id in vid_items:
            ecfg = emotions_by_id.get(emo_id, emotions_by_id["neutral"])
            base_instruct = build_voice_design_instruct(vcfg, ecfg, speed=1.08)
            cue_instruct = (
                f"{base_instruct}"
                "这是一句简短自然的即时反应短语，吐字清晰完整、感情鲜明，自然完整说完收尾。"
            )
            slot_offset = SLOT_SEED_OFFSETS[slot]

            best_audio: np.ndarray | None = None
            best_qa: dict[str, Any] | None = None
            best_score = 1e9

            for attempt in range(args.max_attempts):
                seed = vseed + slot_offset + attempt * 131
                raw_audio, sr = _generate_one_take(
                    model,
                    line,
                    cue_instruct,
                    seed=seed,
                    voice_cfg=vcfg,
                    use_base_clone=use_base_clone,
                    ref_audio_mx=ref_mx,
                    ref_text=ref_text,
                )
                raw_audio = apply_voice_character_dsp(raw_audio, sr, vcfg)
                proc = process_cue_waveform(raw_audio, sample_rate=sr)
                qa = measure_cue_qa(proc, sample_rate=sr, is_ui_chime=False)

                # Prefer complete natural utterances inside [450ms, 2200ms] with zero QA issues;
                # NEVER hard-slice audio mid-word.
                dur = qa["duration_ms"]
                dur_penalty = 0.0
                if dur < MIN_DUR_MS:
                    dur_penalty = (MIN_DUR_MS - dur) * 2.0
                elif dur > MAX_DUR_MS:
                    dur_penalty = (dur - MAX_DUR_MS) * 2.0
                elif dur > 2100.0:
                    dur_penalty = (dur - 2100.0) * 0.25
                score = len(qa["issues"]) * 1000.0 + dur_penalty

                if score < best_score:
                    best_score = score
                    best_audio = proc
                    best_qa = qa

                if qa["passed"] and 450.0 <= dur <= 2200.0:
                    break

            assert best_audio is not None and best_qa is not None

            out_path = vdir / f"{slot}.wav"
            write_wav_mono16(out_path, best_audio, SAMPLE_RATE)

            for alias in SLOT_COMPAT_COPIES.get(slot, []):
                shutil.copy2(out_path, vdir / f"{alias}.wav")

            done_takes += 1
            status = "PASS" if best_qa["passed"] else f"FAIL({best_qa['issues']})"
            print(
                f"  [{done_takes:2d}/{total_takes}] {vid}/{slot:10s} «{line}» -> "
                f"{best_qa['duration_ms']:5.0f}ms, rms={best_qa['active_rms']:.3f}, "
                f"peak={best_qa['peak']:.3f}, sil={best_qa['lead_sil_ms']:.0f}/{best_qa['tail_sil_ms']:.0f}ms [{status}]"
            )

    # Sync legacy healing_loli/ directory with mochi_moe/ so no stale old WAVs remain
    if "mochi_moe" in target_voices:
        mochi_dir = CUES_DIR / "mochi_moe"
        legacy_dir = CUES_DIR / "healing_loli"
        legacy_dir.mkdir(parents=True, exist_ok=True)
        for wav_file in mochi_dir.glob("*.wav"):
            shutil.copy2(wav_file, legacy_dir / wav_file.name)
        print("\n[regen] Synced legacy cues/healing_loli/ <- cues/mochi_moe/")

    # Sync root fallback cues from default voice (neko_sweet)
    if "neko_sweet" in target_voices:
        neko_dir = CUES_DIR / "neko_sweet"
        for fname in ROOT_VOICE_COMPAT_FILES:
            src = neko_dir / fname
            if src.is_file():
                shutil.copy2(src, CUES_DIR / fname)
        print("[regen] Synced root fallback cues/*.wav <- cues/neko_sweet/")

    # Release MLX memory cleanly
    del model
    _clear_mlx_cache()

    print("\n[regen] Running full automated acoustic QA across all generated cues...")
    rows, fails = run_qa_audit(all_voice_ids)
    durations = [r["duration_ms"] for r in rows if "duration_ms" in r and not r["file"].endswith(("alert.wav", "listen.wav"))]
    rms_vals = [r["active_rms"] for r in rows if "active_rms" in r and not r["file"].endswith(("alert.wav", "listen.wav"))]
    peaks = [r["peak"] for r in rows if "peak" in r and not r["file"].endswith(("alert.wav", "listen.wav"))]

    elapsed = time.perf_counter() - t_start
    print(
        f"[regen] QA Summary: {len(rows) - fails}/{len(rows)} PASSED in {elapsed:.1f}s | "
        f"Voice cues dur=[{min(durations):.0f}, {max(durations):.0f}]ms, "
        f"active_rms=[{min(rms_vals):.3f}, {max(rms_vals):.3f}], "
        f"peak_max={max(peaks):.3f}"
    )
    if fails > 0:
        for r in rows:
            if not r["passed"]:
                print(f"  FAIL {r['file']}: {r['issues']}")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
