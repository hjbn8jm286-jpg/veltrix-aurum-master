"""Encrypted local SQLite database for an AURUM IV device.

All private keys, ratchet sessions, messages, letters, memories, time capsules,
and attachment descriptors are encrypted at rest using LocalVault (Scrypt + AES-256-GCM).
No plaintext private content is stored unencrypted in SQLite columns.
All relationship data is strictly partitioned by relationship_id.
"""
from __future__ import annotations

import contextlib
import hmac
import os
import secrets
import sqlite3
import threading
from pathlib import Path
from typing import Any, Dict, Iterator, List, Optional

from ..crypto import LocalVault, TamperDetectedError, utc_now

CLIENT_SCHEMA_SQL = """
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS vault_meta (
    id INTEGER PRIMARY KEY CHECK(id = 1),
    salt_hex TEXT NOT NULL,
    scrypt_n INTEGER NOT NULL,
    verifier TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS sealed_kv (
    namespace TEXT NOT NULL,
    key TEXT NOT NULL,
    sealed_value TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(namespace, key)
);

CREATE TABLE IF NOT EXISTS relationships_local (
    relationship_id TEXT PRIMARY KEY,
    status TEXT NOT NULL CHECK(status IN ('active', 'unbound')),
    sealed_meta TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS ratchet_sessions (
    session_key TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    peer_device_id TEXT NOT NULL,
    sealed_state TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS messages_local (
    msg_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    direction TEXT NOT NULL CHECK(direction IN ('in', 'out')),
    created_at TEXT NOT NULL,
    delivery_status TEXT NOT NULL,
    sealed_payload TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_msg_rel_time ON messages_local(relationship_id, created_at);

CREATE TABLE IF NOT EXISTS letters_local (
    letter_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    created_at TEXT NOT NULL,
    deliver_at TEXT,
    sealed_payload TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_letters_rel ON letters_local(relationship_id, created_at);

CREATE TABLE IF NOT EXISTS memories_local (
    memory_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    created_at TEXT NOT NULL,
    starred INTEGER NOT NULL DEFAULT 0,
    sealed_payload TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_memories_rel ON memories_local(relationship_id, created_at);

CREATE TABLE IF NOT EXISTS time_capsules_local (
    capsule_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    created_at TEXT NOT NULL,
    unlock_at TEXT NOT NULL,
    sealed_payload TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_capsules_rel ON time_capsules_local(relationship_id, unlock_at);

CREATE TABLE IF NOT EXISTS security_alerts_local (
    alert_id TEXT PRIMARY KEY,
    created_at TEXT NOT NULL,
    acknowledged INTEGER NOT NULL DEFAULT 0,
    sealed_payload TEXT NOT NULL
);
"""


class VaultPassphraseError(ValueError):
    pass


class EncryptedClientStore:
    def __init__(self, db_path: Path, passphrase: str, *, scrypt_n: int = 2**15):
        self.db_path = Path(db_path).resolve()
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(self.db_path.parent, 0o700)
        except OSError:
            pass
        self._lock = threading.RLock()
        self._init_schema()
        self.vault = self._unlock_or_init(passphrase, scrypt_n=scrypt_n)

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path), timeout=15.0, isolation_level=None, check_same_thread=False)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA journal_mode = WAL;")
        conn.execute("PRAGMA foreign_keys = ON;")
        return conn

    def _init_schema(self) -> None:
        with self._lock:
            conn = self._connect()
            try:
                conn.executescript(CLIENT_SCHEMA_SQL)
            finally:
                conn.close()
        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass

    @contextlib.contextmanager
    def tx(self) -> Iterator[sqlite3.Connection]:
        with self._lock:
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

    @contextlib.contextmanager
    def read(self) -> Iterator[sqlite3.Connection]:
        conn = self._connect()
        try:
            yield conn
        finally:
            conn.close()

    def _unlock_or_init(self, passphrase: str, *, scrypt_n: int) -> LocalVault:
        with self.tx() as conn:
            row = conn.execute("SELECT salt_hex, scrypt_n, verifier FROM vault_meta WHERE id = 1").fetchone()
            if not row:
                salt = secrets.token_bytes(16)
                vault = LocalVault.from_passphrase(passphrase, salt, scrypt_n=scrypt_n)
                conn.execute(
                    "INSERT INTO vault_meta(id, salt_hex, scrypt_n, verifier, created_at) VALUES (1, ?, ?, ?, ?)",
                    (salt.hex(), scrypt_n, vault.verifier_token(), utc_now()),
                )
                return vault
            salt = bytes.fromhex(row["salt_hex"])
            vault = LocalVault.from_passphrase(passphrase, salt, scrypt_n=int(row["scrypt_n"]))
            if not hmac.compare_digest(vault.verifier_token(), row["verifier"]):
                raise VaultPassphraseError("Incorrect local vault passphrase")
            return vault

    # ------------------------------------------------------------------
    # Sealed KV (identity keys, quiet prefs, pinned peer keys, cursors)
    # ------------------------------------------------------------------

    def set_kv(self, namespace: str, key: str, obj: Any) -> None:
        sealed = self.vault.seal_json(obj, purpose="kv", aad=f"{namespace}:{key}")
        with self.tx() as conn:
            conn.execute(
                """INSERT INTO sealed_kv(namespace, key, sealed_value, updated_at) VALUES (?, ?, ?, ?)
                   ON CONFLICT(namespace, key) DO UPDATE SET sealed_value=excluded.sealed_value, updated_at=excluded.updated_at""",
                (namespace, key, sealed, utc_now()),
            )

    def get_kv(self, namespace: str, key: str, default: Any = None) -> Any:
        with self.read() as conn:
            row = conn.execute(
                "SELECT sealed_value FROM sealed_kv WHERE namespace = ? AND key = ?",
                (namespace, key),
            ).fetchone()
        if not row:
            return default
        return self.vault.open_json(row["sealed_value"], purpose="kv", aad=f"{namespace}:{key}")

    def list_kv(self, namespace: str) -> Dict[str, Any]:
        with self.read() as conn:
            rows = conn.execute(
                "SELECT key, sealed_value FROM sealed_kv WHERE namespace = ?",
                (namespace,),
            ).fetchall()
        return {
            r["key"]: self.vault.open_json(r["sealed_value"], purpose="kv", aad=f"{namespace}:{r['key']}")
            for r in rows
        }

    # ------------------------------------------------------------------
    # Relationships (strict partition boundary)
    # ------------------------------------------------------------------

    def upsert_relationship(self, relationship_id: str, status: str, meta: Dict[str, Any]) -> None:
        now = utc_now()
        sealed = self.vault.seal_json(meta, purpose="relationship", aad=relationship_id)
        with self.tx() as conn:
            conn.execute(
                """INSERT INTO relationships_local(relationship_id, status, sealed_meta, created_at, updated_at)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT(relationship_id) DO UPDATE SET status=excluded.status, sealed_meta=excluded.sealed_meta, updated_at=excluded.updated_at""",
                (relationship_id, status, sealed, now, now),
            )

    def get_relationship(self, relationship_id: str) -> Optional[Dict[str, Any]]:
        with self.read() as conn:
            row = conn.execute(
                "SELECT relationship_id, status, sealed_meta, created_at, updated_at FROM relationships_local WHERE relationship_id = ?",
                (relationship_id,),
            ).fetchone()
        if not row:
            return None
        meta = self.vault.open_json(row["sealed_meta"], purpose="relationship", aad=relationship_id)
        return {
            "relationship_id": row["relationship_id"],
            "status": row["status"],
            "created_at": row["created_at"],
            "updated_at": row["updated_at"],
            **meta,
        }

    def mark_relationship_unbound(self, relationship_id: str, unbound_by: str) -> None:
        rel = self.get_relationship(relationship_id) or {}
        rel["unbound_by"] = unbound_by
        rel["unbound_at"] = utc_now()
        self.upsert_relationship(relationship_id, "unbound", rel)

    # ------------------------------------------------------------------
    # Ratchet Sessions (encrypted at rest, partitioned by relationship_id)
    # ------------------------------------------------------------------

    def save_ratchet(self, relationship_id: str, peer_device_id: str, session_dict: Dict[str, Any]) -> None:
        skey = f"{relationship_id}:{peer_device_id}"
        sealed = self.vault.seal_json(session_dict, purpose="ratchet", aad=skey)
        with self.tx() as conn:
            conn.execute(
                """INSERT INTO ratchet_sessions(session_key, relationship_id, peer_device_id, sealed_state, updated_at)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT(session_key) DO UPDATE SET sealed_state=excluded.sealed_state, updated_at=excluded.updated_at""",
                (skey, relationship_id, peer_device_id, sealed, utc_now()),
            )

    def load_ratchet(self, relationship_id: str, peer_device_id: str) -> Optional[Dict[str, Any]]:
        skey = f"{relationship_id}:{peer_device_id}"
        with self.read() as conn:
            row = conn.execute(
                "SELECT sealed_state FROM ratchet_sessions WHERE session_key = ?",
                (skey,),
            ).fetchone()
        if not row:
            return None
        return self.vault.open_json(row["sealed_state"], purpose="ratchet", aad=skey)

    # ------------------------------------------------------------------
    # Messages (encrypted at rest, strictly scoped to relationship_id)
    # ------------------------------------------------------------------

    def save_message(
        self,
        *,
        msg_id: str,
        relationship_id: str,
        direction: str,
        created_at: str,
        delivery_status: str,
        payload: Dict[str, Any],
    ) -> None:
        sealed = self.vault.seal_json(payload, purpose="message", aad=f"{relationship_id}:{msg_id}")
        with self.tx() as conn:
            conn.execute(
                """INSERT INTO messages_local(msg_id, relationship_id, direction, created_at, delivery_status, sealed_payload)
                   VALUES (?, ?, ?, ?, ?, ?)
                   ON CONFLICT(msg_id) DO UPDATE SET delivery_status=excluded.delivery_status, sealed_payload=excluded.sealed_payload""",
                (msg_id, relationship_id, direction, created_at, delivery_status, sealed),
            )

    def update_message_status(self, relationship_id: str, msg_id: str, status: str) -> bool:
        with self.tx() as conn:
            cur = conn.execute(
                "UPDATE messages_local SET delivery_status = ? WHERE relationship_id = ? AND msg_id = ?",
                (status, relationship_id, msg_id),
            )
            return cur.rowcount > 0

    def get_message(self, relationship_id: str, msg_id: str) -> Optional[Dict[str, Any]]:
        with self.read() as conn:
            r = conn.execute(
                """SELECT msg_id, relationship_id, direction, created_at, delivery_status, sealed_payload
                   FROM messages_local WHERE relationship_id = ? AND msg_id = ?""",
                (relationship_id, msg_id),
            ).fetchone()
        if r is None:
            return None
        body = self.vault.open_json(r["sealed_payload"], purpose="message", aad=f"{relationship_id}:{r['msg_id']}")
        return {
            "msg_id": r["msg_id"],
            "relationship_id": r["relationship_id"],
            "direction": r["direction"],
            "created_at": r["created_at"],
            "delivery_status": r["delivery_status"],
            **body,
        }

    def mutate_message_payload(self, relationship_id: str, msg_id: str, updates: Dict[str, Any]) -> Optional[Dict[str, Any]]:
        with self.tx() as conn:
            r = conn.execute(
                "SELECT direction, created_at, delivery_status, sealed_payload FROM messages_local WHERE relationship_id = ? AND msg_id = ?",
                (relationship_id, msg_id),
            ).fetchone()
            if r is None:
                return None
            body = self.vault.open_json(r["sealed_payload"], purpose="message", aad=f"{relationship_id}:{msg_id}")
            body.update(updates)
            sealed = self.vault.seal_json(body, purpose="message", aad=f"{relationship_id}:{msg_id}")
            conn.execute(
                "UPDATE messages_local SET sealed_payload = ? WHERE relationship_id = ? AND msg_id = ?",
                (sealed, relationship_id, msg_id),
            )
            return {
                "msg_id": msg_id,
                "relationship_id": relationship_id,
                "direction": r["direction"],
                "created_at": r["created_at"],
                "delivery_status": r["delivery_status"],
                **body,
            }

    def delete_local_message(self, relationship_id: str, msg_id: str) -> bool:
        with self.tx() as conn:
            cur = conn.execute(
                "DELETE FROM messages_local WHERE relationship_id = ? AND msg_id = ?",
                (relationship_id, msg_id),
            )
            return cur.rowcount > 0

    def list_messages(self, relationship_id: str, limit: int = 200) -> List[Dict[str, Any]]:
        with self.read() as conn:
            rows = conn.execute(
                """SELECT msg_id, relationship_id, direction, created_at, delivery_status, sealed_payload
                   FROM messages_local WHERE relationship_id = ? ORDER BY created_at ASC LIMIT ?""",
                (relationship_id, limit),
            ).fetchall()
        out = []
        for r in rows:
            body = self.vault.open_json(r["sealed_payload"], purpose="message", aad=f"{relationship_id}:{r['msg_id']}")
            out.append(
                {
                    "msg_id": r["msg_id"],
                    "relationship_id": r["relationship_id"],
                    "direction": r["direction"],
                    "created_at": r["created_at"],
                    "delivery_status": r["delivery_status"],
                    **body,
                }
            )
        return out

    def search_messages(self, relationship_id: str, query: str) -> List[Dict[str, Any]]:
        """Local-only plaintext search inside unlocked client memory (never touches server)."""
        q = (query or "").strip().lower()
        if not q:
            return []
        matches = []
        for m in self.list_messages(relationship_id, limit=2000):
            hay = " ".join(
                [
                    str(m.get("text") or ""),
                    str(m.get("caption") or ""),
                    str((m.get("attachment") or {}).get("filename") or ""),
                ]
            ).lower()
            if q in hay:
                matches.append(m)
        return matches

    # ------------------------------------------------------------------
    # Romantica Features: Letters, Memories, Time Capsules (all encrypted)
    # ------------------------------------------------------------------

    def save_letter(self, letter_id: str, relationship_id: str, created_at: str, deliver_at: Optional[str], payload: Dict[str, Any]) -> None:
        sealed = self.vault.seal_json(payload, purpose="letter", aad=f"{relationship_id}:{letter_id}")
        with self.tx() as conn:
            conn.execute(
                """INSERT INTO letters_local(letter_id, relationship_id, created_at, deliver_at, sealed_payload)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT(letter_id) DO UPDATE SET deliver_at=excluded.deliver_at, sealed_payload=excluded.sealed_payload""",
                (letter_id, relationship_id, created_at, deliver_at, sealed),
            )

    def list_letters(self, relationship_id: str) -> List[Dict[str, Any]]:
        with self.read() as conn:
            rows = conn.execute(
                "SELECT letter_id, created_at, deliver_at, sealed_payload FROM letters_local WHERE relationship_id = ? ORDER BY created_at DESC",
                (relationship_id,),
            ).fetchall()
        out = []
        for r in rows:
            p = self.vault.open_json(r["sealed_payload"], purpose="letter", aad=f"{relationship_id}:{r['letter_id']}")
            out.append({"letter_id": r["letter_id"], "relationship_id": relationship_id, "created_at": r["created_at"], "deliver_at": r["deliver_at"], **p})
        return out

    def save_memory(self, memory_id: str, relationship_id: str, created_at: str, starred: bool, payload: Dict[str, Any]) -> None:
        sealed = self.vault.seal_json(payload, purpose="memory", aad=f"{relationship_id}:{memory_id}")
        with self.tx() as conn:
            conn.execute(
                """INSERT INTO memories_local(memory_id, relationship_id, created_at, starred, sealed_payload)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT(memory_id) DO UPDATE SET starred=excluded.starred, sealed_payload=excluded.sealed_payload""",
                (memory_id, relationship_id, created_at, 1 if starred else 0, sealed),
            )

    def set_memory_starred(self, relationship_id: str, memory_id: str, starred: bool) -> bool:
        with self.tx() as conn:
            cur = conn.execute(
                "UPDATE memories_local SET starred = ? WHERE relationship_id = ? AND memory_id = ?",
                (1 if starred else 0, relationship_id, memory_id),
            )
            return cur.rowcount > 0

    def list_memories(self, relationship_id: str) -> List[Dict[str, Any]]:
        with self.read() as conn:
            rows = conn.execute(
                "SELECT memory_id, created_at, starred, sealed_payload FROM memories_local WHERE relationship_id = ? ORDER BY created_at DESC",
                (relationship_id,),
            ).fetchall()
        out = []
        for r in rows:
            p = self.vault.open_json(r["sealed_payload"], purpose="memory", aad=f"{relationship_id}:{r['memory_id']}")
            # Mutable column state (starred) must win over the immutable original payload.
            out.append({**p, "memory_id": r["memory_id"], "relationship_id": relationship_id, "created_at": r["created_at"], "starred": bool(r["starred"])})
        return out

    def save_time_capsule(self, capsule_id: str, relationship_id: str, created_at: str, unlock_at: str, payload: Dict[str, Any]) -> None:
        sealed = self.vault.seal_json(payload, purpose="time_capsule", aad=f"{relationship_id}:{capsule_id}")
        with self.tx() as conn:
            conn.execute(
                """INSERT INTO time_capsules_local(capsule_id, relationship_id, created_at, unlock_at, sealed_payload)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT(capsule_id) DO UPDATE SET unlock_at=excluded.unlock_at, sealed_payload=excluded.sealed_payload""",
                (capsule_id, relationship_id, created_at, unlock_at, sealed),
            )

    def list_time_capsules(self, relationship_id: str) -> List[Dict[str, Any]]:
        with self.read() as conn:
            rows = conn.execute(
                "SELECT capsule_id, created_at, unlock_at, sealed_payload FROM time_capsules_local WHERE relationship_id = ? ORDER BY unlock_at ASC",
                (relationship_id,),
            ).fetchall()
        out = []
        for r in rows:
            p = self.vault.open_json(r["sealed_payload"], purpose="time_capsule", aad=f"{relationship_id}:{r['capsule_id']}")
            out.append({"capsule_id": r["capsule_id"], "relationship_id": relationship_id, "created_at": r["created_at"], "unlock_at": r["unlock_at"], **p})
        return out

    def add_security_alert(self, alert_id: str, payload: Dict[str, Any]) -> None:
        now = utc_now()
        sealed = self.vault.seal_json(payload, purpose="alert", aad=alert_id)
        with self.tx() as conn:
            conn.execute(
                "INSERT OR IGNORE INTO security_alerts_local(alert_id, created_at, acknowledged, sealed_payload) VALUES (?, ?, 0, ?)",
                (alert_id, now, sealed),
            )

    def list_security_alerts(self) -> List[Dict[str, Any]]:
        with self.read() as conn:
            rows = conn.execute(
                "SELECT alert_id, created_at, acknowledged, sealed_payload FROM security_alerts_local ORDER BY created_at DESC LIMIT 50"
            ).fetchall()
        out = []
        for r in rows:
            p = self.vault.open_json(r["sealed_payload"], purpose="alert", aad=r["alert_id"])
            out.append({"alert_id": r["alert_id"], "created_at": r["created_at"], "acknowledged": bool(r["acknowledged"]), **p})
        return out

    # ------------------------------------------------------------------
    # Full Encrypted Backup Snapshot Export / Restore
    # ------------------------------------------------------------------

    def export_snapshot(self) -> Dict[str, Any]:
        """Decrypt all records in memory solely for immediate re-encryption into a portable backup."""
        with self.read() as conn:
            kv_rows = conn.execute("SELECT namespace, key, sealed_value FROM sealed_kv").fetchall()
            rel_rows = conn.execute("SELECT relationship_id, status, sealed_meta, created_at, updated_at FROM relationships_local").fetchall()
            rat_rows = conn.execute("SELECT session_key, relationship_id, peer_device_id, sealed_state FROM ratchet_sessions").fetchall()
            msg_rows = conn.execute("SELECT msg_id, relationship_id, direction, created_at, delivery_status, sealed_payload FROM messages_local").fetchall()
            let_rows = conn.execute("SELECT letter_id, relationship_id, created_at, deliver_at, sealed_payload FROM letters_local").fetchall()
            mem_rows = conn.execute("SELECT memory_id, relationship_id, created_at, starred, sealed_payload FROM memories_local").fetchall()
            cap_rows = conn.execute("SELECT capsule_id, relationship_id, created_at, unlock_at, sealed_payload FROM time_capsules_local").fetchall()

        return {
            "kv": [
                {
                    "namespace": r["namespace"],
                    "key": r["key"],
                    "value": self.vault.open_json(r["sealed_value"], purpose="kv", aad=f"{r['namespace']}:{r['key']}"),
                }
                for r in kv_rows
            ],
            "relationships": [
                {
                    "relationship_id": r["relationship_id"],
                    "status": r["status"],
                    "meta": self.vault.open_json(r["sealed_meta"], purpose="relationship", aad=r["relationship_id"]),
                }
                for r in rel_rows
            ],
            "ratchets": [
                {
                    "relationship_id": r["relationship_id"],
                    "peer_device_id": r["peer_device_id"],
                    "state": self.vault.open_json(r["sealed_state"], purpose="ratchet", aad=r["session_key"]),
                }
                for r in rat_rows
            ],
            "messages": [
                {
                    "msg_id": r["msg_id"],
                    "relationship_id": r["relationship_id"],
                    "direction": r["direction"],
                    "created_at": r["created_at"],
                    "delivery_status": r["delivery_status"],
                    "payload": self.vault.open_json(r["sealed_payload"], purpose="message", aad=f"{r['relationship_id']}:{r['msg_id']}"),
                }
                for r in msg_rows
            ],
            "letters": [
                {
                    "letter_id": r["letter_id"],
                    "relationship_id": r["relationship_id"],
                    "created_at": r["created_at"],
                    "deliver_at": r["deliver_at"],
                    "payload": self.vault.open_json(r["sealed_payload"], purpose="letter", aad=f"{r['relationship_id']}:{r['letter_id']}"),
                }
                for r in let_rows
            ],
            "memories": [
                {
                    "memory_id": r["memory_id"],
                    "relationship_id": r["relationship_id"],
                    "created_at": r["created_at"],
                    "starred": bool(r["starred"]),
                    "payload": self.vault.open_json(r["sealed_payload"], purpose="memory", aad=f"{r['relationship_id']}:{r['memory_id']}"),
                }
                for r in mem_rows
            ],
            "time_capsules": [
                {
                    "capsule_id": r["capsule_id"],
                    "relationship_id": r["relationship_id"],
                    "created_at": r["created_at"],
                    "unlock_at": r["unlock_at"],
                    "payload": self.vault.open_json(r["sealed_payload"], purpose="time_capsule", aad=f"{r['relationship_id']}:{r['capsule_id']}"),
                }
                for r in cap_rows
            ],
        }

    def import_snapshot(self, snapshot: Dict[str, Any]) -> Dict[str, int]:
        counts = {"kv": 0, "relationships": 0, "ratchets": 0, "messages": 0, "letters": 0, "memories": 0, "time_capsules": 0}
        for item in snapshot.get("kv", []):
            self.set_kv(item["namespace"], item["key"], item["value"])
            counts["kv"] += 1
        for r in snapshot.get("relationships", []):
            self.upsert_relationship(r["relationship_id"], r["status"], r["meta"])
            counts["relationships"] += 1
        for s in snapshot.get("ratchets", []):
            self.save_ratchet(s["relationship_id"], s["peer_device_id"], s["state"])
            counts["ratchets"] += 1
        for m in snapshot.get("messages", []):
            self.save_message(
                msg_id=m["msg_id"],
                relationship_id=m["relationship_id"],
                direction=m["direction"],
                created_at=m["created_at"],
                delivery_status=m["delivery_status"],
                payload=m["payload"],
            )
            counts["messages"] += 1
        for lt in snapshot.get("letters", []):
            self.save_letter(lt["letter_id"], lt["relationship_id"], lt["created_at"], lt.get("deliver_at"), lt["payload"])
            counts["letters"] += 1
        for mm in snapshot.get("memories", []):
            self.save_memory(mm["memory_id"], mm["relationship_id"], mm["created_at"], bool(mm.get("starred")), mm["payload"])
            counts["memories"] += 1
        for tc in snapshot.get("time_capsules", []):
            self.save_time_capsule(tc["capsule_id"], tc["relationship_id"], tc["created_at"], tc["unlock_at"], tc["payload"])
            counts["time_capsules"] += 1
        return counts
