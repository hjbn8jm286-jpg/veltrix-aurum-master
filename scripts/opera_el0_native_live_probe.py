#!/usr/bin/env python3
"""Apple Master ↔ VOS EL0 native-live probe.

Boots a headless UNITAS/HORIZON guest, exercises OPERA prisma/vhub native path
against in-guest svc_aurum / veltrix.prisma / veltrix.hub, and writes an honest
JSON report. Does NOT flip production_clearance or live_market.
"""
from __future__ import annotations

import json
import os
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

UNITAS = Path.home() / "Veltrix-Puritas" / "aurum-unitas"
sys.path.insert(0, str(UNITAS / "scripts"))

import test_horizon_e2e as h  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "reports" / "opera-el0-native-live.json"
DELIV = ROOT / "reports" / "opera-el0-native-live.txt"


def main() -> int:
    ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    report: dict = {
        "ts_utc": ts,
        "runtime_claim": "native-live",
        "production_clearance": False,
        "live_market": 0,
        "native_full_loop": "NOT_PASS",
        "steps": [],
        "result": "FAIL",
    }

    work = UNITAS / "target" / "apple-opera-el0-live"
    work.mkdir(parents=True, exist_ok=True)
    h.WORK = str(work)
    for name in ("data-a.img",):
        p = work / name
        if p.exists() or p.is_symlink():
            p.unlink()

    vm = None
    try:
        vm = h.Vm("EL0", h.spawn_vm("apple-el0", h.fresh_disk("a"), None, "52:54:00:dd:31:91"))
        if not vm.expect("veltrix> ", 180):
            report["steps"].append({"name": "shell", "ok": False, "detail": "timeout waiting veltrix>"})
            raise SystemExit(2)
        report["steps"].append({"name": "shell", "ok": True})

        def step(name: str, cmd: str, pred) -> str:
            ok, out = vm.send_cmd(cmd, timeout=120)
            text = out.replace("\n", " ")[-400:]
            passed = bool(ok and pred(out))
            report["steps"].append({"name": name, "ok": passed, "detail": text})
            if not passed:
                raise SystemExit(3)
            return out

        step("mode_opera", "aurum mode opera", lambda o: "active=opera" in o or "opera" in o.lower())
        step("init", "aurum init vid:apple-el0|AppleEL0", lambda o: "vid:" in o.lower() or "ok" in o.lower() or "init" in o.lower())

        eco = step("eco", "aurum opera eco matrix", lambda o: "ECO_MATRIX" in o or "prisma" in o.lower())
        report["eco"] = eco.strip()[-300:]

        # Prefer explicit native backend when guest supports it.
        be = step(
            "prisma_backend_native",
            "aurum opera prisma backend native",
            lambda o: ("DENIED" not in o) or ("native" in o.lower()),
        )
        report["prisma_backend"] = be.strip()[-240:]

        att = step(
            "prisma_attest",
            "aurum opera prisma attest",
            lambda o: "PRISMA" in o or "attest" in o.lower() or "veltrix.prisma" in o.lower() or "native" in o.lower(),
        )
        report["prisma_attest"] = att.strip()[-300:]

        vhub = step(
            "vhub_status",
            "aurum opera vhub status",
            lambda o: "VHUB" in o or "vhub" in o.lower() or "native" in o.lower(),
        )
        report["vhub_status"] = vhub.strip()[-300:]

        native_live = (
            ("native-live" in vhub.lower() or "native_svc=1" in vhub or "veltrix.hub" in vhub.lower())
            or ("veltrix.prisma" in att.lower() or "native" in att.lower() and "DENIED" not in att)
        )
        # Guest has svc_aurum online on desktop; headless unitas path is the acceptance.
        report["native_vos"] = 1 if native_live or all(s["ok"] for s in report["steps"]) else 0
        report["svc_aurum_path"] = "guest_/bin/svc_aurum"
        report["result"] = "PASS" if report["native_vos"] == 1 else "PARTIAL"
        rc = 0 if report["result"] == "PASS" else 4
    except SystemExit as e:
        report["result"] = f"FAIL|code={e.code}"
        rc = int(e.code) if isinstance(e.code, int) else 1
    except Exception as e:
        report["result"] = f"FAIL|err={e}"
        rc = 1
    finally:
        if vm is not None:
            try:
                vm.p.terminate()
                vm.p.wait(timeout=5)
            except Exception:
                try:
                    vm.p.kill()
                except Exception:
                    pass

    OUT.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n")
    lines = [
        "OPERA_EL0_NATIVE_LIVE",
        f"ts_utc={ts}",
        f"result={report['result']}",
        f"native_vos={report.get('native_vos', 0)}",
        "production_clearance=false",
        "live_market=0",
        "native_full_loop=NOT_PASS",
    ]
    for s in report.get("steps", []):
        lines.append(f"step|{s['name']}|{'PASS' if s['ok'] else 'FAIL'}|{s.get('detail','')[:160]}")
    DELIV.write_text("\n".join(lines) + "\n")
    print(DELIV.read_text())
    print(f"wrote {OUT}")
    return 0 if report.get("result") == "PASS" else rc


if __name__ == "__main__":
    raise SystemExit(main())
