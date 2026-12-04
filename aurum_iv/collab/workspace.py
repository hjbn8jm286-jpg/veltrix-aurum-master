"""Practical 1:1 Collaboration Workspace (Chapter 12).

All tools live under Chat tools menu (no extra top-level navigation tabs):
- Shared notes with version history & conflict detection
- Shared calendar (explicitly shared events only — NEVER reads full personal calendars)
- Shared todos (no relationship scores or gamified streaks)
- Optional translation interface (local-first; external AI calls blocked by default unless explicitly opted in)
- Temporary location sharing (default OFF, explicit expiry, instant stop/revoke, zero covert tracking)
"""
from __future__ import annotations

import json
import os
import secrets
import sqlite3
import threading
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Set

from ..crypto import utc_now
from ..sdk_bridge import IsolationViolationError, PrivacyDomainGuard


class CollaborationError(ValueError):
    pass


COLLAB_SCHEMA_SQL = """
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS shared_notes (
    note_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    title TEXT NOT NULL,
    content TEXT NOT NULL,
    version INTEGER NOT NULL DEFAULT 1,
    created_by TEXT NOT NULL,
    updated_by TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS shared_note_revisions (
    rev_id TEXT PRIMARY KEY,
    note_id TEXT NOT NULL REFERENCES shared_notes(note_id) ON DELETE CASCADE,
    version INTEGER NOT NULL,
    editor_vid TEXT NOT NULL,
    content TEXT NOT NULL,
    saved_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS shared_calendar_events (
    event_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    title TEXT NOT NULL,
    starts_at TEXT NOT NULL,
    ends_at TEXT,
    category TEXT NOT NULL DEFAULT 'plan',
    reminder_minutes INTEGER,
    notes TEXT NOT NULL DEFAULT '',
    created_by TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS shared_todos (
    todo_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    title TEXT NOT NULL,
    assigned_to TEXT,
    due_at TEXT,
    completed INTEGER NOT NULL DEFAULT 0,
    completed_at TEXT,
    created_by TEXT NOT NULL,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS temporary_location_shares (
    share_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    sharer_vid TEXT NOT NULL,
    latitude REAL NOT NULL,
    longitude REAL NOT NULL,
    expires_at TEXT NOT NULL,
    active INTEGER NOT NULL DEFAULT 1,
    created_at TEXT NOT NULL,
    stopped_at TEXT
);
"""


class SharedWorkspace:
    def __init__(self, data_dir: Path):
        self.data_dir = Path(data_dir).resolve()
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.db_path = self.data_dir / "collab_workspace.sqlite3"
        self._members: Dict[str, Set[str]] = {}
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
                conn.executescript(COLLAB_SCHEMA_SQL)
            finally:
                conn.close()
        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass

    def register_relationship(self, relationship_id: str, vid_a: str, vid_b: str) -> None:
        with self._lock:
            self._members[relationship_id] = {vid_a, vid_b}

    def _require_member(self, relationship_id: str, actor_vid: str, scope: str, actor: str = "user") -> None:
        allowed = self._members.get(relationship_id)
        PrivacyDomainGuard.assert_reader_allowed(
            actor=actor,
            scope=scope,
            relationship_id=relationship_id,
            requester_vid=actor_vid,
            allowed_vids=allowed,
        )
        if allowed is None:
            raise IsolationViolationError("Relationship not registered in collaboration workspace")

    # -- Shared Notes -------------------------------------------------------------------------
    def create_note(self, *, relationship_id: str, author_vid: str, title: str, content: str) -> Dict[str, Any]:
        self._require_member(relationship_id, author_vid, "shared_notes")
        nid = "note_" + secrets.token_hex(8)
        now = utc_now()
        with self._lock:
            conn = self._connect()
            try:
                conn.execute(
                    "INSERT INTO shared_notes VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?)",
                    (nid, relationship_id, title.strip() or "Untitled", content, author_vid, author_vid, now, now),
                )
                conn.execute(
                    "INSERT INTO shared_note_revisions VALUES (?, ?, 1, ?, ?, ?)",
                    ("nrev_" + secrets.token_hex(6), nid, author_vid, content, now),
                )
            finally:
                conn.close()
        return {"note_id": nid, "title": title.strip() or "Untitled", "content": content, "version": 1, "updated_by": author_vid, "updated_at": now}

    def update_note(
        self,
        *,
        relationship_id: str,
        note_id: str,
        editor_vid: str,
        expected_version: int,
        content: str,
        title: Optional[str] = None,
    ) -> Dict[str, Any]:
        self._require_member(relationship_id, editor_vid, "shared_notes")
        now = utc_now()
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT * FROM shared_notes WHERE note_id = ? AND relationship_id = ?",
                    (note_id, relationship_id),
                ).fetchone()
                if row is None:
                    raise CollaborationError("Shared note not found")
                if int(row["version"]) != int(expected_version):
                    raise CollaborationError(f"Note conflict: expected v{expected_version}, got v{row['version']}")
                nv = int(row["version"]) + 1
                nt = row["title"] if title is None else title.strip()
                conn.execute(
                    "UPDATE shared_notes SET title = ?, content = ?, version = ?, updated_by = ?, updated_at = ? WHERE note_id = ?",
                    (nt, content, nv, editor_vid, now, note_id),
                )
                conn.execute(
                    "INSERT INTO shared_note_revisions VALUES (?, ?, ?, ?, ?, ?)",
                    ("nrev_" + secrets.token_hex(6), note_id, nv, editor_vid, content, now),
                )
            finally:
                conn.close()
        return {"note_id": note_id, "title": nt, "content": content, "version": nv, "updated_by": editor_vid, "updated_at": now}

    def list_notes(self, *, relationship_id: str, requester_vid: str) -> List[Dict[str, Any]]:
        self._require_member(relationship_id, requester_vid, "shared_notes")
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    "SELECT * FROM shared_notes WHERE relationship_id = ? ORDER BY updated_at DESC",
                    (relationship_id,),
                ).fetchall()
                return [dict(r) for r in rows]
            finally:
                conn.close()

    # -- Shared Calendar (explicit shared events ONLY) ----------------------------------------
    def add_calendar_event(
        self,
        *,
        relationship_id: str,
        actor_vid: str,
        title: str,
        starts_at: str,
        ends_at: Optional[str] = None,
        category: str = "plan",
        reminder_minutes: Optional[int] = None,
        notes: str = "",
    ) -> Dict[str, Any]:
        self._require_member(relationship_id, actor_vid, "shared_calendar")
        eid = "evt_" + secrets.token_hex(8)
        now = utc_now()
        with self._lock:
            conn = self._connect()
            try:
                conn.execute(
                    "INSERT INTO shared_calendar_events VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    (eid, relationship_id, title.strip(), starts_at, ends_at, category, reminder_minutes, notes, actor_vid, now),
                )
            finally:
                conn.close()
        return {
            "event_id": eid,
            "title": title.strip(),
            "starts_at": starts_at,
            "ends_at": ends_at,
            "category": category,
            "reminder_minutes": reminder_minutes,
            "reads_personal_system_calendar": False,
        }

    def list_calendar_events(self, *, relationship_id: str, requester_vid: str) -> List[Dict[str, Any]]:
        self._require_member(relationship_id, requester_vid, "shared_calendar")
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    "SELECT * FROM shared_calendar_events WHERE relationship_id = ? ORDER BY starts_at ASC",
                    (relationship_id,),
                ).fetchall()
                return [dict(r) for r in rows]
            finally:
                conn.close()

    # -- Shared Todos (no relationship scores) ------------------------------------------------
    def add_todo(
        self,
        *,
        relationship_id: str,
        actor_vid: str,
        title: str,
        assigned_to: Optional[str] = None,
        due_at: Optional[str] = None,
    ) -> Dict[str, Any]:
        self._require_member(relationship_id, actor_vid, "shared_todos")
        tid = "todo_" + secrets.token_hex(8)
        now = utc_now()
        with self._lock:
            conn = self._connect()
            try:
                conn.execute(
                    "INSERT INTO shared_todos VALUES (?, ?, ?, ?, ?, 0, NULL, ?, ?)",
                    (tid, relationship_id, title.strip(), assigned_to, due_at, actor_vid, now),
                )
            finally:
                conn.close()
        return {"todo_id": tid, "title": title.strip(), "assigned_to": assigned_to, "due_at": due_at, "completed": False}

    def complete_todo(self, *, relationship_id: str, todo_id: str, actor_vid: str, completed: bool = True) -> Dict[str, Any]:
        self._require_member(relationship_id, actor_vid, "shared_todos")
        now = utc_now() if completed else None
        with self._lock:
            conn = self._connect()
            try:
                cur = conn.execute(
                    "UPDATE shared_todos SET completed = ?, completed_at = ? WHERE todo_id = ? AND relationship_id = ?",
                    (1 if completed else 0, now, todo_id, relationship_id),
                )
                if cur.rowcount == 0:
                    raise CollaborationError("Todo not found")
                row = conn.execute("SELECT * FROM shared_todos WHERE todo_id = ?", (todo_id,)).fetchone()
                return dict(row)
            finally:
                conn.close()

    def list_todos(self, *, relationship_id: str, requester_vid: str) -> List[Dict[str, Any]]:
        self._require_member(relationship_id, requester_vid, "shared_todos")
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    "SELECT * FROM shared_todos WHERE relationship_id = ? ORDER BY completed ASC, created_at DESC",
                    (relationship_id,),
                ).fetchall()
                return [dict(r) for r in rows]
            finally:
                conn.close()

    # -- Local-First Translation Gate ---------------------------------------------------------
    @staticmethod
    def translate_text(
        *,
        text: str,
        target_lang: str,
        local_translator: Optional[Callable[[str, str], str]] = None,
        external_model_explicit_opt_in: bool = False,
    ) -> Dict[str, Any]:
        """Prefer local translation; refuse silent external AI upload."""
        if local_translator is not None:
            return {
                "translated": local_translator(text, target_lang),
                "provider": "local",
                "sent_to_external_ai": False,
            }
        if not external_model_explicit_opt_in:
            raise IsolationViolationError(
                "No local translator configured and external AI translation is disabled by default"
            )
        raise CollaborationError("External translation requires a user-configured authorized endpoint")

    # -- Temporary Location Share (default OFF, explicit expiry, instant stop) ----------------
    def start_temporary_location(
        self,
        *,
        relationship_id: str,
        sharer_vid: str,
        latitude: float,
        longitude: float,
        expires_at: str,
        user_explicit_consent: bool = False,
    ) -> Dict[str, Any]:
        self._require_member(relationship_id, sharer_vid, "chat")
        if not user_explicit_consent:
            raise IsolationViolationError("Location sharing is OFF by default and requires explicit consent")
        if not (-90.0 <= latitude <= 90.0 and -180.0 <= longitude <= 180.0):
            raise CollaborationError("Invalid coordinates")
        sid = "loc_" + secrets.token_hex(8)
        now = utc_now()
        with self._lock:
            conn = self._connect()
            try:
                conn.execute(
                    "INSERT INTO temporary_location_shares VALUES (?, ?, ?, ?, ?, ?, 1, ?, NULL)",
                    (sid, relationship_id, sharer_vid, latitude, longitude, expires_at, now),
                )
            finally:
                conn.close()
        return {"share_id": sid, "expires_at": expires_at, "active": True, "continuous_background_tracking": False}

    def stop_temporary_location(self, *, relationship_id: str, share_id: str, actor_vid: str) -> bool:
        self._require_member(relationship_id, actor_vid, "chat")
        with self._lock:
            conn = self._connect()
            try:
                conn.execute(
                    "UPDATE temporary_location_shares SET active = 0, stopped_at = ? WHERE share_id = ? AND relationship_id = ?",
                    (utc_now(), share_id, relationship_id),
                )
            finally:
                conn.close()
        return True
