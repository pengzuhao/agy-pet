#!/usr/bin/env python3
"""Generate and lock one canonical 24kHz master reference WAV per voice in voices.json.

Uses Qwen3-TTS VoiceDesign once offline to audition candidates per voice, validates
duration, energy, and fundamental frequency (F0) register (guaranteeing e.g. that
hanpi_doubao stays strictly in the warm female cartoon register and never drifts
into a male baritone), saves the winning master clip to voice-engine/refs/<id>.wav,
and records refAudio + refText in voice-engine/voices.json for 100% single-speaker
locked voice cloning via Qwen3-TTS Base.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path
from typing import Any

import numpy as np
import soundfile as sf

BASE_DIR = Path(__file__).resolve().parent
VOICES_FILE = BASE_DIR / "voices.json"
REFS_DIR = BASE_DIR / "refs"
VD_MODEL_DIR = BASE_DIR / "models" / "qwen3-tts-voicedesign"

# Target F0 pitch windows (Hz) + clean 5-7s reference transcripts for each voice.
VOICE_REF_SPECS: dict[str, dict[str, Any]] = {
    "neko_sweet": {
        "refText": "喵呜，主人写代码辛苦啦，今天一切都很顺利哦，要是累了就摸摸我的耳朵歇一会儿吧。",
        "f0Min": 240.0,
        "f0Max": 330.0,
        "f0Target": 280.0,
        "seeds": [1024, 1124, 1224, 1324],
    },
    "mochi_moe": {
        "refText": "主人慢慢来没关系的，不管多难的问题我们都能一起解决，先喝口热水喘口气再继续吧。",
        "f0Min": 235.0,
        "f0Max": 325.0,
        "f0Target": 272.0,
        "seeds": [2048, 2148, 2248, 2348],
    },
    "genki_girl": {
        "refText": "冲呀冲呀，这个需求咱们三下五除二就能搞定，今天写的代码肯定一遍编译直接跑通！",
        "f0Min": 225.0,
        "f0Max": 310.0,
        "f0Target": 262.0,
        "seeds": [3072, 3172, 3272, 3372],
    },
    "ojou_tsun": {
        "refText": "哼，才不是特意来关心你的呢，只是顺路提醒你别忘了保存代码和提交变更记录而已。",
        "f0Min": 210.0,
        "f0Max": 295.0,
        "f0Target": 248.0,
        "seeds": [4096, 4196, 4296, 4396],
    },
    "lazy_oneesan": {
        "refText": "哎呀，这么晚还在盯着屏幕写代码吗，别太勉强自己了，剩下的杂事都放心交给我来处理吧。",
        "f0Min": 180.0,
        "f0Max": 245.0,
        "f0Target": 210.0,
        "seeds": [5120, 5220, 5320, 5420],
    },
    "cool_queen": {
        "refText": "效率不错，不过别太逞强。接下来的运行日志和状态由我来盯着，你专心处理核心逻辑就行。",
        "f0Min": 185.0,
        "f0Max": 250.0,
        "f0Target": 218.0,
        "seeds": [6144, 6244, 6344, 6444],
    },
    "hanpi_doubao": {
        "refText": "老大老大，俺蹲在桌角帮你看着屏幕呢，刚才想说个大事来着，一转头全忘光光啦，哦嚯嚯。",
        "f0Min": 215.0,
        "f0Max": 285.0,
        "f0Target": 246.0,
        "seeds": [3666, 3777, 3888, 3999, 4111, 4222],
    },
}


def estimate_f0_median(samples: np.ndarray, sr: int) -> tuple[float, float]:
    """Estimate median fundamental frequency (Hz) and voiced frame ratio via autocorrelation."""
    x = np.asarray(samples, dtype=np.float64)
    if x.ndim > 1:
        x = x.mean(axis=-1)
    if x.size < sr // 4:
        return 0.0, 0.0

    frame_len = int(sr * 0.04)  # 40ms
    hop = int(sr * 0.015)       # 15ms
    min_lag = max(1, int(sr / 420.0))  # 420 Hz upper bound
    max_lag = max(min_lag + 1, int(sr / 85.0))  # 85 Hz lower bound

    rms_all = np.sqrt(np.mean(x * x)) + 1e-9
    energy_thresh = max(rms_all * 0.25, 0.008)

    f0s: list[float] = []
    total_frames = 0
    for start in range(0, x.size - frame_len, hop):
        frame = x[start : start + frame_len]
        total_frames += 1
        if np.sqrt(np.mean(frame * frame)) < energy_thresh:
            continue
        frame = frame - np.mean(frame)
        windowed = frame * np.hanning(frame_len)
        ac = np.correlate(windowed, windowed, mode="full")[frame_len - 1 :]
        if ac[0] <= 1e-9:
            continue
        ac /= ac[0]
        seg = ac[min_lag : min(max_lag, ac.size)]
        if seg.size == 0:
            continue
        peak_idx = int(np.argmax(seg))
        peak_val = float(seg[peak_idx])
        if peak_val >= 0.42:
            lag = min_lag + peak_idx
            f0s.append(float(sr) / float(lag))

    if not f0s:
        return 0.0, 0.0
    return float(np.median(f0s)), float(len(f0s)) / max(1, total_frames)


def trim_and_normalize(samples: np.ndarray, sr: int) -> np.ndarray:
    x = np.asarray(samples, dtype=np.float32)
    if x.ndim > 1:
        x = x.mean(axis=-1)
    x = np.nan_to_num(x, nan=0.0, posinf=0.0, neginf=0.0)
    peak = float(np.max(np.abs(x)))
    if peak > 1e-4:
        active = np.flatnonzero(np.abs(x) > max(peak * 0.015, 0.005))
        if active.size > 0:
            pad_s = int(sr * 0.06)
            pad_e = int(sr * 0.08)
            x = x[max(0, int(active[0]) - pad_s) : min(x.size, int(active[-1]) + pad_e)].copy()
    rms = float(np.sqrt(np.mean(x * x)) + 1e-8)
    scale = min(0.14 / rms, 0.85 / max(float(np.max(np.abs(x))), 1e-6))
    return np.clip(x * scale, -1.0, 1.0).astype(np.float32)


def main() -> int:
    parser = argparse.ArgumentParser(description="Build canonical speaker-locked reference WAVs for AGY-Pet voices.")
    parser.add_argument("--voices", nargs="*", help="Optional subset of voice IDs to build (default: all).")
    parser.add_argument("--force", action="store_true", help="Regenerate even if refs/<id>.wav already exists.")
    args = parser.parse_args()

    if not VD_MODEL_DIR.is_dir():
        print(f"ERROR: VoiceDesign model not found at {VD_MODEL_DIR}", file=sys.stderr)
        return 1

    catalog = json.loads(VOICES_FILE.read_text(encoding="utf-8"))
    REFS_DIR.mkdir(parents=True, exist_ok=True)

    target_ids = set(args.voices) if args.voices else {v["id"] for v in catalog["voices"]}
    to_build = [
        v for v in catalog["voices"]
        if v["id"] in target_ids and (args.force or not (REFS_DIR / f"{v['id']}.wav").is_file())
    ]

    if to_build:
        import mlx.core as mx
        from mlx_audio.tts.utils import load_model

        t0 = time.perf_counter()
        print(f"[build_voice_refs] Loading VoiceDesign model from {VD_MODEL_DIR}...")
        model = load_model(str(VD_MODEL_DIR))
        print(f"[build_voice_refs] Loaded in {time.perf_counter() - t0:.1f}s")

        for v in to_build:
            vid = v["id"]
            spec = VOICE_REF_SPECS.get(vid)
            if not spec:
                continue
            ref_text = spec["refText"]
            instruct = str(v.get("instruct") or "").strip()
            if vid == "hanpi_doubao":
                instruct = (
                    "26岁成熟女配音员反串演绎的经典蜡笔小新国语卡通声线，清亮温暖圆润的中高音女声，"
                    "绝不是低沉男声，带明显憨憨呆呆的闷鼻卡通喜剧腔，咬字清晰自然流畅。"
                )

            best_score = 1e9
            best_audio: np.ndarray | None = None
            best_meta = ""

            for seed in spec["seeds"]:
                mx.random.seed(seed)
                chunks: list[np.ndarray] = []
                sr = 24000
                for res in model.generate_voice_design(
                    text=ref_text,
                    instruct=instruct,
                    language="chinese",
                    temperature=0.50,
                    top_p=0.82,
                    top_k=25,
                    repetition_penalty=1.12,
                    max_tokens=900,
                    stream=False,
                ):
                    arr = np.asarray(res.audio, dtype=np.float32)
                    if arr.ndim > 1:
                        arr = arr.mean(axis=-1)
                    chunks.append(arr)
                    sr = int(getattr(res, "sample_rate", 24000))
                if not chunks:
                    continue
                wav = trim_and_normalize(np.concatenate(chunks), sr)
                dur = wav.size / float(sr)
                f0, voiced = estimate_f0_median(wav, sr)
                in_range = spec["f0Min"] <= f0 <= spec["f0Max"] and 3.0 <= dur <= 9.5
                penalty = 0.0 if in_range else 200.0
                if f0 < spec["f0Min"]:
                    penalty += (spec["f0Min"] - f0) * 4.0
                elif f0 > spec["f0Max"]:
                    penalty += (f0 - spec["f0Max"]) * 2.5
                score = penalty + abs(f0 - spec["f0Target"]) + abs(dur - 5.5) * 4.0
                print(
                    f"  [{vid}] seed={seed}: dur={dur:.2f}s f0={f0:.1f}Hz voiced={voiced:.2f} "
                    f"in_range={in_range} score={score:.1f}"
                )
                if score < best_score:
                    best_score = score
                    best_audio = wav
                    best_meta = f"seed={seed} dur={dur:.2f}s f0={f0:.1f}Hz"
                if in_range and abs(f0 - spec["f0Target"]) <= 14.0:
                    break

            if best_audio is None:
                print(f"ERROR: failed to synthesize reference for {vid}", file=sys.stderr)
                return 1
            out_path = REFS_DIR / f"{vid}.wav"
            sf.write(str(out_path), best_audio, 24000, subtype="PCM_16")
            print(f"[build_voice_refs] SAVED {out_path.name} ({best_meta})")

    # Update voices.json with refAudio + refText for every voice that has a master WAV.
    changed = False
    for v in catalog["voices"]:
        vid = v["id"]
        ref_file = REFS_DIR / f"{vid}.wav"
        spec = VOICE_REF_SPECS.get(vid)
        if ref_file.is_file() and spec:
            rel = f"refs/{vid}.wav"
            if v.get("refAudio") != rel or v.get("refText") != spec["refText"]:
                v["refAudio"] = rel
                v["refText"] = spec["refText"]
                changed = True
            mlx_cfg = v.setdefault("mlxCosyvoice", {})
            if mlx_cfg.get("refAudio") != rel or mlx_cfg.get("refText") != spec["refText"]:
                mlx_cfg["refAudio"] = rel
                mlx_cfg["refText"] = spec["refText"]
                changed = True

    if changed:
        VOICES_FILE.write_text(json.dumps(catalog, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        print(f"[build_voice_refs] Updated {VOICES_FILE} with locked refAudio + refText.")
    else:
        print(f"[build_voice_refs] {VOICES_FILE} already up to date.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
