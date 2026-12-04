"""Master Productization Phase D, F, G Tests: Memory, EXIF strip, LIBER MEMORIAE 1-Year Book, PDF/EPUB, 4-Tab UI."""
from __future__ import annotations

import json
import secrets
import tempfile
import unittest
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

from pypdf import PdfReader

from aurum_iv.book import (
    BOOK_TEMPLATES,
    BookPrintExporter,
    ClockTamperError,
    LiberMemoriaeEngine,
    OneYearGateError,
    calculate_spine_width_mm,
    evaluate_anniversary_eligibility,
    issue_binding_attestation,
)
from aurum_iv.memory import EditConflictError, MemoryAccessError, MemoryArchiveEngine, strip_jpeg_exif
from aurum_iv.sdk_bridge import IsolationViolationError


class MemoryArchiveTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="aurum-memory-"))
        self.mem = MemoryArchiveEngine(self.tmp)
        self.mem.register_relationship_members("rel_ab", "vid:a", "vid:b")
        self.mem.register_relationship_members("rel_cd", "vid:c", "vid:d")

    def test_text_first_publishing_revisions_conflict_restore_and_interactions(self):
        # Pure text publishing requires NO image at all.
        e1 = self.mem.create_entry(
            relationship_id="rel_ab",
            author_vid="vid:a",
            kind="long_article",
            title="冬日随笔",
            body_markdown="这是一篇纯文字长文，不需要上传任何图片即可直接发布。",
            co_editable=True,
            tags=["随笔", "冬日"],
            commemorated_date="2026-01-15",
        )
        self.assertEqual(e1["version"], 1)
        self.assertEqual(e1["author_vid"], "vid:a")

        # Co-editor B updates v1 -> v2; original author stays vid:a.
        e2 = self.mem.edit_entry(
            relationship_id="rel_ab",
            entry_id=e1["entry_id"],
            editor_vid="vid:b",
            expected_version=1,
            body_markdown="共同补充后的第二版内容。",
        )
        self.assertEqual(e2["version"], 2)
        self.assertEqual(e2["author_vid"], "vid:a")
        self.assertEqual(e2["last_edited_by"], "vid:b")

        # Stale edit triggers optimistic concurrency conflict.
        with self.assertRaises(EditConflictError):
            self.mem.edit_entry(
                relationship_id="rel_ab",
                entry_id=e1["entry_id"],
                editor_vid="vid:a",
                expected_version=1,
                body_markdown="conflict",
            )

        # Restore revision v1 -> v3
        e3 = self.mem.restore_revision(
            relationship_id="rel_ab",
            entry_id=e1["entry_id"],
            actor_vid="vid:a",
            target_version=1,
        )
        self.assertEqual(e3["version"], 3)
        self.assertIn("纯文字长文", e3["body_markdown"])

        # Likes, comments, favorites, search, timeline filtering
        self.mem.toggle_like(relationship_id="rel_ab", entry_id=e1["entry_id"], actor_vid="vid:b", liked=True)
        self.mem.toggle_favorite(relationship_id="rel_ab", entry_id=e1["entry_id"], actor_vid="vid:b", favorited=True)
        self.mem.add_comment(relationship_id="rel_ab", entry_id=e1["entry_id"], author_vid="vid:b", body="写得很温暖。")
        found = self.mem.query_entries(relationship_id="rel_ab", requester_vid="vid:b", view="favorites", query="纯文字")
        self.assertEqual(len(found), 1)
        self.assertEqual(len(found[0]["comments"]), 1)

        # Peer cannot delete author's entry.
        with self.assertRaises(MemoryAccessError):
            self.mem.delete_own_entry(relationship_id="rel_ab", entry_id=e1["entry_id"], actor_vid="vid:b")

        # Cross-relationship and forbidden VOS actors are strictly blocked (Chapter 15).
        with self.assertRaises(IsolationViolationError):
            self.mem.query_entries(relationship_id="rel_ab", requester_vid="vid:c")
        for forbidden in ("mind", "v-lens", "v-memory", "v-mail-public", "v-drive-public-search", "chronos-public", "vtx", "agent"):
            with self.assertRaises(IsolationViolationError):
                self.mem.query_entries(relationship_id="rel_ab", requester_vid="vid:a", actor=forbidden)

        # Normal personal data export is ALWAYS unlocked (never gated by 1-year book rule).
        exp = self.mem.export_personal_archive(relationship_id="rel_ab", requester_vid="vid:a")
        self.assertFalse(exp["restricted_by_one_year_book_gate"])
        self.assertEqual(exp["published_count"], 1)

    def test_real_jpeg_exif_stripping(self):
        # Construct a minimal valid JPEG containing an APP1 EXIF GPS segment and a SOS/EOI stream.
        exif_payload = b"Exif\x00\x00GPS_LAT_31_2304_SECRET"
        app1 = b"\xff\xe1" + (len(exif_payload) + 2).to_bytes(2, "big") + exif_payload
        sos_body = b"\xff\xda\x00\x08\x01\x01\x00\x00\x3f\x00\x11\x22\x33\xff\xd9"
        jpeg_with_exif = b"\xff\xd8" + app1 + sos_body
        self.assertIn(b"GPS_LAT_31_2304_SECRET", jpeg_with_exif)

        stripped = strip_jpeg_exif(jpeg_with_exif)
        self.assertTrue(stripped.startswith(b"\xff\xd8"))
        self.assertTrue(stripped.endswith(b"\xff\xd9"))
        self.assertNotIn(b"GPS_LAT_31_2304_SECRET", stripped)
        self.assertNotIn(b"Exif", stripped)

        meta = self.mem.store_media(
            relationship_id="rel_ab",
            uploader_vid="vid:a",
            filename="photo.jpg",
            mime_type="image/jpeg",
            raw_bytes=jpeg_with_exif,
            strip_exif=True,
            width_px=1200,
            height_px=900,
        )
        self.assertTrue(meta["exif_stripped"])
        stored = self.mem.read_media(relationship_id="rel_ab", requester_vid="vid:b", media_id=meta["media_id"])
        self.assertNotIn(b"GPS_LAT_31_2304_SECRET", stored)


class LiberMemoriaeBookTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="aurum-book-"))
        self.signing_key = secrets.token_bytes(32)
        self.mem = MemoryArchiveEngine(self.tmp / "mem")
        self.mem.register_relationship_members("rel_year", "vid:a", "vid:b")
        self.book_eng = LiberMemoriaeEngine(self.mem, signing_key=self.signing_key)

    def test_one_year_gate_leap_year_clock_tamper_and_unbind_freeze(self):
        # Bound on leap day 2024-02-29T12:00:00Z
        att = issue_binding_attestation(
            signing_key=self.signing_key,
            relationship_id="rel_year",
            vid_a="vid:a",
            vid_b="vid:b",
            bound_at_utc="2024-02-29T12:00:00Z",
            status="active",
        )
        # 2025-02-28 is STILL locked (not a full natural year yet).
        e_before = evaluate_anniversary_eligibility(
            attestation=att,
            signing_key=self.signing_key,
            trusted_now_utc="2025-02-28T23:59:59Z",
            test_time_label="leap_day_minus_1",
        )
        self.assertFalse(e_before.unlocked)
        self.assertTrue(e_before.personal_data_export_allowed)

        # Paid / VIP override strictly rejected!
        with self.assertRaises(OneYearGateError):
            evaluate_anniversary_eligibility(
                attestation=att,
                signing_key=self.signing_key,
                trusted_now_utc="2025-02-28T23:59:59Z",
                paid_override=True,
            )

        # Local clock tampered 2 years forward rejected!
        with self.assertRaises(ClockTamperError):
            evaluate_anniversary_eligibility(
                attestation=att,
                signing_key=self.signing_key,
                trusted_now_utc="2024-06-01T00:00:00Z",
                local_clock_utc="2026-06-01T00:00:00Z",
            )

        # 2025-03-01T12:00:00Z unlocks 1st anniversary cleanly!
        e_unlock = evaluate_anniversary_eligibility(
            attestation=att,
            signing_key=self.signing_key,
            trusted_now_utc="2025-03-01T12:00:00Z",
            test_time_label="leap_year_1st_anniversary",
        )
        self.assertTrue(e_unlock.unlocked)
        self.assertEqual(e_unlock.completed_natural_years, 1)
        self.assertIn("year_1_anniversary", e_unlock.available_editions)

        # 10-year milestone exposes 5th and 10th collector editions.
        e_10 = evaluate_anniversary_eligibility(
            attestation=att,
            signing_key=self.signing_key,
            trusted_now_utc="2034-03-01T12:00:00Z",
            test_time_label="10th_anniversary",
        )
        self.assertEqual(e_10.completed_natural_years, 10)
        self.assertIn("5th_anniversary_collector", e_10.available_editions)
        self.assertIn("10th_anniversary_archival", e_10.available_editions)

        # Unbind after 200 days permanently freezes elapsed time even years later.
        att_unbound = issue_binding_attestation(
            signing_key=self.signing_key,
            relationship_id="rel_year",
            vid_a="vid:a",
            vid_b="vid:b",
            bound_at_utc="2024-02-29T12:00:00Z",
            status="unbound",
            unbound_at_utc="2024-09-15T00:00:00Z",
        )
        e_frozen = evaluate_anniversary_eligibility(
            attestation=att_unbound,
            signing_key=self.signing_key,
            trusted_now_utc="2028-03-01T12:00:00Z",
            test_time_label="unbound_frozen_check",
        )
        self.assertFalse(e_frozen.unlocked)
        self.assertEqual(e_frozen.completed_natural_years, 0)

    def test_generate_edit_and_export_real_print_pdfs_and_valid_epub(self):
        # Populate real memories (pure text + letter archive + low-res image warning + audio QR ref).
        self.mem.create_entry(
            relationship_id="rel_year",
            author_vid="vid:a",
            kind="story",
            title="First Autumn Walk",
            body_markdown="We walked along the river under golden ginkgo leaves and talked for three hours.",
            commemorated_date="2025-10-12",
            attachments=[
                {"media_id": "med_lowres", "filename": "snapshot.jpg", "mime_type": "image/jpeg", "width_px": 600, "height_px": 400},
                {"media_id": "med_voice1", "filename": "rain_reading.m4a", "mime_type": "audio/mp4"},
            ],
        )
        self.mem.create_entry(
            relationship_id="rel_year",
            author_vid="vid:b",
            kind="letter_archive",
            title="Letter on New Year Eve",
            body_markdown="Thank you for being a steady harbor across a turbulent year.",
            commemorated_date="2025-12-31",
        )

        att = issue_binding_attestation(
            signing_key=self.signing_key,
            relationship_id="rel_year",
            vid_a="vid:a",
            vid_b="vid:b",
            bound_at_utc="2025-01-01T00:00:00Z",
            status="active",
        )

        # Locked at 6 months
        with self.assertRaises(OneYearGateError):
            self.book_eng.generate_book(
                attestation=att, requester_vid="vid:a", trusted_now_utc="2025-07-01T00:00:00Z"
            )

        # Unlocked at 1 year
        elig, draft = self.book_eng.generate_book(
            attestation=att,
            requester_vid="vid:a",
            trusted_now_utc="2026-01-02T00:00:00Z",
            template_id="ivory_hardcover",
            page_size="A5",
            title="Our First Year",
            preface="A quiet record of real days.",
            epilogue="To the years ahead.",
            test_time_label="1st_anniversary_export",
        )
        self.assertTrue(elig.unlocked)
        self.assertEqual(len(draft.chapters), 2)
        self.assertEqual(len(draft.media_qr_refs), 1)
        self.assertTrue(draft.media_qr_refs[0]["requires_member_authentication"])
        self.assertFalse(draft.media_qr_refs[0]["exposes_public_url_or_key"])

        # Edit draft & restore previous version
        edited = self.book_eng.edit_draft(book_id=draft.book_id, title="Our First Year — Revised", binding_type="hardcover")
        self.assertEqual(edited.title, "Our First Year — Revised")
        self.assertEqual(edited.version, 2)
        restored = self.book_eng.restore_draft_version(book_id=draft.book_id, target_version=1)
        self.assertEqual(restored.title, "Our First Year")

        # Export full print package & validate every artifact with pypdf and zipfile/XML!
        exporter = BookPrintExporter(render_dpi=150, bleed_mm=3.0)
        with self.assertRaises(ValueError):
            exporter.export_print_package(restored, self.tmp / "out_no_ack", acknowledge_privacy_warning=False)

        pkg = exporter.export_print_package(restored, self.tmp / "out_pkg", acknowledge_privacy_warning=True)
        pf = pkg["preflight"]
        self.assertEqual(pf["page_size"], "A5")
        self.assertEqual(pf["bleed_mm"], 3.0)
        self.assertFalse(pf["pdfx_externally_verified"])  # Honest: never fakes PDF/X metadata
        self.assertEqual(len(pf["low_resolution_warnings"]), 1)  # Caught 600px < 300 PPI!
        self.assertGreaterEqual(pf["spine_width_mm"], calculate_spine_width_mm(pf["page_count"], 120, "hardcover"))

        # Verify interior_print.pdf with pypdf (real PDF structure, MediaBox/TrimBox geometry).
        reader = PdfReader(pkg["files"]["interior_print_pdf"])
        self.assertEqual(len(reader.pages), pf["page_count"])
        p0 = reader.pages[0]
        # A5 (148mm) + 2*3mm bleed = 154mm ≈ 436.535 pt
        self.assertAlmostEqual(float(p0.mediabox.width), (148.0 + 6.0) * 72.0 / 25.4, delta=0.5)
        self.assertAlmostEqual(float(p0.trimbox.width), 148.0 * 72.0 / 25.4, delta=0.5)

        # Verify independent cover_front, cover_back, spine, and reading PDFs parse cleanly.
        for key in ("cover_front_pdf", "cover_back_pdf", "spine_pdf", "reading_pdf"):
            r = PdfReader(pkg["files"][key])
            self.assertGreaterEqual(len(r.pages), 1)

        # Verify EPUB 3.0 spec compliance: mimetype first & uncompressed, XML well-formed.
        epub_path = Path(pkg["files"]["epub"])
        with zipfile.ZipFile(epub_path, "r") as zf:
            infos = zf.infolist()
            self.assertEqual(infos[0].filename, "mimetype")
            self.assertEqual(infos[0].compress_type, zipfile.ZIP_STORED)
            self.assertEqual(zf.read("mimetype"), b"application/epub+zip")
            for xml_name in ("META-INF/container.xml", "OEBPS/content.opf", "OEBPS/nav.xhtml", "OEBPS/intro.xhtml"):
                ET.fromstring(zf.read(xml_name))


class FourTabUIStructureTests(unittest.TestCase):
    def test_web_ui_and_ios_strictly_have_four_main_tabs(self):
        root = Path(__file__).resolve().parents[1]
        html_text = (root / "aurum_iv/ui/static/index.html").read_text(encoding="utf-8")
        for tab in ('data-tab="chat"', 'data-tab="letters"', 'data-tab="memory"', 'data-tab="me"'):
            self.assertIn(tab, html_text)
        self.assertEqual(html_text.count('role="tab"'), 4)
        self.assertIn("Powered by V-Mail Private", html_text)
        self.assertIn('<details id="advanced-diagnostics">', html_text)
        self.assertNotIn('<details id="advanced-diagnostics" open', html_text)

        ios_tokens = (root / "native/ios/AURUMIV/Sources/AURUMIV/DesignTokens.swift").read_text(encoding="utf-8")
        self.assertIn("enum AurumTab", ios_tokens)
        for case in ("case chat", "case letters", "case memory", "case me"):
            self.assertIn(case, ios_tokens)
        self.assertNotIn("case constellation", ios_tokens)


if __name__ == "__main__":
    unittest.main()
