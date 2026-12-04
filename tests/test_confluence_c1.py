"""Confluence C1 — V-ID mapping & permission boundary (no private key leakage)."""
from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

from aurum_iv import SECURITY_POSTURE, VERSION
from aurum_iv.sdk_bridge import (
    FORBIDDEN_BINDING_ACTORS,
    IsolationViolationError,
    VIDBridge,
    VeltrixBridgeContext,
    VPackageBridge,
)


class ConfluenceC1Tests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="aurum-c1-"))

    def test_version_and_honesty(self):
        self.assertTrue(VERSION.startswith(("0.4.0-confluence", "0.5.0-master", "0.6.0-nativitas", "0.7.0-unificatio")))
        self.assertEqual(SECURITY_POSTURE["runtime"], "host-bridge")
        self.assertIs(SECURITY_POSTURE["vos_identity_keys_unified"], False)
        self.assertIs(SECURITY_POSTURE["hardware_hsm"], False)
        self.assertIs(SECURITY_POSTURE["production_clearance"], False)
        self.assertTrue(SECURITY_POSTURE["release_gate"]["confluence_c1_identity"])
        self.assertFalse(SECURITY_POSTURE["release_gate"]["native_el0"])

    def test_manifest_confluence_linked_host_bridge(self):
        m = VPackageBridge().load_manifest()
        self.assertIn(m["version"], ("0.4.0-confluence", "0.5.0-master", "0.6.0-nativitas", "0.7.0-unificatio"))
        self.assertEqual(m["runtime"], "host-bridge")
        self.assertEqual(m["status"], "linked")
        self.assertNotEqual(m.get("runtime"), "veltrix-native")
        self.assertIn("memory.write", m["forbidden_permissions"])
        self.assertFalse(m["data_isolation"]["vos_login_keys_shared_with_aurum"])

    def test_vid_link_metadata_only_and_agent_denied(self):
        ctx = VeltrixBridgeContext(self.tmp / "client")
        entry = ctx.vid.link(
            vos_vid="vid:local:abcdef123456",
            aurum_vid="vid:aurum:0123456789abcdef",
            device_id="dev_abc123",
            actor="user",
            display_name="Sovereign",
        )
        self.assertEqual(entry["status"], "active")
        self.assertIs(entry["keys_colocated"], False)
        snap = ctx.vid.snapshot()
        self.assertEqual(len(snap["active_links"]), 1)
        self.assertEqual(snap["leak_scan_hits"], [])
        self.assertIs(snap["contains_private_key_material"], False)
        raw = Path(snap["path"]).read_text(encoding="utf-8")
        self.assertNotIn("account_priv", raw)
        self.assertNotIn("pickle_key", raw)

        for actor in ("mind", "agent", "admin", "v-lens", "genesis"):
            with self.assertRaises(IsolationViolationError):
                ctx.vid.link(
                    vos_vid="vid:local:other0000001",
                    aurum_vid="vid:aurum:fedcba9876543210",
                    device_id="dev_evil",
                    actor=actor,
                )
            with self.assertRaises(IsolationViolationError):
                ctx.forbid_agent_bind_mutation(actor)

        with self.assertRaises(IsolationViolationError):
            ctx.vid.unlink(vos_vid="vid:local:abcdef123456", actor="mind")

        out = ctx.vid.unlink(vos_vid="vid:local:abcdef123456", actor="user")
        self.assertEqual(out["revoked"], 1)
        self.assertIsNone(ctx.vid.active_for_vos("vid:local:abcdef123456"))

    def test_relink_supersedes_previous(self):
        bridge = VIDBridge(self.tmp / "map", VeltrixBridgeContext(self.tmp / "x").perms)
        bridge.link(
            vos_vid="vid:local:sameuser0001",
            aurum_vid="vid:aurum:aaaaaaaaaaaaaaaa",
            device_id="dev_1",
            actor="user",
        )
        bridge.link(
            vos_vid="vid:local:sameuser0001",
            aurum_vid="vid:aurum:bbbbbbbbbbbbbbbb",
            device_id="dev_2",
            actor="user",
        )
        active = bridge.active_for_vos("vid:local:sameuser0001")
        self.assertEqual(active["aurum_vid"], "vid:aurum:bbbbbbbbbbbbbbbb")
        self.assertEqual(active["device_id"], "dev_2")
        statuses = {lnk["status"] for lnk in bridge._load()["links"]}
        self.assertIn("superseded", statuses)
        self.assertIn("active", statuses)

    def test_vault_namespace_descriptor(self):
        ctx = VeltrixBridgeContext(self.tmp / "ns")
        desc = ctx.vault_ns.descriptor()
        self.assertEqual(desc["namespace"], "ns:aurum-iv")
        self.assertIs(desc["replaces_e2ee"], False)
        aad = ctx.vault_ns.aad("device_wrap", "dev_1")
        self.assertTrue(aad.startswith("ns:aurum-iv|device_wrap|"))

    def test_forbidden_binding_actors_cover_privacy_domain(self):
        for name in ("mind", "v-lens", "genesis", "forge", "vtx", "agent"):
            self.assertIn(name, FORBIDDEN_BINDING_ACTORS)

    def test_confluence_network_adapter_no_key_export(self):
        from aurum_iv.confluence_network import ConfluenceNetworkAdapter

        ad = ConfluenceNetworkAdapter()
        pol = ad.policy()
        self.assertFalse(pol["vmail_db_merged"])
        self.assertFalse(pol["federation_holds_keys"])
        env = ad.wrap_for_vos_forward(
            {"relationship_id": "rel_1", "ciphertext_b64": "abc", "protocol": "aurum-iv/2", "msg_id": "m1"}
        )
        self.assertEqual(env.protocol, "aurum-iv/2")
        self.assertIs(env.meta["plaintext_present"], False)
        with self.assertRaises(PermissionError):
            ad.assert_no_key_export({"account_priv": "nope"})


if __name__ == "__main__":
    unittest.main()
