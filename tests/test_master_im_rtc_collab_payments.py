"""Master Productization Phase B, E, J, K Tests: IM Ops, Chunked Resume, V-Lens RTC, Collab, Payments."""
from __future__ import annotations

import secrets
import tempfile
import unittest
from pathlib import Path

from aurum_iv.collab import CollaborationError, SharedWorkspace
from aurum_iv.crypto import ChunkedAttachmentAssembler, TamperDetectedError, encrypt_attachment_chunked
from aurum_iv.payments import (
    PAYMENT_MODE_SIMULATED,
    PaymentComplianceError,
    PaymentReadinessEngine,
    VTXResourceBoundaryError,
)
from aurum_iv.rtc import CallParticipantError, CallSecurityError, VLensPrivateRTCBridge
from aurum_iv.sdk_bridge import IsolationViolationError
from tests.helpers import RelayTestCase


class PhaseBMessagingAndChunkedTests(RelayTestCase):
    def test_reply_edit_recall_favorite_react_and_delete(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        self.bind(a, b)

        m1 = a.send_text("hello world")
        b.sync()
        reply = b.send_text("replying to you", reply_to=m1["msg_id"])
        self.assertEqual(reply["quote_preview"], "hello world")
        a.sync()

        # Edit message propagates E2EE with edit history.
        a.edit_message(m1["msg_id"], "hello world (edited)")
        b.sync()
        b_m1 = next(m for m in b.list_messages() if m["msg_id"] == m1["msg_id"])
        self.assertEqual(b_m1["text"], "hello world (edited)")
        self.assertTrue(b_m1.get("edited_at"))

        # Reaction & favorite
        b.react_message(m1["msg_id"], "✨")
        a.sync()
        a_m1 = next(m for m in a.list_messages() if m["msg_id"] == m1["msg_id"])
        self.assertEqual(a_m1["reactions"][b.vid], "✨")
        a.favorite_message(m1["msg_id"], True)
        self.assertTrue(next(m for m in a.list_messages() if m["msg_id"] == m1["msg_id"])["favorited"])

        # Recall propagates with honest boundary notice.
        rec = a.recall_message(m1["msg_id"])
        self.assertTrue(rec["recalled"])
        self.assertIn("cannot delete", rec["recall_boundary_note"].lower())
        b.sync()
        b_recalled = next(m for m in b.list_messages() if m["msg_id"] == m1["msg_id"])
        self.assertTrue(b_recalled["recalled"])
        self.assertEqual(b_recalled["text"], "")

        # Local delete only deletes local device record.
        self.assertTrue(a.delete_local_message(reply["msg_id"]))
        self.assertFalse(any(m["msg_id"] == reply["msg_id"] for m in a.list_messages()))
        self.assertTrue(any(m["msg_id"] == reply["msg_id"] for m in b.list_messages()))

    def test_chunked_large_file_resumable_transfer_and_tamper_detection(self):
        a, b = self.new_client("alice"), self.new_client("bob")
        rel = self.bind(a, b)
        raw = secrets.token_bytes(12 * 1024)  # 12 KiB split into 3 x 4 KiB chunks
        sent = a.send_chunked_attachment(
            raw,
            filename="archive.pdf",
            mime_type="application/pdf",
            kind="file",
            chunk_size=4096,
            thumbnail_bytes=b"thumb-bytes",
        )
        desc = sent["attachment"]
        self.assertTrue(desc["chunked"])
        self.assertEqual(desc["chunk_count"], 3)
        self.assertIsNotNone(desc["encrypted_thumbnail"])

        b.sync()
        b_msg = next(m for m in b.list_messages() if m["msg_id"] == sent["msg_id"])
        restored = b.fetch_and_decrypt_attachment(rel, b_msg["attachment"])
        self.assertEqual(restored, raw)

        # Partial resume + tamper check unit verification
        chunks_ct, desc2 = encrypt_attachment_chunked(
            raw, relationship_id=rel, attachment_id="att_unit", filename="f.bin", mime_type="application/octet-stream", chunk_size=4096
        )
        asm = ChunkedAttachmentAssembler(desc2, relationship_id=rel)
        asm.add_chunk(0, chunks_ct[0])
        self.assertEqual(asm.missing_indices(), [1, 2])
        # Tampered chunk 1 rejected without corrupting state
        bad_c1 = bytearray(chunks_ct[1])
        bad_c1[5] ^= 0xFF
        with self.assertRaises(TamperDetectedError):
            asm.add_chunk(1, bytes(bad_c1))
        asm.add_chunk(1, chunks_ct[1])
        asm.add_chunk(2, chunks_ct[2])
        self.assertEqual(asm.finalize(), raw)


class PhaseEVLensRTCTests(unittest.TestCase):
    def test_strict_two_party_call_honest_encryption_and_dual_consent_recording(self):
        rtc = VLensPrivateRTCBridge()
        # V-Lens meeting features are strictly stripped/rejected
        for bad_feat in ("meeting_host", "group_meeting", "ai_attendee", "auto_meeting_minutes", "auto_transcription"):
            with self.assertRaises(CallSecurityError):
                rtc.start_call(
                    relationship_id="rel_1",
                    caller_vid="vid:a",
                    callee_vid="vid:b",
                    caller_device_id="dev_a1",
                    requested_features=[bad_feat],
                )

        sess = rtc.start_call(
            relationship_id="rel_1",
            caller_vid="vid:a",
            callee_vid="vid:b",
            caller_device_id="dev_a1",
            call_type="voice",
            media_topology="sfu_relay",
        )
        # Honest encryption reporting: SFU without verified SFrame explicitly reports relay_can_decrypt_media=True!
        self.assertEqual(sess.encryption_posture["encryption_mode"], "dtls_srtp_transport_only")
        self.assertTrue(sess.encryption_posture["relay_can_decrypt_media"])

        # Third party or AI cannot join.
        with self.assertRaises(CallParticipantError):
            rtc.attempt_third_party_join(call_id=sess.call_id, intruder_vid="vid:c")
        with self.assertRaises(CallSecurityError):
            rtc.attempt_third_party_join(call_id=sess.call_id, intruder_vid="mind")

        rtc.answer_call(call_id=sess.call_id, callee_vid="vid:b", callee_device_id="dev_b1")
        rtc.switch_media_mode(call_id=sess.call_id, actor_vid="vid:a", video_enabled=True, facing="back")
        rtc.set_audio_route(call_id=sess.call_id, actor_vid="vid:b", route="bluetooth")
        rtc.set_screen_share(call_id=sess.call_id, actor_vid="vid:a", active=True)
        rtc.set_pip(call_id=sess.call_id, actor_vid="vid:b", enabled=True)
        rtc.handoff_to_device(call_id=sess.call_id, actor_vid="vid:a", new_device_id="dev_a2")
        rtc.handle_network_interruption(call_id=sess.call_id, actor_vid="vid:a", recovered=False, quality="poor")
        self.assertEqual(sess.state, "reconnecting")
        rtc.handle_network_interruption(call_id=sess.call_id, actor_vid="vid:a", recovered=True, quality="good")
        self.assertEqual(sess.state, "active")

        # Recording stays OFF until BOTH participants consent, then shows visible indicator.
        rtc.set_recording_consent(call_id=sess.call_id, actor_vid="vid:a", consent=True)
        self.assertFalse(sess.recording_active)
        rtc.set_recording_consent(call_id=sess.call_id, actor_vid="vid:b", consent=True)
        self.assertTrue(sess.recording_active)
        self.assertTrue(sess.recording_indicator_visible)
        rtc.hangup_call(call_id=sess.call_id, actor_vid="vid:b")
        self.assertEqual(sess.state, "ended")
        self.assertFalse(sess.recording_active)


class PhaseJCollabAndPhaseKPaymentsTests(unittest.TestCase):
    def test_shared_notes_calendar_todos_translation_and_temp_location(self):
        tmp = Path(tempfile.mkdtemp(prefix="aurum-collab-"))
        ws = SharedWorkspace(tmp)
        ws.register_relationship("rel_1", "vid:a", "vid:b")

        n = ws.create_note(relationship_id="rel_1", author_vid="vid:a", title="Trip Plan", content="Day 1")
        n2 = ws.update_note(relationship_id="rel_1", note_id=n["note_id"], editor_vid="vid:b", expected_version=1, content="Day 1 + Day 2")
        self.assertEqual(n2["version"], 2)
        with self.assertRaises(CollaborationError):
            ws.update_note(relationship_id="rel_1", note_id=n["note_id"], editor_vid="vid:a", expected_version=1, content="stale")

        ev = ws.add_calendar_event(relationship_id="rel_1", actor_vid="vid:a", title="Dinner", starts_at="2026-12-20T19:00:00Z")
        self.assertFalse(ev["reads_personal_system_calendar"])
        td = ws.add_todo(relationship_id="rel_1", actor_vid="vid:b", title="Book train", assigned_to="vid:a")
        done = ws.complete_todo(relationship_id="rel_1", todo_id=td["todo_id"], actor_vid="vid:a", completed=True)
        self.assertEqual(done["completed"], 1)

        # Local translation works; default external AI upload denied.
        tr = ws.translate_text(text="你好", target_lang="en", local_translator=lambda t, l: "Hello")
        self.assertEqual(tr["provider"], "local")
        with self.assertRaises(IsolationViolationError):
            ws.translate_text(text="秘密", target_lang="en")

        # Temp location requires explicit consent & can be stopped immediately.
        with self.assertRaises(IsolationViolationError):
            ws.start_temporary_location(
                relationship_id="rel_1", sharer_vid="vid:a", latitude=31.23, longitude=121.47, expires_at="2026-12-04T20:00:00Z"
            )
        loc = ws.start_temporary_location(
            relationship_id="rel_1",
            sharer_vid="vid:a",
            latitude=31.23,
            longitude=121.47,
            expires_at="2026-12-04T20:00:00Z",
            user_explicit_consent=True,
        )
        self.assertFalse(loc["continuous_background_tracking"])
        self.assertTrue(ws.stop_temporary_location(relationship_id="rel_1", share_id=loc["share_id"], actor_vid="vid:a"))

    def test_payments_stage1_simulated_only_and_vtx_boundary(self):
        eng = PaymentReadinessEngine()
        eng.register_relationship("rel_1", "vid:a", "vid:b")
        banner = eng.status_banner()
        self.assertFalse(banner["live_payments_enabled"])
        self.assertEqual(banner["mode"], PAYMENT_MODE_SIMULATED)

        # Live transactions are hard-blocked.
        with self.assertRaises(PaymentComplianceError):
            eng.create_simulated_transaction(
                relationship_id="rel_1",
                kind="red_packet",
                sender_vid="vid:a",
                recipient_vid="vid:b",
                currency="CNY",
                amount="88.00",
                idempotency_key="idem-live-attempt-1",
                live_mode_requested=True,
            )

        # AI tokens / VTX credits MUST NOT masquerade as fiat currency.
        for bad_unit in ("AI_TOKEN", "VTX", "VTX_CREDIT", "INFERENCE_CREDIT"):
            with self.assertRaises(VTXResourceBoundaryError):
                eng.create_simulated_transaction(
                    relationship_id="rel_1",
                    kind="transfer",
                    sender_vid="vid:a",
                    recipient_vid="vid:b",
                    currency=bad_unit,
                    amount="10.00",
                    idempotency_key="idem-bad-unit-1",
                )

        # Idempotency prevents duplicate charges; claim works cleanly.
        tx1 = eng.create_simulated_transaction(
            relationship_id="rel_1",
            kind="red_packet",
            sender_vid="vid:a",
            recipient_vid="vid:b",
            currency="CNY",
            amount="66.66",
            idempotency_key="idem-key-0001",
            blessing="平安喜乐",
        )
        tx_dup = eng.create_simulated_transaction(
            relationship_id="rel_1",
            kind="red_packet",
            sender_vid="vid:a",
            recipient_vid="vid:b",
            currency="CNY",
            amount="66.66",
            idempotency_key="idem-key-0001",
        )
        self.assertEqual(tx1.tx_id, tx_dup.tx_id)
        self.assertFalse(tx1.to_dict()["real_money_moved"])

        claimed = eng.claim_or_refund_simulated(tx_id=tx1.tx_id, actor_vid="vid:b", action="claim")
        self.assertEqual(claimed.status, "simulated_claimed")

        # Shared ledger reconciliation
        eng.add_shared_ledger_entry(relationship_id="rel_1", payer_vid="vid:a", title="Coffee", currency="CNY", amount="42.00")
        rec = eng.reconcile_ledger(relationship_id="rel_1", requester_vid="vid:b")
        self.assertEqual(rec["totals_minor_by_currency"]["CNY"], 4200)
        self.assertFalse(rec["real_money_moved"])


if __name__ == "__main__":
    unittest.main()
