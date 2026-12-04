#!/usr/bin/env python3
"""Embedded runtime for the native macOS AURUM IV.app shell."""
from __future__ import annotations

import argparse
import os
import sys
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))

from aurum_iv.client import AurumClient  # noqa: E402
from aurum_iv.server import create_relay_server  # noqa: E402
from aurum_iv.ui.web_app import create_client_web_server  # noqa: E402


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--data-dir", required=True)
    ap.add_argument("--relay-port", type=int, default=8790)
    ap.add_argument("--ui-port", type=int, default=8791)
    ap.add_argument("--name", default="Traveler")
    args = ap.parse_args()

    passphrase = os.environ.get("AURUM_VAULT_PASSPHRASE")
    if not passphrase and not sys.stdin.isatty():
        passphrase = sys.stdin.readline().strip()
    if not passphrase:
        print("vault passphrase required via stdin (not the process environment)", file=sys.stderr)
        return 2
    data = Path(args.data_dir)
    data.mkdir(parents=True, exist_ok=True)
    relay, _ = create_relay_server(data / "relay", "127.0.0.1", args.relay_port)
    threading.Thread(target=relay.serve_forever, daemon=True).start()
    client = AurumClient(
        data / "device",
        f"http://127.0.0.1:{args.relay_port}",
        passphrase,
        display_name=args.name,
        device_label="macOS Aeternum",
        prefer_olm=True,
        require_olm=True,
    )
    ui = create_client_web_server(client, "127.0.0.1", args.ui_port)
    print(f"AETERNUM_UI=http://127.0.0.1:{args.ui_port}/", flush=True)
    ui.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
