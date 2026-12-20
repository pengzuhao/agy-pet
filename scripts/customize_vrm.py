#!/usr/bin/env python3
"""
Lossless VRM 0.x / 1.0 Texture & MToon Material Customizer for Agy-Pet v3 3D Avatars.
Produces 6 distinct, high-beauty 3D VRM models at packs/<id>/model/avatar.vrm with
strict 4-byte GLB chunk alignment (0x4E4F534A JSON + 0x004E4942 BIN), zero geometry/morph
corruption, embedded VRM metadata & thumbnail update, and visual verification sheets.
"""

from __future__ import annotations

import copy
import io
import json
import struct
import sys
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Set, Tuple

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

GLB_MAGIC = 0x46546C67  # 'glTF'
CHUNK_JSON = 0x4E4F534A  # 'JSON'
CHUNK_BIN = 0x004E4942   # 'BIN\x00'

WORKSPACE = Path(__file__).resolve().parent.parent
CANDIDATE_DIR = Path("/tmp/agy-pet-3d-staging/candidates")
PREVIEW_VERIFY_DIR = Path("/tmp/agy-pet-3d-staging/customized_previews")


# ---------------------------------------------------------------------------
# GLB Binary Parser, Rebuilder & Validator
# ---------------------------------------------------------------------------

def parse_glb(path: Path) -> Tuple[Dict[str, Any], bytes]:
    raw = path.read_bytes()
    if len(raw) < 20:
        raise ValueError(f"{path}: too small ({len(raw)}B)")
    magic, version, total_len = struct.unpack_from("<III", raw, 0)
    if magic != GLB_MAGIC or version != 2:
        raise ValueError(f"{path}: invalid GLB header magic=0x{magic:08x} ver={version}")
    if total_len != len(raw):
        raise ValueError(f"{path}: declared length {total_len} != actual {len(raw)}")

    off = 12
    gltf: Optional[Dict[str, Any]] = None
    bin_blob = b""
    while off + 8 <= len(raw):
        clen, ctype = struct.unpack_from("<II", raw, off)
        off += 8
        cdata = raw[off : off + clen]
        off += clen
        if ctype == CHUNK_JSON:
            gltf = json.loads(cdata.decode("utf-8"))
        elif ctype == CHUNK_BIN:
            bin_blob = cdata
    if gltf is None:
        raise ValueError(f"{path}: missing JSON chunk")
    return gltf, bin_blob


def extract_image_pil(gltf: Dict[str, Any], bin_blob: bytes, img_idx: int) -> Image.Image:
    img_def = gltf["images"][img_idx]
    bv = gltf["bufferViews"][img_def["bufferView"]]
    off = int(bv.get("byteOffset", 0))
    length = int(bv.get("byteLength", 0))
    im = Image.open(io.BytesIO(bin_blob[off : off + length]))
    im.load()
    return im.convert("RGBA")


def encode_png_bytes(im: Image.Image) -> bytes:
    buf = io.BytesIO()
    im.save(buf, format="PNG", optimize=False, compress_level=6)
    return buf.getvalue()


def repack_glb(
    gltf: Dict[str, Any],
    orig_bin: bytes,
    replaced_images: Dict[int, bytes],
    extra_png_images: Optional[List[Tuple[str, bytes]]] = None,
) -> bytes:
    """
    Losslessly rebuild BIN buffer across all bufferViews with 8-byte internal alignment
    and strict 4-byte GLB chunk alignment for JSON (0x20 padded) and BIN (0x00 padded).
    Never shifts relative accessor offsets or touches mesh/skin/morph binary slices.
    """
    gltf = copy.deepcopy(gltf)
    bvs = gltf.get("bufferViews") or []
    images = gltf.get("images") or []
    accessors = gltf.get("accessors") or []

    # Count references to each bufferView to ensure exclusive ownership when replacing in-place
    bv_ref_count: Dict[int, int] = {}
    for acc in accessors:
        if "bufferView" in acc:
            bv_ref_count[acc["bufferView"]] = bv_ref_count.get(acc["bufferView"], 0) + 1
        sp = acc.get("sparse")
        if sp:
            for sub in ("indices", "values"):
                if sub in sp and "bufferView" in sp[sub]:
                    b = sp[sub]["bufferView"]
                    bv_ref_count[b] = bv_ref_count.get(b, 0) + 1
    for im in images:
        if "bufferView" in im:
            b = im["bufferView"]
            bv_ref_count[b] = bv_ref_count.get(b, 0) + 1

    bv_replacement_payload: Dict[int, bytes] = {}
    appended_bv_payloads: List[bytes] = []

    for img_idx, png_bytes in replaced_images.items():
        img_def = images[img_idx]
        img_def["mimeType"] = "image/png"
        img_def.pop("uri", None)
        old_bv = img_def.get("bufferView")
        if old_bv is not None and bv_ref_count.get(old_bv, 0) == 1:
            bv_replacement_payload[old_bv] = png_bytes
        else:
            new_bv_idx = len(bvs) + len(appended_bv_payloads)
            img_def["bufferView"] = new_bv_idx
            appended_bv_payloads.append(png_bytes)

    if extra_png_images:
        for name, png_bytes in extra_png_images:
            new_bv_idx = len(bvs) + len(appended_bv_payloads)
            appended_bv_payloads.append(png_bytes)
            images.append({
                "name": name,
                "mimeType": "image/png",
                "bufferView": new_bv_idx,
            })

    out_bin = bytearray()
    for bv_idx, bv in enumerate(bvs):
        # Align each bufferView to 8 bytes (satisfies all glTF component alignments)
        pad = (8 - (len(out_bin) % 8)) % 8
        if pad:
            out_bin.extend(b"\x00" * pad)
        if bv_idx in bv_replacement_payload:
            payload = bv_replacement_payload[bv_idx]
        else:
            old_off = int(bv.get("byteOffset", 0))
            old_len = int(bv.get("byteLength", 0))
            payload = orig_bin[old_off : old_off + old_len]
        bv["byteOffset"] = len(out_bin)
        bv["byteLength"] = len(payload)
        out_bin.extend(payload)

    for payload in appended_bv_payloads:
        pad = (8 - (len(out_bin) % 8)) % 8
        if pad:
            out_bin.extend(b"\x00" * pad)
        bvs.append({
            "buffer": 0,
            "byteOffset": len(out_bin),
            "byteLength": len(payload),
        })
        out_bin.extend(payload)

    # Pad BIN chunk to 4-byte boundary with 0x00
    bin_pad = (4 - (len(out_bin) % 4)) % 4
    if bin_pad:
        out_bin.extend(b"\x00" * bin_pad)

    gltf["bufferViews"] = bvs
    gltf["images"] = images
    gltf["buffers"][0]["byteLength"] = len(out_bin)
    gltf["buffers"][0].pop("uri", None)

    json_bytes = json.dumps(gltf, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    json_pad = (4 - (len(json_bytes) % 4)) % 4
    if json_pad:
        json_bytes += b" " * json_pad

    total_len = 12 + 8 + len(json_bytes) + 8 + len(out_bin)
    out_glb = bytearray(total_len)
    struct.pack_into("<III", out_glb, 0, GLB_MAGIC, 2, total_len)
    pos = 12
    struct.pack_into("<II", out_glb, pos, len(json_bytes), CHUNK_JSON)
    pos += 8
    out_glb[pos : pos + len(json_bytes)] = json_bytes
    pos += len(json_bytes)
    struct.pack_into("<II", out_glb, pos, len(out_bin), CHUNK_BIN)
    pos += 8
    out_glb[pos : pos + len(out_bin)] = out_bin
    return bytes(out_glb)


def validate_vrm_file(path: Path) -> Dict[str, Any]:
    raw = path.read_bytes()
    assert len(raw) >= 28 and len(raw) % 4 == 0, f"{path}: file size {len(raw)} not 4B aligned"
    magic, ver, total_len = struct.unpack_from("<III", raw, 0)
    assert magic == GLB_MAGIC, f"{path}: bad magic 0x{magic:08x}"
    assert ver == 2, f"{path}: bad glTF version {ver}"
    assert total_len == len(raw), f"{path}: header len {total_len} != {len(raw)}"

    j_len, j_type = struct.unpack_from("<II", raw, 12)
    assert j_type == CHUNK_JSON and j_len % 4 == 0, f"{path}: JSON chunk misaligned ({j_len})"
    gltf = json.loads(raw[20 : 20 + j_len].decode("utf-8"))

    b_off = 20 + j_len
    b_len, b_type = struct.unpack_from("<II", raw, b_off)
    assert b_type == CHUNK_BIN and b_len % 4 == 0, f"{path}: BIN chunk misaligned ({b_len})"
    assert b_off + 8 + b_len == total_len, f"{path}: trailing bytes mismatch"
    bin_blob = raw[b_off + 8 : b_off + 8 + b_len]
    assert gltf["buffers"][0]["byteLength"] <= b_len, f"{path}: buffer[0] exceeds BIN chunk"

    # Check every bufferView fits cleanly inside BIN
    for idx, bv in enumerate(gltf.get("bufferViews") or []):
        off = int(bv.get("byteOffset", 0))
        ln = int(bv.get("byteLength", 0))
        assert 0 <= off and off + ln <= len(bin_blob), f"{path}: bufferView[{idx}] out of bounds"

    # Check every image decodes cleanly
    for idx, im in enumerate(gltf.get("images") or []):
        pil = extract_image_pil(gltf, bin_blob, idx)
        assert pil.size[0] > 0 and pil.size[1] > 0, f"{path}: image[{idx}] empty"

    # Check humanoid required bones
    exts = gltf.get("extensions") or {}
    req_bones = {"hips", "spine", "chest", "neck", "head", "leftUpperArm", "rightUpperArm", "leftUpperLeg", "rightUpperLeg", "leftFoot", "rightFoot"}
    if "VRM" in exts:
        vrm0 = exts["VRM"]
        hb = {b["bone"] for b in vrm0["humanoid"]["humanBones"]}
        missing = req_bones - hb
        assert not missing, f"{path}: VRM 0.x missing bones {missing}"
        sb_cnt = len((vrm0.get("secondaryAnimation") or {}).get("boneGroups") or [])
        bs_cnt = len((vrm0.get("blendShapeMaster") or {}).get("blendShapeGroups") or [])
        ver_str = "0.x"
    elif "VRMC_vrm" in exts:
        vrm1 = exts["VRMC_vrm"]
        hb = set((vrm1["humanoid"]["humanBones"]).keys())
        missing = req_bones - hb
        assert not missing, f"{path}: VRM 1.0 missing bones {missing}"
        sb_cnt = len(((exts.get("VRMC_springBone") or {}).get("springs")) or [])
        bs_cnt = len(((vrm1.get("expressions") or {}).get("preset")) or {})
        ver_str = "1.0"
    else:
        raise AssertionError(f"{path}: missing VRM/VRMC_vrm extension")

    return {
        "file": str(path),
        "sizeMB": round(len(raw) / (1024 * 1024), 2),
        "vrmVersion": ver_str,
        "humanoidBones": len(hb),
        "springChains": sb_cnt,
        "expressions": bs_cnt,
    }


# ---------------------------------------------------------------------------
# Shader & Material Helpers (VRM 0.x & VRM 1.0)
# ---------------------------------------------------------------------------

def set_material_color(
    gltf: Dict[str, Any],
    mat_idx: int,
    lit_rgba: List[float],
    shade_rgb: Optional[List[float]] = None,
) -> None:
    mat = gltf["materials"][mat_idx]
    pbr = mat.setdefault("pbrMetallicRoughness", {})
    pbr["baseColorFactor"] = [float(x) for x in lit_rgba]

    exts = gltf.get("extensions") or {}
    if "VRM" in exts:
        mprops = exts["VRM"].get("materialProperties") or []
        if mat_idx < len(mprops):
            vec = mprops[mat_idx].setdefault("vectorProperties", {})
            vec["_Color"] = [float(x) for x in lit_rgba]
            if shade_rgb is not None:
                vec["_ShadeColor"] = [float(shade_rgb[0]), float(shade_rgb[1]), float(shade_rgb[2]), 1.0]
    mext1 = (mat.get("extensions") or {}).get("VRMC_materials_mtoon")
    if mext1 is not None and shade_rgb is not None:
        mext1["shadeColorFactor"] = [float(shade_rgb[0]), float(shade_rgb[1]), float(shade_rgb[2])]


def hide_material_lossless(
    gltf: Dict[str, Any],
    mat_idx: int,
    transparent_tex_idx: int,
) -> None:
    """Make an unwanted accessory material 100% invisible (cutout + zero outline) without touching geometry/morphs."""
    mat = gltf["materials"][mat_idx]
    mat["alphaMode"] = "MASK"
    mat["alphaCutoff"] = 0.95
    pbr = mat.setdefault("pbrMetallicRoughness", {})
    pbr["baseColorFactor"] = [0.0, 0.0, 0.0, 0.0]
    pbr["baseColorTexture"] = {"index": transparent_tex_idx}

    exts = gltf.get("extensions") or {}
    if "VRM" in exts:
        mprops = exts["VRM"].get("materialProperties") or []
        if mat_idx < len(mprops):
            mp = mprops[mat_idx]
            fl = mp.setdefault("floatProperties", {})
            fl["_BlendMode"] = 1.0
            fl["_Cutoff"] = 0.95
            fl["_OutlineWidthMode"] = 0.0
            fl["_OutlineWidth"] = 0.0
            kw = mp.setdefault("keywordMap", {})
            kw["_ALPHATEST_ON"] = True
            kw.pop("_ALPHABLEND_ON", None)
            tg = mp.setdefault("tagMap", {})
            tg["RenderType"] = "TransparentCutout"
            vec = mp.setdefault("vectorProperties", {})
            vec["_Color"] = [0.0, 0.0, 0.0, 0.0]
            vec["_ShadeColor"] = [0.0, 0.0, 0.0, 0.0]
            vec["_OutlineColor"] = [0.0, 0.0, 0.0, 0.0]
            tx = mp.setdefault("textureProperties", {})
            tx["_MainTex"] = transparent_tex_idx
            tx["_ShadeTexture"] = transparent_tex_idx

    mext1 = (mat.get("extensions") or {}).get("VRMC_materials_mtoon")
    if mext1 is not None:
        mext1["outlineWidthMode"] = "none"
        mext1["outlineWidthFactor"] = 0.0
        mext1["shadeColorFactor"] = [0.0, 0.0, 0.0]
        if "shadeMultiplyTexture" in mext1:
            mext1["shadeMultiplyTexture"] = {"index": transparent_tex_idx}


def ensure_transparent_texture(gltf: Dict[str, Any], extra_pngs: List[Tuple[str, bytes]]) -> int:
    blank = Image.new("RGBA", (8, 8), (0, 0, 0, 0))
    new_img_idx = len(gltf.get("images") or []) + len(extra_pngs)
    extra_pngs.append(("_transparent_cutout", encode_png_bytes(blank)))
    samplers = gltf.get("samplers") or [{}]
    textures = gltf.setdefault("textures", [])
    tex_idx = len(textures)
    textures.append({"sampler": 0 if samplers else None, "source": new_img_idx})
    if textures[-1]["sampler"] is None:
        textures[-1].pop("sampler")
    return tex_idx


def update_vrm_meta_and_thumbnail(
    gltf: Dict[str, Any],
    replaced_images: Dict[int, bytes],
    title: str,
    preview_path: Path,
) -> None:
    thumb_im = Image.open(preview_path).convert("RGBA")
    # Composite onto soft clean studio backdrop for VRM apps that ignore thumbnail alpha, or keep clean RGBA
    thumb_png = encode_png_bytes(thumb_im)
    exts = gltf.get("extensions") or {}
    if "VRM" in exts:
        meta = exts["VRM"].setdefault("meta", {})
        meta["title"] = title
        meta["author"] = "Agy-Pet 3D Studio (Customized VRM)"
        tex_idx = meta.get("texture")
        textures = gltf.get("textures") or []
        if isinstance(tex_idx, int) and 0 <= tex_idx < len(textures):
            src = textures[tex_idx].get("source")
            if isinstance(src, int):
                replaced_images[src] = thumb_png
    elif "VRMC_vrm" in exts:
        meta = exts["VRMC_vrm"].setdefault("meta", {})
        meta["name"] = title
        authors = meta.get("authors") or []
        if "Agy-Pet 3D Studio" not in authors:
            meta["authors"] = list(authors) + ["Agy-Pet 3D Studio"]
        t_idx = meta.get("thumbnailImage")
        if isinstance(t_idx, int):
            replaced_images[t_idx] = thumb_png


# ---------------------------------------------------------------------------
# Color Science & High-Precision Anime Texture Painters
# ---------------------------------------------------------------------------

def to_float_rgba(im: Image.Image) -> np.ndarray:
    return np.asarray(im.convert("RGBA"), dtype=np.float32) / 255.0


def from_float_rgba(arr: np.ndarray) -> Image.Image:
    return Image.fromarray(np.clip(np.rint(arr * 255.0), 0, 255).astype(np.uint8), mode="RGBA")


def hex_rgb(h: str) -> np.ndarray:
    h = h.lstrip("#")
    return np.array([int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16)], dtype=np.float32) / 255.0


def lum(rgb: np.ndarray) -> np.ndarray:
    return 0.299 * rgb[..., 0] + 0.587 * rgb[..., 1] + 0.114 * rgb[..., 2]


def tint_grayscale_gradient(
    im: Image.Image,
    top_hex: str,
    bot_hex: str,
    mid_hex: Optional[str] = None,
    contrast: float = 1.08,
    highlight_boost: float = 0.14,
) -> Image.Image:
    """Map an anime hair/cloth texture's luminance shading onto a rich vertical 2- or 3-stop color gradient."""
    arr = to_float_rgba(im)
    h, w = arr.shape[:2]
    l = lum(arr[..., :3])
    # Normalize luminance around high-key VRoid hair base (~0.82) so strand shadows & highlights stay crisp
    l_norm = np.clip((l - 0.5) * contrast + 0.55, 0.0, 1.0)[..., None]

    t = np.linspace(0.0, 1.0, h, dtype=np.float32)[:, None, None]
    c_top = hex_rgb(top_hex)[None, None, :]
    c_bot = hex_rgb(bot_hex)[None, None, :]
    if mid_hex is not None:
        c_mid = hex_rgb(mid_hex)[None, None, :]
        grad = np.where(
            t < 0.55,
            c_top + (c_mid - c_top) * (t / 0.55),
            c_mid + (c_bot - c_mid) * ((t - 0.55) / 0.45),
        )
    else:
        grad = c_top + (c_bot - c_top) * (t ** 1.15)

    # Multiply shaded base + soft specular highlight lift on brightest strand peaks
    shaded = grad * (0.38 + 0.76 * l_norm) + highlight_boost * np.clip(l_norm - 0.78, 0.0, 1.0) * 2.2
    out = arr.copy()
    out[..., :3] = np.clip(shaded, 0.0, 1.0)
    return from_float_rgba(out)


def recolor_iris(
    im: Image.Image,
    left_top_hex: str,
    left_bot_hex: str,
    right_top_hex: Optional[str] = None,
    right_bot_hex: Optional[str] = None,
    mirror_right_to_left: bool = False,
) -> Image.Image:
    """
    Paint jewel-like anime irises (supporting single color OR Left/Right Heterochromia!).
    Preserves dark pupil & upper lash rim shadow while illuminating the lower iris crescent.
    """
    arr = to_float_rgba(im)
    h, w = arr.shape[:2]
    if mirror_right_to_left:
        half = w // 2
        arr[:, :half, :] = arr[:, w - 1 : half - 1 : -1, :]

    if right_top_hex is None:
        right_top_hex = left_top_hex
    if right_bot_hex is None:
        right_bot_hex = left_bot_hex

    out = arr.copy()
    half = w // 2
    for x0, x1, top_h, bot_h in [(0, half, left_top_hex, left_bot_hex), (half, w, right_top_hex, right_bot_hex)]:
        sub = arr[:, x0:x1, :]
        alpha = sub[..., 3]
        mask = alpha > 0.05
        if not np.any(mask):
            continue
        ys = np.where(mask)[0]
        ymin, ymax = int(ys.min()), int(ys.max())
        tspan = max(ymax - ymin, 1)
        ty = np.clip((np.arange(h, dtype=np.float32) - ymin) / tspan, 0.0, 1.0)[:, None, None]

        c_top = hex_rgb(top_h)[None, None, :]
        c_bot = hex_rgb(bot_h)[None, None, :]
        grad = c_top + (c_bot - c_top) * (ty ** 1.05)

        l = lum(sub[..., :3])[..., None]
        # Keep dark pupil / dark outer iris ring deep & crisp, map mid/bright iris to jewel gradient + catchlight
        pupil_weight = np.clip((l - 0.08) / 0.42, 0.0, 1.0)
        deep_rim = c_top * 0.22
        colored = deep_rim * (1.0 - pupil_weight) + grad * pupil_weight * (0.55 + 0.78 * l)
        # Preserve pure white specular catchlights if baked in iris
        white_spec = np.clip((l - 0.86) / 0.14, 0.0, 1.0)
        colored = colored * (1.0 - white_spec) + np.ones_like(colored) * white_spec
        out[:, x0:x1, :3] = np.clip(colored, 0.0, 1.0)

    return from_float_rgba(out)


def add_moe_cheek_blush(im: Image.Image, strength: float = 0.22) -> Image.Image:
    """Add soft airbrushed coral-pink cheek blush to VRoid Face_00 skin atlas."""
    arr = to_float_rgba(im)
    h, w = arr.shape[:2]
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
    yn, xn = yy / h, xx / w
    # VRoid Face_00 standard UV cheek coordinates (below left/right eye sockets at y~0.60, x~0.33 and 0.67)
    g_left = np.exp(-(((xn - 0.335) / 0.075) ** 2 + ((yn - 0.605) / 0.042) ** 2))
    g_right = np.exp(-(((xn - 0.665) / 0.075) ** 2 + ((yn - 0.605) / 0.042) ** 2))
    blush_mask = np.clip(g_left + g_right, 0.0, 1.0)[..., None] * strength
    coral = hex_rgb("#FF7A8A")[None, None, :]
    arr[..., :3] = arr[..., :3] * (1.0 - blush_mask) + coral * blush_mask
    return from_float_rgba(arr)


# ---------------------------------------------------------------------------
# 6 Character Customizers
# ---------------------------------------------------------------------------

def customize_dafeiyu() -> Path:
    """
    1. dafeiyu (大肥鱼 · Q版蓝发黑白女仆干饭萌宠)
    Base: Sendagaya_Shino.vrm
    """
    gltf, orig_bin = parse_glb(CANDIDATE_DIR / "Sendagaya_Shino.vrm")
    replaced: Dict[int, bytes] = {}

    # Hair: Deep Royal Ocean Sapphire (#172554 -> #1D4ED8) -> Sky-Aqua tips (#38BDF8) matching dafeiyu/preview.png
    im_hair_back = tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 22), "#172554", "#1D4ED8", "#1E3A8A", highlight_boost=0.09)
    im_hair_strands = tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 25), "#172554", "#38BDF8", "#1E40AF", highlight_boost=0.09)
    im_hair_clip = tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 28), "#38BDF8", "#BAE6FD")
    replaced[22] = encode_png_bytes(im_hair_back)
    replaced[25] = encode_png_bytes(im_hair_strands)
    replaced[28] = encode_png_bytes(im_hair_clip)
    set_material_color(gltf, 14, [1.0, 1.0, 1.0, 1.0], [0.48, 0.62, 0.88])
    set_material_color(gltf, 15, [1.0, 1.0, 1.0, 1.0], [0.48, 0.62, 0.88])
    set_material_color(gltf, 16, [1.0, 1.0, 1.0, 1.0], [0.65, 0.82, 0.98])
    set_material_color(gltf, 4, [0.10, 0.20, 0.46, 1.0], [0.20, 0.34, 0.64])  # Eyebrows

    # Eyes: Sparkling Deep-Sea Sapphire & Ice-Aqua
    replaced[9] = encode_png_bytes(recolor_iris(extract_image_pil(gltf, orig_bin, 9), "#1E3A8A", "#7DD3FC"))

    # Face: Plump cute rosy moe blush
    replaced[11] = encode_png_bytes(add_moe_cheek_blush(extract_image_pil(gltf, orig_bin, 11), strength=0.26))

    # Tops_01 (img 17): Crisp white maid puff sleeves/collar + Deep Navy-Black maid dress bodice with delicate white ruffle placket
    tops = to_float_rgba(extract_image_pil(gltf, orig_bin, 17))
    h, w = tops.shape[:2]
    l_tops = lum(tops[..., :3])
    yy, xx = np.mgrid[0:h, 0:w].astype(np.float32)
    yn, xn = yy / h, xx / w
    upper = yn < 0.345
    blue_accent = upper & (tops[..., 2] > tops[..., 0] + 0.08)
    tops[upper & ~blue_accent, :3] = np.clip(0.88 + 0.14 * l_tops[upper & ~blue_accent, None], 0.0, 1.0)
    tops[blue_accent, :3] = hex_rgb("#1D4ED8") * (0.45 + 0.65 * l_tops[blue_accent, None])
    lower = yn >= 0.345
    apron_placket = lower & (np.abs(xn - 0.5) < 0.042) & (yn > 0.46) & (yn < 0.91)
    waist_lace = lower & (yn >= 0.915)
    maid_black = hex_rgb("#161A26")[None, :] * (0.46 + 0.88 * l_tops[..., None])
    apron_white = hex_rgb("#F8FAFC")[None, :] * (0.84 + 0.26 * np.clip(l_tops[..., None] + 0.25, 0.0, 1.0))
    tops[lower, :3] = np.clip(maid_black[lower], 0.0, 1.0)
    tops[apron_placket, :3] = np.clip(apron_white[apron_placket], 0.0, 1.0)
    tops[waist_lace, :3] = np.clip(apron_white[waist_lace], 0.0, 1.0)
    replaced[17] = encode_png_bytes(from_float_rgba(tops))

    # AccessoryNeck (img 19): Ocean-Sapphire Maid Bow
    replaced[19] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 19), "#2563EB", "#60A5FA"))

    # Bottoms_01 (img 20): Jet-Black Pleated Maid Skirt with crisp Snow-White Ruffle Lace Hem
    skirt = to_float_rgba(extract_image_pil(gltf, orig_bin, 20))
    sh, sw = skirt.shape[:2]
    l_sk = lum(skirt[..., :3])[..., None]
    s_yn = np.linspace(0.0, 1.0, sh, dtype=np.float32)[:, None, None]
    black_pleats = hex_rgb("#151720")[None, None, :] * (0.45 + 1.05 * l_sk)
    white_hem = hex_rgb("#F8FAFC")[None, None, :] * (0.78 + 0.42 * l_sk)
    hem_blend = np.clip((s_yn - 0.855) / 0.035, 0.0, 1.0)
    skirt[..., :3] = np.clip(black_pleats * (1.0 - hem_blend) + white_hem * hem_blend, 0.0, 1.0)
    replaced[20] = encode_png_bytes(from_float_rgba(skirt))

    # Body_00 (img 15): Convert dark brown knee-high socks (left/right leg columns, yn > 0.675) to crisp White Maid Stockings + blue ribbon!
    body = to_float_rgba(extract_image_pil(gltf, orig_bin, 15))
    bh, bw = body.shape[:2]
    byy, bxx = np.mgrid[0:bh, 0:bw].astype(np.float32)
    byn, bxn = byy / bh, bxx / bw
    leg_cols = (bxn < 0.228) | (bxn > 0.772)
    sock_zone = leg_cols & (byn > 0.678)
    ribbon_band = leg_cols & (byn > 0.678) & (byn < 0.702)
    l_b = lum(body[..., :3])[..., None]
    white_sock = hex_rgb("#F8FAFC")[None, None, :] * (0.86 + 0.28 * l_b)
    blue_band = hex_rgb("#2563EB")[None, None, :] * (0.75 + 0.45 * l_b)
    body[sock_zone, :3] = np.clip(white_sock[sock_zone], 0.0, 1.0)
    body[ribbon_band, :3] = np.clip(blue_band[ribbon_band], 0.0, 1.0)
    replaced[15] = encode_png_bytes(from_float_rgba(body))

    # Shoes_01 (img 21): Midnight-Navy/Black Mary-Jane Maid Shoes
    shoes = to_float_rgba(extract_image_pil(gltf, orig_bin, 21))
    l_sh = lum(shoes[..., :3])[..., None]
    shoes[..., :3] = np.clip(hex_rgb("#161B2E")[None, None, :] * (0.55 + 1.35 * l_sh), 0.0, 1.0)
    replaced[21] = encode_png_bytes(from_float_rgba(shoes))

    update_vrm_meta_and_thumbnail(gltf, replaced, "大肥鱼 · 干饭 DeepSeek", WORKSPACE / "packs/dafeiyu/preview.png")
    out_path = WORKSPACE / "packs/dafeiyu/model/avatar.vrm"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(repack_glb(gltf, orig_bin, replaced))
    return out_path


def customize_gemini_chan() -> Path:
    """
    2. gemini-chan (Gemini 娘 · 紫发粉金异瞳星穹猫娘)
    Base: Victoria_Rubin.vrm
    """
    gltf, orig_bin = parse_glb(CANDIDATE_DIR / "Victoria_Rubin.vrm")
    replaced: Dict[int, bytes] = {}
    extra_pngs: List[Tuple[str, bytes]] = []

    # Hide green side ribbon (mat 15) cleanly so 3D cat_ears & starlight take center stage
    trans_tex = ensure_transparent_texture(gltf, extra_pngs)
    hide_material_lossless(gltf, 15, trans_tex)

    # Hair: Dreamy Starry Lavender-Purple (#A855F7) -> Celestial Sky-Blue (#60A5FA) ombré
    replaced[19] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 19), "#8B5CF6", "#A78BFA", "#9333EA"))
    replaced[22] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 22), "#A855F7", "#67E8F9", "#818CF8"))
    replaced[25] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 25), "#A855F7", "#7DD3FC", "#8B5CF6"))
    for midx in (12, 13, 14):
        set_material_color(gltf, midx, [1.0, 1.0, 1.0, 1.0], [0.72, 0.62, 0.96])
    set_material_color(gltf, 4, [0.46, 0.28, 0.68, 1.0], [0.62, 0.45, 0.85])  # Eyebrows

    # True Pink-Gold Starry Heterochromia Eyes (Left half vs Right half of EyeIris_00)
    # Check left/right UV: in VRoid F00, u < 0.5 is right eye (viewer-left), u >= 0.5 is left eye (viewer-right)!
    # Matches gemini-chan/preview.png: viewer-left eye = Rose-Pink, viewer-right eye = Starry Amber-Gold!
    replaced[9] = encode_png_bytes(
        recolor_iris(
            extract_image_pil(gltf, orig_bin, 9),
            left_top_hex="#BE185D",
            left_bot_hex="#F9A8D4",
            right_top_hex="#B45309",
            right_bot_hex="#FEF08A",
        )
    )

    # Face: Sweet rosy moe cheek blush
    replaced[11] = encode_png_bytes(add_moe_cheek_blush(extract_image_pil(gltf, orig_bin, 11), strength=0.18))

    # Onepiece_01 (img 17): White lace puff sleeves + Starry Lavender-Indigo Ruffled Dress with gold star speckles
    dress = to_float_rgba(extract_image_pil(gltf, orig_bin, 17))
    dh, dw = dress.shape[:2]
    dyy, dxx = np.mgrid[0:dh, 0:dw].astype(np.float32)
    dyn, dxn = dyy / dh, dxx / dw
    l_d = lum(dress[..., :3])

    # Detect golden clasps/brooch (high R & G, lower B) to keep gleaming starry gold!
    is_gold = (dress[..., 0] > 0.72) & (dress[..., 1] > 0.52) & (dress[..., 2] < 0.48) & ((dress[..., 0] - dress[..., 2]) > 0.35)
    # Detect pink regions (chest bow & inner ruffled skirt where R - G > 0.06)
    # Real pink fabric has B >= G - 0.03 (magenta/rose), whereas warm cream-beige overskirt has G > B + 0.08!
    is_pink = ((dress[..., 0] - dress[..., 1]) > 0.055) & (dress[..., 2] >= dress[..., 1] - 0.03)

    # Upper half (dyn < 0.52): crisp white sleeves + pastel amethyst chest bow
    upper = dyn < 0.52
    # Lower half (dyn >= 0.52): outer overskirt -> deep starry midnight-indigo (#4C1D95 -> #6D28D9), inner ruffles -> lavender & white lace!
    lower = dyn >= 0.52
    white_lace_hem = lower & (dyn > 0.915)

    out_d = dress.copy()
    # Upper white lace gets cool lavender-white polish, upper pink ribbon becomes dreamy lilac-violet (#A855F7)
    out_d[upper & ~is_pink & ~is_gold, :3] = np.clip(
        hex_rgb("#F5F3FF")[None, :] * (0.76 + 0.30 * l_d[upper & ~is_pink & ~is_gold, None]), 0.0, 1.0
    )
    out_d[upper & is_pink & ~is_gold, :3] = np.clip(
        hex_rgb("#A855F7")[None, :] * (0.55 + 0.60 * l_d[upper & is_pink & ~is_gold, None]), 0.0, 1.0
    )
    # Lower overskirt (originally cream): deep starry royal violet-indigo!
    out_d[lower & ~is_pink & ~is_gold, :3] = np.clip(
        hex_rgb("#4C1D95")[None, :] * (0.42 + 0.85 * l_d[lower & ~is_pink & ~is_gold, None]), 0.0, 1.0
    )
    # Lower inner ruffle skirt (originally pink): dreamy amethyst-lavender gradient!
    out_d[lower & is_pink & ~is_gold, :3] = np.clip(
        hex_rgb("#8B5CF6")[None, :] * (0.52 + 0.68 * l_d[lower & is_pink & ~is_gold, None]), 0.0, 1.0
    )
    # Crisp snow-white ruffle hem
    out_d[white_lace_hem, :3] = np.clip(
        hex_rgb("#F8FAFC")[None, :] * (0.80 + 0.28 * l_d[white_lace_hem, None]), 0.0, 1.0
    )
    # Gleaming gold star clasps
    out_d[is_gold, :3] = np.clip(hex_rgb("#FBBF24")[None, :] * (0.75 + 0.45 * l_d[is_gold, None]), 0.0, 1.0)

    # Sprinkle subtle twinkling golden star dots across the midnight-violet overskirt!
    rng = np.random.default_rng(42)
    for _ in range(110):
        sx = int(rng.uniform(0.06, 0.94) * dw)
        sy = int(rng.uniform(0.56, 0.88) * dh)
        r = int(max(2, dw // 340))
        y0, y1 = max(0, sy - r), min(dh, sy + r + 1)
        x0, x1 = max(0, sx - r), min(dw, sx + r + 1)
        if np.any(out_d[y0:y1, x0:x1, 3] > 0.5):
            out_d[y0:y1, x0:x1, :3] = hex_rgb("#FDE047")

    replaced[17] = encode_png_bytes(from_float_rgba(out_d))

    # Shoes_01 (img 18): Pastel Lavender-Violet Ribbon Shoes with Golden Star Clasps
    shoes = to_float_rgba(extract_image_pil(gltf, orig_bin, 18))
    l_sh = lum(shoes[..., :3])
    sh_gold = (shoes[..., 0] > 0.72) & (shoes[..., 1] > 0.55) & ((shoes[..., 0] - shoes[..., 2]) > 0.18)
    shoes[~sh_gold, :3] = np.clip(hex_rgb("#9F7AEA")[None, :] * (0.55 + 0.62 * l_sh[~sh_gold, None]), 0.0, 1.0)
    shoes[sh_gold, :3] = np.clip(hex_rgb("#FBBF24")[None, :] * (0.80 + 0.40 * l_sh[sh_gold, None]), 0.0, 1.0)
    replaced[18] = encode_png_bytes(from_float_rgba(shoes))

    update_vrm_meta_and_thumbnail(gltf, replaced, "Gemini 娘 · 星穹异瞳猫娘", WORKSPACE / "packs/gemini-chan/preview.png")
    out_path = WORKSPACE / "packs/gemini-chan/model/avatar.vrm"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(repack_glb(gltf, orig_bin, replaced, extra_png_images=extra_pngs))
    return out_path


def customize_doubao_hanpi() -> Path:
    """
    3. doubao-hanpi (憨批豆包 · 短棕发黑衣元气活宝搭子)
    Base: sister1.0.vrm (VRM 1.0)
    """
    gltf, orig_bin = parse_glb(CANDIDATE_DIR / "sister1.0.vrm")
    replaced: Dict[int, bytes] = {}
    extra_pngs: List[Tuple[str, bytes]] = []

    # Hide school tie bow (mat 10) cleanly for casual black crew/pullover look
    trans_tex = ensure_transparent_texture(gltf, extra_pngs)
    hide_material_lossless(gltf, 10, trans_tex)

    # Hair (img 13, img 20): Warm lively Chestnut-Brown (#5C3A21 -> #8B5A2B highlight)
    for ii in (13, 20):
        h_arr = to_float_rgba(extract_image_pil(gltf, orig_bin, ii))
        l_h = lum(h_arr[..., :3])[..., None]
        h_arr[..., :3] = np.clip(hex_rgb("#633E24")[None, None, :] * (0.45 + 1.35 * l_h), 0.0, 1.0)
        replaced[ii] = encode_png_bytes(from_float_rgba(h_arr))
    set_material_color(gltf, 9, [1.0, 1.0, 1.0, 1.0], [0.42, 0.26, 0.16])
    set_material_color(gltf, 15, [1.0, 1.0, 1.0, 1.0], [0.42, 0.26, 0.16])

    # Eyes (img 3): Warm lively Chocolate-Amber round eyes
    replaced[3] = encode_png_bytes(recolor_iris(extract_image_pil(gltf, orig_bin, 3), "#451A03", "#D97706"))

    # Face (img 5): Energetic warm peach blush
    replaced[5] = encode_png_bytes(add_moe_cheek_blush(extract_image_pil(gltf, orig_bin, 5), strength=0.16))

    # Tops_01 (img 16) & Tops_02 (img 17): Sleek Matte Charcoal-Black Casual Top (#1F2026)
    set_material_color(gltf, 11, [1.0, 1.0, 1.0, 1.0], [0.14, 0.14, 0.18])
    set_material_color(gltf, 12, [1.0, 1.0, 1.0, 1.0], [0.16, 0.16, 0.20])
    for ii, base_hex in [(16, "#202128"), (17, "#272830")]:
        t_arr = to_float_rgba(extract_image_pil(gltf, orig_bin, ii))
        l_t = lum(t_arr[..., :3])[..., None]
        t_arr[..., :3] = np.clip(hex_rgb(base_hex)[None, None, :] * (0.45 + 0.72 * l_t), 0.0, 1.0)
        replaced[ii] = encode_png_bytes(from_float_rgba(t_arr))

    # Bottoms_01 (img 18): Solid Dark Charcoal-Slate Casual Bottoms (#22242C), smoothing out beige plaid grid
    bot_im = extract_image_pil(gltf, orig_bin, 18)
    bot_blur = bot_im.filter(ImageFilter.GaussianBlur(radius=9))
    b_arr = to_float_rgba(bot_blur)
    l_b = lum(b_arr[..., :3])[..., None]
    b_arr[..., :3] = np.clip(hex_rgb("#23252E")[None, None, :] * (0.50 + 0.85 * l_b), 0.0, 1.0)
    b_arr[..., 3] = to_float_rgba(bot_im)[..., 3]
    replaced[18] = encode_png_bytes(from_float_rgba(b_arr))
    set_material_color(gltf, 13, [1.0, 1.0, 1.0, 1.0], [0.15, 0.16, 0.20])

    # Shoes_01 (img 19): Black & Crisp White Casual Sneakers
    sh_arr = to_float_rgba(extract_image_pil(gltf, orig_bin, 19))
    l_s = lum(sh_arr[..., :3])
    sh_h, sh_w = sh_arr.shape[:2]
    syy, _ = np.mgrid[0:sh_h, 0:sh_w].astype(np.float32)
    syn = syy / sh_h
    # Top 36% of VRoid shoe texture is the outsole/welt -> make crisp sneaker white; lower body -> matte black canvas!
    sole_zone = syn < 0.36
    sh_arr[sole_zone, :3] = np.clip(hex_rgb("#F8FAFC")[None, :] * (0.85 + 0.35 * l_s[sole_zone, None]), 0.0, 1.0)
    sh_arr[~sole_zone, :3] = np.clip(hex_rgb("#1C1D24")[None, :] * (0.52 + 0.90 * l_s[~sole_zone, None]), 0.0, 1.0)
    replaced[19] = encode_png_bytes(from_float_rgba(sh_arr))

    update_vrm_meta_and_thumbnail(gltf, replaced, "憨批豆包 · 元气活宝搭子", WORKSPACE / "packs/doubao-hanpi/preview.png")
    out_path = WORKSPACE / "packs/doubao-hanpi/model/avatar.vrm"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(repack_glb(gltf, orig_bin, replaced, extra_png_images=extra_pngs))
    return out_path


def customize_claude_ojou() -> Path:
    """
    4. claude-ojou (Claude 大小姐 · 铜橘长发米白黑金维多利亚宫廷大小姐)
    Base: Victoria_Rubin.vrm
    """
    gltf, orig_bin = parse_glb(CANDIDATE_DIR / "Victoria_Rubin.vrm")
    replaced: Dict[int, bytes] = {}

    # Hair: Warm Rich Copper-Orange -> Sunlit Amber-Gold Victorian Curls
    replaced[19] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 19), "#9A3412", "#D97706", "#C2410C"))
    replaced[22] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 22), "#B45309", "#F59E0B", "#D97706"))
    replaced[25] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 25), "#B45309", "#EA580C", "#D97706"))
    replaced[26] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 26), "#1C1917", "#D97706", "#292524"))
    for midx in (12, 13, 14):
        set_material_color(gltf, midx, [1.0, 1.0, 1.0, 1.0], [0.72, 0.36, 0.14])
    set_material_color(gltf, 15, [1.0, 1.0, 1.0, 1.0], [0.22, 0.18, 0.15])  # Charcoal-gold hair ribbon
    set_material_color(gltf, 4, [0.58, 0.26, 0.09, 1.0], [0.74, 0.38, 0.15])  # Copper eyebrows

    # Eyes: Noble Warm Amber-Gold Ojou Eyes
    replaced[9] = encode_png_bytes(recolor_iris(extract_image_pil(gltf, orig_bin, 9), "#78350F", "#FCD34D"))

    # Onepiece_01 (img 17): Cream-Ivory, Velvet Jet-Black & Antique-Gold Victorian Lace Gown
    dress = to_float_rgba(extract_image_pil(gltf, orig_bin, 17))
    dh, dw = dress.shape[:2]
    dyy, _ = np.mgrid[0:dh, 0:dw].astype(np.float32)
    dyn = dyy / dh
    l_d = lum(dress[..., :3])

    is_gold = (dress[..., 0] > 0.72) & (dress[..., 1] > 0.52) & (dress[..., 2] < 0.48) & ((dress[..., 0] - dress[..., 2]) > 0.35)
    # Real pink fabric has B >= G - 0.03 (magenta/rose), whereas warm cream-beige overskirt has G > B + 0.08!
    is_pink = ((dress[..., 0] - dress[..., 1]) > 0.055) & (dress[..., 2] >= dress[..., 1] - 0.03)
    upper = dyn < 0.52
    lower = dyn >= 0.52
    cream_lace_hem = lower & (dyn > 0.915)

    out_d = dress.copy()
    # Upper sleeves & lace collar -> Warm Victorian Cream-Ivory (#FFFBEB)
    out_d[upper & ~is_pink & ~is_gold, :3] = np.clip(
        hex_rgb("#FEF7E6")[None, :] * (0.78 + 0.28 * l_d[upper & ~is_pink & ~is_gold, None]), 0.0, 1.0
    )
    # Upper chest bow -> Jet-Black Velvet (#1C1917) matching claude-ojou/preview.png neck bow!
    out_d[upper & is_pink & ~is_gold, :3] = np.clip(
        hex_rgb("#1F1C1A")[None, :] * (0.45 + 0.55 * l_d[upper & is_pink & ~is_gold, None]), 0.0, 1.0
    )
    # Lower outer draped overskirt -> Warm Cream-Ivory & Antique Champagne Brocade (#FBF0D9)
    out_d[lower & ~is_pink & ~is_gold, :3] = np.clip(
        hex_rgb("#F9ECCF")[None, :] * (0.72 + 0.34 * l_d[lower & ~is_pink & ~is_gold, None]), 0.0, 1.0
    )
    # Lower inner ruffled petticoat -> Velvet Charcoal-Black (#211D1A) with warm copper-gold belt/hem transition!
    copper_band = lower & is_pink & ~is_gold & (dyn > 0.83) & (dyn <= 0.915)
    out_d[lower & is_pink & ~is_gold, :3] = np.clip(
        hex_rgb("#221E1B")[None, :] * (0.42 + 0.58 * l_d[lower & is_pink & ~is_gold, None]), 0.0, 1.0
    )
    out_d[copper_band, :3] = np.clip(
        hex_rgb("#D97706")[None, :] * (0.62 + 0.52 * l_d[copper_band, None]), 0.0, 1.0
    )
    out_d[cream_lace_hem, :3] = np.clip(
        hex_rgb("#FFFBEB")[None, :] * (0.80 + 0.28 * l_d[cream_lace_hem, None]), 0.0, 1.0
    )
    out_d[is_gold, :3] = np.clip(hex_rgb("#F59E0B")[None, :] * (0.78 + 0.42 * l_d[is_gold, None]), 0.0, 1.0)
    replaced[17] = encode_png_bytes(from_float_rgba(out_d))

    # Body_00 (img 15): Warm Champagne-Ivory Victorian Lace Stockings
    body = to_float_rgba(extract_image_pil(gltf, orig_bin, 15))
    bh, bw = body.shape[:2]
    byy, bxx = np.mgrid[0:bh, 0:bw].astype(np.float32)
    byn, bxn = byy / bh, bxx / bw
    stocking_mask = ((bxn < 0.228) | (bxn > 0.772)) & (byn > 0.54) & (lum(body[..., :3]) > 0.80)
    l_b = lum(body[..., :3])
    body[stocking_mask, :3] = np.clip(hex_rgb("#FDF6E7")[None, :] * (0.78 + 0.25 * l_b[stocking_mask, None]), 0.0, 1.0)
    replaced[15] = encode_png_bytes(from_float_rgba(body))

    # Shoes_01 (img 18): Cream-Ivory & Velvet-Black / Antique-Gold Victorian Heels
    shoes = to_float_rgba(extract_image_pil(gltf, orig_bin, 18))
    l_sh = lum(shoes[..., :3])
    sh_gold = (shoes[..., 0] > 0.72) & (shoes[..., 1] > 0.55) & ((shoes[..., 0] - shoes[..., 2]) > 0.18)
    sh_ribbon = (shoes[..., 0] - shoes[..., 1]) > 0.14
    shoes[~sh_gold & ~sh_ribbon, :3] = np.clip(
        hex_rgb("#F8EDD6")[None, :] * (0.72 + 0.35 * l_sh[~sh_gold & ~sh_ribbon, None]), 0.0, 1.0
    )
    shoes[sh_ribbon & ~sh_gold, :3] = np.clip(
        hex_rgb("#26211E")[None, :] * (0.50 + 0.55 * l_sh[sh_ribbon & ~sh_gold, None]), 0.0, 1.0
    )
    shoes[sh_gold, :3] = np.clip(hex_rgb("#F59E0B")[None, :] * (0.80 + 0.40 * l_sh[sh_gold, None]), 0.0, 1.0)
    replaced[18] = encode_png_bytes(from_float_rgba(shoes))

    update_vrm_meta_and_thumbnail(gltf, replaced, "Claude 大小姐 · 维多利亚宫廷", WORKSPACE / "packs/claude-ojou/preview.png")
    out_path = WORKSPACE / "packs/claude-ojou/model/avatar.vrm"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(repack_glb(gltf, orig_bin, replaced))
    return out_path


def customize_doujie_heisi() -> Path:
    """
    5. doujie-heisi (美女豆姐 · 深发黑开衫酒红围巾灰短裙透肉黑丝御姐)
    Base: Sendagaya_Shino.vrm
    """
    gltf, orig_bin = parse_glb(CANDIDATE_DIR / "Sendagaya_Shino.vrm")
    replaced: Dict[int, bytes] = {}

    # Hair: Deep Silky Raven-Espresso Black (#1A1820) with visible soft warm highlights + Wine-Red Hairclip
    replaced[22] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 22), "#18171E", "#24222C", "#1E1C26", highlight_boost=0.10))
    replaced[25] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 25), "#18171E", "#272430", "#1F1D27", highlight_boost=0.10))
    replaced[28] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 28), "#881337", "#BE123C"))
    set_material_color(gltf, 14, [1.0, 1.0, 1.0, 1.0], [0.58, 0.54, 0.62])
    set_material_color(gltf, 15, [1.0, 1.0, 1.0, 1.0], [0.58, 0.54, 0.62])
    set_material_color(gltf, 16, [1.0, 1.0, 1.0, 1.0], [0.65, 0.22, 0.32])
    set_material_color(gltf, 4, [0.14, 0.12, 0.15, 1.0], [0.26, 0.22, 0.28])

    # Eyes: Warm Magnetic Espresso-Amber Onee-san Eyes
    replaced[9] = encode_png_bytes(recolor_iris(extract_image_pil(gltf, orig_bin, 9), "#3B1806", "#F59E0B"))

    # Face: Gentle warm rose cheek & soft mature coral lip warmth
    face_im = add_moe_cheek_blush(extract_image_pil(gltf, orig_bin, 11), strength=0.12)
    replaced[11] = encode_png_bytes(face_im)

    # Tops_01 (img 17): Cohesive Sleek Jet-Black Knit Cardigan (#17171D) across both bodice AND sleeves!
    tops = to_float_rgba(extract_image_pil(gltf, orig_bin, 17))
    l_t = lum(tops[..., :3])[..., None]
    tops[..., :3] = np.clip(hex_rgb("#18181F")[None, None, :] * (0.46 + 0.68 * l_t), 0.0, 1.0)
    replaced[17] = encode_png_bytes(from_float_rgba(tops))

    # AccessoryNeck (img 19): Rich Cashmere Wine-Red (#9F1239) matching her 3D red_scarf
    replaced[19] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 19), "#881337", "#BE123C"))

    # Bottoms_01 (img 20): Tailored Dark Charcoal-Slate Grey Mini Skirt (#44444F)
    skirt = to_float_rgba(extract_image_pil(gltf, orig_bin, 20))
    l_sk = lum(skirt[..., :3])[..., None]
    skirt[..., :3] = np.clip(hex_rgb("#484954")[None, None, :] * (0.55 + 1.05 * l_sk), 0.0, 1.0)
    replaced[20] = encode_png_bytes(from_float_rgba(skirt))

    # Body_00 (img 15): Authentic Sheer Translucent Black Nylon Stockings (透肉黑丝) on Left & Right Leg Columns!
    body = to_float_rgba(extract_image_pil(gltf, orig_bin, 15))
    bh, bw = body.shape[:2]
    byy, bxx = np.mgrid[0:bh, 0:bw].astype(np.float32)
    byn, bxn = byy / bh, bxx / bw

    # Sample natural warm thigh skin tone from bare thigh area (yn ~ 0.53..0.63 inside leg columns; note yn < 0.495 are FOREARMS!)
    thigh_sample_mask = ((bxn > 0.04) & (bxn < 0.18)) & ((byn > 0.52) & (byn < 0.64))
    skin_base_rgb = np.median(body[thigh_sample_mask, :3], axis=0)

    for x_start, x_end in [(0.0, 0.228), (0.772, 1.0)]:
        # Strict leg-only UV region: yn >= 0.502 (below the black atlas divider separating arms from thighs!)
        col_mask = (bxn >= x_start) & (bxn <= x_end) & (byn >= 0.502) & (body[..., 3] > 0.1)
        if not np.any(col_mask):
            continue
        # Step 1: Remove the original knee-sock boundary at yn ~ 0.685 by reconstructing continuous smooth skin base
        orig_l = lum(body[..., :3])
        thigh_l_med = float(np.median(orig_l[col_mask & (byn < 0.65)]))
        sock_part = col_mask & (byn >= 0.672)
        sock_l_med = max(float(np.median(orig_l[sock_part])), 0.05) if np.any(sock_part) else 0.2
        clean_skin = body[..., :3].copy()
        lifted_l = np.clip(orig_l / sock_l_med * thigh_l_med, 0.55, 1.05)[..., None]
        clean_skin[sock_part] = np.clip(skin_base_rgb[None, :] * (lifted_l[sock_part] / max(thigh_l_med, 0.1)), 0.0, 1.0)

        # Step 2: Physically-inspired Cylindrical Fresnel Sheer Black Nylon (透肉黑丝)
        u_local = np.clip((bxn - x_start) / (x_end - x_start), 0.0, 1.0)
        fresnel_sheer = 0.54 * (np.maximum(0.0, np.sin(np.pi * u_local)) ** 1.30)
        vertical_sheer = np.clip(1.08 - 0.52 * np.clip((byn - 0.78) / 0.22, 0.0, 1.0), 0.36, 1.06)
        skin_transmit = np.clip(0.11 + fresnel_sheer * vertical_sheer, 0.11, 0.56)[..., None]

        # Top elastic satin thigh-high/pantyhose welt band right under mini skirt
        welt = (byn >= 0.502) & (byn < 0.520)
        nylon_black = hex_rgb("#131116")[None, None, :]
        warm_nylon_tint = clean_skin * hex_rgb("#A37E76")[None, None, :]
        sheer_rgb = nylon_black * (1.0 - skin_transmit) + warm_nylon_tint * skin_transmit
        sheer_rgb[welt] = hex_rgb("#0F0E13")

        body[col_mask, :3] = np.clip(sheer_rgb[col_mask], 0.0, 1.0)

    replaced[15] = encode_png_bytes(from_float_rgba(body))

    # Shoes_01 (img 21): Sleek Glossy Jet-Black High-Fashion Pumps
    shoes = to_float_rgba(extract_image_pil(gltf, orig_bin, 21))
    l_sh = lum(shoes[..., :3])[..., None]
    shoes[..., :3] = np.clip(hex_rgb("#121216")[None, None, :] * (0.45 + 1.45 * l_sh), 0.0, 1.0)
    replaced[21] = encode_png_bytes(from_float_rgba(shoes))

    update_vrm_meta_and_thumbnail(gltf, replaced, "美女豆姐 · 慵懒红围巾御姐", WORKSPACE / "packs/doujie-heisi/preview.png")
    out_path = WORKSPACE / "packs/doujie-heisi/model/avatar.vrm"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(repack_glb(gltf, orig_bin, replaced))
    return out_path


def customize_gpt_dragon() -> Path:
    """
    6. gpt-dragon (G 姐 · 银白长发香槟象牙白高冷白龙女王)
    Base: Vita.vrm
    """
    gltf, orig_bin = parse_glb(CANDIDATE_DIR / "Vita.vrm")
    replaced: Dict[int, bytes] = {}
    extra_pngs: List[Tuple[str, bytes]] = []

    # Hide futuristic neon hair antennae (mat 15) cleanly so 3D dragon_horns sit majestically on her silver hair
    trans_tex = ensure_transparent_texture(gltf, extra_pngs)
    hide_material_lossless(gltf, 15, trans_tex)

    # Hair: Pure Moonlit Platinum Silver-White across all hair materials (12, 13, 14)
    for ii in (19, 22, 25):
        replaced[ii] = encode_png_bytes(tint_grayscale_gradient(extract_image_pil(gltf, orig_bin, 22), "#EEF2F8", "#FFFFFF", "#F8FAFC"))
    for midx in (12, 13, 14):
        set_material_color(gltf, midx, [0.97, 0.98, 1.0, 1.0], [0.78, 0.83, 0.92])
    set_material_color(gltf, 4, [0.72, 0.76, 0.83, 1.0], [0.84, 0.87, 0.92])  # Silver eyebrows
    set_material_color(gltf, 3, [0.22, 0.28, 0.38, 1.0], [0.42, 0.48, 0.58])  # Cool silver-slate eyelashes

    # Face_00 (img 11): Surgically heal/remove cyan sci-fi cheek decals into seamless Alabaster-Porcelain Queen Skin!
    face_pil = extract_image_pil(gltf, orig_bin, 11)
    face = to_float_rgba(face_pil)
    # Cyan/green cyber decals have G > R * 0.92 or B > R * 0.86, whereas natural skin strictly has R > G + 0.08 > B!
    cyber_mask = (face[..., 1] > face[..., 0] * 0.91) | (face[..., 2] > face[..., 0] * 0.85)
    # Dilate mask by ~7px and feather so zero cyan halo remains!
    mask_pil = Image.fromarray((cyber_mask.astype(np.uint8) * 255), mode="L")
    mask_dilated = mask_pil.filter(ImageFilter.MaxFilter(size=13)).filter(ImageFilter.GaussianBlur(radius=4))
    m_weight = (np.asarray(mask_dilated, dtype=np.float32) / 255.0)[..., None]

    # Build clean porcelain skin reference by filling cyber pixels with median cheek skin and heavy smooth blur
    clean_skin_only = face[..., :3].copy()
    fh, fw = face.shape[:2]
    fyy, fxx = np.mgrid[0:fh, 0:fw].astype(np.float32)
    cheek_ref = (~cyber_mask) & (fyy / fh > 0.48) & (fyy / fh < 0.72) & (fxx / fw > 0.35) & (fxx / fw < 0.65)
    med_skin = np.median(clean_skin_only[cheek_ref], axis=0)
    hard_dil = np.asarray(mask_pil.filter(ImageFilter.MaxFilter(size=15)), dtype=np.float32) > 32
    clean_skin_only[hard_dil] = med_skin
    smooth_skin_pil = Image.fromarray(np.clip(clean_skin_only * 255.0, 0, 255).astype(np.uint8), mode="RGB").filter(
        ImageFilter.GaussianBlur(radius=14)
    )
    smooth_skin = np.asarray(smooth_skin_pil, dtype=np.float32) / 255.0
    face[..., :3] = face[..., :3] * (1.0 - m_weight) + smooth_skin * m_weight
    replaced[11] = encode_png_bytes(from_float_rgba(face))

    # Eyes (img 9): Mirror right icy-blue eye to both sides -> Crystalline Glacial Silver-Blue Dragon Queen Eyes
    replaced[9] = encode_png_bytes(
        recolor_iris(extract_image_pil(gltf, orig_bin, 9), "#1E3A8A", "#E0F2FE", mirror_right_to_left=True)
    )

    # Helper to convert Vita's dark-navy & neon-cyan fantasy outfit into Champagne Ivory-White & Pale Gold Silk Gown
    def cyber_to_ivory_queen(arr: np.ndarray, preserve_skin: bool = False) -> np.ndarray:
        out = arr.copy()
        r, g, b = arr[..., 0], arr[..., 1], arr[..., 2]
        l = lum(arr[..., :3])
        if preserve_skin:
            # Skin strictly has warm R > G > B and high brightness
            is_cloth = (b > r * 0.85) | (g > r * 0.92) | (l < 0.58)
        else:
            is_cloth = arr[..., 3] > 0.04

        # Bright cyan filigree trim vs dark navy silk fabric
        trim_t = np.clip((l - 0.36) / 0.45, 0.0, 1.0)[..., None]
        ivory_silk = hex_rgb("#F5F1E6")[None, None, :] * (0.82 + 0.24 * np.clip(l[..., None] * 1.4, 0.0, 1.0))
        champagne_gold = hex_rgb("#D6C39E")[None, None, :] * (0.88 + 0.20 * l[..., None])
        queen_rgb = np.clip(ivory_silk * (1.0 - trim_t) + champagne_gold * trim_t, 0.0, 1.0)

        if preserve_skin:
            # Dilate cloth mask by 5px before feathering so zero dark-navy halo remains on garter/sleeve edges!
            m_raw = Image.fromarray((is_cloth.astype(np.uint8) * 255), mode="L")
            m_dil = m_raw.filter(ImageFilter.MaxFilter(size=7)).filter(ImageFilter.GaussianBlur(radius=2.0))
            mw = (np.asarray(m_dil, dtype=np.float32) / 255.0)[..., None]
            clean_base = arr[..., :3].copy()
            clean_base[is_cloth] = hex_rgb("#F7F3EA")
            sheer_queen = queen_rgb * 0.90 + clean_base * 0.10
            out[..., :3] = clean_base * (1.0 - mw) + sheer_queen * mw
        else:
            out[is_cloth, :3] = queen_rgb[is_cloth]
        return out

    replaced[17] = encode_png_bytes(from_float_rgba(cyber_to_ivory_queen(to_float_rgba(extract_image_pil(gltf, orig_bin, 17)), preserve_skin=False)))
    replaced[15] = encode_png_bytes(from_float_rgba(cyber_to_ivory_queen(to_float_rgba(extract_image_pil(gltf, orig_bin, 15)), preserve_skin=True)))
    replaced[18] = encode_png_bytes(from_float_rgba(cyber_to_ivory_queen(to_float_rgba(extract_image_pil(gltf, orig_bin, 18)), preserve_skin=False)))

    update_vrm_meta_and_thumbnail(gltf, replaced, "G 姐 · 白龙女王", WORKSPACE / "packs/gpt-dragon/preview.png")
    out_path = WORKSPACE / "packs/gpt-dragon/model/avatar.vrm"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(repack_glb(gltf, orig_bin, replaced, extra_png_images=extra_pngs))
    return out_path


# ---------------------------------------------------------------------------
# Preview Polish & Visual Verification Sheet Renderer
# ---------------------------------------------------------------------------

def polish_pack_previews() -> None:
    """
    Ensure all 6 packs/<id>/preview.png are crisp 512x512 RGBA transparent PNGs
    with harmonious ~88% vertical character fill (lifting tiny small-framed previews like doujie-heisi).
    """
    for pid in ("dafeiyu", "gemini-chan", "doubao-hanpi", "claude-ojou", "doujie-heisi", "gpt-dragon"):
        p = WORKSPACE / "packs" / pid / "preview.png"
        im = Image.open(p).convert("RGBA")
        arr = np.asarray(im)
        alpha = arr[:, :, 3]
        ys, xs = np.where(alpha > 16)
        if len(ys) == 0:
            continue
        ymin, ymax = int(ys.min()), int(ys.max())
        xmin, xmax = int(xs.min()), int(xs.max())
        ch_h = ymax - ymin + 1
        ch_w = xmax - xmin + 1
        fill_ratio = max(ch_h, ch_w) / max(im.size)
        # Only upscale/re-center if character occupies < 82% of canvas, preserving crisp transparent framing
        if fill_ratio < 0.82 or im.size != (512, 512):
            crop = im.crop((xmin, ymin, xmax + 1, ymax + 1))
            target_span = 468
            sc = min(target_span / ch_w, target_span / ch_h)
            nw, nh = max(1, int(round(ch_w * sc))), max(1, int(round(ch_h * sc)))
            resized = crop.resize((nw, nh), Image.Resampling.LANCZOS)
            canvas = Image.new("RGBA", (512, 512), (0, 0, 0, 0))
            canvas.paste(resized, ((512 - nw) // 2, 512 - 18 - nh))
            canvas.save(p, format="PNG")


def build_verification_sheet(built_paths: List[Tuple[str, Path]]) -> Path:
    sys.path.insert(0, str(WORKSPACE / "scripts"))
    import inspect_vrm_candidates as ivc

    PREVIEW_VERIFY_DIR.mkdir(parents=True, exist_ok=True)
    cols = 3
    rows = 2
    cw, ch = 420, 610
    sheet = Image.new("RGBA", (cols * cw, rows * ch), (20, 22, 32, 255))
    draw = ImageDraw.Draw(sheet)

    for idx, (pid, vrm_path) in enumerate(built_paths):
        gltf, bin_blob = parse_glb(vrm_path)
        # Also render a zoomed head-and-bust inset alongside full-body!
        fb = ivc.render_fullbody_preview(gltf, bin_blob, width=250, height=540)
        fb.save(PREVIEW_VERIFY_DIR / f"{pid}_3d_fullbody.png")

        # Extract customized iris & main dress/body swatch
        r, col = divmod(idx, cols)
        x0, y0 = col * cw, r * ch
        draw.rectangle([x0 + 6, y0 + 6, x0 + cw - 6, y0 + ch - 6], fill=(28, 30, 44, 255), outline=(82, 96, 136, 255), width=2)
        draw.text((x0 + 16, y0 + 14), f"{pid} -> {vrm_path.relative_to(WORKSPACE)}", fill=(250, 245, 180, 255))
        sheet.paste(fb, (x0 + 14, y0 + 44))

        # Paste pack preview.png top-right + customized iris bottom-right for side-by-side reference!
        prev = Image.open(WORKSPACE / "packs" / pid / "preview.png").convert("RGBA").resize((136, 136), Image.Resampling.LANCZOS)
        pbg = Image.new("RGBA", (136, 136), (46, 48, 66, 255))
        pbg.alpha_composite(prev)
        sheet.paste(pbg, (x0 + 272, y0 + 50))
        draw.text((x0 + 274, y0 + 190), "Target Identity", fill=(180, 220, 255, 255))

        # Customized iris
        iris_idx = 3 if pid == "doubao-hanpi" else 9
        iris_im = extract_image_pil(gltf, bin_blob, iris_idx).resize((136, 100), Image.Resampling.LANCZOS)
        ibg = Image.new("RGBA", (136, 100), (46, 48, 66, 255))
        ibg.alpha_composite(iris_im)
        sheet.paste(ibg, (x0 + 272, y0 + 222))
        draw.text((x0 + 274, y0 + 326), "Custom Iris", fill=(180, 220, 255, 255))

        # Customized main cloth/body texture
        cloth_idx = 16 if pid == "doubao-hanpi" else (15 if pid == "doujie-heisi" else 17)
        cloth_im = extract_image_pil(gltf, bin_blob, cloth_idx).resize((136, 136), Image.Resampling.LANCZOS)
        cbg = Image.new("RGBA", (136, 136), (46, 48, 66, 255))
        cbg.alpha_composite(cloth_im)
        sheet.paste(cbg, (x0 + 272, y0 + 358))
        draw.text((x0 + 274, y0 + 498), "Custom Cloth/Legs", fill=(180, 220, 255, 255))

    out_sheet = PREVIEW_VERIFY_DIR / "_all_6_customized_3d.png"
    sheet.save(out_sheet)
    return out_sheet


def main() -> int:
    polish_pack_previews()

    builders: List[Tuple[str, Callable[[], Path]]] = [
        ("dafeiyu", customize_dafeiyu),
        ("gemini-chan", customize_gemini_chan),
        ("doubao-hanpi", customize_doubao_hanpi),
        ("claude-ojou", customize_claude_ojou),
        ("doujie-heisi", customize_doujie_heisi),
        ("gpt-dragon", customize_gpt_dragon),
    ]

    built: List[Tuple[str, Path]] = []
    print("Building & validating 6 customized 3D VRM avatars...")
    for pid, fn in builders:
        out_p = fn()
        stats = validate_vrm_file(out_p)
        built.append((pid, out_p))
        print(
            f"  [PASS] {pid:13s} -> {stats['file']} "
            f"({stats['sizeMB']}MB, VRM {stats['vrmVersion']}, "
            f"bones={stats['humanoidBones']}, springs={stats['springChains']}, exprs={stats['expressions']})"
        )

    sheet_path = build_verification_sheet(built)
    print(f"\nSaved visual verification sheet -> {sheet_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
