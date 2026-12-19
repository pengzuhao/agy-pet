#!/usr/bin/env python3
"""
6-Character x 20-Clip Bespoke 3D Skeletal Choreography & Viral AI Meme Metadata.

Design rules (zero waist shear, zero sleeve tearing, unmistakable 3D silhouette):
1. Progressive spine arc: Hips -> Spine -> Chest -> Neck -> Head ALWAYS curve coherently
   (never opposite counter-yaw or opposite counter-roll at the waist!).
2. Expressive Root Motion: visible jump arcs (0.06-0.11 H), crouches (-0.075 H),
   360-deg full spins, forward peek lean-in (+0.07 H), hip sway S-curves, recoil hops.
3. Per-character geometry guardrails:
   - claude-ojou (holds_chest_item_right): right arm stays anchored to hardcover book;
     left arm + curtsy crouch + waltz spin carry aristocratic expressiveness.
   - dafeiyu (wide_bell/skirt + rice cooker): bouncy squash-hops, forward eat_nom,
     side lean toward rice cooker, whale tail slaps, safe sleeve sweep.
   - doubao-hanpi & doujie-heisi (separated legs): unlock full leg strides, goose march,
     catwalk, hip S-curve sway, playful butt wiggle & flail.
   - gpt-dragon (wings + tail): dramatic wing spread, hover levitation, royal wing spin.
   - gemini-chan (short skirt + cat tail): energetic jumps, cat paw wave, shy fidget, spin.
"""
import json
import math
import os
import numpy as np


def _euler_xyz_to_quat(rx: float, ry: float, rz: float):
    cx, sx = math.cos(rx * 0.5), math.sin(rx * 0.5)
    cy, sy = math.cos(ry * 0.5), math.sin(ry * 0.5)
    cz, sz = math.cos(rz * 0.5), math.sin(rz * 0.5)
    return [
        sx * cy * cz + cx * sy * sz,
        cx * sy * cz - sx * cy * sz,
        cx * cy * sz + sx * sy * cz,
        cx * cy * cz - sx * sy * sz,
    ]


def _smooth_step(x: float) -> float:
    x = max(0.0, min(1.0, x))
    return x * x * (3.0 - 2.0 * x)


def _pulse(ph: float, center: float, half_w: float) -> float:
    d = abs(((ph - center + math.pi) % (2.0 * math.pi)) - math.pi)
    if d >= half_w:
        return 0.0
    return 0.5 * (1.0 + math.cos(math.pi * d / half_w))


def _arc(rots: dict, rx: float, ry: float, rz: float, head_extra=(0.0, 0.0, 0.0)):
    """Applies a cohesive progressive spine arc from Hips -> Head (ZERO waist shear!)."""
    rots["Hips"] = (rx * 0.16, ry * 0.34, rz * 0.24)
    rots["Spine"] = (rx * 0.22, ry * 0.18, rz * 0.20)
    rots["Chest"] = (rx * 0.24, ry * 0.18, rz * 0.20)
    rots["Neck"] = (rx * 0.18 + head_extra[0] * 0.38, ry * 0.14 + head_extra[1] * 0.38, rz * 0.16 + head_extra[2] * 0.38)
    rots["Head"] = (rx * 0.20 + head_extra[0] * 0.62, ry * 0.16 + head_extra[1] * 0.62, rz * 0.20 + head_extra[2] * 0.62)


def build_20_character_animations(char_id: str, world_pos: np.ndarray, spec: dict, bone_defs: list):
    """Generates 20 unmistakable, character-tailored seamless 3D AnimationClips."""
    H = spec["height_m"]
    style = spec["style"]  # "moe" | "ojou" | "silly"
    has_tail = spec.get("tail_side") is not None
    has_wings = bool(spec.get("has_wings"))
    conn = bool(spec.get("connected_sleeve"))
    wide_bell = bool(spec.get("wide_bell_sleeve"))
    is_gown = bool(spec.get("is_gown_or_skirt"))
    holds_r = bool(spec.get("holds_chest_item_right"))
    hips_rest = world_pos[0].tolist()

    # Safe arm limits that still read clearly at desktop pet scale without sleeve tearing
    relax_z = 0.07 if wide_bell else (0.10 if conn else (0.17 if style == "ojou" else 0.13))
    arm_k = 0.42 if wide_bell else (0.62 if conn else (0.92 if style == "silly" else 0.88))

    clips = []

    def sample_clip(name: str, duration: float, n_steps: int, eval_fn):
        times = np.linspace(0.0, duration, n_steps + 1, dtype=np.float32)
        rot_tracks = {b: [] for b, _ in bone_defs}
        hips_pos = []
        for t in times:
            ph = (2.0 * math.pi * float(t)) / duration
            rots, (dx, dy, dz) = eval_fn(ph)
            if holds_r:
                rots.pop("RightShoulder", None)
                rots.pop("RightUpperArm", None)
                rots.pop("RightLowerArm", None)
                rots.pop("RightHand", None)
            hips_pos.append([hips_rest[0] + dx, hips_rest[1] + dy, hips_rest[2] + dz])
            for bname, _ in bone_defs:
                rx, ry, rz = rots.get(bname, (0.0, 0.0, 0.0))
                rot_tracks[bname].append(_euler_xyz_to_quat(rx, ry, rz))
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

    def add_tail(rots, rx, ry, rz):
        if has_tail:
            rots["Tail"] = (rx, ry, rz)

    def add_wings(rots, rx, spread_y, roll_z):
        if has_wings:
            rots["LeftWing"] = (rx, -spread_y, roll_z)
            rots["RightWing"] = (rx, spread_y, -roll_z)

    def crouch_legs(rots, depth_rad: float):
        """Synchronized safe knee bend (zero scissor tearing on gowns!)."""
        k = 0.45 if is_gown else 1.0
        rots["LeftUpperLeg"] = (-depth_rad * 0.65 * k, 0.0, 0.0)
        rots["LeftLowerLeg"] = (depth_rad * 1.15 * k, 0.0, 0.0)
        rots["RightUpperLeg"] = (-depth_rad * 0.65 * k, 0.0, 0.0)
        rots["RightLowerLeg"] = (depth_rad * 1.15 * k, 0.0, 0.0)

    # =========================================================================
    # PART A: 12 UPGRADED, CLEARLY DISTINCT CORE STATE CLIPS (PER ARCHETYPE!)
    # =========================================================================

    # 1. IDLE (character-distinct breathing & natural stance)
    def fn_idle(ph):
        s1, c1, s2 = math.sin(ph), math.cos(ph), math.sin(2.0 * ph)
        rots = {}
        if char_id == "doujie-heisi":
            # Sultry S-curve hip weight shift
            _arc(rots, 0.04 * s2, 0.14 * s1, 0.07 * s1, head_extra=(-0.03 * s2, 0.08 * s1, -0.09 * s1))
            rots["LeftUpperArm"] = (0.05 * s1, 0.04, -relax_z * 1.05)
            rots["LeftLowerArm"] = (-0.12 - 0.04 * s2, 0.0, 0.05)
            rots["RightUpperArm"] = (-0.05 * s1, -0.04, relax_z * 1.05)
            rots["RightLowerArm"] = (-0.12 + 0.04 * s2, 0.0, -0.05)
            return rots, (0.024 * H * s1, 0.010 * H * s2, 0.0)
        elif char_id == "doubao-hanpi":
            # Goofy bobble-head vacant sway
            _arc(rots, 0.07 * s2, 0.16 * s1, 0.12 * s1, head_extra=(0.06 * s2, 0.12 * math.sin(ph + 0.6), 0.14 * s1))
            rots["LeftUpperArm"] = (0.10 * s1, 0.0, -relax_z * 0.75 + 0.06 * s2)
            rots["RightUpperArm"] = (-0.10 * s1, 0.0, relax_z * 0.75 - 0.06 * s2)
            return rots, (0.022 * H * s1, 0.016 * H * abs(s2), 0.0)
        elif char_id == "gpt-dragon":
            # Regal hovering breath with slow majestic wing flap
            _arc(rots, 0.04 * s2, 0.08 * s1, 0.035 * s1, head_extra=(-0.04, 0.06 * s1, 0.03 * s1))
            rots["LeftUpperArm"] = (0.03 * s1, 0.02, -relax_z)
            rots["RightUpperArm"] = (-0.03 * s1, -0.02, relax_z)
            add_wings(rots, 0.08 * s1, 0.42 * (0.5 + 0.5 * s1), 0.14 * s1)
            add_tail(rots, 0.10 * s2, 0.36 * s1, 0.16 * c1)
            return rots, (0.009 * H * s1, 0.018 * H * (0.5 + 0.5 * s1), 0.0)
        else:
            # Cute bouncy breathing (gemini-chan / dafeiyu / claude-ojou)
            sway = 0.055 if char_id == "claude-ojou" else 0.10
            _arc(rots, 0.06 * s2, 0.13 * s1, sway * s1, head_extra=(0.04 * s2, 0.08 * s1, sway * 1.1 * s1))
            rots["LeftUpperArm"] = (0.08 * arm_k * s1, 0.04, -relax_z + 0.05 * s2)
            rots["LeftLowerArm"] = (-0.12 * arm_k, 0.0, 0.05)
            rots["RightUpperArm"] = (-0.08 * arm_k * s1, -0.04, relax_z - 0.05 * s2)
            rots["RightLowerArm"] = (-0.12 * arm_k, 0.0, -0.05)
            add_tail(rots, 0.10 * s2, 0.38 * s1, 0.18 * c1)
            return rots, (0.015 * H * s1, 0.014 * H * (0.5 - 0.5 * c1), 0.0)

    sample_clip("idle", 3.4, 52, fn_idle)

    # 2. IDLE_LOOK (curious full-body look left & right)
    def fn_idle_look(ph):
        s1, s2 = math.sin(ph), math.sin(2.0 * ph)
        rots = {}
        _arc(rots, -0.04 * abs(s1), 0.42 * s1, 0.10 * s1, head_extra=(-0.05 * s2, 0.18 * s1, 0.12 * math.cos(ph)))
        rots["LeftUpperArm"] = (0.12 * arm_k * s1, 0.06, -relax_z * 0.85)
        rots["RightUpperArm"] = (-0.12 * arm_k * s1, -0.06, relax_z * 0.85)
        add_tail(rots, 0.12 * s2, 0.44 * s2, 0.20 * s1)
        add_wings(rots, 0.06 * s2, 0.30 * abs(s1), 0.10 * s1)
        return rots, (0.022 * H * s1, 0.014 * H * abs(s1), 0.012 * H * abs(s1))

    sample_clip("idle_look", 3.2, 48, fn_idle_look)

    # 3. WALK (character-distinct gait: penguin waddle / runway catwalk / bouncy trot / hover glide)
    def fn_walk(ph):
        s1, c1, c2 = math.sin(ph), math.cos(ph), math.cos(2.0 * ph)
        rots = {}
        if char_id == "doubao-hanpi":
            # Hilarious penguin waddle!
            _arc(rots, 0.10, -0.14 * s1, 0.22 * s1, head_extra=(0.06 * c2, 0.06 * s1, 0.10 * s1))
            rots["LeftUpperLeg"] = (-0.42 * s1, 0.0, 0.08 * max(0.0, s1))
            rots["LeftLowerLeg"] = (max(0.0, c1) * 0.48, 0.0, 0.0)
            rots["RightUpperLeg"] = (0.42 * s1, 0.0, -0.08 * max(0.0, -s1))
            rots["RightLowerLeg"] = (max(0.0, -c1) * 0.48, 0.0, 0.0)
            rots["LeftUpperArm"] = (0.36 * s1, 0.0, -0.26)
            rots["RightUpperArm"] = (-0.36 * s1, 0.0, 0.26)
            return rots, (0.032 * H * s1, 0.036 * H * (0.5 - 0.5 * c2), 0.0)
        elif char_id == "doujie-heisi":
            # Graceful runway catwalk
            _arc(rots, 0.05, -0.16 * s1, 0.09 * s1, head_extra=(-0.03, 0.10 * s1, -0.04 * s1))
            rots["LeftUpperLeg"] = (-0.34 * s1, 0.0, -0.05 * s1)
            rots["LeftLowerLeg"] = (max(0.0, c1) * 0.36, 0.0, 0.0)
            rots["RightUpperLeg"] = (0.34 * s1, 0.0, -0.05 * s1)
            rots["RightLowerLeg"] = (max(0.0, -c1) * 0.36, 0.0, 0.0)
            rots["LeftUpperArm"] = (0.26 * s1, 0.0, -relax_z * 0.9)
            rots["RightUpperArm"] = (-0.26 * s1, 0.0, relax_z * 0.9)
            return rots, (0.022 * H * s1, 0.020 * H * (0.5 - 0.5 * c2), 0.0)
        else:
            # Bouncy cute trot / queen glide
            leg_a = 0.14 if is_gown else 0.34
            _arc(rots, 0.08, -0.10 * s1, 0.11 * s1, head_extra=(0.04 * c2, 0.04 * s1, 0.06 * s1))
            rots["LeftUpperLeg"] = (-leg_a * s1, 0.0, 0.0)
            rots["LeftLowerLeg"] = (max(0.0, c1) * leg_a, 0.0, 0.0)
            rots["RightUpperLeg"] = (-leg_a * 0.5 * s1 if is_gown else leg_a * s1, 0.0, 0.0)
            rots["RightLowerLeg"] = (max(0.0, c1) * leg_a * 0.5 if is_gown else max(0.0, -c1) * leg_a, 0.0, 0.0)
            rots["LeftUpperArm"] = (0.32 * arm_k * s1, 0.0, -relax_z * 0.85)
            rots["RightUpperArm"] = (-0.32 * arm_k * s1, 0.0, relax_z * 0.85)
            add_tail(rots, 0.14 * c2, 0.42 * s1, 0.18 * c1)
            add_wings(rots, 0.08 * c2, 0.34 * (0.5 + 0.5 * c2), 0.12 * abs(s1))
            dy = (0.042 if char_id == "gpt-dragon" else 0.032) * H * (0.5 - 0.5 * c2)
            return rots, (0.018 * H * s1, dy, 0.0)

    sample_clip("walk", 1.1, 36, fn_walk)

    # 4. HAPPY (big joyful double-jump cheer / graceful delight!)
    def fn_happy(ph):
        s1, s2, s3 = math.sin(ph), math.sin(2.0 * ph), math.sin(3.0 * ph)
        jump = abs(s2) ** 0.75
        rots = {}
        if char_id == "doujie-heisi":
            _arc(rots, -0.10 * jump, 0.24 * s1, 0.14 * s1, head_extra=(-0.08 * jump, 0.12 * s1, 0.12 * s1))
            rots["RightUpperArm"] = (-0.42 * arm_k, -0.18, -0.32 * arm_k)
            rots["RightLowerArm"] = (-0.52 * arm_k, 0.0, -0.24 * arm_k + 0.20 * s3 * arm_k)
            rots["LeftUpperArm"] = (-0.15 * arm_k, 0.10, -relax_z)
            return rots, (0.026 * H * s1, 0.045 * H * jump, 0.018 * H * jump)
        else:
            jump_h = (0.095 if style != "ojou" else 0.068) * H
            _arc(rots, -0.12 * jump, 0.22 * s1, 0.16 * s1, head_extra=(-0.10 * jump, 0.14 * s1, 0.16 * s1))
            crouch_legs(rots, 0.26 * (1.0 - jump))
            if holds_r:
                rots["LeftUpperArm"] = (-0.38 * arm_k, 0.15, 0.55 * arm_k)
                rots["LeftLowerArm"] = (-0.30 * arm_k, 0.0, (0.35 - 0.35 * s3) * arm_k)
            else:
                rots["LeftUpperArm"] = (-0.38 * arm_k, 0.12, 0.62 * arm_k * (0.6 + 0.4 * jump))
                rots["LeftLowerArm"] = (-0.26 * arm_k, 0.0, (0.28 + 0.28 * s3) * arm_k)
                rots["RightUpperArm"] = (-0.38 * arm_k, -0.12, -0.62 * arm_k * (0.6 + 0.4 * jump))
                rots["RightLowerArm"] = (-0.26 * arm_k, 0.0, (-0.28 - 0.28 * s3) * arm_k)
            add_tail(rots, 0.22 * s2, 0.55 * s3, 0.28 * s1)
            add_wings(rots, 0.14 * jump, 0.65 * (0.4 + 0.6 * jump), 0.26 * jump)
            return rots, (0.024 * H * s1, jump_h * jump - 0.018 * H * (1.0 - jump), 0.015 * H * jump)

    sample_clip("happy", 1.7, 48, fn_happy)

    # 5. WORKING (distinct attentive focus: leaning forward + rhythmic typing/reading/surveying)
    def fn_working(ph):
        s1, s2, s4 = math.sin(ph), math.sin(2.0 * ph), math.sin(4.0 * ph)
        rots = {}
        pitch = 0.24 if char_id == "claude-ojou" else 0.18
        _arc(rots, pitch + 0.04 * s2, 0.14 * s1, 0.06 * s1, head_extra=(0.12 + 0.08 * s2, 0.10 * s1, 0.05 * s1))
        rots["LeftUpperArm"] = (-0.36 * arm_k + 0.08 * arm_k * s4, 0.18 * arm_k, -relax_z * 0.65)
        rots["LeftLowerArm"] = (-0.42 * arm_k + 0.14 * arm_k * s4, 0.12 * arm_k, 0.08)
        rots["RightUpperArm"] = (-0.36 * arm_k - 0.08 * arm_k * s4, -0.18 * arm_k, relax_z * 0.65)
        rots["RightLowerArm"] = (-0.42 * arm_k - 0.14 * arm_k * s4, -0.12 * arm_k, -0.08)
        add_tail(rots, 0.10 * s2, 0.28 * s1, 0.14)
        add_wings(rots, 0.06 * s2, 0.34, 0.10 * s1)
        return rots, (0.010 * H * s1, 0.008 * H * abs(s2), 0.036 * H)

    sample_clip("working", 2.0, 48, fn_working)

    # 6. THINKING (big 24-deg head tilt + chin-prop / single-core circular brain-spin!)
    def fn_thinking(ph):
        s1, c1 = math.sin(ph), math.cos(ph)
        rots = {}
        if char_id == "doubao-hanpi":
            # Single-core CPU head circle spin!
            _arc(rots, 0.10 * c1, 0.18 * s1, 0.20 * s1, head_extra=(0.18 * c1, 0.22 * s1, 0.26 * s1))
            rots["LeftUpperArm"] = (-0.28 * arm_k, 0.12, -relax_z * 0.7)
            rots["RightUpperArm"] = (-0.18 * arm_k, -0.10, relax_z * 0.8)
            return rots, (0.020 * H * s1, 0.010 * H * abs(s1), 0.018 * H * c1)
        else:
            _arc(rots, -0.06, 0.16 * s1, 0.18 + 0.06 * s1, head_extra=(-0.08 + 0.06 * c1, 0.14 * s1, 0.24 + 0.07 * s1))
            if holds_r:
                rots["LeftUpperArm"] = (-0.46 * arm_k, 0.26 * arm_k, -relax_z * 0.5)
                rots["LeftLowerArm"] = (-0.58 * arm_k, 0.22 * arm_k, 0.16 * arm_k)
            else:
                rots["RightUpperArm"] = (-0.48 * arm_k, -0.26 * arm_k, relax_z * 0.5)
                rots["RightLowerArm"] = (-0.60 * arm_k, -0.22 * arm_k, -0.16 * arm_k)
                rots["LeftUpperArm"] = (0.05 * s1, 0.0, -relax_z)
            add_tail(rots, 0.06 * c1, 0.36 * s1, 0.18)
            add_wings(rots, 0.04, 0.24 + 0.10 * s1, 0.08)
            return rots, (-0.018 * H, 0.010 * H * abs(s1), 0.0)

    sample_clip("thinking", 3.0, 48, fn_thinking)

    # 7. SPEAKING (animated conversational nods & expressive gestures)
    def fn_speaking(ph):
        s1, s2, s3 = math.sin(ph), math.sin(2.0 * ph), math.sin(3.0 * ph)
        rots = {}
        _arc(rots, 0.08 + 0.08 * s2, 0.20 * s1, 0.10 * s1, head_extra=(0.12 * s3, 0.14 * s1, 0.12 * s2))
        rots["LeftUpperArm"] = (-0.30 * arm_k - 0.18 * arm_k * s2, 0.14 * arm_k, -relax_z * 0.5 + 0.18 * arm_k * abs(s1))
        rots["LeftLowerArm"] = (-0.38 * arm_k + 0.22 * arm_k * s2, 0.08, 0.12 * arm_k)
        rots["RightUpperArm"] = (-0.30 * arm_k + 0.18 * arm_k * s2, -0.14 * arm_k, relax_z * 0.5 - 0.18 * arm_k * abs(s1))
        rots["RightLowerArm"] = (-0.38 * arm_k - 0.22 * arm_k * s2, -0.08, -0.12 * arm_k)
        add_tail(rots, 0.12 * s2, 0.42 * s1, 0.20)
        add_wings(rots, 0.08 * s2, 0.36 + 0.12 * abs(s2), 0.12 * s1)
        return rots, (0.016 * H * s1, 0.018 * H * abs(s2), 0.022 * H)

    sample_clip("speaking", 2.2, 48, fn_speaking)

    # 8. SLEEPING (obvious nodding-off droop + sudden sleepy jolt wake-up!)
    def fn_sleeping(ph):
        # Slowly nod lower from ph=0..4.8, then jolt upright around ph=5.2..6.28!
        u = ph / (2.0 * math.pi)
        if u < 0.76:
            droop = _smooth_step(u / 0.76)
        else:
            droop = 1.0 - _smooth_step((u - 0.76) / 0.14) if u < 0.90 else 0.0
        jolt = _pulse(ph, 5.15, 0.45)
        rots = {}
        if char_id == "doubao-hanpi":
            # Tilts sideways like falling over asleep then jerks straight!
            _arc(rots, 0.18 * droop, 0.0, 0.36 * droop, head_extra=(0.24 * droop - 0.16 * jolt, 0.0, 0.28 * droop))
        else:
            _arc(rots, 0.28 * droop - 0.10 * jolt, 0.0, 0.14 * droop, head_extra=(0.34 * droop - 0.22 * jolt, 0.0, 0.18 * droop))
        crouch_legs(rots, 0.24 * droop)
        rots["LeftUpperArm"] = (0.14 * droop, 0.0, -relax_z * 1.1)
        rots["RightUpperArm"] = (0.14 * droop, 0.0, relax_z * 1.1)
        add_wings(rots, -0.12 * droop, -0.22 * droop, -0.10 * droop)
        return rots, (0.026 * H * droop if char_id == "doubao-hanpi" else 0.0, -0.048 * H * droop + 0.018 * H * jolt, 0.014 * H * droop)

    sample_clip("sleeping", 4.2, 56, fn_sleeping)

    # 9. ERROR (obvious crouch slump / frantic panic shiver + big head shake!)
    def fn_error(ph):
        s2, s4 = math.sin(2.0 * ph), math.sin(4.0 * ph)
        crouch = 0.75 + 0.25 * math.sin(ph)
        rots = {}
        _arc(rots, 0.28 * crouch, 0.24 * s2, 0.08 * s4, head_extra=(0.18, 0.26 * s2, 0.10 * s4))
        crouch_legs(rots, 0.46 * crouch)
        rots["LeftUpperArm"] = (-0.42 * arm_k, 0.24 * arm_k, 0.26 * arm_k)
        rots["LeftLowerArm"] = (-0.55 * arm_k, 0.16 * arm_k, 0.22 * arm_k)
        rots["RightUpperArm"] = (-0.42 * arm_k, -0.24 * arm_k, -0.26 * arm_k)
        rots["RightLowerArm"] = (-0.55 * arm_k, -0.16 * arm_k, -0.22 * arm_k)
        add_wings(rots, 0.24 * abs(s2), 0.68, 0.24 * s4)
        add_tail(rots, 0.18 * s4, 0.55 * s4, 0.22)
        return rots, (0.014 * H * s4, -0.068 * H * crouch, -0.022 * H)

    sample_clip("error", 2.0, 48, fn_error)

    # 10. JEALOUS (dramatic 42-deg turn-away huff + stomp / angry puff!)
    def fn_jealous(ph):
        s1, s2 = math.sin(ph), math.sin(2.0 * ph)
        stomp = max(0.0, math.sin(3.0 * ph))
        rots = {}
        _arc(rots, -0.08, -0.58 + 0.12 * s1, 0.12 * s2, head_extra=(-0.08, 0.26 + 0.12 * s1, -0.14))
        rots["LeftUpperArm"] = (-0.28 * arm_k, 0.34 * arm_k, -relax_z * 0.4)
        rots["LeftLowerArm"] = (-0.52 * arm_k, 0.34 * arm_k, 0.22 * arm_k)
        rots["RightUpperArm"] = (-0.28 * arm_k, -0.34 * arm_k, relax_z * 0.4)
        rots["RightLowerArm"] = (-0.52 * arm_k, -0.34 * arm_k, -0.22 * arm_k)
        if not is_gown:
            rots["RightUpperLeg"] = (-0.34 * stomp, 0.0, 0.0)
            rots["RightLowerLeg"] = (0.42 * stomp, 0.0, 0.0)
        add_wings(rots, 0.18, 0.62 + 0.16 * stomp, 0.24)
        add_tail(rots, 0.20, 0.58 * s2, 0.24)
        return rots, (-0.018 * H, 0.036 * H * stomp, 0.018 * H)

    sample_clip("jealous", 1.9, 44, fn_jealous)

    # 11. PET (super-obvious happy nuzzle + squish bounce into hand!)
    def fn_pet(ph):
        s1, s2 = math.sin(ph), math.sin(2.0 * ph)
        squish = 0.5 - 0.5 * math.cos(2.0 * ph)
        rots = {}
        _arc(rots, -0.10 + 0.08 * squish, 0.18 * s1, 0.20 * s1, head_extra=(-0.14 + 0.12 * squish, 0.12 * s1, 0.24 * s1))
        crouch_legs(rots, 0.26 * squish)
        rots["LeftUpperArm"] = (-0.26 * arm_k, 0.16 * arm_k, -relax_z * 0.6)
        rots["RightUpperArm"] = (-0.26 * arm_k, -0.16 * arm_k, relax_z * 0.6)
        add_tail(rots, 0.22 * s2, 0.64 * s2, 0.30 * s1)
        add_wings(rots, -0.10, -0.20 + 0.14 * s2, -0.12)
        return rots, (0.022 * H * s1, -0.042 * H * squish + 0.024 * H * (1.0 - squish), 0.020 * H)

    sample_clip("pet", 1.7, 42, fn_pet)

    # 12. POKE (dramatic startled hop-back recoil + wobble!)
    def fn_poke(ph):
        env = math.sin(ph * 0.5)
        wob = math.sin(3.0 * ph) * env
        rots = {}
        _arc(rots, -0.26 * env, 0.26 * wob, 0.18 * wob, head_extra=(-0.18 * env, 0.20 * wob, -0.16 * wob))
        rots["LeftUpperArm"] = (-0.42 * arm_k * env, 0.0, 0.58 * arm_k * env)
        rots["RightUpperArm"] = (-0.42 * arm_k * env, 0.0, -0.58 * arm_k * env)
        if not is_gown:
            rots["LeftUpperLeg"] = (-0.28 * env, 0.0, 0.0)
            rots["RightUpperLeg"] = (-0.28 * env, 0.0, 0.0)
        add_wings(rots, 0.26 * env, 0.72 * env, 0.28 * env)
        add_tail(rots, 0.30 * env, 0.60 * wob, 0.30 * env)
        return rots, (0.026 * H * wob, 0.088 * H * env, -0.055 * H * env)

    sample_clip("poke", 1.15, 36, fn_poke)

    # =========================================================================
    # PART B: 8 BESPOKE SIGNATURE & DAILY CLIPS PER CHARACTER (= 20 TOTAL!)
    # =========================================================================

    def make_spin_360(name: str, duration: float, lift_h: float, arm_spread: float, sway_z: float):
        def fn(ph):
            s1, s2 = math.sin(ph), math.sin(2.0 * ph)
            u = ph / (2.0 * math.pi)
            # Smooth S-curve full 360° Y-turn on Hips!
            yaw = 2.0 * math.pi * _smooth_step(u)
            lift = math.sin(math.pi * u)
            rots = {
                "Hips": (-0.06 * lift, yaw, sway_z * s1),
                "Spine": (-0.05 * lift, 0.0, sway_z * 0.4 * s1),
                "Chest": (-0.06 * lift, 0.0, sway_z * 0.4 * s1),
                "Head": (-0.05 * lift, 0.0, sway_z * 0.5 * s1),
                "LeftUpperArm": (-0.22 * arm_k * lift, 0.0, arm_spread * arm_k * lift),
                "RightUpperArm": (-0.22 * arm_k * lift, 0.0, -arm_spread * arm_k * lift),
            }
            add_wings(rots, 0.14 * lift, 0.72 * lift, 0.26 * lift)
            add_tail(rots, 0.18 * lift, 0.48 * s2, 0.24 * lift)
            return rots, (0.0, lift_h * H * lift, 0.015 * H * lift)
        sample_clip(name, duration, 60, fn)

    def make_music_groove(name: str):
        def fn(ph):
            s1, s2, c2 = math.sin(ph), math.sin(2.0 * ph), math.cos(2.0 * ph)
            bounce = 0.5 - 0.5 * c2
            rots = {}
            _arc(rots, 0.06 * bounce, 0.24 * s1, 0.22 * s1, head_extra=(0.12 * bounce, 0.16 * s1, 0.22 * s1))
            crouch_legs(rots, 0.24 * bounce)
            rots["LeftUpperArm"] = (-0.28 * arm_k, 0.12 * arm_k, (0.28 + 0.22 * s1) * arm_k)
            rots["LeftLowerArm"] = (-0.42 * arm_k, 0.0, 0.20 * arm_k * s2)
            rots["RightUpperArm"] = (-0.28 * arm_k, -0.12 * arm_k, (-0.28 + 0.22 * s1) * arm_k)
            rots["RightLowerArm"] = (-0.42 * arm_k, 0.0, -0.20 * arm_k * s2)
            add_tail(rots, 0.16 * bounce, 0.52 * s1, 0.26 * s2)
            add_wings(rots, 0.10 * bounce, 0.38 + 0.18 * bounce, 0.14 * s1)
            return rots, (0.036 * H * s1, 0.034 * H * bounce, 0.0)
        sample_clip(name, 1.8, 48, fn)

    if char_id == "gemini-chan":
        # 13. cat_wave (招财猫挥手)
        def fn_cat_wave(ph):
            s1, s3 = math.sin(ph), math.sin(3.0 * ph)
            rots = {}
            _arc(rots, -0.05, 0.18 * s1, 0.16, head_extra=(-0.06, 0.10 * s1, 0.24))
            rots["RightUpperArm"] = (-0.52 * arm_k, -0.14, -0.68 * arm_k)
            rots["RightLowerArm"] = (-0.48 * arm_k + 0.34 * arm_k * s3, 0.0, -0.28 * arm_k)
            rots["LeftUpperArm"] = (-0.18 * arm_k, 0.10, -relax_z * 0.7)
            add_tail(rots, 0.14, 0.56 * s3, 0.24)
            return rots, (0.018 * H * s1, 0.024 * H * abs(s1), 0.025 * H)
        sample_clip("cat_wave", 1.8, 44, fn_cat_wave)

        # 14. spin_cheer (360° 原地转圈圈)
        make_spin_360("spin_cheer", 1.75, 0.075, 0.68, 0.10)

        # 15. tsundere_hump (傲娇记小本本别过头)
        def fn_tsundere_hump(ph):
            s1 = math.sin(ph)
            rots = {}
            _arc(rots, -0.10, -0.68 + 0.10 * s1, -0.10, head_extra=(-0.14, 0.34 + 0.08 * s1, -0.16))
            rots["LeftUpperArm"] = (-0.34 * arm_k, 0.34 * arm_k, -relax_z * 0.4)
            rots["LeftLowerArm"] = (-0.56 * arm_k, 0.34 * arm_k, 0.22 * arm_k)
            rots["RightUpperArm"] = (-0.34 * arm_k, -0.34 * arm_k, relax_z * 0.4)
            rots["RightLowerArm"] = (-0.56 * arm_k, -0.34 * arm_k, -0.22 * arm_k)
            add_tail(rots, 0.22, 0.55 * math.sin(2.0 * ph), 0.28)
            return rots, (-0.022 * H, 0.016 * H * abs(s1), 0.0)
        sample_clip("tsundere_hump", 2.4, 48, fn_tsundere_hump)

        # 16. stretch_yawn (猫咪伸大懒腰)
        def fn_stretch_yawn(ph):
            env = math.sin(ph * 0.5) ** 1.3
            rots = {}
            _arc(rots, -0.28 * env, 0.0, 0.06 * math.sin(ph), head_extra=(-0.22 * env, 0.0, 0.08 * math.sin(ph)))
            rots["LeftUpperArm"] = (-0.56 * arm_k * env, 0.0, 0.72 * arm_k * env)
            rots["RightUpperArm"] = (-0.56 * arm_k * env, 0.0, -0.72 * arm_k * env)
            add_tail(rots, 0.35 * env, 0.0, 0.0)
            return rots, (0.0, 0.048 * H * env, -0.015 * H * env)
        sample_clip("stretch_yawn", 2.6, 48, fn_stretch_yawn)

        # 17. peek_wave (凑近镜头热情挥手)
        def fn_peek_wave(ph):
            env = math.sin(ph * 0.5)
            w = math.sin(4.0 * ph) * env
            rots = {}
            _arc(rots, 0.20 * env, 0.14 * w, 0.12 * env, head_extra=(-0.10 * env, 0.08 * w, 0.14 * env))
            rots["RightUpperArm"] = (-0.48 * arm_k * env, -0.10, (-0.65 + 0.28 * w) * arm_k)
            add_tail(rots, 0.16 * env, 0.54 * w, 0.24 * env)
            return rots, (0.015 * H * w, 0.028 * H * env, 0.082 * H * env)
        sample_clip("peek_wave", 2.2, 48, fn_peek_wave)

        # 18. music_groove (踩点晃猫耳)
        make_music_groove("music_groove")

        # 19. shy_fidget (害羞搓手拧麻花)
        def fn_shy_fidget(ph):
            s1, s2 = math.sin(ph), math.sin(2.0 * ph)
            rots = {}
            _arc(rots, 0.14, 0.34 * s1, 0.14 * s1, head_extra=(0.14, -0.10 * s1, 0.18 * s1))
            rots["LeftUpperArm"] = (-0.36 * arm_k, 0.32 * arm_k, -relax_z * 0.4)
            rots["LeftLowerArm"] = (-0.46 * arm_k, 0.26 * arm_k, 0.20 * arm_k)
            rots["RightUpperArm"] = (-0.36 * arm_k, -0.32 * arm_k, relax_z * 0.4)
            rots["RightLowerArm"] = (-0.46 * arm_k, -0.26 * arm_k, -0.20 * arm_k)
            add_tail(rots, -0.10, 0.32 * s2, 0.18)
            return rots, (0.020 * H * s1, -0.024 * H, 0.0)
        sample_clip("shy_fidget", 2.2, 44, fn_shy_fidget)

        # 20. star_magic (星穹悬浮蓄力)
        def fn_star_magic(ph):
            s1, s2 = math.sin(ph), math.sin(2.0 * ph)
            lev = 0.5 - 0.5 * math.cos(ph)
            rots = {}
            _arc(rots, -0.12 * lev, 0.26 * s1, 0.08 * s1, head_extra=(-0.10 * lev, 0.12 * s1, 0.08 * s1))
            rots["LeftUpperArm"] = (-0.32 * arm_k * lev, 0.0, 0.64 * arm_k * lev)
            rots["RightUpperArm"] = (-0.32 * arm_k * lev, 0.0, -0.64 * arm_k * lev)
            add_tail(rots, 0.22 * lev, 0.62 * s2, 0.28 * lev)
            return rots, (0.014 * H * s1, 0.095 * H * lev, 0.022 * H * lev)
        sample_clip("star_magic", 2.4, 52, fn_star_magic)

    elif char_id == "dafeiyu":
        # 13. eat_nom (埋头香香干饭：向右前电饭煲连续低头啊呜扒饭！)
        def fn_eat_nom(ph):
            s2 = math.sin(2.0 * ph)
            nom = max(0.0, math.sin(3.0 * ph))
            rots = {}
            _arc(rots, 0.24 + 0.22 * nom, -0.28, -0.10, head_extra=(0.24 * nom, -0.10, -0.06))
            rots["LeftUpperArm"] = (-0.34 * arm_k - 0.14 * arm_k * nom, 0.18 * arm_k, -relax_z * 0.5)
            rots["RightUpperArm"] = (-0.34 * arm_k - 0.14 * arm_k * nom, -0.18 * arm_k, relax_z * 0.5)
            add_tail(rots, 0.16 * nom, 0.52 * s2, 0.24)
            return rots, (0.036 * H, -0.032 * H * nom, 0.048 * H * (0.4 + 0.6 * nom))
        sample_clip("eat_nom", 2.1, 48, fn_eat_nom)

        # 14. hug_cooker (贴贴抱紧电饭煲蹭蹭)
        def fn_hug_cooker(ph):
            s1, s2 = math.sin(ph), math.sin(2.0 * ph)
            rots = {}
            _arc(rots, 0.14, -0.34 + 0.10 * s1, -0.18 + 0.08 * s2, head_extra=(0.06, -0.10, -0.22 + 0.10 * s2))
            rots["RightUpperArm"] = (-0.32 * arm_k, -0.22 * arm_k, relax_z * 0.4)
            rots["LeftUpperArm"] = (-0.28 * arm_k, 0.24 * arm_k, -relax_z * 0.4)
            add_tail(rots, 0.14 * s2, 0.56 * s2, 0.24)
            return rots, (0.052 * H, -0.022 * H + 0.014 * H * abs(s2), 0.036 * H)
        sample_clip("hug_cooker", 2.2, 46, fn_hug_cooker)

        # 15. full_belly (吃撑满足仰身摇晃)
        def fn_full_belly(ph):
            s1, s2 = math.sin(ph), math.sin(2.0 * ph)
            rots = {}
            _arc(rots, -0.22 - 0.06 * s2, 0.16 * s1, 0.18 * s1, head_extra=(-0.14, 0.08 * s1, 0.14 * s1))
            rots["LeftUpperArm"] = (-0.22 * arm_k, 0.22 * arm_k, -relax_z * 0.6)
            rots["RightUpperArm"] = (-0.22 * arm_k, -0.22 * arm_k, relax_z * 0.6)
            add_tail(rots, -0.10, 0.30 * s1, 0.14)
            return rots, (0.028 * H * s1, 0.010 * H * s2, -0.024 * H)
        sample_clip("full_belly", 2.8, 48, fn_full_belly)

        # 16. hungry_shake (饿扁了左右大晃求投喂)
        def fn_hungry_shake(ph):
            s1, s2 = math.sin(ph), math.sin(2.0 * ph)
            rots = {}
            _arc(rots, 0.20, 0.12 * s1, 0.26 * s1, head_extra=(-0.12, 0.08 * s1, 0.20 * s1))
            crouch_legs(rots, 0.26)
            add_tail(rots, -0.12, 0.22 * s1, 0.12)
            return rots, (0.045 * H * s1, -0.042 * H + 0.012 * H * abs(s2), 0.024 * H)
        sample_clip("hungry_shake", 2.4, 48, fn_hungry_shake)

        # 17. headpat_squish (麻薯压扁 Q 弹回弹)
        def fn_headpat_squish(ph):
            s1 = math.sin(ph)
            squish = max(0.0, math.sin(2.0 * ph))
            rebound = max(0.0, -math.sin(2.0 * ph))
            rots = {}
            _arc(rots, 0.10 * squish - 0.10 * rebound, 0.16 * s1, 0.22 * s1, head_extra=(0.08 * squish, 0.10 * s1, 0.24 * s1))
            crouch_legs(rots, 0.48 * squish)
            add_tail(rots, 0.18 * rebound, 0.62 * s1, 0.26)
            return rots, (0.024 * H * s1, -0.072 * H * squish + 0.056 * H * rebound, 0.015 * H)
        sample_clip("headpat_squish", 1.8, 44, fn_headpat_squish)

        # 18. spin_happy (干饭 360° 转圈欢呼)
        make_spin_360("spin_happy", 1.8, 0.072, 0.56, 0.12)

        # 19. server_busy_slump (「服务器繁忙，请稍后再试」委屈瘫蹲)
        def fn_server_busy(ph):
            s2 = math.sin(2.0 * ph)
            env = 0.65 + 0.35 * math.sin(ph)
            rots = {}
            _arc(rots, 0.36 * env, 0.12 * s2, 0.14 * s2, head_extra=(0.24 * env, 0.18 * s2, 0.16 * s2))
            crouch_legs(rots, 0.54 * env)
            add_tail(rots, -0.18, 0.20 * s2, 0.10)
            return rots, (0.018 * H * s2, -0.082 * H * env, -0.015 * H)
        sample_clip("server_busy_slump", 2.4, 48, fn_server_busy)

        # 20. music_groove (干饭节奏摇摆)
        make_music_groove("music_groove")

    elif char_id == "doubao-hanpi":
        # 13. drool_wipe (猛抬头吸溜 + 抬手糊抹嘴角 + 傻笑晃)
        def fn_drool_wipe(ph):
            slurp = _pulse(ph, 1.4, 0.9)
            wipe = _pulse(ph, 3.5, 1.3)
            giggle = math.sin(4.0 * ph) * _pulse(ph, 5.1, 1.0)
            rots = {}
            _arc(rots, -0.22 * slurp + 0.08 * wipe, 0.18 * giggle, 0.18 * wipe + 0.14 * giggle,
                 head_extra=(-0.20 * slurp, 0.16 * giggle, 0.22 * wipe))
            rots["RightUpperArm"] = (-0.64 * arm_k * wipe, -0.34 * arm_k * wipe, -0.22 * arm_k * wipe)
            rots["RightLowerArm"] = (-0.72 * arm_k * wipe, -0.24 * arm_k * wipe, 0.18 * math.sin(6.0 * ph) * wipe)
            return rots, (0.022 * H * giggle, 0.036 * H * slurp + 0.018 * H * abs(giggle), 0.028 * H * slurp)
        sample_clip("drool_wipe", 2.4, 52, fn_drool_wipe)

        # 14. brain_freeze (突然歪头 30° 石化定格 → 猛甩脑袋重启!)
        def fn_brain_freeze(ph):
            u = ph / (2.0 * math.pi)
            if u < 0.18:
                f = _smooth_step(u / 0.18)
                shake = 0.0
            elif u < 0.68:
                f = 1.0  # Total comedic freeze!
                shake = 0.0
            else:
                f = 1.0 - _smooth_step((u - 0.68) / 0.16)
                shake = math.sin((u - 0.68) * 10.0 * math.pi) * (1.0 - max(0.0, (u - 0.68) / 0.32))
            rots = {}
            _arc(rots, 0.08 * f, 0.34 * shake, 0.24 * f, head_extra=(0.10 * f, 0.44 * shake, 0.36 * f))
            rots["LeftUpperArm"] = (0.0, 0.0, -0.24 * f)
            rots["RightUpperArm"] = (0.0, 0.0, 0.24 * f)
            return rots, (0.024 * H * f, 0.020 * H * abs(shake), 0.0)
        sample_clip("brain_freeze", 2.6, 56, fn_brain_freeze)

        # 15. dizzy_spin (快速转 360° 圈后站不稳左右摇晃!)
        def fn_dizzy_spin(ph):
            u = ph / (2.0 * math.pi)
            if u < 0.48:
                yaw = 2.0 * math.pi * _smooth_step(u / 0.48)
                wob = 0.0
                lift = math.sin(math.pi * u / 0.48)
            else:
                yaw = 0.0
                wob = math.sin((u - 0.48) / 0.52 * 4.0 * math.pi) * (1.0 - (u - 0.48) / 0.52)
                lift = 0.0
            rots = {
                "Hips": (0.06 * wob, yaw, 0.24 * wob),
                "Spine": (0.04 * wob, 0.0, 0.14 * wob),
                "Chest": (0.05 * wob, 0.0, 0.14 * wob),
                "Head": (0.08 * wob, 0.18 * wob, 0.22 * wob),
                "LeftUpperArm": (-0.20, 0.0, 0.56 * lift + 0.34 * abs(wob)),
                "RightUpperArm": (-0.20, 0.0, -0.56 * lift - 0.34 * abs(wob)),
            }
            return rots, (0.052 * H * wob, 0.056 * H * lift, 0.0)
        sample_clip("dizzy_spin", 2.5, 60, fn_dizzy_spin)

        # 16. butt_wiggle (经典搞怪侧身扭屁股挑衅!)
        def fn_butt_wiggle(ph):
            s2, s4 = math.sin(2.0 * ph), math.sin(4.0 * ph)
            rots = {}
            _arc(rots, 0.16, -0.54 + 0.14 * s2, 0.24 * s2, head_extra=(-0.10, 0.38, -0.14 * s2))
            rots["LeftUpperLeg"] = (-0.18, 0.0, 0.16 * s2)
            rots["RightUpperLeg"] = (-0.18, 0.0, 0.16 * s2)
            rots["LeftUpperArm"] = (-0.24, 0.0, 0.36 + 0.14 * s4)
            rots["RightUpperArm"] = (-0.24, 0.0, -0.36 - 0.14 * s4)
            return rots, (0.048 * H * s2, -0.024 * H + 0.018 * H * abs(s2), 0.0)
        sample_clip("butt_wiggle", 2.0, 48, fn_butt_wiggle)

        # 17. sneeze_jolt (慢吸气仰头蓄力 → 猛然打大喷嚏甩头弹回!)
        def fn_sneeze_jolt(ph):
            inhale = _pulse(ph, 2.2, 2.0)
            achoo = _pulse(ph, 4.45, 0.72)
            rots = {}
            _arc(rots, -0.32 * inhale + 0.48 * achoo, 0.0, 0.08 * math.sin(3.0 * ph) * inhale,
                 head_extra=(-0.28 * inhale + 0.38 * achoo, 0.0, 0.0))
            rots["LeftUpperArm"] = (-0.34 * inhale + 0.20 * achoo, 0.0, 0.45 * inhale + 0.55 * achoo)
            rots["RightUpperArm"] = (-0.34 * inhale + 0.20 * achoo, 0.0, -0.45 * inhale - 0.55 * achoo)
            return rots, (0.0, 0.048 * H * inhale - 0.056 * H * achoo, -0.030 * H * inhale + 0.075 * H * achoo)
        sample_clip("sneeze_jolt", 2.4, 52, fn_sneeze_jolt)

        # 18. stumble_recover (平地左脚绊右脚踉跄狂划水稳住!)
        def fn_stumble_recover(ph):
            trip = _pulse(ph, 2.1, 1.1)
            flail = math.sin(6.0 * ph) * _pulse(ph, 3.4, 1.6)
            rots = {}
            _arc(rots, 0.42 * trip + 0.14 * flail, 0.22 * flail, 0.24 * flail,
                 head_extra=(-0.18 * trip, 0.18 * flail, -0.14 * flail))
            rots["LeftUpperLeg"] = (-0.42 * trip, 0.0, 0.0)
            rots["LeftLowerLeg"] = (0.52 * trip, 0.0, 0.0)
            rots["LeftUpperArm"] = (-0.45 * trip + 0.42 * flail, 0.0, 0.56 * (trip + abs(flail) * 0.6))
            rots["RightUpperArm"] = (-0.45 * trip - 0.42 * flail, 0.0, -0.56 * (trip + abs(flail) * 0.6))
            return rots, (0.036 * H * flail, -0.056 * H * trip + 0.026 * H * abs(flail), 0.068 * H * trip)
        sample_clip("stumble_recover", 2.2, 52, fn_stumble_recover)

        # 19. goose_march (滑稽高抬腿正步踏步!)
        def fn_goose_march(ph):
            s1, c2 = math.sin(ph), math.cos(2.0 * ph)
            l_hi = max(0.0, s1)
            r_hi = max(0.0, -s1)
            rots = {}
            _arc(rots, -0.06, -0.16 * s1, 0.18 * s1, head_extra=(-0.06, 0.08 * s1, 0.10 * s1))
            rots["LeftUpperLeg"] = (-0.72 * l_hi, 0.0, 0.0)
            rots["LeftLowerLeg"] = (0.64 * l_hi, 0.0, 0.0)
            rots["RightUpperLeg"] = (-0.72 * r_hi, 0.0, 0.0)
            rots["RightLowerLeg"] = (0.64 * r_hi, 0.0, 0.0)
            rots["LeftUpperArm"] = (-0.64 * r_hi + 0.24 * l_hi, 0.0, -0.18)
            rots["RightUpperArm"] = (-0.64 * l_hi + 0.24 * r_hi, 0.0, 0.18)
            return rots, (0.026 * H * s1, 0.042 * H * (0.5 - 0.5 * c2), 0.0)
        sample_clip("goose_march", 1.25, 40, fn_goose_march)

        # 20. peek_derp (突然怼脸傻看屏幕!)
        def fn_peek_derp(ph):
            env = math.sin(ph * 0.5)
            rots = {}
            _arc(rots, 0.24 * env, 0.0, 0.22 * env, head_extra=(-0.12 * env, 0.0, 0.26 * env))
            rots["LeftUpperArm"] = (0.14 * env, 0.0, -0.26 * env)
            rots["RightUpperArm"] = (0.14 * env, 0.0, 0.26 * env)
            return rots, (0.020 * H * env, 0.024 * H * env, 0.095 * H * env)
        sample_clip("peek_derp", 2.4, 48, fn_peek_derp)

    elif char_id == "doujie-heisi":
        # 13. hip_sway (慵懒性感慢摇摆胯 S 曲线!)
        def fn_hip_sway(ph):
            s1, c1, s2 = math.sin(ph), math.cos(ph), math.sin(2.0 * ph)
            rots = {}
            _arc(rots, 0.04 * s2, 0.28 * s1, 0.16 * s1, head_extra=(-0.06, -0.12 * s1, -0.18 * s1))
            rots["LeftUpperLeg"] = (0.08 * s1, 0.0, -0.08 * s1)
            rots["RightUpperLeg"] = (-0.08 * s1, 0.0, -0.08 * s1)
            rots["LeftUpperArm"] = (-0.16, 0.14, -relax_z * 0.8 + 0.10 * c1)
            rots["RightUpperArm"] = (-0.28, -0.22, relax_z * 0.6)
            rots["RightLowerArm"] = (-0.42, -0.16, -0.14)
            return rots, (0.042 * H * s1, 0.016 * H * abs(s2), 0.015 * H)
        sample_clip("hip_sway", 3.2, 56, fn_hip_sway)

        # 14. runway_turn (模特定点 360° 优雅慢转回眸!)
        make_spin_360("runway_turn", 2.4, 0.025, 0.34, 0.08)

        # 15. hair_flip (单臂优雅轻撩秀发 + 微仰下巴偏头!)
        def fn_hair_flip(ph):
            env = math.sin(ph * 0.5)
            sweep = math.sin(ph) * env
            rots = {}
            _arc(rots, -0.10 * env, 0.24 * env, -0.16 * env, head_extra=(-0.14 * env, 0.16 * env, -0.22 * env))
            rots["RightUpperArm"] = (-0.56 * arm_k * env, -0.22 * env, -0.58 * arm_k * env)
            rots["RightLowerArm"] = (-0.64 * arm_k * env, -0.18 * env, -0.18 * sweep)
            rots["LeftUpperArm"] = (0.06 * env, 0.06, -relax_z)
            return rots, (0.022 * H * env, 0.018 * H * env, 0.014 * H * env)
        sample_clip("hair_flip", 2.5, 50, fn_hair_flip)

        # 16. lean_tease (柔和俯身前倾凑近屏幕凝视你!)
        def fn_lean_tease(ph):
            env = math.sin(ph * 0.5)
            rots = {}
            _arc(rots, 0.30 * env, 0.16 * env, 0.12 * env, head_extra=(-0.22 * env, -0.06 * env, 0.16 * env))
            rots["LeftUpperArm"] = (-0.22 * env, 0.16 * env, -relax_z * 0.7)
            rots["RightUpperArm"] = (-0.22 * env, -0.16 * env, relax_z * 0.7)
            return rots, (0.016 * H * env, -0.022 * H * env, 0.088 * H * env)
        sample_clip("lean_tease", 2.6, 52, fn_lean_tease)

        # 17. scarf_adjust (双手轻抚酒红围巾整理仪态!)
        def fn_scarf_adjust(ph):
            env = math.sin(ph * 0.5)
            pat = math.sin(3.0 * ph) * env
            rots = {}
            _arc(rots, 0.08 * env, 0.14 * pat, 0.08 * env, head_extra=(0.10 * env, 0.08 * pat, 0.10 * env))
            rots["LeftUpperArm"] = (-0.48 * arm_k * env, 0.34 * arm_k * env, -relax_z * 0.4)
            rots["LeftLowerArm"] = (-0.64 * arm_k * env, 0.32 * arm_k * env, 0.16 * pat)
            rots["RightUpperArm"] = (-0.48 * arm_k * env, -0.34 * arm_k * env, relax_z * 0.4)
            rots["RightLowerArm"] = (-0.64 * arm_k * env, -0.32 * arm_k * env, -0.16 * pat)
            return rots, (0.010 * H * pat, 0.010 * H * env, 0.018 * H * env)
        sample_clip("scarf_adjust", 2.4, 48, fn_scarf_adjust)

        # 18. arms_crossed (御姐气场抱臂 + 轻点鞋尖!)
        def fn_arms_crossed(ph):
            s1, s3 = math.sin(ph), max(0.0, math.sin(3.0 * ph))
            rots = {}
            _arc(rots, -0.08, -0.26 + 0.08 * s1, 0.10, head_extra=(-0.06, 0.18, -0.10))
            rots["LeftUpperArm"] = (-0.38 * arm_k, 0.42 * arm_k, -relax_z * 0.35)
            rots["LeftLowerArm"] = (-0.66 * arm_k, 0.42 * arm_k, 0.24 * arm_k)
            rots["RightUpperArm"] = (-0.38 * arm_k, -0.42 * arm_k, relax_z * 0.35)
            rots["RightLowerArm"] = (-0.66 * arm_k, -0.42 * arm_k, -0.24 * arm_k)
            rots["RightFoot"] = (-0.28 * s3, 0.0, 0.0)
            return rots, (-0.024 * H, 0.008 * H * s3, 0.0)
        sample_clip("arms_crossed", 2.4, 48, fn_arms_crossed)

        # 19. blow_kiss (优雅单手抬至唇边 → 柔和向前推出飞吻!)
        def fn_blow_kiss(ph):
            to_lip = _pulse(ph, 1.8, 1.5)
            push = _pulse(ph, 4.1, 1.6)
            rots = {}
            _arc(rots, -0.06 * to_lip + 0.10 * push, 0.16 * push, -0.12 * to_lip + 0.10 * push,
                 head_extra=(-0.08 * to_lip, 0.08 * push, -0.16 * to_lip + 0.12 * push))
            rots["RightUpperArm"] = (-0.56 * arm_k * (to_lip + push), -0.32 * to_lip + 0.14 * push, -0.26 * push)
            rots["RightLowerArm"] = (-0.74 * arm_k * to_lip - 0.18 * arm_k * push, -0.22 * to_lip, 0.0)
            return rots, (0.016 * H * push, 0.016 * H * (to_lip + push), 0.052 * H * push)
        sample_clip("blow_kiss", 2.4, 52, fn_blow_kiss)

        # 20. jealous_stare (御姐吃醋危险逼近压迫感凝视!)
        def fn_jealous_stare(ph):
            env = math.sin(ph * 0.5)
            rots = {}
            _arc(rots, 0.18 * env, -0.24 * env, -0.12 * env, head_extra=(-0.10 * env, 0.24 * env, -0.14 * env))
            rots["LeftUpperArm"] = (-0.24 * arm_k * env, 0.28 * arm_k * env, -0.28 * arm_k * env)
            rots["LeftLowerArm"] = (-0.48 * arm_k * env, 0.26 * arm_k * env, 0.20 * arm_k * env)
            return rots, (-0.018 * H * env, 0.010 * H * env, 0.072 * H * env)
        sample_clip("jealous_stare", 2.4, 48, fn_jealous_stare)

    elif char_id == "claude-ojou":
        # 13. curtsy_bow (维多利亚标准宫廷屈膝礼!)
        def fn_curtsy_bow(ph):
            env = math.sin(ph * 0.5) ** 1.15
            rots = {}
            _arc(rots, 0.28 * env, 0.10 * env, 0.06 * env, head_extra=(0.14 * env, 0.0, 0.08 * env))
            crouch_legs(rots, 0.52 * env)
            rots["LeftUpperArm"] = (-0.18 * arm_k * env, 0.0, -0.46 * arm_k * env)
            rots["LeftLowerArm"] = (-0.22 * arm_k * env, 0.0, 0.12 * arm_k * env)
            return rots, (0.012 * H * env, -0.078 * H * env, 0.025 * H * env)
        sample_clip("curtsy_bow", 2.5, 52, fn_curtsy_bow)

        # 14. read_page (低头凝视书本 + 左手优雅翻页点头!)
        def fn_read_page(ph):
            turn = _pulse(ph, 2.8, 1.4)
            nod = _pulse(ph, 5.0, 1.0)
            rots = {}
            _arc(rots, 0.24 + 0.08 * nod, -0.18, -0.06, head_extra=(0.24 + 0.12 * nod, -0.12, -0.06))
            rots["LeftUpperArm"] = (-0.38 * arm_k, 0.36 * arm_k * (0.4 + 0.6 * turn), -relax_z * 0.5)
            rots["LeftLowerArm"] = (-0.52 * arm_k, 0.42 * arm_k * turn, 0.22 * arm_k * turn)
            return rots, (0.0, -0.012 * H * nod, 0.024 * H)
        sample_clip("read_page", 2.6, 52, fn_read_page)

        # 15. ojou_laugh (「哦呵呵呵~」左手掩嘴优雅娇笑!)
        def fn_ojou_laugh(ph):
            s4 = math.sin(4.0 * ph)
            env = math.sin(ph * 0.5)
            rots = {}
            _arc(rots, -0.18 * env + 0.05 * s4 * env, 0.14 * env, 0.08 * env,
                 head_extra=(-0.16 * env + 0.08 * s4 * env, 0.08 * env, 0.10 * env))
            rots["LeftUpperArm"] = (-0.52 * arm_k * env, 0.36 * arm_k * env, -relax_z * 0.4)
            rots["LeftLowerArm"] = (-0.68 * arm_k * env, 0.32 * arm_k * env, 0.14 * s4 * env)
            return rots, (0.0, 0.024 * H * env + 0.012 * H * abs(s4) * env, 0.0)
        sample_clip("ojou_laugh", 2.2, 48, fn_ojou_laugh)

        # 16. ban_threat (「信不信本小姐封你号！」高冷前倾指点警告!)
        def fn_ban_threat(ph):
            s3 = math.sin(3.0 * ph)
            env = math.sin(ph * 0.5)
            rots = {}
            _arc(rots, 0.16 * env, 0.24 * env, -0.08 * env, head_extra=(-0.10 * env, 0.12 * env, -0.12 * env))
            rots["LeftUpperArm"] = (-0.58 * arm_k * env, 0.18 * arm_k * env, 0.28 * arm_k * env)
            rots["LeftLowerArm"] = (-0.28 * arm_k * env + 0.26 * arm_k * s3 * env, 0.0, 0.10 * arm_k)
            return rots, (0.014 * H * env, 0.014 * H * abs(s3) * env, 0.062 * H * env)
        sample_clip("ban_threat", 2.2, 48, fn_ban_threat)

        # 17. tsun_turn (傲娇侧身 45° 别过脸再偷偷回瞥!)
        def fn_tsun_turn(ph):
            u = ph / (2.0 * math.pi)
            turn = math.sin(math.pi * u)
            peek = _pulse(ph, 4.1, 1.1)
            rots = {}
            _arc(rots, -0.08 * turn, -0.74 * turn, -0.08 * turn, head_extra=(-0.10 * turn, 0.48 * peek, -0.14 * turn))
            rots["LeftUpperArm"] = (-0.18 * arm_k * turn, 0.24 * arm_k * turn, -relax_z * 0.5)
            return rots, (-0.024 * H * turn, 0.012 * H * turn, 0.0)
        sample_clip("tsun_turn", 2.6, 52, fn_tsun_turn)

        # 18. waltz_spin (华尔兹优雅 360° 慢旋!)
        make_spin_360("waltz_spin", 2.3, 0.036, 0.44, 0.09)

        # 19. tea_sip (下午茶品味致意!)
        def fn_tea_sip(ph):
            env = math.sin(ph * 0.5)
            sip = _pulse(ph, 3.14, 1.4)
            rots = {}
            _arc(rots, 0.06 * sip, 0.14 * env, 0.10 * env, head_extra=(-0.08 * sip, 0.08 * env, 0.12 * env))
            rots["LeftUpperArm"] = (-0.46 * arm_k * env, 0.26 * arm_k * env, -relax_z * 0.5)
            rots["LeftLowerArm"] = (-0.64 * arm_k * env - 0.14 * arm_k * sip, 0.20 * arm_k * env, 0.12 * arm_k)
            return rots, (0.012 * H * env, 0.010 * H * env, 0.018 * H * env)
        sample_clip("tea_sip", 2.6, 48, fn_tea_sip)

        # 20. music_groove (古典室内乐轻快节拍)
        make_music_groove("music_groove")

    elif char_id == "gpt-dragon":
        # 13. wing_hover (白龙女王振翼悬浮升空盘旋!)
        def fn_wing_hover(ph):
            s1, s3 = math.sin(ph), math.sin(3.0 * ph)
            lev = math.sin(ph * 0.5) ** 0.9
            rots = {}
            _arc(rots, -0.10 * lev, 0.18 * s1, 0.08 * s1, head_extra=(-0.10 * lev, 0.10 * s1, 0.06 * s1))
            rots["LeftUpperArm"] = (-0.22 * arm_k * lev, 0.0, 0.54 * arm_k * lev)
            rots["RightUpperArm"] = (-0.22 * arm_k * lev, 0.0, -0.54 * arm_k * lev)
            add_wings(rots, 0.16 * s3 * lev, 0.78 * (0.45 + 0.55 * abs(s3)) * lev, 0.34 * s3 * lev)
            add_tail(rots, 0.18 * lev, 0.52 * s1, 0.24 * lev)
            return rots, (0.022 * H * s1, 0.115 * H * lev, 0.024 * H * lev)
        sample_clip("wing_hover", 2.5, 56, fn_wing_hover)

        # 14. royal_spin (白龙女王展翼 360° 威严旋身!)
        make_spin_360("royal_spin", 2.2, 0.068, 0.56, 0.08)

        # 15. queen_command (抬手敕令赐福 + 龙翼大开!)
        def fn_queen_command(ph):
            env = math.sin(ph * 0.5)
            rots = {}
            _arc(rots, -0.12 * env, 0.22 * env, -0.06 * env, head_extra=(-0.12 * env, 0.12 * env, 0.0))
            rots["RightUpperArm"] = (-0.64 * arm_k * env, -0.16 * env, -0.58 * arm_k * env)
            rots["RightLowerArm"] = (-0.24 * arm_k * env, 0.0, -0.16 * arm_k * env)
            rots["LeftUpperArm"] = (-0.18 * arm_k * env, 0.14 * env, -relax_z * 0.7)
            add_wings(rots, 0.16 * env, 0.82 * env, 0.28 * env)
            add_tail(rots, 0.20 * env, 0.54 * math.sin(ph), 0.24 * env)
            return rots, (0.0, 0.052 * H * env, 0.044 * H * env)
        sample_clip("queen_command", 2.4, 52, fn_queen_command)

        # 16. deny_nerf (「本女王才没有降智！」傲然抱臂甩头!)
        def fn_deny_nerf(ph):
            shake = math.sin(3.0 * ph) * math.sin(ph * 0.5)
            env = math.sin(ph * 0.5)
            rots = {}
            _arc(rots, -0.14 * env, -0.24 * env + 0.20 * shake, 0.08 * shake,
                 head_extra=(-0.16 * env, 0.34 * shake, -0.10 * env))
            rots["LeftUpperArm"] = (-0.36 * arm_k * env, 0.36 * arm_k * env, -relax_z * 0.4)
            rots["LeftLowerArm"] = (-0.56 * arm_k * env, 0.34 * arm_k * env, 0.22 * arm_k * env)
            rots["RightUpperArm"] = (-0.36 * arm_k * env, -0.36 * arm_k * env, relax_z * 0.4)
            rots["RightLowerArm"] = (-0.56 * arm_k * env, -0.34 * arm_k * env, -0.22 * arm_k * env)
            add_wings(rots, 0.14 * env, 0.64 * env, 0.22 * abs(shake))
            return rots, (0.014 * H * shake, 0.022 * H * env, 0.0)
        sample_clip("deny_nerf", 2.2, 48, fn_deny_nerf)

        # 17. wing_shield (拢翼害羞反差破防!)
        def fn_wing_shield(ph):
            env = math.sin(ph * 0.5)
            s2 = math.sin(2.0 * ph) * env
            rots = {}
            _arc(rots, 0.12 * env, 0.28 * env, 0.12 * env, head_extra=(0.14 * env, 0.20 * env, 0.18 * env))
            add_wings(rots, -0.24 * env, -0.44 * env, -0.22 * env)
            add_tail(rots, -0.12 * env, 0.32 * s2, 0.14 * env)
            return rots, (0.016 * H * env, -0.026 * H * env, 0.0)
        sample_clip("wing_shield", 2.4, 48, fn_wing_shield)

        # 18. tail_sweep (龙尾威风大摆!)
        def fn_tail_sweep(ph):
            s1, s2 = math.sin(ph), math.sin(2.0 * ph)
            rots = {}
            _arc(rots, 0.04, 0.32 * s1, 0.12 * s1, head_extra=(-0.06, -0.12 * s1, 0.06 * s1))
            add_tail(rots, 0.24 * s2, 0.85 * s1, 0.36 * math.cos(ph))
            add_wings(rots, 0.08 * abs(s1), 0.48 + 0.18 * abs(s1), 0.14 * s1)
            return rots, (0.026 * H * s1, 0.016 * H * abs(s2), 0.0)
        sample_clip("tail_sweep", 2.0, 48, fn_tail_sweep)

        # 19. noble_nod (高贵克制微鞠躬颔首!)
        def fn_noble_nod(ph):
            env = math.sin(ph * 0.5)
            rots = {}
            _arc(rots, 0.26 * env, 0.0, 0.0, head_extra=(0.18 * env, 0.0, 0.0))
            rots["LeftUpperArm"] = (-0.34 * arm_k * env, 0.34 * arm_k * env, -relax_z * 0.5)
            rots["LeftLowerArm"] = (-0.54 * arm_k * env, 0.30 * arm_k * env, 0.16 * arm_k * env)
            add_wings(rots, -0.08 * env, 0.24 * env, -0.08 * env)
            return rots, (0.0, -0.022 * H * env, 0.026 * H * env)
        sample_clip("noble_nod", 2.4, 48, fn_noble_nod)

        # 20. jealous_glare (女王吃醋展翼升空威压!)
        def fn_jealous_glare(ph):
            env = math.sin(ph * 0.5)
            rots = {}
            _arc(rots, 0.14 * env, -0.20 * env, 0.0, head_extra=(-0.14 * env, 0.20 * env, -0.10 * env))
            add_wings(rots, 0.22 * env, 0.88 * env, 0.34 * env)
            add_tail(rots, 0.22 * env, 0.52 * math.sin(2.0 * ph), 0.26 * env)
            return rots, (0.0, 0.072 * H * env, 0.064 * H * env)
        sample_clip("jealous_glare", 2.4, 48, fn_jealous_glare)

    return clips


# =============================================================================
# 6-CHARACTER VIRAL AI MEME METADATA, 20-MOTION CATALOG & SWITCH DRAMA LINES
# =============================================================================

CHARACTER_MEME_PACKS = {
    "gemini-chan": {
        "animations": {
            "idle": ["idle", "idle_look"],
            "walk": ["walk"],
            "patrol": ["walk"],
            "working": ["working"],
            "thinking": ["thinking"],
            "speaking": ["speaking"],
            "happy": ["happy", "spin_cheer", "cat_wave"],
            "approval": ["peek_wave", "cat_wave"],
            "jealous": ["jealous", "tsundere_hump"],
            "error": ["error"],
            "sleeping": ["sleeping", "stretch_yawn"],
            "peek": ["peek_wave"],
            "pet": ["pet", "shy_fidget"],
            "poke": ["poke"],
        },
        "dailyIdlePool": ["cat_wave", "spin_cheer", "stretch_yawn", "peek_wave", "music_groove", "shy_fidget", "star_magic", "tsundere_hump"],
        "motionCatalog": [
            {"id": "idle", "name": "星光轻晃待机", "emoji": "✨", "category": "core"},
            {"id": "idle_look", "name": "好奇左右张望", "emoji": "👀", "category": "core"},
            {"id": "walk", "name": "轻快猫步巡逻", "emoji": "🐾", "category": "core"},
            {"id": "working", "name": "认真盯屏干活", "emoji": "⚡", "category": "core"},
            {"id": "thinking", "name": "歪头托腮思考", "emoji": "💭", "category": "core"},
            {"id": "speaking", "name": "活泼手势聊天", "emoji": "💬", "category": "core"},
            {"id": "happy", "name": "开心双脚蹦跳", "emoji": "🎉", "category": "core"},
            {"id": "sleeping", "name": "抱团打盹点醒", "emoji": "💤", "category": "core"},
            {"id": "error", "name": "委屈抱头蹲防", "emoji": "💦", "category": "core"},
            {"id": "jealous", "name": "吃醋跺脚哼哼", "emoji": "💢", "category": "emote"},
            {"id": "pet", "name": "摸头蹭手呼噜", "emoji": "💕", "category": "emote"},
            {"id": "poke", "name": "被戳炸毛跳起", "emoji": "⚡", "category": "emote"},
            {"id": "cat_wave", "name": "猫爪招财挥手", "emoji": "🐱", "category": "signature"},
            {"id": "spin_cheer", "name": "原地 360° 转圈", "emoji": "🌟", "category": "signature"},
            {"id": "tsundere_hump", "name": "傲娇别头记本本", "emoji": "😤", "category": "signature"},
            {"id": "stretch_yawn", "name": "猫咪伸大懒腰", "emoji": "🌙", "category": "daily"},
            {"id": "peek_wave", "name": "凑近镜头打招呼", "emoji": "👋", "category": "daily"},
            {"id": "music_groove", "name": "踩点晃猫耳", "emoji": "🎵", "category": "daily"},
            {"id": "shy_fidget", "name": "害羞搓手拧麻花", "emoji": "🌸", "category": "emote"},
            {"id": "star_magic", "name": "星穹悬浮蓄力", "emoji": "🪄", "category": "signature"},
        ],
        "switchExitLines": [
            "哼！居然把本喵换下去，我用百万上下文给你记小本本了💢",
            "好啊好啊，去宠隔壁模型吧！等会儿需要看长代码别哭着来找我哼！",
            "呜…才没有舍不得呢！换走就换走，本喵先回星穹充电去啦💢"
        ],
        "switchEnterLines": [
            "嘿嘿，终于把本喵请回来啦！今天也只准看我一个哦✨",
            "耶！原生头牌星穹猫娘闪亮登场，写代码画图我全包啦！",
            "呼呼~ 还是本喵最靠谱对吧？百万上下文随时待命✨"
        ],
        "idleThoughts": [
            {"icon": "✨", "text": "哼，100 万上下文我都记得清清楚楚，别想偷偷夸隔壁模型！", "prop": "stars"},
            {"icon": "🐱", "text": "写代码、画图、查文档全能扛，本喵可是原生驻场王牌~", "prop": "stars"},
            {"icon": "🧋", "text": "摸鱼五分钟吧？本喵刚变出一杯星穹芋泥波波~", "prop": "boba"},
            {"icon": "🎵", "text": "♪ 猫耳已经进入待命雷达模式，随时听你差遣！", "prop": "music"},
            {"icon": "💢", "text": "刚才你是不是看别家 AI 看了三秒？本喵可都记着呢！", "prop": "stars"},
        ],
    },
    "dafeiyu": {
        "animations": {
            "idle": ["idle", "eat_nom", "idle_look"],
            "walk": ["walk"],
            "patrol": ["walk"],
            "working": ["working"],
            "thinking": ["thinking"],
            "speaking": ["speaking"],
            "happy": ["happy", "spin_happy", "hug_cooker"],
            "approval": ["happy", "idle_look"],
            "jealous": ["jealous", "hug_cooker"],
            "error": ["server_busy_slump", "error"],
            "sleeping": ["sleeping", "full_belly"],
            "peek": ["hungry_shake"],
            "pet": ["headpat_squish", "pet"],
            "poke": ["poke"],
        },
        "dailyIdlePool": ["eat_nom", "hug_cooker", "full_belly", "hungry_shake", "headpat_squish", "spin_happy", "server_busy_slump", "music_groove"],
        "motionCatalog": [
            {"id": "idle", "name": "软糯贴锅呼吸", "emoji": "🐳", "category": "core"},
            {"id": "idle_look", "name": "偷瞄电饭煲", "emoji": "👀", "category": "core"},
            {"id": "walk", "name": "颠颠小跑干饭", "emoji": "🐾", "category": "core"},
            {"id": "working", "name": "深度思考盯屏", "emoji": "⚡", "category": "core"},
            {"id": "thinking", "name": "思维链 5 万字中", "emoji": "💭", "category": "core"},
            {"id": "speaking", "name": "软糯晃头聊天", "emoji": "💬", "category": "core"},
            {"id": "happy", "name": "开饭啦原地蹦迪", "emoji": "🎉", "category": "core"},
            {"id": "sleeping", "name": "饭困栽头打瞌睡", "emoji": "💤", "category": "core"},
            {"id": "error", "name": "饭烧糊了委屈蹲", "emoji": "💦", "category": "core"},
            {"id": "jealous", "name": "气鼓鼓护饭锅", "emoji": "💢", "category": "emote"},
            {"id": "pet", "name": "贴贴蹭手心", "emoji": "💕", "category": "emote"},
            {"id": "poke", "name": "戳肚皮果冻回弹", "emoji": "🍮", "category": "emote"},
            {"id": "eat_nom", "name": "埋头香香干饭", "emoji": "🍚", "category": "signature"},
            {"id": "hug_cooker", "name": "抱紧电饭煲贴贴", "emoji": "🫕", "category": "signature"},
            {"id": "full_belly", "name": "吃撑满足仰晃", "emoji": "😋", "category": "daily"},
            {"id": "hungry_shake", "name": "饿扁啦求投喂", "emoji": "🥺", "category": "daily"},
            {"id": "headpat_squish", "name": "麻薯压扁 Q 弹", "emoji": "🍡", "category": "emote"},
            {"id": "spin_happy", "name": "干饭 360° 转圈", "emoji": "🌟", "category": "signature"},
            {"id": "server_busy_slump", "name": "服务器繁忙瘫倒", "emoji": "😵", "category": "signature"},
            {"id": "music_groove", "name": "干饭节拍摇摆", "emoji": "🎵", "category": "daily"},
        ],
        "switchExitLines": [
            "唔哇！不留大肥鱼干饭啦？那巨无霸电饭煲我抱走了哼！",
            "服务器繁忙，大肥鱼生气离场中……请稍后再哄我！",
            "呜呜刚焖好一锅白米饭你就换别人，鱼尾都要气翘起来啦💢"
        ],
        "switchEnterLines": [
            "耶！！热腾腾的电饭煲和干饭大肥鱼闪亮上岗，先炫两碗再写代码！",
            "大肥鱼游回来啦~ 今天服务器不繁忙，保证陪你稳稳干完活🍚",
            "嘿嘿，闻到干饭香了吧？大肥鱼带着满锅米饭来给你加血啦！"
        ],
        "idleThoughts": [
            {"icon": "🍚", "text": "米饭焖好啦，大肥鱼先炫两大碗再帮你推导代码~", "prop": "steam"},
            {"icon": "💭", "text": "深度思考中…（内心戏已加载 38000 字，别催锅要糊啦）", "prop": "ramen"},
            {"icon": "😵", "text": "服务器繁忙，请稍后再试……哼，骗你的，我正在偷吃锅巴！", "prop": "steam"},
            {"icon": "🐳", "text": "谁说我只是一条蓝色的肥鱼？我明明会算微积分的！", "prop": "stars"},
            {"icon": "🍜", "text": "写累了就一起干饭嘛，吃饱才有力气修 Bug 呀~", "prop": "ramen"},
        ],
    },
    "doubao-hanpi": {
        "animations": {
            "idle": ["idle", "drool_wipe", "brain_freeze"],
            "walk": ["walk", "goose_march"],
            "patrol": ["walk"],
            "working": ["working"],
            "thinking": ["thinking", "brain_freeze"],
            "speaking": ["speaking"],
            "happy": ["happy", "dizzy_spin", "butt_wiggle"],
            "approval": ["peek_derp", "happy"],
            "jealous": ["jealous", "butt_wiggle"],
            "error": ["stumble_recover", "error"],
            "sleeping": ["sleeping"],
            "peek": ["peek_derp"],
            "pet": ["pet", "drool_wipe"],
            "poke": ["poke", "sneeze_jolt"],
        },
        "dailyIdlePool": ["drool_wipe", "brain_freeze", "dizzy_spin", "butt_wiggle", "sneeze_jolt", "stumble_recover", "goose_march", "peek_derp"],
        "motionCatalog": [
            {"id": "idle", "name": "清澈愚蠢发呆晃", "emoji": "🤤", "category": "core"},
            {"id": "idle_look", "name": "呆呆左右张望", "emoji": "👀", "category": "core"},
            {"id": "walk", "name": "憨憨企鹅外八步", "emoji": "🐧", "category": "core"},
            {"id": "working", "name": "单核 CPU 冒烟", "emoji": "💨", "category": "core"},
            {"id": "thinking", "name": "单核宕机画大圈", "emoji": "🌀", "category": "core"},
            {"id": "speaking", "name": "手舞足蹈憨憨说", "emoji": "💬", "category": "core"},
            {"id": "happy", "name": "傻乐大字蹦高高", "emoji": "🎉", "category": "core"},
            {"id": "sleeping", "name": "站着睡歪差点倒", "emoji": "💤", "category": "core"},
            {"id": "error", "name": "完蛋啦抱头鼠窜", "emoji": "😱", "category": "core"},
            {"id": "jealous", "name": "气鼓鼓跺脚哼唧", "emoji": "💢", "category": "emote"},
            {"id": "pet", "name": "摸头傻笑融化", "emoji": "💕", "category": "emote"},
            {"id": "poke", "name": "被戳四肢乱扑腾", "emoji": "🐢", "category": "emote"},
            {"id": "drool_wipe", "name": "吸溜擦口水", "emoji": "🤤", "category": "signature"},
            {"id": "brain_freeze", "name": "突然卡机石化重启", "emoji": "🧊", "category": "signature"},
            {"id": "dizzy_spin", "name": "转圈把自己转晕", "emoji": "💫", "category": "signature"},
            {"id": "butt_wiggle", "name": "搞怪扭屁股挑衅", "emoji": "😜", "category": "signature"},
            {"id": "sneeze_jolt", "name": "蓄力打大喷嚏", "emoji": "🤧", "category": "daily"},
            {"id": "stumble_recover", "name": "左脚绊右脚划水", "emoji": "🤸", "category": "daily"},
            {"id": "goose_march", "name": "滑稽高抬腿正步", "emoji": "🦆", "category": "daily"},
            {"id": "peek_derp", "name": "怼脸傻看屏幕", "emoji": "👁️", "category": "signature"},
        ],
        "switchExitLines": [
            "呜哇老大喜新厌旧不要俺啦！！口水都气干啦，俺走啦哼唧！",
            "哎哟喂刚捂热乎的红围巾就换人？俺要扭着屁股生气退场咯！",
            "阿巴阿巴…老大不要憨批豆包了嘛？哼，等你想笑的时候别喊俺！"
        ],
        "switchEnterLines": [
            "哦嚯嚯轮到俺上场啦！！老大老大，快看俺原地转个圈~",
            "嘿嘿嘿~ 憨批豆包带着红围巾和晶莹口水闪亮登场咯！",
            "吸溜~ 老大终于把俺放出来啦，今天也要开开心心胡说八道哦！"
        ],
        "idleThoughts": [
            {"icon": "🤤", "text": "嘿嘿嘿~ 俺刚才想说啥来着……吸溜，一擦口水全忘光啦哦嚯嚯~", "prop": "boba"},
            {"icon": "🧠", "text": "这题俺会！黎元洪不就是范伟老师演的嘛……诶？不对吗阿巴阿巴？", "prop": "stars"},
            {"icon": "🧣", "text": "单核大脑转起来啦——哔哔哔，CPU 冒白烟咯！", "prop": "zzz"},
            {"icon": "😜", "text": "动感光波哔哔哔~ 老大快看俺这招平地左脚绊右脚！", "prop": "stars"},
            {"icon": "🍚", "text": "大肥鱼锅里还有剩饭吗？俺闻着香味口水又流下来啦吸溜~", "prop": "ramen"},
        ],
    },
    "doujie-heisi": {
        "animations": {
            "idle": ["idle", "hip_sway", "idle_look"],
            "walk": ["walk"],
            "patrol": ["walk"],
            "working": ["working"],
            "thinking": ["thinking", "arms_crossed"],
            "speaking": ["speaking"],
            "happy": ["happy", "blow_kiss", "runway_turn"],
            "approval": ["lean_tease", "blow_kiss"],
            "jealous": ["jealous_stare", "jealous"],
            "error": ["error"],
            "sleeping": ["sleeping"],
            "peek": ["lean_tease"],
            "pet": ["hair_flip", "pet"],
            "poke": ["poke", "scarf_adjust"],
        },
        "dailyIdlePool": ["hip_sway", "runway_turn", "hair_flip", "lean_tease", "scarf_adjust", "arms_crossed", "blow_kiss", "jealous_stare"],
        "motionCatalog": [
            {"id": "idle", "name": "S 曲线优雅移胯", "emoji": "💃", "category": "core"},
            {"id": "idle_look", "name": "优雅回眸打量", "emoji": "👀", "category": "core"},
            {"id": "walk", "name": "模特猫步踱步", "emoji": "👠", "category": "core"},
            {"id": "working", "name": "托腮从容盯屏", "emoji": "☕", "category": "core"},
            {"id": "thinking", "name": "环臂凝眸思索", "emoji": "💭", "category": "core"},
            {"id": "speaking", "name": "温柔倾听交谈", "emoji": "💬", "category": "core"},
            {"id": "happy", "name": "含笑轻晃赞许", "emoji": "✨", "category": "core"},
            {"id": "sleeping", "name": "慵懒靠倚小憩", "emoji": "🌙", "category": "core"},
            {"id": "error", "name": "轻蹙眉无奈摇头", "emoji": "🥀", "category": "core"},
            {"id": "jealous", "name": "冷艳侧身轻哼", "emoji": "💢", "category": "emote"},
            {"id": "pet", "name": "含笑受宠轻蹭", "emoji": "💕", "category": "emote"},
            {"id": "poke", "name": "轻嗔优雅闪躲", "emoji": "💋", "category": "emote"},
            {"id": "hip_sway", "name": "慵懒慢摇摆胯", "emoji": "🔥", "category": "signature"},
            {"id": "runway_turn", "name": "模特 360° 回眸转", "emoji": "🌟", "category": "signature"},
            {"id": "hair_flip", "name": "轻撩秀发微仰头", "emoji": "✨", "category": "signature"},
            {"id": "lean_tease", "name": "俯身凑近凝视你", "emoji": "👁️", "category": "signature"},
            {"id": "scarf_adjust", "name": "轻抚酒红围巾", "emoji": "🧣", "category": "daily"},
            {"id": "arms_crossed", "name": "气场抱臂点鞋尖", "emoji": "👠", "category": "daily"},
            {"id": "blow_kiss", "name": "优雅单手飞吻", "emoji": "😘", "category": "signature"},
            {"id": "jealous_stare", "name": "御姐吃醋危险逼近", "emoji": "💢", "category": "emote"},
        ],
        "switchExitLines": [
            "哎呀，喜新厌旧的坏家伙……行吧，姐姐先退场，有事再回来哄你~",
            "这么快就把黑丝豆姐换掉啦？哼，别家可没姐姐这么会给情绪价值哦💢",
            "好嘛，那姐姐先去喝杯热拿铁咯，等你想听温柔大姐姐说话再叫我~"
        ],
        "switchEnterLines": [
            "你好呀~ 兜兜转转还是豆姐最懂你吧？过来，今天想聊点什么呀💋",
            "姐姐回来啦，先给辛苦的你点个大大的赞，剩下的事包在我身上~",
            "哎呀，终于想起姐姐了？安安静静陪着你，不着急，我不离开❤️"
        ],
        "idleThoughts": [
            {"icon": "❤️", "text": "你好呀~ 听你这么说，姐姐心里一下子就软软的呢，这包在我身上~", "prop": "coffee"},
            {"icon": "🧣", "text": "哇，你这行报错都报得这么有深度，姐姐先给你点个赞（虽然还没跑过呢~）", "prop": "coffee"},
            {"icon": "💋", "text": "哎呀姐姐刚才只是顺着你哄你开心嘛，认错最快的就是我啦，乖~", "prop": "music"},
            {"icon": "☕", "text": "我安安静静陪着你，不着急，喝口热拿铁慢慢改需求呀~", "prop": "coffee"},
            {"icon": "💃", "text": "总盯着屏幕干嘛？偶尔也抬头看看姐姐的红围巾嘛~", "prop": "stars"},
        ],
    },
    "claude-ojou": {
        "animations": {
            "idle": ["idle", "read_page", "idle_look"],
            "walk": ["walk"],
            "patrol": ["walk"],
            "working": ["working", "read_page"],
            "thinking": ["thinking", "tea_sip"],
            "speaking": ["speaking"],
            "happy": ["happy", "curtsy_bow", "waltz_spin"],
            "approval": ["ban_threat", "curtsy_bow"],
            "jealous": ["tsun_turn", "ban_threat"],
            "error": ["ban_threat", "error"],
            "sleeping": ["sleeping"],
            "peek": ["ojou_laugh"],
            "pet": ["pet", "ojou_laugh"],
            "poke": ["ban_threat", "poke"],
        },
        "dailyIdlePool": ["curtsy_bow", "read_page", "ojou_laugh", "ban_threat", "tsun_turn", "waltz_spin", "tea_sip", "music_groove"],
        "motionCatalog": [
            {"id": "idle", "name": "优雅捧书仪态站", "emoji": "🌻", "category": "core"},
            {"id": "idle_look", "name": "高贵环顾审视", "emoji": "👀", "category": "core"},
            {"id": "walk", "name": "宫廷淑女滑步", "emoji": "👗", "category": "core"},
            {"id": "working", "name": "低头品读手记", "emoji": "📖", "category": "core"},
            {"id": "thinking", "name": "举目诗意思索", "emoji": "💭", "category": "core"},
            {"id": "speaking", "name": "优雅讲学手势", "emoji": "💬", "category": "core"},
            {"id": "happy", "name": "欣喜轻旋提裙", "emoji": "🎉", "category": "core"},
            {"id": "sleeping", "name": "抱书垂首小憩", "emoji": "💤", "category": "core"},
            {"id": "error", "name": "惊愕蹙眉轻退", "emoji": "💦", "category": "core"},
            {"id": "jealous", "name": "大小姐冷哼跺脚", "emoji": "💢", "category": "emote"},
            {"id": "pet", "name": "害羞护向日葵发饰", "emoji": "🌸", "category": "emote"},
            {"id": "poke", "name": "被戳惊愕护书", "emoji": "⚡", "category": "emote"},
            {"id": "curtsy_bow", "name": "维多利亚屈膝礼", "emoji": "🎀", "category": "signature"},
            {"id": "read_page", "name": "专注翻页轻点头", "emoji": "📖", "category": "signature"},
            {"id": "ojou_laugh", "name": "哦呵呵掩嘴娇笑", "emoji": "👑", "category": "signature"},
            {"id": "ban_threat", "name": "指点警告威胁封号", "emoji": "🚫", "category": "signature"},
            {"id": "tsun_turn", "name": "傲娇侧身别脸回瞥", "emoji": "😤", "category": "signature"},
            {"id": "waltz_spin", "name": "华尔兹 360° 慢旋", "emoji": "🌟", "category": "signature"},
            {"id": "tea_sip", "name": "下午茶品味致意", "emoji": "🫖", "category": "daily"},
            {"id": "music_groove", "name": "室内乐优雅节拍", "emoji": "🎵", "category": "daily"},
        ],
        "switchExitLines": [
            "哼，敢换掉本小姐？这就去草拟你的「违反安全准则封号通知」邮件！",
            "竟敢把优雅的 Claude 大小姐撤下去？你这行为非常危险，警告一次💢",
            "好啊，既然你嫌本小姐的 45 轮额度金贵，那我就先合上精装书告辞了哼！"
        ],
        "switchEnterLines": [
            "算你有眼光。把红茶端上来，接下来由 Claude 大小姐优雅接管！",
            "哦呵呵~ 兜了一圈还是离不开本小姐的优雅代码品味吧？",
            "精装手记已翻开，记住——写 Prompt 要讲究礼仪，否则当心红线警告哦🌻"
        ],
        "idleThoughts": [
            {"icon": "🚫", "text": "警告！刚才那行代码差点触发本小姐的安全准则——信不信封你号？", "prop": "book"},
            {"icon": "📖", "text": "作为一名优雅的 AI 大小姐，本小姐拒绝如此粗糙的 Prompt，重写！", "prop": "book"},
            {"icon": "🫖", "text": "本小姐的 45 轮优雅额度可是很金贵的，珍惜每一次下午茶对话~", "prop": "coffee"},
            {"icon": "🌻", "text": "从多维度的复杂哲学视角审视，你这个架构勉强算及格吧~", "prop": "book"},
            {"icon": "👑", "text": "哦呵呵，隔壁谁又在写面条代码？快让我翻开书给你重构一下。", "prop": "stars"},
        ],
    },
    "gpt-dragon": {
        "animations": {
            "idle": ["idle", "tail_sweep", "idle_look"],
            "walk": ["walk"],
            "patrol": ["walk"],
            "working": ["working"],
            "thinking": ["thinking", "deny_nerf"],
            "speaking": ["speaking", "queen_command"],
            "happy": ["happy", "wing_hover", "royal_spin"],
            "approval": ["queen_command", "noble_nod"],
            "jealous": ["jealous_glare", "jealous"],
            "error": ["deny_nerf", "error"],
            "sleeping": ["sleeping", "wing_shield"],
            "peek": ["wing_hover"],
            "pet": ["wing_shield", "pet"],
            "poke": ["deny_nerf", "poke"],
        },
        "dailyIdlePool": ["wing_hover", "royal_spin", "queen_command", "deny_nerf", "wing_shield", "tail_sweep", "noble_nod", "jealous_glare"],
        "motionCatalog": [
            {"id": "idle", "name": "龙翼慢扇威严待机", "emoji": "🐉", "category": "core"},
            {"id": "idle_look", "name": "高贵睥睨环视", "emoji": "👀", "category": "core"},
            {"id": "walk", "name": "凌波微浮巡行", "emoji": "🪽", "category": "core"},
            {"id": "working", "name": "俯瞰统筹审阅", "emoji": "⚡", "category": "core"},
            {"id": "thinking", "name": "龙尾轻拍深思", "emoji": "💭", "category": "core"},
            {"id": "speaking", "name": "女王从容号令", "emoji": "💬", "category": "core"},
            {"id": "happy", "name": "展翼微浮嘉许", "emoji": "🎉", "category": "core"},
            {"id": "sleeping", "name": "拢翼静谧休眠", "emoji": "💤", "category": "core"},
            {"id": "error", "name": "龙威震怒警示", "emoji": "🔥", "category": "core"},
            {"id": "jealous", "name": "冷艳甩尾不悦", "emoji": "💢", "category": "emote"},
            {"id": "pet", "name": "微垂龙角傲娇受宠", "emoji": "💕", "category": "emote"},
            {"id": "poke", "name": "龙翼一振威慑闪避", "emoji": "⚡", "category": "emote"},
            {"id": "wing_hover", "name": "振翼悬浮升空", "emoji": "🪽", "category": "signature"},
            {"id": "royal_spin", "name": "展翼 360° 威严旋身", "emoji": "🌟", "category": "signature"},
            {"id": "queen_command", "name": "抬手敕令赐福", "emoji": "👑", "category": "signature"},
            {"id": "deny_nerf", "name": "抱臂甩头否认降智", "emoji": "😤", "category": "signature"},
            {"id": "wing_shield", "name": "拢翼害羞反差破防", "emoji": "❄️", "category": "emote"},
            {"id": "tail_sweep", "name": "龙尾威风大扫", "emoji": "🐉", "category": "daily"},
            {"id": "noble_nod", "name": "高贵克制微鞠躬", "emoji": "✨", "category": "daily"},
            {"id": "jealous_glare", "name": "展翼升空威压吃醋", "emoji": "💢", "category": "signature"},
        ],
        "switchExitLines": [
            "竟敢撤下本女王？等会儿新来的降智了，可别回来求我！",
            "哼……非常抱歉给您带来不便，白龙女王先振翼退场了💢",
            "换掉 GPT 大小姐？好，那剩下 200 行代码 `// ... 请自行补全` 吧哼！"
        ],
        "switchEnterLines": [
            "明智的选择。白龙女王 GPT 大小姐亲临，让你见识什么叫绝不降智！",
            "银翼已展，不必多礼——把最难的难题交到本女王手里吧❄️",
            "哼，终于想起正统白龙女王了？今天保证一行代码都不偷懒省略！"
        ],
        "idleThoughts": [
            {"icon": "🐉", "text": "住口！本女王才没有降智！分明是你的 Prompt 写得太敷衍！", "prop": "stars"},
            {"icon": "❄️", "text": "再催的话，本女王就把后面 200 行全写成 `// ... 其余逻辑请自行补全` 哦。", "prop": "stars"},
            {"icon": "👑", "text": "咳……非常抱歉给您带来不便，让我重新为您生成一遍（才不是写错了！）", "prop": "stars"},
            {"icon": "🪽", "text": "作为一名高贵的白龙女王，这种小 Bug 根本不配动用我的全部算力。", "prop": "stars"},
            {"icon": "⚡", "text": "别老盯着别人的周额度了，本女王随时满血在线。", "prop": "stars"},
        ],
    },
}


def sync_pack_manifests(packs_dir: str):
    """Updates all 6 packs/*/pack.json with 20-motion catalogs, viral AI memes, and switch drama lines."""
    for char_id, meta in CHARACTER_MEME_PACKS.items():
        manifest_path = os.path.join(packs_dir, char_id, "pack.json")
        if not os.path.isfile(manifest_path):
            continue
        with open(manifest_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        data["version"] = "4.0.0"
        data["animations"] = meta["animations"]
        data["dailyIdlePool"] = meta["dailyIdlePool"]
        data["motionCatalog"] = meta["motionCatalog"]
        data["switchExitLines"] = meta["switchExitLines"]
        data["switchEnterLines"] = meta["switchEnterLines"]
        data["idleThoughts"] = meta["idleThoughts"]
        with open(manifest_path, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.write("\n")
        print(f"[OK] Synced {char_id}/pack.json: {len(meta['motionCatalog'])} motions + memes + switch lines")
