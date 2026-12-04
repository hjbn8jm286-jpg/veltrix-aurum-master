"""End-to-end client messaging over preferred vodozemac Olm (aurum-iv/2)."""
from __future__ import annotations

import copy
import json
import secrets
import unittest

from aurum_iv import PROTOCOL_VERSION_OLM
from aurum_iv.crypto import ReplayDetectedError, TamperDetectedError, find_crypto_core_binary, olm_roundtrip_selftest
from tests.helpers import RelayTestCase


def _queued(test, recipient_vid):
    rows = test.db_rows(
        "SELECT msg_id, envelope_json FROM relay_envelopes WHERE recipient_vid = ? AND delivered = 0 ORDER BY seq",
        (recipient_vid,),
    )
    return [(r["msg_id"], json.loads(r["envelope_json"])) for r in rows]


class AureliaOlmClientPathTests(RelayTestCase):
    @classmethod
    def setUpClass(cls):
        if find_crypto_core_binary() is None:
            raise unittest.SkipTest("aurum-crypto-core binary not built")
        ok, detail = olm_roundtrip_selftest()
        if not ok:
            raise unittest.SkipTest(detail)

    def test_olm_text_roundtrip_and_protocol_marker(self):
        a = self.new_client("alice")
        b = self.new_client("bob")
        self.bind(a, b)
        marker = "OLM-" + secrets.token_hex(8)
        a.send_text(f"hello {marker}")
        _, env = _queued(self, b.vid)[0]
        self.assertEqual(env["protocol"], PROTOCOL_VERSION_OLM)
        self.assertIn("olm", env)
        self.assertNotIn("ciphertext", env)
        res = b.sync()
        self.assertEqual(res["rejected"], [])
        texts = [m.get("text") for m in b.list_messages()]
        self.assertIn(f"hello {marker}", texts)
        state = b.store.load_ratchet(b.binding_status()["binding"]["relationship_id"], a.device_keys.device_id)
        self.assertEqual(state.get("backend"), "olm")

    def test_olm_bidirectional_and_attachment(self):
        a = self.new_client("alice")
        b = self.new_client("bob")
        self.bind(a, b)
        a.send_text("ping")
        b.sync()
        b.send_text("pong")
        a.sync()
        blob = b"aurelia-attachment-" + secrets.token_bytes(64)
        a.send_attachment(blob, filename="note.bin", mime_type="application/octet-stream", kind="file")
        b.sync()
        msgs = [m for m in b.list_messages() if m.get("kind") == "attachment"]
        self.assertTrue(msgs)
        pt = b.fetch_and_decrypt_attachment(b.binding_status()["binding"]["relationship_id"], msgs[0]["attachment"])
        self.assertEqual(pt, blob)

    def test_olm_tamper_and_replay_rejected(self):
        a = self.new_client("alice")
        b = self.new_client("bob")
        self.bind(a, b)
        a.send_text("first")
        b.sync()
        a.send_text("second")
        _, env = _queued(self, b.vid)[0]
        bad = copy.deepcopy(env)
        raw = bytearray(__import__("base64").b64decode(bad["olm"]["ciphertext_b64"]))
        raw[len(raw) // 2] ^= 0x5A
        bad["olm"]["ciphertext_b64"] = __import__("base64").b64encode(bytes(raw)).decode()
        with self.assertRaises((TamperDetectedError, Exception)):
            b.receive_envelope(bad)
        out = b.receive_envelope(env)
        self.assertEqual(out["payload"]["text"], "second")
        with self.assertRaises(ReplayDetectedError):
            b.receive_envelope(env)

    def test_explicit_legacy_compat_path_still_works(self):
        a = self.new_legacy_client("alice")
        b = self.new_legacy_client("bob")
        self.bind(a, b)
        a.send_text("legacy path")
        _, env = _queued(self, b.vid)[0]
        self.assertEqual(env["protocol"], "aurum-iv/1")
        self.assertIn("ciphertext", env)
        b.sync()
        self.assertIn("legacy path", [m.get("text") for m in b.list_messages()])
