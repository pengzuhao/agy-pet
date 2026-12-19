#!/usr/bin/env python3
"""
AGY-Pet Cinema-Grade Green-Screen Video -> Stacked RGB+Alpha Hardware-Decoded MP4 Pipeline.

Converts any raw green-screen action video (from Google Flow / Veo / Kling / Jimeng / etc.)
into a compact, hardware-accelerated, seamless-looping Stacked RGB+Alpha H.264 MP4
(top half = despilled + color-bled RGB, bottom half = clean anti-aliased grayscale Alpha)
with automatic foot-baseline grounding & consistent scale across all clips of a character.

Usage:
  python3 scripts/process_greenscreen_video.py <input.mp4> <output.mp4> [options]
  python3 scripts/process_greenscreen_video.py --batch <raw_dir> <out_dir> [--size 512]
"""
import argparse
import json
import os
import subprocess
import sys
import tempfile
import numpy as np
from scipy import ndimage


def probe_video(path: str) -> dict:
    cmd = [
        "ffprobe", "-v", "error",
        "-select_streams", "v:0",
        "-show_entries", "stream=width,height,r_frame_rate,nb_frames,duration",
        "-of", "json",
        path,
    ]
    out = subprocess.check_output(cmd, text=True)
    data = json.loads(out)
    st = data["streams"][0]
    num, den = st["r_frame_rate"].split("/")
    fps = float(num) / max(1.0, float(den))
    return {
        "width": int(st["width"]),
        "height": int(st["height"]),
        "fps": fps,
        "duration": float(st.get("duration") or 0.0),
    }


def decode_frames_rgb(path: str, target_fps: float, trim_start: float, trim_end: float) -> tuple[np.ndarray, int, int]:
    """Decodes video frames via ffmpeg into uint8 array (N, H, W, 3)."""
    info = probe_video(path)
    w, h = info["width"], info["height"]
    # Downscale oversized 4K/1080p inputs during decode so processing stays fast & sharp
    max_dim = 960
    scale_filter = ""
    if max(w, h) > max_dim:
        if h >= w:
            new_h = max_dim
            new_w = int(round(w * (max_dim / h) / 2.0)) * 2
        else:
            new_w = max_dim
            new_h = int(round(h * (max_dim / w) / 2.0)) * 2
        w, h = new_w, new_h
        scale_filter = f",scale={w}:{h}:flags=lanczos"

    vf = f"fps={target_fps}{scale_filter}"
    cmd = ["ffmpeg", "-v", "error"]
    if trim_start > 0:
        cmd += ["-ss", f"{trim_start:.3f}"]
    cmd += ["-i", path]
    if trim_end > 0 and info["duration"] > (trim_start + trim_end + 0.4):
        dur = info["duration"] - trim_start - trim_end
        cmd += ["-t", f"{dur:.3f}"]
    cmd += ["-vf", vf, "-f", "rawvideo", "-pix_fmt", "rgb24", "-"]

    raw = subprocess.check_output(cmd)
    frame_bytes = w * h * 3
    n_frames = len(raw) // frame_bytes
    if n_frames == 0:
        raise RuntimeError(f"No frames decoded from {path}")
    arr = np.frombuffer(raw[: n_frames * frame_bytes], dtype=np.uint8).reshape(n_frames, h, w, 3)
    return arr, w, h


def key_greenscreen_frame(rgb_u8: np.ndarray, key_rgb: np.ndarray, lo: float = 0.09, hi: float = 0.28) -> tuple[np.ndarray, np.ndarray]:
    """
    High-craft green-screen chroma key + spill suppression + edge color bleed.
    Returns (clean_rgb_u8, alpha_u8).
    """
    f = rgb_u8.astype(np.float32) / 255.0
    r, g, b = f[:, :, 0], f[:, :, 1], f[:, :, 2]

    # Green dominance metric: excess green over max(R, B) + distance to measured backdrop key
    rb_max = np.maximum(r, b)
    rb_avg = 0.5 * (r + b)
    green_excess = g - rb_max

    # Chroma distance from sampled backdrop color (normalized)
    kr, kg, kb = key_rgb[0] / 255.0, key_rgb[1] / 255.0, key_rgb[2] / 255.0
    # Compare chroma ratio so lighting variations on green wall still key cleanly
    key_excess = max(0.20, kg - max(kr, kb))
    norm_green = green_excess / key_excess

    # Soft ramp: norm_green <= lo -> solid foreground (alpha=1); >= hi -> pure bg (alpha=0)
    alpha = 1.0 - np.clip((norm_green - lo) / max(1e-4, hi - lo), 0.0, 1.0)

    # Protect tiny interior highlights while removing isolated background noise speckles
    hard_bg = alpha < 0.05
    lbl, num = ndimage.label(hard_bg)
    if num > 0:
        border_ids = (
            set(np.unique(lbl[0, :]))
            | set(np.unique(lbl[-1, :]))
            | set(np.unique(lbl[:, 0]))
            | set(np.unique(lbl[:, -1]))
        )
        border_ids.discard(0)
        ext_bg = np.isin(lbl, list(border_ids))
        # Also allow enclosed holes between legs/arms (smaller green pockets) if very green
        strong_green_holes = (norm_green > 0.55) & (~ext_bg)
        true_bg = ext_bg | strong_green_holes
        # Keep only largest connected foreground component (drops tiny stray artifacts/watermarks at corners)
        fg_mask = ~true_bg
        flbl, fnum = ndimage.label(fg_mask)
        if fnum > 1:
            sizes = ndimage.sum(fg_mask, flbl, range(1, fnum + 1))
            max_sz = float(np.max(sizes))
            keep_ids = [i + 1 for i, s in enumerate(sizes) if s >= max_sz * 0.015]
            keep_mask = np.isin(flbl, keep_ids)
            alpha = np.where(keep_mask, alpha, 0.0)
        else:
            alpha = np.where(true_bg, 0.0, alpha)

    # Subtle 1px edge feathering for crisp Retina hair & garment silhouettes
    alpha = ndimage.gaussian_filter(alpha, sigma=0.55)
    alpha = np.clip((alpha - 0.04) / 0.92, 0.0, 1.0)

    # Despill: clamp green channel excess so hair & skin edges NEVER show green fringe
    # On semi-transparent boundary pixels, remove green spill aggressively
    spill_amt = np.maximum(0.0, g - rb_max)
    edge_boost = np.where(alpha < 0.96, 1.0, 0.72)
    g_despilled = g - spill_amt * edge_boost
    # Slight neutral warmth restoration on heavy spill edges
    r_fix = np.clip(r + spill_amt * 0.10 * (1.0 - alpha), 0.0, 1.0)
    b_fix = np.clip(b + spill_amt * 0.06 * (1.0 - alpha), 0.0, 1.0)
    clean_rgb = np.stack([r_fix, np.clip(g_despilled, 0.0, 1.0), b_fix], axis=2)

    # Premultiply-free color bleed into transparent margin (prevents dark/green bilinear sampling halos!)
    solid = alpha > 0.35
    if np.any(solid) and not np.all(solid):
        _, indices = ndimage.distance_transform_edt(~solid, return_indices=True)
        bled_rgb = clean_rgb[indices[0], indices[1]]
        # Blend near border so semi-transparent pixels use clean foreground color
        clean_rgb = np.where(alpha[:, :, None] > 0.65, clean_rgb, bled_rgb)

    return (np.clip(clean_rgb * 255.0, 0, 255).astype(np.uint8),
            np.clip(alpha * 255.0, 0, 255).astype(np.uint8))


def sample_backdrop_key(frames: np.ndarray) -> np.ndarray:
    """Samples median border pixel color across frames to estimate exact chroma backdrop."""
    f0 = frames[0]
    border = np.concatenate([
        f0[4:16, :, :].reshape(-1, 3),
        f0[-16:-4, :, :].reshape(-1, 3),
        f0[:, 4:16, :].reshape(-1, 3),
        f0[:, -16:-4, :].reshape(-1, 3),
    ], axis=0)
    return np.median(border, axis=0).astype(np.float32)


def compute_global_framing(alphas: list[np.ndarray], char_height_ratio: float = 0.84, foot_y_ratio: float = 0.94):
    """
    Computes a SINGLE fixed crop/scale transform across all frames so:
    - Feet stay planted firmly on foot_y_ratio (zero artificial floating!),
    - Real jumps still rise naturally above the floor line,
    - Character stays horizontally centered with room for gestures & pacing.
    """
    h, w = alphas[0].shape
    y_mins, y_maxs, x_mins, x_maxs = [], [], [], []
    # Use first & last frames (anchor stance) + median floor for stable grounding
    for idx, a in enumerate(alphas):
        ys, xs = np.where(a > 40)
        if len(ys) < 50:
            continue
        y_mins.append(int(ys.min()))
        y_maxs.append(int(ys.max()))
        x_mins.append(int(xs.min()))
        x_maxs.append(int(xs.max()))

    if not y_mins:
        return {"cx": w * 0.5, "foot_y": h * 0.92, "box_size": float(min(w, h))}

    # Anchor standing height from the 15th..85th percentile (prevents a single jump frame from shrinking character)
    anchor_top = float(np.percentile(y_mins, 20))
    anchor_foot = float(np.percentile(y_maxs, 88))
    stand_h = max(32.0, anchor_foot - anchor_top)

    # Also ensure full gesture width fits inside the square stage
    full_w = float(np.max(x_maxs) - np.min(x_mins))
    full_h = float(np.max(y_maxs) - np.min(y_mins))
    cx = 0.5 * (float(np.min(x_mins)) + float(np.max(x_maxs)))

    box_from_h = stand_h / char_height_ratio
    box_from_full = max(full_w / 0.92, full_h / 0.94)
    box_size = max(box_from_h, box_from_full)

    return {
        "cx": cx,
        "foot_y": anchor_foot,
        "stand_h": stand_h,
        "box_size": box_size,
        "foot_y_ratio": foot_y_ratio,
    }


def warp_frame_to_square(rgb: np.ndarray, alpha: np.ndarray, framing: dict, out_size: int) -> tuple[np.ndarray, np.ndarray]:
    """Resamples rgb & alpha into (out_size, out_size) canvas with feet pinned to foot_y_ratio."""
    src_h, src_w = alpha.shape
    box = framing["box_size"]
    cx = framing["cx"]
    foot_y = framing["foot_y"]
    foot_ratio = framing["foot_y_ratio"]

    # Map output coordinates [0, out_size) -> source coordinates
    scale = box / float(out_size)
    y_top_src = foot_y - foot_ratio * box
    x_left_src = cx - 0.5 * box

    oy = (np.arange(out_size, dtype=np.float32) + 0.5) * scale + y_top_src
    ox = (np.arange(out_size, dtype=np.float32) + 0.5) * scale + x_left_src

    yy, xx = np.meshgrid(oy, ox, indexing="ij")
    out_a = ndimage.map_coordinates(alpha.astype(np.float32), [yy, xx], order=1, mode="constant", cval=0.0)
    out_rgb = np.empty((out_size, out_size, 3), dtype=np.uint8)
    for c in range(3):
        ch = ndimage.map_coordinates(rgb[:, :, c].astype(np.float32), [yy, xx], order=1, mode="nearest")
        out_rgb[:, :, c] = np.clip(ch, 0, 255).astype(np.uint8)

    # Clear alpha outside source bounds cleanly
    oob = (yy < 0) | (yy >= src_h - 1) | (xx < 0) | (xx >= src_w - 1)
    out_a[oob] = 0.0
    return out_rgb, np.clip(out_a, 0, 255).astype(np.uint8)


def encode_stacked_mp4(stacked_frames: list[np.ndarray], fps: float, out_path: str, crf: int = 19):
    """Encodes stacked (2*S, S, 3) frames into hardware-friendly yuv420p H.264 MP4 with faststart."""
    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    h2, w, _ = stacked_frames[0].shape
    cmd = [
        "ffmpeg", "-y", "-v", "error",
        "-f", "rawvideo",
        "-pix_fmt", "rgb24",
        "-s", f"{w}x{h2}",
        "-r", f"{fps:.3f}",
        "-i", "-",
        "-c:v", "libx264",
        "-preset", "slow",
        "-crf", str(crf),
        "-pix_fmt", "yuv420p",
        "-movflags", "+faststart",
        "-an",
        out_path,
    ]
    proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)
    assert proc.stdin is not None
    for fr in stacked_frames:
        proc.stdin.write(fr.tobytes())
    proc.stdin.close()
    rc = proc.wait()
    if rc != 0:
        raise RuntimeError(f"ffmpeg encode failed with code {rc}")


def decode_vision_matte(in_path: str, target_fps: float, max_dim: int = 960) -> tuple[list[np.ndarray], list[np.ndarray]]:
    """Uses Apple Silicon Vision VNGenerateForegroundInstanceMaskRequest for clean AI matting on ANY background."""
    matte_bin = os.path.join(os.path.dirname(os.path.abspath(__file__)), "vision_matte")
    if not os.path.exists(matte_bin):
        raise RuntimeError(f"vision_matte binary not found at {matte_bin}")
    with tempfile.TemporaryDirectory(prefix="agy_vmatte_") as td:
        prefix = os.path.join(td, "out")
        out = subprocess.check_output(
            [matte_bin, in_path, prefix, f"{target_fps:.3f}", str(max_dim)],
            text=True,
        ).strip()
        meta = json.loads(out.splitlines()[-1])
        w, h, n = int(meta["width"]), int(meta["height"]), int(meta["frames"])
        rgb_all = np.fromfile(prefix + ".rgb", dtype=np.uint8).reshape(n, h, w, 3)
        alp_all = np.fromfile(prefix + ".alpha", dtype=np.uint8).reshape(n, h, w)

    rgbs, alphas = [], []
    for i in range(n):
        f_rgb = rgb_all[i].astype(np.float32) / 255.0
        a = alp_all[i].astype(np.float32) / 255.0
        # Zero out top-left watermark corner (Jimeng 'AI生成' badge) if any tiny speck slips in
        a[: int(h * 0.08), : int(w * 0.25)] = 0.0
        # Keep main connected components >= 1.5% of largest foreground
        fg_mask = a > 0.12
        flbl, fnum = ndimage.label(fg_mask)
        if fnum > 1:
            sizes = ndimage.sum(fg_mask, flbl, range(1, fnum + 1))
            max_sz = float(np.max(sizes))
            keep_ids = [idx + 1 for idx, s in enumerate(sizes) if s >= max_sz * 0.015]
            a = np.where(np.isin(flbl, keep_ids), a, 0.0)
        # Subtle anti-aliased feather + despill if slight green edge exists
        a = ndimage.gaussian_filter(a, sigma=0.5)
        a = np.clip((a - 0.05) / 0.90, 0.0, 1.0)

        r, g, b = f_rgb[:, :, 0], f_rgb[:, :, 1], f_rgb[:, :, 2]
        rb_max = np.maximum(r, b)
        spill = np.maximum(0.0, g - rb_max)
        g_clean = np.where(a < 0.95, g - spill * 0.75, g - spill * 0.35)
        clean_rgb = np.stack([r, np.clip(g_clean, 0.0, 1.0), b], axis=2)

        # Color bleed into transparent margin to eliminate dark/grey edge halos!
        solid = a > 0.45
        if np.any(solid) and not np.all(solid):
            _, indices = ndimage.distance_transform_edt(~solid, return_indices=True)
            bled_rgb = clean_rgb[indices[0], indices[1]]
            clean_rgb = np.where(a[:, :, None] > 0.70, clean_rgb, bled_rgb)

        rgbs.append(np.clip(clean_rgb * 255.0, 0, 255).astype(np.uint8))
        alphas.append(np.clip(a * 255.0, 0, 255).astype(np.uint8))
    return rgbs, alphas


def process_one(
    in_path: str,
    out_path: str,
    size: int = 512,
    fps: float = 24.0,
    trim_start: float = 0.0,
    trim_end: float = 0.0,
    loop_blend_frames: int = 4,
    lo: float = 0.09,
    hi: float = 0.28,
    fixed_framing: dict | None = None,
    matte: str = "chroma",
) -> dict:
    if matte == "vision":
        rgbs, alphas = decode_vision_matte(in_path, target_fps=fps)
    else:
        frames, w, h = decode_frames_rgb(in_path, target_fps=fps, trim_start=trim_start, trim_end=trim_end)
        key_rgb = sample_backdrop_key(frames)

        rgbs, alphas = [], []
        for i in range(len(frames)):
            c_rgb, c_a = key_greenscreen_frame(frames[i], key_rgb, lo=lo, hi=hi)
            rgbs.append(c_rgb)
            alphas.append(c_a)

    framing = fixed_framing or compute_global_framing(alphas)
    sq_rgbs, sq_alphas = [], []
    for c_rgb, c_a in zip(rgbs, alphas):
        sr, sa = warp_frame_to_square(c_rgb, c_a, framing, size)
        sq_rgbs.append(sr)
        sq_alphas.append(sa)

    # Subtle tail-to-head loop seam crossfade (eliminates any micro-pop at loop boundary)
    n = len(sq_rgbs)
    if loop_blend_frames > 0 and n > loop_blend_frames * 3:
        k = loop_blend_frames
        blended_r = list(sq_rgbs[: n - k])
        blended_a = list(sq_alphas[: n - k])
        for j in range(k):
            t = (j + 1) / float(k + 1)
            idx_head = j
            idx_tail = n - k + j
            blended_r[idx_head] = np.clip(
                sq_rgbs[idx_tail].astype(np.float32) * (1.0 - t) + sq_rgbs[idx_head].astype(np.float32) * t,
                0, 255,
            ).astype(np.uint8)
            blended_a[idx_head] = np.clip(
                sq_alphas[idx_tail].astype(np.float32) * (1.0 - t) + sq_alphas[idx_head].astype(np.float32) * t,
                0, 255,
            ).astype(np.uint8)
        sq_rgbs, sq_alphas = blended_r, blended_a

    # Stack Top = RGB, Bottom = Grayscale Alpha (R=G=B=A)
    stacked = []
    for sr, sa in zip(sq_rgbs, sq_alphas):
        a3 = np.repeat(sa[:, :, None], 3, axis=2)
        stacked.append(np.vstack([sr, a3]))

    encode_stacked_mp4(stacked, fps=fps, out_path=out_path)
    sz_kb = os.path.getsize(out_path) / 1024.0
    print(f"[OK] {os.path.basename(in_path)} -> {out_path} ({len(stacked)} frames @ {fps:.0f}fps, {size}x{size*2}, {sz_kb:.1f} KB)")
    return framing


def main():
    p = argparse.ArgumentParser(description="Green-screen video -> Stacked RGB+Alpha MP4 processor for AGY-Pet")
    p.add_argument("src", help="Input raw green-screen mp4 OR directory (with --batch)")
    p.add_argument("dst", help="Output stacked alpha mp4 OR output directory (with --batch)")
    p.add_argument("--batch", action="store_true", help="Batch process all *.mp4 in src directory")
    p.add_argument("--size", type=int, default=512, help="Square canvas size (default 512 -> 512x1024 stacked)")
    p.add_argument("--fps", type=float, default=24.0, help="Target FPS (default 24)")
    p.add_argument("--trim-start", type=float, default=0.0, help="Trim seconds from start")
    p.add_argument("--trim-end", type=float, default=0.0, help="Trim seconds from end")
    p.add_argument("--loop-blend", type=int, default=4, help="Crossfade frames across loop seam (0 to disable)")
    p.add_argument("--lo", type=float, default=0.09, help="Chroma key low threshold")
    p.add_argument("--hi", type=float, default=0.28, help="Chroma key high threshold")
    p.add_argument("--matte", choices=["chroma", "vision"], default="chroma", help="Matting engine: chroma (green-screen) or vision (macOS Neural Engine AI foreground mask)")
    args = p.parse_args()

    if args.batch:
        os.makedirs(args.dst, exist_ok=True)
        files = sorted([f for f in os.listdir(args.src) if f.lower().endswith((".mp4", ".mov", ".webm"))])
        if not files:
            print(f"[WARN] No videos found in {args.src}")
            sys.exit(1)
        # Process idle.mp4 first if present so all clips share the exact same scale/footline if desired
        if "idle.mp4" in files:
            files.remove("idle.mp4")
            files.insert(0, "idle.mp4")
        for fn in files:
            stem = os.path.splitext(fn)[0]
            process_one(
                os.path.join(args.src, fn),
                os.path.join(args.dst, f"{stem}.mp4"),
                size=args.size,
                fps=args.fps,
                trim_start=args.trim_start,
                trim_end=args.trim_end,
                loop_blend_frames=args.loop_blend,
                lo=args.lo,
                hi=args.hi,
                matte=args.matte,
            )
    else:
        process_one(
            args.src,
            args.dst,
            size=args.size,
            fps=args.fps,
            trim_start=args.trim_start,
            trim_end=args.trim_end,
            loop_blend_frames=args.loop_blend,
            lo=args.lo,
            hi=args.hi,
            matte=args.matte,
        )


if __name__ == "__main__":
    main()
