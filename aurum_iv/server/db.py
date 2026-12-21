"""SQLite storage layer for AURUM IV zero-knowledge relay & atomic 1:1 binding."""
from __future__ import annotations

import contextlib
import os
import sqlite3
import threading
from pathlib import Path
from typing import Iterator

SCHEMA_SQL = """
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS accounts (
    vid TEXT PRIMARY KEY,
    account_pub TEXT NOT NULL UNIQUE,
    display_name TEXT NOT NULL DEFAULT '',
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS devices (
    device_id TEXT PRIMARY KEY,
    vid TEXT NOT NULL REFERENCES accounts(vid),
    device_label TEXT NOT NULL DEFAULT 'Device',
    device_sig_pub TEXT NOT NULL,
    device_dh_pub TEXT NOT NULL,
    ik_dh_sig TEXT NOT NULL,
    device_auth_sig TEXT NOT NULL,
    device_auth_issued_at TEXT NOT NULL,
    spk_id INTEGER NOT NULL,
    spk_pub TEXT NOT NULL,
    spk_sig TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('active', 'revoked')),
    created_at TEXT NOT NULL,
    revoked_at TEXT,
    last_seen_at TEXT NOT NULL,
    presence_opt_in INTEGER NOT NULL DEFAULT 0
);

CREATE INDEX IF NOT EXISTS idx_devices_vid_status ON devices(vid, status);

CREATE TABLE IF NOT EXISTS one_time_prekeys (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id TEXT NOT NULL REFERENCES devices(device_id),
    opk_id INTEGER NOT NULL,
    opk_pub TEXT NOT NULL,
    consumed INTEGER NOT NULL DEFAULT 0,
    UNIQUE(device_id, opk_id)
);

CREATE INDEX IF NOT EXISTS idx_opk_avail ON one_time_prekeys(device_id, consumed, opk_id);

-- Aurelia: optional Matrix Olm (vodozemac) identity + OTKs published alongside legacy X3DH.
CREATE TABLE IF NOT EXISTS olm_device_identity (
    device_id TEXT PRIMARY KEY REFERENCES devices(device_id),
    curve25519_b64 TEXT NOT NULL,
    ed25519_b64 TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS olm_one_time_keys (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    device_id TEXT NOT NULL REFERENCES devices(device_id),
    key_id TEXT NOT NULL,
    key_pub_b64 TEXT NOT NULL,
    consumed INTEGER NOT NULL DEFAULT 0,
    UNIQUE(device_id, key_id)
);

CREATE INDEX IF NOT EXISTS idx_olm_otk_avail ON olm_one_time_keys(device_id, consumed, key_id);

CREATE TABLE IF NOT EXISTS invitations (
    invite_id TEXT PRIMARY KEY,
    invite_code TEXT NOT NULL UNIQUE,
    invite_token_hash TEXT NOT NULL,
    creator_vid TEXT NOT NULL REFERENCES accounts(vid),
    invitee_vid TEXT REFERENCES accounts(vid),
    invitee_accept_sig TEXT,
    status TEXT NOT NULL CHECK(status IN ('open', 'pending_creator_confirm', 'bound', 'cancelled', 'expired')),
    created_at TEXT NOT NULL,
    expires_at TEXT NOT NULL,
    invitee_accepted_at TEXT,
    confirmed_at TEXT
);

CREATE INDEX IF NOT EXISTS idx_invitations_creator ON invitations(creator_vid, status);

CREATE TABLE IF NOT EXISTS relationships (
    relationship_id TEXT PRIMARY KEY,
    vid_a TEXT NOT NULL REFERENCES accounts(vid),
    vid_b TEXT NOT NULL REFERENCES accounts(vid),
    status TEXT NOT NULL CHECK(status IN ('active', 'unbound')),
    created_at TEXT NOT NULL,
    unbound_at TEXT,
    unbound_by TEXT
);

-- HARD ATOMIC INVARIANT: each V-ID can hold at most ONE active binding at any instant.
CREATE TABLE IF NOT EXISTS active_bindings (
    vid TEXT PRIMARY KEY REFERENCES accounts(vid),
    peer_vid TEXT NOT NULL UNIQUE REFERENCES accounts(vid),
    relationship_id TEXT NOT NULL REFERENCES relationships(relationship_id),
    bound_at TEXT NOT NULL,
    CHECK(vid != peer_vid)
);

-- Zero-knowledge ciphertext queue: holds ONLY encrypted envelopes, NEVER plaintext.
CREATE TABLE IF NOT EXISTS relay_envelopes (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    msg_id TEXT NOT NULL,
    relationship_id TEXT NOT NULL REFERENCES relationships(relationship_id),
    sender_vid TEXT NOT NULL,
    sender_device_id TEXT NOT NULL,
    recipient_vid TEXT NOT NULL,
    recipient_device_id TEXT NOT NULL,
    envelope_json TEXT NOT NULL,
    delivered INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    UNIQUE(msg_id, recipient_device_id)
);

CREATE INDEX IF NOT EXISTS idx_envelopes_recipient ON relay_envelopes(recipient_vid, recipient_device_id, delivered, seq);

-- Zero-knowledge encrypted attachment metadata (opaque blobs live on disk).
CREATE TABLE IF NOT EXISTS relay_attachments (
    attachment_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL REFERENCES relationships(relationship_id),
    uploader_vid TEXT NOT NULL,
    ciphertext_sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    rel_path TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS auth_nonces (
    nonce TEXT PRIMARY KEY,
    seen_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS security_events (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    target_vid TEXT NOT NULL,
    event_type TEXT NOT NULL,
    detail_json TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_sec_events_target ON security_events(target_vid, seq);

-- Zero-Python / Olm-native mailbox (Bearer token auth; no Hybrid DeviceKeyMaterial).
CREATE TABLE IF NOT EXISTS native_devices (
    device_id TEXT PRIMARY KEY,
    v_id TEXT NOT NULL,
    display_name TEXT NOT NULL DEFAULT '',
    ed25519_b64 TEXT NOT NULL,
    curve25519_b64 TEXT NOT NULL,
    token_hash TEXT NOT NULL,
    created_at TEXT NOT NULL,
    last_seen_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_native_devices_vid ON native_devices(v_id);

CREATE TABLE IF NOT EXISTS native_bindings (
    domain_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    vid_a TEXT NOT NULL,
    vid_b TEXT NOT NULL,
    device_a TEXT,
    device_b TEXT,
    bound_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS native_envelopes (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    msg_id TEXT NOT NULL,
    domain_id TEXT NOT NULL,
    sender_vid TEXT NOT NULL,
    sender_device_id TEXT NOT NULL,
    recipient_vid TEXT NOT NULL,
    recipient_device_id TEXT NOT NULL,
    envelope_json TEXT NOT NULL,
    created_at TEXT NOT NULL,
    UNIQUE(msg_id, recipient_device_id)
);
CREATE INDEX IF NOT EXISTS idx_native_envelopes_pull
    ON native_envelopes(recipient_vid, recipient_device_id, domain_id, seq);

CREATE INDEX IF NOT EXISTS idx_native_inbox_cursor
    ON native_envelopes(recipient_vid, recipient_device_id, seq);

-- Retain only a digest after ACK, so a lost POST response cannot redeliver a message.
CREATE TABLE IF NOT EXISTS native_receipts (
    recipient_device_id TEXT NOT NULL,
    msg_id TEXT NOT NULL,
    digest TEXT NOT NULL,
    seq INTEGER NOT NULL,
    PRIMARY KEY(recipient_device_id, msg_id)
);

CREATE TABLE IF NOT EXISTS native_attachments (
    attachment_id TEXT PRIMARY KEY,
    domain_id TEXT NOT NULL,
    uploader_vid TEXT NOT NULL,
    ciphertext_sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    rel_path TEXT NOT NULL,
    created_at TEXT NOT NULL
);
"""


class RelayDB:
    """Thread-safe SQLite database with WAL mode and BEGIN IMMEDIATE atomic transactions."""

    def __init__(self, db_path: Path):
        self.db_path = Path(db_path).resolve()
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(self.db_path.parent, 0o700)
        except OSError:
            pass
        self._write_lock = threading.RLock()
        self._init_schema()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(
            str(self.db_path),
            timeout=15.0,
            isolation_level=None,  # Explicit transaction control
            check_same_thread=False,
        )
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode = WAL;")
        conn.execute("PRAGMA synchronous = NORMAL;")
        conn.execute("PRAGMA foreign_keys = ON;")
        conn.execute("PRAGMA busy_timeout = 10000;")
        return conn

    def _init_schema(self) -> None:
        with self._write_lock:
            conn = self._connect()
            try:
                conn.executescript(SCHEMA_SQL)
            finally:
                conn.close()
        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass

    @contextlib.contextmanager
    def read(self) -> Iterator[sqlite3.Connection]:
        conn = self._connect()
        try:
            yield conn
        finally:
            conn.close()

    @contextlib.contextmanager
    def immediate_tx(self) -> Iterator[sqlite3.Connection]:
        """Serialize write transactions atomically via lock + SQLite BEGIN IMMEDIATE."""
        with self._write_lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE;")
                yield conn
                conn.execute("COMMIT;")
            except Exception:
                try:
                    conn.execute("ROLLBACK;")
                except sqlite3.Error:
                    pass
                raise
            finally:
                conn.close()
