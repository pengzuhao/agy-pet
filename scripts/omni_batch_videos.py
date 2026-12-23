#!/usr/bin/env python3
# /// script
# requires-python = ">=3.10"
# dependencies = [
#   "google-genai>=2.30.1",
# ]
# ///
"""
Official Gemini API (`gemini-omni-1.2-flash`) resumable parallel batch video generator for AGY-Pet.

Features:
  - Loads both `scripts/video_choreography_catalog.json` and `scripts/video_choreography_catalog.local.json`.
  - Uses the official `google-genai` Interactions API (`gemini-omni-1.2-flash`) + Files API.
  - Deduplicates Files API anchor uploads across clips (uploads each unique anchor image once per run).
  - Binds the anchor image as both starting and final frame using natural language (zero deprecated tags)
    with single-unbroken-shot enforcement.
  - Resumable: skips clips whose `packs/<char>/video_raw/<clip>.mp4` already exists and is > 200 KB.
  - Optional `--postprocess` automatically invokes `scripts/process_greenscreen_video.py --matte chroma|vision`
    into `packs/<char>/videos/<clip>.mp4` based on each clip's `matte` metadata.

Usage:
  python3 scripts/omni_batch_videos.py --dry-run --chars openclaw-lobster capy-monk retro-mac-bot
  export GEMINI_API_KEY="..."
  python3 scripts/omni_batch_videos.py --chars openclaw-lobster --clips lobster_idle --postprocess
  python3 scripts/omni_batch_videos.py --chars openclaw-lobster capy-monk --concurrency 3 --postprocess
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import json
import mimetypes
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(line_buffering=True)

ROOT = Path(__file__).resolve().parent.parent
CATALOG_PATH = ROOT / "scripts" / "video_choreography_catalog.json"
LOCAL_CATALOG_PATH = ROOT / "scripts" / "video_choreography_catalog.local.json"
ANCHOR_DIR = ROOT / "packs" / "_flow_b64"
POSTPROCESS_SCRIPT = ROOT / "scripts" / "process_greenscreen_video.py"
VENV_PYTHON = ROOT / "voice-engine" / ".venv" / "bin" / "python3"

DEFAULT_MODEL = "gemini-omni-1.2-flash"
MIN_RAW_BYTES = 200_000
MIN_DURATION_SECONDS = 3
MAX_DUAL_FRAME_DURATION_SECONDS = 10
VALID_RESOLUTIONS = ("360p", "720p", "1080p", "4k")
VALID_ASPECT_RATIOS = ("9:16", "16:9")

SINGLE_SHOT_LOOP_PREFIX = (
    "In a single unbroken continuous shot with zero scene cuts. "
    "Use this image as both the starting frame and the final frame."
)
LEGACY_TAG_RE = re.compile(
    r"</?(?:FIRST_FRAME|LAST_FRAME|IMAGE_REF_\d+|VIDEO_REF_\d+)>|\[#\s*Sources[^\]]*\]",
    re.IGNORECASE,
)


DEFAULT_ENV_FILE = Path.home() / ".config" / "agy-pet" / "gemini.env"
_LOADED_SECRET_KEY: str = ""


def _parse_env_file_for_key(env_path: Path) -> str:
    """Silently parses KEY=VAL lines from env_path for GEMINI_API_KEY or GOOGLE_API_KEY."""
    if not env_path.is_file():
        return ""
    found: dict[str, str] = {}
    try:
        for raw_line in env_path.read_text(encoding="utf-8").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[len("export "):].strip()
            if "=" not in line:
                continue
            k, v = line.split("=", 1)
            k = k.strip()
            v = v.strip()
            if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
                v = v[1:-1].strip()
            if k in ("GEMINI_API_KEY", "GOOGLE_API_KEY") and v:
                found[k] = v
    except OSError:
        return ""
    return found.get("GEMINI_API_KEY") or found.get("GOOGLE_API_KEY") or ""


def get_api_key() -> str:
    """Retrieves API key in priority order: GEMINI_API_KEY -> GOOGLE_API_KEY -> ~/.config/agy-pet/gemini.env."""
    global _LOADED_SECRET_KEY
    key = (os.environ.get("GEMINI_API_KEY") or os.environ.get("GOOGLE_API_KEY") or "").strip()
    if not key:
        env_override = os.environ.get("AGY_GEMINI_ENV")
        env_path = Path(env_override).expanduser() if env_override is not None else DEFAULT_ENV_FILE
        key = _parse_env_file_for_key(env_path)
    if key:
        _LOADED_SECRET_KEY = key
    return key


def strip_query_params(url: str) -> str:
    if not url:
        return ""
    parsed = urllib.parse.urlparse(url)
    return urllib.parse.urlunparse(parsed._replace(query=""))


def normalize_file_uri(uri: str | None) -> str | None:
    if not uri:
        return None
    match = re.search(r"files/([a-zA-Z0-9_-]+)", uri)
    if match:
        return f"https://generativelanguage.googleapis.com/files/{match.group(1)}"
    return strip_query_params(uri)


def sanitize_error(err: object) -> str:
    """Redacts API keys, OAuth tokens, sensitive query params, internal URLs, and raw response bodies."""
    if err is None:
        return ""

    # Prefer structured code + status + message if this looks like a google-genai APIError
    code = getattr(err, "code", None)
    status = getattr(err, "status", None)
    message = getattr(err, "message", None)
    details = getattr(err, "details", None)
    if code is not None or status is not None:
        parts = []
        if code:
            parts.append(str(code))
        if status:
            parts.append(f"({status})")
        if message:
            parts.append(f": {message}")
        elif details:
            parts.append(f": {details}")
        err_str = " ".join(parts) if parts else str(err)
    else:
        err_str = str(err)

    for val in (
        (os.environ.get("GEMINI_API_KEY") or "").strip(),
        (os.environ.get("GOOGLE_API_KEY") or "").strip(),
        _LOADED_SECRET_KEY,
    ):
        if val and len(val) >= 8:
            err_str = err_str.replace(val, "[REDACTED_KEY]")

    err_str = re.sub(r"AIza[0-9A-Za-z_\-]{30,}", "[REDACTED_KEY]", err_str)
    err_str = re.sub(r"AQ\.[0-9A-Za-z_\-]{20,}", "[REDACTED_KEY]", err_str)
    err_str = re.sub(r"ya29\.[0-9A-Za-z_\-]+", "[REDACTED_TOKEN]", err_str)
    err_str = re.sub(r"Bearer\s+[A-Za-z0-9_\-\.]+", "Bearer [REDACTED_TOKEN]", err_str, flags=re.IGNORECASE)
    err_str = re.sub(
        r"([?&](?:key|api_key|apiKey|access_token|auth|signature)=)[^&\s\"'<>()]+",
        r"\1[REDACTED]",
        err_str,
    )
    err_str = re.sub(r"https?://[a-zA-Z0-9.\-_]*\.corp\.goog[^\s\"'<>)]*", "[INTERNAL_HOST]", err_str)
    err_str = re.sub(r"https?://[a-zA-Z0-9.\-_]*\.sandbox\.googleapis\.com[^\s\"'<>)]*", "[SANDBOX_ENDPOINT]", err_str)
    err_str = re.sub(
        r"https?://(?:generativelanguage|aiplatform)\.googleapis\.com/v[0-9a-z_]+/",
        "[API_ENDPOINT]/",
        err_str,
    )
    err_str = re.sub(r"\bbody\s*=.*\Z", "body=[REDACTED_BODY]", err_str, flags=re.IGNORECASE | re.DOTALL)

    if "<html" in err_str.lower() or "<!doctype" in err_str.lower() or "<body" in err_str.lower():
        title_match = re.search(r"<title>(.*?)</title>", err_str, re.IGNORECASE)
        if title_match:
            err_str = f"HTTP Error Response: {title_match.group(1).strip()}"
        else:
            err_str = re.sub(r"<[^>]+>", " ", err_str)

    err_str = re.sub(r"\s+", " ", err_str).strip()
    if len(err_str) > 500:
        err_str = err_str[:497] + "..."
    return err_str


def detect_mime_type(file_path: Path) -> str:
    ext = file_path.suffix.lower()
    mime_map = {
        ".png": "image/png",
        ".jpg": "image/jpeg",
        ".jpeg": "image/jpeg",
        ".webp": "image/webp",
    }
    if ext in mime_map:
        return mime_map[ext]
    guessed, _ = mimetypes.guess_type(str(file_path))
    return guessed or "application/octet-stream"


def load_catalog() -> dict:
    cat = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
    if LOCAL_CATALOG_PATH.is_file():
        local_cat = json.loads(LOCAL_CATALOG_PATH.read_text(encoding="utf-8"))
        local_chars = local_cat.get("characters")
        if isinstance(local_chars, dict):
            cat.setdefault("characters", {}).update(local_chars)
    return cat


def resolve_anchor_path(cid: str, clip: dict) -> Path:
    raw_anchor = str(clip.get("anchor") or "").strip()
    if raw_anchor:
        b64_candidate = ANCHOR_DIR / Path(raw_anchor).name
        if b64_candidate.is_file():
            return b64_candidate
        direct_candidate = Path(raw_anchor)
        if not direct_candidate.is_absolute():
            direct_candidate = ROOT / raw_anchor
        if direct_candidate.is_file():
            return direct_candidate
        return b64_candidate

    for ext in (".jpg", ".png", ".jpeg"):
        cand = ANCHOR_DIR / f"{cid}{ext}"
        if cand.is_file():
            return cand
    return ANCHOR_DIR / f"{cid}.jpg"


def build_omni_prompt(veo_prompt: str) -> str:
    cleaned = LEGACY_TAG_RE.sub("", veo_prompt or "").strip()
    cleaned = re.sub(r"\s{2,}", " ", cleaned)
    lower = cleaned.lower()
    if "single unbroken continuous shot" in lower and "both the starting frame and the final frame" in lower:
        return cleaned
    return f"{SINGLE_SHOT_LOOP_PREFIX} {cleaned}".strip()


def build_jobs(
    chars: list[str] | None = None,
    clips: list[str] | None = None,
    force: bool = False,
) -> tuple[list[dict], list[dict]]:
    """Returns (all_selected_jobs, missing_unknown_warnings_or_skipped_done)."""
    cat = load_catalog()
    all_chars = cat.get("characters", {})

    if chars:
        unknown_chars = [c for c in chars if c not in all_chars]
        if unknown_chars:
            raise ValueError(f"Unknown character ID(s): {', '.join(unknown_chars)}")
        target_chars = chars
    else:
        target_chars = list(all_chars.keys())

    clip_filter = set(clips) if clips else None
    matched_clips: set[str] = set()
    jobs: list[dict] = []

    for cid in target_chars:
        cinfo = all_chars[cid]
        stage_fx_map = cinfo.get("stageFx") if isinstance(cinfo.get("stageFx"), dict) else {}
        for clip in cinfo.get("clips", []):
            mid = clip["id"]
            if clip_filter is not None and mid not in clip_filter:
                continue
            matched_clips.add(mid)

            raw_path = ROOT / "packs" / cid / "video_raw" / f"{mid}.mp4"
            out_path = ROOT / "packs" / cid / "videos" / f"{mid}.mp4"
            anchor_path = resolve_anchor_path(cid, clip)
            matte = clip.get("matte") or "chroma"
            backdrop = clip.get("backdropColor") or "#00FF00"
            already_raw = raw_path.is_file() and raw_path.stat().st_size > MIN_RAW_BYTES
            skip_gen = already_raw and not force

            jobs.append(
                {
                    "char": cid,
                    "clip": mid,
                    "name": clip.get("name", mid),
                    "priority": clip.get("priority", 1),
                    "matte": matte,
                    "backdropColor": backdrop,
                    "needsEndAnchor": bool(clip.get("needsEndAnchor", False)),
                    "stageFx": stage_fx_map.get(mid),
                    "anchorPath": anchor_path,
                    "anchorExists": anchor_path.is_file(),
                    "rawPath": raw_path,
                    "outPath": out_path,
                    "alreadyRaw": already_raw,
                    "skipGen": skip_gen,
                    "prompt": build_omni_prompt(clip.get("veoPrompt", "")),
                    "rawPromptLen": len((clip.get("veoPrompt") or "").strip()),
                }
            )

    if clip_filter is not None:
        unmatched = sorted(clip_filter - matched_clips)
        if unmatched:
            raise ValueError(f"Unknown clip ID(s) in selected chars: {', '.join(unmatched)}")

    return jobs, [j for j in jobs if j["skipGen"]]


class AnchorUploadCache:
    """Thread-safe per-run Files API cache so each unique anchor image is uploaded only once."""

    def __init__(self, api_key: str, genai_mod, types_mod, errors_mod):
        self._api_key = api_key
        self._genai = genai_mod
        self._types = types_mod
        self._errors = errors_mod
        self._lock = threading.Lock()
        self._per_path_locks: dict[Path, threading.Lock] = {}
        self._cache: dict[Path, tuple[str, str]] = {}

    def get_or_upload(self, anchor_path: Path) -> tuple[str, str]:
        resolved = anchor_path.resolve()
        with self._lock:
            if resolved in self._cache:
                return self._cache[resolved]
            plock = self._per_path_locks.setdefault(resolved, threading.Lock())

        with plock:
            with self._lock:
                if resolved in self._cache:
                    return self._cache[resolved]

            uri, mime = self._upload_and_wait(resolved)
            with self._lock:
                self._cache[resolved] = (uri, mime)
            return uri, mime

    def _upload_and_wait(self, path: Path) -> tuple[str, str]:
        if not path.is_file():
            raise FileNotFoundError(f"Anchor image not found: {path}")

        mime_type = detect_mime_type(path)
        upload_client = self._genai.Client(
            api_key=self._api_key,
            http_options=self._types.HttpOptions(timeout=300 * 1000),
        )
        print(f"[upload] Uploading anchor '{path.name}' ({path.stat().st_size} bytes, {mime_type})...")
        try:
            config = self._types.UploadFileConfig(
                display_name=path.name,
                mime_type=mime_type,
            )
            file_obj = upload_client.files.upload(file=str(path), config=config)
        except Exception as e:
            raise RuntimeError(f"Files API upload failed for '{path.name}': {sanitize_error(e)}")

        file_name = getattr(file_obj, "name", None)
        state = getattr(file_obj, "state", None)
        state_str = state.name if hasattr(state, "name") else str(state)
        if state_str != "ACTIVE" and file_name:
            file_obj = self._wait_for_active(file_name)

        uri = normalize_file_uri(getattr(file_obj, "uri", None))
        returned_mime = getattr(file_obj, "mime_type", None) or mime_type
        if not uri:
            raise RuntimeError(f"Files API returned empty URI for '{path.name}'.")
        print(f"[upload] Ready '{path.name}' -> {strip_query_params(uri)}")
        return uri, returned_mime

    def _wait_for_active(
        self,
        file_name: str,
        poll_interval: float = 2.0,
        max_attempts: int = 60,
        backoff_factor: float = 1.2,
        max_interval: float = 15.0,
        max_timeout: float = 300.0,
    ):
        poll_client = self._genai.Client(
            api_key=self._api_key,
            http_options=self._types.HttpOptions(timeout=30 * 1000),
        )
        start = time.time()
        interval = poll_interval
        consecutive_errors = 0

        for _ in range(max_attempts):
            if time.time() - start > max_timeout:
                raise TimeoutError(f"Timed out waiting for uploaded file '{file_name}' to become ACTIVE.")
            try:
                file_obj = poll_client.files.get(name=file_name)
                consecutive_errors = 0
            except Exception as e:
                consecutive_errors += 1
                if consecutive_errors >= 5:
                    raise RuntimeError(f"Repeated Files API status errors for '{file_name}': {sanitize_error(e)}")
                time.sleep(interval)
                interval = min(interval * backoff_factor, max_interval)
                continue

            state = getattr(file_obj, "state", None)
            state_str = state.name if hasattr(state, "name") else str(state)
            if state == self._types.FileState.ACTIVE or state_str == "ACTIVE":
                return file_obj
            if state == self._types.FileState.FAILED or state_str == "FAILED":
                err_details = getattr(file_obj, "error", None)
                msg = f"Uploaded file '{file_name}' entered FAILED state"
                if err_details:
                    msg += f": {sanitize_error(err_details)}"
                raise RuntimeError(msg)

            time.sleep(interval)
            interval = min(interval * backoff_factor, max_interval)

        raise RuntimeError(f"Uploaded file '{file_name}' did not become ACTIVE within {max_attempts} polls.")


def postprocess_clip(job: dict) -> tuple[bool, str]:
    raw_path: Path = job["rawPath"]
    out_path: Path = job["outPath"]
    matte: str = job["matte"]
    if not raw_path.is_file() or raw_path.stat().st_size <= MIN_RAW_BYTES:
        return False, f"Raw video missing or too small: {raw_path}"

    py_bin = str(VENV_PYTHON) if VENV_PYTHON.is_file() else sys.executable
    out_path.parent.mkdir(parents=True, exist_ok=True)
    cmd = [py_bin, str(POSTPROCESS_SCRIPT), str(raw_path), str(out_path), "--matte", matte]
    proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    if proc.returncode != 0:
        err = sanitize_error((proc.stderr or proc.stdout or "").strip())
        return False, f"process_greenscreen_video.py failed (rc={proc.returncode}): {err}"
    return True, str(out_path)


def generate_one_clip(
    job: dict,
    anchor_cache: AnchorUploadCache,
    api_key: str,
    genai_mod,
    types_mod,
    model: str,
    aspect_ratio: str,
    duration: int,
    resolution: str,
    timeout: int,
    retries: int,
    do_postprocess: bool,
) -> dict:
    cid = job["char"]
    mid = job["clip"]
    tag = f"{cid}/{mid}"

    if job["skipGen"]:
        result = {"tag": tag, "status": "SKIPPED", "rawPath": str(job["rawPath"]), "postprocessed": False}
        if do_postprocess and not job["outPath"].is_file():
            ok, msg = postprocess_clip(job)
            if ok:
                result["postprocessed"] = True
                result["outPath"] = msg
                print(f"[post] {tag} ({job['matte']}) -> {msg}")
            else:
                result["status"] = "FAILED"
                result["error"] = msg
                print(f"[post] FAILED {tag}: {msg}", file=sys.stderr)
        return result

    if not job["anchorExists"]:
        return {"tag": tag, "status": "FAILED", "error": f"Missing anchor file: {job['anchorPath']}"}

    if not job["prompt"]:
        return {"tag": tag, "status": "FAILED", "error": "Empty veoPrompt in catalog"}

    last_error = ""
    for attempt in range(1, retries + 2):
        try:
            anchor_uri, anchor_mime = anchor_cache.get_or_upload(job["anchorPath"])
            input_parts = [
                {"type": "image", "uri": anchor_uri, "mime_type": anchor_mime},
                {"type": "image", "uri": anchor_uri, "mime_type": anchor_mime},
                {"type": "text", "text": job["prompt"]},
            ]
            video_config = {
                "type": "video",
                "delivery": "uri",
                "aspect_ratio": aspect_ratio,
                "duration": f"{duration}s",
                "resolution": resolution,
            }

            print(
                f"[gen] ({attempt}/{retries + 1}) {tag} | matte={job['matte']} "
                f"| anchor={job['anchorPath'].name} | {aspect_ratio} {resolution} {duration}s"
            )
            client = genai_mod.Client(
                api_key=api_key,
                http_options=types_mod.HttpOptions(timeout=timeout * 1000),
            )
            interaction = client.interactions.create(
                model=model,
                input=input_parts,
                response_format=video_config,
            )

            output_video = getattr(interaction, "output_video", None)
            if not output_video or not getattr(output_video, "uri", None):
                raise RuntimeError("No output_video URI returned by Gemini Omni API.")

            download_target = getattr(output_video, "uri", output_video)
            video_bytes = client.files.download(file=download_target)
            if not video_bytes or len(video_bytes) <= MIN_RAW_BYTES or video_bytes[4:8] != b"ftyp":
                raise RuntimeError(
                    f"Downloaded payload invalid or too small ({len(video_bytes) if video_bytes else 0} bytes)."
                )

            raw_path: Path = job["rawPath"]
            raw_path.parent.mkdir(parents=True, exist_ok=True)
            tmp_path: Path | None = None
            try:
                with tempfile.NamedTemporaryFile(
                    dir=raw_path.parent, prefix=f".{mid}.", suffix=".tmp", delete=False
                ) as tf:
                    tmp_path = Path(tf.name)
                    tf.write(video_bytes)
                os.replace(tmp_path, raw_path)
                tmp_path = None
            finally:
                if tmp_path is not None:
                    tmp_path.unlink(missing_ok=True)

            print(f"[ok] {tag} -> {raw_path} ({len(video_bytes) / 1024:.1f} KB)")

            post_ok = False
            out_msg = ""
            if do_postprocess:
                ok, msg = postprocess_clip(job)
                if not ok:
                    return {
                        "tag": tag,
                        "status": "FAILED",
                        "rawPath": str(raw_path),
                        "error": msg,
                    }
                post_ok = True
                out_msg = msg
                print(f"[post] {tag} ({job['matte']}) -> {out_msg}")

            return {
                "tag": tag,
                "status": "SUCCESS",
                "rawPath": str(raw_path),
                "outPath": out_msg,
                "postprocessed": post_ok,
                "bytes": len(video_bytes),
            }
        except Exception as e:
            last_error = sanitize_error(e)
            print(f"[warn] {tag} attempt {attempt}/{retries + 1} failed: {last_error}", file=sys.stderr)
            if attempt <= retries:
                backoff = min(30, 4 * attempt)
                time.sleep(backoff)

    return {"tag": tag, "status": "FAILED", "error": last_error}


def validate_duration(value: str) -> int:
    clean = str(value).strip().lower().rstrip("s")
    try:
        ival = int(clean)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(f"Invalid duration '{value}': must be an integer (3-10).") from exc
    if ival < MIN_DURATION_SECONDS or ival > MAX_DUAL_FRAME_DURATION_SECONDS:
        raise argparse.ArgumentTypeError(
            f"Duration must be between {MIN_DURATION_SECONDS} and {MAX_DUAL_FRAME_DURATION_SECONDS} seconds "
            f"for first+last frame seamless loop generation (got {ival})."
        )
    return ival


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description="Resumable parallel Gemini Omni 1.2 Flash batch video producer for AGY-Pet."
    )
    p.add_argument("--chars", nargs="*", help="Subset of character IDs to process (default: all in catalogs)")
    p.add_argument("--clips", nargs="*", help="Optional subset of clip IDs (e.g. --clips lobster_idle)")
    p.add_argument("--concurrency", type=int, default=3, help="Concurrent generation workers (default: 3)")
    p.add_argument(
        "--duration",
        type=validate_duration,
        default=6,
        help="Clip duration in seconds (3-10 for first+last frame loop, default: 6)",
    )
    p.add_argument(
        "--resolution",
        choices=VALID_RESOLUTIONS,
        default="720p",
        help="Output video resolution (default: 720p)",
    )
    p.add_argument(
        "--aspect-ratio",
        choices=VALID_ASPECT_RATIOS,
        default="9:16",
        help="Output aspect ratio (default: 9:16)",
    )
    p.add_argument("--model", default=DEFAULT_MODEL, help=f"Gemini Omni model ID (default: {DEFAULT_MODEL})")
    p.add_argument("--timeout", type=int, default=600, help="Per-request HTTP timeout in seconds (default: 600)")
    p.add_argument("--retries", type=int, default=2, help="Retries per failed clip (default: 2)")
    p.add_argument("--force", action="store_true", help="Regenerate even if video_raw/<clip>.mp4 already exists")
    p.add_argument(
        "--postprocess",
        action="store_true",
        help="After download, automatically run scripts/process_greenscreen_video.py --matte chroma|vision",
    )
    p.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate catalog, prompts, matte flags, and anchor files without calling the API (no API key needed)",
    )
    return p.parse_args(argv)


def print_dry_run_report(jobs: list[dict], args: argparse.Namespace) -> int:
    total = len(jobs)
    done_cnt = sum(1 for j in jobs if j["skipGen"])
    pending_cnt = total - done_cnt
    vision_cnt = sum(1 for j in jobs if j["matte"] == "vision")
    chroma_cnt = sum(1 for j in jobs if j["matte"] != "vision")
    missing_anchors = [j for j in jobs if not j["anchorExists"]]
    empty_prompts = [j for j in jobs if j["rawPromptLen"] == 0]
    unique_anchors = sorted({j["anchorPath"] for j in jobs if not j["skipGen"]})

    print("=" * 92)
    print(
        f"OMNI BATCH DRY-RUN | model={args.model} | {args.aspect_ratio} {args.resolution} {args.duration}s "
        f"| concurrency={args.concurrency} | postprocess={args.postprocess}"
    )
    print("=" * 92)

    by_char: dict[str, list[dict]] = {}
    for j in jobs:
        by_char.setdefault(j["char"], []).append(j)

    for cid, cjobs in by_char.items():
        c_vis = sum(1 for j in cjobs if j["matte"] == "vision")
        c_pen = sum(1 for j in cjobs if not j["skipGen"])
        print(f"\n[{cid}] total={len(cjobs)} (pending={c_pen}, done={len(cjobs) - c_pen}, vision={c_vis}, chroma={len(cjobs) - c_vis})")
        for idx, j in enumerate(cjobs, 1):
            st = "SKIP(raw exists)" if j["skipGen"] else "PENDING"
            anc_ok = "OK" if j["anchorExists"] else "MISSING!"
            rel_anc = os.path.relpath(j["anchorPath"], ROOT)
            print(
                f"  {idx:02d}. {j['clip']:<28} | {st:<16} | matte={j['matte']:<6} "
                f"| bg={j['backdropColor']:<7} | anchor={rel_anc} [{anc_ok}] | prompt={j['rawPromptLen']}c"
            )

    print("\n" + "=" * 92)
    print(
        f"SUMMARY: total={total} | pending={pending_cnt} | skipped_done={done_cnt} "
        f"| chroma={chroma_cnt} | vision={vision_cnt} | unique_anchor_uploads={len(unique_anchors)}"
    )
    print(f"VALIDATION: missing_anchors={len(missing_anchors)} | empty_prompts={len(empty_prompts)}")
    print("=" * 92)

    if missing_anchors:
        for j in missing_anchors:
            print(f"[ERROR] Missing anchor for {j['char']}/{j['clip']}: {j['anchorPath']}", file=sys.stderr)
    if empty_prompts:
        for j in empty_prompts:
            print(f"[ERROR] Empty veoPrompt for {j['char']}/{j['clip']}", file=sys.stderr)

    return 1 if (missing_anchors or empty_prompts) else 0


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.concurrency < 1:
        print("Error: --concurrency must be >= 1.", file=sys.stderr)
        return 2
    if args.timeout <= 0:
        print("Error: --timeout must be > 0.", file=sys.stderr)
        return 2

    try:
        jobs, _ = build_jobs(chars=args.chars, clips=args.clips, force=args.force)
    except Exception as e:
        print(f"Error: {sanitize_error(e)}", file=sys.stderr)
        return 2

    if not jobs:
        print("No matching clips found.")
        return 0

    if args.dry_run:
        return print_dry_run_report(jobs, args)

    api_key = get_api_key()
    if not api_key:
        print(
            "Error: Missing Gemini API key. Set GEMINI_API_KEY (or GOOGLE_API_KEY) before running live generation:\n"
            "  export GEMINI_API_KEY=\"your-api-key\"\n"
            "Tip: pass --dry-run to validate the full queue without an API key.",
            file=sys.stderr,
        )
        return 2

    try:
        from google import genai
        from google.genai import errors, types
    except ImportError:
        print(
            "Error: 'google-genai' SDK is not installed in the current Python environment.\n"
            "Install it (>=2.30.1) or run via uv:\n"
            "  pip install -U 'google-genai>=2.30.1'\n"
            "  # or:\n"
            "  uv run --with 'google-genai>=2.30.1' python3 scripts/omni_batch_videos.py ...",
            file=sys.stderr,
        )
        return 2

    missing_anchors = [j for j in jobs if not j["skipGen"] and not j["anchorExists"]]
    if missing_anchors:
        for j in missing_anchors:
            print(f"Error: Missing anchor for {j['char']}/{j['clip']}: {j['anchorPath']}", file=sys.stderr)
        return 1

    anchor_cache = AnchorUploadCache(api_key=api_key, genai_mod=genai, types_mod=types, errors_mod=errors)

    # Pre-upload unique anchors needed by pending jobs once before fanning out
    unique_pending_anchors = sorted({j["anchorPath"] for j in jobs if not j["skipGen"]})
    if unique_pending_anchors:
        print(
            f"[batch] Pre-uploading {len(unique_pending_anchors)} unique anchor(s) "
            f"for {sum(1 for j in jobs if not j['skipGen'])} pending clip(s)..."
        )
        for anc in unique_pending_anchors:
            try:
                anchor_cache.get_or_upload(anc)
            except Exception as e:
                print(f"[error] Failed to pre-upload anchor '{anc.name}': {sanitize_error(e)}", file=sys.stderr)
                return 1

    print(
        f"[batch] Executing {len(jobs)} clip(s) with concurrency={args.concurrency} "
        f"(model={args.model}, {args.aspect_ratio}, {args.resolution}, {args.duration}s, postprocess={args.postprocess})"
    )
    results: list[dict] = []
    with ThreadPoolExecutor(max_workers=args.concurrency) as executor:
        futures = {
            executor.submit(
                generate_one_clip,
                job,
                anchor_cache,
                api_key,
                genai,
                types,
                args.model,
                args.aspect_ratio,
                args.duration,
                args.resolution,
                args.timeout,
                args.retries,
                args.postprocess,
            ): job
            for job in jobs
        }
        for future in as_completed(futures):
            results.append(future.result())

    results.sort(key=lambda r: r["tag"])
    ok_cnt = sum(1 for r in results if r["status"] == "SUCCESS")
    skip_cnt = sum(1 for r in results if r["status"] == "SKIPPED")
    fail_cnt = sum(1 for r in results if r["status"] == "FAILED")
    post_cnt = sum(1 for r in results if r.get("postprocessed"))

    print("\n" + "=" * 72)
    print(
        f"OMNI BATCH SUMMARY | total={len(results)} | success={ok_cnt} | skipped={skip_cnt} "
        f"| failed={fail_cnt} | postprocessed={post_cnt}"
    )
    print("=" * 72)
    for r in results:
        if r["status"] == "FAILED":
            print(f"  [FAILED ] {r['tag']} -> {r.get('error')}")
        elif r["status"] == "SUCCESS":
            extra = f" + post={r['outPath']}" if r.get("postprocessed") else ""
            print(f"  [SUCCESS] {r['tag']} -> {r['rawPath']}{extra}")
        else:
            extra = f" + post={r['outPath']}" if r.get("postprocessed") else ""
            print(f"  [SKIPPED] {r['tag']} -> {r['rawPath']}{extra}")
    print("=" * 72)
    return 1 if fail_cnt > 0 else 0


if __name__ == "__main__":
    sys.exit(main())
