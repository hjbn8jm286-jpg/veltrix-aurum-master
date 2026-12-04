"""E2EE tests: server blindness, tamper/replay/MITM, offline sync, attachments, key change."""
from __future__ import annotations

import copy
import http.client
import json
import secrets
import time
import unittest

from aurum_iv.client import AurumClient, RelayClientError
from aurum_iv.client.transport import RelayHTTPClient
from aurum_iv.crypto import (
    CryptoError,
    CryptoVerificationError,
    ReplayDetectedError,
    TamperDetectedError,
    b64d,
    b64e,
    ed25519_generate,
    ed25519_sign,
    http_auth_message,
    verify_peer_bundle,
    x25519_generate,
)
from tests.helpers import FAST_SCRYPT, RelayTestCase


def _queued(test, recipient_vid):
    rows = test.db_rows("SELECT msg_id, envelope_json FROM relay_envelopes WHERE recipient_vid = ? AND delivered = 0 ORDER BY seq", (recipient_vid,))
    return [(r["msg_id"], json.loads(r["envelope_json"])) for r in rows]


def _flip_b64(s: str) -> str:
    raw = bytearray(b64d(s))
    raw[len(raw) // 2] ^= 0x01
    return b64e(bytes(raw))


class ConfidentialityTests(RelayTestCase):
    def test_server_never_holds_plaintext_or_keys(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        marker = "ZEBRA-" + secrets.token_hex(12)
        att_marker = ("ATTACH-" + secrets.token_hex(12)).encode() * 40
        a.send_text(f"secret love note {marker}")
        a.send_letter(title=f"title {marker}", body=f"letter body {marker}")
        a.add_memory(title=f"mem {marker}", story=f"story {marker}")
        a.create_time_capsule(title="cap", message=f"capsule {marker}", unlock_at="2099-01-01T00:00:00Z")
        a.send_attachment(att_marker, filename=f"{marker}.txt", mime_type="text/plain", kind="file")
        res = b.sync()
        self.assertEqual(res["rejected"], [])
        # Positive control: the recipient really can read it.
        self.assertTrue(any(marker in (m.get("text") or "") for m in b.list_messages()))
        self.assertEqual(b.list_letters()[0]["body"], f"letter body {marker}")

        server_bytes = self.all_bytes_under(self.relay_dir)
        self.assertGreater(len(server_bytes), 1000)
        self.assertNotIn(marker.encode(), server_bytes)
        self.assertNotIn(att_marker[:40], server_bytes)
        # Not even the raw base64 of the plaintext should be there.
        self.assertNotIn(b64e(marker.encode()).encode(), server_bytes)
        # Queued envelopes expose ciphertext only (Olm or legacy wire shapes).
        for env in [e for _, e in _queued(self, a.vid)] + [e for _, e in _queued(self, b.vid)]:
            base = {"protocol", "msg_id", "relationship_id", "sender_vid", "sender_device_id", "recipient_vid", "recipient_device_id"}
            if env.get("protocol") == "aurum-iv/2" or "olm" in env:
                self.assertEqual(set(env) - {"olm"}, base)
                self.assertIn("ciphertext_b64", env["olm"])
            else:
                self.assertEqual(set(env) - {"x3dh_init"}, base | {"header", "ciphertext"})

    def test_scan_helper_is_not_vacuous(self):
        self.new_client("alice")
        planted = self.relay_dir / "planted.txt"
        planted.write_text("ZEBRA-CONTROL")
        self.assertIn(b"ZEBRA-CONTROL", self.all_bytes_under(self.relay_dir))

    def test_relay_refuses_plaintext_fields(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        a.send_text("x")
        _, env = _queued(self, b.vid)[0]
        bad = copy.deepcopy(env)
        bad["msg_id"] = "msg_plaintext_try"
        bad["text"] = "hello in the clear"
        with self.assertRaises(RelayClientError) as cm:
            a.relay.request_json("POST", "/v1/relay/send", payload=bad, auth=a._auth_tuple())
        self.assertEqual(cm.exception.code, "PLAINTEXT_FORBIDDEN")

    def test_local_storage_is_encrypted_at_rest(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        marker = "QUOKKA-" + secrets.token_hex(12)
        a.send_text(f"hello {marker}")
        a.send_attachment((marker.encode()) * 50, filename="n.bin", mime_type="application/octet-stream", kind="file")
        b.sync()
        self.assertTrue(any(marker in (m.get("text") or "") for m in b.list_messages()))
        for c in (a, b):
            data = self.all_bytes_under(c.data_dir)
            self.assertGreater(len(data), 1000)
            self.assertNotIn(marker.encode(), data, "plaintext found on client disk")
            self.assertNotIn(c.account_priv.hex().encode(), data)
            self.assertNotIn(b64e(c.account_priv).encode(), data, "account private key stored unencrypted")
            self.assertNotIn(c.device_keys.device_sig_priv_b64.encode(), data)
        # Wrong passphrase cannot open the local store.
        with self.assertRaises(Exception):
            AurumClient(a.data_dir, self.url, "wrong-passphrase-xyz", scrypt_n=FAST_SCRYPT)


class IntegrityReplayTests(RelayTestCase):
    """Legacy aurum-iv/1 integrity matrix — kept as migration/compat coverage.

    Default Aeternum path is Olm; Olm integrity is covered in test_aeternum_protocol /
    test_aurelia_olm_client. These tests explicitly opt into allow_legacy.
    """

    def _bound_pair_with_session(self):
        a, b = self.new_legacy_client("alice"), self.new_legacy_client("bob")
        self.bind(a, b)
        a.send_text("first")
        b.sync()
        b.send_text("reply")  # completes both ratchet directions
        a.sync()
        b.sync()  # drain delivery receipts so the relay queues are empty
        a.sync()
        self.assertEqual(_queued(self, a.vid) + _queued(self, b.vid), [])
        return a, b

    def test_tampered_ciphertext_and_headers_rejected_then_genuine_still_decrypts(self):
        a, b = self._bound_pair_with_session()
        a.send_text("second")
        _, env = _queued(self, b.vid)[0]
        variants = {}
        v = copy.deepcopy(env); v["ciphertext"] = _flip_b64(v["ciphertext"]); variants["ciphertext bit flip"] = v
        v = copy.deepcopy(env); v["header"]["n"] += 1; variants["counter altered"] = v
        v = copy.deepcopy(env); v["header"]["pn"] += 1; variants["pn altered"] = v
        v = copy.deepcopy(env); v["msg_id"] = "msg_other"; variants["msg_id altered"] = v
        v = copy.deepcopy(env); v["relationship_id"] = "rel_other"; variants["relationship altered"] = v
        v = copy.deepcopy(env); v["sender_device_id"] = "dev_other"; variants["sender device altered"] = v
        v = copy.deepcopy(env); v["header"]["dh_pub"] = b64e(x25519_generate()[1]); variants["dh_pub swapped"] = v
        v = copy.deepcopy(env); v["ciphertext"] = b64e(b"\x00" * 8); variants["truncated"] = v
        for name, bad in variants.items():
            with self.subTest(name):
                with self.assertRaises((CryptoError, KeyError, ValueError)):
                    b.receive_envelope(bad)
        # Tampering must not corrupt state: the genuine envelope still decrypts exactly once.
        out = b.receive_envelope(env)
        self.assertEqual(out["payload"]["text"], "second")

    def test_replay_of_valid_envelope_rejected(self):
        a, b = self._bound_pair_with_session()
        a.send_text("once only")
        _, env = _queued(self, b.vid)[0]
        b.receive_envelope(env)
        with self.assertRaises(ReplayDetectedError):
            b.receive_envelope(env)
        # Same ratchet slot with a fresh msg_id is also rejected (counter reuse).
        env2 = copy.deepcopy(env)
        env2["msg_id"] = "msg_" + secrets.token_hex(8)
        with self.assertRaises(CryptoError):
            b.receive_envelope(env2)
        self.assertEqual([m["text"] for m in b.list_messages() if m.get("text") == "once only"], ["once only"])

    def test_envelope_cannot_be_redirected_to_another_recipient_or_direction(self):
        a, b = self._bound_pair_with_session()
        a.send_text("for bob only")
        _, env = _queued(self, b.vid)[0]
        with self.assertRaises(CryptoError):
            a.receive_envelope(env)  # reflecting a message back to its sender

    def test_tampered_first_message_does_not_burn_one_time_prekey(self):
        a, b = self.new_legacy_client("alice"), self.new_legacy_client("bob")
        self.bind(a, b)
        a.send_text("initial")
        _, env = _queued(self, b.vid)[0]
        bad = copy.deepcopy(env); bad["ciphertext"] = _flip_b64(bad["ciphertext"])
        opks_before = set(b.device_keys.opks)
        with self.assertRaises(CryptoError):
            b.receive_envelope(bad)
        self.assertEqual(set(b.device_keys.opks), opks_before, "OPK was consumed by an unauthenticated message")
        self.assertEqual(b.receive_envelope(env)["payload"]["text"], "initial")

    def test_forward_secrecy_state_holds_no_old_message_keys(self):
        a, b = self._bound_pair_with_session()
        for i in range(3):
            a.send_text(f"m{i}")
        b.sync()
        state = b.store.load_ratchet(b.binding_status()["binding"]["relationship_id"], a.device_keys.device_id)
        self.assertEqual(state["mk_skipped"], {}, "no skipped message keys retained when messages arrive in order")

    def test_out_of_order_delivery_within_skip_window(self):
        a, b = self._bound_pair_with_session()
        for i in range(4):
            a.send_text(f"o{i}")
        envs = [e for _, e in _queued(self, b.vid)]
        order = [3, 1, 0, 2]
        got = [b.receive_envelope(envs[i])["payload"]["text"] for i in order]
        self.assertEqual(got, ["o3", "o1", "o0", "o2"])


class MitmAndKeyChangeTests(RelayTestCase):
    def _bundle_for(self, asker, target):
        resp = asker.relay.request_json("GET", f"/v1/prekeys/{target.vid}", auth=asker._auth_tuple())
        return resp["bundles"][0]

    def test_malicious_relay_substituting_prekeys_is_detected(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        good = self._bundle_for(a, b)
        verify_peer_bundle(b.vid, b64e(b.account_pub), good)  # control: genuine bundle verifies
        # 1. Swap the signed prekey for an attacker key (signature no longer matches).
        evil = copy.deepcopy(good); evil["spk_pub"] = b64e(x25519_generate()[1])
        with self.assertRaises(CryptoError):
            verify_peer_bundle(b.vid, b64e(b.account_pub), evil)
        # 2. Swap the identity DH key.
        evil = copy.deepcopy(good); evil["device_dh_pub"] = b64e(x25519_generate()[1])
        with self.assertRaises(CryptoError):
            verify_peer_bundle(b.vid, b64e(b.account_pub), evil)
        # 3. Attacker substitutes an entire, internally-consistent bundle from its own account.
        mallory = self.new_client("mallory")
        self.assertNotEqual(mallory.vid, b.vid)
        m_bundle = copy.deepcopy(mallory.device_keys.public_registration_payload())
        m_bundle["opk"] = None
        with self.assertRaises((CryptoError, KeyError)):
            verify_peer_bundle(b.vid, b64e(b.account_pub), m_bundle)
        # 4. Pinned account key mismatch.
        with self.assertRaises(CryptoError):
            verify_peer_bundle(b.vid, b64e(mallory.account_pub), good)

    def test_registering_someone_elses_vid_with_own_key_is_refused(self):
        a, mallory = self.new_client("alice"), self.new_client("mallory")
        payload = mallory.device_keys.public_registration_payload()
        payload["display_name"] = "fake alice"
        payload["vid"] = a.vid
        with self.assertRaises(RelayClientError) as cm:
            RelayHTTPClient(self.url).request_json("POST", "/v1/devices/register", payload=payload)
        self.assertIn(cm.exception.code, ("VID_MISMATCH", "INVALID_DEVICE_CERT", "ACCOUNT_KEY_CONFLICT"))
        self.assertEqual(len(self.db_rows("SELECT 1 FROM devices WHERE vid = ?", (a.vid,))), 1)

    def test_new_peer_device_raises_alert_and_resets_verification(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        a.mark_safety_verified()
        self.assertTrue(a.safety_number()["verified"])
        b2 = AurumClient(
            self.tmp / "bob_second_device",
            self.url,
            "second-device-pass",
            display_name="bob",
            device_label="Second",
            scrypt_n=FAST_SCRYPT,
            account_seed=(b.account_priv, b.account_pub),
        )
        self.assertEqual(b2.vid, b.vid)
        a.binding_status()
        alerts = a.store.list_security_alerts()
        self.assertTrue(any(x.get("type") == "peer_key_or_device_changed" for x in alerts), alerts)
        self.assertFalse(a.safety_number()["verified"], "verification must reset when peer devices change")

    def test_lost_device_revocation_is_immediate_and_total(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        lost = AurumClient(self.tmp / "bob_lost", self.url, "lost-device-pass", display_name="bob", device_label="Lost phone", scrypt_n=FAST_SCRYPT, account_seed=(b.account_priv, b.account_pub))
        lost.list_devices()  # works while active
        b.revoke_device(lost.device_keys.device_id)
        for call in (lost.list_devices, lost.binding_status, lost.sync):
            with self.assertRaises(RelayClientError) as cm:
                call()
            self.assertEqual(cm.exception.code, "DEVICE_REVOKED")
        # A cannot be tricked into delivering to the revoked device; the genuine device still works.
        a.binding_status()
        a.send_text("after revoke")
        b.sync()
        self.assertTrue(any(m.get("text") == "after revoke" for m in b.list_messages()))
        self.assertEqual(self.db_rows("SELECT 1 FROM relay_envelopes WHERE recipient_device_id = ?", (lost.device_keys.device_id,)), [])
        # The revoked device cannot re-register to come back.
        with self.assertRaises(RelayClientError):
            lost.register_on_relay()
        # Another account (not the owner) cannot revoke B's device.
        mallory = self.new_client("mallory")
        with self.assertRaises(RelayClientError):
            mallory.revoke_device(b.device_keys.device_id)


class RequestAuthTests(RelayTestCase):
    def _raw(self, method, path, headers, body=b""):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        try:
            conn.request(method, path, body=body, headers=headers)
            r = conn.getresponse()
            return r.status, json.loads(r.read().decode() or "{}")
        finally:
            conn.close()

    def _signed(self, client, method, path, body=b"", *, ts=None, nonce=None, priv=None, vid=None, dev=None):
        ts = str(ts if ts is not None else int(time.time()))
        nonce = nonce or secrets.token_hex(16)
        sig = ed25519_sign(priv or b64d(client.device_keys.device_sig_priv_b64), http_auth_message(method, path, ts, nonce, body))
        return {
            "X-Aurum-VID": vid or client.vid,
            "X-Aurum-Device-ID": dev or client.device_keys.device_id,
            "X-Aurum-Timestamp": ts,
            "X-Aurum-Nonce": nonce,
            "X-Aurum-Signature": b64e(sig),
        }

    def test_unauthenticated_forged_stale_and_replayed_requests_rejected(self):
        a = self.new_client("alice")
        mallory = self.new_client("mallory")
        path = "/v1/devices"
        # none
        st, body = self._raw("GET", path, {})
        self.assertEqual((st, body["error"]), (401, "AUTH_REQUIRED"))
        # control: valid
        st, _ = self._raw("GET", path, self._signed(a, "GET", path))
        self.assertEqual(st, 200)
        # forged: Mallory signs but claims to be Alice's device
        st, body = self._raw("GET", path, self._signed(a, "GET", path, priv=b64d(mallory.device_keys.device_sig_priv_b64)))
        self.assertEqual((st, body["error"]), (401, "INVALID_SIGNATURE"))
        # signature over a different path cannot be reused
        h = self._signed(a, "GET", "/v1/bindings/status")
        st, body = self._raw("GET", path, h)
        self.assertEqual((st, body["error"]), (401, "INVALID_SIGNATURE"))
        # stale timestamp
        st, body = self._raw("GET", path, self._signed(a, "GET", path, ts=int(time.time()) - 3600))
        self.assertEqual((st, body["error"]), (401, "TIMESTAMP_EXPIRED"))
        # replay of an identical signed request
        h = self._signed(a, "GET", path)
        self.assertEqual(self._raw("GET", path, h)[0], 200)
        st, body = self._raw("GET", path, h)
        self.assertEqual((st, body["error"]), (401, "REPLAYED_REQUEST"))
        # body tamper under a valid signature
        p2 = "/v1/prekeys/upload"
        good_body = json.dumps({"opks": []}).encode()
        h = self._signed(a, "POST", p2, good_body)
        st, body = self._raw("POST", p2, {**h, "Content-Type": "application/json"}, b'{"opks":[{"opk_id":999,"opk_pub":"AAAA"}]}')
        self.assertEqual((st, body["error"]), (401, "INVALID_SIGNATURE"))
        # unknown device
        st, body = self._raw("GET", path, self._signed(a, "GET", path, dev="dev_doesnotexist"))
        self.assertEqual((st, body["error"]), (401, "UNKNOWN_DEVICE"))

    def test_unauthorized_third_party_cannot_read_or_inject(self):
        a, b, c = self.new_client("alice"), self.new_client("bob"), self.new_client("carol")
        rel = self.bind(a, b)
        a.send_text("private")
        a.send_attachment(b"top secret bytes" * 10, filename="s.bin", mime_type="application/octet-stream", kind="file")
        att = [m for m in a.list_messages() if m.get("attachment")][0]["attachment"]
        # prekeys of a bound user are not available to outsiders
        with self.assertRaises(RelayClientError) as cm:
            c.relay.request_json("GET", f"/v1/prekeys/{a.vid}", auth=c._auth_tuple())
        self.assertEqual(cm.exception.code, "NOT_AUTHORIZED_PEER")
        # attachment download
        with self.assertRaises(RelayClientError) as cm:
            c.relay.get_bytes(f"/v1/attachments/{rel}/{att['attachment_id']}", auth=c._auth_tuple())
        self.assertEqual(cm.exception.code, "RELATIONSHIP_INACTIVE")
        # attachment upload into someone else's relationship
        with self.assertRaises(RelayClientError):
            c.relay.put_bytes(f"/v1/attachments/{rel}/att_evil0000000001", b"junk", auth=c._auth_tuple())
        # pull returns nothing of A/B
        pulled = c.relay.request_json("GET", "/v1/relay/pull?after_event_seq=0", auth=c._auth_tuple())
        self.assertEqual(pulled["envelopes"], [])
        # injecting an envelope as C into A-B relationship
        _, env = _queued(self, b.vid)[0]
        forged = copy.deepcopy(env); forged["msg_id"] = "msg_forged_by_c"
        with self.assertRaises(RelayClientError) as cm:
            c.relay.request_json("POST", "/v1/relay/send", payload=forged, auth=c._auth_tuple())
        self.assertEqual(cm.exception.code, "SENDER_MISMATCH")
        forged["sender_vid"], forged["sender_device_id"] = c.vid, c.device_keys.device_id
        with self.assertRaises(RelayClientError) as cm:
            c.relay.request_json("POST", "/v1/relay/send", payload=forged, auth=c._auth_tuple())
        self.assertIn(cm.exception.code, ("RELATIONSHIP_INACTIVE", "RECIPIENT_NOT_BOUND"))
        # C cannot even learn A's binding status
        self.assertFalse(c.binding_status()["bound"])
        self.assertEqual(len(self.db_rows("SELECT 1 FROM relay_envelopes WHERE msg_id = 'msg_forged_by_c'")), 0)


class OfflineSyncAndAttachmentTests(RelayTestCase):
    def test_offline_queue_then_ordered_catch_up_and_restart_persistence(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        for i in range(6):
            a.send_text(f"offline-{i}")
        # Bob "was offline": restart his process (new object, same encrypted store) before syncing.
        b2 = AurumClient(b.data_dir, self.url, "vault-pass-bob-123", scrypt_n=FAST_SCRYPT)
        self.assertEqual(b2.vid, b.vid)
        res = b2.sync()
        self.assertEqual(res["rejected"], [])
        self.assertEqual([m["text"] for m in b2.list_messages() if m["direction"] == "in"], [f"offline-{i}" for i in range(6)])
        # Queue drained on ACK
        self.assertEqual(self.db_rows("SELECT 1 FROM relay_envelopes WHERE recipient_vid = ? AND delivered = 0", (b.vid,)), [])
        # Conversation continues after restart; Alice sees delivery acknowledgement.
        b2.send_text("back online")
        a.sync()
        self.assertTrue(any(m.get("text") == "back online" for m in a.list_messages()))
        self.assertTrue(any(m["direction"] == "out" and m["delivery_status"] in ("delivered_to_peer", "read") for m in a.list_messages()))

    def test_encrypted_attachment_roundtrip_and_blob_tamper_detection(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        rel = self.bind(a, b)
        data = secrets.token_bytes(5000)
        a.send_attachment(data, filename="photo.jpg", mime_type="image/jpeg", kind="image", caption="us")
        b.sync()
        msg = [m for m in b.list_messages() if m.get("attachment")][0]
        self.assertEqual(b.fetch_and_decrypt_attachment(rel, msg["attachment"]), data)
        # Relay stores only ciphertext
        blobs = [p for p in self.relay_dir.rglob("*") if p.is_file() and p.suffix not in (".sqlite3", ".sqlite3-wal", ".sqlite3-shm")]
        self.assertTrue(blobs)
        for p in blobs:
            self.assertNotIn(data[:64], p.read_bytes())
        # A fresh device cache (no local copy) with a tampered relay blob must fail authentication.
        from aurum_iv.crypto import decrypt_attachment
        ct = b.sdk.drive.get_encrypted_blob(rel, msg["attachment"]["attachment_id"])
        bad = bytearray(ct); bad[len(bad) // 2] ^= 1
        with self.assertRaises(CryptoError):
            decrypt_attachment(bytes(bad), msg["attachment"], relationship_id=rel)
        with self.assertRaises(CryptoError):
            decrypt_attachment(ct, msg["attachment"], relationship_id="rel_other")
        # The relay rejects an upload whose declared hash does not match.
        with self.assertRaises(RelayClientError) as cm:
            a.relay.put_bytes(f"/v1/attachments/{rel}/att_mismatch00000001", b"abc", auth=a._auth_tuple(), extra_headers={"X-Aurum-Ciphertext-SHA256": "0" * 64})
        self.assertEqual(cm.exception.code, "SHA256_MISMATCH")

    def test_safety_numbers_match_on_both_sides_and_change_with_keys(self):
        a, b, c = self.new_client("alice"), self.new_client("bob"), self.new_client("carol")
        self.bind(a, b)
        sa, sb = a.safety_number(), b.safety_number()
        self.assertEqual(sa["raw"], sb["raw"])
        self.assertEqual(len(sa["raw"]), 60)
        self.assertTrue(sa["qr_svg"].startswith("<svg"))
        d = self.new_client("dave")
        self.bind(c, d)
        self.assertNotEqual(c.safety_number()["raw"], sa["raw"])


if __name__ == "__main__":
    unittest.main()
