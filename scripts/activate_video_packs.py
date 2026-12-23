#!/usr/bin/env python3
"""
Activates cinema-grade Stacked-Alpha Video packs in packs/<id>/pack.json
using scripts/video_choreography_catalog.json and any processed MP4s found
under packs/<id>/videos/*.mp4.

Only switches a character pack to engine="video" when it actually has processed
video files ready (leaving others safely on their existing engine until ready).
"""
import argparse
import copy
import json
import os

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PACKS_DIR = os.path.join(REPO_ROOT, "packs")
CATALOG_PATH = os.path.join(REPO_ROOT, "scripts", "video_choreography_catalog.json")
LOCAL_CATALOG_PATH = os.path.join(REPO_ROOT, "scripts", "video_choreography_catalog.local.json")


def sync_pack(char_id: str, catalog_entry: dict, dry_run: bool = False) -> int:
    pack_dir = os.path.join(PACKS_DIR, char_id)
    videos_dir = os.path.join(pack_dir, "videos")
    manifest_path = os.path.join(pack_dir, "pack.json")
    if not os.path.isdir(videos_dir) or not os.path.exists(manifest_path):
        return 0

    mp4s = sorted([f for f in os.listdir(videos_dir) if f.lower().endswith(".mp4")])
    if not mp4s:
        return 0

    videos_map = {}
    for fn in mp4s:
        clip_id = os.path.splitext(fn)[0]
        videos_map[clip_id] = f"videos/{fn}"

    with open(manifest_path, "r", encoding="utf-8") as f:
        manifest = json.load(f)

    manifest["engine"] = "video"
    manifest["version"] = "5.0.0"
    manifest["videos"] = videos_map

    # Build filtered motionCatalog showing every ready video clip (preserving catalog order!)
    clips_by_id = {c["id"]: c for c in catalog_entry.get("clips", [])}
    motion_catalog = []
    for c in catalog_entry.get("clips", []):
        cid = c["id"]
        if cid in videos_map:
            motion_catalog.append({
                "id": cid,
                "name": c["name"],
                "emoji": c.get("emoji", "🎬"),
                "category": c.get("category", "signature"),
                "memeLine": c.get("memeLine", ""),
            })
    # Also include any custom extra mp4s not yet in catalog
    for cid in videos_map:
        if cid not in clips_by_id:
            motion_catalog.append({
                "id": cid,
                "name": cid,
                "emoji": "🎬",
                "category": "signature",
            })

    manifest["motionCatalog"] = motion_catalog

    # State mapping filtered to available videos (always falling back gracefully to idle or first clip)
    fallback_clip = "idle" if "idle" in videos_map else next(iter(videos_map.keys()))
    raw_state_map = catalog_entry.get("stateMapping", {})
    animations = {}
    for st, cands in raw_state_map.items():
        avail = [c for c in cands if c in videos_map]
        animations[st] = avail if avail else [fallback_clip]
    manifest["animations"] = animations

    raw_pool = catalog_entry.get("dailyIdlePool", [])
    avail_pool = [c for c in raw_pool if c in videos_map]
    if not avail_pool:
        avail_pool = [c for c in videos_map.keys() if c != "idle"] or [fallback_clip]
    manifest["dailyIdlePool"] = avail_pool

    # Merge stageFx from catalog for ready clips while preserving existing manual tweaks in pack.json
    raw_stage_fx = catalog_entry.get("stageFx")
    if isinstance(raw_stage_fx, dict):
        existing_stage_fx = manifest.get("stageFx")
        existing_stage_fx = existing_stage_fx if isinstance(existing_stage_fx, dict) else {}
        merged_stage_fx = {}
        for cid, cfg in raw_stage_fx.items():
            if cid in videos_map and isinstance(cfg, dict):
                merged_stage_fx[cid] = copy.deepcopy(cfg)
        for cid, cfg in existing_stage_fx.items():
            if cid in videos_map and isinstance(cfg, dict):
                merged_stage_fx[cid] = copy.deepcopy(cfg)
        if merged_stage_fx:
            manifest["stageFx"] = merged_stage_fx

    # Merge clipSpeeds from catalog for ready clips while preserving existing manual tweaks in pack.json
    # (never touches existing clipAlign)
    raw_clip_speeds = catalog_entry.get("clipSpeeds")
    if isinstance(raw_clip_speeds, dict):
        existing_speeds = manifest.get("clipSpeeds")
        existing_speeds = existing_speeds if isinstance(existing_speeds, dict) else {}
        merged_speeds = {}
        for cid, spd in raw_clip_speeds.items():
            if cid in videos_map and isinstance(spd, (int, float)):
                merged_speeds[cid] = spd
        for cid, spd in existing_speeds.items():
            if cid in videos_map and isinstance(spd, (int, float)):
                merged_speeds[cid] = spd
        if merged_speeds:
            manifest["clipSpeeds"] = merged_speeds

    if not dry_run:
        with open(manifest_path, "w", encoding="utf-8") as f:
            json.dump(manifest, f, ensure_ascii=False, indent=2)
            f.write("\n")

    fx_count = len(manifest["stageFx"]) if isinstance(manifest.get("stageFx"), dict) else 0
    spd_count = len(manifest["clipSpeeds"]) if isinstance(manifest.get("clipSpeeds"), dict) else 0
    print(
        f"[OK] {char_id}: activated engine='video' with {len(videos_map)} clips "
        f"(stageFx={fx_count}, clipSpeeds={spd_count}): {list(videos_map.keys())}"
    )
    return len(videos_map)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--chars", nargs="*", help="Optional subset of character IDs")
    p.add_argument("--dry-run", action="store_true")
    args = p.parse_args()

    with open(CATALOG_PATH, "r", encoding="utf-8") as f:
        catalog = json.load(f)
    if os.path.isfile(LOCAL_CATALOG_PATH):
        with open(LOCAL_CATALOG_PATH, "r", encoding="utf-8") as f:
            local_catalog = json.load(f)
        local_chars = local_catalog.get("characters")
        if isinstance(local_chars, dict):
            catalog.setdefault("characters", {}).update(local_chars)

    chars = args.chars or list(catalog["characters"].keys())
    total = 0
    for cid in chars:
        entry = catalog["characters"].get(cid)
        if not entry:
            continue
        total += sync_pack(cid, entry, dry_run=args.dry_run)
    print(f"Total active video clips synced: {total}")


if __name__ == "__main__":
    main()
