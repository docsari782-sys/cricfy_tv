#!/usr/bin/env python3
"""HTTP fixture that behaves like common third-party video origins."""
from __future__ import annotations

import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit


class Handler(BaseHTTPRequestHandler):
    fixture: Path

    def do_GET(self) -> None:
        route = urlsplit(self.path).path
        if route == "/redirect.mp4":
            self.send_response(302)
            self.send_header("Location", "/smoke.mp4")
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            return
        if route == "/protected.mp4" and self.headers.get("X-Smoke-Token") != "cricket-guru-test":
            self.send_error(403, "Missing or invalid test token")
            return
        if route == "/referer.mp4":
            if self.headers.get("Referer") != "https://partner.example/watch":
                self.send_error(403, "Missing or invalid Referer")
                return
            if not self.headers.get("User-Agent", "").startswith("CricketGuruSmoke/"):
                self.send_error(403, "Missing or invalid User-Agent")
                return
        if route not in {"/smoke.mp4", "/protected.mp4", "/referer.mp4"}:
            self.send_error(404)
            return

        size = self.fixture.stat().st_size
        start, end = 0, size - 1
        range_header = self.headers.get("Range")
        if range_header:
            try:
                unit, bounds = range_header.split("=", 1)
                if unit.strip().lower() != "bytes":
                    raise ValueError("unsupported range unit")
                first, last = bounds.split("-", 1)
                if first:
                    start = int(first)
                if last:
                    end = min(int(last), size - 1)
                if start > end or start >= size:
                    raise ValueError("range outside fixture")
            except ValueError:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.end_headers()
                return

        length = end - start + 1
        self.send_response(206 if range_header else 200)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(length))
        if range_header:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        with self.fixture.open("rb") as stream:
            stream.seek(start)
            remaining = length
            while remaining:
                chunk = stream.read(min(64 * 1024, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)

    def log_message(self, fmt: str, *args: object) -> None:
        print("%s - %s" % (self.address_string(), fmt % args), flush=True)


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("fixture", type=Path)
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8000)
    args = parser.parse_args()
    if not args.fixture.is_file():
        raise SystemExit(f"fixture not found: {args.fixture}")
    Handler.fixture = args.fixture
    server = ThreadingHTTPServer((args.host, args.port), Handler)
    print(f"HTTP smoke fixture listening on {args.host}:{args.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
