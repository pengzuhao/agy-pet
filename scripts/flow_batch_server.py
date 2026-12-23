#!/usr/bin/env python3
"""Lightweight local CORS helper server (127.0.0.1:18766) for Google Flow & Chinese I2V batch production.

Endpoints:
  GET  /status                         -> live counts of raw Flow MP4s per character
  GET  /queue?char=<id>                -> exact missing/sheet clips + prompts for <id> (or all)
  GET  /anchor/<file>.(jpg|jpeg|png)   -> anchor image from packs/_flow_b64/ for uploading (per-clip optional "anchor" or default <char>.jpg)
  POST /save?char=<id>&clip=<clip>     -> saves raw MP4 bytes directly to packs/<id>/video_raw/<clip>.mp4
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import tempfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse

ROOT = Path(__file__).resolve().parent.parent
CATALOG_PATH = ROOT / "scripts" / "video_choreography_catalog.json"
LOCAL_CATALOG_PATH = ROOT / "scripts" / "video_choreography_catalog.local.json"
ANCHOR_DIR = ROOT / "packs" / "_flow_b64"
SAFE_ID = re.compile(r"^[a-z0-9_-]+$")
ALLOWED_ANCHOR_EXTS = {".jpg", ".jpeg", ".png"}
ALLOWED_ORIGIN_HOSTS = {"labs.google", "flow.google.com", "127.0.0.1", "localhost"}
DEFAULT_PORT = 18766
ACTIVE_PORT = int(os.environ.get("FLOW_BRIDGE_PORT", str(DEFAULT_PORT)))


class ReusableThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True


def load_catalog() -> dict:
    cat = json.loads(CATALOG_PATH.read_text(encoding="utf-8"))
    if LOCAL_CATALOG_PATH.is_file():
        local_cat = json.loads(LOCAL_CATALOG_PATH.read_text(encoding="utf-8"))
        local_chars = local_cat.get("characters")
        if isinstance(local_chars, dict):
            cat.setdefault("characters", {}).update(local_chars)
    return cat


def compute_queue(filter_char: str | None = None, port: int | None = None) -> dict:
    active_port = port if port is not None else ACTIVE_PORT
    cat = load_catalog()
    out = {}
    for cid, cinfo in cat["characters"].items():
        if filter_char and cid != filter_char:
            continue
        raw_dir = ROOT / "packs" / cid / "video_raw"
        existing_raw = {
            p.stem
            for p in (raw_dir.glob("*.mp4") if raw_dir.is_dir() else [])
            if p.stat().st_size > 200_000
        }
        pending = []
        done = []
        stage_fx_map = cinfo.get("stageFx") if isinstance(cinfo.get("stageFx"), dict) else {}
        for clip in cinfo["clips"]:
            mid = clip["id"]
            if mid in existing_raw:
                done.append(mid)
            else:
                raw_anchor = str(clip.get("anchor") or "").strip()
                if raw_anchor:
                    anchor_file = Path(raw_anchor).name
                else:
                    anchor_file = f"{cid}.jpg"
                    if not (ANCHOR_DIR / anchor_file).is_file():
                        for ext in (".png", ".jpeg"):
                            if (ANCHOR_DIR / f"{cid}{ext}").is_file():
                                anchor_file = f"{cid}{ext}"
                                break
                item = {
                    "char": cid,
                    "clip": mid,
                    "name": clip.get("name", mid),
                    "priority": clip.get("priority", 1),
                    "prompt": clip.get("veoPrompt", ""),
                    "anchor": anchor_file,
                    "anchorUrl": f"http://127.0.0.1:{active_port}/anchor/{anchor_file}",
                    "matte": clip.get("matte") or "chroma",
                    "backdropColor": clip.get("backdropColor") or "#00FF00",
                    "needsEndAnchor": bool(clip.get("needsEndAnchor", False)),
                }
                clip_stage_fx = stage_fx_map.get(mid)
                if clip_stage_fx is None:
                    clip_stage_fx = clip.get("stageFx")
                if clip_stage_fx is not None:
                    item["stageFx"] = clip_stage_fx
                pending.append(item)
        out[cid] = {
            "total": len(cinfo["clips"]),
            "doneCount": len(done),
            "pendingCount": len(pending),
            "done": done,
            "pending": pending,
        }
    return out


class Handler(BaseHTTPRequestHandler):
    def _allowed_origin(self) -> str:
        origin = (self.headers.get("Origin") or "").strip()
        if not origin:
            return ""
        try:
            u = urlparse(origin)
        except Exception:
            return ""
        host = (u.hostname or "").lower()
        if u.scheme in ("http", "https") and host in ALLOWED_ORIGIN_HOSTS:
            return origin
        return ""

    def _cors(self) -> None:
        allowed = self._allowed_origin()
        if allowed:
            self.send_header("Access-Control-Allow-Origin", allowed)
            self.send_header("Vary", "Origin")
            self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
            self.send_header("Access-Control-Allow-Headers", "Content-Type")
            self.send_header("Access-Control-Allow-Private-Network", "true")

    def log_message(self, fmt: str, *args) -> None:
        sys.stderr.write(f"[flow-bridge] {fmt % args}\n")

    def do_OPTIONS(self) -> None:
        origin = (self.headers.get("Origin") or "").strip()
        if origin and not self._allowed_origin():
            self.send_response(403)
            self.end_headers()
            return
        self.send_response(204)
        self._cors()
        self.end_headers()

    def do_GET(self) -> None:
        parsed = urlparse(self.path)
        if parsed.path == "/status":
            q = compute_queue()
            summary = {k: {"done": v["doneCount"], "pending": v["pendingCount"], "total": v["total"]} for k, v in q.items()}
            body = json.dumps(summary, ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self._cors()
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.end_headers()
            self.wfile.write(body)
            return

        if parsed.path == "/queue":
            qs = parse_qs(parsed.query)
            ch = qs.get("char", [None])[0]
            srv_port = getattr(getattr(self, "server", None), "server_port", None)
            body = json.dumps(compute_queue(ch, port=srv_port or ACTIVE_PORT), ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self._cors()
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.end_headers()
            self.wfile.write(body)
            return

        if parsed.path.startswith("/anchor/"):
            rel_name = unquote(parsed.path[len("/anchor/"):])
            if not rel_name or "/" in rel_name or "\\" in rel_name or rel_name in (".", ".."):
                self.send_response(404)
                self._cors()
                self.end_headers()
                return
            fname = Path(rel_name).name
            ext = Path(fname).suffix.lower()
            if ext not in ALLOWED_ANCHOR_EXTS:
                self.send_response(404)
                self._cors()
                self.end_headers()
                return
            anchor_root = ANCHOR_DIR.resolve()
            fpath = (anchor_root / fname).resolve()
            if not fpath.is_relative_to(anchor_root) or not fpath.is_file():
                self.send_response(404)
                self._cors()
                self.end_headers()
                return
            data = fpath.read_bytes()
            self.send_response(200)
            self._cors()
            is_jpeg = ext in (".jpg", ".jpeg")
            self.send_header("Content-Type", "image/jpeg" if is_jpeg else "image/png")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return

        self.send_response(404)
        self._cors()
        self.end_headers()

    def do_POST(self) -> None:
        origin = (self.headers.get("Origin") or "").strip()
        if origin and not self._allowed_origin():
            self.send_response(403)
            self.end_headers()
            self.wfile.write(b'{"ok":false,"error":"forbidden origin"}')
            return
        parsed = urlparse(self.path)
        if parsed.path != "/save":
            self.send_response(404)
            self._cors()
            self.end_headers()
            return

        qs = parse_qs(parsed.query)
        cid = (qs.get("char") or [""])[0]
        clip = (qs.get("clip") or [""])[0]
        if not SAFE_ID.match(cid) or not SAFE_ID.match(clip):
            self.send_response(400)
            self._cors()
            self.end_headers()
            self.wfile.write(b'{"ok":false,"error":"invalid char or clip id"}')
            return

        if cid not in load_catalog().get("characters", {}):
            self.send_response(400)
            self._cors()
            self.end_headers()
            self.wfile.write(b'{"ok":false,"error":"unknown character id"}')
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            self.send_response(400)
            self._cors()
            self.end_headers()
            self.wfile.write(b'{"ok":false,"error":"invalid content-length"}')
            return
        if length <= 10_000 or length > 80_000_000:
            self.send_response(400)
            self._cors()
            self.end_headers()
            self.wfile.write(f'{{"ok":false,"error":"unexpected content-length {length}"}}'.encode("utf-8"))
            return

        data = self.rfile.read(length)
        if len(data) != length or data[4:8] != b"ftyp":
            self.send_response(400)
            self._cors()
            self.end_headers()
            self.wfile.write(b'{"ok":false,"error":"truncated or invalid mp4 payload"}')
            return

        dst_dir = ROOT / "packs" / cid / "video_raw"
        dst_dir.mkdir(parents=True, exist_ok=True)
        dst = dst_dir / f"{clip}.mp4"
        tmp_path = None
        try:
            with tempfile.NamedTemporaryFile(dir=dst_dir, prefix=f".{clip}.", suffix=".tmp", delete=False) as tf:
                tmp_path = Path(tf.name)
                tf.write(data)
            os.replace(tmp_path, dst)
            tmp_path = None
        finally:
            if tmp_path is not None:
                tmp_path.unlink(missing_ok=True)

        resp = json.dumps({"ok": True, "path": str(dst), "bytes": len(data)}).encode("utf-8")
        self.send_response(200)
        self._cors()
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(resp)


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Local CORS helper bridge for Google Flow batch production.")
    parser.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("FLOW_BRIDGE_PORT", str(DEFAULT_PORT))),
        help=f"Port to listen on (default: FLOW_BRIDGE_PORT env var or {DEFAULT_PORT})",
    )
    return parser.parse_args(argv)


if __name__ == "__main__":
    args = parse_args()
    ACTIVE_PORT = args.port
    srv = ReusableThreadingHTTPServer(("127.0.0.1", ACTIVE_PORT), Handler)
    sys.stderr.write(f"[flow-bridge] listening on http://127.0.0.1:{ACTIVE_PORT}\n")
    srv.serve_forever()
