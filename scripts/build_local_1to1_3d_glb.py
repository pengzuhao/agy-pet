#!/usr/bin/env python3
"""
100% Local, Zero-Paid-API 1:1 4-View Volumetric 3D Skinned GLB & 12-State Skeletal Animation Builder.
Reconstructs watertight 3D volumetric character meshes + aligned front/back dual-hemisphere color-bleed
PNG texture atlases + 21-bone humanoid glTF 2.0 skinning + 12 seamless 3D skeletal AnimationClips
directly from our 6 authentic character 4-view turnaround sheets.
"""
import json
import math
import os
import struct
import zlib
import numpy as np
from scipy import ndimage
from motion_choreography import build_20_character_animations, sync_pack_manifests

RAW_DIR = os.environ.get("AGY_MV_RAW_DIR", "/tmp/agy_mv_raw")
PACKS_DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "packs")
IMG_S = 896
GRID_N = 208  # High-craft ~36k vertices / ~70k smooth 3D triangles per character

CHAR_SPECS = {
    "dafeiyu": {
        "height_m": 1.20,
        "head_frac": 0.53,
        "hip_y": 0.29,
        "crotch_y": 0.22,
        "depth_scale": 0.86,
        "style": "moe",
        "connected_sleeve": True,
        "is_gown_or_skirt": True,
        "has_wings": False,
        "tail_side": "right_viewer_left",  # viewer's left (-X in char space)
    },
    "doujie-heisi": {
        "height_m": 1.66,
        "head_frac": 0.16,
        "hip_y": 0.51,
        "crotch_y": 0.45,
        "depth_scale": 0.72,
        "style": "ojou",
        "connected_sleeve": False,
        "is_gown_or_skirt": False,
        "has_wings": False,
        "tail_side": None,
    },
    "claude-ojou": {
        "height_m": 1.63,
        "head_frac": 0.17,
        "hip_y": 0.52,
        "crotch_y": 0.20,
        "depth_scale": 0.76,
        "style": "ojou",
        "connected_sleeve": True,
        "wide_bell_sleeve": True,
        "is_gown_or_skirt": True,
        "holds_chest_item_right": True,
        "has_wings": False,
        "tail_side": None,
    },
    "gpt-dragon": {
        "height_m": 1.68,
        "head_frac": 0.17,
        "hip_y": 0.53,
        "crotch_y": 0.21,
        "depth_scale": 0.74,
        "style": "ojou",
        "connected_sleeve": True,
        "is_gown_or_skirt": True,
        "has_wings": True,
        "tail_side": "left_viewer_right",  # coiled silver dragon tail on viewer's right (+X)
    },
    "doubao-hanpi": {
        "height_m": 1.22,
        "head_frac": 0.40,
        "hip_y": 0.31,
        "crotch_y": 0.19,
        "depth_scale": 0.90,
        "style": "silly",
        "connected_sleeve": False,
        "is_gown_or_skirt": False,
        "has_wings": False,
        "tail_side": None,
    },
    "gemini-chan": {
        "height_m": 1.20,
        "head_frac": 0.49,
        "hip_y": 0.29,
        "crotch_y": 0.23,
        "depth_scale": 0.84,
        "style": "moe",
        "connected_sleeve": True,
        "is_gown_or_skirt": True,
        "has_wings": False,
        "tail_side": "left_viewer_right",  # viewer's right (+X in char space)
    },
}

BONE_DEFS = [
    ("Hips", -1),            # 0
    ("Spine", 0),            # 1
    ("Chest", 1),            # 2
    ("UpperChest", 2),       # 3
    ("Neck", 3),             # 4
    ("Head", 4),             # 5
    ("LeftShoulder", 3),     # 6
    ("LeftUpperArm", 6),     # 7
    ("LeftLowerArm", 7),     # 8
    ("LeftHand", 8),         # 9
    ("RightShoulder", 3),    # 10
    ("RightUpperArm", 10),   # 11
    ("RightLowerArm", 11),   # 12
    ("RightHand", 12),       # 13
    ("LeftUpperLeg", 0),     # 14
    ("LeftLowerLeg", 14),    # 15
    ("LeftFoot", 15),        # 16
    ("RightUpperLeg", 0),    # 17
    ("RightLowerLeg", 17),   # 18
    ("RightFoot", 18),       # 19
    ("Tail", 0),             # 20
    ("LeftWing", 3),         # 21
    ("RightWing", 3),        # 22
]
BONE_IDX = {name: i for i, (name, _) in enumerate(BONE_DEFS)}


def encode_png_rgb(rgb_uint8):
    """Lossless pure-Python PNG24 encoder using zlib + struct (zero PIL dependency)."""
    h, w, _ = rgb_uint8.shape
    raw_rows = np.hstack([np.zeros((h, 1), dtype=np.uint8), rgb_uint8.reshape(h, w * 3)]).tobytes()
    compressed = zlib.compress(raw_rows, level=6)

    def chunk(tag, data):
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", compressed) + chunk(b"IEND", b"")


def load_view_rgb(target, view):
    path = os.path.join(RAW_DIR, target, f"{view}.rgba")
    if not os.path.exists(path):
        return None
    arr = np.fromfile(path, dtype=np.uint8).reshape(IMG_S, IMG_S, 4)[:, :, :3]
    return arr


def segment_foreground(rgb, carve_enclosed_holes=True):
    """Exterior border-connected flood-fill + enclosed studio-white hole carving (armpits, knee gaps, hair loops)."""
    f = rgb.astype(np.float32)
    is_bg_cand = (f[:, :, 0] >= 245) & (f[:, :, 1] >= 245) & (f[:, :, 2] >= 245) & (
        (f.max(axis=2) - f.min(axis=2)) <= 9
    )
    lbl, num_bg = ndimage.label(is_bg_cand)
    border_ids = (
        set(np.unique(lbl[0, :]))
        | set(np.unique(lbl[-1, :]))
        | set(np.unique(lbl[:, 0]))
        | set(np.unique(lbl[:, -1]))
    )
    border_ids.discard(0)
    bg = np.isin(lbl, list(border_ids))

    # Carve out enclosed pure-white studio background pockets trapped inside hair curls, armpits, or between knees
    # (while preserving genuine white clothing/porcelain whose surrounding rim is bright cream/lace > 165 luma!).
    if carve_enclosed_holes and num_bg > len(border_ids):
        luma = f.mean(axis=2)
        pure_white = (f[:, :, 0] >= 250) & (f[:, :, 1] >= 250) & (f[:, :, 2] >= 250) & (
            (f.max(axis=2) - f.min(axis=2)) <= 5
        )
        hlbl, hnum = ndimage.label(pure_white & (~bg))
        for hid in range(1, hnum + 1):
            comp = hlbl == hid
            area = int(comp.sum())
            if area < 14 or area > 4500:
                continue
            rim = ndimage.binary_dilation(comp, iterations=3) & (~comp) & (~bg)
            if rim.sum() > 8 and float(luma[rim].mean()) < 162.0:
                bg |= comp

    fg = ~bg
    # Keep largest connected component(s) > 150 px to drop stray dust specks
    flbl, fn = ndimage.label(fg)
    if fn > 1:
        sizes = ndimage.sum(fg, flbl, range(1, fn + 1))
        keep = [i + 1 for i, s in enumerate(sizes) if s >= 150]
        fg = np.isin(flbl, keep)
    fg = ndimage.binary_closing(fg, iterations=1)
    return fg


def dilate_color_bleed(rgb, fg_mask):
    """Replaces all exterior & 8px anti-aliased white-halo rim pixels with deep interior RGB (zero white side-wall barcode!)."""
    core_fg = ndimage.binary_erosion(fg_mask, iterations=8)
    # Also strip residual bright anti-aliasing halo pixels near silhouette boundary when adjacent interior is dark
    f = rgb.astype(np.float32)
    luma = f.mean(axis=2)
    deep_fg = ndimage.binary_erosion(fg_mask, iterations=14)
    if deep_fg.sum() > 500:
        _, deep_idx = ndimage.distance_transform_edt(~deep_fg, return_indices=True)
        deep_luma = luma[deep_idx[0], deep_idx[1]]
        near_rim = fg_mask & (~deep_fg)
        halo_px = near_rim & (luma > 215.0) & (deep_luma < 155.0)
        core_fg = core_fg & (~halo_px)
    if core_fg.sum() < 500:
        core_fg = ndimage.binary_erosion(fg_mask, iterations=4)
    if core_fg.sum() < 500:
        core_fg = fg_mask
    _, indices = ndimage.distance_transform_edt(~core_fg, return_indices=True)
    out = rgb[indices[0], indices[1]]
    return out


def align_back_to_front(front_fg, back_rgb, back_fg):
    """Flips back view into character (+X=char left) frame and per-row aligns horizontal spans to front_fg."""
    b_rgb = back_rgb[:, ::-1, :].copy()
    b_fg = back_fg[:, ::-1].copy()
    bleed_b = dilate_color_bleed(b_rgb, b_fg)
    aligned = bleed_b.copy()
    cols = np.arange(IMG_S, dtype=np.float32)

    for r in range(IMG_S):
        fx = np.where(front_fg[r])[0]
        bx = np.where(b_fg[r])[0]
        if len(fx) < 4 or len(bx) < 4:
            continue
        f0, f1 = float(fx[0]), float(fx[-1])
        b0, b1 = float(bx[0]), float(bx[-1])
        if f1 - f0 < 3 or b1 - b0 < 3:
            continue
        # Map front row coordinate x in [f0, f1] -> back coordinate u in [b0, b1]
        t = (cols - f0) / (f1 - f0)
        u = np.clip(b0 + t * (b1 - b0), 0, IMG_S - 1)
        u0 = np.floor(u).astype(np.int32)
        u1 = np.minimum(u0 + 1, IMG_S - 1)
        w = (u - u0)[:, None]
        aligned[r] = np.clip((1.0 - w) * bleed_b[r, u0] + w * bleed_b[r, u1], 0, 255).astype(np.uint8)

    return aligned


def compute_side_depth_profile(left_rgb, y_min, y_max, px_to_m):
    """Extracts smooth front/back Z-depth thickness profile (in meters) across normalized Y from left.rgba."""
    n_bins = 256
    if left_rgb is None:
        return np.full(n_bins, 0.24, dtype=np.float32)
    l_fg = segment_foreground(left_rgb)
    rows = np.linspace(y_max, y_min, n_bins).astype(np.int32)  # index 0 = feet (y=0), index -1 = head top (y=1)
    spans = np.zeros(n_bins, dtype=np.float32)
    for i, r in enumerate(np.clip(rows, 0, IMG_S - 1)):
        xs = np.where(l_fg[r])[0]
        if len(xs) >= 2:
            spans[i] = (xs[-1] - xs[0]) * px_to_m
    # Fill zeros by nearest non-zero and smooth
    nz = np.where(spans > 0.01)[0]
    if len(nz) > 2:
        spans = np.interp(np.arange(n_bins), nz, spans[nz]).astype(np.float32)
    else:
        spans[:] = 0.24
    spans = ndimage.gaussian_filter1d(spans, sigma=7.0)
    return np.clip(spans, 0.06, 0.52)


def taubin_smooth_mesh(positions, faces, iterations=5, lam=0.45, mu=-0.47):
    """Volume-preserving Taubin lambda-mu 3D surface smoothing (removes grid facets without shrinking limbs!)."""
    n_verts = len(positions)
    # Build vertex adjacency CSR-style edge list
    e0 = np.concatenate([faces[:, 0], faces[:, 1], faces[:, 2], faces[:, 1], faces[:, 2], faces[:, 0]])
    e1 = np.concatenate([faces[:, 1], faces[:, 2], faces[:, 0], faces[:, 0], faces[:, 1], faces[:, 2]])
    deg = np.bincount(e0, minlength=n_verts).astype(np.float32)
    deg_safe = np.maximum(deg, 1.0)[:, None]

    pos = positions.copy()
    for _ in range(iterations):
        for step_factor in (lam, mu):
            acc = np.zeros_like(pos)
            np.add.at(acc, e0, pos[e1])
            mean_nbr = acc / deg_safe
            delta = mean_nbr - pos
            # Smooth Z strongly and X/Y gently so texture UV registration stays razor-sharp!
            pos[:, 0] += step_factor * 0.42 * delta[:, 0]
            pos[:, 1] += step_factor * 0.42 * delta[:, 1]
            pos[:, 2] += step_factor * 0.95 * delta[:, 2]
    return pos


def compute_vertex_normals(positions, faces, weld_pairs=None):
    """Computes smooth area-weighted vertex normals, welding front/back rim seam normals for round 3D edges."""
    v0 = positions[faces[:, 0]]
    v1 = positions[faces[:, 1]]
    v2 = positions[faces[:, 2]]
    fn = np.cross(v1 - v0, v2 - v0)
    vn = np.zeros_like(positions)
    np.add.at(vn, faces[:, 0], fn)
    np.add.at(vn, faces[:, 1], fn)
    np.add.at(vn, faces[:, 2], fn)
    if weld_pairs is not None and len(weld_pairs) > 0:
        fa = weld_pairs[:, 0]
        ba = weld_pairs[:, 1]
        summed = vn[fa] + vn[ba]
        vn[fa] = summed
        vn[ba] = summed
    norms = np.linalg.norm(vn, axis=1, keepdims=True)
    vn = vn / np.maximum(norms, 1e-8)
    return vn.astype(np.float32)


def build_volumetric_mesh(target, height_m, depth_scale, is_prop=False, spec=None):
    """Reconstructs watertight front+back volumetric 3D mesh + 1792x896 seamless PNG texture atlas."""
    front_rgb = load_view_rgb(target, "front")
    back_rgb = load_view_rgb(target, "back")
    left_rgb = load_view_rgb(target, "left")
    if back_rgb is None:
        back_rgb = front_rgb[:, ::-1, :].copy()

    fg_896 = segment_foreground(front_rgb, carve_enclosed_holes=(not is_prop))
    back_fg_896 = segment_foreground(back_rgb, carve_enclosed_holes=(not is_prop))

    bleed_front = dilate_color_bleed(front_rgb, fg_896)
    aligned_back = align_back_to_front(fg_896, back_rgb, back_fg_896)
    # Smoothly blend back-hemisphere outer bevel (0..28px from silhouette rim) into bleed_front
    # so 3D side turns (-45°..+45°) have 100% C1-continuous color across the front/back welded seam (zero barcode streaks!).
    edt_px = ndimage.distance_transform_edt(fg_896).astype(np.float32)
    w_rim = (np.clip(1.0 - edt_px / 28.0, 0.0, 1.0) ** 1.5)[:, :, None]
    seamless_back = np.clip((1.0 - w_rim) * aligned_back.astype(np.float32) + w_rim * bleed_front.astype(np.float32), 0, 255).astype(np.uint8)
    atlas_rgb = np.concatenate([bleed_front, seamless_back], axis=1)  # 896 x 1792 x 3
    png_bytes = encode_png_rgb(atlas_rgb)

    ys, xs = np.where(fg_896)
    y_min, y_max = int(ys.min()), int(ys.max())
    x_min, x_max = int(xs.min()), int(xs.max())
    x_center = 0.5 * (x_min + x_max)
    span_y_px = max(1.0, float(y_max - y_min))
    px_to_m = height_m / span_y_px

    # Sample foreground onto GRID_N x GRID_N over padded bbox
    pad = 4
    r0, r1 = max(0, y_min - pad), min(IMG_S - 1, y_max + pad)
    c0, c1 = max(0, x_min - pad), min(IMG_S - 1, x_max + pad)
    grid_rows = np.linspace(r0, r1, GRID_N)
    grid_cols = np.linspace(c0, c1, GRID_N)
    rr = np.round(grid_rows).astype(np.int32)
    cc = np.round(grid_cols).astype(np.int32)
    mask = fg_896[np.ix_(rr, cc)]
    # Clean single connected manifold mask on grid
    mask = ndimage.binary_closing(mask, iterations=1)

    # Distance transform in meters
    dy_m = ((r1 - r0) / (GRID_N - 1)) * px_to_m
    dx_m = ((c1 - c0) / (GRID_N - 1)) * px_to_m
    edt_m = ndimage.distance_transform_edt(mask, sampling=(dy_m, dx_m)).astype(np.float32)

    # Local medial part radius (so thin arms inflate into circular cylinders while torso/head inflate into plump ellipsoids!)
    win = max(7, int(round(0.11 * height_m / max(dx_m, 1e-4))))
    local_r = ndimage.maximum_filter(edt_m, size=win)
    local_r = ndimage.gaussian_filter(local_r, sigma=3.5)

    # Calibrate against real side-view depth profile
    side_prof = compute_side_depth_profile(left_rgb, y_min, y_max, px_to_m)
    # Normalized y in [0, 1] for each grid row
    y_m_rows = (y_max - grid_rows) * px_to_m
    y_norm_rows = np.clip(y_m_rows / max(height_m, 1e-4), 0.0, 1.0)
    max_half_depth_row = 0.5 * np.interp(y_norm_rows, np.linspace(0, 1, len(side_prof)), side_prof) * depth_scale
    if is_prop:
        # Cylindrical rice cooker pot: full round depth equal to half-width!
        half_w = 0.5 * (x_max - x_min) * px_to_m * 0.92
        cap_r = np.minimum(local_r * 1.35, half_w)
    else:
        cap_r = np.minimum(local_r * 1.28, max_half_depth_row[:, None])

    t = np.clip(edt_m / np.maximum(local_r, 1e-4), 0.0, 1.0)
    dome = cap_r * np.sqrt(np.clip(2.0 * t - t * t, 0.0, 1.0))

    # Non-negative highlight surface relief (never digs dark-ink chin outlines into -Z trenches!)
    f_luma = bleed_front[np.ix_(rr, cc)].astype(np.float32).mean(axis=2) / 255.0
    b_luma = aligned_back[np.ix_(rr, cc)].astype(np.float32).mean(axis=2) / 255.0
    f_detail = np.maximum(0.0, f_luma - ndimage.gaussian_filter(f_luma, sigma=4.0)) * (0.008 * height_m) * np.sqrt(t)
    b_detail = np.maximum(0.0, b_luma - ndimage.gaussian_filter(b_luma, sigma=4.0)) * (0.006 * height_m) * np.sqrt(t)

    # Gentle natural spinal 3D posture curve + smooth central-face-only chin prominence (zero side-hair Z shelf!)
    if is_prop:
        z_mid = np.zeros_like(dome)
        head_prom = 0.0
    else:
        yn = y_norm_rows[:, None]
        z_spine = 0.010 * height_m * np.sin(yn * math.pi * 1.4)
        z_mid = z_spine * np.ones_like(dome)
        neck_yn = 1.0 - float((spec or {}).get("head_frac", 0.45))
        s_head = np.clip((yn - (neck_yn - 0.01)) / 0.085, 0.0, 1.0)
        half_w_px = max(12.0, 0.5 * float(x_max - x_min))
        x_norm_cols = ((grid_cols - x_center) / half_w_px)[None, :]
        central_face_bell = np.exp(-((x_norm_cols / 0.34) ** 2))
        head_prom = (s_head * s_head * (3.0 - 2.0 * s_head)) * central_face_bell * (0.018 * height_m) * np.sqrt(t)

    interior = ndimage.binary_erosion(mask, iterations=1)
    boundary = mask & (~interior)

    z_front = np.where(boundary, z_mid, z_mid + dome + f_detail + head_prom)
    z_back = np.where(boundary, z_mid, z_mid - (0.92 * dome + b_detail))

    # Build vertex arrays for active cells (quads where all 4 corners or >=3 corners are in mask)
    # Using active mask vertices directly:
    f_idx = np.full((GRID_N, GRID_N), -1, dtype=np.int32)
    b_idx = np.full((GRID_N, GRID_N), -1, dtype=np.int32)

    active_rc = np.argwhere(mask)
    n_mask = len(active_rc)
    r_arr = active_rc[:, 0]
    c_arr = active_rc[:, 1]

    img_r = grid_rows[r_arr]
    img_c = grid_cols[c_arr]
    vx = ((img_c - x_center) * px_to_m).astype(np.float32)
    vy = np.maximum(0.0, (y_max - img_r) * px_to_m).astype(np.float32)

    # Front UVs map to left half [0..0.5] of 1792x896 atlas; Back UVs map to right half [0.5..1.0]
    u_front = (img_c / (2.0 * (IMG_S - 1))).astype(np.float32)
    u_back = (0.5 + img_c / (2.0 * (IMG_S - 1))).astype(np.float32)
    v_uv = (img_r / (IMG_S - 1)).astype(np.float32)

    f_idx[r_arr, c_arr] = np.arange(n_mask, dtype=np.int32)
    b_idx[r_arr, c_arr] = np.arange(n_mask, 2 * n_mask, dtype=np.int32)

    pos_f = np.stack([vx, vy, z_front[r_arr, c_arr].astype(np.float32)], axis=1)
    pos_b = np.stack([vx, vy, z_back[r_arr, c_arr].astype(np.float32)], axis=1)
    positions = np.vstack([pos_f, pos_b])

    uv_f = np.stack([u_front, v_uv], axis=1)
    uv_b = np.stack([u_back, v_uv], axis=1)
    uvs = np.vstack([uv_f, uv_b])

    # Build triangles across every 2x2 cell where >=3 vertices are in mask (eliminates staircase notches!)
    m00 = mask[:-1, :-1]
    m10 = mask[1:, :-1]   # lower row (smaller Y!)
    m01 = mask[:-1, 1:]   # right col (larger X!)
    m11 = mask[1:, 1:]

    faces_f = []
    faces_b = []

    # Note: row index increases DOWNWARD (-Y), col index increases RIGHTWARD (+X)!
    # Top-Left=(r,c), Top-Right=(r,c+1), Bot-Left=(r+1,c), Bot-Right=(r+1,c+1)
    # Looking from +Z (+X right, +Y up): CCW order is Bot-Left -> Bot-Right -> Top-Right -> Top-Left!
    full_q = m00 & m10 & m01 & m11
    qr, qc = np.where(full_q)
    tl_f, tr_f, bl_f, br_f = f_idx[qr, qc], f_idx[qr, qc + 1], f_idx[qr + 1, qc], f_idx[qr + 1, qc + 1]
    faces_f.append(np.stack([bl_f, br_f, tr_f], axis=1))
    faces_f.append(np.stack([bl_f, tr_f, tl_f], axis=1))

    tl_b, tr_b, bl_b, br_b = b_idx[qr, qc], b_idx[qr, qc + 1], b_idx[qr + 1, qc], b_idx[qr + 1, qc + 1]
    faces_b.append(np.stack([bl_b, tr_b, br_b], axis=1))
    faces_b.append(np.stack([bl_b, tl_b, tr_b], axis=1))

    # Diagonal 3-corner boundary triangles for smooth diagonal silhouettes!
    for cond, tri_f_fn, tri_b_fn in [
        ((~m00) & m10 & m01 & m11,
         lambda r, c: (f_idx[r + 1, c], f_idx[r + 1, c + 1], f_idx[r, c + 1]),
         lambda r, c: (b_idx[r + 1, c], b_idx[r, c + 1], b_idx[r + 1, c + 1])),
        (m00 & (~m10) & m01 & m11,
         lambda r, c: (f_idx[r, c], f_idx[r + 1, c + 1], f_idx[r, c + 1]),
         lambda r, c: (b_idx[r, c], b_idx[r, c + 1], b_idx[r + 1, c + 1])),
        (m00 & m10 & (~m01) & m11,
         lambda r, c: (f_idx[r + 1, c], f_idx[r + 1, c + 1], f_idx[r, c]),
         lambda r, c: (b_idx[r + 1, c], b_idx[r, c], b_idx[r + 1, c + 1])),
        (m00 & m10 & m01 & (~m11),
         lambda r, c: (f_idx[r + 1, c], f_idx[r, c + 1], f_idx[r, c]),
         lambda r, c: (b_idx[r + 1, c], b_idx[r, c], b_idx[r, c + 1])),
    ]:
        cr, cc_i = np.where(cond)
        if len(cr) > 0:
            faces_f.append(np.stack(tri_f_fn(cr, cc_i), axis=1))
            faces_b.append(np.stack(tri_b_fn(cr, cc_i), axis=1))

    faces = np.vstack(faces_f + faces_b).astype(np.uint32)

    # Weld boundary vertex pairs during smoothing & normal calculation so the 3D rim stays 100% watertight & round!
    bnd_mask_1d = boundary[r_arr, c_arr]
    bnd_k = np.where(bnd_mask_1d)[0]
    weld_pairs = np.stack([bnd_k, bnd_k + n_mask], axis=1)

    positions = taubin_smooth_mesh(positions, faces, iterations=5)
    # Re-lock welded boundary seam positions identically
    mid_seam = 0.5 * (positions[weld_pairs[:, 0]] + positions[weld_pairs[:, 1]])
    positions[weld_pairs[:, 0]] = mid_seam
    positions[weld_pairs[:, 1]] = mid_seam
    # Snap lowest sole vertex to y = 0.0
    positions[:, 1] -= positions[:, 1].min()

    normals = compute_vertex_normals(positions, faces, weld_pairs=weld_pairs)
    return positions, normals, uvs, faces, png_bytes, mask, grid_rows, grid_cols, x_center, y_max, px_to_m


def diffuse_weights_along_mesh(raw_w, faces, iterations=14, alpha=0.48):
    """Diffuses bone weights smoothly ONLY along existing mesh edges (never across open air gaps!)."""
    n_verts = len(raw_w)
    e0 = np.concatenate([faces[:, 0], faces[:, 1], faces[:, 2], faces[:, 1], faces[:, 2], faces[:, 0]])
    e1 = np.concatenate([faces[:, 1], faces[:, 2], faces[:, 0], faces[:, 0], faces[:, 1], faces[:, 2]])
    deg = np.maximum(np.bincount(e0, minlength=n_verts).astype(np.float32), 1.0)[:, None]
    w = raw_w.copy()
    for _ in range(iterations):
        acc = np.zeros_like(w)
        np.add.at(acc, e0, w[e1])
        w = (1.0 - alpha) * w + alpha * (acc / deg)
    return w


def fit_skeleton_and_skin(positions, faces, mask, spec):
    """Fits anatomical 23-bone humanoid skeleton to A-pose mesh and computes graph-diffused smooth weights."""
    H = spec["height_m"]
    has_wings = bool(spec.get("has_wings"))
    neck_y = H * (1.0 - spec["head_frac"])
    shoulder_y = neck_y - 0.035 * H
    hip_y = H * spec["hip_y"]
    crotch_y = H * spec["crotch_y"]

    # Detect lateral arm & leg extents directly from 3D vertex positions
    n_half = len(positions) // 2
    fp = positions[:n_half]  # front hemisphere vertices

    # Arm region: y in [hip_y - 0.04*H, shoulder_y + 0.02*H]
    arm_band = fp[(fp[:, 1] > hip_y - 0.04 * H) & (fp[:, 1] < shoulder_y + 0.02 * H)]
    if has_wings:
        # On winged gpt-dragon, wings spread wider than arms; arms sit around x ~ ±0.15*H!
        max_arm_x = 0.16 * H
        torso_half_w = 0.075 * H
        hand_x = 0.155 * H
        hand_y = hip_y + 0.02 * H
    else:
        max_arm_x = float(np.percentile(np.abs(arm_band[:, 0]), 98.5)) if len(arm_band) > 20 else 0.28 * H
        waist_band = fp[(fp[:, 1] > hip_y + 0.02 * H) & (fp[:, 1] < hip_y + 0.10 * H)]
        torso_half_w = min(max_arm_x * 0.48, float(np.percentile(np.abs(waist_band[:, 0]), 72)) if len(waist_band) > 20 else 0.11 * H)
        torso_half_w = max(0.065 * H, torso_half_w)
        left_arm_pts = arm_band[arm_band[:, 0] > max_arm_x * 0.78]
        if len(left_arm_pts) > 5:
            hand_x = float(np.percentile(left_arm_pts[:, 0], 90))
            hand_y = float(np.median(left_arm_pts[:, 1]))
        else:
            hand_x = max_arm_x * 0.92
            hand_y = hip_y + 0.04 * H

    sh_x = torso_half_w * 0.86
    up_arm_x = torso_half_w * 1.02
    elbow_x = 0.50 * (up_arm_x + hand_x)
    elbow_y = 0.50 * (shoulder_y + hand_y)
    wrist_x = up_arm_x + 0.84 * (hand_x - up_arm_x)
    wrist_y = shoulder_y + 0.84 * (hand_y - shoulder_y)

    # Leg lateral center
    foot_band = fp[fp[:, 1] < max(0.14 * H, crotch_y * 0.8)]
    left_foot_pts = foot_band[foot_band[:, 0] > 0.01 * H]
    leg_x = float(np.median(left_foot_pts[:, 0])) if len(left_foot_pts) > 5 else 0.065 * H
    leg_x = np.clip(leg_x, 0.038 * H, 0.14 * H)

    knee_y = 0.50 * hip_y
    ankle_y = 0.08 * H

    # Tail root position
    tail_side = spec.get("tail_side")
    if tail_side == "right_viewer_left":
        tail_pos = np.array([-torso_half_w * 0.9, hip_y * 0.88, -0.04 * H], dtype=np.float32)
    elif tail_side == "left_viewer_right":
        tail_pos = np.array([torso_half_w * 0.9, hip_y * 0.88, -0.04 * H], dtype=np.float32)
    else:
        tail_pos = np.array([0.0, hip_y, -0.03 * H], dtype=np.float32)

    world_pos = np.zeros((len(BONE_DEFS), 3), dtype=np.float32)
    world_pos[BONE_IDX["Hips"]] = [0.0, hip_y, 0.0]
    world_pos[BONE_IDX["Spine"]] = [0.0, hip_y + 0.30 * (shoulder_y - hip_y), 0.0]
    world_pos[BONE_IDX["Chest"]] = [0.0, hip_y + 0.62 * (shoulder_y - hip_y), 0.0]
    world_pos[BONE_IDX["UpperChest"]] = [0.0, hip_y + 0.86 * (shoulder_y - hip_y), 0.0]
    world_pos[BONE_IDX["Neck"]] = [0.0, neck_y, 0.0]
    world_pos[BONE_IDX["Head"]] = [0.0, neck_y + 0.015 * H, 0.0]

    world_pos[BONE_IDX["LeftShoulder"]] = [sh_x * 0.65, shoulder_y, 0.0]
    world_pos[BONE_IDX["LeftUpperArm"]] = [up_arm_x, shoulder_y, 0.0]
    world_pos[BONE_IDX["LeftLowerArm"]] = [elbow_x, elbow_y, 0.0]
    world_pos[BONE_IDX["LeftHand"]] = [wrist_x, wrist_y, 0.0]

    world_pos[BONE_IDX["RightShoulder"]] = [-sh_x * 0.65, shoulder_y, 0.0]
    world_pos[BONE_IDX["RightUpperArm"]] = [-up_arm_x, shoulder_y, 0.0]
    world_pos[BONE_IDX["RightLowerArm"]] = [-elbow_x, elbow_y, 0.0]
    world_pos[BONE_IDX["RightHand"]] = [-wrist_x, wrist_y, 0.0]

    world_pos[BONE_IDX["LeftUpperLeg"]] = [leg_x, hip_y * 0.94, 0.0]
    world_pos[BONE_IDX["LeftLowerLeg"]] = [leg_x, knee_y, 0.0]
    world_pos[BONE_IDX["LeftFoot"]] = [leg_x, ankle_y, 0.0]

    world_pos[BONE_IDX["RightUpperLeg"]] = [-leg_x, hip_y * 0.94, 0.0]
    world_pos[BONE_IDX["RightLowerLeg"]] = [-leg_x, knee_y, 0.0]
    world_pos[BONE_IDX["RightFoot"]] = [-leg_x, ankle_y, 0.0]

    world_pos[BONE_IDX["Tail"]] = tail_pos
    world_pos[BONE_IDX["LeftWing"]] = [torso_half_w * 1.15, shoulder_y - 0.01 * H, -0.02 * H]
    world_pos[BONE_IDX["RightWing"]] = [-torso_half_w * 1.15, shoulder_y - 0.01 * H, -0.02 * H]

    # Define bone segments [start, end] for smooth distance-based skinning
    arm_tip_l = world_pos[BONE_IDX["LeftHand"]] + (world_pos[BONE_IDX["LeftHand"]] - world_pos[BONE_IDX["LeftLowerArm"]]) * 0.45
    arm_tip_r = world_pos[BONE_IDX["RightHand"]] + (world_pos[BONE_IDX["RightHand"]] - world_pos[BONE_IDX["RightLowerArm"]]) * 0.45

    segments = {
        "Hips": (world_pos[0], world_pos[1]),
        "Spine": (world_pos[1], world_pos[2]),
        "Chest": (world_pos[2], world_pos[3]),
        "UpperChest": (world_pos[3], world_pos[4]),
        "Neck": (world_pos[4], world_pos[5]),
        "Head": (world_pos[5], np.array([0.0, H * 0.96, 0.0], dtype=np.float32)),
        "LeftShoulder": (world_pos[6], world_pos[7]),
        "LeftUpperArm": (world_pos[7], world_pos[8]),
        "LeftLowerArm": (world_pos[8], world_pos[9]),
        "LeftHand": (world_pos[9], arm_tip_l),
        "RightShoulder": (world_pos[10], world_pos[11]),
        "RightUpperArm": (world_pos[11], world_pos[12]),
        "RightLowerArm": (world_pos[12], world_pos[13]),
        "RightHand": (world_pos[13], arm_tip_r),
        "LeftUpperLeg": (world_pos[14], world_pos[15]),
        "LeftLowerLeg": (world_pos[15], world_pos[16]),
        "LeftFoot": (world_pos[16], np.array([leg_x, 0.0, 0.03 * H], dtype=np.float32)),
        "RightUpperLeg": (world_pos[17], world_pos[18]),
        "RightLowerLeg": (world_pos[18], world_pos[19]),
        "RightFoot": (world_pos[19], np.array([-leg_x, 0.0, 0.03 * H], dtype=np.float32)),
        "Tail": (tail_pos, tail_pos + np.array([-0.14 * H if tail_side == "right_viewer_left" else 0.14 * H, -0.05 * H, -0.06 * H], dtype=np.float32)),
        "LeftWing": (world_pos[21], np.array([0.36 * H, hip_y + 0.12 * H, -0.05 * H], dtype=np.float32)),
        "RightWing": (world_pos[22], np.array([-0.36 * H, hip_y + 0.12 * H, -0.05 * H], dtype=np.float32)),
    }

    def pt_seg_dist(pts, a, b):
        ab = b - a
        l2 = float(np.dot(ab, ab))
        if l2 < 1e-8:
            return np.linalg.norm(pts - a, axis=1)
        t_proj = np.clip(np.dot(pts - a, ab) / l2, 0.0, 1.0)
        proj = a + t_proj[:, None] * ab
        return np.linalg.norm(pts - proj, axis=1)

    n_v = len(positions)
    raw_w = np.zeros((n_v, len(BONE_DEFS)), dtype=np.float32)
    sigma = 0.088 * H
    is_gown = bool(spec.get("is_gown_or_skirt"))

    for bname, (sa, sb) in segments.items():
        if bname == "Tail" and tail_side is None:
            continue
        if bname in ("LeftWing", "RightWing") and not has_wings:
            continue
        bi = BONE_IDX[bname]
        s_b = 0.13 * H if bname in ("LeftWing", "RightWing") else sigma
        d = pt_seg_dist(positions, sa, sb)
        raw_w[:, bi] = np.exp(-((d / s_b) ** 2))

    # Part-isolation gating so arm swing NEVER pulls torso/skirt and left/right legs NEVER pull each other!
    vx, vy, vz = positions[:, 0], positions[:, 1], positions[:, 2]

    # Smooth head weight transition without cutting torso continuity across side hair or collar!
    head_gate = np.clip((vy - neck_y) / (0.095 * H), 0.0, 1.0)
    raw_w[:, BONE_IDX["Head"]] += head_gate * 2.2
    for arm_b in ("LeftShoulder", "LeftUpperArm", "LeftLowerArm", "LeftHand", "RightShoulder", "RightUpperArm", "RightLowerArm", "RightHand"):
        raw_w[vy > shoulder_y + 0.045 * H, BONE_IDX[arm_b]] = 0.0

    # Arm cylinder isolation: only vertices close to the arm ray & outside torso core get arm weights!
    d_l_arm = np.minimum(
        pt_seg_dist(positions, world_pos[7], world_pos[8]),
        np.minimum(pt_seg_dist(positions, world_pos[8], world_pos[9]), pt_seg_dist(positions, world_pos[9], arm_tip_l)),
    )
    d_r_arm = np.minimum(
        pt_seg_dist(positions, world_pos[11], world_pos[12]),
        np.minimum(pt_seg_dist(positions, world_pos[12], world_pos[13]), pt_seg_dist(positions, world_pos[13], arm_tip_r)),
    )
    arm_r_max = 0.105 * H
    l_arm_mask = (vx > torso_half_w * 0.88) & (d_l_arm < arm_r_max) & (vy > crotch_y) & (vy < shoulder_y + 0.05 * H)
    r_arm_mask = (vx < -torso_half_w * 0.88) & (d_r_arm < arm_r_max) & (vy > crotch_y) & (vy < shoulder_y + 0.05 * H)

    for lb in ("LeftUpperArm", "LeftLowerArm", "LeftHand"):
        raw_w[~l_arm_mask, BONE_IDX[lb]] *= 0.03
    for rb in ("RightUpperArm", "RightLowerArm", "RightHand"):
        raw_w[~r_arm_mask, BONE_IDX[rb]] *= 0.03
    # Inside outer arm, suppress torso/leg weights so forearms move 100% cleanly!
    outer_l = (vx > torso_half_w * 1.15) & l_arm_mask
    outer_r = (vx < -torso_half_w * 1.15) & r_arm_mask
    for tb in ("Hips", "Spine", "Chest", "UpperChest", "LeftUpperLeg", "RightUpperLeg"):
        raw_w[outer_l | outer_r, BONE_IDX[tb]] *= 0.02

    # If character cradles a signature item against her right chest (e.g. Claude Ojou holding her sunflower tome),
    # keep her right arm & held book smoothly anchored with Chest/UpperChest so the book never warps!
    if spec.get("holds_chest_item_right"):
        for rb in ("RightUpperArm", "RightLowerArm", "RightHand"):
            raw_w[:, BONE_IDX[rb]] *= 0.05
        book_zone = (vx < 0.02 * H) & (vy > hip_y) & (vy < shoulder_y + 0.03 * H)
        raw_w[book_zone, BONE_IDX["UpperChest"]] += 1.6
        raw_w[book_zone, BONE_IDX["Chest"]] += 1.2

    # Tail isolation (only outer lower tail lobe!)
    if tail_side == "right_viewer_left":
        tail_zone = (vx < -torso_half_w * 0.95) & (vy < hip_y * 1.15) & (vy > ankle_y * 0.9)
        raw_w[~tail_zone, BONE_IDX["Tail"]] = 0.0
        raw_w[tail_zone, BONE_IDX["Tail"]] *= 3.0
    elif tail_side == "left_viewer_right":
        tail_zone = (vx > torso_half_w * 0.95) & (vy < hip_y * 1.15) & (vy > ankle_y * 0.9)
        raw_w[~tail_zone, BONE_IDX["Tail"]] = 0.0
        raw_w[tail_zone, BONE_IDX["Tail"]] *= 3.0

    # Wing domination on outer wing membrane for gpt-dragon
    if has_wings:
        l_wing_zone = (vx > 0.175 * H) & (vy > hip_y * 0.72) & (vy < neck_y + 0.05 * H)
        r_wing_zone = (vx < -0.175 * H) & (vy > hip_y * 0.72) & (vy < neck_y + 0.05 * H)
        raw_w[~l_wing_zone, BONE_IDX["LeftWing"]] *= 0.05
        raw_w[~r_wing_zone, BONE_IDX["RightWing"]] *= 0.05
        raw_w[l_wing_zone, BONE_IDX["LeftWing"]] *= 4.5
        raw_w[r_wing_zone, BONE_IDX["RightWing"]] *= 4.5
        for ab in ("LeftUpperArm", "LeftLowerArm", "LeftHand"):
            raw_w[l_wing_zone, BONE_IDX[ab]] = 0.0
        for ab in ("RightUpperArm", "RightLowerArm", "RightHand"):
            raw_w[r_wing_zone, BONE_IDX[ab]] = 0.0

    # Left vs Right leg separation ONLY on separate-trouser/stocking characters below crotch_y;
    # on continuous gown/skirt sheets (claude-ojou, gpt-dragon, dafeiyu, gemini-chan), keep lower skirt blended smoothly!
    if not is_gown:
        below_crotch = vy < crotch_y
        raw_w[below_crotch & (vx < -0.012 * H), BONE_IDX["LeftUpperLeg"]] = 0.0
        raw_w[below_crotch & (vx < -0.008 * H), BONE_IDX["LeftLowerLeg"]] = 0.0
        raw_w[below_crotch & (vx < -0.008 * H), BONE_IDX["LeftFoot"]] = 0.0

        raw_w[below_crotch & (vx > 0.012 * H), BONE_IDX["RightUpperLeg"]] = 0.0
        raw_w[below_crotch & (vx > 0.008 * H), BONE_IDX["RightLowerLeg"]] = 0.0
        raw_w[below_crotch & (vx > 0.008 * H), BONE_IDX["RightFoot"]] = 0.0

    # Mesh-edge graph diffusion eliminates 100% of sharp single-triangle webbing & upper/lower body seams
    # while NEVER crossing open air gaps between separated legs or separated arms!
    raw_w = diffuse_weights_along_mesh(raw_w, faces, iterations=28 if spec.get("connected_sleeve") else 18, alpha=0.50)

    # Keep top-4 bone weights per vertex and normalize to sum == 1.0
    top4 = np.argsort(raw_w, axis=1)[:, -4:][:, ::-1]
    w4 = np.take_along_axis(raw_w, top4, axis=1)
    w_sum = w4.sum(axis=1, keepdims=True)
    bad = (w_sum[:, 0] < 1e-7)
    w4[bad, 0] = 1.0
    top4[bad, 0] = 0
    w4 = w4 / np.maximum(w4.sum(axis=1, keepdims=True), 1e-7)

    return world_pos, top4.astype(np.uint16), w4.astype(np.float32)


def euler_xyz_to_quat(rx, ry, rz):
    """Converts intrinsic XYZ Euler angles (radians) to glTF quaternion [x, y, z, w]."""
    cx, sx = math.cos(rx * 0.5), math.sin(rx * 0.5)
    cy, sy = math.cos(ry * 0.5), math.sin(ry * 0.5)
    cz, sz = math.cos(rz * 0.5), math.sin(rz * 0.5)
    return [
        sx * cy * cz + cx * sy * sz,
        cx * sy * cz - sx * cy * sz,
        cx * cy * sz + sx * sy * cz,
        cx * cy * cz - sx * sy * sz,
    ]


def build_12_skeletal_animations(world_pos, spec):
    """Generates 12 seamless C-infinity looping 3D skeletal AnimationClips tailored to the character's archetype."""
    H = spec["height_m"]
    style = spec["style"]  # "moe" | "ojou" | "silly"
    has_tail = spec.get("tail_side") is not None
    has_wings = bool(spec.get("has_wings"))
    conn = bool(spec.get("connected_sleeve"))
    wide_bell = bool(spec.get("wide_bell_sleeve"))
    is_gown = bool(spec.get("is_gown_or_skirt"))
    holds_r = bool(spec.get("holds_chest_item_right"))
    hips_rest = world_pos[0].tolist()

    # Cohesive organic limb amplitudes that never tear connected sleeves or armpits!
    relax_z = 0.06 if wide_bell else (0.09 if conn else (0.16 if style == "ojou" else 0.12))
    limb_amp = 0.18 if wide_bell else (0.28 if conn else (0.44 if style == "silly" else 0.52))

    clips = []

    def sample_clip(name, duration, n_steps, eval_fn):
        times = np.linspace(0.0, duration, n_steps + 1, dtype=np.float32)
        rot_tracks = {b: [] for b, _ in BONE_DEFS}
        hips_pos = []
        for t in times:
            ph = (2.0 * math.pi * float(t)) / duration
            rots, dy_dz = eval_fn(ph)
            dx, dy, dz = dy_dz
            hips_pos.append([hips_rest[0] + dx, hips_rest[1] + dy, hips_rest[2] + dz])
            for bname, _ in BONE_DEFS:
                rx, ry, rz = rots.get(bname, (0.0, 0.0, 0.0))
                rot_tracks[bname].append(euler_xyz_to_quat(rx, ry, rz))
        # Prune identity tracks to keep GLB compact and fast
        active_rots = {}
        for bname, qlist in rot_tracks.items():
            qarr = np.array(qlist, dtype=np.float32)
            if np.max(np.abs(qarr - np.array([0, 0, 0, 1], dtype=np.float32))) > 1e-4:
                active_rots[bname] = qarr
        clips.append({
            "name": name,
            "times": times,
            "hips_pos": np.array(hips_pos, dtype=np.float32),
            "rots": active_rots,
        })

    # 1. IDLE: Cohesive full-body 3D breathing & gentle sway (progressive spine arc — ZERO opposite waist counter-shear!)
    def fn_idle(ph):
        s1, c1 = math.sin(ph), math.cos(ph)
        s2 = math.sin(2.0 * ph)
        sway = 0.022 if style == "silly" else (0.015 if style == "ojou" else 0.018)
        head_tilt = 0.036 * s1 if style == "silly" else (0.020 * s1 if style == "ojou" else 0.028 * s1)
        rots = {
            "Hips": (0.0, 0.028 * s1, sway * s1),
            "Spine": (0.016 * s2, 0.015 * s1, 0.35 * sway * s1),
            "Chest": (0.022 * s2, 0.015 * s1, 0.35 * sway * s1),
            "Neck": (0.010 * c1, 0.018 * s1, 0.4 * head_tilt),
            "Head": (0.018 * s2, 0.028 * math.sin(ph + 0.5), 0.6 * head_tilt),
            "LeftUpperArm": (0.03 * s1, 0.02 * c1, -relax_z + 0.02 * s2),
            "LeftLowerArm": (-0.06 - 0.02 * s2, 0.0, 0.03),
            "RightUpperArm": (-0.03 * s1, -0.02 * c1, relax_z - 0.02 * s2),
            "RightLowerArm": (-0.06 - 0.02 * s2, 0.0, -0.03),
        }
        if holds_r:
            rots["RightUpperArm"] = (0.0, 0.0, 0.0)
            rots["RightLowerArm"] = (0.0, 0.0, 0.0)
        if has_tail:
            rots["Tail"] = (0.06 * s2, 0.20 * s1, 0.12 * c1)
        if has_wings:
            rots["LeftWing"] = (0.04 * s2, -0.22 * s1, 0.08 * s1)
            rots["RightWing"] = (0.04 * s2, 0.22 * s1, -0.08 * s1)
        bounce = 0.007 * H * s2
        return rots, (0.007 * H * s1, bounce, 0.0)

    sample_clip("idle", 3.6, 54, fn_idle)

    # 2. IDLE_LOOK: Cohesive full-body 3D look-around (hips + chest + head turn together smoothly!)
    def fn_idle_look(ph):
        s1, s2 = math.sin(ph), math.sin(2.0 * ph)
        rots = {
            "Hips": (0.0, 0.06 * s1, 0.018 * s1),
            "Spine": (0.012 * s2, 0.04 * s1, 0.012 * s1),
            "Chest": (0.018 * s2, 0.05 * s1, 0.012 * s1),
            "Neck": (-0.012 * s2, 0.05 * s1, 0.02 * math.cos(ph)),
            "Head": (-0.018 * s2, 0.07 * s1, 0.035 * math.cos(ph)),
            "LeftUpperArm": (0.04 * s1, 0.0, -relax_z * 0.85),
            "RightUpperArm": (0.0, 0.0, 0.0) if holds_r else (-0.04 * s1, 0.0, relax_z * 0.85),
        }
        if has_tail:
            rots["Tail"] = (0.05 * s2, 0.26 * s2, 0.14 * s1)
        return rots, (0.008 * H * s1, 0.007 * H * abs(s1), 0.0)

    sample_clip("idle_look", 3.4, 50, fn_idle_look)

    # 3. WALK: Cohesive 3D gait (separated leg stride on trousers/stockings; smooth 3D skirt glide + bounce on gowns!)
    def fn_walk(ph):
        s1, c1 = math.sin(ph), math.cos(ph)
        c2 = math.cos(2.0 * ph)
        leg_a = 0.10 if is_gown else (0.24 if style == "silly" else 0.28)
        knee_a = 0.08 if is_gown else (0.24 if style == "silly" else 0.28)
        arm_a = 0.22 * limb_amp
        l_knee = max(0.0, c1) * knee_a
        r_knee = max(0.0, -c1) * knee_a
        waddle_z = 0.035 * s1 if style == "silly" else 0.020 * s1
        rots = {
            "Hips": (0.02, -0.04 * s1, waddle_z),
            "Spine": (0.015, 0.015 * s1, 0.25 * waddle_z),
            "Chest": (0.02, 0.025 * s1, 0.20 * waddle_z),
            "Head": (0.018 * c2, 0.01 * s1, 0.025 * s1 if style != "ojou" else 0.012 * s1),
            "LeftUpperLeg": (-leg_a * s1, 0.0, 0.0),
            "LeftLowerLeg": (l_knee, 0.0, 0.0),
            "LeftFoot": (0.08 * s1, 0.0, 0.0),
            "RightUpperLeg": (-leg_a * 0.4 * s1 if is_gown else leg_a * s1, 0.0, 0.0),
            "RightLowerLeg": (l_knee * 0.5 if is_gown else r_knee, 0.0, 0.0),
            "RightFoot": (0.04 * s1 if is_gown else -0.08 * s1, 0.0, 0.0),
            "LeftUpperArm": (arm_a * s1, 0.0, -relax_z * 0.8),
            "LeftLowerArm": (-0.10 - 0.05 * max(0.0, -s1), 0.0, 0.0),
            "RightUpperArm": (0.0, 0.0, 0.0) if holds_r else (-arm_a * s1, 0.0, relax_z * 0.8),
            "RightLowerArm": (0.0, 0.0, 0.0) if holds_r else (-0.10 - 0.05 * max(0.0, s1), 0.0, 0.0),
        }
        if has_tail:
            rots["Tail"] = (0.08 * c2, 0.25 * s1, 0.12 * c1)
        if has_wings:
            rots["LeftWing"] = (0.04 * c2, -0.20 * c2, 0.06 * abs(s1))
            rots["RightWing"] = (0.04 * c2, 0.20 * c2, -0.06 * abs(s1))
        dy = 0.018 * H * (0.5 - 0.5 * c2)
        return rots, (0.008 * H * s1, dy, 0.0)

    sample_clip("walk", 1.15, 36, fn_walk)

    # 4. HAPPY: Cohesive joyful 3D bounce + cute wave (zero opposite waist counter-yaw, zero sleeve tear!)
    def fn_happy(ph):
        s1, c1 = math.sin(ph), math.cos(ph)
        s2, s3 = math.sin(2.0 * ph), math.sin(3.0 * ph)
        jump_y = 0.028 * H * abs(s2)
        leg_hop = 0.04 if is_gown else 0.10
        rots = {
            "Hips": (0.0, 0.05 * s1, 0.030 * s1),
            "Spine": (-0.015 * abs(s2), 0.02 * s1, 0.015 * s1),
            "Chest": (-0.02 * abs(s2), 0.025 * s1, 0.020 * s1),
            "Head": (-0.025 * abs(s2), 0.04 * s1, 0.045 * s1),
            "LeftUpperLeg": (-leg_hop * max(0.0, s2), 0.0, 0.0),
            "LeftLowerLeg": (leg_hop * 1.3 * max(0.0, s2), 0.0, 0.0),
            "RightUpperLeg": (-leg_hop * (max(0.0, s2) if is_gown else max(0.0, -s2)), 0.0, 0.0),
            "RightLowerLeg": (leg_hop * 1.3 * (max(0.0, s2) if is_gown else max(0.0, -s2)), 0.0, 0.0),
        }
        if holds_r:
            rots["LeftUpperArm"] = (-0.12 * limb_amp, 0.06, 0.22 * limb_amp)
            rots["LeftLowerArm"] = (-0.16 * limb_amp, 0.0, (0.18 - 0.16 * s3) * limb_amp)
        else:
            rots["RightUpperArm"] = (-0.14 * limb_amp, -0.06, -0.26 * limb_amp)
            rots["RightLowerArm"] = (-0.18 * limb_amp, 0.0, (-0.20 + 0.18 * s3) * limb_amp)
            rots["LeftUpperArm"] = (-0.08 * limb_amp * abs(s2), 0.0, 0.10 * limb_amp * abs(s2))
            rots["LeftLowerArm"] = (-0.12 * limb_amp, 0.0, 0.06 * limb_amp)
        if has_tail:
            rots["Tail"] = (0.12 * s2, 0.30 * s3, 0.16 * s1)
        if has_wings:
            rots["LeftWing"] = (0.06 * s2, -0.32 * s2, 0.12 * abs(s2))
            rots["RightWing"] = (0.06 * s2, 0.32 * s2, -0.12 * abs(s2))
        return rots, (0.010 * H * s1, jump_y, 0.0)

    sample_clip("happy", 1.8, 48, fn_happy)

    # 5. WORKING: Attentive 3D companion focus + gentle reading/nodding & natural forearm rhythm
    def fn_working(ph):
        s1, s2 = math.sin(ph), math.sin(2.0 * ph)
        rots = {
            "Hips": (0.015, 0.020 * s1, 0.012 * s1),
            "Spine": (0.020, 0.015 * s1, 0.008 * s1),
            "Chest": (0.025, 0.020 * s1, 0.010 * s1),
            "Neck": (0.015, 0.025 * s1, 0.012 * s1),
            "Head": (0.025 + 0.018 * s2, 0.04 * s1, 0.022 * s1),
            "LeftUpperArm": (-0.10 * limb_amp + 0.03 * s2, 0.05, -relax_z * 0.8),
            "LeftLowerArm": (-0.16 * limb_amp + 0.05 * s2, 0.04, 0.03),
        }
        if not holds_r:
            rots["RightUpperArm"] = (-0.10 * limb_amp - 0.03 * s2, -0.05, relax_z * 0.8)
            rots["RightLowerArm"] = (-0.16 * limb_amp - 0.05 * s2, -0.04, -0.03)
        if has_tail:
            rots["Tail"] = (0.05 * s2, 0.16 * s1, 0.09)
        if has_wings:
            rots["LeftWing"] = (0.03 * s2, -0.16 * s1, 0.05 * s1)
            rots["RightWing"] = (0.03 * s2, 0.16 * s1, -0.05 * s1)
        return rots, (0.004 * H * s1, 0.005 * H * abs(s2), 0.0)

    sample_clip("working", 2.2, 48, fn_working)

    # 6. THINKING: Pensive 3D head tilt + cohesive spine lean
    def fn_thinking(ph):
        s1, c1 = math.sin(ph), math.cos(ph)
        rots = {
            "Hips": (0.0, 0.02 * s1, 0.015),
            "Spine": (0.01, 0.02 * s1, 0.015),
            "Chest": (0.015, 0.025 * s1, 0.02),
            "Neck": (-0.015, 0.025 * s1, 0.03),
            "Head": (-0.02 + 0.02 * c1, 0.04 * s1, 0.06 + 0.02 * s1),
        }
        if holds_r:
            rots["LeftUpperArm"] = (-0.22 * limb_amp, 0.14 * limb_amp, -relax_z * 0.6)
            rots["LeftLowerArm"] = (-0.32 * limb_amp, 0.15 * limb_amp, 0.10 * limb_amp)
        else:
            rots["RightUpperArm"] = (-0.24 * limb_amp, -0.15 * limb_amp, relax_z * 0.6)
            rots["RightLowerArm"] = (-0.36 * limb_amp, -0.16 * limb_amp, -0.12 * limb_amp)
            rots["LeftUpperArm"] = (0.02 * s1, 0.0, -relax_z * 0.85)
        if has_tail:
            rots["Tail"] = (0.0, 0.14 * s1, 0.08)
        return rots, (-0.005 * H, 0.005 * H * abs(s1), 0.0)

    sample_clip("thinking", 3.2, 48, fn_thinking)

    # 7. SPEAKING: Expressive conversational 3D nods & cohesive spine rhythm
    def fn_speaking(ph):
        s1, s2, s3 = math.sin(ph), math.sin(2.0 * ph), math.sin(3.0 * ph)
        rots = {
            "Hips": (0.0, 0.035 * s1, 0.018 * s1),
            "Spine": (0.012 * s2, 0.025 * s1, 0.010 * s1),
            "Chest": (0.020 * s2, 0.030 * s1, 0.012 * s1),
            "Neck": (0.020 * s3, 0.025 * s1, 0.015 * s2),
            "Head": (0.035 * s3, 0.045 * s1, 0.030 * s2),
            "LeftUpperArm": (-0.12 * limb_amp - 0.05 * s2, 0.06, -relax_z * 0.65),
            "LeftLowerArm": (-0.20 * limb_amp + 0.08 * s2, 0.0, 0.06 * limb_amp),
        }
        if not holds_r:
            rots["RightUpperArm"] = (-0.12 * limb_amp + 0.05 * s2, -0.06, relax_z * 0.65)
            rots["RightLowerArm"] = (-0.20 * limb_amp - 0.08 * s2, 0.0, -0.06 * limb_amp)
        if has_tail:
            rots["Tail"] = (0.05 * s2, 0.22 * s1, 0.10)
        return rots, (0.005 * H * s1, 0.007 * H * abs(s2), 0.0)

    sample_clip("speaking", 2.4, 48, fn_speaking)

    # 8. SLEEPING: Drowsy cohesive 3D breathing & gentle nod
    def fn_sleeping(ph):
        s1 = math.sin(ph)
        rots = {
            "Hips": (0.02, 0.0, 0.012 * s1),
            "Spine": (0.035 + 0.018 * s1, 0.0, 0.008 * s1),
            "Chest": (0.045 + 0.022 * s1, 0.0, 0.008 * s1),
            "Neck": (0.05 + 0.015 * s1, 0.0, 0.025),
            "Head": (0.08 + 0.025 * s1, 0.0, 0.045 + 0.015 * s1),
            "LeftUpperArm": (0.04, 0.0, -relax_z * 0.95),
            "RightUpperArm": (0.0, 0.0, 0.0) if holds_r else (0.04, 0.0, relax_z * 0.95),
        }
        return rots, (0.0, -0.006 * H + 0.005 * H * s1, 0.0)

    sample_clip("sleeping", 4.4, 48, fn_sleeping)

    # 9. ERROR: Dejected slump + gentle cohesive 3D head shake
    def fn_error(ph):
        s1, s2 = math.sin(ph), math.sin(2.0 * ph)
        rots = {
            "Hips": (0.025, 0.02 * s2, 0.0),
            "Spine": (0.045, 0.03 * s2, 0.0),
            "Chest": (0.055, 0.04 * s2, 0.0),
            "Neck": (0.045, 0.05 * s2, 0.0),
            "Head": (0.075, 0.08 * s2, 0.03 * s1),
            "LeftUpperArm": (0.05, 0.0, -relax_z * 0.95),
            "RightUpperArm": (0.0, 0.0, 0.0) if holds_r else (0.05, 0.0, relax_z * 0.95),
        }
        return rots, (0.0, -0.009 * H + 0.004 * H * s1, 0.0)

    sample_clip("error", 2.4, 48, fn_error)

    # 10. JEALOUS: Cohesive huffing 3D turn + cute stomp (hips/chest/head turn smoothly together!)
    def fn_jealous(ph):
        s1, s2 = math.sin(ph), math.sin(2.0 * ph)
        rots = {
            "Hips": (0.0, -0.10 + 0.03 * s1, 0.022 * s2),
            "Spine": (-0.015, -0.06 + 0.02 * s1, 0.010 * s2),
            "Chest": (-0.025, -0.06 + 0.02 * s1, 0.0),
            "Head": (-0.03, 0.06 + 0.04 * s1, -0.04),
            "LeftUpperArm": (-0.08 * limb_amp, 0.12 * limb_amp, -relax_z * 0.5),
            "LeftLowerArm": (-0.22 * limb_amp, 0.14 * limb_amp, 0.10 * limb_amp),
            "RightUpperLeg": (-0.06 * max(0.0, s2) if is_gown else -0.12 * max(0.0, s2), 0.0, 0.0),
        }
        if not holds_r:
            rots["RightUpperArm"] = (-0.08 * limb_amp, -0.12 * limb_amp, relax_z * 0.5)
            rots["RightLowerArm"] = (-0.22 * limb_amp, -0.14 * limb_amp, -0.10 * limb_amp)
        return rots, (0.0, 0.009 * H * abs(s2), 0.0)

    sample_clip("jealous", 2.0, 44, fn_jealous)

    # 11. PET: Happy nuzzling head lean into hand pat
    def fn_pet(ph):
        s1, s2 = math.sin(ph), math.sin(2.0 * ph)
        rots = {
            "Hips": (0.0, 0.04 * s1, 0.04 * s1),
            "Chest": (-0.03, 0.03 * s1, 0.03 * s1),
            "Neck": (-0.04 + 0.03 * s2, 0.0, 0.06 * s1),
            "Head": (-0.06 + 0.05 * s2, 0.04 * s1, 0.11 * s1),
            "LeftUpperArm": (-0.08, 0.0, -relax_z * 0.7),
            "RightUpperArm": (-0.08, 0.0, relax_z * 0.7),
        }
        if has_tail:
            rots["Tail"] = (0.10 * s2, 0.34 * s2, 0.16 * s1)
        return rots, (0.0, 0.010 * H * abs(s1), 0.0)

    sample_clip("pet", 1.8, 40, fn_pet)

    # 12. POKE: Startled 3D flinch backward + bounce recovery
    def fn_poke(ph):
        env = math.sin(ph * 0.5)  # 0 -> 1 -> 0 smooth single impulse!
        wobble = math.sin(2.0 * ph) * env
        rots = {
            "Hips": (-0.06 * env, 0.08 * wobble, 0.05 * wobble),
            "Chest": (-0.12 * env, -0.08 * wobble, 0.0),
            "Head": (-0.14 * env, 0.12 * wobble, -0.08 * wobble),
            "LeftUpperArm": (-0.22 * env, 0.0, 0.25 * env),
            "RightUpperArm": (-0.22 * env, 0.0, -0.25 * env),
        }
        return rots, (0.0, 0.026 * H * env, -0.018 * H * env)

    sample_clip("poke", 1.1, 32, fn_poke)

    return clips


def pack_glb(positions, normals, uvs, faces, png_bytes, world_pos=None, joints=None, weights=None, clips=None):
    """Packs standard binary glTF 2.0 (.glb) with embedded PNG texture, optional 21-bone Skin, and AnimationClips."""
    bin_chunks = []
    buffer_views = []
    accessors = []

    def add_bytes(raw_bytes, target=None):
        pad = (4 - (len(raw_bytes) % 4)) % 4
        offset = sum(len(c) for c in bin_chunks)
        bin_chunks.append(raw_bytes + (b"\x00" * pad))
        bv = {"buffer": 0, "byteOffset": offset, "byteLength": len(raw_bytes)}
        if target is not None:
            bv["target"] = target
        idx = len(buffer_views)
        buffer_views.append(bv)
        return idx

    def add_accessor(arr, comp_type, acc_type, target=None, include_minmax=False):
        bv_idx = add_bytes(arr.tobytes(), target=target)
        acc = {
            "bufferView": bv_idx,
            "componentType": comp_type,
            "count": int(len(arr)),
            "type": acc_type,
        }
        if include_minmax:
            acc["min"] = arr.min(axis=0).tolist()
            acc["max"] = arr.max(axis=0).tolist()
        idx = len(accessors)
        accessors.append(acc)
        return idx

    pos_acc = add_accessor(positions.astype(np.float32), 5126, "VEC3", target=34962, include_minmax=True)
    nrm_acc = add_accessor(normals.astype(np.float32), 5126, "VEC3", target=34962)
    uv_acc = add_accessor(uvs.astype(np.float32), 5126, "VEC2", target=34962)
    idx_acc = add_accessor(faces.reshape(-1).astype(np.uint32), 5125, "SCALAR", target=34963)

    attrs = {"POSITION": pos_acc, "NORMAL": nrm_acc, "TEXCOORD_0": uv_acc}
    is_skinned = world_pos is not None and joints is not None and weights is not None

    if is_skinned:
        j_acc = add_accessor(joints.astype(np.uint16), 5123, "VEC4", target=34962)
        w_acc = add_accessor(weights.astype(np.float32), 5126, "VEC4", target=34962)
        attrs["JOINTS_0"] = j_acc
        attrs["WEIGHTS_0"] = w_acc

    img_bv = add_bytes(png_bytes)

    nodes = []
    # Node 0: Armature / Character Root
    # Node 1: SkinnedMesh (or static Mesh)
    if is_skinned:
        bone_start_node = 2
        nodes.append({"name": "Armature", "children": [1, bone_start_node]})  # Hips is node 2
        nodes.append({"name": "CharacterMesh", "mesh": 0, "skin": 0})

        children_map = {i: [] for i in range(len(BONE_DEFS))}
        for i, (_, parent_i) in enumerate(BONE_DEFS):
            if parent_i >= 0:
                children_map[parent_i].append(bone_start_node + i)

        ibms = np.zeros((len(BONE_DEFS), 4, 4), dtype=np.float32)
        for i, (bname, parent_i) in enumerate(BONE_DEFS):
            wp = world_pos[i]
            rel = wp if parent_i < 0 else (wp - world_pos[parent_i])
            bnode = {
                "name": bname,
                "translation": [float(rel[0]), float(rel[1]), float(rel[2])],
                "rotation": [0.0, 0.0, 0.0, 1.0],
            }
            if children_map[i]:
                bnode["children"] = children_map[i]
            nodes.append(bnode)

            # Column-major glTF MAT4 for T(-wp): elements [12, 13, 14] in flattened Fortran order = row 0..2, col 3
            m = np.eye(4, dtype=np.float32)
            m[0, 3] = -wp[0]
            m[1, 3] = -wp[1]
            m[2, 3] = -wp[2]
            ibms[i] = m.T  # Transpose so row-major .tobytes() emits exact glTF column-major MAT4!

        ibm_acc = add_accessor(ibms.reshape(len(BONE_DEFS), 16), 5126, "MAT4")
        # Fix MAT4 accessor shape metadata
        accessors[ibm_acc]["count"] = len(BONE_DEFS)

        skins = [{
            "name": "HumanoidSkin",
            "skeleton": bone_start_node,
            "joints": [bone_start_node + i for i in range(len(BONE_DEFS))],
            "inverseBindMatrices": ibm_acc,
        }]
    else:
        nodes.append({"name": "PropRoot", "mesh": 0})
        skins = None

    gltf_anims = []
    if is_skinned and clips:
        bone_start_node = 2
        for clip in clips:
            t_acc = add_accessor(clip["times"].astype(np.float32), 5126, "SCALAR", include_minmax=True)
            accessors[t_acc]["min"] = [float(clip["times"].min())]
            accessors[t_acc]["max"] = [float(clip["times"].max())]

            samplers = []
            channels = []

            # Hips translation track
            hp_acc = add_accessor(clip["hips_pos"].astype(np.float32), 5126, "VEC3")
            s_idx = len(samplers)
            samplers.append({"input": t_acc, "output": hp_acc, "interpolation": "LINEAR"})
            channels.append({"sampler": s_idx, "target": {"node": bone_start_node + 0, "path": "translation"}})

            # Bone rotation tracks
            for bname, qarr in clip["rots"].items():
                bi = BONE_IDX[bname]
                q_acc = add_accessor(qarr.astype(np.float32), 5126, "VEC4")
                s_idx = len(samplers)
                samplers.append({"input": t_acc, "output": q_acc, "interpolation": "LINEAR"})
                channels.append({"sampler": s_idx, "target": {"node": bone_start_node + bi, "path": "rotation"}})

            gltf_anims.append({"name": clip["name"], "samplers": samplers, "channels": channels})

    gltf = {
        "asset": {"version": "2.0", "generator": "AGY-Pet-Local-1to1-3D-Builder"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": nodes,
        "meshes": [{
            "name": "CharacterMesh",
            "primitives": [{
                "attributes": attrs,
                "indices": idx_acc,
                "material": 0,
            }],
        }],
        "materials": [{
            "name": "CharacterMat",
            "pbrMetallicRoughness": {
                "baseColorTexture": {"index": 0},
                "metallicFactor": 0.0,
                "roughnessFactor": 0.95,
            },
            "doubleSided": False,
        }],
        "textures": [{"sampler": 0, "source": 0}],
        "samplers": [{"magFilter": 9729, "minFilter": 9987, "wrapS": 33071, "wrapT": 33071}],
        "images": [{"bufferView": img_bv, "mimeType": "image/png"}],
        "accessors": accessors,
        "bufferViews": buffer_views,
        "buffers": [{"byteLength": sum(len(c) for c in bin_chunks)}],
    }
    if skins:
        gltf["skins"] = skins
    if gltf_anims:
        gltf["animations"] = gltf_anims

    json_bytes = json.dumps(gltf, separators=(",", ":")).encode("utf-8")
    j_pad = (4 - (len(json_bytes) % 4)) % 4
    json_bytes += b" " * j_pad
    bin_bytes = b"".join(bin_chunks)

    total_len = 12 + 8 + len(json_bytes) + 8 + len(bin_bytes)
    glb = (
        struct.pack("<III", 0x46546C67, 2, total_len)
        + struct.pack("<II", len(json_bytes), 0x4E4F534A)
        + json_bytes
        + struct.pack("<II", len(bin_bytes), 0x004E4942)
        + bin_bytes
    )
    return glb


def main():
    # 1. Build 3D companion prop: dafeiyu's giant steaming white rice cooker!
    pos, nrm, uvs, faces, png, *_ = build_volumetric_mesh("dafeiyu_rice_cooker", height_m=0.52, depth_scale=1.12, is_prop=True)
    cooker_glb = pack_glb(pos, nrm, uvs, faces, png)
    cooker_out = os.path.join(PACKS_DIR, "dafeiyu", "model", "prop_rice_cooker.glb")
    os.makedirs(os.path.dirname(cooker_out), exist_ok=True)
    with open(cooker_out, "wb") as f:
        f.write(cooker_glb)
    print(f"[OK] Built 3D prop_rice_cooker.glb: {len(pos)} verts, {len(faces)} tris ({len(cooker_glb)/1024/1024:.2f} MB)")

    # 2. Build all 6 authentic 1:1 21-bone rigged 3D characters + 20 bespoke 3D skeletal animations each!
    for char_id, spec in CHAR_SPECS.items():
        pos, nrm, uvs, faces, png, mask, *_ = build_volumetric_mesh(
            char_id, height_m=spec["height_m"], depth_scale=spec["depth_scale"], is_prop=False, spec=spec
        )
        world_pos, joints, weights = fit_skeleton_and_skin(pos, faces, mask, spec)
        clips = build_20_character_animations(char_id, world_pos, spec, BONE_DEFS)
        glb = pack_glb(pos, nrm, uvs, faces, png, world_pos=world_pos, joints=joints, weights=weights, clips=clips)

        out_path = os.path.join(PACKS_DIR, char_id, "model", "avatar.glb")
        os.makedirs(os.path.dirname(out_path), exist_ok=True)
        with open(out_path, "wb") as f:
            f.write(glb)
        print(
            f"[OK] Built 1:1 rigged 3D {char_id}/model/avatar.glb: "
            f"{len(pos)} verts, {len(faces)} tris, 21 bones, {len(clips)} 3D clips ({len(glb)/1024/1024:.2f} MB)"
        )

    # 3. Sync all 6 pack.json manifests with 20-motion catalogs, viral AI memes, and switch drama lines
    sync_pack_manifests(PACKS_DIR)


if __name__ == "__main__":
    main()
