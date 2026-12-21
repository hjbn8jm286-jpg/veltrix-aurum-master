"""Aeternum 0.3: Olm-default negotiation, anti-downgrade, recovery, malicious input."""
from __future__ import annotations

import copy
import json
import secrets
import unittest

from aurum_iv import PROTOCOL_VERSION, PROTOCOL_VERSION_OLM, VERSION
from aurum_iv.crypto import (
    ProtocolDowngradeError,
    ProtocolNegotiationError,
    ReplayDetectedError,
    TamperDetectedError,
    find_crypto_core_binary,
    olm_roundtrip_selftest,
    resolve_session_crypto_policy,
)
from tests.helpers import RelayTestCase


def _queued(test, recipient_vid):
    rows = test.db_rows(
        "SELECT msg_id, envelope_json FROM relay_envelopes WHERE recipient_vid = ? AND delivered = 0 ORDER BY seq",
        (recipient_vid,),
    )
    return [(r["msg_id"], json.loads(r["envelope_json"])) for r in rows]


class AeternumPolicyUnitTests(unittest.TestCase):
    def test_version_is_aeternum(self):
        # Lineage: aeternum-0.3 -> confluence-0.4 -> master-0.5 -> nativitas-0.6 -> unificatio-0.7 retains Aeternum Olm-default policy.
        self.assertTrue(
            any(tag in VERSION for tag in ("aeternum", "confluence", "master", "nativitas", "unificatio", "confluentia")),
            f"unexpected VERSION={VERSION}",
        )

    def test_default_policy_requires_olm_when_core_present(self):
        if find_crypto_core_binary() is None:
            raise unittest.SkipTest("crypto-core missing")
        p = resolve_session_crypto_policy()
        self.assertTrue(p.prefer_olm)
        self.assertTrue(p.require_olm)
        self.assertFalse(p.allow_legacy)
        self.assertEqual(p.default_wire_protocol, PROTOCOL_VERSION_OLM)


class AeternumAntiDowngradeTests(RelayTestCase):
    @classmethod
    def setUpClass(cls):
        if find_crypto_core_binary() is None:
            raise unittest.SkipTest("aurum-crypto-core binary not built")
        ok, detail = olm_roundtrip_selftest()
        if not ok:
            raise unittest.SkipTest(detail)

    def test_default_new_sessions_use_olm(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.assertTrue(a.require_olm)
        self.bind(a, b)
        a.send_text("aeternum-default")
        _, env = _queued(self, b.vid)[0]
        self.assertEqual(env["protocol"], PROTOCOL_VERSION_OLM)
        b.sync()
        self.assertIn("aeternum-default", [m.get("text") for m in b.list_messages()])

    def test_refuse_silent_downgrade_when_peer_has_no_olm(self):
        a = self.new_client("alice")  # Olm-required
        b = self.new_legacy_client("bob")  # no Olm publish
        self.bind(a, b)
        with self.assertRaises(ProtocolNegotiationError):
            a.send_text("should-not-fall-back")

    def test_reject_legacy_first_message_under_olm_required(self):
        a = self.new_legacy_client("alice")
        b = self.new_client("bob")  # Olm-required receiver
        self.bind(a, b)
        # Legacy sender may still emit aurum-iv/1 when allow_legacy=True; Olm-required
        # receiver must refuse the first legacy message (anti-downgrade).
        a.send_text("poison-legacy")
        _, env = _queued(self, b.vid)[0]
        self.assertEqual(env["protocol"], PROTOCOL_VERSION)
        with self.assertRaises(ProtocolDowngradeError):
            b.receive_envelope(env)
        res = b.sync()
        self.assertTrue(any(r["error"] == "ProtocolDowngradeError" for r in res["rejected"]))

    def test_established_olm_rejects_legacy_injection(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        a.send_text("bootstrap")
        b.sync()
        # Craft a fake legacy envelope claiming the same relationship/device ids.
        st = b.binding_status()["binding"]
        fake = {
            "protocol": PROTOCOL_VERSION,
            "msg_id": "msg_fake_legacy_" + secrets.token_hex(4),
            "relationship_id": st["relationship_id"],
            "sender_vid": a.vid,
            "sender_device_id": a.device_keys.device_id,
            "recipient_vid": b.vid,
            "recipient_device_id": b.device_keys.device_id,
            "header": {"dh_pub": "AAAA", "pn": 0, "n": 0},
            "ciphertext": "AAAA",
        }
        with self.assertRaises(ProtocolDowngradeError):
            b.receive_envelope(fake)

    def test_olm_out_of_order_and_recovery_after_tamper(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        a.send_text("warm")
        b.sync()
        for i in range(4):
            a.send_text(f"o{i}")
        envs = [e for _, e in _queued(self, b.vid)]
        order = [3, 1, 0, 2]
        got = [b.receive_envelope(envs[i])["payload"]["text"] for i in order]
        self.assertEqual(got, ["o3", "o1", "o0", "o2"])
        # Drain manually accepted envelopes so the next queued item is the fresh message.
        b.relay.request_json(
            "POST",
            "/v1/relay/ack",
            payload={"msg_ids": [e["msg_id"] for e in envs]},
            auth=b._auth_tuple(),
        )
        a.send_text("next")
        mid, env = _queued(self, b.vid)[0]
        self.assertEqual(env["olm"] and mid, mid)
        bad = copy.deepcopy(env)
        bad["msg_id"] = "msg_tamper_" + secrets.token_hex(4)
        raw = bytearray(__import__("base64").b64decode(bad["olm"]["ciphertext_b64"]))
        raw[len(raw) // 2] ^= 0xA5
        bad["olm"]["ciphertext_b64"] = __import__("base64").b64encode(bytes(raw)).decode()
        with self.assertRaises((TamperDetectedError, Exception)):
            b.receive_envelope(bad)
        self.assertEqual(b.receive_envelope(env)["payload"]["text"], "next")
        a.send_text("recovered")
        b.sync()
        self.assertIn("recovered", [m.get("text") for m in b.list_messages()])

    def test_malicious_empty_and_truncated_olm_blocks(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        a.send_text("seed")
        b.sync()
        a.send_text("target")
        _, env = _queued(self, b.vid)[0]
        for name, mutant in (
            ("empty ct", {**copy.deepcopy(env), "olm": {**env["olm"], "ciphertext_b64": ""}}),
            ("drop olm", {k: v for k, v in env.items() if k != "olm"}),
            ("bad type", {**copy.deepcopy(env), "olm": {**env["olm"], "message_type": 99}}),
        ):
            with self.subTest(name):
                with self.assertRaises(Exception):
                    b.receive_envelope(mutant)
        self.assertEqual(b.receive_envelope(env)["payload"]["text"], "target")
        with self.assertRaises(ReplayDetectedError):
            b.receive_envelope(env)
