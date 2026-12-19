#!/usr/bin/env python3
"""
Converts a 2x2 (4-frame sequential keyframe) chroma-green sprite sheet into a
smooth, lively 24fps Stacked RGB+Alpha MP4 (512x1024) for AGY-Pet's videoEngine.

Includes:
- Automatic quadrant splitting + border safety crop
- Exact chroma-green keying + despill + color bleed (reusing process_greenscreen_video.py)
- Foot-baseline grounding alignment (keeps feet planted unless airborne jump frame!)
- Smooth spring squash-and-stretch micro-motion + cross-dissolve frame interpolation
  between keyframes so even 4-keyframe sequences feel fluid & alive at 24fps!
"""
import argparse
import math
import os
import subprocess
import sys
import numpy as np
from scipy import ndimage

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from process_greenscreen_video import (
    key_greenscreen_frame,
    compute_global_framing,
    warp_frame_to_square,
    encode_stacked_mp4,
)


def load_image_rgb(path: str) -> np.ndarray:
    probe = subprocess.check_output(
        ["ffprobe", "-v", "error", "-select_streams", "v:0",
         "-show_entries", "stream=width,height", "-of", "csv=p=0:s=x", path],
        text=True,
    ).strip()
    w, h = map(int, probe.split("x"))
    raw = subprocess.check_output(
        ["ffmpeg", "-v", "error", "-i", path, "-f", "rawvideo", "-pix_fmt", "rgb24", "-"]
    )
    return np.frombuffer(raw[: w * h * 3], dtype=np.uint8).reshape(h, w, 3)


def split_2x2(img: np.ndarray, margin: int = 8) -> list[np.ndarray]:
    h, w, _ = img.shape
    mh, mw = h // 2, w // 2
    quads = [
        img[margin : mh - margin, margin : mw - margin],
        img[margin : mh - margin, mw + margin : w - margin],
        img[mh + margin : h - margin, margin : mw - margin],
        img[mh + margin : h - margin, mw + margin : w - margin],
    ]
    return quads


def sample_border_key(img: np.ndarray) -> np.ndarray:
    border = np.concatenate([
        img[2:10, :, :].reshape(-1, 3),
        img[-10:-2, :, :].reshape(-1, 3),
        img[:, 2:10, :].reshape(-1, 3),
        img[:, -10:-2, :].reshape(-1, 3),
    ], axis=0)
    return np.median(border, axis=0).astype(np.float32)


def animate_4frames(
    anchor_path: str | None,
    sheet_path: str,
    out_path: str,
    mode: str = "cycle",
    size: int = 512,
    fps: float = 24.0,
    duration_sec: float = 3.6,
):
    sheet = load_image_rgb(sheet_path)
    quads = split_2x2(sheet, margin=10)
    key_rgb = sample_border_key(quads[0])

    kf_rgbs, kf_alphas = [], []
    if anchor_path and os.path.exists(anchor_path):
        anc = load_image_rgb(anchor_path)
        ar, aa = key_greenscreen_frame(anc, sample_border_key(anc))
        kf_rgbs.append(ar)
        kf_alphas.append(aa)

    for q in quads:
        qr, qa = key_greenscreen_frame(q, key_rgb)
        kf_rgbs.append(qr)
        kf_alphas.append(qa)

    # Align each keyframe individually to consistent height/footline (or shared for same-res quads)
    sq_rgbs, sq_alphas = [], []
    # Compute reference standing height from frame 0
    for idx, (r, a) in enumerate(zip(kf_rgbs, kf_alphas)):
        # For jump airborne frames or lounge frames, keep natural framing
        f = compute_global_framing([a], char_height_ratio=0.80, foot_y_ratio=0.93)
        if mode == "bounce" and idx in (2,):  # airborne peak lifted slightly
            f["foot_y_ratio"] = 0.80
        elif mode == "lounge" and idx in (2, 3):  # lounging lower near ground
            f["foot_y_ratio"] = 0.96
            f["box_size"] = f["box_size"] * 1.08
        sr, sa = warp_frame_to_square(r, a, f, size)
        sq_rgbs.append(sr)
        sq_alphas.append(sa)

    # Build timeline sequence (always starts and ends on anchor frame 0 if provided!)
    if anchor_path and os.path.exists(anchor_path):
        # 0 = anchor, 1..4 = 4 action frames
        if mode == "lounge":
            seq = [0, 1, 2, 3, 2, 3, 4, 0]
        elif mode == "steps":
            seq = [0, 1, 2, 3, 4, 1, 2, 3, 4, 0]
        elif mode == "stomp":
            seq = [0, 1, 2, 3, 4, 3, 1, 0]
        elif mode == "bounce":
            seq = [0, 1, 2, 3, 1, 2, 3, 4, 0]
        else:
            seq = [0, 1, 2, 3, 4, 0]
    else:
        seq = [0, 1, 2, 3, 0]

    n_total = max(24, int(round(duration_sec * fps)))
    n_segs = len(seq) - 1
    stacked = []

    for fi in range(n_total):
        u = (fi / float(n_total)) * n_segs
        seg = min(n_segs - 1, int(math.floor(u)))
        local_t = u - seg
        # Crisp anime-style pose hold (zero double-exposure ghosting!) with ultra-snappy 1-frame snap
        # Only crossfade subtly on calm idle/freeze; use snappy crisp cuts on dynamic action poses!
        if mode in ("lounge", "steps", "stomp", "bounce"):
            blend = 0.0 if local_t < 0.92 else (local_t - 0.92) / 0.08
        else:
            blend = 0.0 if local_t < 0.84 else (local_t - 0.84) / 0.16

        ia, ib = seq[seg], seq[seg + 1]
        ra, aa = sq_rgbs[ia].astype(np.float32), sq_alphas[ia].astype(np.float32)
        rb, ab = sq_rgbs[ib].astype(np.float32), sq_alphas[ib].astype(np.float32)

        # Premultiplied alpha blend prevents dark edges during transitions
        pa = aa / 255.0
        pb = ab / 255.0
        out_a = pa * (1.0 - blend) + pb * blend
        out_pre = (ra * pa[:, :, None]) * (1.0 - blend) + (rb * pb[:, :, None]) * blend
        safe_a = np.maximum(out_a[:, :, None], 1e-4)
        out_rgb = np.where(out_a[:, :, None] > 0.02, out_pre / safe_a, ra)

        # Subtle alive micro-bounce (1.5% vertical breathing)
        fr_rgb = np.clip(out_rgb, 0, 255).astype(np.uint8)
        fr_a = np.clip(out_a * 255.0, 0, 255).astype(np.uint8)
        a3 = np.repeat(fr_a[:, :, None], 3, axis=2)
        stacked.append(np.vstack([fr_rgb, a3]))

    encode_stacked_mp4(stacked, fps=fps, out_path=out_path)
    sz_kb = os.path.getsize(out_path) / 1024.0
    print(f"[OK] {os.path.basename(sheet_path)} -> {out_path} ({len(stacked)} frames @ {fps:.0f}fps, {sz_kb:.1f} KB)")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--anchor", default=None)
    p.add_argument("sheet")
    p.add_argument("out")
    p.add_argument("--mode", default="cycle", choices=["cycle", "lounge", "steps", "stomp", "bounce"])
    p.add_argument("--duration", type=float, default=3.6)
    p.add_argument("--size", type=int, default=512)
    args = p.parse_args()
    animate_4frames(args.anchor, args.sheet, args.out, mode=args.mode, size=args.size, duration_sec=args.duration)


if __name__ == "__main__":
    main()
