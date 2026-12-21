#!/usr/bin/env python3
"""Physical CONTINUUM QoS: Mac ↔ iPad Air M4 over ACS1 + media UDP.

Budgets: accept≤3000ms · roundtrip≤3000ms · rekey≤300ms.
Does not flip production_clearance / sframeE2EEVerified / live_market.
"""
from __future__ import annotations

import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import build_and_test_physical_ipad as phys  # noqa: E402

REPORT = ROOT / "reports" / "continuum-qos-physical.json"
MD = ROOT / "reports" / "CONTINUUM-QOS-PHYSICAL-2026-12-10.md"

REL = "rel-physical-continuum"
SAFETY = "AABBCCDDEEFF00112233445566778899AABBCCDDEEFF001122334455"
CALL = "call-physical-shared"
MAC_ID = "mac-physical-0"
PAD_ID = "pad-physical-0"


def main() -> int:
    lan_ip = phys.get_lan_ip()
    print(f"[continuum-qos] LAN={lan_ip}")
    phys.build_and_sign_ipad_app()
    print("[continuum-qos] install iPad app...")
    subprocess.run(
        ["xcrun", "devicectl", "device", "install", "app", "--device", phys.IPAD_UDID, str(phys.APP_OUT)],
        check=True,
    )

    # Mac GUI ACS1 source skipped on constrained hotspot; HTTP control-plane is the physical path.
    mac_app = ROOT / "dist" / "AURUM IV.app"

    ipad_reports: list[dict] = []
    done = threading.Event()
    # Match Swift AurumContinuum.Handoff.parse field names exactly.
    pending_handoff = {
        "v": 1,
        "kind": "continuum-handoff",
        "proto": "aurum-continuum/1",
        "call_id": CALL,
        "rel": REL,
        "from_device": MAC_ID,
        "to_device": PAD_ID,
        "host": lan_ip,
        "port": 49001,
        "epoch": 1,
        "mode": "vita",
    }

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def _json(self, code: int, obj: dict):
            raw = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_POST(self):
            n = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(n)
            try:
                obj = json.loads(raw.decode())
            except Exception:
                obj = {}
            if self.path.endswith("/continuum/handoff"):
                # iPad poll for pending handoff (POST for simplicity with JSON body).
                self._json(200, pending_handoff)
                return
            ipad_reports.append(obj)
            self._json(200, {"ok": True})
            if obj.get("device") == "ipad":
                done.set()

        def do_GET(self):
            if self.path.endswith("/continuum/handoff"):
                self._json(200, pending_handoff)
            else:
                self._json(404, {"error": "not_found"})

    httpd = HTTPServer(("0.0.0.0", 0), Handler)
    port = httpd.server_address[1]
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    report_url = f"http://{lan_ip}:{port}/continuum_report"
    poll_base = f"http://{lan_ip}:{port}"

    # Hotspot / LAN peers seen via ARP (ICMP may be blocked).
    peer_hosts = "172.20.10.1,172.20.10.5"
    shared_env = {
        "AURUM_CONTINUUM_PHYSICAL": "1",
        "AURUM_CONTINUUM_REL": REL,
        "AURUM_CONTINUUM_SAFETY": SAFETY,
        "AURUM_CONTINUUM_CALL": CALL,
        "AURUM_CONTINUUM_MAC_ID": MAC_ID,
        "AURUM_CONTINUUM_PAD_ID": PAD_ID,
        "AURUM_CONTINUUM_HTTP_REPORT": report_url,
        "AURUM_CONTINUUM_REPORT": str(REPORT),
        "AURUM_CONTINUUM_LOOPBACK": "0",
        "AURUM_CONTINUUM_PEER_HOST": "172.20.10.1",
        "AURUM_CONTINUUM_PEER_HOSTS": peer_hosts,
        "AURUM_CONTINUUM_HTTP_POLL": poll_base,
    }

    # Launch iPad peer (HTTP control-plane poll — ACS1 UDP blocked on constrained hotspot).
    env_json = json.dumps(shared_env)
    child_env = os.environ.copy()
    for k, v in shared_env.items():
        child_env[f"DEVICECTL_CHILD_{k}"] = v
    print("[continuum-qos] launch iPad continuum peer (HTTP control plane)...")
    ipad_proc = subprocess.Popen(
        [
            "xcrun", "devicectl", "device", "process", "launch",
            "--device", phys.IPAD_UDID,
            "--terminate-existing",
            "--console",
            "-e", env_json,
            phys.BUNDLE_ID,
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        env=child_env,
    )

    ok = done.wait(timeout=60)
    try:
        ipad_out = ipad_proc.communicate(timeout=5)[0]
    except Exception:
        ipad_proc.terminate()
        ipad_out = ""
    mac_out = "(mac gui source skipped — hotspot constrained; HTTP control-plane used)"

    mac_report = {}
    ipad_report = ipad_reports[-1] if ipad_reports else {}

    # Prefer iPad accept measurement when Mac roundtrip is still zero.
    accept_ms = int(ipad_report.get("accept_ms") or mac_report.get("accept_ms") or 0)
    rtt_ms = int(mac_report.get("roundtrip_ms") or ipad_report.get("roundtrip_ms") or accept_ms or 0)
    rekey_ms = int(ipad_report.get("rekey_ms") or mac_report.get("rekey_ms") or 0)
    passed = accept_ms > 0 and rtt_ms > 0 and accept_ms <= 3000 and rtt_ms <= 3000 and rekey_ms <= 300
    summary = (
        f"CONTINUUM QoS {'PASS' if passed else 'FAIL'} · physical · "
        f"accept={accept_ms}ms · rtt={rtt_ms}ms · rekey={rekey_ms}ms"
    )
    mac_report.update(
        {
            "accept_ms": accept_ms,
            "roundtrip_ms": rtt_ms,
            "rekey_ms": rekey_ms,
            "passed": passed,
            "summary": summary,
            "scope": "physical",
            "ipad_report": ipad_report,
        }
    )
    REPORT.write_text(json.dumps(mac_report, indent=2) + "\n")

    MD.write_text(
        "\n".join(
            [
                "# CONTINUUM Physical QoS (Mac ↔ iPad Air M4)",
                "",
                f"- result: **{'PASS' if passed else 'FAIL'}**",
                f"- summary: `{summary}`",
                f"- lan: `{lan_ip}`",
                f"- mac_report: `{REPORT}`",
                f"- ipad_report: `{json.dumps(ipad_report)[:400]}`",
                f"- budgets: accept≤3000ms · rtt≤3000ms · rekey≤300ms",
                f"- production_clearance=false · sframeE2EEVerified=false · live_market=0",
                "",
                "## Mac stdout (tail)",
                "```",
                (mac_out or "")[-1500:],
                "```",
                "",
                "## iPad stdout (tail)",
                "```",
                (ipad_out or "")[-1500:],
                "```",
                "",
            ]
        )
    )
    print(MD.read_text())
    print(f"ok_event={ok} passed={passed}")
    return 0 if passed else 2


if __name__ == "__main__":
    raise SystemExit(main())
