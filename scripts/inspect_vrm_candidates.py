#!/usr/bin/env python3
"""
Audit and inspect VRM 0.x / 1.0 candidate models in /tmp/agy-pet-3d-staging/candidates/.
Extracts GLB JSON + BIN chunks, thumbnails, main textures, vertex/face counts,
MToon materials, SpringBone chains, BlendShape/Expression completeness, humanoid bones,
and renders visual inspection cards & overview sheets for direct visual selection.
"""

from __future__ import annotations

import io
import json
import os
import struct
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from PIL import Image, ImageDraw, ImageFont

GLB_MAGIC = 0x46546C67  # 'glTF'
CHUNK_JSON = 0x4E4F534A  # 'JSON'
CHUNK_BIN = 0x004E4942   # 'BIN\x00'

CANDIDATE_DIR = Path("/tmp/agy-pet-3d-staging/candidates")
OUT_DIR = Path("/tmp/agy-pet-3d-staging/candidate_thumbs")


def parse_glb(path: Path) -> Tuple[Dict[str, Any], bytes, int]:
    data = path.read_bytes()
    if len(data) < 20:
        raise ValueError(f"{path.name}: file too small ({len(data)} bytes)")
    magic, version, total_len = struct.unpack_from("<III", data, 0)
    if magic != GLB_MAGIC:
        raise ValueError(f"{path.name}: invalid GLB magic 0x{magic:08x}")
    offset = 12
    json_obj: Optional[Dict[str, Any]] = None
    bin_blob = b""
    while offset + 8 <= len(data):
        chunk_len, chunk_type = struct.unpack_from("<II", data, offset)
        offset += 8
        chunk_data = data[offset : offset + chunk_len]
        offset += chunk_len
        if chunk_type == CHUNK_JSON:
            json_obj = json.loads(chunk_data.decode("utf-8"))
        elif chunk_type == CHUNK_BIN:
            bin_blob = chunk_data
    if json_obj is None:
        raise ValueError(f"{path.name}: missing JSON chunk")
    return json_obj, bin_blob, total_len


def extract_image_bytes(gltf: Dict[str, Any], bin_blob: bytes, img_idx: int) -> Optional[bytes]:
    images = gltf.get("images") or []
    if img_idx < 0 or img_idx >= len(images):
        return None
    img_def = images[img_idx]
    if "bufferView" in img_def:
        bv_idx = img_def["bufferView"]
        bvs = gltf.get("bufferViews") or []
        if 0 <= bv_idx < len(bvs):
            bv = bvs[bv_idx]
            off = bv.get("byteOffset", 0)
            length = bv.get("byteLength", 0)
            return bin_blob[off : off + length]
    uri = img_def.get("uri", "")
    if uri.startswith("data:") and ";base64," in uri:
        import base64
        return base64.b64decode(uri.split(";base64,", 1)[1])
    return None


def load_pil_image(raw: Optional[bytes]) -> Optional[Image.Image]:
    if not raw:
        return None
    try:
        im = Image.open(io.BytesIO(raw))
        im.load()
        return im.convert("RGBA")
    except Exception:
        return None


def compute_geometry_stats(gltf: Dict[str, Any]) -> Tuple[int, int]:
    accessors = gltf.get("accessors") or []
    total_verts = 0
    total_tris = 0
    for mesh in gltf.get("meshes") or []:
        for prim in mesh.get("primitives") or []:
            mode = prim.get("mode", 4)
            if mode != 4:  # TRIANGLES
                continue
            attrs = prim.get("attributes") or {}
            pos_idx = attrs.get("POSITION")
            v_count = 0
            if pos_idx is not None and 0 <= pos_idx < len(accessors):
                v_count = int(accessors[pos_idx].get("count", 0))
                total_verts += v_count
            idx_acc = prim.get("indices")
            if idx_acc is not None and 0 <= idx_acc < len(accessors):
                i_count = int(accessors[idx_acc].get("count", 0))
                total_tris += i_count // 3
            else:
                total_tris += v_count // 3
    return total_verts, total_tris


def compute_node_world_positions(gltf: Dict[str, Any]) -> Dict[int, Tuple[float, float, float]]:
    """Compute approximate world translation of all nodes (sufficient for T-pose humanoid bone heights)."""
    import numpy as np

    nodes = gltf.get("nodes") or []
    children_map: Dict[int, List[int]] = {}
    has_parent = set()
    for idx, nd in enumerate(nodes):
        for ch in nd.get("children") or []:
            children_map.setdefault(idx, []).append(ch)
            has_parent.add(ch)

    def quat_to_mat(q: List[float]) -> np.ndarray:
        x, y, z, w = q
        return np.array([
            [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
            [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
            [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)],
        ], dtype=float)

    def local_mat(nd: Dict[str, Any]) -> np.ndarray:
        if "matrix" in nd:
            return np.array(nd["matrix"], dtype=float).reshape((4, 4)).T
        m = np.eye(4, dtype=float)
        s = nd.get("scale", [1.0, 1.0, 1.0])
        r = nd.get("rotation", [0.0, 0.0, 0.0, 1.0])
        t = nd.get("translation", [0.0, 0.0, 0.0])
        rs = quat_to_mat(r) @ np.diag(s)
        m[:3, :3] = rs
        m[:3, 3] = t
        return m

    world_pos: Dict[int, Tuple[float, float, float]] = {}

    def dfs(n_idx: int, parent_m: np.ndarray) -> None:
        wm = parent_m @ local_mat(nodes[n_idx])
        world_pos[n_idx] = (float(wm[0, 3]), float(wm[1, 3]), float(wm[2, 3]))
        for ch in children_map.get(n_idx, []):
            dfs(ch, wm)

    roots = [i for i in range(len(nodes)) if i not in has_parent]
    eye = np.eye(4, dtype=float)
    for r in roots:
        dfs(r, eye)
    return world_pos


def render_fullbody_preview(gltf: Dict[str, Any], bin_blob: bytes, width: int = 380, height: int = 560) -> Image.Image:
    """Software-rasterize full-body T-pose front view with actual UV textures & baseColorFactor."""
    import numpy as np

    accessors = gltf.get("accessors") or []
    bvs = gltf.get("bufferViews") or []
    materials = gltf.get("materials") or []
    textures = gltf.get("textures") or []
    nodes = gltf.get("nodes") or []
    exts = gltf.get("extensions") or {}
    vrm0_mprops = ((exts.get("VRM") or {}).get("materialProperties")) or []

    COMP_DTYPE = {
        5120: np.int8,
        5121: np.uint8,
        5122: np.int16,
        5123: np.uint16,
        5125: np.uint32,
        5126: np.float32,
    }
    TYPE_CNT = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}

    def read_acc(acc_idx: int) -> Optional[np.ndarray]:
        if acc_idx is None or acc_idx < 0 or acc_idx >= len(accessors):
            return None
        acc = accessors[acc_idx]
        bv_idx = acc.get("bufferView")
        cnt = int(acc.get("count", 0))
        ncomp = TYPE_CNT.get(acc.get("type", "SCALAR"), 1)
        dt = COMP_DTYPE.get(acc.get("componentType", 5126), np.float32)
        if bv_idx is None:
            return np.zeros((cnt, ncomp), dtype=dt)
        bv = bvs[bv_idx]
        base_off = int(bv.get("byteOffset", 0)) + int(acc.get("byteOffset", 0))
        stride = int(bv.get("byteStride", 0))
        item_bytes = np.dtype(dt).itemsize * ncomp
        if stride and stride != item_bytes:
            raw = memoryview(bin_blob)[base_off : base_off + stride * cnt]
            arr = np.ndarray(shape=(cnt, ncomp), dtype=dt, buffer=raw, strides=(stride, np.dtype(dt).itemsize)).copy()
        else:
            arr = np.frombuffer(bin_blob, dtype=dt, count=cnt * ncomp, offset=base_off).reshape((cnt, ncomp)).copy()
        if "sparse" in acc:
            sp = acc["sparse"]
            scnt = int(sp.get("count", 0))
            if scnt > 0:
                ibv = bvs[sp["indices"]["bufferView"]]
                ioff = int(ibv.get("byteOffset", 0)) + int(sp["indices"].get("byteOffset", 0))
                idt = COMP_DTYPE[sp["indices"]["componentType"]]
                idxs = np.frombuffer(bin_blob, dtype=idt, count=scnt, offset=ioff)
                vbv = bvs[sp["values"]["bufferView"]]
                voff = int(vbv.get("byteOffset", 0)) + int(sp["values"].get("byteOffset", 0))
                vals = np.frombuffer(bin_blob, dtype=dt, count=scnt * ncomp, offset=voff).reshape((scnt, ncomp))
                arr[idxs] = vals
        return arr

    # Load material texture arrays
    mat_tex_cache: Dict[int, Tuple[Optional[np.ndarray], np.ndarray, str]] = {}
    for mi, mat in enumerate(materials):
        pbr = mat.get("pbrMetallicRoughness") or {}
        factor = np.array(pbr.get("baseColorFactor", [1.0, 1.0, 1.0, 1.0]), dtype=np.float32)
        tex_idx = (pbr.get("baseColorTexture") or {}).get("index")
        alpha_mode = mat.get("alphaMode", "OPAQUE")
        if mi < len(vrm0_mprops):
            mp = vrm0_mprops[mi]
            vec = mp.get("vectorProperties") or {}
            if "_Color" in vec:
                factor = np.array(vec["_Color"], dtype=np.float32)
            if tex_idx is None:
                tex_idx = (mp.get("textureProperties") or {}).get("_MainTex")
        tex_arr = None
        if isinstance(tex_idx, int) and 0 <= tex_idx < len(textures):
            src = textures[tex_idx].get("source")
            if isinstance(src, int):
                pil_im = load_pil_image(extract_image_bytes(gltf, bin_blob, src))
                if pil_im is not None:
                    # Downsample huge textures to 512x512 for fast preview sampling
                    if max(pil_im.size) > 512:
                        pil_im = pil_im.resize((512, 512), Image.Resampling.BILINEAR)
                    tex_arr = np.asarray(pil_im, dtype=np.float32) / 255.0
        mat_tex_cache[mi] = (tex_arr, factor, alpha_mode)

    # Map mesh -> node world matrix
    children_map: Dict[int, List[int]] = {}
    has_parent = set()
    for idx, nd in enumerate(nodes):
        for ch in nd.get("children") or []:
            children_map.setdefault(idx, []).append(ch)
            has_parent.add(ch)

    def quat_to_mat(q: List[float]) -> np.ndarray:
        x, y, z, w = q
        return np.array([
            [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
            [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
            [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)],
        ], dtype=np.float32)

    def local_mat(nd: Dict[str, Any]) -> np.ndarray:
        if "matrix" in nd:
            return np.array(nd["matrix"], dtype=np.float32).reshape((4, 4)).T
        m = np.eye(4, dtype=np.float32)
        s = np.array(nd.get("scale", [1.0, 1.0, 1.0]), dtype=np.float32)
        r = nd.get("rotation", [0.0, 0.0, 0.0, 1.0])
        t = np.array(nd.get("translation", [0.0, 0.0, 0.0]), dtype=np.float32)
        m[:3, :3] = quat_to_mat(r) @ np.diag(s)
        m[:3, 3] = t
        return m

    mesh_transforms: Dict[int, np.ndarray] = {}

    def dfs(n_idx: int, parent_m: np.ndarray) -> None:
        wm = parent_m @ local_mat(nodes[n_idx])
        if "mesh" in nodes[n_idx]:
            mesh_transforms[nodes[n_idx]["mesh"]] = wm
        for ch in children_map.get(n_idx, []):
            dfs(ch, wm)

    for r in [i for i in range(len(nodes)) if i not in has_parent]:
        dfs(r, np.eye(4, dtype=np.float32))

    # VRM 0.x faces -Z, VRM 1.0 faces +Z! Check forward sign by eye/nose or VRM version
    z_sign = -1.0 if "VRM" in exts else 1.0

    prims_data = []
    all_pts = []
    for m_idx, mesh in enumerate(gltf.get("meshes") or []):
        wm = mesh_transforms.get(m_idx, np.eye(4, dtype=np.float32))
        for prim in mesh.get("primitives") or []:
            if prim.get("mode", 4) != 4:
                continue
            attrs = prim.get("attributes") or {}
            pos = read_acc(attrs.get("POSITION"))
            if pos is None or len(pos) == 0:
                continue
            pos = pos.astype(np.float32)
            # Apply node world transform if non-skinned or static offset
            if "JOINTS_0" not in attrs:
                ones = np.ones((len(pos), 1), dtype=np.float32)
                pos = (np.hstack([pos, ones]) @ wm.T)[:, :3]
            pos_view = pos.copy()
            if z_sign < 0:
                pos_view[:, 0] = -pos_view[:, 0]
                pos_view[:, 2] = -pos_view[:, 2]
            uv = read_acc(attrs.get("TEXCOORD_0"))
            if uv is not None:
                uv = uv.astype(np.float32)
            idx = read_acc(prim.get("indices"))
            if idx is not None:
                tris = idx.reshape(-1, 3).astype(np.int32)
            else:
                tris = np.arange(len(pos_view) - (len(pos_view) % 3), dtype=np.int32).reshape(-1, 3)
            all_pts.append(pos_view)
            prims_data.append((pos_view, uv, tris, prim.get("material", 0)))

    canvas = np.zeros((height, width, 4), dtype=np.uint8)
    canvas[:, :] = [30, 32, 44, 255]
    if not all_pts:
        return Image.fromarray(canvas, mode="RGBA")

    cat_pts = np.vstack(all_pts)
    min_y, max_y = float(np.percentile(cat_pts[:, 1], 0.2)), float(np.percentile(cat_pts[:, 1], 99.9))
    span_y = max(max_y - min_y, 0.2)
    scale = (height - 28) / span_y
    cx_mid = float(np.median(cat_pts[:, 0]))

    zbuf = np.full((height, width), -1e9, dtype=np.float32)
    cbuf = canvas.astype(np.float32) / 255.0

    # Vectorized multi-sample triangle splatting (fast & crisp for ~35k tris)
    samples = [
        (1 / 3, 1 / 3, 1 / 3),
        (0.6, 0.2, 0.2), (0.2, 0.6, 0.2), (0.2, 0.2, 0.6),
        (0.45, 0.45, 0.1), (0.45, 0.1, 0.45), (0.1, 0.45, 0.45),
        (0.8, 0.1, 0.1), (0.1, 0.8, 0.1), (0.1, 0.1, 0.8),
    ]
    for pos_view, uv, tris, mat_idx in prims_data:
        tex_arr, factor, alpha_mode = mat_tex_cache.get(mat_idx, (None, np.ones(4, dtype=np.float32), "OPAQUE"))
        p0 = pos_view[tris[:, 0]]
        p1 = pos_view[tris[:, 1]]
        p2 = pos_view[tris[:, 2]]
        # Backface check / simple normal shading
        e1 = p1 - p0
        e2 = p2 - p0
        nz = e1[:, 0] * e2[:, 1] - e1[:, 1] * e2[:, 0]
        norm_len = np.sqrt(np.sum(np.cross(e1, e2) ** 2, axis=1)) + 1e-8
        shade = 0.78 + 0.22 * np.clip(np.abs(nz) / norm_len, 0.0, 1.0)

        u0 = uv[tris[:, 0]] if uv is not None else None
        u1 = uv[tris[:, 1]] if uv is not None else None
        u2 = uv[tris[:, 2]] if uv is not None else None

        # Subdivide large screen-space triangles dynamically by adding dense grid barycentrics
        sx0 = (p0[:, 0] - cx_mid) * scale + width * 0.5
        sy0 = height - 14 - (p0[:, 1] - min_y) * scale
        sx1 = (p1[:, 0] - cx_mid) * scale + width * 0.5
        sy1 = height - 14 - (p1[:, 1] - min_y) * scale
        sx2 = (p2[:, 0] - cx_mid) * scale + width * 0.5
        sy2 = height - 14 - (p2[:, 1] - min_y) * scale

        max_edge = np.maximum(
            np.hypot(sx1 - sx0, sy1 - sy0),
            np.maximum(np.hypot(sx2 - sx1, sy2 - sy1), np.hypot(sx0 - sx2, sy0 - sy2)),
        )

        for tier_mask, grid_n in [((max_edge <= 3.5), 2), ((max_edge > 3.5) & (max_edge <= 10.0), 5), ((max_edge > 10.0), 11)]:
            if not np.any(tier_mask):
                continue
            t_sx0, t_sy0, t_z0 = sx0[tier_mask], sy0[tier_mask], p0[tier_mask, 2]
            t_sx1, t_sy1, t_z1 = sx1[tier_mask], sy1[tier_mask], p1[tier_mask, 2]
            t_sx2, t_sy2, t_z2 = sx2[tier_mask], sy2[tier_mask], p2[tier_mask, 2]
            t_sh = shade[tier_mask]
            tu0 = u0[tier_mask] if u0 is not None else None
            tu1 = u1[tier_mask] if u1 is not None else None
            tu2 = u2[tier_mask] if u2 is not None else None

            barys = []
            for iu in range(grid_n + 1):
                for iv in range(grid_n + 1 - iu):
                    w0 = iu / grid_n
                    w1 = iv / grid_n
                    w2 = 1.0 - w0 - w1
                    barys.append((w0, w1, w2))

            for w0, w1, w2 in barys:
                px = np.rint(w0 * t_sx0 + w1 * t_sx1 + w2 * t_sx2).astype(np.int32)
                py = np.rint(w0 * t_sy0 + w1 * t_sy1 + w2 * t_sy2).astype(np.int32)
                pz = w0 * t_z0 + w1 * t_z1 + w2 * t_z2
                valid = (px >= 0) & (px < width) & (py >= 0) & (py < height)
                if not np.any(valid):
                    continue
                vpx, vpy, vpz, vsh = px[valid], py[valid], pz[valid], t_sh[valid]
                if tex_arr is not None and tu0 is not None:
                    tuv = w0 * tu0[valid] + w1 * tu1[valid] + w2 * tu2[valid]
                    th, tw = tex_arr.shape[:2]
                    tx = np.clip((np.mod(tuv[:, 0], 1.0) * (tw - 1)).astype(np.int32), 0, tw - 1)
                    ty = np.clip((np.mod(tuv[:, 1], 1.0) * (th - 1)).astype(np.int32), 0, th - 1)
                    col = tex_arr[ty, tx] * factor
                else:
                    col = np.broadcast_to(factor, (len(vpx), 4)).copy()
                if alpha_mode != "OPAQUE":
                    amask = col[:, 3] > 0.25
                    vpx, vpy, vpz, vsh, col = vpx[amask], vpy[amask], vpz[amask], vsh[amask], col[amask]
                if len(vpx) == 0:
                    continue
                col[:, :3] = np.clip(col[:, :3] * vsh[:, None], 0.0, 1.0)
                # Order by depth ascending so farthest writes first, nearest wins!
                order = np.argsort(vpz)
                vpx, vpy, vpz, col = vpx[order], vpy[order], vpz[order], col[order]
                closer = vpz >= zbuf[vpy, vpx]
                vpx, vpy, vpz, col = vpx[closer], vpy[closer], vpz[closer], col[closer]
                zbuf[vpy, vpx] = vpz
                cbuf[vpy, vpx, :3] = col[:, :3]
                cbuf[vpy, vpx, 3] = 1.0

    return Image.fromarray(np.clip(cbuf * 255.0, 0, 255).astype(np.uint8), mode="RGBA")


def inspect_candidate(path: Path) -> Dict[str, Any]:
    gltf, bin_blob, total_len = parse_glb(path)
    nodes = gltf.get("nodes") or []
    textures = gltf.get("textures") or []
    images = gltf.get("images") or []
    materials = gltf.get("materials") or []
    exts = gltf.get("extensions") or {}

    verts, tris = compute_geometry_stats(gltf)
    world_pos = compute_node_world_positions(gltf)

    vrm_version = "unknown"
    meta_info: Dict[str, Any] = {}
    thumb_img_idx: Optional[int] = None
    spring_summary: Dict[str, Any] = {}
    blend_summary: Dict[str, Any] = {}
    humanoid_summary: Dict[str, Any] = {}
    mat_details: List[Dict[str, Any]] = []

    if "VRM" in exts:
        vrm0 = exts["VRM"]
        vrm_version = f"0.x ({vrm0.get('specVersion', '0.0')})"
        exporter = vrm0.get("exporterVersion", "")
        meta = vrm0.get("meta") or {}
        meta_info = {
            "title": meta.get("title", ""),
            "author": meta.get("author", ""),
            "version": meta.get("version", ""),
            "exporter": exporter,
            "licenseName": meta.get("licenseName", ""),
            "commercialUsage": meta.get("commercialUssageName", ""),
            "allowedUser": meta.get("allowedUserName", ""),
            "otherLicenseUrl": meta.get("otherLicenseUrl", ""),
        }
        tex_idx = meta.get("texture")
        if isinstance(tex_idx, int) and 0 <= tex_idx < len(textures):
            src = textures[tex_idx].get("source")
            if isinstance(src, int):
                thumb_img_idx = src

        # SpringBone 0.x
        sec = vrm0.get("secondaryAnimation") or {}
        bgs = sec.get("boneGroups") or []
        colliders = sec.get("colliderGroups") or []
        total_sb_bones = 0
        chain_labels = []
        for bg in bgs:
            b_list = bg.get("bones") or []
            total_sb_bones += len(b_list)
            comment = bg.get("comment") or ""
            root_names = [nodes[b].get("name", f"node_{b}") for b in b_list if 0 <= b < len(nodes)]
            label = comment if comment else (", ".join(root_names[:2]) if root_names else "unnamed")
            if label:
                chain_labels.append(f"{label}({len(b_list)})")
        spring_summary = {
            "chainCount": len(bgs),
            "ActiveRootBones": total_sb_bones,
            "colliderGroups": len(colliders),
            "chains": chain_labels,
        }

        # BlendShapes 0.x
        bsm = (vrm0.get("blendShapeMaster") or {}).get("blendShapeGroups") or []
        active_presets = []
        all_names = []
        for g in bsm:
            pname = g.get("presetName", "")
            gname = g.get("name", "")
            binds = g.get("binds") or []
            mat_vals = g.get("materialValues") or []
            if binds or mat_vals:
                active_presets.append(f"{pname}:{gname}({len(binds)})")
            all_names.append(f"{pname or gname}({len(binds)})")
        blend_summary = {
            "totalGroups": len(bsm),
            "activeWithBinds": len(active_presets),
            "presets": active_presets,
        }

        # Humanoid 0.x
        hbones = (vrm0.get("humanoid") or {}).get("humanBones") or []
        bone_map = {hb.get("bone"): hb.get("node") for hb in hbones if "bone" in hb and "node" in hb}
        head_y = world_pos.get(bone_map.get("head", -1), (0, 0, 0))[1]
        foot_y = min(
            world_pos.get(bone_map.get("leftFoot", -1), (0, 0, 0))[1],
            world_pos.get(bone_map.get("rightFoot", -1), (0, 0, 0))[1],
        )
        hips_y = world_pos.get(bone_map.get("hips", -1), (0, 0, 0))[1]
        humanoid_summary = {
            "boneCount": len(bone_map),
            "headY": round(head_y, 3),
            "hipsY": round(hips_y, 3),
            "footY": round(foot_y, 3),
            "estHeadToFootM": round(head_y - foot_y, 3),
        }

        # Materials 0.x
        mprops = vrm0.get("materialProperties") or []
        for i, mat in enumerate(materials):
            mp = mprops[i] if i < len(mprops) else {}
            shader = mp.get("shader", "glTF/PBR")
            vec = mp.get("vectorProperties") or {}
            texp = mp.get("textureProperties") or {}
            main_tex_idx = texp.get("_MainTex")
            if main_tex_idx is None:
                pbr = mat.get("pbrMetallicRoughness") or {}
                bct = pbr.get("baseColorTexture") or {}
                main_tex_idx = bct.get("index")
            img_idx = None
            img_name = ""
            if isinstance(main_tex_idx, int) and 0 <= main_tex_idx < len(textures):
                img_idx = textures[main_tex_idx].get("source")
                if isinstance(img_idx, int) and 0 <= img_idx < len(images):
                    img_name = images[img_idx].get("name") or f"img_{img_idx}"
            pbr_color = (mat.get("pbrMetallicRoughness") or {}).get("baseColorFactor", [1, 1, 1, 1])
            mat_details.append({
                "index": i,
                "name": mat.get("name", f"mat_{i}"),
                "shader": shader,
                "baseColorFactor": [round(x, 3) for x in pbr_color],
                "mtoonColor": [round(x, 3) for x in vec.get("_Color", pbr_color)],
                "mtoonShadeColor": [round(x, 3) for x in vec.get("_ShadeColor", [])],
                "mainTexIndex": main_tex_idx,
                "imageIndex": img_idx,
                "imageName": img_name,
            })

    elif "VRMC_vrm" in exts:
        vrm1 = exts["VRMC_vrm"]
        vrm_version = f"1.0 ({vrm1.get('specVersion', '1.0')})"
        meta = vrm1.get("meta") or {}
        meta_info = {
            "title": meta.get("name", ""),
            "author": ", ".join(meta.get("authors") or []),
            "version": meta.get("version", ""),
            "licenseUrl": meta.get("licenseUrl", ""),
            "commercialUsage": meta.get("commercialUsage", ""),
            "avatarPermission": meta.get("avatarPermission", ""),
            "allowRedistribution": meta.get("allowRedistribution", ""),
            "modification": meta.get("modification", ""),
        }
        if isinstance(meta.get("thumbnailImage"), int):
            thumb_img_idx = meta["thumbnailImage"]

        # SpringBone 1.0
        sb1 = exts.get("VRMC_springBone") or {}
        springs = sb1.get("springs") or []
        colliders = sb1.get("colliders") or []
        total_joints = 0
        chain_labels = []
        for sp in springs:
            joints = sp.get("joints") or []
            total_joints += len(joints)
            sname = sp.get("name") or ""
            if not sname and joints:
                n0 = joints[0].get("node", -1)
                if 0 <= n0 < len(nodes):
                    sname = nodes[n0].get("name", f"node_{n0}")
            chain_labels.append(f"{sname}({len(joints)})")
        spring_summary = {
            "chainCount": len(springs),
            "totalJoints": total_joints,
            "colliderCount": len(colliders),
            "chains": chain_labels,
        }

        # Expressions 1.0
        expr = vrm1.get("expressions") or {}
        presets = expr.get("preset") or {}
        custom = expr.get("custom") or {}
        active_presets = []
        for k, v in presets.items():
            binds = v.get("morphTargetBinds") or []
            mat_binds = v.get("materialColorBinds") or []
            tex_binds = v.get("textureTransformBinds") or []
            cnt = len(binds) + len(mat_binds) + len(tex_binds)
            if cnt > 0:
                active_presets.append(f"{k}({cnt})")
        active_custom = []
        for k, v in custom.items():
            binds = v.get("morphTargetBinds") or []
            if binds:
                active_custom.append(f"{k}({len(binds)})")
        blend_summary = {
            "presetCount": len(presets),
            "activePresets": len(active_presets),
            "presets": active_presets,
            "custom": active_custom[:12],
        }

        # Humanoid 1.0
        hbones = ((vrm1.get("humanoid") or {}).get("humanBones") or {})
        bone_map = {k: v.get("node") for k, v in hbones.items() if isinstance(v, dict) and "node" in v}
        head_y = world_pos.get(bone_map.get("head", -1), (0, 0, 0))[1]
        foot_y = min(
            world_pos.get(bone_map.get("leftFoot", -1), (0, 0, 0))[1],
            world_pos.get(bone_map.get("rightFoot", -1), (0, 0, 0))[1],
        )
        hips_y = world_pos.get(bone_map.get("hips", -1), (0, 0, 0))[1]
        humanoid_summary = {
            "boneCount": len(bone_map),
            "headY": round(head_y, 3),
            "hipsY": round(hips_y, 3),
            "footY": round(foot_y, 3),
            "estHeadToFootM": round(head_y - foot_y, 3),
        }

        # Materials 1.0
        for i, mat in enumerate(materials):
            mext = (mat.get("extensions") or {}).get("VRMC_materials_mtoon")
            shader = "VRMC_materials_mtoon" if mext else "glTF/PBR"
            pbr = mat.get("pbrMetallicRoughness") or {}
            pbr_color = pbr.get("baseColorFactor", [1, 1, 1, 1])
            bct = pbr.get("baseColorTexture") or {}
            main_tex_idx = bct.get("index")
            img_idx = None
            img_name = ""
            if isinstance(main_tex_idx, int) and 0 <= main_tex_idx < len(textures):
                img_idx = textures[main_tex_idx].get("source")
                if isinstance(img_idx, int) and 0 <= img_idx < len(images):
                    img_name = images[img_idx].get("name") or f"img_{img_idx}"
            shade = (mext or {}).get("shadeColorFactor", [])
            mat_details.append({
                "index": i,
                "name": mat.get("name", f"mat_{i}"),
                "shader": shader,
                "baseColorFactor": [round(x, 3) for x in pbr_color],
                "mtoonShadeColor": [round(x, 3) for x in shade],
                "mainTexIndex": main_tex_idx,
                "imageIndex": img_idx,
                "imageName": img_name,
            })

    # Extract thumbnail and unique material textures
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    stem = path.stem
    thumb_pil: Optional[Image.Image] = None
    if thumb_img_idx is not None:
        thumb_pil = load_pil_image(extract_image_bytes(gltf, bin_blob, thumb_img_idx))
    if thumb_pil is not None:
        thumb_out = OUT_DIR / f"{stem}_thumb.png"
        thumb_pil.save(thumb_out)

    # Collect unique main texture images with material labels
    seen_imgs: Dict[int, List[str]] = {}
    for md in mat_details:
        ii = md.get("imageIndex")
        if isinstance(ii, int):
            seen_imgs.setdefault(ii, []).append(md["name"])

    # Prioritize HAIR, CLOTH/Tops/Bottoms/Onepiece/Shoes, BODY, EYE textures (skip white/mouth/brow masks)
    def tex_priority(mnames: List[str]) -> int:
        joined = " ".join(mnames).lower()
        if "hair" in joined:
            return 0
        if any(k in joined for k in ("cloth", "tops", "onepiece", "bottom", "skirt", "dress", "jacket", "pants")):
            return 1
        if "body" in joined or "sock" in joined:
            return 2
        if "shoe" in joined or "accessory" in joined:
            return 3
        if "iris" in joined or "hitomi" in joined:
            return 4
        return 9

    ordered_imgs = sorted(seen_imgs.items(), key=lambda kv: (tex_priority(kv[1]), kv[0]))
    tex_swatches: List[Tuple[str, Image.Image]] = []
    for ii, mnames in ordered_imgs:
        if ii == thumb_img_idx:
            continue
        im = load_pil_image(extract_image_bytes(gltf, bin_blob, ii))
        if im is not None:
            img_label = images[ii].get("name") or f"img_{ii}"
            short_mat = mnames[0].replace("N00_", "").replace("F00_", "").replace(" (Instance)", "")
            label = f"[{ii}] {short_mat}"
            tex_swatches.append((label, im))

    fullbody_im = render_fullbody_preview(gltf, bin_blob, width=280, height=530)
    fullbody_im.save(OUT_DIR / f"{stem}_fullbody.png")

    # Build visual card (1080 x 620): Thumb (310) + FullBody 3D (290) + 6 Outfit/Hair/Body/Eye Swatches (430)
    card = Image.new("RGBA", (1080, 620), (24, 24, 34, 255))
    draw = ImageDraw.Draw(card)

    header = (
        f"{path.name} | VRM {vrm_version} | {path.stat().st_size / 1e6:.1f}MB | "
        f"Verts:{verts:,} Tris:{tris:,} | Mats:{len(mat_details)} | "
        f"SpringChains:{spring_summary.get('chainCount', 0)} | "
        f"Head-Foot:{humanoid_summary.get('estHeadToFootM', 0):.2f}m"
    )
    sub = f"Title: {meta_info.get('title', '')} | Author: {meta_info.get('author', '')} | License: {meta_info.get('licenseName') or meta_info.get('licenseUrl', '')}"
    draw.text((16, 12), header, fill=(245, 245, 255, 255))
    draw.text((16, 32), sub[:135], fill=(185, 195, 225, 255))

    # Col 1: Embedded thumbnail (300 x 540 box)
    draw.rectangle([16, 58, 316, 598], outline=(80, 90, 120, 255), width=2)
    if thumb_pil is not None:
        tw, th = thumb_pil.size
        scale = min(292 / max(tw, 1), 510 / max(th, 1))
        nw, nh = max(1, int(tw * scale)), max(1, int(th * scale))
        resized = thumb_pil.resize((nw, nh), Image.Resampling.LANCZOS)
        bg = Image.new("RGBA", (nw, nh), (44, 46, 62, 255))
        bg.alpha_composite(resized)
        card.paste(bg, (16 + (300 - nw) // 2, 62 + (512 - nh) // 2))
        draw.text((22, 580), f"Thumb {tw}x{th} (#{thumb_img_idx})", fill=(160, 230, 180, 255))
    else:
        draw.text((80, 310), "NO THUMBNAIL", fill=(255, 110, 110, 255))

    # Col 2: Full-Body 3D Render (288 x 540 box)
    draw.rectangle([326, 58, 614, 598], outline=(100, 140, 210, 255), width=2)
    card.paste(fullbody_im, (330, 62))
    draw.text((334, 580), "3D Full-Body Mesh + UV Render", fill=(150, 205, 255, 255))

    # Col 3: Top 6 Hair/Cloth/Body/Eye textures in 2x3 grid
    gx0, gy0 = 626, 58
    cell_w, cell_h = 214, 178
    for idx_s, (lbl, tim) in enumerate(tex_swatches[:6]):
        col = idx_s % 2
        row = idx_s // 2
        cx = gx0 + col * (cell_w + 10)
        cy = gy0 + row * (cell_h + 4)
        draw.rectangle([cx, cy, cx + cell_w, cy + cell_h], fill=(34, 36, 48, 255), outline=(68, 74, 98, 255))
        sw, sh = tim.size
        sc = min((cell_w - 8) / max(sw, 1), (cell_h - 26) / max(sh, 1))
        nw, nh = max(1, int(sw * sc)), max(1, int(sh * sc))
        t_res = tim.resize((nw, nh), Image.Resampling.LANCZOS)
        bg = Image.new("RGBA", (nw, nh), (54, 56, 72, 255))
        bg.alpha_composite(t_res)
        card.paste(bg, (cx + (cell_w - nw) // 2, cy + 4 + (cell_h - 26 - nh) // 2))
        draw.text((cx + 5, cy + cell_h - 18), lbl[:32], fill=(220, 225, 240, 255))

    card_path = OUT_DIR / f"{stem}_card.png"
    card.save(card_path)

    mtoon_count = sum(1 for m in mat_details if "MToon" in m["shader"] or "mtoon" in m["shader"])

    return {
        "file": path.name,
        "stem": stem,
        "sizeMB": round(path.stat().st_size / (1024 * 1024), 2),
        "glbTotalLength": total_len,
        "vrmVersion": vrm_version,
        "meta": meta_info,
        "vertices": verts,
        "triangles": tris,
        "materialCount": len(mat_details),
        "mtoonMaterialCount": mtoon_count,
        "materials": mat_details,
        "springBone": spring_summary,
        "blendShapes": blend_summary,
        "humanoid": humanoid_summary,
        "thumbnailImageIndex": thumb_img_idx,
        "hasThumbnail": thumb_pil is not None,
        "cardPath": str(card_path),
    }


def build_overview_sheets(reports: List[Dict[str, Any]]) -> None:
    cards = [Image.open(r["cardPath"]).convert("RGBA") for r in reports]
    if not cards:
        return
    cw, ch = cards[0].size

    # Master 3x4 sheet (scaled 0.55 for quick overview)
    sc = 0.55
    sw, sh = int(cw * sc), int(ch * sc)
    cols = 3
    rows = (len(cards) + cols - 1) // cols
    master = Image.new("RGBA", (cols * sw, rows * sh), (18, 18, 26, 255))
    for i, c in enumerate(cards):
        r, col = divmod(i, cols)
        master.paste(c.resize((sw, sh), Image.Resampling.LANCZOS), (col * sw, r * sh))
    master.save(OUT_DIR / "_overview_all_12.png")

    # Two crisp 2x3 sheets at 0.85 scale for high-clarity visual inspection
    sc2 = 0.82
    sw2, sh2 = int(cw * sc2), int(ch * sc2)
    for part_idx, chunk in enumerate([cards[:6], cards[6:]], start=1):
        if not chunk:
            continue
        p_cols = 2
        p_rows = (len(chunk) + 1) // 2
        sheet = Image.new("RGBA", (p_cols * sw2, p_rows * sh2), (18, 18, 26, 255))
        for i, c in enumerate(chunk):
            r, col = divmod(i, p_cols)
            sheet.paste(c.resize((sw2, sh2), Image.Resampling.LANCZOS), (col * sw2, r * sh2))
        sheet.save(OUT_DIR / f"_overview_part{part_idx}.png")


def main() -> int:
    vrm_files = sorted(CANDIDATE_DIR.glob("*.vrm"), key=lambda p: p.name.lower())
    if not vrm_files:
        print(f"No .vrm files found in {CANDIDATE_DIR}", file=sys.stderr)
        return 1

    reports = []
    for vf in vrm_files:
        rep = inspect_candidate(vf)
        reports.append(rep)

    build_overview_sheets(reports)
    report_json = OUT_DIR / "audit_report.json"
    report_json.write_text(json.dumps(reports, ensure_ascii=False, indent=2), encoding="utf-8")

    # Print summary markdown table
    print(f"Audited {len(reports)} VRM models -> {OUT_DIR}\n")
    print("| Candidate | VRM Ver | Size | Verts / Tris | MToon/Mats | SpringChains | Expressions | Head-Foot | Title / License |")
    print("|---|---|---|---|---|---|---|---|---|")
    for r in reports:
        sb = r["springBone"]
        bs = r["blendShapes"]
        expr_cnt = bs.get("activeWithBinds") if "activeWithBinds" in bs else bs.get("activePresets", 0)
        lic = r["meta"].get("licenseName") or r["meta"].get("licenseUrl", "")
        if len(lic) > 26:
            lic = lic[:23] + "..."
        title = r["meta"].get("title", "")
        print(
            f"| `{r['file']}` | {r['vrmVersion']} | {r['sizeMB']}MB | "
            f"{r['vertices']:,} / {r['triangles']:,} | {r['mtoonMaterialCount']}/{r['materialCount']} | "
            f"{sb.get('chainCount', 0)} chains | {expr_cnt} active | "
            f"{r['humanoid'].get('estHeadToFootM', 0):.2f}m | {title} ({lic}) |"
        )
        mat_names = ", ".join(f"{m['name']}[{m['imageName']}]" for m in r["materials"])
        print(f"  - Materials: {mat_names}")
        print(f"  - SpringChains: {', '.join(sb.get('chains', [])[:10])}")
        print(f"  - BlendShapes: {', '.join(bs.get('presets', [])[:14])}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
