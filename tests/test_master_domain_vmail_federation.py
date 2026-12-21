"""Master Productization Phase C Tests: AURUM DOMAIN, V-Mail Private SDK, and V-Federation real wire interop."""
from __future__ import annotations

import base64
import os
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from aurum_iv.domain import (
    AurumDomainError,
    AurumDomainManager,
    DomainAccessDeniedError,
    DomainAlreadyRetiredError,
)
from aurum_iv.federation_adapter import (
    FederationBoundaryError,
    FederationNodeGrant,
    VFederationBlindAdapter,
)
from aurum_iv.sdk_bridge import IsolationViolationError
from aurum_iv.vmail_private import (
    VMAIL_PRIVATE_SDK_VERSION,
    VMailIsolationError,
    VMailPrivateSDK,
)


class AurumDomainTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="aurum-domain-"))
        self.mgr = AurumDomainManager(self.tmp / "domains.sqlite3")

    def test_auto_provision_high_entropy_no_pii_and_concurrent_unique(self):
        def _prov(i: int):
            return self.mgr.provision_for_binding(
                relationship_id=f"rel_{i}",
                vid_a=f"vid:aurum:a{i:04d}",
                vid_b=f"vid:aurum:b{i:04d}",
            )

        with ThreadPoolExecutor(max_workers=8) as ex:
            recs = list(ex.map(_prov, range(24)))

        slugs = {r.domain_slug for r in recs}
        self.assertEqual(len(slugs), 24)
        for r in recs:
            self.assertTrue(r.vos_private_uri.startswith("aurum://d-"))
            self.assertGreaterEqual(len(r.domain_slug), 34)  # "d-" + 32 hex chars (128-bit)
            self.assertFalse(r.public_dns_deployed)
            d = r.to_dict()
            self.assertFalse(d["domain_is_auth_credential"])
            self.assertFalse(d["search_engine_indexable"])
            self.assertFalse(d["public_discovery_visible"])

    def test_domain_is_never_an_auth_credential_and_third_parties_denied(self):
        rec = self.mgr.provision_for_binding(relationship_id="rel_priv", vid_a="vid:a", vid_b="vid:b")
        # Even knowing the exact slug, URI, and vmail domain grants ZERO access to third parties or AI services.
        for ident in (rec.domain_slug, rec.vos_private_uri, rec.vmail_private_domain, rec.public_subdomain_preview):
            with self.assertRaises(DomainAccessDeniedError):
                self.mgr.authorize_access(domain_identifier=ident, requester_vid=None)
            with self.assertRaises(DomainAccessDeniedError):
                self.mgr.authorize_access(domain_identifier=ident, requester_vid="vid:intruder")
            for forbidden_actor in ("mind", "v-lens", "vtx", "v-mail-public", "v-drive-public-search", "agent"):
                with self.assertRaises(IsolationViolationError):
                    self.mgr.authorize_access(domain_identifier=ident, requester_vid="vid:a", actor=forbidden_actor)

        # Authorized members succeed.
        ok = self.mgr.authorize_access(domain_identifier=rec.vos_private_uri, requester_vid="vid:a")
        self.assertEqual(ok.relationship_id, "rel_priv")

    def test_custom_alias_requires_dual_confirmation_and_unbind_retires_permanently(self):
        rec = self.mgr.provision_for_binding(relationship_id="rel_1", vid_a="vid:a", vid_b="vid:b")
        proposed = self.mgr.propose_custom_alias(relationship_id="rel_1", actor_vid="vid:a", alias="solstice-42")
        self.assertIsNone(proposed.custom_alias)
        self.assertEqual(proposed.pending_alias, "solstice-42")

        # Proposer cannot self-confirm.
        with self.assertRaises(DomainAccessDeniedError):
            self.mgr.confirm_custom_alias(relationship_id="rel_1", actor_vid="vid:a")

        # Peer confirms -> active.
        confirmed = self.mgr.confirm_custom_alias(relationship_id="rel_1", actor_vid="vid:b")
        self.assertEqual(confirmed.custom_alias, "solstice-42")

        # Unbind revokes and permanently retires both primary slug and custom alias.
        revoked = self.mgr.revoke_on_unbind(relationship_id="rel_1", actor_vid="vid:a")
        self.assertEqual(revoked.status, "revoked")
        self.assertTrue(self.mgr.is_slug_retired(rec.domain_slug))
        self.assertTrue(self.mgr.is_slug_retired("solstice-42"))

        # Revoked domain stops new private traffic.
        with self.assertRaises(DomainAccessDeniedError):
            self.mgr.authorize_access(domain_identifier="rel_1", requester_vid="vid:a", allow_revoked_export=False)
        # Export read on revoked domain remains permitted for former members only.
        exp_ok = self.mgr.authorize_access(domain_identifier="rel_1", requester_vid="vid:b", allow_revoked_export=True)
        self.assertEqual(exp_ok.status, "revoked")

        # New relationship cannot reuse the retired custom alias.
        self.mgr.provision_for_binding(relationship_id="rel_2", vid_a="vid:c", vid_b="vid:d")
        with self.assertRaises(DomainAlreadyRetiredError):
            self.mgr.propose_custom_alias(relationship_id="rel_2", actor_vid="vid:c", alias="solstice-42")


class VMailPrivateSDKTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="aurum-vmail-"))
        self.sdk = VMailPrivateSDK(self.tmp)
        self.ct = base64.b64encode(b"opaque-e2ee-letter-ciphertext-0123456789").decode("ascii")

    def test_private_mail_domain_lifecycle_scheduled_and_isolation(self):
        self.assertEqual(self.sdk.sdk_info()["sdk_version"], VMAIL_PRIVATE_SDK_VERSION)
        dom, mail_dom = self.sdk.provision_private_domain(relationship_id="rel_ab", vid_a="vid:a", vid_b="vid:b")
        self.assertTrue(mail_dom.address_a.startswith("a@d-"))
        self.assertTrue(mail_dom.address_b.startswith("b@d-"))
        self.assertEqual(mail_dom.mail_domain, dom.vmail_private_domain)

        # Public SMTP, CC/BCC, plaintext fields all rejected.
        with self.assertRaises(VMailIsolationError):
            self.sdk.reject_public_smtp_ingress(sender_address="stranger@example.com", target_mail_domain=mail_dom.mail_domain)
        with self.assertRaises(VMailIsolationError):
            self.sdk.send_encrypted_letter(
                relationship_id="rel_ab", sender_vid="vid:a", ciphertext_b64=self.ct, extra_options={"cc": ["c@x"]}
            )
        with self.assertRaises(VMailIsolationError):
            self.sdk.send_encrypted_letter(
                relationship_id="rel_ab", sender_vid="vid:a", ciphertext_b64=self.ct, extra_options={"body": "plaintext"}
            )

        # Immediate letter delivered to peer inbox.
        sent = self.sdk.send_encrypted_letter(
            relationship_id="rel_ab",
            sender_vid="vid:a",
            ciphertext_b64=self.ct,
            now_utc="2026-12-04T10:00:00Z",
        )
        self.assertEqual(sent.status, "delivered")
        self.assertFalse(sent.cryptographic_timelock)
        inbox_b = self.sdk.list_letters(relationship_id="rel_ab", requester_vid="vid:b", box="inbox")
        self.assertEqual(len(inbox_b), 1)
        self.assertEqual(inbox_b[0].letter_id, sent.letter_id)

        # Scheduled future letter hidden from peer until deliver_at, then released honestly.
        fut = self.sdk.send_encrypted_letter(
            relationship_id="rel_ab",
            sender_vid="vid:a",
            ciphertext_b64=self.ct,
            deliver_at="2027-01-01T00:00:00Z",
            schedule_mode="server_scheduled_delivery",
            now_utc="2026-12-04T10:00:00Z",
        )
        self.assertEqual(fut.status, "scheduled")
        self.assertEqual(len(self.sdk.list_letters(relationship_id="rel_ab", requester_vid="vid:b", box="inbox", now_utc="2026-12-31T23:59:00Z")), 1)
        self.assertEqual(len(self.sdk.list_letters(relationship_id="rel_ab", requester_vid="vid:b", box="inbox", now_utc="2027-01-01T00:00:01Z")), 2)

        # Encrypted attachment roundtrip + cross-relationship isolation.
        att = self.sdk.upload_encrypted_attachment(
            relationship_id="rel_ab", uploader_vid="vid:a", ciphertext_bytes=b"\xAA\xBB" * 64
        )
        self.assertEqual(
            self.sdk.download_encrypted_attachment(relationship_id="rel_ab", requester_vid="vid:b", attachment_id=att["attachment_id"]),
            b"\xAA\xBB" * 64,
        )

        # Second relationship cannot touch rel_ab letters or attachments.
        self.sdk.provision_private_domain(relationship_id="rel_cd", vid_a="vid:c", vid_b="vid:d")
        with self.assertRaises(VMailIsolationError):
            self.sdk.list_letters(relationship_id="rel_ab", requester_vid="vid:c")
        with self.assertRaises(VMailIsolationError):
            self.sdk.download_encrypted_attachment(relationship_id="rel_ab", requester_vid="vid:c", attachment_id=att["attachment_id"])
        for forbidden_actor in ("v-mail-public", "mind", "v-memory", "v-lens"):
            with self.assertRaises(IsolationViolationError):
                self.sdk.list_letters(relationship_id="rel_ab", requester_vid="vid:a", actor=forbidden_actor)

        # Unbind cancels undelivered future letters and blocks new letters.
        fut2 = self.sdk.send_encrypted_letter(
            relationship_id="rel_ab",
            sender_vid="vid:b",
            ciphertext_b64=self.ct,
            deliver_at="2028-05-01T00:00:00Z",
            now_utc="2026-12-04T10:00:00Z",
        )
        self.assertEqual(fut2.status, "scheduled")
        rev = self.sdk.revoke_on_unbind(relationship_id="rel_ab", actor_vid="vid:a")
        self.assertEqual(rev["cancelled_future_letters"], 1)
        with self.assertRaises(VMailIsolationError):
            self.sdk.send_encrypted_letter(relationship_id="rel_ab", sender_vid="vid:a", ciphertext_b64=self.ct)


class VFederationInteropTests(unittest.TestCase):
    def test_pulse_and_treaty_blind_routing_and_real_federation_wire_parity(self):
        ad = VFederationBlindAdapter(local_node_id="node-a")
        # Non-transitive trust: untrusted or non-treaty node rejected.
        with self.assertRaises(FederationBoundaryError):
            ad.register_authorized_node(
                FederationNodeGrant("node-bad", "dom-x", "rel_1", trust_verified=True, treaty_active=False)
            )
        ad.register_authorized_node(FederationNodeGrant("node-a", "dom-a", "rel_1", True, True))
        ad.register_authorized_node(FederationNodeGrant("node-b", "dom-b", "rel_1", True, True))

        ct_b64 = base64.b64encode(b"e2ee-olm-envelope-payload-xyz").decode("ascii")
        pulse_env = ad.wrap_pulse_direct_envelope(
            relationship_id="rel_1",
            source_domain_id="dom-a",
            target_domain_id="dom-b",
            sender_vid="vid:a",
            recipient_vid="vid:b",
            ciphertext_b64=ct_b64,
        )
        self.assertEqual(pulse_env["subject"], "vf.v1.dom-b.direct.vid:b")
        self.assertEqual(pulse_env["encryption_metadata"]["discovery_visibility"], "private_hidden")
        self.assertEqual(ad.public_discovery_listing(), [])

        # Cross-verify wire parity directly against the real Veltrix-Phase7/veltrix-federation Pulse builder!
        fed_pulse_dir = Path(os.environ.get("AURUM_PULSE_DIR", Path.home() / "Veltrix-Phase7/veltrix-federation/pulse"))
        if fed_pulse_dir.is_dir():
            sys.path.insert(0, str(fed_pulse_dir))
            try:
                from veltrix_pulse.envelope import build_envelope, signature_digest, subject_for

                built = build_envelope(pulse_env)
                self.assertEqual(subject_for(built), pulse_env["subject"])
                self.assertEqual(signature_digest(built), pulse_env["signature_digest"])
            finally:
                sys.path.remove(str(fed_pulse_dir))

        # Treaty envelope verification, tamper detection, and unauthorized public node rejection.
        treaty = ad.wrap_treaty_envelope(
            relationship_id="rel_1",
            origin_node_id="node-a",
            target_node_id="node-b",
            source_domain_id="dom-a",
            target_domain_id="dom-b",
            encrypted_payload=ct_b64,
            service_kind="vmail-private",
        )
        self.assertTrue(ad.verify_treaty_envelope(treaty, receiving_node_id="node-b"))

        with self.assertRaises(FederationBoundaryError):
            ad.verify_treaty_envelope(treaty, receiving_node_id="node-public-stranger")

        tampered = dict(treaty)
        tampered["encrypted_payload"] = base64.b64encode(b"tampered").decode("ascii")
        with self.assertRaises(FederationBoundaryError):
            ad.verify_treaty_envelope(tampered, receiving_node_id="node-b")

        # Plaintext field injection rejected immediately.
        with self.assertRaises(FederationBoundaryError):
            ad.wrap_pulse_direct_envelope(
                relationship_id="rel_1",
                source_domain_id="dom-a",
                target_domain_id="dom-b",
                sender_vid="vid:a",
                recipient_vid="vid:b",
                ciphertext_b64=ct_b64,
                extra_meta={"plaintext": "leak"},
            )


if __name__ == "__main__":
    unittest.main()
