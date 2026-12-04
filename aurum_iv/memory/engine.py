"""MEMORIA engine — Chapter 10 private content publishing & shared historical archive.

Design invariants:
- Text-first publishing is a first-class capability (never requires uploading an image).
- Supports short notes, long-form articles, diaries, prose, poetry, stories, photos/albums,
  video, audio/voice/readings/original music, files, saved V-Mail Private letters,
  selected chat excerpts, important dates, and co-authored stories.
- Draft auto-save, revision history, version restore, and optimistic concurrency conflict detection.
- Genuine JPEG EXIF/GPS metadata stripping when requested by the user (preserves original image quality).
- Distinguishes captured_at, published_at, uploaded_at, and commemorated_date.
- Strictly 2-person private space: NO followers, rankings, recommendation algorithms, public feeds,
  streaks, relationship scores, ads, or automatic sync to public timelines or shared memory stores.
- Normal personal data export is ALWAYS available (never blocked by the 1-year commemorative book gate).
"""
from __future__ import annotations

import hashlib
import json
import os
import secrets
import sqlite3
import threading
from pathlib import Path
from typing import Any, Dict, List, Optional, Set, Tuple

from ..crypto import utc_now
from ..sdk_bridge import IsolationViolationError, PrivacyDomainGuard

CONTENT_KINDS: Set[str] = {
    "text",
    "short_note",
    "long_article",
    "diary",
    "prose",
    "poem",
    "story",
    "photo_post",
    "album",
    "video",
    "audio",
    "voice_record",
    "reading",
    "original_music",
    "file",
    "letter_archive",
    "chat_excerpt",
    "call_clip",
    "milestone",
    "shared_experience",
}


class MemoryAccessError(IsolationViolationError):
    pass


class EditConflictError(ValueError):
    def __init__(self, expected_version: int, actual_version: int):
        super().__init__(f"Edit conflict: expected version {expected_version}, current version is {actual_version}")
        self.expected_version = expected_version
        self.actual_version = actual_version


def strip_jpeg_exif(data: bytes) -> bytes:
    """Remove APP1 (EXIF/XMP/GPS) and COM segments from a JPEG while keeping image scan data intact."""
    if len(data) < 4 or data[:2] != b"\xff\xd8":
        return data
    out = bytearray(b"\xff\xd8")
    i = 2
    n = len(data)
    while i < n:
        if data[i] != 0xFF:
            out.extend(data[i:])
            break
        # Skip padding 0xFF bytes
        j = i
        while j < n and data[j] == 0xFF:
            j += 1
        if j >= n:
            break
        marker = data[j]
        # Start of Scan (0xDA) or End of Image (0xD9): copy remainder verbatim
        if marker == 0xDA or marker == 0xD9:
            out.extend(data[i:])
            break
        # Standalone markers without length (RST0..RST7, TEM)
        if 0xD0 <= marker <= 0xD7 or marker == 0x01:
            out.extend(data[i : j + 1])
            i = j + 1
            continue
        if j + 2 >= n:
            out.extend(data[i:])
            break
        seg_len = int.from_bytes(data[j + 1 : j + 3], "big")
        seg_end = j + 1 + seg_len
        if seg_len < 2 or seg_end > n:
            out.extend(data[i:])
            break
        # Strip APP1 (0xE1 = EXIF/GPS/XMP), APP13 (0xED = IPTC), and COM (0xFE)
        if marker in (0xE1, 0xED, 0xFE):
            i = seg_end
            continue
        out.extend(data[i:seg_end])
        i = seg_end
    return bytes(out)


MEMORY_SCHEMA_SQL = """
PRAGMA foreign_keys = ON;

CREATE TABLE IF NOT EXISTS memory_entries (
    entry_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    author_vid TEXT NOT NULL,
    kind TEXT NOT NULL,
    title TEXT NOT NULL DEFAULT '',
    body_markdown TEXT NOT NULL DEFAULT '',
    status TEXT NOT NULL CHECK(status IN ('draft', 'published', 'deleted')),
    shared_with_peer INTEGER NOT NULL DEFAULT 1,
    co_editable INTEGER NOT NULL DEFAULT 0,
    book_eligible_author INTEGER NOT NULL DEFAULT 1,
    book_eligible_peer INTEGER NOT NULL DEFAULT 0,
    album_name TEXT,
    tags_json TEXT NOT NULL DEFAULT '[]',
    attachments_json TEXT NOT NULL DEFAULT '[]',
    source_ref_json TEXT,
    captured_at TEXT,
    published_at TEXT,
    uploaded_at TEXT NOT NULL,
    commemorated_date TEXT,
    version INTEGER NOT NULL DEFAULT 1,
    last_edited_by TEXT NOT NULL,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_mem_rel_pub ON memory_entries(relationship_id, status, published_at);

CREATE TABLE IF NOT EXISTS memory_revisions (
    revision_id TEXT PRIMARY KEY,
    entry_id TEXT NOT NULL REFERENCES memory_entries(entry_id) ON DELETE CASCADE,
    version INTEGER NOT NULL,
    editor_vid TEXT NOT NULL,
    title TEXT NOT NULL,
    body_markdown TEXT NOT NULL,
    saved_at TEXT NOT NULL,
    UNIQUE(entry_id, version)
);

CREATE TABLE IF NOT EXISTS memory_reactions (
    entry_id TEXT NOT NULL REFERENCES memory_entries(entry_id) ON DELETE CASCADE,
    actor_vid TEXT NOT NULL,
    reaction TEXT NOT NULL DEFAULT 'heart',
    created_at TEXT NOT NULL,
    PRIMARY KEY(entry_id, actor_vid)
);

CREATE TABLE IF NOT EXISTS memory_favorites (
    entry_id TEXT NOT NULL REFERENCES memory_entries(entry_id) ON DELETE CASCADE,
    actor_vid TEXT NOT NULL,
    created_at TEXT NOT NULL,
    PRIMARY KEY(entry_id, actor_vid)
);

CREATE TABLE IF NOT EXISTS memory_comments (
    comment_id TEXT PRIMARY KEY,
    entry_id TEXT NOT NULL REFERENCES memory_entries(entry_id) ON DELETE CASCADE,
    author_vid TEXT NOT NULL,
    reply_to_comment_id TEXT,
    body TEXT NOT NULL,
    book_authorized INTEGER NOT NULL DEFAULT 1,
    created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS memory_media_blobs (
    media_id TEXT PRIMARY KEY,
    relationship_id TEXT NOT NULL,
    uploader_vid TEXT NOT NULL,
    filename TEXT NOT NULL,
    mime_type TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    exif_stripped INTEGER NOT NULL DEFAULT 0,
    width_px INTEGER,
    height_px INTEGER,
    rel_path TEXT NOT NULL,
    created_at TEXT NOT NULL
);
"""


class MemoryArchiveEngine:
    """Strict 1:1 private Memory publishing & shared history archive engine."""

    def __init__(self, data_dir: Path):
        self.data_dir = Path(data_dir).resolve()
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.db_path = self.data_dir / "memory_archive.sqlite3"
        self.media_dir = self.data_dir / "memory_media"
        self.media_dir.mkdir(parents=True, exist_ok=True)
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
                conn.executescript(MEMORY_SCHEMA_SQL)
            finally:
                conn.close()
        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass

    def register_relationship_members(self, relationship_id: str, vid_a: str, vid_b: str) -> None:
        if not relationship_id or not vid_a or not vid_b or vid_a == vid_b:
            raise ValueError("Two distinct participants required")
        with self._lock:
            self._members[relationship_id] = {vid_a, vid_b}

    def _require_member(self, relationship_id: str, requester_vid: str, actor: str = "user") -> Set[str]:
        allowed = self._members.get(relationship_id)
        PrivacyDomainGuard.assert_reader_allowed(
            actor=actor,
            scope="memory",
            relationship_id=relationship_id,
            requester_vid=requester_vid,
            allowed_vids=allowed,
        )
        if allowed is None:
            raise MemoryAccessError("Relationship is not registered in Memory archive")
        return allowed

    def store_media(
        self,
        *,
        relationship_id: str,
        uploader_vid: str,
        filename: str,
        mime_type: str,
        raw_bytes: bytes,
        strip_exif: bool = False,
        width_px: Optional[int] = None,
        height_px: Optional[int] = None,
    ) -> Dict[str, Any]:
        """Store original photo/video/audio with deduplication and optional EXIF stripping."""
        self._require_member(relationship_id, uploader_vid)
        if not raw_bytes:
            raise ValueError("Media bytes cannot be empty")
        data = strip_jpeg_exif(raw_bytes) if (strip_exif and mime_type.lower() in ("image/jpeg", "image/jpg")) else raw_bytes
        sha = hashlib.sha256(data).hexdigest()

        with self._lock:
            conn = self._connect()
            try:
                dup = conn.execute(
                    "SELECT * FROM memory_media_blobs WHERE relationship_id = ? AND sha256 = ?",
                    (relationship_id, sha),
                ).fetchone()
                if dup is not None:
                    return {
                        "media_id": dup["media_id"],
                        "filename": dup["filename"],
                        "mime_type": dup["mime_type"],
                        "sha256": dup["sha256"],
                        "size_bytes": dup["size_bytes"],
                        "exif_stripped": bool(dup["exif_stripped"]),
                        "width_px": dup["width_px"],
                        "height_px": dup["height_px"],
                        "deduplicated": True,
                    }
                media_id = "med_" + secrets.token_hex(12)
                rel_dir = (self.media_dir / relationship_id).resolve()
                if not str(rel_dir).startswith(str(self.media_dir)):
                    raise MemoryAccessError("Invalid media directory")
                rel_dir.mkdir(parents=True, exist_ok=True)
                blob_path = (rel_dir / f"{media_id}.bin").resolve()
                if not str(blob_path).startswith(str(rel_dir)):
                    raise MemoryAccessError("Invalid media file path")
                blob_path.write_bytes(data)
                conn.execute(
                    """
                    INSERT INTO memory_media_blobs(
                        media_id, relationship_id, uploader_vid, filename, mime_type,
                        sha256, size_bytes, exif_stripped, width_px, height_px, rel_path, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        media_id,
                        relationship_id,
                        uploader_vid,
                        filename,
                        mime_type,
                        sha,
                        len(data),
                        1 if strip_exif else 0,
                        width_px,
                        height_px,
                        f"{relationship_id}/{media_id}.bin",
                        utc_now(),
                    ),
                )
            finally:
                conn.close()
        return {
            "media_id": media_id,
            "filename": filename,
            "mime_type": mime_type,
            "sha256": sha,
            "size_bytes": len(data),
            "exif_stripped": bool(strip_exif),
            "width_px": width_px,
            "height_px": height_px,
            "deduplicated": False,
        }

    def read_media(self, *, relationship_id: str, requester_vid: str, media_id: str, actor: str = "user") -> bytes:
        self._require_member(relationship_id, requester_vid, actor=actor)
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT rel_path, sha256 FROM memory_media_blobs WHERE media_id = ? AND relationship_id = ?",
                    (media_id, relationship_id),
                ).fetchone()
            finally:
                conn.close()
        if row is None:
            raise MemoryAccessError("Media not found in this relationship")
        p = (self.media_dir / row["rel_path"]).resolve()
        if not str(p).startswith(str(self.media_dir)) or not p.is_file():
            raise ValueError("Media file missing")
        raw = p.read_bytes()
        if hashlib.sha256(raw).hexdigest() != row["sha256"]:
            raise ValueError("Media integrity hash mismatch")
        return raw

    def create_entry(
        self,
        *,
        relationship_id: str,
        author_vid: str,
        kind: str = "text",
        title: str = "",
        body_markdown: str = "",
        draft: bool = False,
        shared_with_peer: bool = True,
        co_editable: bool = False,
        book_eligible: bool = True,
        album_name: Optional[str] = None,
        tags: Optional[List[str]] = None,
        attachments: Optional[List[Dict[str, Any]]] = None,
        source_ref: Optional[Dict[str, Any]] = None,
        captured_at: Optional[str] = None,
        commemorated_date: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Publish or save a draft Memory entry. Pure text requires ZERO images."""
        self._require_member(relationship_id, author_vid)
        if kind not in CONTENT_KINDS:
            raise ValueError(f"Unsupported Memory kind '{kind}'")
        if not title.strip() and not body_markdown.strip() and not attachments:
            raise ValueError("Memory entry must contain text, title, or media")
        now = utc_now()
        entry_id = "mem_" + secrets.token_hex(12)
        status = "draft" if draft else "published"
        published_at = None if draft else now
        clean_tags = sorted({t.strip() for t in (tags or []) if t and t.strip()})

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                conn.execute(
                    """
                    INSERT INTO memory_entries(
                        entry_id, relationship_id, author_vid, kind, title, body_markdown,
                        status, shared_with_peer, co_editable, book_eligible_author, book_eligible_peer,
                        album_name, tags_json, attachments_json, source_ref_json,
                        captured_at, published_at, uploaded_at, commemorated_date,
                        version, last_edited_by, created_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, ?)
                    """,
                    (
                        entry_id,
                        relationship_id,
                        author_vid,
                        kind,
                        title.strip(),
                        body_markdown,
                        status,
                        1 if shared_with_peer else 0,
                        1 if co_editable else 0,
                        1 if book_eligible else 0,
                        album_name,
                        json.dumps(clean_tags, ensure_ascii=False),
                        json.dumps(attachments or [], ensure_ascii=False),
                        json.dumps(source_ref, ensure_ascii=False) if source_ref else None,
                        captured_at,
                        published_at,
                        now,
                        commemorated_date,
                        author_vid,
                        now,
                        now,
                    ),
                )
                conn.execute(
                    """
                    INSERT INTO memory_revisions(revision_id, entry_id, version, editor_vid, title, body_markdown, saved_at)
                    VALUES (?, ?, 1, ?, ?, ?, ?)
                    """,
                    ("rev_" + secrets.token_hex(8), entry_id, author_vid, title.strip(), body_markdown, now),
                )
                conn.execute("COMMIT")
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()
        return self.get_entry(relationship_id=relationship_id, entry_id=entry_id, requester_vid=author_vid)

    def edit_entry(
        self,
        *,
        relationship_id: str,
        entry_id: str,
        editor_vid: str,
        expected_version: int,
        title: Optional[str] = None,
        body_markdown: Optional[str] = None,
        publish: bool = False,
        tags: Optional[List[str]] = None,
    ) -> Dict[str, Any]:
        """Edit an entry with optimistic concurrency control & full revision history.

        Original author identity is NEVER overwritten; editor_vid is recorded per revision.
        """
        self._require_member(relationship_id, editor_vid)
        now = utc_now()
        with self._lock:
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                row = conn.execute(
                    "SELECT * FROM memory_entries WHERE entry_id = ? AND relationship_id = ? AND status != 'deleted'",
                    (entry_id, relationship_id),
                ).fetchone()
                if row is None:
                    raise MemoryAccessError("Memory entry not found")
                is_author = row["author_vid"] == editor_vid
                if not is_author and not (row["shared_with_peer"] and row["co_editable"]):
                    raise MemoryAccessError("Only the original author (or authorized co-editor) may edit this entry")
                if int(row["version"]) != int(expected_version):
                    raise EditConflictError(int(expected_version), int(row["version"]))

                new_title = row["title"] if title is None else title.strip()
                new_body = row["body_markdown"] if body_markdown is None else body_markdown
                new_version = int(row["version"]) + 1
                new_status = "published" if (publish or row["status"] == "published") else "draft"
                new_pub_at = row["published_at"] or (now if new_status == "published" else None)
                new_tags = row["tags_json"] if tags is None else json.dumps(sorted({t.strip() for t in tags if t.strip()}), ensure_ascii=False)

                conn.execute(
                    """
                    UPDATE memory_entries
                    SET title = ?, body_markdown = ?, status = ?, published_at = ?, tags_json = ?,
                        version = ?, last_edited_by = ?, updated_at = ?
                    WHERE entry_id = ?
                    """,
                    (new_title, new_body, new_status, new_pub_at, new_tags, new_version, editor_vid, now, entry_id),
                )
                conn.execute(
                    """
                    INSERT INTO memory_revisions(revision_id, entry_id, version, editor_vid, title, body_markdown, saved_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    ("rev_" + secrets.token_hex(8), entry_id, new_version, editor_vid, new_title, new_body, now),
                )
                conn.execute("COMMIT")
            except Exception:
                conn.execute("ROLLBACK")
                raise
            finally:
                conn.close()
        return self.get_entry(relationship_id=relationship_id, entry_id=entry_id, requester_vid=editor_vid)

    def restore_revision(
        self,
        *,
        relationship_id: str,
        entry_id: str,
        actor_vid: str,
        target_version: int,
    ) -> Dict[str, Any]:
        current = self.get_entry(relationship_id=relationship_id, entry_id=entry_id, requester_vid=actor_vid)
        revs = self.list_revisions(relationship_id=relationship_id, entry_id=entry_id, requester_vid=actor_vid)
        match = next((r for r in revs if r["version"] == target_version), None)
        if match is None:
            raise ValueError(f"Revision v{target_version} not found")
        return self.edit_entry(
            relationship_id=relationship_id,
            entry_id=entry_id,
            editor_vid=actor_vid,
            expected_version=current["version"],
            title=match["title"],
            body_markdown=match["body_markdown"],
        )

    def delete_own_entry(self, *, relationship_id: str, entry_id: str, actor_vid: str) -> bool:
        self._require_member(relationship_id, actor_vid)
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT author_vid FROM memory_entries WHERE entry_id = ? AND relationship_id = ?",
                    (entry_id, relationship_id),
                ).fetchone()
                if row is None:
                    raise MemoryAccessError("Memory entry not found")
                if row["author_vid"] != actor_vid:
                    raise MemoryAccessError("Users may only delete entries they authored")
                conn.execute(
                    "UPDATE memory_entries SET status = 'deleted', updated_at = ? WHERE entry_id = ?",
                    (utc_now(), entry_id),
                )
            finally:
                conn.close()
        return True

    def set_book_consent(
        self,
        *,
        relationship_id: str,
        entry_id: str,
        actor_vid: str,
        allow_in_book: bool,
    ) -> Dict[str, Any]:
        """Author and peer independently record consent for including an entry in LIBER MEMORIAE."""
        self._require_member(relationship_id, actor_vid)
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT author_vid FROM memory_entries WHERE entry_id = ? AND relationship_id = ? AND status = 'published'",
                    (entry_id, relationship_id),
                ).fetchone()
                if row is None:
                    raise MemoryAccessError("Published entry not found")
                col = "book_eligible_author" if row["author_vid"] == actor_vid else "book_eligible_peer"
                conn.execute(
                    f"UPDATE memory_entries SET {col} = ?, updated_at = ? WHERE entry_id = ?",
                    (1 if allow_in_book else 0, utc_now(), entry_id),
                )
            finally:
                conn.close()
        return self.get_entry(relationship_id=relationship_id, entry_id=entry_id, requester_vid=actor_vid)

    def add_comment(
        self,
        *,
        relationship_id: str,
        entry_id: str,
        author_vid: str,
        body: str,
        reply_to_comment_id: Optional[str] = None,
    ) -> Dict[str, Any]:
        self._require_member(relationship_id, author_vid)
        if not body or not body.strip():
            raise ValueError("Comment cannot be empty")
        self.get_entry(relationship_id=relationship_id, entry_id=entry_id, requester_vid=author_vid)
        cid = "cmt_" + secrets.token_hex(8)
        now = utc_now()
        with self._lock:
            conn = self._connect()
            try:
                conn.execute(
                    """
                    INSERT INTO memory_comments(comment_id, entry_id, author_vid, reply_to_comment_id, body, book_authorized, created_at)
                    VALUES (?, ?, ?, ?, ?, 1, ?)
                    """,
                    (cid, entry_id, author_vid, reply_to_comment_id, body.strip(), now),
                )
            finally:
                conn.close()
        return {
            "comment_id": cid,
            "entry_id": entry_id,
            "author_vid": author_vid,
            "reply_to_comment_id": reply_to_comment_id,
            "body": body.strip(),
            "created_at": now,
        }

    def toggle_like(self, *, relationship_id: str, entry_id: str, actor_vid: str, liked: bool, reaction: str = "heart") -> Dict[str, Any]:
        self._require_member(relationship_id, actor_vid)
        self.get_entry(relationship_id=relationship_id, entry_id=entry_id, requester_vid=actor_vid)
        with self._lock:
            conn = self._connect()
            try:
                if liked:
                    conn.execute(
                        "INSERT OR REPLACE INTO memory_reactions(entry_id, actor_vid, reaction, created_at) VALUES (?, ?, ?, ?)",
                        (entry_id, actor_vid, reaction, utc_now()),
                    )
                else:
                    conn.execute(
                        "DELETE FROM memory_reactions WHERE entry_id = ? AND actor_vid = ?",
                        (entry_id, actor_vid),
                    )
            finally:
                conn.close()
        return self.get_entry(relationship_id=relationship_id, entry_id=entry_id, requester_vid=actor_vid)

    def toggle_favorite(self, *, relationship_id: str, entry_id: str, actor_vid: str, favorited: bool) -> Dict[str, Any]:
        self._require_member(relationship_id, actor_vid)
        self.get_entry(relationship_id=relationship_id, entry_id=entry_id, requester_vid=actor_vid)
        with self._lock:
            conn = self._connect()
            try:
                if favorited:
                    conn.execute(
                        "INSERT OR REPLACE INTO memory_favorites(entry_id, actor_vid, created_at) VALUES (?, ?, ?)",
                        (entry_id, actor_vid, utc_now()),
                    )
                else:
                    conn.execute(
                        "DELETE FROM memory_favorites WHERE entry_id = ? AND actor_vid = ?",
                        (entry_id, actor_vid),
                    )
            finally:
                conn.close()
        return self.get_entry(relationship_id=relationship_id, entry_id=entry_id, requester_vid=actor_vid)

    def _hydrate_entry(self, conn: sqlite3.Connection, row: sqlite3.Row, requester_vid: str) -> Dict[str, Any]:
        eid = row["entry_id"]
        likes = [
            {"actor_vid": r["actor_vid"], "reaction": r["reaction"], "created_at": r["created_at"]}
            for r in conn.execute("SELECT actor_vid, reaction, created_at FROM memory_reactions WHERE entry_id = ?", (eid,)).fetchall()
        ]
        favs = {
            r["actor_vid"]
            for r in conn.execute("SELECT actor_vid FROM memory_favorites WHERE entry_id = ?", (eid,)).fetchall()
        }
        comments = [
            {
                "comment_id": r["comment_id"],
                "author_vid": r["author_vid"],
                "reply_to_comment_id": r["reply_to_comment_id"],
                "body": r["body"],
                "book_authorized": bool(r["book_authorized"]),
                "created_at": r["created_at"],
            }
            for r in conn.execute(
                "SELECT * FROM memory_comments WHERE entry_id = ? ORDER BY created_at ASC", (eid,)
            ).fetchall()
        ]
        return {
            "entry_id": eid,
            "relationship_id": row["relationship_id"],
            "author_vid": row["author_vid"],
            "kind": row["kind"],
            "title": row["title"],
            "body_markdown": row["body_markdown"],
            "status": row["status"],
            "shared_with_peer": bool(row["shared_with_peer"]),
            "co_editable": bool(row["co_editable"]),
            "book_eligible_author": bool(row["book_eligible_author"]),
            "book_eligible_peer": bool(row["book_eligible_peer"]),
            "book_authorized_both": bool(row["book_eligible_author"]) and (
                bool(row["book_eligible_peer"]) or not bool(row["co_editable"])
            ),
            "album_name": row["album_name"],
            "tags": json.loads(row["tags_json"]),
            "attachments": json.loads(row["attachments_json"]),
            "source_ref": json.loads(row["source_ref_json"]) if row["source_ref_json"] else None,
            "captured_at": row["captured_at"],
            "published_at": row["published_at"],
            "uploaded_at": row["uploaded_at"],
            "commemorated_date": row["commemorated_date"],
            "version": int(row["version"]),
            "last_edited_by": row["last_edited_by"],
            "created_at": row["created_at"],
            "updated_at": row["updated_at"],
            "likes": likes,
            "favorited_by_me": requester_vid in favs,
            "comments": comments,
        }

    def get_entry(self, *, relationship_id: str, entry_id: str, requester_vid: str, actor: str = "user") -> Dict[str, Any]:
        self._require_member(relationship_id, requester_vid, actor=actor)
        with self._lock:
            conn = self._connect()
            try:
                row = conn.execute(
                    "SELECT * FROM memory_entries WHERE entry_id = ? AND relationship_id = ? AND status != 'deleted'",
                    (entry_id, relationship_id),
                ).fetchone()
                if row is None:
                    raise MemoryAccessError("Memory entry not found")
                if row["author_vid"] != requester_vid and (row["status"] == "draft" or not row["shared_with_peer"]):
                    raise MemoryAccessError("Unshared draft or private entry is visible only to its author")
                return self._hydrate_entry(conn, row, requester_vid)
            finally:
                conn.close()

    def list_revisions(self, *, relationship_id: str, entry_id: str, requester_vid: str) -> List[Dict[str, Any]]:
        self.get_entry(relationship_id=relationship_id, entry_id=entry_id, requester_vid=requester_vid)
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    "SELECT * FROM memory_revisions WHERE entry_id = ? ORDER BY version ASC",
                    (entry_id,),
                ).fetchall()
                return [
                    {
                        "revision_id": r["revision_id"],
                        "version": int(r["version"]),
                        "editor_vid": r["editor_vid"],
                        "title": r["title"],
                        "body_markdown": r["body_markdown"],
                        "saved_at": r["saved_at"],
                    }
                    for r in rows
                ]
            finally:
                conn.close()

    def query_entries(
        self,
        *,
        relationship_id: str,
        requester_vid: str,
        view: str = "all",  # all | timeline | album | stories | favorites | drafts
        kind: Optional[str] = None,
        tag: Optional[str] = None,
        year: Optional[str] = None,
        query: Optional[str] = None,
        actor: str = "user",
    ) -> List[Dict[str, Any]]:
        self._require_member(relationship_id, requester_vid, actor=actor)
        q = (query or "").strip().lower()
        with self._lock:
            conn = self._connect()
            try:
                rows = conn.execute(
                    "SELECT * FROM memory_entries WHERE relationship_id = ? AND status != 'deleted' ORDER BY COALESCE(commemorated_date, published_at, created_at) DESC",
                    (relationship_id,),
                ).fetchall()
                out: List[Dict[str, Any]] = []
                for row in rows:
                    if row["author_vid"] != requester_vid and (row["status"] == "draft" or not row["shared_with_peer"]):
                        continue
                    item = self._hydrate_entry(conn, row, requester_vid)
                    if view == "drafts":
                        if item["status"] != "draft":
                            continue
                    else:
                        if item["status"] != "published":
                            continue
                    if view == "album" and item["kind"] not in ("photo_post", "album", "video"):
                        continue
                    if view == "stories" and item["kind"] not in ("text", "short_note", "long_article", "diary", "prose", "poem", "story"):
                        continue
                    if view == "favorites" and not item["favorited_by_me"]:
                        continue
                    if kind and item["kind"] != kind:
                        continue
                    if tag and tag not in item["tags"]:
                        continue
                    if year:
                        eff_date = item["commemorated_date"] or item["published_at"] or item["created_at"]
                        if not eff_date.startswith(str(year)):
                            continue
                    if q:
                        hay = f"{item['title']}\n{item['body_markdown']}\n{' '.join(item['tags'])}".lower()
                        if q not in hay:
                            continue
                    out.append(item)
                return out
            finally:
                conn.close()

    def export_personal_archive(self, *, relationship_id: str, requester_vid: str, actor: str = "user") -> Dict[str, Any]:
        """Data sovereignty (11.11): normal personal data export is ALWAYS unlocked (never gated by 1-year rule)."""
        entries = self.query_entries(
            relationship_id=relationship_id,
            requester_vid=requester_vid,
            view="all",
            actor=actor,
        )
        drafts = self.query_entries(
            relationship_id=relationship_id,
            requester_vid=requester_vid,
            view="drafts",
            actor=actor,
        )
        return {
            "export_kind": "aurum_iv_personal_memory_archive",
            "relationship_id": relationship_id,
            "requester_vid": requester_vid,
            "exported_at": utc_now(),
            "restricted_by_one_year_book_gate": False,
            "published_count": len(entries),
            "own_draft_count": len(drafts),
            "entries": entries,
            "own_drafts": drafts,
        }
