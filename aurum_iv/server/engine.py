"""AURUM IV Zero-Knowledge Relay & Atomic 1:1 Binding Engine.

Enforces:
- Strict 1:1 unique active binding per V-ID (transactional + PRIMARY KEY constraint)
- Mutual active confirmation handshake (invite -> invitee accept -> creator confirm)
- Unilateral unbind with immediate access & queue revocation
- Zero-knowledge message & attachment relay (server holds NO decryption keys)
- Ed25519 request authentication with timestamp & single-use nonce anti-replay
- Device authorization & immediate revocation
"""
from __future__ import annotations

import datetime as _dt
import hmac
import json
import os
import secrets
import sqlite3
import threading
import tempfile
import time
import uuid
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from .. import APP_ID, APP_NAME, PROTOCOL_VERSION, SECURITY_POSTURE, VERSION
from ..crypto import (
    b64d,
    canonical_json,
    device_auth_message,
    ed25519_verify,
    http_auth_message,
    ik_dh_sign_message,
    sha256_hex,
    spk_sign_message,
    utc_now,
    vid_from_ed25519_pub,
)
from .db import RelayDB

MAX_CLOCK_SKEW_SEC = 120
MAX_ATTACHMENT_BYTES = 15 * 1024 * 1024  # 15 MiB encrypted blob limit


class RelayError(Exception):
    def __init__(self, status_code: int, code: str, message: str):
        super().__init__(message)
        self.status_code = status_code
        self.code = code
        self.message = message


class AurumRelayEngine:
    def __init__(self, data_dir: Path):
        self.data_dir = Path(data_dir).resolve()
        self.data_dir.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(self.data_dir, 0o700)
        except OSError:
            pass
        self.blobs_dir = self.data_dir / "blobs"
        self.blobs_dir.mkdir(parents=True, exist_ok=True)
        self.db = RelayDB(self.data_dir / "aurum_relay.sqlite3")
        # In-memory wake events for instant long-poll notification
        # Wake hints do not consume rows or advance a cursor. Keep native waiters
        # separate from the legacy protocol. A newer wait replaces a stale socket.
        self._native_lock = threading.Lock()
        self._native_waiters: Dict[Tuple[str, str], threading.Event] = {}
        self._native_slots = threading.BoundedSemaphore(32)
        self._notify_lock = threading.Lock()
        self._device_events: Dict[str, threading.Condition] = {}

    def _cond_for(self, device_id: str) -> threading.Condition:
        with self._notify_lock:
            cond = self._device_events.get(device_id)
            if cond is None:
                cond = threading.Condition()
                self._device_events[device_id] = cond
            return cond

    def _wake_device(self, device_id: str) -> None:
        cond = self._cond_for(device_id)
        with cond:
            cond.notify_all()

    def _wake_vid(self, vid: str) -> None:
        with self.db.read() as conn:
            rows = conn.execute(
                "SELECT device_id FROM devices WHERE vid = ? AND status = 'active'",
                (vid,),
            ).fetchall()
        for r in rows:
            self._wake_device(r["device_id"])

    def wait_for_updates(self, device_id: str, timeout: float = 15.0) -> None:
        cond = self._cond_for(device_id)
        with cond:
            cond.wait(timeout=max(0.05, min(timeout, 25.0)))

    # ------------------------------------------------------------------
    # Security posture (honest server metadata & key custody disclosure)
    # ------------------------------------------------------------------

    def security_posture(self) -> Dict[str, Any]:
        return {
            "app_id": APP_ID,
            "app_name": APP_NAME,
            "version": VERSION,
            "protocol": PROTOCOL_VERSION,
            "server_holds_decryption_keys": False,
            "server_can_decrypt_messages": False,
            "server_can_decrypt_attachments": False,
            "unique_binding_scope": "per_vid_atomic_database_constraint",
            "unique_binding_limitation": (
                "Enforced strictly per V-ID. Cannot physically prevent one person "
                "from creating multiple separate V-IDs."
            ),
            "server_observable_metadata": [
                "registered V-IDs and device IDs",
                "active binding pair (vid_a, vid_b), relationship_id, bind/unbind timestamps",
                "envelope relay timestamps, sender/recipient V-IDs and device IDs",
                "ciphertext byte sizes and encrypted attachment blob sizes",
                "network source IP and client polling/connection timing",
            ],
            **SECURITY_POSTURE,
        }

    # ------------------------------------------------------------------
    # Identity & Device Registration / Authentication / Revocation
    # ------------------------------------------------------------------

    def register_device(self, payload: Dict[str, Any]) -> Dict[str, Any]:
        """Register an account (if new) and an Ed25519-authorized device + prekeys."""
        vid = str(payload.get("vid") or "").strip()
        device_id = str(payload.get("device_id") or "").strip()
        device_label = str(payload.get("device_label") or "Device").strip()[:64]
        display_name = str(payload.get("display_name") or "").strip()[:64]
        account_pub_b64 = str(payload.get("account_pub") or "")
        dev_sig_pub_b64 = str(payload.get("device_sig_pub") or "")
        dev_dh_pub_b64 = str(payload.get("device_dh_pub") or "")
        ik_dh_sig_b64 = str(payload.get("ik_dh_sig") or "")
        dev_auth_sig_b64 = str(payload.get("device_auth_sig") or "")
        issued_at = str(payload.get("device_auth_issued_at") or "")
        spk_id = int(payload.get("spk_id") or 0)
        spk_pub_b64 = str(payload.get("spk_pub") or "")
        spk_sig_b64 = str(payload.get("spk_sig") or "")
        opks = payload.get("opks") or []

        if not all([vid, device_id, account_pub_b64, dev_sig_pub_b64, dev_dh_pub_b64, ik_dh_sig_b64, dev_auth_sig_b64, issued_at, spk_pub_b64, spk_sig_b64]):
            raise RelayError(400, "INVALID_PAYLOAD", "Missing required device registration fields")

        try:
            account_pub = b64d(account_pub_b64)
            dev_sig_pub = b64d(dev_sig_pub_b64)
            _ = b64d(dev_dh_pub_b64)
            _ = b64d(spk_pub_b64)
        except Exception as exc:
            raise RelayError(400, "INVALID_KEY_ENCODING", f"Invalid base64 key material: {exc}")

        if vid_from_ed25519_pub(account_pub) != vid:
            raise RelayError(400, "VID_MISMATCH", "V-ID does not match Ed25519 account public key")

        # Verify Ed25519 signatures before writing anything
        if not ed25519_verify(
            account_pub,
            device_auth_message(vid, device_id, dev_sig_pub_b64, dev_dh_pub_b64, issued_at),
            b64d(dev_auth_sig_b64),
        ):
            raise RelayError(401, "INVALID_DEVICE_CERT", "Invalid account signature on device certificate")

        if not ed25519_verify(dev_sig_pub, ik_dh_sign_message(device_id, dev_dh_pub_b64), b64d(ik_dh_sig_b64)):
            raise RelayError(401, "INVALID_IK_DH_SIG", "Invalid device signature on identity DH key")

        if not ed25519_verify(dev_sig_pub, spk_sign_message(spk_id, spk_pub_b64), b64d(spk_sig_b64)):
            raise RelayError(401, "INVALID_SPK_SIG", "Invalid device signature on Signed PreKey")

        now = utc_now()
        peer_to_notify: Optional[str] = None
        with self.db.immediate_tx() as conn:
            acc = conn.execute("SELECT account_pub FROM accounts WHERE vid = ?", (vid,)).fetchone()
            if acc:
                if acc["account_pub"] != account_pub_b64:
                    raise RelayError(409, "ACCOUNT_KEY_CONFLICT", "V-ID already registered with a different public key")
                if display_name:
                    conn.execute("UPDATE accounts SET display_name = ? WHERE vid = ?", (display_name, vid))
            else:
                conn.execute(
                    "INSERT INTO accounts(vid, account_pub, display_name, created_at) VALUES (?, ?, ?, ?)",
                    (vid, account_pub_b64, display_name or vid[-8:], now),
                )

            existing_dev = conn.execute("SELECT vid, status FROM devices WHERE device_id = ?", (device_id,)).fetchone()
            if existing_dev:
                if existing_dev["vid"] != vid:
                    raise RelayError(409, "DEVICE_ID_CONFLICT", "Device ID belongs to another V-ID")
                if existing_dev["status"] == "revoked":
                    raise RelayError(403, "DEVICE_REVOKED", "Revoked device cannot be re-registered")
                conn.execute(
                    """UPDATE devices SET device_label = ?, spk_id = ?, spk_pub = ?, spk_sig = ?, last_seen_at = ?
                       WHERE device_id = ?""",
                    (device_label, spk_id, spk_pub_b64, spk_sig_b64, now, device_id),
                )
            else:
                conn.execute(
                    """INSERT INTO devices(
                        device_id, vid, device_label, device_sig_pub, device_dh_pub, ik_dh_sig,
                        device_auth_sig, device_auth_issued_at, spk_id, spk_pub, spk_sig,
                        status, created_at, last_seen_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'active', ?, ?)""",
                    (
                        device_id, vid, device_label, dev_sig_pub_b64, dev_dh_pub_b64, ik_dh_sig_b64,
                        dev_auth_sig_b64, issued_at, spk_id, spk_pub_b64, spk_sig_b64,
                        now, now,
                    ),
                )
                # Notify peer if this V-ID is already bound and added a new device
                binding = conn.execute("SELECT peer_vid FROM active_bindings WHERE vid = ?", (vid,)).fetchone()
                if binding:
                    peer_to_notify = binding["peer_vid"]
                    conn.execute(
                        "INSERT INTO security_events(target_vid, event_type, detail_json, created_at) VALUES (?, ?, ?, ?)",
                        (
                            peer_to_notify,
                            "peer_device_added",
                            json.dumps({"peer_vid": vid, "device_id": device_id, "device_label": device_label, "device_dh_pub": dev_dh_pub_b64}),
                            now,
                        ),
                    )

            for opk in opks:
                conn.execute(
                    "INSERT OR IGNORE INTO one_time_prekeys(device_id, opk_id, opk_pub, consumed) VALUES (?, ?, ?, 0)",
                    (device_id, int(opk["opk_id"]), str(opk["opk_pub"])),
                )

            olm = payload.get("olm") or None
            if isinstance(olm, dict) and olm.get("curve25519_b64") and olm.get("ed25519_b64"):
                conn.execute(
                    """INSERT INTO olm_device_identity(device_id, curve25519_b64, ed25519_b64, updated_at)
                       VALUES (?, ?, ?, ?)
                       ON CONFLICT(device_id) DO UPDATE SET
                         curve25519_b64=excluded.curve25519_b64,
                         ed25519_b64=excluded.ed25519_b64,
                         updated_at=excluded.updated_at""",
                    (device_id, str(olm["curve25519_b64"]), str(olm["ed25519_b64"]), now),
                )
                for kid, kpub in (olm.get("one_time_keys") or {}).items():
                    conn.execute(
                        "INSERT OR IGNORE INTO olm_one_time_keys(device_id, key_id, key_pub_b64, consumed) VALUES (?, ?, ?, 0)",
                        (device_id, str(kid), str(kpub)),
                    )

        if peer_to_notify:
            self._wake_vid(peer_to_notify)

        return {"ok": True, "vid": vid, "device_id": device_id, "registered_at": now}

    def authenticate_request(
        self,
        *,
        method: str,
        path: str,
        headers: Dict[str, str],
        body_bytes: bytes,
    ) -> Tuple[str, str]:
        """Verify Ed25519 signed request headers; immediately rejects revoked devices and replays."""
        lower = {k.lower(): v for k, v in headers.items()}
        vid = lower.get("x-aurum-vid", "").strip()
        device_id = lower.get("x-aurum-device-id", "").strip()
        ts_str = lower.get("x-aurum-timestamp", "").strip()
        nonce = lower.get("x-aurum-nonce", "").strip()
        sig_b64 = lower.get("x-aurum-signature", "").strip()

        if not all([vid, device_id, ts_str, nonce, sig_b64]):
            raise RelayError(401, "AUTH_REQUIRED", "Missing AURUM IV Ed25519 authentication headers")

        try:
            ts = int(ts_str)
        except ValueError:
            raise RelayError(401, "INVALID_TIMESTAMP", "Invalid request timestamp")

        now_epoch = int(time.time())
        if abs(now_epoch - ts) > MAX_CLOCK_SKEW_SEC:
            raise RelayError(401, "TIMESTAMP_EXPIRED", "Request timestamp outside allowed window")

        with self.db.immediate_tx() as conn:
            dev = conn.execute(
                "SELECT vid, device_sig_pub, status FROM devices WHERE device_id = ?",
                (device_id,),
            ).fetchone()
            if not dev or dev["vid"] != vid:
                raise RelayError(401, "UNKNOWN_DEVICE", "Unknown V-ID or device")
            if dev["status"] != "active":
                raise RelayError(403, "DEVICE_REVOKED", "This device has been revoked")

            # Verify Ed25519 signature over canonical HTTP request
            msg = http_auth_message(method, path, ts_str, nonce, body_bytes)
            try:
                sig_ok = ed25519_verify(b64d(dev["device_sig_pub"]), msg, b64d(sig_b64))
            except Exception:
                sig_ok = False
            if not sig_ok:
                raise RelayError(401, "INVALID_SIGNATURE", "Ed25519 request signature verification failed")

            # Enforce single-use nonce anti-replay
            try:
                conn.execute(
                    "INSERT INTO auth_nonces(nonce, seen_at) VALUES (?, ?)",
                    (f"{device_id}:{nonce}", now_epoch),
                )
            except sqlite3.IntegrityError:
                raise RelayError(401, "REPLAYED_REQUEST", "Replayed request nonce rejected")

            # Prune expired nonces and update last_seen_at
            conn.execute("DELETE FROM auth_nonces WHERE seen_at < ?", (now_epoch - MAX_CLOCK_SKEW_SEC * 2,))
            conn.execute("UPDATE devices SET last_seen_at = ? WHERE device_id = ?", (utc_now(), device_id))

        return vid, device_id

    def list_devices(self, vid: str) -> List[Dict[str, Any]]:
        with self.db.read() as conn:
            rows = conn.execute(
                """SELECT device_id, device_label, device_dh_pub, spk_id, status, created_at, revoked_at, last_seen_at, presence_opt_in
                   FROM devices WHERE vid = ? ORDER BY created_at ASC""",
                (vid,),
            ).fetchall()
        return [dict(r) for r in rows]

    def revoke_device(self, caller_vid: str, target_device_id: str, account_sig_b64: str, timestamp: str) -> Dict[str, Any]:
        """Revoke an authorized device immediately; requires account Ed25519 signature."""
        now = utc_now()
        peer_to_notify: Optional[str] = None
        with self.db.immediate_tx() as conn:
            acc = conn.execute("SELECT account_pub FROM accounts WHERE vid = ?", (caller_vid,)).fetchone()
            if not acc:
                raise RelayError(404, "UNKNOWN_ACCOUNT", "Account not found")
            revoke_msg = canonical_json(
                {
                    "protocol": PROTOCOL_VERSION,
                    "kind": "revoke_device",
                    "vid": caller_vid,
                    "target_device_id": target_device_id,
                    "timestamp": timestamp,
                }
            )
            if not ed25519_verify(b64d(acc["account_pub"]), revoke_msg, b64d(account_sig_b64)):
                raise RelayError(401, "INVALID_ACCOUNT_SIGNATURE", "Account Ed25519 signature required to revoke device")

            dev = conn.execute("SELECT vid, status FROM devices WHERE device_id = ?", (target_device_id,)).fetchone()
            if not dev or dev["vid"] != caller_vid:
                raise RelayError(404, "DEVICE_NOT_FOUND", "Target device does not belong to this V-ID")
            if dev["status"] == "revoked":
                return {"ok": True, "device_id": target_device_id, "status": "revoked"}

            conn.execute(
                "UPDATE devices SET status = 'revoked', revoked_at = ? WHERE device_id = ?",
                (now, target_device_id),
            )
            # Clear pending undelivered messages for revoked device
            conn.execute(
                "DELETE FROM relay_envelopes WHERE recipient_device_id = ? AND delivered = 0",
                (target_device_id,),
            )
            # Mark unconsumed OPKs of revoked device as consumed
            conn.execute("UPDATE one_time_prekeys SET consumed = 1 WHERE device_id = ?", (target_device_id,))

            binding = conn.execute("SELECT peer_vid FROM active_bindings WHERE vid = ?", (caller_vid,)).fetchone()
            if binding:
                peer_to_notify = binding["peer_vid"]
                conn.execute(
                    "INSERT INTO security_events(target_vid, event_type, detail_json, created_at) VALUES (?, ?, ?, ?)",
                    (
                        peer_to_notify,
                        "peer_device_revoked",
                        json.dumps({"peer_vid": caller_vid, "revoked_device_id": target_device_id}),
                        now,
                    ),
                )

        if peer_to_notify:
            self._wake_vid(peer_to_notify)
        return {"ok": True, "device_id": target_device_id, "status": "revoked", "revoked_at": now}

    def upload_prekeys(self, vid: str, device_id: str, payload: Dict[str, Any]) -> Dict[str, Any]:
        opks = payload.get("opks") or []
        spk_id = payload.get("spk_id")
        spk_pub = payload.get("spk_pub")
        spk_sig = payload.get("spk_sig")
        olm = payload.get("olm") if isinstance(payload.get("olm"), dict) else None

        with self.db.immediate_tx() as conn:
            dev = conn.execute("SELECT device_sig_pub FROM devices WHERE device_id = ? AND vid = ?", (device_id, vid)).fetchone()
            if not dev:
                raise RelayError(404, "DEVICE_NOT_FOUND", "Device not found")
            if spk_id is not None and spk_pub and spk_sig:
                if not ed25519_verify(b64d(dev["device_sig_pub"]), spk_sign_message(int(spk_id), spk_pub), b64d(spk_sig)):
                    raise RelayError(401, "INVALID_SPK_SIG", "Invalid Signed PreKey signature")
                conn.execute(
                    "UPDATE devices SET spk_id = ?, spk_pub = ?, spk_sig = ? WHERE device_id = ?",
                    (int(spk_id), spk_pub, spk_sig, device_id),
                )
            added = 0
            for opk in opks:
                cur = conn.execute(
                    "INSERT OR IGNORE INTO one_time_prekeys(device_id, opk_id, opk_pub, consumed) VALUES (?, ?, ?, 0)",
                    (device_id, int(opk["opk_id"]), str(opk["opk_pub"])),
                )
                added += cur.rowcount
            added_olm = 0
            if olm and olm.get("curve25519_b64") and olm.get("ed25519_b64"):
                now = utc_now()
                conn.execute(
                    """INSERT INTO olm_device_identity(device_id, curve25519_b64, ed25519_b64, updated_at)
                       VALUES (?, ?, ?, ?)
                       ON CONFLICT(device_id) DO UPDATE SET
                         curve25519_b64=excluded.curve25519_b64,
                         ed25519_b64=excluded.ed25519_b64,
                         updated_at=excluded.updated_at""",
                    (device_id, str(olm["curve25519_b64"]), str(olm["ed25519_b64"]), now),
                )
                for kid, kpub in (olm.get("one_time_keys") or {}).items():
                    cur = conn.execute(
                        "INSERT OR IGNORE INTO olm_one_time_keys(device_id, key_id, key_pub_b64, consumed) VALUES (?, ?, ?, 0)",
                        (device_id, str(kid), str(kpub)),
                    )
                    added_olm += cur.rowcount
        return {"ok": True, "added_opks": added, "added_olm_otks": added_olm}

    # ------------------------------------------------------------------
    # Strict Atomic 1:1 Unique Binding Protocol
    # ------------------------------------------------------------------

    def binding_status(self, vid: str) -> Dict[str, Any]:
        with self.db.read() as conn:
            b = conn.execute(
                """SELECT ab.vid, ab.peer_vid, ab.relationship_id, ab.bound_at,
                          a.display_name AS peer_display_name, a.account_pub AS peer_account_pub
                   FROM active_bindings ab
                   JOIN accounts a ON a.vid = ab.peer_vid
                   WHERE ab.vid = ?""",
                (vid,),
            ).fetchone()
            invites = conn.execute(
                """SELECT invite_id, invite_code, creator_vid, invitee_vid, status, created_at, expires_at, invitee_accepted_at
                   FROM invitations
                   WHERE (creator_vid = ? OR invitee_vid = ?) AND status IN ('open', 'pending_creator_confirm')
                   ORDER BY created_at DESC""",
                (vid, vid),
            ).fetchall()

            peer_devices = []
            if b:
                devs = conn.execute(
                    """SELECT device_id, device_label, device_dh_pub, status, last_seen_at, presence_opt_in
                       FROM devices WHERE vid = ? AND status = 'active'""",
                    (b["peer_vid"],),
                ).fetchall()
                for d in devs:
                    item = {
                        "device_id": d["device_id"],
                        "device_label": d["device_label"],
                        "device_dh_pub": d["device_dh_pub"],
                        "status": d["status"],
                        "presence_opt_in": bool(d["presence_opt_in"]),
                    }
                    # Respect Quiet Space: expose last_seen ONLY if peer explicitly opted in
                    if d["presence_opt_in"]:
                        item["last_seen_at"] = d["last_seen_at"]
                    peer_devices.append(item)

        return {
            "vid": vid,
            "bound": bool(b),
            "binding": (
                {
                    "relationship_id": b["relationship_id"],
                    "peer_vid": b["peer_vid"],
                    "peer_display_name": b["peer_display_name"],
                    "peer_account_pub": b["peer_account_pub"],
                    "bound_at": b["bound_at"],
                    "peer_devices": peer_devices,
                }
                if b
                else None
            ),
            "pending_invitations": [dict(r) for r in invites],
        }

    def create_invite(self, creator_vid: str, ttl_hours: int = 24) -> Dict[str, Any]:
        ttl_hours = max(1, min(int(ttl_hours), 168))
        now_dt = _dt.datetime.now(_dt.timezone.utc)
        now = now_dt.strftime("%Y-%m-%dT%H:%M:%SZ")
        expires_at = (now_dt + _dt.timedelta(hours=ttl_hours)).strftime("%Y-%m-%dT%H:%M:%SZ")

        invite_id = "inv_" + uuid.uuid4().hex[:16]
        code_part1 = secrets.token_hex(2).upper()
        code_part2 = secrets.token_hex(2).upper()
        invite_code = f"AURUM-{code_part1}-{code_part2}"
        invite_token = secrets.token_urlsafe(24)
        token_hash = sha256_hex(invite_token.encode("utf-8"))

        with self.db.immediate_tx() as conn:
            if conn.execute("SELECT 1 FROM active_bindings WHERE vid = ?", (creator_vid,)).fetchone():
                raise RelayError(409, "ALREADY_BOUND", "This V-ID already has an active unique binding")
            conn.execute(
                """INSERT INTO invitations(
                    invite_id, invite_code, invite_token_hash, creator_vid, status, created_at, expires_at
                ) VALUES (?, ?, ?, ?, 'open', ?, ?)""",
                (invite_id, invite_code, token_hash, creator_vid, now, expires_at),
            )

        return {
            "invite_id": invite_id,
            "invite_code": invite_code,
            "invite_token": invite_token,
            "invite_link": f"aurum4://bind?code={invite_code}&token={invite_token}",
            "creator_vid": creator_vid,
            "status": "open",
            "created_at": now,
            "expires_at": expires_at,
        }

    def accept_invite(self, invitee_vid: str, invite_code: str, invite_token: str) -> Dict[str, Any]:
        now = utc_now()
        token_hash = sha256_hex(invite_token.encode("utf-8"))
        creator_vid: str

        with self.db.immediate_tx() as conn:
            if conn.execute("SELECT 1 FROM active_bindings WHERE vid = ?", (invitee_vid,)).fetchone():
                raise RelayError(409, "ALREADY_BOUND", "Invitee V-ID already has an active unique binding")

            inv = conn.execute(
                "SELECT * FROM invitations WHERE invite_code = ?",
                (invite_code.strip().upper(),),
            ).fetchone()
            if not inv:
                raise RelayError(404, "INVITE_NOT_FOUND", "Invitation code not found")
            if not hmac.compare_digest(inv["invite_token_hash"], token_hash):
                raise RelayError(403, "INVALID_INVITE_TOKEN", "Invitation token is invalid")
            if inv["status"] != "open":
                raise RelayError(409, "INVITE_NOT_OPEN", f"Invitation is no longer open (status={inv['status']})")
            if inv["expires_at"] < now:
                conn.execute("UPDATE invitations SET status = 'expired' WHERE invite_id = ?", (inv["invite_id"],))
                raise RelayError(410, "INVITE_EXPIRED", "Invitation has expired")
            creator_vid = inv["creator_vid"]
            if creator_vid == invitee_vid:
                raise RelayError(400, "SELF_BIND_FORBIDDEN", "A V-ID cannot bind to itself")
            if conn.execute("SELECT 1 FROM active_bindings WHERE vid = ?", (creator_vid,)).fetchone():
                conn.execute("UPDATE invitations SET status = 'cancelled' WHERE invite_id = ?", (inv["invite_id"],))
                raise RelayError(409, "CREATOR_ALREADY_BOUND", "Invitation creator already has an active binding")

            # Mutual confirmation step 1: invitee has actively accepted; now awaiting creator confirmation.
            conn.execute(
                """UPDATE invitations
                   SET invitee_vid = ?, status = 'pending_creator_confirm', invitee_accepted_at = ?
                   WHERE invite_id = ? AND status = 'open'""",
                (invitee_vid, now, inv["invite_id"]),
            )
            conn.execute(
                "INSERT INTO security_events(target_vid, event_type, detail_json, created_at) VALUES (?, ?, ?, ?)",
                (
                    creator_vid,
                    "invite_accepted_pending_confirm",
                    json.dumps({"invite_id": inv["invite_id"], "invitee_vid": invitee_vid}),
                    now,
                ),
            )
            creator_acc = conn.execute(
                "SELECT display_name, account_pub FROM accounts WHERE vid = ?",
                (creator_vid,),
            ).fetchone()

        self._wake_vid(creator_vid)
        return {
            "invite_id": inv["invite_id"],
            "invite_code": inv["invite_code"],
            "creator_vid": creator_vid,
            "creator_display_name": creator_acc["display_name"] if creator_acc else "",
            "invitee_vid": invitee_vid,
            "status": "pending_creator_confirm",
            "invitee_accepted_at": now,
        }

    def confirm_invite(self, creator_vid: str, invite_id: str, expected_invitee_vid: Optional[str] = None) -> Dict[str, Any]:
        """Mutual confirmation step 2: atomically establish the 1:1 unique binding."""
        now = utc_now()
        relationship_id = "rel_" + uuid.uuid4().hex
        invitee_vid: str

        with self.db.immediate_tx() as conn:
            inv = conn.execute("SELECT * FROM invitations WHERE invite_id = ?", (invite_id,)).fetchone()
            if not inv:
                raise RelayError(404, "INVITE_NOT_FOUND", "Invitation not found")
            if inv["creator_vid"] != creator_vid:
                raise RelayError(403, "NOT_INVITE_CREATOR", "Only the invitation creator may confirm this binding")
            if inv["status"] != "pending_creator_confirm":
                raise RelayError(409, "INVALID_INVITE_STATE", f"Invitation cannot be confirmed in state '{inv['status']}'")
            if inv["expires_at"] < now:
                conn.execute("UPDATE invitations SET status = 'expired' WHERE invite_id = ?", (invite_id,))
                raise RelayError(410, "INVITE_EXPIRED", "Invitation has expired")

            invitee_vid = inv["invitee_vid"]
            if not invitee_vid:
                raise RelayError(409, "NO_INVITEE", "No invitee has accepted this invitation yet")
            if expected_invitee_vid and invitee_vid != expected_invitee_vid:
                raise RelayError(409, "INVITEE_MISMATCH", "Expected invitee V-ID does not match invitation")

            # Re-verify atomically inside BEGIN IMMEDIATE that neither party is bound
            if conn.execute(
                "SELECT vid FROM active_bindings WHERE vid IN (?, ?)",
                (creator_vid, invitee_vid),
            ).fetchone():
                raise RelayError(409, "ALREADY_BOUND", "One or both V-IDs already hold an active unique binding")

            vid_a, vid_b = sorted([creator_vid, invitee_vid])
            conn.execute(
                "INSERT INTO relationships(relationship_id, vid_a, vid_b, status, created_at) VALUES (?, ?, ?, 'active', ?)",
                (relationship_id, vid_a, vid_b, now),
            )
            try:
                conn.execute(
                    "INSERT INTO active_bindings(vid, peer_vid, relationship_id, bound_at) VALUES (?, ?, ?, ?)",
                    (creator_vid, invitee_vid, relationship_id, now),
                )
                conn.execute(
                    "INSERT INTO active_bindings(vid, peer_vid, relationship_id, bound_at) VALUES (?, ?, ?, ?)",
                    (invitee_vid, creator_vid, relationship_id, now),
                )
            except sqlite3.IntegrityError as exc:
                raise RelayError(409, "ALREADY_BOUND", f"Atomic unique binding constraint rejected concurrent bind: {exc}")

            conn.execute(
                "UPDATE invitations SET status = 'bound', confirmed_at = ? WHERE invite_id = ?",
                (now, invite_id),
            )
            # Cancel any other open/pending invites involving either bound party
            conn.execute(
                """UPDATE invitations SET status = 'cancelled'
                   WHERE invite_id != ? AND status IN ('open', 'pending_creator_confirm')
                     AND (creator_vid IN (?, ?) OR invitee_vid IN (?, ?))""",
                (invite_id, creator_vid, invitee_vid, creator_vid, invitee_vid),
            )
            conn.execute(
                "INSERT INTO security_events(target_vid, event_type, detail_json, created_at) VALUES (?, ?, ?, ?)",
                (
                    invitee_vid,
                    "binding_confirmed",
                    json.dumps({"relationship_id": relationship_id, "peer_vid": creator_vid}),
                    now,
                ),
            )

        self._wake_vid(invitee_vid)
        self._wake_vid(creator_vid)
        return {
            "ok": True,
            "relationship_id": relationship_id,
            "creator_vid": creator_vid,
            "invitee_vid": invitee_vid,
            "bound_at": now,
        }

    def unbind(self, caller_vid: str) -> Dict[str, Any]:
        """Unilaterally terminate the active binding; immediately revokes future relay & attachment access."""
        now = utc_now()
        peer_vid: str
        relationship_id: str
        blob_paths: List[Path] = []

        with self.db.immediate_tx() as conn:
            b = conn.execute(
                "SELECT peer_vid, relationship_id FROM active_bindings WHERE vid = ?",
                (caller_vid,),
            ).fetchone()
            if not b:
                raise RelayError(404, "NOT_BOUND", "This V-ID does not have an active binding")

            peer_vid = b["peer_vid"]
            relationship_id = b["relationship_id"]

            conn.execute("DELETE FROM active_bindings WHERE relationship_id = ?", (relationship_id,))
            conn.execute(
                "UPDATE relationships SET status = 'unbound', unbound_at = ?, unbound_by = ? WHERE relationship_id = ?",
                (now, caller_vid, relationship_id),
            )
            # Purge undelivered relay envelopes immediately
            conn.execute("DELETE FROM relay_envelopes WHERE relationship_id = ?", (relationship_id,))

            # Collect & remove server-side encrypted attachment blobs for this relationship
            rows = conn.execute(
                "SELECT rel_path FROM relay_attachments WHERE relationship_id = ?",
                (relationship_id,),
            ).fetchall()
            for r in rows:
                p = (self.blobs_dir / r["rel_path"]).resolve()
                if str(p).startswith(str(self.blobs_dir)):
                    blob_paths.append(p)
            conn.execute("DELETE FROM relay_attachments WHERE relationship_id = ?", (relationship_id,))

            conn.execute(
                "INSERT INTO security_events(target_vid, event_type, detail_json, created_at) VALUES (?, ?, ?, ?)",
                (
                    peer_vid,
                    "relationship_unbound",
                    json.dumps({"relationship_id": relationship_id, "unbound_by": caller_vid, "unbound_at": now}),
                    now,
                ),
            )

        # Best-effort zero-fill + unlink server ciphertext blobs
        for p in blob_paths:
            if p.is_file():
                try:
                    sz = p.stat().st_size
                    if sz > 0:
                        with open(p, "r+b") as f:
                            f.write(b"\x00" * sz)
                            f.flush()
                    p.unlink()
                except OSError:
                    pass

        self._wake_vid(peer_vid)
        self._wake_vid(caller_vid)
        return {
            "ok": True,
            "relationship_id": relationship_id,
            "unbound_by": caller_vid,
            "peer_vid": peer_vid,
            "unbound_at": now,
        }

    # ------------------------------------------------------------------
    # PreKey Bundle Distribution (strictly gated by active binding)
    # ------------------------------------------------------------------

    def fetch_peer_prekeys(self, caller_vid: str, target_vid: str) -> Dict[str, Any]:
        with self.db.immediate_tx() as conn:
            if target_vid != caller_vid:
                b = conn.execute(
                    "SELECT relationship_id FROM active_bindings WHERE vid = ? AND peer_vid = ?",
                    (caller_vid, target_vid),
                ).fetchone()
                if not b:
                    raise RelayError(403, "NOT_AUTHORIZED_PEER", "PreKey bundles are only accessible for your actively bound connection")

            acc = conn.execute("SELECT vid, account_pub, display_name FROM accounts WHERE vid = ?", (target_vid,)).fetchone()
            if not acc:
                raise RelayError(404, "UNKNOWN_ACCOUNT", "Target account not found")

            devs = conn.execute(
                """SELECT device_id, device_label, device_sig_pub, device_dh_pub, ik_dh_sig,
                          device_auth_sig, device_auth_issued_at, spk_id, spk_pub, spk_sig
                   FROM devices WHERE vid = ? AND status = 'active' ORDER BY created_at ASC""",
                (target_vid,),
            ).fetchall()

            bundles = []
            for d in devs:
                opk_row = conn.execute(
                    """SELECT id, opk_id, opk_pub FROM one_time_prekeys
                       WHERE device_id = ? AND consumed = 0 ORDER BY opk_id ASC LIMIT 1""",
                    (d["device_id"],),
                ).fetchone()
                opk_obj = None
                if opk_row:
                    conn.execute("UPDATE one_time_prekeys SET consumed = 1 WHERE id = ?", (opk_row["id"],))
                    opk_obj = {"opk_id": opk_row["opk_id"], "opk_pub": opk_row["opk_pub"]}
                olm_id = conn.execute(
                    "SELECT curve25519_b64, ed25519_b64 FROM olm_device_identity WHERE device_id = ?",
                    (d["device_id"],),
                ).fetchone()
                olm_obj = None
                if olm_id:
                    olm_otk = conn.execute(
                        """SELECT id, key_id, key_pub_b64 FROM olm_one_time_keys
                           WHERE device_id = ? AND consumed = 0 ORDER BY id ASC LIMIT 1""",
                        (d["device_id"],),
                    ).fetchone()
                    otk = None
                    if olm_otk:
                        conn.execute("UPDATE olm_one_time_keys SET consumed = 1 WHERE id = ?", (olm_otk["id"],))
                        otk = {"key_id": olm_otk["key_id"], "key_pub_b64": olm_otk["key_pub_b64"]}
                    olm_obj = {
                        "curve25519_b64": olm_id["curve25519_b64"],
                        "ed25519_b64": olm_id["ed25519_b64"],
                        "otk": otk,
                    }
                bundles.append(
                    {
                        "vid": target_vid,
                        "account_pub": acc["account_pub"],
                        "display_name": acc["display_name"],
                        "device_id": d["device_id"],
                        "device_label": d["device_label"],
                        "device_sig_pub": d["device_sig_pub"],
                        "device_dh_pub": d["device_dh_pub"],
                        "ik_dh_sig": d["ik_dh_sig"],
                        "device_auth_sig": d["device_auth_sig"],
                        "device_auth_issued_at": d["device_auth_issued_at"],
                        "spk_id": d["spk_id"],
                        "spk_pub": d["spk_pub"],
                        "spk_sig": d["spk_sig"],
                        "opk": opk_obj,
                        "olm": olm_obj,
                    }
                )

        return {"vid": target_vid, "account_pub": acc["account_pub"], "bundles": bundles}

    # ------------------------------------------------------------------
    # Zero-Knowledge Encrypted Message Relay
    # ------------------------------------------------------------------

    def relay_send(self, sender_vid: str, sender_device_id: str, envelope: Dict[str, Any]) -> Dict[str, Any]:
        """Relay an opaque E2E encrypted envelope (legacy Double Ratchet or Olm)."""
        relationship_id = str(envelope.get("relationship_id") or "")
        recipient_vid = str(envelope.get("recipient_vid") or "")
        recipient_device_id = str(envelope.get("recipient_device_id") or "")
        msg_id = str(envelope.get("msg_id") or "")
        ciphertext = envelope.get("ciphertext")
        olm_block = envelope.get("olm") if isinstance(envelope.get("olm"), dict) else None
        has_legacy_ct = bool(ciphertext)
        has_olm_ct = bool(olm_block and olm_block.get("ciphertext_b64") is not None)

        if not all([relationship_id, recipient_vid, recipient_device_id, msg_id]) or not (has_legacy_ct or has_olm_ct):
            raise RelayError(400, "INVALID_ENVELOPE", "Missing required ciphertext envelope fields")
        if envelope.get("sender_vid") != sender_vid or envelope.get("sender_device_id") != sender_device_id:
            raise RelayError(403, "SENDER_MISMATCH", "Envelope sender does not match authenticated device")
        # Defense-in-depth: refuse accidental plaintext keys in wire envelope
        for forbidden in ("plaintext", "body", "text", "message_text", "content_plain"):
            if forbidden in envelope:
                raise RelayError(400, "PLAINTEXT_FORBIDDEN", "Relay refuses envelopes containing plaintext fields")

        now = utc_now()
        with self.db.immediate_tx() as conn:
            # Verify active relationship
            b = conn.execute(
                "SELECT peer_vid, relationship_id FROM active_bindings WHERE vid = ? AND relationship_id = ?",
                (sender_vid, relationship_id),
            ).fetchone()
            if not b:
                raise RelayError(403, "RELATIONSHIP_INACTIVE", "No active unique binding for this relationship_id")
            if recipient_vid not in (b["peer_vid"], sender_vid):
                raise RelayError(403, "RECIPIENT_NOT_BOUND", "Recipient V-ID is not part of this active binding")

            rec_dev = conn.execute(
                "SELECT status FROM devices WHERE device_id = ? AND vid = ?",
                (recipient_device_id, recipient_vid),
            ).fetchone()
            if not rec_dev or rec_dev["status"] != "active":
                raise RelayError(410, "RECIPIENT_DEVICE_INACTIVE", "Recipient device is revoked or unknown")

            env_str = json.dumps(envelope, ensure_ascii=False, separators=(",", ":"))
            try:
                cur = conn.execute(
                    """INSERT INTO relay_envelopes(
                        msg_id, relationship_id, sender_vid, sender_device_id,
                        recipient_vid, recipient_device_id, envelope_json, delivered, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)""",
                    (msg_id, relationship_id, sender_vid, sender_device_id, recipient_vid, recipient_device_id, env_str, now),
                )
                seq = cur.lastrowid
            except sqlite3.IntegrityError:
                raise RelayError(409, "DUPLICATE_MSG_ID", "Envelope with this msg_id already queued for recipient device")

        self._wake_device(recipient_device_id)
        return {"ok": True, "seq": seq, "msg_id": msg_id, "relayed_at": now}

    def relay_pull(self, vid: str, device_id: str, after_event_seq: int = 0) -> Dict[str, Any]:
        with self.db.read() as conn:
            active = conn.execute(
                "SELECT relationship_id FROM active_bindings WHERE vid = ?",
                (vid,),
            ).fetchone()
            envelopes = []
            if active:
                rows = conn.execute(
                    """SELECT seq, msg_id, envelope_json, created_at
                       FROM relay_envelopes
                       WHERE recipient_vid = ? AND recipient_device_id = ?
                         AND relationship_id = ? AND delivered = 0
                       ORDER BY seq ASC LIMIT 200""",
                    (vid, device_id, active["relationship_id"]),
                ).fetchall()
                for r in rows:
                    envelopes.append(
                        {
                            "seq": r["seq"],
                            "msg_id": r["msg_id"],
                            "created_at": r["created_at"],
                            "envelope": json.loads(r["envelope_json"]),
                        }
                    )

            ev_rows = conn.execute(
                """SELECT seq, event_type, detail_json, created_at
                   FROM security_events WHERE target_vid = ? AND seq > ? ORDER BY seq ASC LIMIT 100""",
                (vid, after_event_seq),
            ).fetchall()
            events = [
                {
                    "seq": r["seq"],
                    "event_type": r["event_type"],
                    "detail": json.loads(r["detail_json"]),
                    "created_at": r["created_at"],
                }
                for r in ev_rows
            ]

        return {"envelopes": envelopes, "security_events": events}

    def relay_ack(self, vid: str, device_id: str, msg_ids: List[str]) -> Dict[str, Any]:
        if (not isinstance(msg_ids, list) or len(msg_ids) > 500 or
                any(not isinstance(mid, str) or not 1 <= len(mid) <= 128 for mid in msg_ids)):
            raise RelayError(400, "INVALID_ACK", "Expected a list of message identifiers")
        if not msg_ids:
            return {"ok": True, "acked": 0}
        acked = 0
        with self.db.immediate_tx() as conn:
            for mid in msg_ids[:500]:
                cur = conn.execute(
                    "DELETE FROM relay_envelopes WHERE recipient_vid = ? AND recipient_device_id = ? AND msg_id = ?",
                    (vid, device_id, str(mid)),
                )
                acked += cur.rowcount
        return {"ok": True, "acked": acked}

    # ------------------------------------------------------------------
    # Zero-Knowledge Encrypted Attachment Blobs
    # ------------------------------------------------------------------

    def upload_attachment(
        self,
        caller_vid: str,
        relationship_id: str,
        attachment_id: str,
        ciphertext: bytes,
        ciphertext_sha256: str,
    ) -> Dict[str, Any]:
        if len(ciphertext) == 0 or len(ciphertext) > MAX_ATTACHMENT_BYTES:
            raise RelayError(400, "INVALID_BLOB_SIZE", f"Encrypted blob size must be 1..{MAX_ATTACHMENT_BYTES} bytes")
        if not hmac.compare_digest(sha256_hex(ciphertext), ciphertext_sha256.lower()):
            raise RelayError(400, "SHA256_MISMATCH", "Encrypted attachment SHA-256 mismatch")

        safe_att = "".join(c for c in attachment_id if c.isalnum() or c in ("-", "_"))[:64]
        if not safe_att or safe_att != attachment_id:
            raise RelayError(400, "INVALID_ATTACHMENT_ID", "Invalid attachment_id format")

        now = utc_now()
        with self.db.immediate_tx() as conn:
            b = conn.execute(
                "SELECT 1 FROM active_bindings WHERE vid = ? AND relationship_id = ?",
                (caller_vid, relationship_id),
            ).fetchone()
            if not b:
                raise RelayError(403, "RELATIONSHIP_INACTIVE", "Only active bound members may upload encrypted attachments")

            rel_path = f"{relationship_id}_{safe_att}.enc"
            full_path = (self.blobs_dir / rel_path).resolve()
            if not str(full_path).startswith(str(self.blobs_dir)):
                raise RelayError(400, "PATH_DENIED", "Invalid blob path")

            full_path.write_bytes(ciphertext)
            try:
                os.chmod(full_path, 0o600)
            except OSError:
                pass

            conn.execute(
                """INSERT INTO relay_attachments(
                    attachment_id, relationship_id, uploader_vid, ciphertext_sha256, size_bytes, rel_path, created_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?)""",
                (safe_att, relationship_id, caller_vid, ciphertext_sha256.lower(), len(ciphertext), rel_path, now),
            )

        return {"ok": True, "attachment_id": safe_att, "size_bytes": len(ciphertext), "uploaded_at": now}

    def download_attachment(self, caller_vid: str, relationship_id: str, attachment_id: str) -> bytes:
        with self.db.read() as conn:
            b = conn.execute(
                "SELECT 1 FROM active_bindings WHERE vid = ? AND relationship_id = ?",
                (caller_vid, relationship_id),
            ).fetchone()
            if not b:
                raise RelayError(403, "RELATIONSHIP_INACTIVE", "Access denied: no active binding for this relationship")

            row = conn.execute(
                "SELECT rel_path FROM relay_attachments WHERE attachment_id = ? AND relationship_id = ?",
                (attachment_id, relationship_id),
            ).fetchone()
            if not row:
                raise RelayError(404, "ATTACHMENT_NOT_FOUND", "Encrypted attachment not found")

            full_path = (self.blobs_dir / row["rel_path"]).resolve()
            if not str(full_path).startswith(str(self.blobs_dir)) or not full_path.is_file():
                raise RelayError(404, "ATTACHMENT_MISSING", "Encrypted attachment blob missing")
            return full_path.read_bytes()

    # ------------------------------------------------------------------
    # Optional Presence (opt-in only, zero forced surveillance)
    # ------------------------------------------------------------------

    def set_presence_opt_in(self, vid: str, device_id: str, opt_in: bool) -> Dict[str, Any]:
        with self.db.immediate_tx() as conn:
            conn.execute(
                "UPDATE devices SET presence_opt_in = ?, last_seen_at = ? WHERE device_id = ? AND vid = ?",
                (1 if opt_in else 0, utc_now(), device_id, vid),
            )
        return {"ok": True, "device_id": device_id, "presence_opt_in": bool(opt_in)}

    # ------------------------------------------------------------------
    # Zero-Python native Olm mailbox (Bearer token)
    # ------------------------------------------------------------------

    def native_register(self, payload: Dict[str, Any]) -> Dict[str, Any]:
        v_id = str(payload.get("v_id") or "").strip()
        device_id = str(payload.get("device_id") or "").strip()
        display_name = str(payload.get("display_name") or "").strip()[:64]
        ed25519_b64 = str(payload.get("ed25519_b64") or "").strip()
        curve25519_b64 = str(payload.get("curve25519_b64") or "").strip()
        if not all([v_id, device_id, ed25519_b64, curve25519_b64]):
            raise RelayError(400, "INVALID_PAYLOAD", "native register requires v_id/device_id/ed25519/curve25519")
        # A client can persist a random registration secret before its first POST.
        # Retrying that same POST must never rotate another device's credentials.
        token = payload.get("registration_secret", None)
        if token is None:
            token = secrets.token_urlsafe(32)
        if not isinstance(token, str) or not 40 <= len(token) <= 128 or not token.isascii() or not token.isprintable() or " " in token:
            raise RelayError(400, "INVALID_PAYLOAD", "invalid registration secret")
        token_hash = sha256_hex(token.encode("utf-8"))
        now = utc_now()
        with self.db.immediate_tx() as conn:
            existing = conn.execute("SELECT * FROM native_devices WHERE device_id = ?", (device_id,)).fetchone()
            if existing and not (
                existing["v_id"] == v_id and existing["ed25519_b64"] == ed25519_b64
                and existing["curve25519_b64"] == curve25519_b64 and hmac.compare_digest(existing["token_hash"], token_hash)
            ):
                raise RelayError(409, "DEVICE_ID_CONFLICT", "existing identity requires its original device authorization")
            if not existing and conn.execute("SELECT 1 FROM native_devices WHERE token_hash=?", (token_hash,)).fetchone():
                raise RelayError(409, "DEVICE_ID_CONFLICT", "registration conflict")
            conn.execute(
                """INSERT INTO native_devices(
                    device_id, v_id, display_name, ed25519_b64, curve25519_b64, token_hash, created_at, last_seen_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(device_id) DO UPDATE SET
                    display_name=excluded.display_name,
                    ed25519_b64=excluded.ed25519_b64,
                    curve25519_b64=excluded.curve25519_b64,
                    token_hash=excluded.token_hash,
                    last_seen_at=excluded.last_seen_at
                """,
                (device_id, v_id, display_name or v_id[-8:], ed25519_b64, curve25519_b64, token_hash, now, now),
            )
        return {
            "ok": True,
            "v_id": v_id,
            "device_id": device_id,
            "device_token": token,
            "registered_at": now,
        }

    def native_auth(self, headers: Dict[str, str]) -> Tuple[str, str]:
        auth = headers.get("Authorization") or headers.get("authorization") or ""
        if not auth.lower().startswith("bearer "):
            raise RelayError(401, "NATIVE_AUTH_REQUIRED", "Authorization: Bearer <device_token> required")
        token = auth.split(" ", 1)[1].strip()
        if not token:
            raise RelayError(401, "NATIVE_AUTH_REQUIRED", "empty bearer token")
        token_hash = sha256_hex(token.encode("utf-8"))
        with self.db.immediate_tx() as conn:
            row = conn.execute(
                "SELECT v_id, device_id FROM native_devices WHERE token_hash = ?",
                (token_hash,),
            ).fetchone()
            if not row:
                raise RelayError(401, "NATIVE_AUTH_INVALID", "unknown or rotated native device token")
            conn.execute(
                "UPDATE native_devices SET last_seen_at = ? WHERE device_id = ?",
                (utc_now(), row["device_id"]),
            )
            return row["v_id"], row["device_id"]

    def native_bind_announce(self, caller_vid: str, caller_device_id: str, payload: Dict[str, Any]) -> Dict[str, Any]:
        domain_id = str(payload.get("domain_id") or "").strip()
        relationship_id = str(payload.get("relationship_id") or "").strip()
        peer_vid = str(payload.get("peer_vid") or "").strip()
        if not all([domain_id, relationship_id, peer_vid]) or peer_vid == caller_vid:
            raise RelayError(400, "INVALID_PAYLOAD", "domain_id/relationship_id/peer_vid required")
        now = utc_now()
        with self.db.immediate_tx() as conn:
            row = conn.execute(
                "SELECT * FROM native_bindings WHERE domain_id = ?",
                (domain_id,),
            ).fetchone()
            if not row:
                vids = sorted([caller_vid, peer_vid])
                conn.execute(
                    """INSERT INTO native_bindings(
                        domain_id, relationship_id, vid_a, vid_b, device_a, device_b, bound_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)""",
                    (
                        domain_id,
                        relationship_id,
                        vids[0],
                        vids[1],
                        caller_device_id if caller_vid == vids[0] else None,
                        caller_device_id if caller_vid == vids[1] else None,
                        now,
                    ),
                )
            else:
                if peer_vid not in (row["vid_a"], row["vid_b"]) or caller_vid not in (row["vid_a"], row["vid_b"]):
                    raise RelayError(409, "DOMAIN_PEER_MISMATCH", "domain already bound to different peer pair")
                bound_device = row["device_a"] if caller_vid == row["vid_a"] else row["device_b"]
                if bound_device and bound_device != caller_device_id:
                    raise RelayError(409, "DEVICE_REPLACEMENT_DENIED", "device replacement requires separate enrollment")
                if caller_vid == row["vid_a"]:
                    conn.execute(
                        "UPDATE native_bindings SET device_a = ?, relationship_id = ? WHERE domain_id = ?",
                        (caller_device_id, relationship_id, domain_id),
                    )
                else:
                    conn.execute(
                        "UPDATE native_bindings SET device_b = ?, relationship_id = ? WHERE domain_id = ?",
                        (caller_device_id, relationship_id, domain_id),
                    )
            out = conn.execute("SELECT * FROM native_bindings WHERE domain_id = ?", (domain_id,)).fetchone()
        return {
            "ok": True,
            "domain_id": domain_id,
            "relationship_id": out["relationship_id"],
            "vid_a": out["vid_a"],
            "vid_b": out["vid_b"],
            "device_a": out["device_a"],
            "device_b": out["device_b"],
            "ready": bool(out["device_a"] and out["device_b"]),
        }

    def native_peer_device(self, domain_id: str, caller_vid: str) -> Optional[str]:
        with self.db.read() as conn:
            row = conn.execute("SELECT * FROM native_bindings WHERE domain_id = ?", (domain_id,)).fetchone()
            if not row:
                return None
            if caller_vid == row["vid_a"]:
                return row["device_b"]
            if caller_vid == row["vid_b"]:
                return row["device_a"]
            return None

    def native_send(self, sender_vid: str, sender_device_id: str, envelope: Dict[str, Any]) -> Dict[str, Any]:
        domain_id = str(envelope.get("domain_id") or "").strip()
        recipient_vid = str(envelope.get("recipient_vid") or "").strip()
        recipient_device_id = str(envelope.get("recipient_device_id") or "").strip()
        msg_id = str(envelope.get("msg_id") or "").strip()
        has_ct = bool(envelope.get("ciphertext_b64") or (isinstance(envelope.get("olm"), dict) and envelope["olm"].get("ciphertext_b64")))
        if not all([domain_id, recipient_vid, recipient_device_id, msg_id]) or not has_ct:
            raise RelayError(400, "INVALID_ENVELOPE", "native envelope missing domain/recipient/msg/ciphertext")
        if envelope.get("sender_vid") != sender_vid or envelope.get("sender_device_id") != sender_device_id:
            raise RelayError(403, "SENDER_MISMATCH", "envelope sender does not match auth")
        for forbidden in ("plaintext", "body", "text", "message_text", "content_plain"):
            if forbidden in envelope:
                raise RelayError(400, "PLAINTEXT_FORBIDDEN", "Relay refuses envelopes containing plaintext fields")
        allowed = {"msg_id", "protocol", "domain_id", "sender_vid", "sender_device_id",
                   "recipient_vid", "recipient_device_id", "olm_msg_type", "ciphertext_b64"}
        if (set(envelope) != allowed or envelope["protocol"] != "aurum-iv/2"
                or type(envelope["olm_msg_type"]) is not int or envelope["olm_msg_type"] not in (0,1)
                or any(not isinstance(envelope[k], str) or envelope[k].strip() != envelope[k] or not envelope[k]
                       for k in allowed - {"olm_msg_type"})
                or len(msg_id) > 128):
            raise RelayError(400, "INVALID_ENVELOPE", "invalid native ciphertext fields")
        now = utc_now()
        env_str = json.dumps(envelope, ensure_ascii=False, separators=(",", ":"), sort_keys=True)
        digest = sha256_hex(env_str.encode("utf-8"))
        with self.db.immediate_tx() as conn:
            b = conn.execute("SELECT * FROM native_bindings WHERE domain_id = ?", (domain_id,)).fetchone()
            if not b or (sender_vid, sender_device_id, recipient_vid, recipient_device_id) not in (
                (b["vid_a"], b["device_a"], b["vid_b"], b["device_b"]),
                (b["vid_b"], b["device_b"], b["vid_a"], b["device_a"]),
            ):
                raise RelayError(403, "NATIVE_BINDING_INACTIVE", "both bound devices required")
            key = (recipient_device_id, msg_id)
            prior = conn.execute("SELECT digest,seq FROM native_receipts WHERE recipient_device_id=? AND msg_id=?",key).fetchone()
            if prior:
                if not hmac.compare_digest(prior["digest"],digest):
                    raise RelayError(409,"DUPLICATE_MSG_ID","same ID with different envelope")
                return {"ok":True, "seq":prior["seq"], "msg_id":msg_id, "duplicate":True}
            old = conn.execute("SELECT seq,envelope_json FROM native_envelopes WHERE recipient_device_id=? AND msg_id=?",key).fetchone()
            if old and json.loads(old["envelope_json"]) == envelope:
                conn.execute("INSERT INTO native_receipts VALUES(?,?,?,?)", (*key,digest,old["seq"]))
                return {"ok":True,"seq":old["seq"],"msg_id":msg_id,"duplicate":True}
            try:
                cur = conn.execute(
                    """INSERT INTO native_envelopes(
                        msg_id, domain_id, sender_vid, sender_device_id,
                        recipient_vid, recipient_device_id, envelope_json, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)""",
                    (msg_id, domain_id, sender_vid, sender_device_id, recipient_vid, recipient_device_id, env_str, now),
                )
                seq = cur.lastrowid
                conn.execute("INSERT INTO native_receipts VALUES(?,?,?,?)", (*key,digest,seq))
            except sqlite3.IntegrityError:
                raise RelayError(409, "DUPLICATE_MSG_ID", "duplicate native msg_id for recipient")
        # Only wake after commit, including when the HTTP response is subsequently lost.
        with self._native_lock:
            event = self._native_waiters.get((recipient_vid, recipient_device_id))
            if event is not None:
                event.set()
        return {"ok": True, "seq": seq, "msg_id": msg_id, "relayed_at": now}

    def native_wait(self, vid: str, device_id: str, after: int, wait_ms: int) -> Dict[str, Any]:
        if type(after) is not int or not 0 <= after < 2**63 or type(wait_ms) is not int or not 1 <= wait_ms <= 6000:
            raise RelayError(400, "INVALID_WAIT", "Invalid mailbox wait")
        if not self._native_slots.acquire(blocking=False):
            return {"ok": True, "state": "poll"}
        key, event = (vid, device_id), threading.Event()
        try:
            with self._native_lock:
                # A reconnect can outlive the old HTTP client. Keep the newest
                # wait live and let the superseded request release its slot.
                old = self._native_waiters.get(key)
                self._native_waiters[key] = event
                if old is not None:
                    old.set()

            def pending():
                # Register first, then check durable state. Never hold a database
                # connection while sleeping, nor depend on a wake for correctness.
                with self.db.read() as conn:
                    return conn.execute(
                        """SELECT 1 FROM native_envelopes WHERE recipient_vid=?
                           AND recipient_device_id=? AND seq>? LIMIT 1""", (*key, after)
                    ).fetchone() is not None

            if pending():
                return {"ok": True, "state": "ready"}
            event.wait(wait_ms / 1000)
            return {"ok": True, "state": "ready" if pending() else "idle"}
        finally:
            with self._native_lock:
                if self._native_waiters.get(key) is event:
                    del self._native_waiters[key]
            self._native_slots.release()

    def native_pull(self, vid: str, device_id: str, after: int = 0, limit: int = 200) -> Dict[str, Any]:
        """Keyset scan. A cursor is only a read position, never an acknowledgement."""
        if type(after) is not int or not 0 <= after < 2**63 or type(limit) is not int or not 1 <= limit <= 200:
            raise RelayError(400, "INVALID_PAGE", "Invalid mailbox cursor or page size")
        with self.db.read() as conn:
            rows = conn.execute(
                """SELECT seq, msg_id, envelope_json, created_at
                   FROM native_envelopes
                   WHERE recipient_vid = ? AND recipient_device_id = ? AND seq > ?
                   ORDER BY seq ASC LIMIT ?""",
                (vid, device_id, after, limit + 1),
            )
            envelopes = []
            size = 0
            more = False
            for row in rows:
                n = len(row["envelope_json"].encode("utf-8"))
                if len(envelopes) == limit or (envelopes and size + n > 2 * 1024 * 1024):
                    more = True
                    break
                size += n
                envelopes.append({
                    "seq": row["seq"], "msg_id": row["msg_id"], "created_at": row["created_at"],
                    "envelope": json.loads(row["envelope_json"]),
                })
        return {"ok": True, "envelopes": envelopes, "has_more": more, "wait_ms_max": 6000,
                "next_after": envelopes[-1]["seq"] if envelopes else after}

    def native_ack(self, vid: str, device_id: str, msg_ids: List[str]) -> Dict[str, Any]:
        if (not isinstance(msg_ids, list) or len(msg_ids) > 500 or
                any(not isinstance(mid, str) or not 1 <= len(mid) <= 128 for mid in msg_ids)):
            raise RelayError(400, "INVALID_ACK", "Expected a list of message identifiers")
        if not msg_ids:
            return {"ok": True, "acked": 0}
        acked = 0
        with self.db.immediate_tx() as conn:
            for mid in msg_ids[:500]:
                cur = conn.execute(
                    "DELETE FROM native_envelopes WHERE recipient_vid = ? AND recipient_device_id = ? AND msg_id = ?",
                    (vid, device_id, str(mid)),
                )
                acked += cur.rowcount
        return {"ok": True, "acked": acked}

    def native_upload_attachment(
        self,
        caller_vid: str,
        caller_device_id: str,
        domain_id: str,
        attachment_id: str,
        ciphertext: bytes,
        ciphertext_sha256: str,
    ) -> Dict[str, Any]:
        if len(ciphertext) == 0 or len(ciphertext) > MAX_ATTACHMENT_BYTES:
            raise RelayError(400, "INVALID_BLOB_SIZE", f"Encrypted blob size must be 1..{MAX_ATTACHMENT_BYTES} bytes")
        if not hmac.compare_digest(sha256_hex(ciphertext), ciphertext_sha256.lower()):
            raise RelayError(400, "SHA256_MISMATCH", "Encrypted attachment SHA-256 mismatch")
        safe_att = "".join(c for c in attachment_id if c.isalnum() or c in ("-", "_"))[:64]
        if not safe_att or safe_att != attachment_id:
            raise RelayError(400, "INVALID_ATTACHMENT_ID", "Invalid attachment_id format")
        digest = ciphertext_sha256.lower()
        now = utc_now()
        rel_path = "native_" + sha256_hex((domain_id + "|" + safe_att).encode()) + ".enc"
        with self.db.immediate_tx() as conn:
            self._require_blob_peer(conn, domain_id, caller_vid, caller_device_id)
            prev = conn.execute(
                "SELECT * FROM native_attachments WHERE attachment_id = ?", (safe_att,)
            ).fetchone()
            if prev:
                if (prev["domain_id"], prev["uploader_vid"], prev["ciphertext_sha256"]) != (domain_id, caller_vid, digest):
                    raise RelayError(409, "ATTACHMENT_CONFLICT", "Attachment ID is already in use")
                rel_path = prev["rel_path"]
                now = prev["created_at"]
            dest = self.blobs_dir / rel_path
            if dest.is_symlink() or dest.resolve().parent != self.blobs_dir.resolve():
                raise RelayError(400, "PATH_DENIED", "Invalid blob path")
            # Publish only complete ciphertext, never overwrite on retry or after a crash.
            if not dest.exists():
                with tempfile.NamedTemporaryFile(dir=self.blobs_dir) as tmp:
                    tmp.write(ciphertext)
                    tmp.flush()
                    os.fsync(tmp.fileno())
                    os.link(tmp.name, dest)
            elif not dest.is_file() or dest.read_bytes() != ciphertext:
                raise RelayError(409, "ATTACHMENT_CONFLICT", "Attachment bytes differ")
            if not prev:
                conn.execute(
                    """INSERT INTO native_attachments(
                        attachment_id, domain_id, uploader_vid, ciphertext_sha256, size_bytes, rel_path, created_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?)""",
                    (safe_att, domain_id, caller_vid, digest, len(ciphertext), rel_path, now),
                )
        return {"ok": True, "attachment_id": safe_att, "size_bytes": len(ciphertext), "uploaded_at": now}

    @staticmethod
    def _require_blob_peer(conn, domain_id, vid, device_id):
        if not conn.execute(
            """SELECT 1 FROM native_bindings WHERE domain_id = ? AND
            ((vid_a = ? AND device_a = ?) OR (vid_b = ? AND device_b = ?))""",
            (domain_id, vid, device_id, vid, device_id),
        ).fetchone():
            raise RelayError(403, "NATIVE_BINDING_INACTIVE", "access denied")

    def native_download_attachment(self, caller_vid: str, caller_device_id: str, domain_id: str, attachment_id: str) -> bytes:
        with self.db.read() as conn:
            self._require_blob_peer(conn, domain_id, caller_vid, caller_device_id)
            row = conn.execute(
                "SELECT rel_path FROM native_attachments WHERE attachment_id = ? AND domain_id = ?",
                (attachment_id, domain_id),
            ).fetchone()
            if not row:
                raise RelayError(404, "ATTACHMENT_NOT_FOUND", "Encrypted attachment not found")
            full_path = (self.blobs_dir / row["rel_path"]).resolve()
            if full_path.parent != self.blobs_dir.resolve() or not full_path.is_file():
                raise RelayError(404, "ATTACHMENT_MISSING", "Encrypted attachment blob missing")
            return full_path.read_bytes()
