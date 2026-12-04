"""Aurelia: vodozemac Olm preferred crypto-core tests + fuzz of legacy ratchet."""
from __future__ import annotations

import os
import secrets
import unittest

from aurum_iv.crypto import (
    DoubleRatchetSession,
    ReplayDetectedError,
    TamperDetectedError,
    VodozemacBridge,
    VodozemacUnavailable,
    find_crypto_core_binary,
    olm_roundtrip_selftest,
    x25519_generate,
)
from aurum_iv.crypto.primitives import b64e


class VodozemacPreferredBackendTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        ok, detail = olm_roundtrip_selftest()
        if not ok:
            raise unittest.SkipTest(f"aurum-crypto-core unavailable: {detail}")
        cls._detail = detail

    def test_binary_is_present_and_apache_sidecar_ping(self):
        self.assertIsNotNone(find_crypto_core_binary())
        b = VodozemacBridge()
        try:
            p = b.ping()
            self.assertEqual(p["impl"], "vodozemac")
            self.assertEqual(p["license"], "Apache-2.0")
            self.assertEqual(p["vodozemac_protocol"], "olm")
        finally:
            b.close()

    def test_olm_roundtrip_and_tamper_reject(self):
        b = VodozemacBridge()
        try:
            a = b.account_create(8)
            peer = b.account_create(8)
            otk = next(iter(peer["one_time_keys"].values()))
            s = b.session_outbound(a["account_pickle"], peer["identity"]["curve25519_b64"], otk)
            e = b.encrypt(s["session_pickle"], b"aurelia-secret")
            ib = b.session_inbound(
                peer["account_pickle"],
                a["identity"]["curve25519_b64"],
                int(e["message_type"]),
                e["message_b64"],
            )
            import base64

            self.assertEqual(base64.b64decode(ib["plaintext_b64"]), b"aurelia-secret")
            # reply + decrypt
            e2 = b.encrypt(ib["session_pickle"], b"ack")
            d = b.decrypt(e["session_pickle"], int(e2["message_type"]), e2["message_b64"])
            self.assertEqual(base64.b64decode(d["plaintext_b64"]), b"ack")
            # bit flip must fail
            raw = bytearray(base64.b64decode(e2["message_b64"]))
            raw[len(raw) // 2] ^= 0x5A
            with self.assertRaises(Exception):
                b.decrypt(e["session_pickle"], int(e2["message_type"]), base64.b64encode(bytes(raw)).decode())
        finally:
            b.close()

    def test_out_of_order_olm_messages(self):
        b = VodozemacBridge()
        try:
            a = b.account_create(4)
            peer = b.account_create(4)
            otk = next(iter(peer["one_time_keys"].values()))
            s = b.session_outbound(a["account_pickle"], peer["identity"]["curve25519_b64"], otk)
            msgs = []
            sp = s["session_pickle"]
            for i in range(5):
                e = b.encrypt(sp, f"m{i}".encode())
                sp = e["session_pickle"]
                msgs.append(e)
            # establish inbound with first prekey message
            ib = b.session_inbound(
                peer["account_pickle"],
                a["identity"]["curve25519_b64"],
                int(msgs[0]["message_type"]),
                msgs[0]["message_b64"],
            )
            sp_b = ib["session_pickle"]
            # deliver remaining out of order: 3,1,2,4
            order = [3, 1, 2, 4]
            got = []
            for i in order:
                d = b.decrypt(sp_b, int(msgs[i]["message_type"]), msgs[i]["message_b64"])
                sp_b = d["session_pickle"]
                import base64

                got.append(base64.b64decode(d["plaintext_b64"]).decode())
            self.assertEqual(got, ["m3", "m1", "m2", "m4"])
        finally:
            b.close()


class LegacyRatchetFuzzTests(unittest.TestCase):
    """Property-ish fuzz: random tampering must never decrypt; genuine message still works after failures."""

    def _fresh_pair(self):
        sk = secrets.token_bytes(32)
        bob_dh_priv, bob_dh_pub = x25519_generate()
        alice = DoubleRatchetSession.init_alice(
            shared_secret=sk,
            bob_ratchet_pub=bob_dh_pub,
            relationship_id="rel_fuzz",
            local_vid="vid:a",
            local_device_id="dev_a",
            peer_vid="vid:b",
            peer_device_id="dev_b",
        )
        bob = DoubleRatchetSession.init_bob(
            shared_secret=sk,
            bob_ratchet_priv=bob_dh_priv,
            bob_ratchet_pub=bob_dh_pub,
            relationship_id="rel_fuzz",
            local_vid="vid:b",
            local_device_id="dev_b",
            peer_vid="vid:a",
            peer_device_id="dev_a",
        )
        return alice, bob

    def test_random_bit_flips_never_decrypt_and_do_not_poison_state(self):
        alice, bob = self._fresh_pair()
        env = alice.encrypt(b"canon", msg_id="msg_canon_1")
        rng = secrets.SystemRandom()
        for i in range(64):
            bad = dict(env)
            ct = bytearray(__import__("base64").b64decode(env["ciphertext"]))
            if not ct:
                continue
            ct[rng.randrange(len(ct))] ^= 1 << rng.randrange(8)
            bad["ciphertext"] = b64e(bytes(ct))
            bad["msg_id"] = f"msg_bad_{i}"
            with self.assertRaises(Exception):
                bob.decrypt(bad)
        # genuine still decrypts exactly once
        self.assertEqual(bob.decrypt(env), b"canon")
        with self.assertRaises(ReplayDetectedError):
            bob.decrypt(env)

    def test_header_mutation_matrix(self):
        alice, bob = self._fresh_pair()
        env = alice.encrypt(b"hdr", msg_id="msg_hdr")
        mutants = []
        m = dict(env); m["header"] = dict(env["header"]); m["header"]["n"] = env["header"]["n"] + 7; mutants.append(m)
        m = dict(env); m["header"] = dict(env["header"]); m["header"]["pn"] = env["header"]["pn"] + 3; mutants.append(m)
        m = dict(env); m["msg_id"] = "msg_other"; mutants.append(m)
        m = dict(env); m["relationship_id"] = "rel_x"; mutants.append(m)
        for bad in mutants:
            with self.assertRaises(Exception):
                bob.decrypt(bad)
        self.assertEqual(bob.decrypt(env), b"hdr")


if __name__ == "__main__":
    unittest.main()
