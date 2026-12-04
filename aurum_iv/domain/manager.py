"""AURUM DOMAIN manager — automatic unique private digital domain per 1:1 binding.

Security invariants (Chapter 7):
- Bound relationship automatically gets one high-entropy primary domain slug (>=128-bit entropy).
- Never embeds real names, birthdays, phone numbers, or other PII into DNS/domain labels.
- Domain name is NEVER an authentication credential; knowing the full domain grants zero access.
- Supports VOS private address (`aurum://<slug>`) and wildcard public subdomain template
  (honestly marked `public_dns_deployed=False` until an authorized public root domain exists).
- Custom alias requires explicit dual confirmation from BOTH bound participants.
- Unbind immediately revokes the domain and permanently retires it (never reassigned).
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import secrets
import sqlite3
import threading
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional, Set, Tuple

from ..crypto import utc_now
from ..sdk_bridge import IsolationViolationError, PrivacyDomainGuard

VOS_PRIVATE_SCHEME = "aurum://"
DEFAULT_LOCAL_PUBLIC_ROOT = "aurum.local.test"
DEFAULT_VMAIL_PRIVATE_ROOT = "vmail.aurum.internal"
CUSTOM_ALIAS_RE = re.compile(r"^[a-z0-9](?:[a-z0-9-]{2,30}[a-z0-9])$")

RESERVED_SLUGS: Set[str] = {
    "www",
    "api",
    "mail",
    "smtp",
    "imap",
    "admin",
    "root",
    "system",
    "public",
    "veltrix",
    "aurum",
    "vmail",
    "vlens",
    "vtx",
    "federation",
    "status",
    "health",
    "login",
    "auth",
}


class AurumDomainError(ValueError):
    pass


class DomainAccessDeniedError(IsolationViolationError):
    pass


class DomainAlreadyRetiredError(AurumDomainError):
    pass


@dataclass(frozen=True)
class DomainRecord:
    relationship_id: str
    domain_slug: str
    vos_private_uri: str
    vmail_private_domain: str
    public_subdomain_preview: str
    public_dns_deployed: bool
    status: str  # active | revoked
    member_a_vid: str
    member_b_vid: str
    custom_alias: Optional[str]
    pending_alias: Optional[str]
    pending_alias_proposed_by: Optional[str]
    storage_namespace: str
    created_at: str
    revoked_at: Optional[str]

    def to_dict(self) -> Dict[str, Any]:
        return {
            "relationship_id": self.relationship_id,
            "domain_slug": self.domain_slug,
            "vos_private_uri": self.vos_private_uri,
            "vmail_private_domain": self.vmail_private_domain,
            "public_subdomain_preview": self.public_subdomain_preview,
            "public_dns_deployed": self.public_dns_deployed,
            "status": self.status,
            "member_a_vid": self.member_a_vid,
            "member_b_vid": self.member_b_vid,
            "custom_alias": self.custom_alias,
            "pending_alias": self.pending_alias,
            "pending_alias_proposed_by": self.pending_alias_proposed_by,
            "storage_namespace": self.storage_namespace,
            "created_at": self.created_at,
            "revoked_at": self.revoked_at,
            "domain_is_auth_credential": False,
            "search_engine_indexable": False,
            "public_discovery_visible": False,
        }


DOMAIN_SCHEMA_SQL = """
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS aurum_domains (
    relationship_id TEXT PRIMARY KEY,
    domain_slug TEXT NOT NULL UNIQUE,
    vos_private_uri TEXT NOT NULL UNIQUE,
    vmail_private_domain TEXT NOT NULL UNIQUE,
    public_subdomain_preview TEXT NOT NULL,
    public_dns_deployed INTEGER NOT NULL DEFAULT 0,
    status TEXT NOT NULL CHECK(status IN ('active', 'revoked')),
    member_a_vid TEXT NOT NULL,
    member_b_vid TEXT NOT NULL,
    custom_alias TEXT UNIQUE,
    pending_alias TEXT,
    pending_alias_proposed_by TEXT,
    storage_namespace TEXT NOT NULL UNIQUE,
    authorized_devices_json TEXT NOT NULL DEFAULT '[]',
    created_at TEXT NOT NULL,
    revoked_at TEXT
);

CREATE TABLE IF NOT EXISTS retired_domain_slugs (
    slug TEXT PRIMARY KEY,
    former_relationship_id TEXT NOT NULL,
    retired_at TEXT NOT NULL
);
"""


class AurumDomainManager:
    """Thread-safe SQLite-backed manager for AURUM DOMAIN lifecycle and strict access control."""

    def __init__(
        self,
        db_path: Path,
        *,
        public_root_domain: Optional[str] = None,
        vmail_private_root: str = DEFAULT_VMAIL_PRIVATE_ROOT,
    ):
        self.db_path = Path(db_path).resolve()
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self.public_root_domain = (public_root_domain or "").strip().lower() or DEFAULT_LOCAL_PUBLIC_ROOT
        self.public_dns_deployed = bool(
            public_root_domain and not self.public_root_domain.endswith((".test", ".local", ".internal"))
        )
        self.vmail_private_root = vmail_private_root.strip().lower()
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
                conn.executescript(DOMAIN_SCHEMA_SQL)
            finally:
                conn.close()
        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass

    @staticmethod
    def _generate_high_entropy_slug() -> str:
        # 128 bits of CSPRNG entropy encoded as 26 lowercase base32-safe hex chars (32 hex chars = 128 bits).
        return "d-" + secrets.token_hex(16)

    @staticmethod
    def _row_to_record(row: sqlite3.Row) -> DomainRecord:
        return DomainRecord(
            relationship_id=row["relationship_id"],
            domain_slug=row["domain_slug"],
            vos_private_uri=row["vos_private_uri"],
            vmail_private_domain=row["vmail_private_domain"],
            public_subdomain_preview=row["public_subdomain_preview"],
            public_dns_deployed=bool(row["public_dns_deployed"]),
            status=row["status"],
            member_a_vid=row["member_a_vid"],
            member_b_vid=row["member_b_vid"],
            custom_alias=row["custom_alias"],
            pending_alias=row["pending_alias"],
            pending_alias_proposed_by=row["pending_alias_proposed_by"],
            storage_namespace=row["storage_namespace"],
            created_at=row["created_at"],
            revoked_at=row["revoked_at"],
        )

    def provision_for_binding(
        self,
        *,
        relationship_id: str,
        vid_a: str,
        vid_b: str,
        authorized_devices: Optional[List[str]] = None,
    ) -> DomainRecord:
        if not relationship_id or not vid_a or not vid_b or vid_a == vid_b:
            raise AurumDomainError("Valid relationship_id and two distinct participant V-IDs required")
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                existing = conn.execute(
                    "SELECT * FROM aurum_domains WHERE relationship_id = ?",
                    (relationship_id,),
                ).fetchone()
                if existing is not None:
                    conn.execute("COMMIT")
                    return self._row_to_record(existing)

                # Generate collision-free high-entropy slug never previously retired.
                slug = ""
                for _ in range(16):
                    cand = self._generate_high_entropy_slug()
                    used = conn.execute(
                        "SELECT 1 FROM aurum_domains WHERE domain_slug = ? OR custom_alias = ? "
                        "UNION SELECT 1 FROM retired_domain_slugs WHERE slug = ?",
                        (cand, cand, cand),
                    ).fetchone()
                    if used is None:
                        slug = cand
                        break
                if not slug:
                    raise AurumDomainError("Failed to allocate unique high-entropy domain slug")

                vos_uri = f"{VOS_PRIVATE_SCHEME}{slug}"
                vmail_dom = f"{slug}.{self.vmail_private_root}"
                pub_preview = f"{slug}.{self.public_root_domain}"
                ns_hash = hashlib.sha256(f"aurum-domain-ns|{relationship_id}|{slug}".encode("utf-8")).hexdigest()[:24]
                storage_ns = f"ns:aurum-domain:{ns_hash}"
                now = utc_now()
                devices_json = json.dumps(sorted(set(authorized_devices or [])))

                conn.execute(
                    """
                    INSERT INTO aurum_domains(
                        relationship_id, domain_slug, vos_private_uri, vmail_private_domain,
                        public_subdomain_preview, public_dns_deployed, status,
                        member_a_vid, member_b_vid, custom_alias, pending_alias,
                        pending_alias_proposed_by, storage_namespace, authorized_devices_json,
                        created_at, revoked_at
                    ) VALUES (?, ?, ?, ?, ?, ?, 'active', ?, ?, NULL, NULL, NULL, ?, ?, ?, NULL)
                    """,
                    (
                        relationship_id,
                        slug,
                        vos_uri,
                        vmail_dom,
                        pub_preview,
                        1 if self.public_dns_deployed else 0,
                        vid_a,
                        vid_b,
                        storage_ns,
                        devices_json,
                        now,
                    ),
                )
                row = conn.execute(
                    "SELECT * FROM aurum_domains WHERE relationship_id = ?",
                    (relationship_id,),
                ).fetchone()
                conn.execute("COMMIT")
                return self._row_to_record(row)
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

    def _validate_alias(self, alias: str) -> str:
        norm = (alias or "").strip().lower()
        if not CUSTOM_ALIAS_RE.match(norm):
            raise AurumDomainError(
                "Custom alias must be 4-32 lowercase alphanumeric/hyphen characters starting and ending with [a-z0-9]"
            )
        if norm in RESERVED_SLUGS:
            raise AurumDomainError(f"Alias '{norm}' is reserved")
        return norm

    def propose_custom_alias(self, *, relationship_id: str, actor_vid: str, alias: str) -> DomainRecord:
        """One participant proposes a custom alias; it DOES NOT activate until the peer confirms."""
        norm = self._validate_alias(alias)
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = conn.execute(
                    "SELECT * FROM aurum_domains WHERE relationship_id = ?",
                    (relationship_id,),
                ).fetchone()
                if row is None or row["status"] != "active":
                    raise DomainAccessDeniedError("Active domain not found")
                if actor_vid not in (row["member_a_vid"], row["member_b_vid"]):
                    raise DomainAccessDeniedError("Only bound participants may propose a custom alias")
                conflict = conn.execute(
                    "SELECT 1 FROM aurum_domains WHERE (domain_slug = ? OR custom_alias = ?) AND relationship_id != ? "
                    "UNION SELECT 1 FROM retired_domain_slugs WHERE slug = ?",
                    (norm, norm, relationship_id, norm),
                ).fetchone()
                if conflict is not None:
                    raise DomainAlreadyRetiredError(f"Alias '{norm}' is already taken or permanently retired")
                conn.execute(
                    "UPDATE aurum_domains SET pending_alias = ?, pending_alias_proposed_by = ? WHERE relationship_id = ?",
                    (norm, actor_vid, relationship_id),
                )
                updated = conn.execute(
                    "SELECT * FROM aurum_domains WHERE relationship_id = ?",
                    (relationship_id,),
                ).fetchone()
                conn.execute("COMMIT")
                return self._row_to_record(updated)
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

    def confirm_custom_alias(self, *, relationship_id: str, actor_vid: str) -> DomainRecord:
        """The OTHER bound participant confirms the pending custom alias."""
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = conn.execute(
                    "SELECT * FROM aurum_domains WHERE relationship_id = ?",
                    (relationship_id,),
                ).fetchone()
                if row is None or row["status"] != "active":
                    raise DomainAccessDeniedError("Active domain not found")
                if actor_vid not in (row["member_a_vid"], row["member_b_vid"]):
                    raise DomainAccessDeniedError("Only bound participants may confirm a custom alias")
                pending = row["pending_alias"]
                proposer = row["pending_alias_proposed_by"]
                if not pending or not proposer:
                    raise AurumDomainError("No pending custom alias to confirm")
                if actor_vid == proposer:
                    raise DomainAccessDeniedError("Custom alias requires confirmation by the other participant")
                conflict = conn.execute(
                    "SELECT 1 FROM aurum_domains WHERE (domain_slug = ? OR custom_alias = ?) AND relationship_id != ? "
                    "UNION SELECT 1 FROM retired_domain_slugs WHERE slug = ?",
                    (pending, pending, relationship_id, pending),
                ).fetchone()
                if conflict is not None:
                    raise DomainAlreadyRetiredError(f"Alias '{pending}' is unavailable")
                old_alias = row["custom_alias"]
                if old_alias and old_alias != pending:
                    conn.execute(
                        "INSERT OR IGNORE INTO retired_domain_slugs(slug, former_relationship_id, retired_at) VALUES (?, ?, ?)",
                        (old_alias, relationship_id, utc_now()),
                    )
                conn.execute(
                    """
                    UPDATE aurum_domains
                    SET custom_alias = ?, pending_alias = NULL, pending_alias_proposed_by = NULL,
                        public_subdomain_preview = ?
                    WHERE relationship_id = ?
                    """,
                    (pending, f"{pending}.{self.public_root_domain}", relationship_id),
                )
                updated = conn.execute(
                    "SELECT * FROM aurum_domains WHERE relationship_id = ?",
                    (relationship_id,),
                ).fetchone()
                conn.execute("COMMIT")
                return self._row_to_record(updated)
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

    def authorize_access(
        self,
        *,
        domain_identifier: str,
        requester_vid: Optional[str],
        actor: str = "user",
        allow_revoked_export: bool = False,
    ) -> DomainRecord:
        """Verify cryptographic/identity membership before granting access to a domain.

        Knowing `domain_identifier` (slug, URI, or vmail domain) is NEVER sufficient by itself.
        """
        PrivacyDomainGuard.assert_reader_allowed(
            actor=actor,
            scope="relationship_meta",
            relationship_id=domain_identifier,
        )
        if not requester_vid:
            raise DomainAccessDeniedError("Authenticated participant V-ID is required; domain name is not a credential")
        ident = (domain_identifier or "").strip().lower()
        if ident.startswith(VOS_PRIVATE_SCHEME):
            ident = ident[len(VOS_PRIVATE_SCHEME) :]
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    """
                    SELECT * FROM aurum_domains
                    WHERE relationship_id = ?
                       OR domain_slug = ?
                       OR custom_alias = ?
                       OR vmail_private_domain = ?
                       OR public_subdomain_preview = ?
                    """,
                    (domain_identifier, ident, ident, ident, ident),
                ).fetchone()
            finally:
                conn.close()
        if row is None:
            # Uniform denial prevents domain enumeration by third parties.
            raise DomainAccessDeniedError("Access denied")
        if requester_vid not in (row["member_a_vid"], row["member_b_vid"]):
            raise DomainAccessDeniedError("Access denied")
        if row["status"] != "active" and not allow_revoked_export:
            raise DomainAccessDeniedError("Domain is revoked; new private traffic is stopped")
        return self._row_to_record(row)

    def revoke_on_unbind(self, *, relationship_id: str, actor_vid: str) -> DomainRecord:
        """Revoke domain on unbind and permanently retire its slug and custom alias."""
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = conn.execute(
                    "SELECT * FROM aurum_domains WHERE relationship_id = ?",
                    (relationship_id,),
                ).fetchone()
                if row is None:
                    raise AurumDomainError("Domain not found for relationship")
                if actor_vid not in (row["member_a_vid"], row["member_b_vid"]):
                    raise DomainAccessDeniedError("Only a bound participant may revoke the domain on unbind")
                now = utc_now()
                conn.execute(
                    """
                    UPDATE aurum_domains
                    SET status = 'revoked', revoked_at = COALESCE(revoked_at, ?),
                        pending_alias = NULL, pending_alias_proposed_by = NULL
                    WHERE relationship_id = ?
                    """,
                    (now, relationship_id),
                )
                conn.execute(
                    "INSERT OR IGNORE INTO retired_domain_slugs(slug, former_relationship_id, retired_at) VALUES (?, ?, ?)",
                    (row["domain_slug"], relationship_id, now),
                )
                if row["custom_alias"]:
                    conn.execute(
                        "INSERT OR IGNORE INTO retired_domain_slugs(slug, former_relationship_id, retired_at) VALUES (?, ?, ?)",
                        (row["custom_alias"], relationship_id, now),
                    )
                updated = conn.execute(
                    "SELECT * FROM aurum_domains WHERE relationship_id = ?",
                    (relationship_id,),
                ).fetchone()
                conn.execute("COMMIT")
                return self._row_to_record(updated)
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()

    def is_slug_retired(self, slug: str) -> bool:
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute("SELECT 1 FROM retired_domain_slugs WHERE slug = ?", (slug.strip().lower(),)).fetchone()
                return row is not None
            finally:
                conn.close()

    def get_for_relationship(self, relationship_id: str, *, requester_vid: str) -> Optional[DomainRecord]:
        try:
            return self.authorize_access(
                domain_identifier=relationship_id,
                requester_vid=requester_vid,
                allow_revoked_export=True,
            )
        except DomainAccessDeniedError:
            return None
