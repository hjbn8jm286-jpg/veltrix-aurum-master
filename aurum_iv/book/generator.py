"""LIBER MEMORIAE book draft generator, editor, original templates, and authorized media QR tokens (Chapter 11)."""
from __future__ import annotations

import copy
import hashlib
import json
import secrets
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional

from ..crypto import utc_now
from ..memory import MemoryArchiveEngine
from ..sdk_bridge import PrivacyDomainGuard
from .eligibility import (
    AnniversaryEligibility,
    BindingAttestation,
    OneYearGateError,
    evaluate_anniversary_eligibility,
)

EXPORT_PRIVACY_WARNING = (
    "WARNING: Once exported as a standard printable PDF or EPUB, the exported file is NO LONGER "
    "protected by AURUM IV end-to-end encryption. You are responsible for safeguarding the exported "
    "files and any printed physical copies."
)

BOOK_TEMPLATES: Dict[str, Dict[str, Any]] = {
    "ivory_hardcover": {
        "id": "ivory_hardcover",
        "name": "古典象牙白精装版 / Classical Ivory Hardcover",
        "binding": "hardcover",
        "paper_gsm": 120,
        "bg_hex": "#F5F1E8",
        "text_hex": "#1A1917",
        "accent_hex": "#9C7A3C",
        "font_family": "Georgia, 'Songti SC', serif",
    },
    "obsidian_collector": {
        "id": "obsidian_collector",
        "name": "曜石黑典藏版 / Obsidian Collector Edition",
        "binding": "hardcover",
        "paper_gsm": 135,
        "bg_hex": "#121216",
        "text_hex": "#F5F1E8",
        "accent_hex": "#C9A86A",
        "font_family": "Georgia, 'Songti SC', serif",
    },
    "classical_gold_anniversary": {
        "id": "classical_gold_anniversary",
        "name": "古典金周年版 / Classical Gold Anniversary",
        "binding": "hardcover",
        "paper_gsm": 120,
        "bg_hex": "#FBF8F1",
        "text_hex": "#1C1A16",
        "accent_hex": "#B6914F",
        "font_family": "Georgia, 'Songti SC', serif",
    },
    "minimal_literary": {
        "id": "minimal_literary",
        "name": "极简文学版 / Minimal Literary Edition",
        "binding": "paperback",
        "paper_gsm": 100,
        "bg_hex": "#FFFFFF",
        "text_hex": "#181818",
        "accent_hex": "#6E6556",
        "font_family": "'Baskerville', 'Songti SC', serif",
    },
    "private_letters_edition": {
        "id": "private_letters_edition",
        "name": "私人书信版 / Private Letters Edition",
        "binding": "hardcover",
        "paper_gsm": 115,
        "bg_hex": "#F7F3EA",
        "text_hex": "#221E18",
        "accent_hex": "#A88446",
        "font_family": "Georgia, 'Kaiti SC', serif",
    },
}


@dataclass
class CommemorativeBookDraft:
    book_id: str
    relationship_id: str
    edition: str
    template_id: str
    page_size: str  # A4 | A5 | B5
    binding_type: str  # hardcover | paperback
    paper_gsm: int
    title: str
    subtitle: str
    preface: str
    epilogue: str
    header_text: str
    footer_text: str
    chapters: List[Dict[str, Any]]
    timeline_summary: List[Dict[str, str]]
    media_qr_refs: List[Dict[str, Any]]
    excluded_entry_ids: List[str] = field(default_factory=list)
    insufficient_content_notice: Optional[str] = None
    version: int = 1
    history: List[Dict[str, Any]] = field(default_factory=list)
    created_at: str = field(default_factory=utc_now)
    updated_at: str = field(default_factory=utc_now)
    export_privacy_warning: str = EXPORT_PRIVACY_WARNING

    def snapshot_state(self) -> Dict[str, Any]:
        return {
            "version": self.version,
            "title": self.title,
            "subtitle": self.subtitle,
            "preface": self.preface,
            "epilogue": self.epilogue,
            "template_id": self.template_id,
            "page_size": self.page_size,
            "binding_type": self.binding_type,
            "paper_gsm": self.paper_gsm,
            "header_text": self.header_text,
            "footer_text": self.footer_text,
            "chapters": copy.deepcopy(self.chapters),
            "excluded_entry_ids": list(self.excluded_entry_ids),
            "saved_at": utc_now(),
        }

    def to_dict(self) -> Dict[str, Any]:
        return {
            "book_id": self.book_id,
            "relationship_id": self.relationship_id,
            "edition": self.edition,
            "template_id": self.template_id,
            "template": BOOK_TEMPLATES.get(self.template_id, BOOK_TEMPLATES["ivory_hardcover"]),
            "page_size": self.page_size,
            "binding_type": self.binding_type,
            "paper_gsm": self.paper_gsm,
            "title": self.title,
            "subtitle": self.subtitle,
            "preface": self.preface,
            "epilogue": self.epilogue,
            "header_text": self.header_text,
            "footer_text": self.footer_text,
            "chapters": self.chapters,
            "timeline_summary": self.timeline_summary,
            "media_qr_refs": self.media_qr_refs,
            "excluded_entry_ids": self.excluded_entry_ids,
            "insufficient_content_notice": self.insufficient_content_notice,
            "version": self.version,
            "history_count": len(self.history),
            "created_at": self.created_at,
            "updated_at": self.updated_at,
            "export_privacy_warning": self.export_privacy_warning,
            "generated_locally": True,
            "uploaded_to_external_ai": False,
        }


class LiberMemoriaeEngine:
    """One-click commemorative book generator and full editor (strictly 1-year gated)."""

    def __init__(self, memory_engine: MemoryArchiveEngine, *, signing_key: bytes):
        self.memory_engine = memory_engine
        self.signing_key = signing_key
        self._drafts: Dict[str, CommemorativeBookDraft] = {}

    @staticmethod
    def _build_authenticated_qr_ref(relationship_id: str, media_id: str, filename: str, mime_type: str) -> Dict[str, Any]:
        """Generate an authenticated private access reference for QR printing.

        NEVER embeds a public URL or permanent decryption key in the QR payload.
        """
        opaque_ref = hashlib.sha256(f"qr-auth-ref|{relationship_id}|{media_id}".encode("utf-8")).hexdigest()[:24]
        return {
            "media_id": media_id,
            "filename": filename,
            "mime_type": mime_type,
            "qr_uri": f"aurum://private-media-auth/{opaque_ref}",
            "requires_member_authentication": True,
            "exposes_public_url_or_key": False,
            "offline_archive_export_supported": True,
        }

    def generate_book(
        self,
        *,
        attestation: BindingAttestation,
        requester_vid: str,
        trusted_now_utc: str,
        local_clock_utc: Optional[str] = None,
        edition: str = "year_1_anniversary",
        template_id: str = "ivory_hardcover",
        page_size: str = "A5",
        title: str = "LIBER MEMORIAE",
        subtitle: str = "Among billions, one connection.",
        preface: str = "",
        epilogue: str = "",
        date_from: Optional[str] = None,
        date_to: Optional[str] = None,
        test_time_label: Optional[str] = None,
        paid_override: bool = False,
        vip_override: bool = False,
    ) -> tuple[AnniversaryEligibility, CommemorativeBookDraft]:
        PrivacyDomainGuard.assert_reader_allowed(
            actor="user",
            scope="commemorative_book",
            relationship_id=attestation.relationship_id,
            requester_vid=requester_vid,
            allowed_vids={attestation.vid_a, attestation.vid_b},
        )
        elig = evaluate_anniversary_eligibility(
            attestation=attestation,
            signing_key=self.signing_key,
            trusted_now_utc=trusted_now_utc,
            local_clock_utc=local_clock_utc,
            test_time_label=test_time_label,
            paid_override=paid_override,
            vip_override=vip_override,
        )
        if not elig.unlocked:
            raise OneYearGateError(elig.reason)
        if template_id not in BOOK_TEMPLATES:
            raise ValueError(f"Unknown template '{template_id}'")
        if page_size not in ("A4", "A5", "B5"):
            raise ValueError("page_size must be A4, A5, or B5")

        tpl = BOOK_TEMPLATES[template_id]
        all_entries = self.memory_engine.query_entries(
            relationship_id=attestation.relationship_id,
            requester_vid=requester_vid,
            view="all",
        )
        # Filter strictly to authorized entries in chronological order (never fabricate content!).
        authorized: List[Dict[str, Any]] = []
        for entry in reversed(all_entries):
            if not entry.get("book_eligible_author"):
                continue
            if entry.get("author_vid") != requester_vid and not entry.get("shared_with_peer"):
                continue
            eff_date = (entry.get("commemorated_date") or entry.get("published_at") or entry.get("created_at") or "")[:10]
            if date_from and eff_date and eff_date < date_from[:10]:
                continue
            if date_to and eff_date and eff_date > date_to[:10]:
                continue
            authorized.append(entry)

        # Organize into chronological chapters by Year-Month
        by_month: Dict[str, List[Dict[str, Any]]] = {}
        timeline_summary: List[Dict[str, str]] = []
        media_qr_refs: List[Dict[str, Any]] = []

        for entry in authorized:
            eff_date = (entry.get("commemorated_date") or entry.get("published_at") or entry.get("created_at") or "0000-00-00")[:10]
            month_key = eff_date[:7] if len(eff_date) >= 7 else "Archive"
            att_list = entry.get("attachments") or []
            for att in att_list:
                mime = str(att.get("mime_type") or "")
                if mime.startswith(("audio/", "video/")):
                    media_qr_refs.append(
                        self._build_authenticated_qr_ref(
                            attestation.relationship_id,
                            str(att.get("media_id") or secrets.token_hex(6)),
                            str(att.get("filename") or "media"),
                            mime,
                        )
                    )
            by_month.setdefault(month_key, []).append(
                {
                    "entry_id": entry["entry_id"],
                    "kind": entry["kind"],
                    "title": entry["title"] or f"Entry ({eff_date})",
                    "body": entry["body_markdown"],
                    "author_vid": entry["author_vid"],
                    "date": eff_date,
                    "attachments": att_list,
                    "comments": [c for c in entry.get("comments", []) if c.get("book_authorized", True)],
                }
            )
            timeline_summary.append({"date": eff_date, "title": entry["title"] or entry["kind"], "kind": entry["kind"]})

        chapters: List[Dict[str, Any]] = []
        for idx, (month_key, items) in enumerate(sorted(by_month.items()), start=1):
            chapters.append(
                {
                    "chapter_id": f"ch_{idx:02d}",
                    "title": f"Chapter {idx} — {month_key}",
                    "items": items,
                }
            )

        notice: Optional[str] = None
        if not authorized:
            notice = (
                "No authorized Memory entries were found for the selected period. "
                "AURUM IV never fabricates stories to pad pages; add real memories or adjust the date range."
            )
        elif len(authorized) < 3:
            notice = (
                f"Only {len(authorized)} authorized entry(ies) available. "
                "The book contains strictly your real records without fabricated filler."
            )

        draft = CommemorativeBookDraft(
            book_id="book_" + secrets.token_hex(10),
            relationship_id=attestation.relationship_id,
            edition=edition,
            template_id=template_id,
            page_size=page_size,
            binding_type=tpl["binding"],
            paper_gsm=int(tpl["paper_gsm"]),
            title=title.strip() or "LIBER MEMORIAE",
            subtitle=subtitle.strip(),
            preface=preface.strip(),
            epilogue=epilogue.strip(),
            header_text=title.strip() or "LIBER MEMORIAE",
            footer_text="AURUM IV · Private Archive",
            chapters=chapters,
            timeline_summary=timeline_summary,
            media_qr_refs=media_qr_refs,
            insufficient_content_notice=notice,
        )
        draft.history.append(draft.snapshot_state())
        self._drafts[draft.book_id] = draft
        return elig, draft

    def edit_draft(
        self,
        *,
        book_id: str,
        title: Optional[str] = None,
        subtitle: Optional[str] = None,
        preface: Optional[str] = None,
        epilogue: Optional[str] = None,
        template_id: Optional[str] = None,
        page_size: Optional[str] = None,
        binding_type: Optional[str] = None,
        paper_gsm: Optional[int] = None,
        header_text: Optional[str] = None,
        footer_text: Optional[str] = None,
        chapter_order: Optional[List[str]] = None,
        exclude_entry_ids: Optional[List[str]] = None,
        add_custom_chapter: Optional[Dict[str, Any]] = None,
    ) -> CommemorativeBookDraft:
        draft = self._drafts.get(book_id)
        if draft is None:
            raise ValueError("Book draft not found")
        if title is not None:
            draft.title = title.strip()
        if subtitle is not None:
            draft.subtitle = subtitle.strip()
        if preface is not None:
            draft.preface = preface.strip()
        if epilogue is not None:
            draft.epilogue = epilogue.strip()
        if template_id is not None:
            if template_id not in BOOK_TEMPLATES:
                raise ValueError(f"Unknown template '{template_id}'")
            draft.template_id = template_id
        if page_size is not None:
            if page_size not in ("A4", "A5", "B5"):
                raise ValueError("Invalid page_size")
            draft.page_size = page_size
        if binding_type is not None:
            if binding_type not in ("hardcover", "paperback"):
                raise ValueError("Invalid binding_type")
            draft.binding_type = binding_type
        if paper_gsm is not None:
            draft.paper_gsm = max(70, min(200, int(paper_gsm)))
        if header_text is not None:
            draft.header_text = header_text
        if footer_text is not None:
            draft.footer_text = footer_text
        if chapter_order is not None:
            by_id = {ch["chapter_id"]: ch for ch in draft.chapters}
            reordered = [by_id[cid] for cid in chapter_order if cid in by_id]
            remaining = [ch for ch in draft.chapters if ch["chapter_id"] not in set(chapter_order)]
            draft.chapters = reordered + remaining
        if exclude_entry_ids is not None:
            excl = set(exclude_entry_ids)
            draft.excluded_entry_ids = sorted(set(draft.excluded_entry_ids) | excl)
            for ch in draft.chapters:
                ch["items"] = [it for it in ch["items"] if it.get("entry_id") not in excl]
            draft.chapters = [ch for ch in draft.chapters if ch["items"]]
        if add_custom_chapter is not None:
            draft.chapters.append(
                {
                    "chapter_id": add_custom_chapter.get("chapter_id") or ("ch_custom_" + secrets.token_hex(4)),
                    "title": str(add_custom_chapter.get("title") or "Custom Chapter"),
                    "items": list(add_custom_chapter.get("items") or []),
                }
            )
        draft.version += 1
        draft.updated_at = utc_now()
        draft.history.append(draft.snapshot_state())
        return draft

    def restore_draft_version(self, *, book_id: str, target_version: int) -> CommemorativeBookDraft:
        draft = self._drafts.get(book_id)
        if draft is None:
            raise ValueError("Book draft not found")
        snap = next((h for h in draft.history if h["version"] == target_version), None)
        if snap is None:
            raise ValueError(f"Draft version v{target_version} not found")
        draft.title = snap["title"]
        draft.subtitle = snap["subtitle"]
        draft.preface = snap["preface"]
        draft.epilogue = snap["epilogue"]
        draft.template_id = snap["template_id"]
        draft.page_size = snap["page_size"]
        draft.binding_type = snap["binding_type"]
        draft.paper_gsm = snap["paper_gsm"]
        draft.header_text = snap["header_text"]
        draft.footer_text = snap["footer_text"]
        draft.chapters = copy.deepcopy(snap["chapters"])
        draft.excluded_entry_ids = list(snap["excluded_entry_ids"])
        draft.version += 1
        draft.updated_at = utc_now()
        draft.history.append(draft.snapshot_state())
        return draft

    def get_draft(self, book_id: str) -> CommemorativeBookDraft:
        draft = self._drafts.get(book_id)
        if draft is None:
            raise ValueError("Book draft not found")
        return draft
