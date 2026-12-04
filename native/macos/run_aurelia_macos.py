#!/usr/bin/env python3
"""macOS native-style launcher for AURUM IV Aurelia (host-bridge).

Starts a local device UI and opens it in a dedicated browser app window
(`open -na Safari` / Chrome app mode). This is an installable-adjacent shell,
not a notarized .app Store build yet.
"""
from __future__ import annotations

import argparse
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))

from aurum_iv.client import AurumClient  # noqa: E402
from aurum_iv.server import create_relay_server  # noqa: E402
from aurum_iv.ui.web_app import create_client_web_server  # noqa: E402


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--data-dir", default=str(Path.home() / "Library" / "Application Support" / "AURUM-IV-Aurelia"))
    ap.add_argument("--relay-port", type=int, default=8790)
    ap.add_argument("--ui-port", type=int, default=8791)
    ap.add_argument("--name", default="Traveler")
    args = ap.parse_args()

    data = Path(args.data_dir)
    data.mkdir(parents=True, exist_ok=True)
    relay, _ = create_relay_server(data / "relay", "127.0.0.1", args.relay_port)
    threading.Thread(target=relay.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{args.relay_port}"
    client = AurumClient(
        data / "device",
        url,
        "change-me-aurelia-local-vault",
        display_name=args.name,
        device_label="macOS Aurelia",
        prefer_olm=True,
    )
    ui = create_client_web_server(client, "127.0.0.1", args.ui_port)
    threading.Thread(target=ui.serve_forever, daemon=True).start()
    ui_url = f"http://127.0.0.1:{args.ui_port}/"
    # Prefer Chrome app mode; fall back to default browser.
    opened = False
    for cmd in (
        ["open", "-na", "Google Chrome", "--args", f"--app={ui_url}"],
        ["open", "-na", "Safari", ui_url],
        ["open", ui_url],
    ):
        try:
            subprocess.Popen(cmd)
            opened = True
            break
        except Exception:
            continue
    print(f"AURUM IV Aurelia macOS shell · UI {ui_url} · opened={opened}")
    print("Vault passphrase default is insecure demo-only — change before real use.")
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
