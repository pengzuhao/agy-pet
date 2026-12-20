#!/usr/bin/env python3
"""
Automatically calibrates optimal per-clip `playbackRate` (`clipSpeeds`) for all
145 stacked-alpha MP4s across all character packs WITHOUT re-encoding!

Combines two objective signals:
1. Measured frame-to-frame pixel motion energy inside the character silhouette
   (detects sluggish/floaty AI-generated 5s clips automatically).
2. Semantic motion tier bounds so calm breathing/sleeping clips stay gentle
   (1.00x-1.10x), moderate interactions stay crisp (1.16x-1.32x), and energetic
   bounces/stomps/twirls/walks feel lively and snappy (1.30x-1.55x).
"""

from __future__ import annotations

import concurrent.futures
import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACKS_DIR = ROOT / "packs"
W, H = 96, 96

CALM_CLIPS = {
    "idle",
    "sleeping",
    "geyou_lounge",
    "full_lounge",
    "server_busy_slump",
    "brain_freeze",
    "quota_sigh",
}

LIVELY_CLIPS = {
    "happy_bounce",
    "stomp_angry",
    "tiny_steps",
    "pace_walk",
    "poke",
    "eat_gobble",
    "butt_wiggle",
    "spin_cheer",
    "spin_dizzy",
    "twirl_skirt",
    "graceful_twirl",
    "waltz_spin",
    "royal_spin",
    "runway_turn",
    "blow_kiss",
    "blow_kiss_wink",
    "hair_flip",
    "hair_flip_ponytail",
    "cat_wave",
    "wing_hover",
    "wing_flutter_smirk",
    "sneeze_jolt",
    "kneel_apologize",
    "ban_threat",
    "open_source_cheer",
    "star_magic",
    "star_blessing",
    "tail_lash_jealous",
    "drool_scuff",
    "pearl_heel_pose",
}

TIER_RANGES = {
    "calm": (1.00, 1.10),
    "moderate": (1.18, 1.34),
    "lively": (1.32, 1.56),
}


def tier_for_clip(clip_id: str) -> str:
    if clip_id in CALM_CLIPS:
        return "calm"
    if clip_id in LIVELY_CLIPS:
        return "lively"
    return "moderate"


def measure_motion_energy(mp4: Path) -> tuple[str, float]:
    """Samples ~5fps 96x96 grayscale top-half (RGB luma) + bottom-half (alpha) frames
    and computes mean normalized frame-to-frame motion inside active character pixels."""
    cmd = [
        "ffmpeg",
        "-v",
        "error",
        "-i",
        str(mp4),
        "-vf",
        f"fps=5,scale={W}:{H*2}:flags=fast_bilinear,format=gray",
        "-f",
        "rawvideo",
        "-",
    ]
    raw = subprocess.check_output(cmd)
    frame_bytes = W * (H * 2)
    n_frames = len(raw) // frame_bytes
    if n_frames < 3:
        return (mp4.stem, 0.05)

    half = W * H
    diffs = []
    prev_rgb = None
    prev_alp = None
    for i in range(n_frames):
        off = i * frame_bytes
        rgb = raw[off : off + half]
        alp = raw[off + half : off + frame_bytes]
        if prev_rgb is not None:
            active = 0
            total_diff = 0
            # Sample every 2nd pixel for speed (~4608 pixels/frame)
            for idx in range(0, half, 2):
                a1 = alp[idx]
                a0 = prev_alp[idx]
                if a1 > 32 or a0 > 32:
                    active += 1
                    total_diff += abs(rgb[idx] - prev_rgb[idx]) + abs(a1 - a0)
            if active > 20:
                diffs.append(total_diff / (active * 510.0))
        prev_rgb = rgb
        prev_alp = alp

    if not diffs:
        return (mp4.stem, 0.05)
    # Trim top/bottom 10% outliers for stable average motion velocity
    diffs.sort()
    k = max(1, len(diffs) // 10)
    core = diffs[k:-k] if len(diffs) > 4 else diffs
    energy = sum(core) / len(core)
    return (mp4.stem, energy)


def main():
    all_mp4s: list[tuple[str, Path]] = []
    for d in sorted(PACKS_DIR.iterdir()):
        if d.is_dir() and not d.name.startswith("_") and (d / "videos").is_dir():
            for mp4 in sorted((d / "videos").glob("*.mp4")):
                all_mp4s.append((d.name, mp4))

    energies: dict[tuple[str, str], float] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        futs = {ex.submit(measure_motion_energy, mp4): (cid, mp4.stem) for cid, mp4 in all_mp4s}
        for fut, key in futs.items():
            _, e = fut.result()
            energies[key] = e

    # Compute global 15th..85th energy percentiles per tier so slow clips map cleanly to upper bound
    tier_vals: dict[str, list[float]] = {"calm": [], "moderate": [], "lively": []}
    for (_, stem), e in energies.items():
        tier_vals[tier_for_clip(stem)].append(e)

    tier_bounds: dict[str, tuple[float, float]] = {}
    for t, vals in tier_vals.items():
        vals.sort()
        lo_e = vals[int(len(vals) * 0.15)] if vals else 0.02
        hi_e = vals[int(len(vals) * 0.85)] if vals else 0.12
        tier_bounds[t] = (lo_e, max(lo_e + 0.005, hi_e))

    for d in sorted(PACKS_DIR.iterdir()):
        pack_json = d / "pack.json"
        if not d.is_dir() or d.name.startswith("_") or not pack_json.is_file():
            continue
        data = json.loads(pack_json.read_text(encoding="utf-8"))
        speeds: dict[str, float] = {}
        for clip_id in sorted(data.get("videos", {}).keys()):
            t = tier_for_clip(clip_id)
            e = energies.get((d.name, clip_id), 0.05)
            lo_e, hi_e = tier_bounds[t]
            # Slowest clips (e <= lo_e) -> norm = 0.0 -> max boost (hi_r)
            # Fastest clips (e >= hi_e) -> norm = 1.0 -> min boost (lo_r)
            norm = max(0.0, min(1.0, (e - lo_e) / (hi_e - lo_e)))
            lo_r, hi_r = TIER_RANGES[t]
            rate = hi_r - norm * (hi_r - lo_r)
            speeds[clip_id] = round(rate, 2)

        data["clipSpeeds"] = speeds
        pack_json.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        vals_r = list(speeds.values())
        print(
            f"Calibrated speeds {d.name:14s}: {len(speeds):2d} clips | "
            f"idle={speeds.get('idle', 1.0):.2f}x | range=[{min(vals_r):.2f}x..{max(vals_r):.2f}x]"
        )


if __name__ == "__main__":
    main()
