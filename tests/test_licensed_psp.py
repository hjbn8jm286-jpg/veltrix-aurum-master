"""Licensed PSP checkout stays refused without a merchant key, and webhooks must verify."""
from __future__ import annotations

import hashlib
import hmac
import io
import json
import os
import unittest
from unittest import mock

from aurum_iv.payments import (
    PaymentComplianceError,
    create_licensed_checkout,
    licensed_channel_status,
    verify_stripe_webhook,
)


class _Resp:
    def __init__(self, payload: dict):
        self._raw = json.dumps(payload).encode()

    def read(self) -> bytes:
        return self._raw

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False


class LicensedPspTests(unittest.TestCase):
    def test_absent_key_refuses_charge(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("AURUM_STRIPE_SECRET_KEY", None)
            os.environ.pop("AURUM_STRIPE_WEBHOOK_SECRET", None)
            status = licensed_channel_status()
            self.assertFalse(status["licensed_psp_connected"])
            self.assertFalse(status["live_charges_enabled"])
            self.assertFalse(status["real_money_moved"])
            with self.assertRaises(PaymentComplianceError):
                create_licensed_checkout(
                    relationship_id="rel_1",
                    sender_vid="vid:a",
                    recipient_vid="vid:b",
                    currency="CNY",
                    amount="12.00",
                    idempotency_key="idem-no-key",
                )

    def test_test_key_returns_checkout_without_moving_money(self):
        captured = {}

        def opener(req, timeout=20):
            captured["auth"] = req.get_header("Authorization")
            captured["body"] = req.data.decode()
            return _Resp({"id": "cs_test_1", "url": "https://checkout.stripe.com/c/pay/cs_test_1"})

        env = {
            "AURUM_STRIPE_SECRET_KEY": "sk_test_example",
            "AURUM_STRIPE_WEBHOOK_SECRET": "",
        }
        with mock.patch.dict(os.environ, env, clear=False):
            out = create_licensed_checkout(
                relationship_id="rel_1",
                sender_vid="vid:a",
                recipient_vid="vid:b",
                currency="CNY",
                amount="12.00",
                idempotency_key="idem-checkout-1",
                opener=opener,
            )
        self.assertEqual(out["checkout_url"], "https://checkout.stripe.com/c/pay/cs_test_1")
        self.assertFalse(out["real_money_moved"])
        self.assertFalse(out["settled_by_psp"])
        self.assertTrue(captured["auth"].startswith("Bearer sk_test_"))
        self.assertIn("unit_amount%5D=1200", captured["body"])
        self.assertNotIn("card", captured["body"])

    def test_live_key_without_webhook_secret_is_refused(self):
        env = {"AURUM_STRIPE_SECRET_KEY": "sk_live_example", "AURUM_STRIPE_WEBHOOK_SECRET": ""}
        with mock.patch.dict(os.environ, env, clear=False):
            with self.assertRaises(PaymentComplianceError):
                create_licensed_checkout(
                    relationship_id="rel_1",
                    sender_vid="vid:a",
                    recipient_vid="vid:b",
                    currency="CNY",
                    amount="1.00",
                    idempotency_key="idem-live-no-wh",
                )

    def test_webhook_rejects_bad_signature_and_accepts_paid_event(self):
        secret = "whsec_test_secret"
        payload = json.dumps(
            {"type": "checkout.session.completed", "data": {"object": {"payment_status": "paid"}}}
        ).encode()
        signed = b"1700000000." + payload
        good = hmac.new(secret.encode(), signed, hashlib.sha256).hexdigest()
        header = f"t=1700000000,v1={good}"
        out = verify_stripe_webhook(payload, header, secret)
        self.assertTrue(out["settled_by_psp"])
        self.assertFalse(out["real_money_moved_by_aurum"])
        with self.assertRaises(PaymentComplianceError):
            verify_stripe_webhook(payload, "t=1700000000,v1=deadbeef", secret)


if __name__ == "__main__":
    unittest.main()
