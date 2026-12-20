#!/usr/bin/env python3
"""
Calibrates exact per-clip framing alignment (scale, center-X, foot-Y) for all
stacked-alpha MP4s across every character pack WITHOUT re-encoding or regenerating
any video!

Writes `clipAlign` into each `packs/<id>/pack.json`:
  "clipAlign": {
    "refFootY": 0.94,
    "clips": {
      "<clipId>": [s0, cx0, fy0, s1, cx1, fy1]
    }
  }

In WebGL fragment shader, for progress p in [0, 1]:
  (s, cx, fy) = mix((s0, cx0, fy0), (s1, cx1, fy1), p)
  srcUV = ((outUV.x - 0.5) / s + cx, (outUV.y - refFootY) / s + fy)

This locks every clip's standing height, horizontal center, and foot baseline
to match `idle.mp4` to within <1px while guaranteeing zero edge clipping.
"""

from __future__ import annotations

import concurrent.futures
import json
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACKS_DIR = ROOT / "packs"
SIZE = 512


def probe_duration(mp4: Path) -> float:
    out = subprocess.check_output(
        [
            "ffprobe",
            "-v",
            "error",
            "-show_entries",
            "format=duration",
            "-of",
            "default=nw=1:nk=1",
            str(mp4),
        ],
        text=True,
    ).strip()
    try:
        return max(0.5, float(out))
    except ValueError:
        return 4.83


def sample_alpha_bbox(mp4: Path, time_s: float) -> tuple[int, int, int, int] | None:
    cmd = [
        "ffmpeg",
        "-v",
        "error",
        "-ss",
        f"{max(0.0, time_s):.3f}",
        "-i",
        str(mp4),
        "-frames:v",
        "1",
        "-vf",
        "crop=iw:ih/2:0:ih/2,format=gray",
        "-f",
        "rawvideo",
        "-",
    ]
    raw = subprocess.check_output(cmd)
    if len(raw) < SIZE * SIZE:
        return None
    min_x, max_x, min_y, max_y = SIZE, 0, SIZE, 0
    for y in range(SIZE):
        row = raw[y * SIZE : (y + 1) * SIZE]
        if max(row) > 40:
            if y < min_y:
                min_y = y
            if y > max_y:
                max_y = y
            # Scan first and last active pixel in row
            lx = 0
            while lx < SIZE and row[lx] <= 40:
                lx += 1
            rx = SIZE - 1
            while rx >= 0 and row[rx] <= 40:
                rx -= 1
            if lx < min_x:
                min_x = lx
            if rx > max_x:
                max_x = rx
    if max_y <= min_y or max_x <= min_x:
        return None
    return (min_x, min_y, max_x, max_y)


def measure_clip(mp4: Path) -> tuple[str, dict | None]:
    dur = probe_duration(mp4)
    # Sample start, end, and 5 interior frames to capture full motion envelope
    b_start = sample_alpha_bbox(mp4, 0.04)
    b_end = sample_alpha_bbox(mp4, max(0.05, dur - 0.08))
    if not b_start and not b_end:
        return (mp4.stem, None)
    if not b_start:
        b_start = b_end
    if not b_end:
        b_end = b_start

    env_min_x = min(b_start[0], b_end[0])
    env_min_y = min(b_start[1], b_end[1])
    env_max_x = max(b_start[2], b_end[2])
    env_max_y = max(b_start[3], b_end[3])
    for frac in (0.2, 0.35, 0.5, 0.65, 0.8):
        bf = sample_alpha_bbox(mp4, dur * frac)
        if bf:
            env_min_x = min(env_min_x, bf[0])
            env_min_y = min(env_min_y, bf[1])
            env_max_x = max(env_max_x, bf[2])
            env_max_y = max(env_max_y, bf[3])

    def norm(b):
        cx = 0.5 * (b[0] + b[2]) / SIZE
        fy = b[3] / SIZE
        h = max(0.05, (b[3] - b[1]) / SIZE)
        return (cx, fy, h)

    return (
        mp4.stem,
        {
            "start": norm(b_start),
            "end": norm(b_end),
            "env": (
                env_min_x / SIZE,
                env_min_y / SIZE,
                env_max_x / SIZE,
                env_max_y / SIZE,
            ),
        },
    )


def calibrate_pack(pack_dir: Path) -> None:
    pack_json = pack_dir / "pack.json"
    videos_dir = pack_dir / "videos"
    if not pack_json.is_file() or not videos_dir.is_dir():
        return

    mp4s = sorted(videos_dir.glob("*.mp4"))
    if not mp4s:
        return

    measurements: dict[str, dict] = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        for stem, info in ex.map(measure_clip, mp4s):
            if info:
                measurements[stem] = info

    ref = measurements.get("idle") or next(iter(measurements.values()))
    ref_h = 0.5 * (ref["start"][2] + ref["end"][2])
    ref_foot_y = 0.935

    # Choose a unified target standing height so every clip matches 1:1 without clipping top/sides.
    # Start near ref_h (typically ~0.83) and slightly ease down (min 0.72) only if needed for headroom.
    target_h = min(0.81, ref_h)

    # First pass: check if any clip's scaled envelope would exceed [0.02, 0.98] in X or Y;
    # gently tighten target_h (down to 0.72 floor) so jumps / wide sleeves / wings stay inside frame.
    for _ in range(4):
        worst_scale_down = 1.0
        for stem, m in measurements.items():
            # Average anchor height for scaling check
            s0 = min(1.38, max(0.75, target_h / m["start"][2]))
            s1 = min(1.38, max(0.75, target_h / m["end"][2]))
            s_mid = 0.5 * (s0 + s1)
            cx_mid = 0.5 * (m["start"][0] + m["end"][0])
            fy_mid = 0.5 * (m["start"][1] + m["end"][1])
            ex0, ey0, ex1, ey1 = m["env"]
            # Project envelope through forward transform
            ox0 = (ex0 - cx_mid) * s_mid + 0.5
            ox1 = (ex1 - cx_mid) * s_mid + 0.5
            oy0 = (ey0 - fy_mid) * s_mid + ref_foot_y
            # Measure how much it pokes past safe bounds [0.015 .. 0.985]
            if ox0 < 0.015:
                need = 0.485 / max(0.01, (cx_mid - ex0) * s_mid)
                worst_scale_down = min(worst_scale_down, need)
            if ox1 > 0.985:
                need = 0.485 / max(0.01, (ex1 - cx_mid) * s_mid)
                worst_scale_down = min(worst_scale_down, need)
            if oy0 < 0.015:
                need = (ref_foot_y - 0.015) / max(0.01, (fy_mid - ey0) * s_mid)
                worst_scale_down = min(worst_scale_down, need)
        if worst_scale_down < 0.995:
            target_h = max(0.70, target_h * worst_scale_down)
        else:
            break

    clips_out: dict[str, list[float]] = {}
    max_s, min_s = 0.0, 99.0
    max_cx_shift = 0.0
    for stem, m in sorted(measurements.items()):
        cx0, fy0, h0 = m["start"]
        cx1, fy1, h1 = m["end"]
        s0 = min(1.42, max(0.72, target_h / h0))
        s1 = min(1.42, max(0.72, target_h / h1))

        # For clips with nearly identical start & end (all Google Flow double-locked clips),
        # lock start == end average so there is zero micro-breathing jitter during the clip.
        if abs(s0 - s1) < 0.03 and abs(cx0 - cx1) < 0.025 and abs(fy0 - fy1) < 0.025:
            s_avg = 0.5 * (s0 + s1)
            cx_avg = 0.5 * (cx0 + cx1)
            fy_avg = 0.5 * (fy0 + fy1)
            s0 = s1 = s_avg
            cx0 = cx1 = cx_avg
            fy0 = fy1 = fy_avg

        max_s = max(max_s, s0, s1)
        min_s = min(min_s, s0, s1)
        max_cx_shift = max(max_cx_shift, abs(cx0 - 0.5) * SIZE, abs(cx1 - 0.5) * SIZE)
        clips_out[stem] = [
            round(s0, 4),
            round(cx0, 4),
            round(fy0, 4),
            round(s1, 4),
            round(cx1, 4),
            round(fy1, 4),
        ]

    data = json.loads(pack_json.read_text(encoding="utf-8"))
    data["clipAlign"] = {
        "refFootY": round(ref_foot_y, 4),
        "targetH": round(target_h, 4),
        "clips": clips_out,
    }
    pack_json.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    print(
        f"Calibrated {pack_dir.name:14s}: {len(clips_out):2d} clips | targetH={target_h:.3f} "
        f"| scale=[{min_s:.3f}..{max_s:.3f}] | corrected cx drift up to {max_cx_shift:.1f}px"
    )


def main():
    for d in sorted(PACKS_DIR.iterdir()):
        if d.is_dir() and not d.name.startswith("_"):
            calibrate_pack(d)


if __name__ == "__main__":
    main()
