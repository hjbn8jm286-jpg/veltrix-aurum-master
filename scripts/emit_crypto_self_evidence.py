#!/usr/bin/env python3
"""Emit an internal crypto self-evidence pack (NOT a third-party audit).

Keeps production_clearance / sframeE2EEVerified false while archiving what
automated tests and local seals can prove today.
"""
from __future__ import annotations

import base64
import json
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from aurum_iv.vmail_private.seal import looks_like_plaintext_json_letter, open_letter_payload, seal_letter_payload
from aurum_iv.crypto.primitives import canonical_json


def main() -> int:
    out_dir = ROOT / "reports" / "crypto-self-evidence"
    out_dir.mkdir(parents=True, exist_ok=True)
    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    report: dict = {
        "generated_at": stamp,
        "kind": "INTERNAL_SELF_EVIDENCE_NOT_THIRD_PARTY_AUDIT",
        "production_clearance": False,
        "sframeE2EEVerified": False,
        "checks": [],
    }

    # V-Mail seal roundtrip
    pt = canonical_json({"title": "e", "body": "secret", "letter_id": "let_ev"})
    ct_b64, seal = seal_letter_payload(pt, relationship_id="rel_ev", letter_id="let_ev")
    raw = base64.b64decode(ct_b64)
    opened = open_letter_payload(ct_b64, seal)
    report["checks"].append(
        {
            "id": "vmail_aes_gcm_seal",
            "pass": opened == pt and not looks_like_plaintext_json_letter(raw) and raw[:1] == b"\x01",
            "ciphertext_sha256": seal.get("ciphertext_sha256"),
        }
    )

    # Payment live mode hard reject
    from aurum_iv.payments import PaymentReadinessEngine

    eng = PaymentReadinessEngine()
    eng.register_relationship("rel_x", "vid:a", "vid:b")
    try:
        eng.create_simulated_transaction(
            relationship_id="rel_x",
            sender_vid="vid:a",
            recipient_vid="vid:b",
            kind="red_packet",
            amount="1.00",
            currency="CNY",
            blessing="x",
            idempotency_key="k1-live-block",
            live_mode_requested=True,
        )
        report["checks"].append({"id": "payments_live_rejected", "pass": False, "error": "live mode was accepted"})
    except Exception as exc:
        report["checks"].append({"id": "payments_live_rejected", "pass": True, "error": str(exc)[:200]})

    # Run focused unit tests if available
    try:
        r = subprocess.run(
            [sys.executable, "-m", "unittest", "tests.test_e2ee", "tests.test_master_domain_vmail_federation", "-q"],
            cwd=str(ROOT),
            capture_output=True,
            text=True,
            timeout=120,
        )
        report["checks"].append(
            {
                "id": "unittest_e2ee_and_vmail",
                "pass": r.returncode == 0,
                "stdout_tail": (r.stdout or "")[-400:],
                "stderr_tail": (r.stderr or "")[-400:],
            }
        )
    except Exception as exc:
        report["checks"].append({"id": "unittest_e2ee_and_vmail", "pass": False, "error": str(exc)})

    report["all_internal_checks_pass"] = all(c.get("pass") for c in report["checks"])
    report["next_external_gates"] = [
        "independent_cryptographic_audit",
        "physical_dual_device_acceptance",
        "apple_notarization_with_asc_api_key",
        "live_payment_provider_authorization",
    ]

    path = out_dir / f"self-evidence-{stamp}.json"
    path.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    latest = out_dir / "LATEST.json"
    latest.write_text(path.read_text(encoding="utf-8"), encoding="utf-8")
    print(json.dumps({"wrote": str(path), "all_pass": report["all_internal_checks_pass"]}, ensure_ascii=False))
    return 0 if report["all_internal_checks_pass"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
