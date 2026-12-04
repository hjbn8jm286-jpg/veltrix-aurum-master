#!/usr/bin/env python3
"""AURUM IV 0.1.0 Alpha - local two-device demo (Host Bridge).

Starts a REAL relay (default :8790) and two REAL device clients with their own
encrypted stores and web UIs (:8791 and :8792). All traffic between the devices
goes through the relay over HTTP with Ed25519-signed requests and Double Ratchet
ciphertext. Nothing here is mocked.

    python3 scripts/run_two_device_demo.py            # empty devices, bind them in the UI
    python3 scripts/run_two_device_demo.py --seed     # pre-bind + a few demo messages

Demo passphrases are fixed and printed; this is a LOCAL DEMO ONLY (localhost, no
public server, no cost). Do not reuse these passphrases for real data.
"""
from __future__ import annotations

import argparse
import shutil
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from aurum_iv.client import AurumClient  # noqa: E402
from aurum_iv.server import create_relay_server  # noqa: E402
from aurum_iv.ui.web_app import create_client_web_server  # noqa: E402

DEMO_PASS_A = "demo-vault-passphrase-A"
DEMO_PASS_B = "demo-vault-passphrase-B"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--data-dir", default=str(ROOT / ".demo-data"))
    ap.add_argument("--relay-port", type=int, default=8790)
    ap.add_argument("--ui-a-port", type=int, default=8791)
    ap.add_argument("--ui-b-port", type=int, default=8792)
    ap.add_argument("--seed", action="store_true", help="bind the two devices and exchange a few demo items")
    ap.add_argument("--fresh", action="store_true", help="wipe previous demo data first")
    args = ap.parse_args()

    data = Path(args.data_dir)
    if args.fresh and data.exists():
        shutil.rmtree(data)
    data.mkdir(parents=True, exist_ok=True)

    relay, _engine = create_relay_server(data / "relay", "127.0.0.1", args.relay_port)
    threading.Thread(target=relay.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{args.relay_port}"

    a = AurumClient(data / "device_a", url, DEMO_PASS_A, display_name="Iris", device_label="Device A (macOS Bridge)")
    b = AurumClient(data / "device_b", url, DEMO_PASS_B, display_name="Orion", device_label="Device B (macOS Bridge)")

    if args.seed and not a.binding_status()["bound"]:
        inv = a.create_invite()
        b.accept_invite(inv["invite_code"], inv["invite_token"])
        a.confirm_invite(inv["invite_id"], b.vid)
        a.send_text("你好，Orion。这里只属于我们两个人。")
        b.sync()
        b.send_text("Iris，收到了。端到端加密，服务器只看得到密文。")
        a.sync()
        a.send_letter(title="第一封信", body="亿万人海，唯一连接。", stationery="gilded_folio")
        b.sync()
        b.add_memory(title="第一次通话", story="窗外在下雨，我们聊到很晚。", memory_date="2026-11-20")
        a.sync()
        a.create_time_capsule(title="一年后的我们", message="给明年今天的你。", unlock_at="2099-01-01T00:00:00Z")
        b.sync()

    ui_a = create_client_web_server(a, "127.0.0.1", args.ui_a_port)
    ui_b = create_client_web_server(b, "127.0.0.1", args.ui_b_port)
    for s in (ui_a, ui_b):
        threading.Thread(target=s.serve_forever, daemon=True).start()

    print("AURUM IV 0.1.0 Alpha - two-device demo (host-bridge runtime)")
    print(f"  relay    : {url}")
    print(f"  device A : http://127.0.0.1:{args.ui_a_port}   V-ID {a.vid}")
    print(f"  device B : http://127.0.0.1:{args.ui_b_port}   V-ID {b.vid}")
    print(f"  data     : {data} (encrypted at rest; demo passphrases only)")
    print("Ctrl+C to stop.")
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        print("\nstopping")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
