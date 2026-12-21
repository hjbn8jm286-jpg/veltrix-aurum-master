#!/usr/bin/env python3
"""Local OPERA liveness only. Never grants remote execution or SSH access."""
from __future__ import annotations

import os
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = "127.0.0.1"
PORT = 18766
PATH = "/aurum/v1/health"


def endpoint() -> tuple[str, int]:
    spec = os.environ.get("AURUM_BRIDGE_ADDR", f"{HOST}:{PORT}")
    if not re.fullmatch(r"127\.0\.0\.1:[1-9][0-9]{0,4}", spec):
        raise ValueError("Expected 127.0.0.1 and a local TCP port")
    port = int(spec.split(":")[1])
    if port > 65535:
        raise ValueError("Invalid TCP port")
    return HOST, port


class Handler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(1)

    def do_GET(self) -> None:
        nonce = self.headers.get_all("X-Aurum-Challenge", [])
        if self.path != PATH or len(nonce) != 1 or not re.fullmatch("[0-9a-f]{32}", nonce[0]):
            self.send_error(404)
            return
        body = f"aurum-cross-os/1 {nonce[0]}\n".encode("ascii")
        self.send_response(200)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt: str, *args) -> None:
        return


def main() -> None:
    if os.environ.get("AURUM_BRIDGE_DISABLE") == "1":
        raise SystemExit("OPERA bridge disabled")
    with ThreadingHTTPServer(endpoint(), Handler) as httpd:
        print(f"OPERA local health {HOST}:{httpd.server_port}", flush=True)
        httpd.serve_forever()


if __name__ == "__main__":
    main()
