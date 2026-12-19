#!/usr/bin/env python3
"""Segment packs/doubao-hanpi/preview.png (+ blink/mouth sprites) into clean,
feathered, gap-free RGBA body-part sprites for the open-source C1 Spine-style
2D skeletal rig, C2 Live2D-style mesh rig, and D2 3D UV-projected face rig.

Uses only stdlib + numpy + scipy + ffmpeg (zero PIL dependency).
"""

from __future__ import annotations

import json
import struct
import subprocess
import zlib
from pathlib import Path

import numpy as np
from scipy import ndimage

ROOT = Path(__file__).resolve().parent.parent
SRC_IDLE = ROOT / "packs" / "doubao-hanpi" / "preview.png"
SRC_BLINK = ROOT / "packs" / "doubao-hanpi" / "sprites" / "idle_blink.png"
SRC_MOUTH = ROOT / "packs" / "doubao-hanpi" / "sprites" / "speaking_mouth.png"
OUT_DIR = ROOT / "packs" / "_lab" / "doubao_rig"
QA_PNG = Path(
    "/Users/penghao/.gemini/antigravity/brain/65fdb998-de2a-4398-bcc6-bfc950c941f7/doubao_rig_parts_qa.png"
)


def load_rgba(path: Path, size: int = 512) -> np.ndarray:
    raw = subprocess.check_output(
        ["ffmpeg", "-v", "error", "-i", str(path), "-f", "rawvideo", "-pix_fmt", "rgba", "-"]
    )
    return np.frombuffer(raw, np.uint8).reshape(size, size, 4).copy()


def write_png(path: Path, rgba: np.ndarray) -> None:
    h, w, c = rgba.shape
    assert c == 4
    raw_rows = b"".join(b"\x00" + rgba[y].tobytes() for y in range(h))

    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw_rows, 6)) + chunk(b"IEND", b"")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(png)


def soft_mask(binary: np.ndarray, sigma: float = 1.6) -> np.ndarray:
    return np.clip(ndimage.gaussian_filter(binary.astype(np.float32), sigma=sigma), 0.0, 1.0)


def apply_mask(src: np.ndarray, mask: np.ndarray) -> np.ndarray:
    out = src.copy()
    out[:, :, 3] = np.clip(src[:, :, 3].astype(np.float32) * mask, 0, 255).astype(np.uint8)
    return out


def inpaint_navy_sweatshirt(src: np.ndarray, hole_mask: np.ndarray, valid_mask: np.ndarray) -> np.ndarray:
    """Replace pixels in hole_mask (e.g. hanging red scarf over navy sweatshirt) with smooth
    horizontal/nearest-valid navy sweatshirt shading + subtle fabric grain."""
    out = src.copy()
    if not np.any(hole_mask):
        return out
    # Fill each channel by nearest valid sweatshirt pixel, then smooth softly so shading matches seamlessly
    valid_cloth = valid_mask & (~hole_mask)
    if not np.any(valid_cloth):
        return out
    _, indices = ndimage.distance_transform_edt(~valid_cloth, return_indices=True)
    filled = out.copy()
    for ch in range(3):
        nearest = out[:, :, ch][indices[0], indices[1]].astype(np.float32)
        smooth = ndimage.gaussian_filter(nearest, sigma=6.0)
        # Keep realistic slight vertical shadow gradient from the sweatshirt
        filled[:, :, ch] = np.clip(smooth, 0, 255).astype(np.uint8)

    blend = soft_mask(hole_mask, sigma=2.0)[:, :, None]
    for ch in range(3):
        out[:, :, ch] = np.clip(
            out[:, :, ch].astype(np.float32) * (1.0 - blend[:, :, 0])
            + filled[:, :, ch].astype(np.float32) * blend[:, :, 0],
            0,
            255,
        ).astype(np.uint8)
    return out


def main() -> None:
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    idle = load_rgba(SRC_IDLE)
    blink = load_rgba(SRC_BLINK)
    mouth = load_rgba(SRC_MOUTH)

    h, w = 512, 512
    Y, X = np.mgrid[0:h, 0:w]
    r, g, b, a = idle[:, :, 0], idle[:, :, 1], idle[:, :, 2], idle[:, :, 3]
    fg = a > 20

    # 1) Red scarf detection: strictly saturated crimson wool (excludes rosy chin skin where g>100, b>95)
    red_raw = (
        fg
        & (r.astype(int) - g.astype(int) > 68)
        & (r.astype(int) - b.astype(int) > 68)
        & (r > 95)
        & (g < 88)
        & (b < 88)
        & (Y >= 182)
        & (Y <= 346)
        & (X >= 174)
        & (X <= 342)
    )
    red_mask = ndimage.binary_closing(red_raw, iterations=3)
    red_mask = ndimage.binary_fill_holes(red_mask)
    labeled, nlab = ndimage.label(red_mask)
    if nlab > 0:
        sizes = ndimage.sum(red_mask, labeled, range(1, nlab + 1))
        main_lab = int(np.argmax(sizes)) + 1
        red_mask = labeled == main_lab

    # Split scarf into Collar (upper wrap) vs Hanging Tail (viewer-left dangling flap y > 246, x < 254)
    tail_split_y = 248.0 + 0.08 * (X - 215.0)
    scarf_tail_bin = red_mask & (Y >= tail_split_y) & (X <= 254)
    scarf_tail_overlap = red_mask & (Y >= tail_split_y - 14) & (Y < tail_split_y + 2) & (X >= 186) & (X <= 248)
    scarf_tail_m = soft_mask(scarf_tail_bin | scarf_tail_overlap, sigma=1.1)
    scarf_collar_m = soft_mask(red_mask & (~scarf_tail_bin), sigma=1.1)

    # 2) Head + bob hair: everything above scarf collar, excluding dark navy sweatshirt shoulders
    navy_cloth = (r < 68) & (g < 74) & (b < 96) & (b.astype(int) >= r.astype(int) + 4)
    head_cut_y = 216.0 + 14.0 * np.exp(-((X - 186.0) / 34.0) ** 2) + 8.0 * np.exp(-((X - 330.0) / 28.0) ** 2)
    head_bin = fg & (Y <= head_cut_y) & (~red_mask) & (~(navy_cloth & (Y > 192)))
    head_bin &= (X >= 160) & (X <= 356)
    # Keep only the main connected head component (removes any tiny stray shoulder specks)
    hl, hn = ndimage.label(head_bin)
    if hn > 1:
        hsizes = ndimage.sum(head_bin, hl, range(1, hn + 1))
        head_bin = hl == (int(np.argmax(hsizes)) + 1)
    head_m = soft_mask(head_bin, sigma=1.2)

    # 3) Arms (viewer-left and viewer-right) with smooth rounded shoulder overlap caps
    arm_l_cut_x = np.where(
        Y < 226,
        178.0,
        np.where(Y < 344, 178.0 - (Y - 226.0) * (15.0 / 118.0), 163.0),
    )
    arm_l_cap = ((X - 176.0) ** 2 + (Y - 246.0) ** 2) <= (22.0 ** 2)
    arm_l_bin = fg & (Y >= 216) & (Y <= 394) & ((X <= arm_l_cut_x) | arm_l_cap) & (~red_mask) & (~head_bin)
    arm_l_m = soft_mask(arm_l_bin, sigma=1.5)

    arm_r_cut_x = np.where(
        Y < 226,
        334.0,
        np.where(Y < 348, 334.0 + (Y - 226.0) * (15.0 / 122.0), 349.0),
    )
    arm_r_cap = ((X - 336.0) ** 2 + (Y - 246.0) ** 2) <= (22.0 ** 2)
    arm_r_bin = fg & (Y >= 216) & (Y <= 394) & ((X >= arm_r_cut_x) | arm_r_cap) & (~red_mask) & (~head_bin)
    arm_r_m = soft_mask(arm_r_bin, sigma=1.5)

    # 4) Torso (navy sweatshirt): between arms, from neck/collar down to sweatshirt hem (y ≈ 384)
    torso_left_x = np.where(Y < 344, 172.0 - (Y - 224.0) * (10.0 / 120.0), 162.0)
    torso_right_x = np.where(Y < 348, 340.0 + (Y - 224.0) * (10.0 / 124.0), 350.0)
    torso_bin = fg & (Y >= 210) & (Y <= 386) & (X >= torso_left_x) & (X <= torso_right_x) & (~head_bin)
    sweatshirt_valid = torso_bin & (~red_mask) & (Y >= 224) & (Y <= 372)
    white_doodle = (r > 150) & (g > 150) & (b > 150) & (Y > 258) & (Y < 294) & (X > 290) & (X < 332)
    sweatshirt_valid &= ~white_doodle
    torso_repaired = inpaint_navy_sweatshirt(idle, ndimage.binary_dilation(red_mask, iterations=3) & torso_bin, sweatshirt_valid)
    torso_m = soft_mask(torso_bin, sigma=1.6)

    # 5) Legs + Sneakers with rounded top hip caps extending under sweatshirt hem so kicking/lounging shows zero flat seam
    leg_l_hip = (((X - 214.0) / 48.0) ** 2 + ((Y - 384.0) / 22.0) ** 2) <= 1.0
    leg_r_hip = (((X - 298.0) / 48.0) ** 2 + ((Y - 384.0) / 22.0) ** 2) <= 1.0
    leg_l_bin = fg & (((Y >= 384) & (X >= 162) & (X <= 257)) | (leg_l_hip & (Y >= 360) & (X <= 257)))
    leg_r_bin = fg & (((Y >= 384) & (X >= 255) & (X <= 350)) | (leg_r_hip & (Y >= 360) & (X >= 255)))
    leg_l_m = soft_mask(leg_l_bin, sigma=1.4)
    leg_r_m = soft_mask(leg_r_bin, sigma=1.4)

    # Save all clean RGBA layers
    parts = {
        "full.png": idle,
        "head.png": apply_mask(idle, head_m),
        "head_blink.png": apply_mask(blink, head_m),
        "head_mouth.png": apply_mask(mouth, head_m),
        "scarf_collar.png": apply_mask(idle, scarf_collar_m),
        "scarf_tail.png": apply_mask(idle, scarf_tail_m),
        "torso.png": apply_mask(torso_repaired, torso_m),
        "arm_L.png": apply_mask(idle, arm_l_m),
        "arm_R.png": apply_mask(idle, arm_r_m),
        "leg_L.png": apply_mask(idle, leg_l_m),
        "leg_R.png": apply_mask(idle, leg_r_m),
    }

    for fname, img in parts.items():
        write_png(OUT_DIR / fname, img)

    # Write rig metadata (exact pixel pivots in 512x512 space)
    meta = {
        "width": 512,
        "height": 512,
        "pivots": {
            "root": [256, 476],
            "hips": [256, 376],
            "torso": [256, 368],
            "neck": [256, 212],
            "head": [256, 206],
            "scarfCollar": [256, 222],
            "scarfTail": [216, 246],
            "armL": [174, 236],
            "armR": [338, 236],
            "legL": [216, 382],
            "legR": [296, 382],
        },
        "eyes": {
            "left": [240, 116],
            "right": [313, 124],
        },
        "mouth": [266, 162],
        "droolOrigin": [278, 166],
    }
    (OUT_DIR / "rig.json").write_text(json.dumps(meta, indent=2), encoding="utf-8")

    # Build a 4x2 QA contact sheet on light checkerboard so we can visually inspect every single cut part
    qa_names = ["head.png", "scarf_collar.png", "scarf_tail.png", "torso.png", "arm_L.png", "arm_R.png", "leg_L.png", "leg_R.png"]
    cell = 256
    sheet = np.zeros((cell * 2, cell * 4, 4), dtype=np.uint8)
    cy, cx = np.mgrid[0 : cell * 2, 0 : cell * 4]
    checker = (((cx // 16) + (cy // 16)) % 2 == 0)
    bg_val = np.where(checker, 235, 212).astype(np.uint8)
    sheet[:, :, 0] = bg_val
    sheet[:, :, 1] = bg_val
    sheet[:, :, 2] = bg_val
    sheet[:, :, 3] = 255

    for idx, name in enumerate(qa_names):
        im = parts[name][::2, ::2]  # downsample 512 -> 256
        r0 = (idx // 4) * cell
        c0 = (idx % 4) * cell
        al = im[:, :, 3:4].astype(np.float32) / 255.0
        patch = sheet[r0 : r0 + cell, c0 : c0 + cell, :3].astype(np.float32)
        comp = im[:, :, :3].astype(np.float32) * al + patch * (1.0 - al)
        sheet[r0 : r0 + cell, c0 : c0 + cell, :3] = np.clip(comp, 0, 255).astype(np.uint8)

    write_png(QA_PNG, sheet)
    total_kb = sum((OUT_DIR / n).stat().st_size for n in parts) / 1024.0
    print(f"Built {len(parts)} rig assets in {OUT_DIR} (total {total_kb:.1f} KB). QA sheet -> {QA_PNG}")


if __name__ == "__main__":
    main()
