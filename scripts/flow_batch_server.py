#!/usr/bin/env python3
"""Lightweight local CORS helper server (127.0.0.1:18766) for Google Flow & Chinese I2V batch production.

Endpoints:
  GET  /status                         -> live counts of raw Flow MP4s per character
  GET  /queue?char=<id>                -> exact missing/sheet clips + prompts for <id> (or all)
  GET  /anchor/<char>.jpg              -> green-screen anchor JPEG for uploading
  POST /save?char=<id>&clip=<clip>     -> saves raw MP4 bytes directly to packs/<id>/video_raw/<clip>.mp4
"""

from __future__ import annotations

import json
import os
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROOT = Path(__file__).resolve().parent.parent
CATALOG_PATH = ROOT / "scripts" / "video_choreography_catalog.json"
ANCHOR_DIR = ROOT / "packs" / "_flow_b64"
SAFE_ID = re.compile(r"^[a-z0-9_-]+$")


def load_catalog() -> dict:
    return json.loads(CATALOG_PATH.read_text(encoding="utf-8"))


def compute_queue(filter_char: str | None = None) -> dict:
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
        for clip in cinfo["clips"]:
            mid = clip["id"]
            if mid in existing_raw:
                done.append(mid)
            else:
                pending.append(
                    {
                        "char": cid,
                        "clip": mid,
                        "name": clip.get("name", mid),
                        "prompt": clip.get("veoPrompt", ""),
                        "anchorUrl": f"http://127.0.0.1:18766/anchor/{cid}.jpg",
                    }
                )
        out[cid] = {
            "total": len(cinfo["clips"]),
            "doneCount": len(done),
            "pendingCount": len(pending),
            "done": done,
            "pending": pending,
        }
    return out


class Handler(BaseHTTPRequestHandler):
    def _cors(self) -> None:
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")

    def log_message(self, fmt: str, *args) -> None:
        sys.stderr.write(f"[flow-bridge] {fmt % args}\n")

    def do_OPTIONS(self) -> None:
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
            body = json.dumps(compute_queue(ch), ensure_ascii=False).encode("utf-8")
            self.send_response(200)
            self._cors()
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.end_headers()
            self.wfile.write(body)
            return

        if parsed.path.startswith("/anchor/"):
            fname = Path(parsed.path).name
            fpath = ANCHOR_DIR / fname
            if not fpath.is_file():
                self.send_response(404)
                self._cors()
                self.end_headers()
                return
            data = fpath.read_bytes()
            self.send_response(200)
            self._cors()
            self.send_header("Content-Type", "image/jpeg" if fname.endswith(".jpg") else "image/png")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return

        self.send_response(404)
        self._cors()
        self.end_headers()

    def do_POST(self) -> None:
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

        length = int(self.headers.get("Content-Length", "0"))
        if length <= 10_000 or length > 80_000_000:
            self.send_response(400)
            self._cors()
            self.end_headers()
            self.wfile.write(f'{{"ok":false,"error":"unexpected content-length {length}"}}'.encode("utf-8"))
            return

        data = self.rfile.read(length)
        dst_dir = ROOT / "packs" / cid / "video_raw"
        dst_dir.mkdir(parents=True, exist_ok=True)
        dst = dst_dir / f"{clip}.mp4"
        tmp = dst_dir / f".{clip}.mp4.tmp"
        tmp.write_bytes(data)
        os.replace(tmp, dst)

        resp = json.dumps({"ok": True, "path": str(dst), "bytes": len(data)}).encode("utf-8")
        self.send_response(200)
        self._cors()
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(resp)


if __name__ == "__main__":
    srv = ThreadingHTTPServer(("127.0.0.1", 18766), Handler)
    sys.stderr.write("[flow-bridge] listening on http://127.0.0.1:18766\n")
    srv.serve_forever()
