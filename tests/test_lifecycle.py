"""Lifecycle tests: unbind/revocation, rebind isolation, encrypted backup, Romantica features, SDK isolation, UI API."""
from __future__ import annotations

import base64
import copy
import json
import threading
import unittest
import urllib.request
from pathlib import Path

from aurum_iv import SECURITY_POSTURE
from aurum_iv.client import AurumClient, RelayClientError
from aurum_iv.crypto import CryptoError, TamperDetectedError, b64e
from aurum_iv.sdk_bridge import FORBIDDEN_CAPABILITIES, IsolationViolationError, VPackageBridge, VPermissionBridge, VeltrixBridgeContext
from aurum_iv.ui.web_app import create_client_web_server
from tests.helpers import FAST_SCRYPT, ROOT, RelayTestCase


class UnbindTests(RelayTestCase):
    def test_unilateral_unbind_revokes_everything_immediately(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        rel = self.bind(a, b)
        a.send_text("hi")
        b.sync()
        a.send_attachment(b"blob" * 100, filename="f.bin", mime_type="application/octet-stream", kind="file")
        att = [m for m in a.list_messages() if m.get("attachment")][0]["attachment"]
        a.send_text("undelivered at unbind time")
        # Capture a perfectly valid envelope from B's session BEFORE unbinding (Olm or legacy).
        from aurum_iv.crypto import DoubleRatchetSession, OlmRatchetSession

        raw_state = b.store.load_ratchet(rel, a.device_keys.device_id)
        if raw_state.get("backend") == "olm":
            olm_sess = OlmRatchetSession.from_dict(raw_state, b._olm_bridge)
            stale_env = olm_sess.encrypt(b'{"kind":"text","text":"late"}', msg_id="msg_stale_after_unbind")
        else:
            sess = DoubleRatchetSession.from_dict(raw_state)
            stale_env = sess.encrypt(b'{"kind":"text","text":"late"}', msg_id="msg_stale_after_unbind")

        res = a.unbind()  # only ONE side acts
        self.assertEqual(res["relationship_id"], rel)
        self.assertFalse(a.binding_status()["bound"])
        self.assertFalse(b.binding_status()["bound"], "peer must be unbound without taking any action")
        # Future communication is refused by the relay for the peer.
        with self.assertRaises(RelayClientError) as cm:
            b.relay.request_json("POST", "/v1/relay/send", payload=stale_env, auth=b._auth_tuple())
        self.assertEqual(cm.exception.code, "RELATIONSHIP_INACTIVE")
        with self.assertRaises(RuntimeError):
            b.send_text("anyone there?")
        # Shared space (attachments) access revoked for both former members.
        for c in (a, b):
            with self.assertRaises(RelayClientError) as cm:
                c.relay.get_bytes(f"/v1/attachments/{rel}/{att['attachment_id']}", auth=c._auth_tuple())
            self.assertEqual(cm.exception.code, "RELATIONSHIP_INACTIVE")
        # Prekey bundles are no longer served.
        with self.assertRaises(RelayClientError):
            b.relay.request_json("GET", f"/v1/prekeys/{a.vid}", auth=b._auth_tuple())
        # Server queue and ciphertext blobs for the relationship are purged.
        self.assertEqual(self.db_rows("SELECT 1 FROM relay_envelopes WHERE relationship_id = ?", (rel,)), [])
        self.assertEqual(self.db_rows("SELECT 1 FROM relay_attachments WHERE relationship_id = ?", (rel,)), [])
        self.assertEqual(self.db_rows("SELECT 1 FROM active_bindings"), [])
        # The peer is told through a security event.
        b.sync()
        self.assertTrue(any(x.get("type") == "relationship_unbound" for x in b.store.list_security_alerts()))
        # Late delivery of a pre-unbind envelope to the local client is also refused.
        with self.assertRaises(CryptoError):
            b.receive_envelope(stale_env)

    def test_rebind_creates_new_relationship_and_isolated_session(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        old = self.bind(a, b)
        a.send_text("old chapter")
        b.sync()
        b.add_memory(title="old memory", story="belongs to old relationship")
        a.sync()
        old_ratchet = b.store.load_ratchet(old, a.device_keys.device_id)
        self.assertIsNotNone(old_ratchet)
        a.unbind()
        b.binding_status()
        new = self.bind(b, a)  # reversed roles for good measure
        self.assertNotEqual(old, new)
        # No automatic migration of private data into the new relationship.
        self.assertEqual(b.list_messages(new), [])
        self.assertEqual(b.list_memories(new), [])
        self.assertEqual(a.list_messages(new), [])
        self.assertEqual(a.list_letters(new), [])
        self.assertEqual(a.list_time_capsules(new), [])
        self.assertEqual(self.new_constellation_stars(b, new), 0)
        # Fresh cryptographic session: no ratchet state yet for the new relationship.
        self.assertIsNone(b.store.load_ratchet(new, a.device_keys.device_id))
        b.send_text("new chapter")
        a.sync()
        self.assertEqual([m["text"] for m in a.list_messages(new)], ["new chapter"])
        new_ratchet = b.store.load_ratchet(new, a.device_keys.device_id)
        if "rk" in new_ratchet and "rk" in old_ratchet:
            self.assertNotEqual(new_ratchet["rk"], old_ratchet["rk"])
            self.assertNotEqual(new_ratchet["dhs_pub"], old_ratchet["dhs_pub"])
        else:
            self.assertNotEqual(new_ratchet, old_ratchet)
            self.assertNotEqual(new_ratchet.get("relationship_id"), old_ratchet.get("relationship_id"))
        # Old and new constellation identities differ.
        self.assertNotEqual(b.get_constellation(old)["catalog_code"], b.get_constellation(new)["catalog_code"])

    @staticmethod
    def new_constellation_stars(c, rel):
        return len(c.get_constellation(rel)["memory_stars"])


class BackupTests(RelayTestCase):
    def test_encrypted_backup_restore_and_failure_modes(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        rel = self.bind(a, b)
        marker = "OTTER-pinecone-7781"
        a.send_text(marker)
        b.sync()
        bundle = b.export_backup("correct horse battery", scrypt_n=FAST_SCRYPT)
        self.assertNotIn(marker.encode(), bundle)
        self.assertNotIn(b64e(b.account_priv).encode(), bundle)
        restored, counts = AurumClient.restore_from_backup(
            data_dir=self.tmp / "restored",
            relay_url=self.url,
            new_vault_passphrase="brand-new-vault-pass",
            backup_passphrase="correct horse battery",
            backup_bytes=bundle,
            scrypt_n=FAST_SCRYPT,
        )
        self.assertEqual(restored.vid, b.vid)
        self.assertEqual([m.get("text") for m in restored.list_messages(rel)], [marker])
        self.assertGreater(sum(counts.values()), 0)
        # Wrong passphrase and tampered bundles are refused.
        with self.assertRaises(CryptoError):
            AurumClient.restore_from_backup(data_dir=self.tmp / "r2", relay_url=self.url, new_vault_passphrase="x" * 12, backup_passphrase="wrong passphrase!", backup_bytes=bundle, scrypt_n=FAST_SCRYPT)
        env = json.loads(bundle)
        ct = bytearray(base64.b64decode(env["ciphertext"])); ct[10] ^= 1
        env["ciphertext"] = base64.b64encode(bytes(ct)).decode()
        with self.assertRaises(CryptoError):
            AurumClient.restore_from_backup(data_dir=self.tmp / "r3", relay_url=self.url, new_vault_passphrase="x" * 12, backup_passphrase="correct horse battery", backup_bytes=json.dumps(env).encode(), scrypt_n=FAST_SCRYPT)
        env = json.loads(bundle); env["header"]["created_at"] = "2000-01-01T00:00:00Z"  # header is AAD
        with self.assertRaises(CryptoError):
            AurumClient.restore_from_backup(data_dir=self.tmp / "r4", relay_url=self.url, new_vault_passphrase="x" * 12, backup_passphrase="correct horse battery", backup_bytes=json.dumps(env).encode(), scrypt_n=FAST_SCRYPT)
        env = json.loads(bundle); env["header"]["scrypt_n"] = 2**30  # hostile KDF cost is bounded
        with self.assertRaises(TamperDetectedError):
            AurumClient.restore_from_backup(data_dir=self.tmp / "r5", relay_url=self.url, new_vault_passphrase="x" * 12, backup_passphrase="correct horse battery", backup_bytes=json.dumps(env).encode(), scrypt_n=FAST_SCRYPT)
        with self.assertRaises(ValueError):
            b.export_backup("short", scrypt_n=FAST_SCRYPT)

    def test_restored_device_continues_the_conversation(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)
        a.send_text("before")
        b.sync()
        b.send_text("ack")
        a.sync()
        bundle = b.export_backup("correct horse battery", scrypt_n=FAST_SCRYPT)
        restored, _ = AurumClient.restore_from_backup(data_dir=self.tmp / "restored", relay_url=self.url, new_vault_passphrase="brand-new-vault-pass", backup_passphrase="correct horse battery", backup_bytes=bundle, scrypt_n=FAST_SCRYPT)
        a.send_text("after restore")
        res = restored.sync()
        self.assertEqual(res["rejected"], [])
        self.assertTrue(any(m.get("text") == "after restore" for m in restored.list_messages()))


class RomanticaFeatureTests(RelayTestCase):
    def setUp(self):
        super().setUp()
        self.a, self.b = self.new_client("alice"), self.new_client("bob")
        self.rel = self.bind(self.a, self.b)

    def test_letters_immediate_and_scheduled_are_labelled_honestly(self):
        self.a.send_letter(title="now", body="read me", stationery="gilded_folio", handwriting_svg="<svg/>")
        self.a.send_letter(title="later", body="not yet", deliver_at="2099-01-01T00:00:00Z")
        self.a.send_letter(title="earlier", body="already due", deliver_at="2000-01-01T00:00:00Z")
        self.b.sync()
        by_title = {l["title"]: l for l in self.b.list_letters()}
        self.assertEqual(by_title["now"]["body"], "read me")
        self.assertEqual(by_title["now"]["stationery"], "gilded_folio")
        self.assertTrue(by_title["later"]["locked_until_delivery"])
        self.assertEqual(by_title["later"]["body"], "")
        self.assertEqual(by_title["later"]["schedule_mode"], "client_scheduled_hide")
        self.assertFalse(by_title["earlier"]["locked_until_delivery"])
        self.assertEqual(by_title["earlier"]["body"], "already due")
        # Sender can always read their own letters.
        self.assertEqual({l["title"]: l for l in self.a.list_letters()}["later"]["body"], "not yet")

    def test_time_capsule_gating_and_no_false_crypto_claim(self):
        cap = self.a.create_time_capsule(title="t", message="open in 2099", unlock_at="2099-06-01T00:00:00Z")
        self.assertEqual(cap["lock_mode"], "client_scheduled_hide")
        self.assertIn("NOT cryptographic", cap["honest_security_note"])
        self.b.sync()
        before = self.b.list_time_capsules(now_override="2098-01-01T00:00:00Z")[0]
        after = self.b.list_time_capsules(now_override="2099-06-02T00:00:00Z")[0]
        self.assertFalse(before["unlocked"]); self.assertIsNone(before["message"])
        self.assertTrue(after["unlocked"]); self.assertEqual(after["message"], "open in 2099")

    def test_memories_and_constellation(self):
        c0 = self.a.get_constellation(self.rel)
        self.assertTrue(c0["bound"])
        self.assertEqual(self.a.get_constellation(self.rel)["catalog_code"], c0["catalog_code"], "deterministic per binding")
        self.assertEqual(self.b.get_constellation(self.rel)["catalog_code"], c0["catalog_code"], "both sides see the same pair-star identity")
        m = self.a.add_memory(title="first walk", story="rain", memory_type="story", memory_date="2026-01-02", star_in_constellation=True)
        self.b.sync()
        self.assertEqual([x["title"] for x in self.b.list_memories()], ["first walk"])
        self.assertEqual(len(self.b.get_constellation(self.rel)["memory_stars"]), 1)
        self.b.toggle_constellation_star(m["memory_id"], False)
        self.a.sync()
        self.assertEqual(len(self.a.get_constellation(self.rel)["memory_stars"]), 0)

    def test_quiet_space_defaults_have_no_surveillance_or_gamification(self):
        p = self.a.get_quiet_prefs()
        self.assertFalse(p["read_receipts_enabled"])
        self.assertFalse(p["presence_opt_in"])
        for banned in ("streak", "score", "online_status", "ads", "feed", "badge"):
            self.assertFalse([k for k in p if banned in k], f"quiet prefs must not contain '{banned}' features")
        self.a.send_text("ping")
        self.b.sync()
        mid = [m for m in self.b.list_messages() if m.get("text") == "ping"][0]["msg_id"]
        self.assertIsNone(self.b.send_read_receipt(mid), "read receipts are off by default")
        saved = self.a.update_quiet_prefs({"quiet_hours": {"enabled": True, "start": "22:00", "end": "07:30"}})
        self.assertEqual(saved["quiet_hours"]["enabled"], True)
        self.assertEqual(saved["quiet_hours"]["start"], "22:00")
        self.assertEqual(saved["quiet_hours"]["end"], "07:30")
        self.b.update_quiet_prefs({"read_receipts_enabled": True})
        self.assertIsNotNone(self.b.send_read_receipt(mid))
        self.a.sync()
        self.assertEqual([m["delivery_status"] for m in self.a.list_messages() if m.get("text") == "ping"], ["read"])
        # Presence is opt-in only
        self.assertEqual(self.db_rows("SELECT presence_opt_in FROM devices WHERE vid = ?", (self.a.vid,))[0]["presence_opt_in"], 0)

    def test_local_search_is_local_and_finds_decrypted_text(self):
        self.a.send_text("the lighthouse at dusk")
        self.b.sync()
        self.assertEqual(len(self.b.search_local_messages("lighthouse")), 1)
        self.assertEqual(self.b.search_local_messages("nonexistent-term"), [])


class SdkIsolationTests(RelayTestCase):
    def test_forbidden_capabilities_fail_closed(self):
        perms = VPermissionBridge()
        for cap in ("memory.write", "memory.sync.shared_md", "memory.sync.notion", "agent.invoke", "ai.third_party_upload"):
            self.assertIn(cap, FORBIDDEN_CAPABILITIES)
            with self.assertRaises(IsolationViolationError):
                perms.require(cap)
        with self.assertRaises(PermissionError):
            perms.require("some.unknown.capability")
        ctx = VeltrixBridgeContext(self.tmp / "ctx")
        for target in ("shared_md", "notion", "vmemory"):
            with self.assertRaises(IsolationViolationError):
                ctx.forbid_external_memory_sync(target)

    def test_vdrive_blocks_path_traversal(self):
        ctx = VeltrixBridgeContext(self.tmp / "ctx2")
        p = ctx.drive.put_encrypted_blob("rel_1", "../../escape", b"x")
        self.assertTrue(str(p.resolve()).startswith(str((self.tmp / "ctx2" / "vdrive").resolve())))
        self.assertFalse((self.tmp / "escape.enc").exists())

    def test_manifest_is_honest_and_isolated(self):
        m = VPackageBridge().load_manifest()
        self.assertEqual(m["id"], "aurum-iv")
        self.assertEqual(m["runtime"], "host-bridge")
        self.assertEqual(SECURITY_POSTURE["runtime"], "host-bridge")
        self.assertIs(SECURITY_POSTURE["hardware_hsm"], False)
        self.assertIs(SECURITY_POSTURE["production_clearance"], False)
        self.assertEqual(SECURITY_POSTURE["independent_audit"], "not_performed")
        for cap in ("memory.write", "agent.invoke"):
            self.assertNotIn(cap, m["permissions"])
        text = json.dumps(m).lower()
        self.assertNotIn("resonance", text)
        self.assertIn("aurum iv", text)

    def test_no_forbidden_sinks_in_source(self):
        """Static guard: the app never imports network clients for third-party AI or writes to shared memory files."""
        import re

        bad = re.compile(r"(SHARED\.md|api\.openai\.com|anthropic\.com|notion\.so|V-Memory|memory/SHARED)", re.I)
        offenders = []
        for p in (ROOT / "aurum_iv").rglob("*.py"):
            if p.name == "sdk_bridge.py":
                continue  # contains the deny-list strings
            for i, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1):
                if bad.search(line):
                    offenders.append(f"{p.relative_to(ROOT)}:{i}: {line.strip()}")
        self.assertEqual(offenders, [])

    def test_public_artifacts_do_not_use_old_codename(self):
        offenders = []
        for p in list((ROOT / "aurum_iv").rglob("*")) + [ROOT / "manifests" / "aurum-iv.manifest.json", ROOT / "README.md"]:
            if p.is_file() and p.suffix in (".py", ".json", ".html", ".css", ".js", ".md"):
                if "resonance" in p.read_text(encoding="utf-8", errors="ignore").lower():
                    offenders.append(str(p.relative_to(ROOT)))
        self.assertEqual(offenders, [], "old codename must not appear in shipped product files")


class UiServerTests(RelayTestCase):
    def test_ui_http_api_drives_real_encrypted_exchange(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        sa = create_client_web_server(a, "127.0.0.1", 0)
        sb = create_client_web_server(b, "127.0.0.1", 0)
        for s in (sa, sb):
            threading.Thread(target=s.serve_forever, daemon=True).start()
        self.addCleanup(lambda: (sa.shutdown(), sb.shutdown(), sa.server_close(), sb.server_close()))
        ua, ub = f"http://127.0.0.1:{sa.server_address[1]}", f"http://127.0.0.1:{sb.server_address[1]}"

        def call(base, path, body=None):
            req = urllib.request.Request(base + path, data=None if body is None else json.dumps(body).encode(), headers={"Content-Type": "application/json"}, method="GET" if body is None else "POST")
            with urllib.request.urlopen(req, timeout=20) as r:
                return r.headers, r.read()

        for path, ctype in (("/", "text/html"), ("/css/aurum.css", "text/css"), ("/js/app.js", "javascript")):
            h, body = call(ua, path)
            self.assertIn(ctype, h["Content-Type"])
            self.assertGreater(len(body), 500)
        index = call(ua, "/")[1].decode()
        self.assertIn("AURUM IV", index)
        self.assertNotIn("resonance", index.lower())
        inv = json.loads(call(ua, "/api/binding/invite", {"ttl_hours": 1})[1])
        json.loads(call(ub, "/api/binding/accept", {"invite_code": inv["invite_code"], "invite_token": inv["invite_token"]})[1])
        json.loads(call(ua, "/api/binding/confirm", {"invite_id": inv["invite_id"], "expected_invitee_vid": b.vid})[1])
        json.loads(call(ua, "/api/messages/text", {"text": "via the UI api"})[1])
        state = json.loads(call(ub, "/api/state")[1])  # state refresh syncs
        self.assertTrue(state["binding_status"]["bound"])
        self.assertEqual([m["text"] for m in state["messages"]], ["via the UI api"])
        self.assertEqual(len(state["safety_number"]["raw"]), 60)
        self.assertEqual(set(state["themes"]), {"cosmos", "aurora", "eternity", "serenity"})
        # path traversal is refused by the static handler
        try:
            call(ua, "/..%2f..%2fREADME.md")
            self.fail("traversal not refused")
        except urllib.error.HTTPError as exc:
            self.assertEqual(exc.code, 404)
        # attachment endpoint streams decrypted bytes only to the local owner
        payload = base64.b64encode(b"\x89PNG-fake-image" * 20).decode()
        json.loads(call(ua, "/api/messages/attachment", {"data_b64": payload, "filename": "x.png", "mime_type": "image/png", "kind": "image"})[1])
        st2 = json.loads(call(ub, "/api/state")[1])
        mid = [m for m in st2["messages"] if m.get("attachment")][0]["msg_id"]
        h, raw = call(ub, f"/api/attachment?msg_id={mid}")
        self.assertEqual(raw, b"\x89PNG-fake-image" * 20)


class UiLocalOriginHardeningTests(RelayTestCase):
    def setUp(self):
        super().setUp()
        self.a, self.b = self.new_client("alice"), self.new_client("bob")
        self.bind(self.a, self.b)
        self.ui = create_client_web_server(self.a, "127.0.0.1", 0)
        threading.Thread(target=self.ui.serve_forever, daemon=True).start()
        self.addCleanup(lambda: (self.ui.shutdown(), self.ui.server_close()))
        self.port_ui = self.ui.server_address[1]

    def _raw(self, method, path, headers=None, body=b""):
        import http.client

        conn = http.client.HTTPConnection("127.0.0.1", self.port_ui, timeout=10)
        try:
            conn.putrequest(method, path, skip_host=True)
            hdrs = {"Host": f"127.0.0.1:{self.port_ui}", **(headers or {})}
            for k, v in hdrs.items():
                conn.putheader(k, v)
            conn.putheader("Content-Length", str(len(body)))
            conn.endheaders(body)
            r = conn.getresponse()
            return r.status, dict(r.getheaders()), r.read()
        finally:
            conn.close()

    def test_cross_site_simple_post_cannot_send_or_unbind(self):
        body = json.dumps({"text": "forged by a website"}).encode()
        # CORS-"simple" request a hostile web page can fire without preflight
        st, _, _ = self._raw("POST", "/api/messages/text", {"Content-Type": "text/plain"}, body)
        self.assertEqual(st, 415)
        st, _, _ = self._raw("POST", "/api/binding/unbind", {"Content-Type": "application/x-www-form-urlencoded"}, b"{}")
        self.assertEqual(st, 415)
        # JSON from a foreign origin (would only reach us after a successful preflight, which we never grant)
        st, _, _ = self._raw("POST", "/api/messages/text", {"Content-Type": "application/json", "Origin": "http://evil.example"}, body)
        self.assertEqual(st, 403)
        # DNS rebinding: attacker hostname resolving to 127.0.0.1
        st, _, _ = self._raw("GET", "/api/state", {"Host": f"evil.example:{self.port_ui}"})
        self.assertEqual(st, 403)
        st, _, _ = self._raw("POST", "/api/messages/text", {"Host": "evil.example", "Content-Type": "application/json"}, body)
        self.assertEqual(st, 403)
        # No side effects happened.
        self.assertEqual(self.a.list_messages(), [])
        self.assertTrue(self.a.binding_status()["bound"])
        # Legit same-origin JSON still works.
        st, _, _ = self._raw("POST", "/api/messages/text", {"Content-Type": "application/json", "Origin": f"http://127.0.0.1:{self.port_ui}"}, body)
        self.assertEqual(st, 200)

    def test_hostile_attachment_type_is_never_rendered_inline(self):
        html = b"<script>fetch('/api/binding/unbind',{method:'POST'})</script>"
        self.b.send_attachment(html, filename="x.html", mime_type="text/html", kind="file")
        self.b.send_attachment(b"<svg xmlns='http://www.w3.org/2000/svg' onload='alert(1)'/>", filename="x.svg", mime_type="image/svg+xml", kind="image")
        self.a.sync()
        msgs = [m for m in self.a.list_messages() if m.get("attachment")]
        self.assertEqual(len(msgs), 2)
        for m in msgs:
            st, h, raw = self._raw("GET", f"/api/attachment?msg_id={m['msg_id']}")
            self.assertEqual(st, 200)
            low = {k.lower(): v for k, v in h.items()}
            self.assertEqual(low["content-type"], "application/octet-stream")
            self.assertIn("attachment", low["content-disposition"])
            self.assertEqual(low["x-content-type-options"], "nosniff")
            self.assertIn("sandbox", low["content-security-policy"])
        st, h, _ = self._raw("GET", "/")
        low = {k.lower(): v for k, v in h.items()}
        self.assertIn("script-src 'self'", low["content-security-policy"])
        self.assertEqual(low["x-frame-options"], "DENY")


if __name__ == "__main__":
    unittest.main()
