#!/usr/bin/env python3
"""
Activates all 6 authentic 1:1 local 3D rigged character GLB models & 12-state 3D animations
in packs/<id>/pack.json, removing legacy generic VRoid avatar.vrm substitutes.
"""
import json
import os

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PACKS_DIR = os.path.join(REPO_ROOT, "packs")

PACK_3D_CONFIGS = {
    "dafeiyu": {
        "framing": {"scale": 0.96, "offsetY": 0.0},
        "companionProp": "model/prop_rice_cooker.glb",
        "companionPropConfig": {
            "heightRatio": 0.43,
            "x": 0.24,
            "y": 0.0,
            "z": 0.42,
            "rotationY": -0.20,
            "steam": True,
        },
        "accessories": [],
    },
    "doujie-heisi": {
        "framing": {"scale": 1.0, "offsetY": 0.0},
        "accessories": [],
    },
    "claude-ojou": {
        "framing": {"scale": 1.0, "offsetY": 0.0},
        "accessories": [],
    },
    "gpt-dragon": {
        "framing": {"scale": 0.98, "offsetY": 0.0},
        "accessories": [],
    },
    "doubao-hanpi": {
        "framing": {"scale": 1.0, "offsetY": 0.0},
        "accessories": [],
    },
    "gemini-chan": {
        "framing": {"scale": 1.0, "offsetY": 0.0},
        "accessories": ["starlight"],
    },
}


def main():
    activated = []
    for pack_id, cfg in PACK_3D_CONFIGS.items():
        pack_dir = os.path.join(PACKS_DIR, pack_id)
        manifest_path = os.path.join(pack_dir, "pack.json")
        model_rel = "model/avatar.glb"
        if not os.path.exists(os.path.join(pack_dir, model_rel)):
            print(f"[SKIP] {pack_id}: missing {model_rel}")
            continue

        with open(manifest_path, "r", encoding="utf-8") as f:
            manifest = json.load(f)

        manifest["version"] = "3.0.0"
        manifest["engine"] = "vrm"
        manifest["model"] = model_rel
        manifest["modelUrl"] = model_rel
        manifest.pop("textureSource", None)

        if cfg.get("companionProp") and os.path.exists(os.path.join(pack_dir, cfg["companionProp"])):
            manifest["companionProp"] = cfg["companionProp"]
            if cfg.get("companionPropConfig"):
                manifest["companionPropConfig"] = cfg["companionPropConfig"]
        else:
            manifest.pop("companionProp", None)
            manifest.pop("companionPropConfig", None)

        manifest["framing"] = cfg["framing"]
        cust = manifest.get("customization") or {}
        cust["accessories"] = cfg["accessories"]
        cust["proportionPreset"] = "standard"
        manifest["customization"] = cust

        # Map all 12 embedded 3D skeletal AnimationClips inside avatar.glb
        manifest["animations"] = {
            "idle": ["idle", "idle_look"],
            "walk": ["walk"],
            "patrol": ["walk"],
            "working": ["working"],
            "thinking": ["thinking"],
            "speaking": ["speaking"],
            "happy": ["happy"],
            "approval": ["poke", "idle_look"],
            "jealous": ["jealous"],
            "error": ["error"],
            "sleeping": ["sleeping"],
            "peek": ["idle_look"],
            "pet": ["pet"],
            "poke": ["poke"],
        }

        with open(manifest_path, "w", encoding="utf-8") as f:
            json.dump(manifest, f, ensure_ascii=False, indent=2)
            f.write("\n")

        old_vrm = os.path.join(pack_dir, "model", "avatar.vrm")
        if os.path.exists(old_vrm):
            os.remove(old_vrm)
            print(f"[CLEAN] Deleted old generic VRoid substitute: {old_vrm}")

        activated.append(pack_id)
        print(f"[OK] Activated 1:1 3D GLB pack: {pack_id}")

    print(f"Activated {len(activated)}/6 packs: {activated}")


if __name__ == "__main__":
    main()
