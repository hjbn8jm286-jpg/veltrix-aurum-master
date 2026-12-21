"""V-Mail Private SDK — isolated per-relationship private mail domain (Chapter 8).

Hard architectural & security boundaries:
- Strictly separated from V-Mail Public (separate DB, separate queue, separate search index, separate attachment store).
- Each active AURUM IV binding gets one isolated private mail domain:
    a@<domain_slug>.vmail.aurum.internal
    b@<domain_slug>.vmail.aurum.internal
- Only the two bound participants can send, read, draft, search, or export letters in their domain.
- CC, BCC, group send, public forwarding, and public SMTP ingress are unconditionally rejected.
- End-to-end encryption happens on the client; V-Mail Private relay stores ONLY ciphertext envelopes
  and minimal routing metadata, never holding private communication keys.
- Future letters / time-capsule letters honestly label `schedule_mode`:
    - `server_scheduled_delivery` (held on relay until `deliver_at`, NOT cryptographic timelock)
    - `client_scheduled_hide` (client-enforced reveal date, NOT cryptographic timelock)
  Never claims cryptographic timelock without real timelock cryptography.
- On unbind: pending undelivered future letters for the old relationship are cancelled.
"""
from __future__ import annotations

import base64
import hashlib
import json
import os
import secrets
import sqlite3
import threading
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Tuple

from ..crypto import utc_now
from ..domain import AurumDomainManager, DomainAccessDeniedError, DomainRecord
from ..sdk_bridge import IsolationViolationError, PrivacyDomainGuard

VMAIL_PRIVATE_SDK_VERSION = "vmail-private-sdk/1.0"
POWERED_BY_LABEL = "Powered by V-Mail Private"


class VMailPrivateError(ValueError):
    pass


class VMailIsolationError(IsolationViolationError):
    pass


def _parse_iso(ts: str) -> datetime:
    raw = ts.strip()
    if raw.endswith("Z"):
        raw = raw[:-1] + "+00:00"
    dt = datetime.fromisoformat(raw)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


@dataclass(frozen=True)
class PrivateMailDomain:
    relationship_id: str
    mail_domain: str
    address_a: str
    address_b: str
    vid_a: str
    vid_b: str
    status: str  # active | revoked
    created_at: str
    revoked_at: Optional[str]

    def address_for(self, vid: str) -> str:
        if vid == self.vid_a:
            return self.address_a
        if vid == self.vid_b:
            return self.address_b
        raise VMailIsolationError("V-ID is not a member of this private mail domain")

    def peer_for(self, vid: str) -> Tuple[str, str]:
        if vid == self.vid_a:
            return self.vid_b, self.address_b
        if vid == self.vid_b:
            return self.vid_a, self.address_a
        raise VMailIsolationError("V-ID is not a member of this private mail domain")

    def to_dict(self) -> Dict[str, Any]:
        return {
            "sdk_version": VMAIL_PRIVATE_SDK_VERSION,
            "powered_by": POWERED_BY_LABEL,
            "relationship_id": self.relationship_id,
            "mail_domain": self.mail_domain,
            "address_a": self.address_a,
            "address_b": self.address_b,
            "vid_a": self.vid_a,
            "vid_b": self.vid_b,
            "status": self.status,
            "isolated_from_vmail_public": True,
            "public_smtp_allowed": False,
            "cc_bcc_allowed": False,
            "relay_holds_private_keys": False,
            "created_at": self.created_at,
            "revoked_at": self.revoked_at,
        }


@dataclass(frozen=True)
class PrivateLetter:
    letter_id: str
    relationship_id: str
    mail_domain: str
    sender_vid: str
    sender_address: str
    recipient_vid: str
    recipient_address: str
    reply_to_letter_id: Optional[str]
    status: str  # draft | scheduled | delivered | cancelled
    schedule_mode: str  # immediate | server_scheduled_delivery | client_scheduled_hide
    cryptographic_timelock: bool
    deliver_at: Optional[str]
    delivered_at: Optional[str]
    created_at: str
    updated_at: str
    starred_by_a: bool
    starred_by_b: bool
    saved_to_memory: bool
    ciphertext_b64: str
    ciphertext_sha256: str
    attachments_meta: List[Dict[str, Any]]
    # Optional client-decrypted view (never stored on relay in plaintext)
    decrypted: Optional[Dict[str, Any]] = None

    def to_dict(self) -> Dict[str, Any]:
        out: Dict[str, Any] = {
            "letter_id": self.letter_id,
            "relationship_id": self.relationship_id,
            "mail_domain": self.mail_domain,
            "sender_vid": self.sender_vid,
            "sender_address": self.sender_address,
            "recipient_vid": self.recipient_vid,
            "recipient_address": self.recipient_address,
            "reply_to_letter_id": self.reply_to_letter_id,
            "status": self.status,
            "schedule_mode": self.schedule_mode,
            "cryptographic_timelock": False,
            "deliver_at": self.deliver_at,
            "delivered_at": self.delivered_at,
            "created_at": self.created_at,
            "updated_at": self.updated_at,
            "starred_by_a": self.starred_by_a,
            "starred_by_b": self.starred_by_b,
            "saved_to_memory": self.saved_to_memory,
            "ciphertext_b64": self.ciphertext_b64,
            "ciphertext_sha256": self.ciphertext_sha256,
            "attachments_meta": self.attachments_meta,
            "powered_by": POWERED_BY_LABEL,
        }
        if self.decrypted is not None:
            out["decrypted"] = self.decrypted
        return out


VMAIL_PRIVATE_SCHEMA = """
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS vmail_private_domains (
    relationship_id TEXT PRIMARY KEY,
    mail_domain TEXT NOT NULL UNIQUE,
    vid_a TEXT NOT NULL,
    vid_b TEXT NOT NULL,
    address_a TEXT NOT NULL UNIQUE,
    address_b TEXT NOT NULL UNIQUE,
    status TEXT NOT NULL CHECK(status IN ('active', 'revoked')),
    created_at TEXT NOT NULL,
    revoked_at TEXT
);

CREATE TABLE IF NOT EXISTS vmail_private_letters (
    letter_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL REFERENCES vmail_private_domains(relationship_id),
    mail_domain TEXT NOT NULL,
    sender_vid TEXT NOT NULL,
    sender_address TEXT NOT NULL,
    recipient_vid TEXT NOT NULL,
    recipient_address TEXT NOT NULL,
    reply_to_letter_id TEXT,
    status TEXT NOT NULL CHECK(status IN ('draft', 'scheduled', 'delivered', 'cancelled')),
    schedule_mode TEXT NOT NULL CHECK(schedule_mode IN ('immediate', 'server_scheduled_delivery', 'client_scheduled_hide')),
    deliver_at TEXT,
    delivered_at TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    starred_by_a INTEGER NOT NULL DEFAULT 0,
    starred_by_b INTEGER NOT NULL DEFAULT 0,
    saved_to_memory INTEGER NOT NULL DEFAULT 0,
    ciphertext_b64 TEXT NOT NULL,
    ciphertext_sha256 TEXT NOT NULL,
    attachments_meta_json TEXT NOT NULL DEFAULT '[]'
);

CREATE INDEX IF NOT EXISTS idx_vmail_rel_status ON vmail_private_letters(relationship_id, status, created_at);

CREATE TABLE IF NOT EXISTS vmail_private_attachments (
    attachment_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL REFERENCES vmail_private_domains(relationship_id),
    uploader_vid TEXT NOT NULL,
    ciphertext_sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    rel_path TEXT NOT NULL,
    created_at TEXT NOT NULL
);
"""


class VMailPrivateSDK:
    """Versioned V-Mail Private SDK embedded inside AURUM IV (zero plaintext on relay)."""

    FORBIDDEN_PLAINTEXT_KEYS = frozenset({"subject", "body", "body_html", "body_text", "plaintext", "private_key"})

    def __init__(self, data_dir: Path, domain_manager: Optional[AurumDomainManager] = None):
        self.data_dir = Path(data_dir).resolve()
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.db_path = self.data_dir / "vmail_private.sqlite3"
        self.attach_dir = self.data_dir / "vmail_private_blobs"
        self.attach_dir.mkdir(parents=True, exist_ok=True)
        self.domain_manager = domain_manager or AurumDomainManager(self.data_dir / "aurum_domains.sqlite3")
        self._lock = threading.RLock()
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path), timeout=15.0, isolation_level=None, check_same_thread=False)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode = WAL;")
        conn.execute("PRAGMA foreign_keys = ON;")
        return conn

    def _init_db(self) -> None:
        with self._lock:
            conn = self._connect()
            try:
                conn.executescript(VMAIL_PRIVATE_SCHEMA)
            finally:
                conn.close()
        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass

    @staticmethod
    def sdk_info() -> Dict[str, Any]:
        return {
            "sdk_version": VMAIL_PRIVATE_SDK_VERSION,
            "powered_by": POWERED_BY_LABEL,
            "mode": "vmail_private_isolated",
            "public_smtp_ingress": False,
            "vmail_public_shared_db": False,
            "relay_holds_keys": False,
            "supports": [
                "isolated_private_mail_domain",
                "ciphertext_only_relay",
                "drafts",
                "replies",
                "encrypted_attachments",
                "server_scheduled_delivery",
                "cancel_undelivered",
                "favorites",
                "save_to_memory",
                "unbind_cancel_future",
            ],
        }

    def provision_private_domain(
        self,
        *,
        relationship_id: str,
        vid_a: str,
        vid_b: str,
    ) -> Tuple[DomainRecord, PrivateMailDomain]:
        dom = self.domain_manager.provision_for_binding(
            relationship_id=relationship_id,
            vid_a=vid_a,
            vid_b=vid_b,
        )
        mail_domain = dom.vmail_private_domain
        addr_a = f"a@{mail_domain}"
        addr_b = f"b@{mail_domain}"
        now = utc_now()
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                existing = conn.execute(
                    "SELECT * FROM vmail_private_domains WHERE relationship_id = ?",
                    (relationship_id,),
                ).fetchone()
                if existing is None:
                    conn.execute(
                        """
                        INSERT INTO vmail_private_domains(
                            relationship_id, mail_domain, vid_a, vid_b, address_a, address_b,
                            status, created_at, revoked_at
                        ) VALUES (?, ?, ?, ?, ?, ?, 'active', ?, NULL)
                        """,
                        (relationship_id, mail_domain, vid_a, vid_b, addr_a, addr_b, now),
                    )
                    existing = conn.execute(
                        "SELECT * FROM vmail_private_domains WHERE relationship_id = ?",
                        (relationship_id,),
                    ).fetchone()
                conn.execute("COMMIT")
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()
        return dom, self._row_to_domain(existing)

    @staticmethod
    def _row_to_domain(row: sqlite3.Row) -> PrivateMailDomain:
        return PrivateMailDomain(
            relationship_id=row["relationship_id"],
            mail_domain=row["mail_domain"],
            address_a=row["address_a"],
            address_b=row["address_b"],
            vid_a=row["vid_a"],
            vid_b=row["vid_b"],
            status=row["status"],
            created_at=row["created_at"],
            revoked_at=row["revoked_at"],
        )

    @staticmethod
    def _row_to_letter(row: sqlite3.Row) -> PrivateLetter:
        return PrivateLetter(
            letter_id=row["letter_id"],
            relationship_id=row["relationship_id"],
            mail_domain=row["mail_domain"],
            sender_vid=row["sender_vid"],
            sender_address=row["sender_address"],
            recipient_vid=row["recipient_vid"],
            recipient_address=row["recipient_address"],
            reply_to_letter_id=row["reply_to_letter_id"],
            status=row["status"],
            schedule_mode=row["schedule_mode"],
            cryptographic_timelock=False,
            deliver_at=row["deliver_at"],
            delivered_at=row["delivered_at"],
            created_at=row["created_at"],
            updated_at=row["updated_at"],
            starred_by_a=bool(row["starred_by_a"]),
            starred_by_b=bool(row["starred_by_b"]),
            saved_to_memory=bool(row["saved_to_memory"]),
            ciphertext_b64=row["ciphertext_b64"],
            ciphertext_sha256=row["ciphertext_sha256"],
            attachments_meta=json.loads(row["attachments_meta_json"]),
        )

    def _require_member_domain(
        self,
        relationship_id: str,
        requester_vid: str,
        *,
        actor: str = "user",
        require_active: bool = True,
    ) -> PrivateMailDomain:
        PrivacyDomainGuard.assert_reader_allowed(
            actor=actor,
            scope="letters",
            relationship_id=relationship_id,
        )
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT * FROM vmail_private_domains WHERE relationship_id = ?",
                    (relationship_id,),
                ).fetchone()
            finally:
                conn.close()
        if row is None:
            raise VMailIsolationError("Private mail domain not found")
        dom = self._row_to_domain(row)
        if requester_vid not in (dom.vid_a, dom.vid_b):
            raise VMailIsolationError("Access denied: requester is not a member of this private mail domain")
        if require_active and dom.status != "active":
            raise VMailIsolationError("Private mail domain is revoked")
        return dom

    def reject_public_smtp_ingress(self, *, sender_address: str, target_mail_domain: str) -> None:
        """Public SMTP gateways can never deliver into any V-Mail Private domain."""
        raise VMailIsolationError(
            f"Public SMTP delivery from '{sender_address}' to private domain '{target_mail_domain}' is unconditionally forbidden"
        )

    def _enforce_no_forbidden_options(self, options: Dict[str, Any]) -> None:
        for forbidden in ("cc", "bcc", "forward_to_public", "broadcast", "group_recipients", "public_smtp"):
            val = options.get(forbidden)
            if val:
                raise VMailIsolationError(f"Forbidden option '{forbidden}' in V-Mail Private (strict 1:1 only)")
        for bad_pt in self.FORBIDDEN_PLAINTEXT_KEYS:
            if bad_pt in options and options[bad_pt] is not None:
                raise VMailIsolationError(
                    f"Plaintext/secret field '{bad_pt}' rejected by V-Mail Private relay; encrypt client-side first"
                )

    def send_encrypted_letter(
        self,
        *,
        relationship_id: str,
        sender_vid: str,
        ciphertext_b64: str,
        deliver_at: Optional[str] = None,
        schedule_mode: Optional[str] = None,
        reply_to_letter_id: Optional[str] = None,
        attachments_meta: Optional[List[Dict[str, Any]]] = None,
        draft: bool = False,
        actor: str = "user",
        extra_options: Optional[Dict[str, Any]] = None,
        now_utc: Optional[str] = None,
    ) -> PrivateLetter:
        """Store/dispatch a client-encrypted private letter. Default recipient is always the unique peer."""
        self._enforce_no_forbidden_options(extra_options or {})
        dom = self._require_member_domain(relationship_id, sender_vid, actor=actor, require_active=True)
        if not ciphertext_b64 or not isinstance(ciphertext_b64, str):
            raise VMailPrivateError("Non-empty client-encrypted ciphertext_b64 is required")
        try:
            ct_raw = base64.b64decode(ciphertext_b64.encode("ascii"), validate=True)
        except Exception as exc:
            raise VMailPrivateError("ciphertext_b64 must be valid base64") from exc
        if len(ct_raw) < 16:
            raise VMailPrivateError("ciphertext_b64 too short to be an authenticated ciphertext")
        # Hard reject the old bug class: base64(JSON plaintext title/body) must never enter the store.
        from .seal import looks_like_plaintext_json_letter

        if looks_like_plaintext_json_letter(ct_raw):
            raise VMailIsolationError(
                "Refusing plaintext JSON disguised as ciphertext_b64; encrypt client-side with seal_letter_payload first"
            )

        sender_addr = dom.address_for(sender_vid)
        peer_vid, peer_addr = dom.peer_for(sender_vid)
        now = now_utc or utc_now()
        now_dt = _parse_iso(now)

        mode = schedule_mode or ("server_scheduled_delivery" if deliver_at else "immediate")
        if mode not in ("immediate", "server_scheduled_delivery", "client_scheduled_hide"):
            raise VMailPrivateError(
                f"Invalid schedule_mode '{mode}'. Note: cryptographic timelock is NOT claimed."
            )

        status = "draft" if draft else "delivered"
        delivered_at: Optional[str] = None if draft else now
        if not draft and deliver_at:
            target_dt = _parse_iso(deliver_at)
            if target_dt > now_dt and mode == "server_scheduled_delivery":
                status = "scheduled"
                delivered_at = None
            else:
                status = "delivered"
                delivered_at = now

        letter_id = "vml_" + secrets.token_hex(12)
        ct_sha = hashlib.sha256(ct_raw).hexdigest()
        att_json = json.dumps(attachments_meta or [], ensure_ascii=False, separators=(",", ":"))

        with self._lock:
            conn = self._connect()
            try:
                conn.execute(
                    """
                    INSERT INTO vmail_private_letters(
                        letter_id, relationship_id, mail_domain, sender_vid, sender_address,
                        recipient_vid, recipient_address, reply_to_letter_id, status,
                        schedule_mode, deliver_at, delivered_at, created_at, updated_at,
                        starred_by_a, starred_by_b, saved_to_memory, ciphertext_b64,
                        ciphertext_sha256, attachments_meta_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, 0, 0, ?, ?, ?)
                    """,
                    (
                        letter_id,
                        relationship_id,
                        dom.mail_domain,
                        sender_vid,
                        sender_addr,
                        peer_vid,
                        peer_addr,
                        reply_to_letter_id,
                        status,
                        mode,
                        deliver_at,
                        delivered_at,
                        now,
                        now,
                        ciphertext_b64,
                        ct_sha,
                        att_json,
                    ),
                )
                row = conn.execute(
                    "SELECT * FROM vmail_private_letters WHERE letter_id = ?",
                    (letter_id,),
                ).fetchone()
            finally:
                conn.close()
        return self._row_to_letter(row)

    def has_ciphertext_sha256(self, *, relationship_id: str, ciphertext_sha256: str) -> bool:
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    """
                    SELECT 1 FROM vmail_private_letters
                    WHERE relationship_id = ? AND ciphertext_sha256 = ?
                    LIMIT 1
                    """,
                    (relationship_id, ciphertext_sha256),
                ).fetchone()
                return row is not None
            finally:
                conn.close()

    def purge_plaintext_smuggled_letters(self, *, relationship_id: Optional[str] = None) -> int:
        """Delete legacy rows that stored base64(JSON plaintext) as ciphertext_b64."""
        from .seal import looks_like_plaintext_json_letter

        removed = 0
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                if relationship_id:
                    rows = conn.execute(
                        "SELECT letter_id, ciphertext_b64 FROM vmail_private_letters WHERE relationship_id = ?",
                        (relationship_id,),
                    ).fetchall()
                else:
                    rows = conn.execute(
                        "SELECT letter_id, ciphertext_b64 FROM vmail_private_letters"
                    ).fetchall()
                for row in rows:
                    try:
                        raw = base64.b64decode(str(row["ciphertext_b64"]).encode("ascii"), validate=True)
                    except Exception:
                        continue
                    if looks_like_plaintext_json_letter(raw):
                        conn.execute(
                            "DELETE FROM vmail_private_letters WHERE letter_id = ?",
                            (row["letter_id"],),
                        )
                        removed += 1
                conn.execute("COMMIT")
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()
        return removed

    def release_due_scheduled_letters(self, *, now_utc: Optional[str] = None) -> int:
        """Promote scheduled letters whose deliver_at <= now_utc for ACTIVE domains only."""
        now = now_utc or utc_now()
        now_dt = _parse_iso(now)
        released = 0
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                rows = conn.execute(
                    """
                    SELECT l.letter_id, l.deliver_at, d.status AS domain_status
                    FROM vmail_private_letters l
                    JOIN vmail_private_domains d ON d.relationship_id = l.relationship_id
                    WHERE l.status = 'scheduled'
                    """
                ).fetchall()
                for row in rows:
                    if row["domain_status"] != "active":
                        conn.execute(
                            "UPDATE vmail_private_letters SET status = 'cancelled', updated_at = ? WHERE letter_id = ?",
                            (now, row["letter_id"]),
                        )
                        continue
                    if row["deliver_at"] and _parse_iso(row["deliver_at"]) <= now_dt:
                        conn.execute(
                            "UPDATE vmail_private_letters SET status = 'delivered', delivered_at = ?, updated_at = ? WHERE letter_id = ?",
                            (now, now, row["letter_id"]),
                        )
                        released += 1
                conn.execute("COMMIT")
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()
        return released

    def cancel_scheduled_letter(self, *, relationship_id: str, letter_id: str, sender_vid: str) -> PrivateLetter:
        self._require_member_domain(relationship_id, sender_vid, require_active=False)
        now = utc_now()
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT * FROM vmail_private_letters WHERE letter_id = ? AND relationship_id = ?",
                    (letter_id, relationship_id),
                ).fetchone()
                if row is None:
                    raise VMailPrivateError("Letter not found")
                if row["sender_vid"] != sender_vid:
                    raise VMailIsolationError("Only the sender can cancel an undelivered letter")
                if row["status"] not in ("draft", "scheduled"):
                    raise VMailPrivateError("Delivered letters cannot be un-delivered")
                conn.execute(
                    "UPDATE vmail_private_letters SET status = 'cancelled', updated_at = ? WHERE letter_id = ?",
                    (now, letter_id),
                )
                updated = conn.execute(
                    "SELECT * FROM vmail_private_letters WHERE letter_id = ?",
                    (letter_id,),
                ).fetchone()
            finally:
                conn.close()
        return self._row_to_letter(updated)

    def publish_draft(self, *, relationship_id: str, letter_id: str, sender_vid: str, deliver_at: Optional[str] = None) -> PrivateLetter:
        self._require_member_domain(relationship_id, sender_vid, require_active=True)
        now = utc_now()
        now_dt = _parse_iso(now)
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT * FROM vmail_private_letters WHERE letter_id = ? AND relationship_id = ?",
                    (letter_id, relationship_id),
                ).fetchone()
                if row is None:
                    raise VMailPrivateError("Draft not found")
                if row["sender_vid"] != sender_vid or row["status"] != "draft":
                    raise VMailPrivateError("Only sender's own draft can be sent")
                eff_deliver = deliver_at or row["deliver_at"]
                if eff_deliver and _parse_iso(eff_deliver) > now_dt:
                    new_status = "scheduled"
                    mode = "server_scheduled_delivery"
                    delivered_at = None
                else:
                    new_status = "delivered"
                    mode = "immediate"
                    delivered_at = now
                conn.execute(
                    """
                    UPDATE vmail_private_letters
                    SET status = ?, schedule_mode = ?, deliver_at = ?, delivered_at = ?, updated_at = ?
                    WHERE letter_id = ?
                    """,
                    (new_status, mode, eff_deliver, delivered_at, now, letter_id),
                )
                updated = conn.execute(
                    "SELECT * FROM vmail_private_letters WHERE letter_id = ?",
                    (letter_id,),
                ).fetchone()
            finally:
                conn.close()
        return self._row_to_letter(updated)

    def list_letters(
        self,
        *,
        relationship_id: str,
        requester_vid: str,
        box: str = "all",  # all | inbox | outbox | drafts | scheduled | starred
        actor: str = "user",
        now_utc: Optional[str] = None,
    ) -> List[PrivateLetter]:
        dom = self._require_member_domain(relationship_id, requester_vid, actor=actor, require_active=False)
        self.release_due_scheduled_letters(now_utc=now_utc)
        is_a = requester_vid == dom.vid_a
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    "SELECT * FROM vmail_private_letters WHERE relationship_id = ? ORDER BY created_at DESC",
                    (relationship_id,),
                ).fetchall()
            finally:
                conn.close()
        out: List[PrivateLetter] = []
        for row in rows:
            letter = self._row_to_letter(row)
            # Drafts and undelivered scheduled letters are visible ONLY to their sender.
            if letter.status in ("draft", "scheduled", "cancelled") and letter.sender_vid != requester_vid:
                continue
            if box == "inbox" and not (letter.status == "delivered" and letter.recipient_vid == requester_vid):
                continue
            if box == "outbox" and not (letter.status == "delivered" and letter.sender_vid == requester_vid):
                continue
            if box == "drafts" and letter.status != "draft":
                continue
            if box == "scheduled" and letter.status != "scheduled":
                continue
            if box == "starred":
                starred = letter.starred_by_a if is_a else letter.starred_by_b
                if not starred:
                    continue
            out.append(letter)
        return out

    def toggle_star(self, *, relationship_id: str, letter_id: str, requester_vid: str, starred: bool) -> PrivateLetter:
        dom = self._require_member_domain(relationship_id, requester_vid, require_active=False)
        col = "starred_by_a" if requester_vid == dom.vid_a else "starred_by_b"
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT * FROM vmail_private_letters WHERE letter_id = ? AND relationship_id = ?",
                    (letter_id, relationship_id),
                ).fetchone()
                if row is None:
                    raise VMailPrivateError("Letter not found")
                conn.execute(
                    f"UPDATE vmail_private_letters SET {col} = ?, updated_at = ? WHERE letter_id = ?",
                    (1 if starred else 0, utc_now(), letter_id),
                )
                updated = conn.execute(
                    "SELECT * FROM vmail_private_letters WHERE letter_id = ?",
                    (letter_id,),
                ).fetchone()
            finally:
                conn.close()
        return self._row_to_letter(updated)

    def mark_saved_to_memory(self, *, relationship_id: str, letter_id: str, requester_vid: str) -> PrivateLetter:
        self._require_member_domain(relationship_id, requester_vid, require_active=False)
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT * FROM vmail_private_letters WHERE letter_id = ? AND relationship_id = ?",
                    (letter_id, relationship_id),
                ).fetchone()
                if row is None or row["status"] != "delivered":
                    raise VMailPrivateError("Delivered letter not found")
                conn.execute(
                    "UPDATE vmail_private_letters SET saved_to_memory = 1, updated_at = ? WHERE letter_id = ?",
                    (utc_now(), letter_id),
                )
                updated = conn.execute(
                    "SELECT * FROM vmail_private_letters WHERE letter_id = ?",
                    (letter_id,),
                ).fetchone()
            finally:
                conn.close()
        return self._row_to_letter(updated)

    def upload_encrypted_attachment(
        self,
        *,
        relationship_id: str,
        uploader_vid: str,
        ciphertext_bytes: bytes,
    ) -> Dict[str, Any]:
        self._require_member_domain(relationship_id, uploader_vid, require_active=True)
        if not ciphertext_bytes:
            raise VMailPrivateError("Attachment ciphertext cannot be empty")
        att_id = "vma_" + secrets.token_hex(12)
        sha = hashlib.sha256(ciphertext_bytes).hexdigest()
        rel_dir = (self.attach_dir / relationship_id).resolve()
        if not str(rel_dir).startswith(str(self.attach_dir)):
            raise VMailIsolationError("Invalid relationship storage path")
        rel_dir.mkdir(parents=True, exist_ok=True)
        blob_path = (rel_dir / f"{att_id}.enc").resolve()
        if not str(blob_path).startswith(str(rel_dir)):
            raise VMailIsolationError("Attachment path escape rejected")
        blob_path.write_bytes(ciphertext_bytes)
        with self._lock:
            conn = self._connect()
            try:
                conn.execute(
                    """
                    INSERT INTO vmail_private_attachments(
                        attachment_id, relationship_id, uploader_vid, ciphertext_sha256,
                        size_bytes, rel_path, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    (att_id, relationship_id, uploader_vid, sha, len(ciphertext_bytes), f"{relationship_id}/{att_id}.enc", utc_now()),
                )
            finally:
                conn.close()
        return {
            "attachment_id": att_id,
            "ciphertext_sha256": sha,
            "size_bytes": len(ciphertext_bytes),
        }

    def download_encrypted_attachment(
        self,
        *,
        relationship_id: str,
        requester_vid: str,
        attachment_id: str,
        actor: str = "user",
    ) -> bytes:
        self._require_member_domain(relationship_id, requester_vid, actor=actor, require_active=False)
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT rel_path, ciphertext_sha256 FROM vmail_private_attachments WHERE attachment_id = ? AND relationship_id = ?",
                    (attachment_id, relationship_id),
                ).fetchone()
            finally:
                conn.close()
        if row is None:
            raise VMailIsolationError("Attachment not found or belongs to another private domain")
        blob = (self.attach_dir / row["rel_path"]).resolve()
        if not str(blob).startswith(str(self.attach_dir)) or not blob.is_file():
            raise VMailPrivateError("Attachment blob missing")
        raw = blob.read_bytes()
        if hashlib.sha256(raw).hexdigest() != row["ciphertext_sha256"]:
            raise VMailPrivateError("Attachment integrity check failed")
        return raw

    def revoke_on_unbind(self, *, relationship_id: str, actor_vid: str) -> Dict[str, Any]:
        """Stop new deliveries and cancel pending future letters for this relationship."""
        self._require_member_domain(relationship_id, actor_vid, require_active=False)
        self.domain_manager.revoke_on_unbind(relationship_id=relationship_id, actor_vid=actor_vid)
        now = utc_now()
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                conn.execute(
                    "UPDATE vmail_private_domains SET status = 'revoked', revoked_at = COALESCE(revoked_at, ?) WHERE relationship_id = ?",
                    (now, relationship_id),
                )
                cur = conn.execute(
                    "UPDATE vmail_private_letters SET status = 'cancelled', updated_at = ? WHERE relationship_id = ? AND status = 'scheduled'",
                    (now, relationship_id),
                )
                cancelled = cur.rowcount
                conn.execute("COMMIT")
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()
        return {
            "relationship_id": relationship_id,
            "domain_revoked": True,
            "cancelled_future_letters": cancelled,
        }

    def get_domain(self, *, relationship_id: str, requester_vid: str, actor: str = "user") -> PrivateMailDomain:
        return self._require_member_domain(relationship_id, requester_vid, actor=actor, require_active=False)
