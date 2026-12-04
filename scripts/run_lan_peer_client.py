#!/usr/bin/env python3
"""Peer client for Aurelia LAN TLS demo — run on a SECOND physical device."""
from __future__ import annotations

import argparse
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from aurum_iv.client import AurumClient  # noqa: E402
from aurum_iv.ui.web_app import create_client_web_server  # noqa: E402


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--relay", required=True, help="https://HOST:8790")
    ap.add_argument("--ca", required=True, help="Path to host relay.crt (pin)")
    ap.add_argument("--data-dir", default=str(ROOT / ".aurelia-data" / "lan-peer"))
    ap.add_argument("--ui-port", type=int, default=8792)
    ap.add_argument("--name", default="Orion")
    args = ap.parse_args()
    if not args.relay.startswith("https://"):
        print("Refusing non-HTTPS relay URL (Aurelia requires TLS outer transport for LAN demos).", file=sys.stderr)
        return 2
    ca = Path(args.ca)
    if not ca.is_file():
        print(f"CA/pin file not found: {ca}", file=sys.stderr)
        return 2

    data = Path(args.data_dir)
    data.mkdir(parents=True, exist_ok=True)
    client = AurumClient(
        data / "device_peer",
        args.relay,
        "aurelia-demo-peer-passphrase",
        display_name=args.name,
        device_label="LAN Peer Device",
        tls_ca_file=ca,
        prefer_olm=True,
        require_olm=True,
    )
    ui = create_client_web_server(client, "127.0.0.1", args.ui_port)
    threading.Thread(target=ui.serve_forever, daemon=True).start()
    print(f"Peer UI http://127.0.0.1:{args.ui_port}  V-ID {client.vid}")
    print("Complete unique binding in the Security tab, then verify Safety Numbers out-of-band.")
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
