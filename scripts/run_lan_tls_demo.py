#!/usr/bin/env python3
"""Aurelia LAN TLS demo host — peer-hosted relay on the LAN (no cloud purchase).

This prepares REAL multi-device communication over the local network with TLS.
A second *physical* device must run the peer client against this host's HTTPS URL
and pinned certificate. Same-machine dual UI is NOT cross-device acceptance.

  python3 scripts/run_lan_tls_demo.py --bind 0.0.0.0 --port 8790

Then on device B (another machine on the same LAN):

  python3 scripts/run_lan_peer_client.py --relay https://<HOST_LAN_IP>:8790 \\
      --ca /path/to/relay.crt --name Orion --ui-port 8792
"""
from __future__ import annotations

import argparse
import socket
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from aurum_iv.client import AurumClient  # noqa: E402
from aurum_iv.server import create_relay_server  # noqa: E402
from aurum_iv.server.tls import generate_self_signed_cert  # noqa: E402
from aurum_iv.ui.web_app import create_client_web_server  # noqa: E402


def lan_ips() -> list:
    ips = []
    try:
        for info in socket.getaddrinfo(socket.gethostname(), None, socket.AF_INET):
            ip = info[4][0]
            if not ip.startswith("127."):
                ips.append(ip)
    except Exception:
        pass
    # Also probe outbound interface
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ips.append(s.getsockname()[0])
        s.close()
    except Exception:
        pass
    # dedupe
    out = []
    for ip in ips:
        if ip not in out:
            out.append(ip)
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--data-dir", default=str(ROOT / ".aurelia-data" / "lan-host"))
    ap.add_argument("--bind", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8790)
    ap.add_argument("--ui-port", type=int, default=8791)
    ap.add_argument("--name", default="Iris")
    args = ap.parse_args()

    data = Path(args.data_dir)
    data.mkdir(parents=True, exist_ok=True)
    ips = lan_ips() or ["127.0.0.1"]
    cert, key = generate_self_signed_cert(data / "certs", hosts=ips + ["127.0.0.1"])

    relay, _ = create_relay_server(data / "relay", args.bind, args.port, cert_file=cert, key_file=key)
    threading.Thread(target=relay.serve_forever, daemon=True).start()

    # Local UI client uses loopback HTTPS with pinned cert
    local_url = f"https://127.0.0.1:{args.port}"
    client = AurumClient(
        data / "device_host",
        local_url,
        "aurelia-demo-host-passphrase",
        prefer_olm=True,
        require_olm=True,
        display_name=args.name,
        device_label="LAN Host Device",
        tls_ca_file=cert,
    )
    ui = create_client_web_server(client, "127.0.0.1", args.ui_port)
    threading.Thread(target=ui.serve_forever, daemon=True).start()

    print("AURUM IV Aurelia — LAN TLS host (peer-hosted, no public cloud)")
    print(f"  TLS cert : {cert}")
    print(f"  Relay    : https://<LAN-IP>:{args.port}  (bound {args.bind})")
    for ip in ips:
        print(f"  Advertised reachability: https://{ip}:{args.port}")
    print(f"  Host UI  : http://127.0.0.1:{args.ui_port}  V-ID {client.vid}")
    print("  Copy the cert to the peer device and pin it with --ca.")
    print("  TLS = outer transport only. Messages remain E2EE.")
    print("  This alone is NOT physical dual-device acceptance until a second machine joins.")
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        print("\nstopping")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
