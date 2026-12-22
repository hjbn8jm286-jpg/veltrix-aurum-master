#!/usr/bin/env python3
"""AURUM IV — NATIVITAS Native Core IPC Service (Zero localhost HTTP UI server).

Line-delimited JSON-RPC 2.0 over stdin/stdout for native SwiftUI/AppKit macOS clients.
- Zero WebKit / HTML / CSS / JS rendering.
- Zero localhost HTTP UI server port (no 127.0.0.1:8791 web listener).
- Passphrase delivered strictly inside the first JSON-RPC `hello` frame (from macOS Keychain),
  never in process environment variables or argv.
- Automatically bridges all verified AURUM IV business engines:
  AurumClient (vodozemac Olm 0.12), AurumDomainManager, VMailPrivateSDK, MemoryArchiveEngine,
  LiberMemoriaeEngine + BookPrintExporter, VLensPrivateRTCBridge, SharedWorkspace, PaymentReadinessEngine.
"""
from __future__ import annotations

import base64
import json
import mimetypes
import os
import shutil
import sys
import tempfile
import threading
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from aurum_iv import CODE_NAME, SECURITY_POSTURE, VERSION  # noqa: E402
from aurum_iv.book import (  # noqa: E402
    BOOK_TEMPLATES,
    BookPrintExporter,
    LiberMemoriaeEngine,
    evaluate_anniversary_eligibility,
    issue_binding_attestation,
)
from aurum_iv.client import AurumClient  # noqa: E402
from aurum_iv.client.transport import RelayClientError  # noqa: E402
from aurum_iv.collab import SharedWorkspace  # noqa: E402
from aurum_iv.crypto import b64e, ed25519_sign, http_auth_message  # noqa: E402
from aurum_iv.domain import AurumDomainManager  # noqa: E402
from aurum_iv.memory import MemoryArchiveEngine  # noqa: E402
from aurum_iv.payments import PaymentReadinessEngine  # noqa: E402
from aurum_iv.rtc import VLensPrivateRTCBridge  # noqa: E402
from aurum_iv.server.engine import AurumRelayEngine, RelayError  # noqa: E402
from aurum_iv.vmail_private import VMailPrivateSDK  # noqa: E402
import secrets  # noqa: E402
import time  # noqa: E402
import urllib.parse  # noqa: E402


class InProcessRelayTransport:
    """Zero-socket, zero-localhost-HTTP in-process relay transport for native local operation.

    Executes the exact same Ed25519 device request authentication and AurumRelayEngine logic
    without opening any TCP/localhost HTTP port.
    """

    def __init__(self, relay_engine: AurumRelayEngine) -> None:
        self._engine = relay_engine
        self.base_url = "inproc://aurum-local-relay"

    def _signed_headers(
        self,
        *,
        method: str,
        path: str,
        body: bytes,
        auth: Optional[tuple[str, str, bytes]],
        extra: Optional[Dict[str, str]] = None,
    ) -> Dict[str, str]:
        hdrs: Dict[str, str] = {}
        if auth is not None:
            vid, device_id, sig_priv = auth
            ts = str(int(time.time()))
            nonce = secrets.token_hex(16)
            msg = http_auth_message(method, path, ts, nonce, body)
            sig = ed25519_sign(sig_priv, msg)
            hdrs.update(
                {
                    "X-Aurum-VID": vid,
                    "X-Aurum-Device-ID": device_id,
                    "X-Aurum-Timestamp": ts,
                    "X-Aurum-Nonce": nonce,
                    "X-Aurum-Signature": b64e(sig),
                }
            )
        if extra:
            hdrs.update(extra)
        return hdrs

    def _dispatch(
        self,
        method: str,
        full_path: str,
        headers: Dict[str, str],
        body: bytes,
    ) -> tuple[int, Any]:
        parsed = urllib.parse.urlsplit(full_path)
        path = parsed.path
        query = urllib.parse.parse_qs(parsed.query)
        e = self._engine
        try:
            if method == "GET" and path == "/v1/health":
                return 200, {"ok": True, "service": "aurum-iv-relay-inproc"}
            if method == "GET" and path == "/v1/server/security-posture":
                return 200, e.security_posture()
            if method == "POST" and path == "/v1/devices/register":
                payload = json.loads(body.decode("utf-8")) if body else {}
                return 200, e.register_device(payload)

            vid, device_id = e.authenticate_request(
                method=method,
                path=full_path,
                headers=headers,
                body_bytes=body,
            )

            if method == "GET" and path == "/v1/devices":
                return 200, {"vid": vid, "devices": e.list_devices(vid)}
            if method == "POST" and path == "/v1/devices/revoke":
                payload = json.loads(body.decode("utf-8"))
                return 200, e.revoke_device(
                    caller_vid=vid,
                    target_device_id=str(payload["target_device_id"]),
                    account_sig_b64=str(payload["account_sig"]),
                    timestamp=str(payload["timestamp"]),
                )
            if method == "POST" and path == "/v1/prekeys/upload":
                return 200, e.upload_prekeys(vid, device_id, json.loads(body.decode("utf-8")))
            if method == "GET" and path.startswith("/v1/prekeys/"):
                target_vid = urllib.parse.unquote(path[len("/v1/prekeys/") :])
                return 200, e.fetch_peer_prekeys(vid, target_vid)
            if method == "GET" and path == "/v1/bindings/status":
                return 200, e.binding_status(vid)
            if method == "POST" and path == "/v1/bindings/invite":
                payload = json.loads(body.decode("utf-8")) if body else {}
                return 200, e.create_invite(vid, ttl_hours=int(payload.get("ttl_hours", 24)))
            if method == "POST" and path == "/v1/bindings/accept":
                payload = json.loads(body.decode("utf-8"))
                return 200, e.accept_invite(
                    vid,
                    invite_code=str(payload["invite_code"]),
                    invite_token=str(payload["invite_token"]),
                )
            if method == "POST" and path == "/v1/bindings/confirm":
                payload = json.loads(body.decode("utf-8"))
                return 200, e.confirm_invite(
                    vid,
                    invite_id=str(payload["invite_id"]),
                    expected_invitee_vid=payload.get("expected_invitee_vid"),
                )
            if method == "POST" and path == "/v1/bindings/unbind":
                return 200, e.unbind(vid)
            if method == "POST" and path == "/v1/relay/send":
                return 200, e.relay_send(vid, device_id, json.loads(body.decode("utf-8")))
            if method == "GET" and path == "/v1/relay/pull":
                after_ev = int((query.get("after_event_seq") or ["0"])[0])
                return 200, e.relay_pull(vid, device_id, after_event_seq=after_ev)
            if method == "POST" and path == "/v1/relay/ack":
                payload = json.loads(body.decode("utf-8"))
                return 200, e.relay_ack(vid, device_id, payload.get("msg_ids") or [])
            if method == "PUT" and path.startswith("/v1/attachments/"):
                parts = path[len("/v1/attachments/") :].split("/")
                rel_id, att_id = urllib.parse.unquote(parts[0]), urllib.parse.unquote(parts[1])
                ct_sha = headers.get("X-Aurum-Ciphertext-SHA256", "")
                return 200, e.upload_attachment(vid, rel_id, att_id, body, ct_sha)
            if method == "GET" and path.startswith("/v1/attachments/"):
                parts = path[len("/v1/attachments/") :].split("/")
                rel_id, att_id = urllib.parse.unquote(parts[0]), urllib.parse.unquote(parts[1])
                return 200, e.download_attachment(vid, rel_id, att_id)
            if method == "POST" and path == "/v1/presence":
                payload = json.loads(body.decode("utf-8"))
                return 200, e.set_presence_opt_in(vid, device_id, bool(payload.get("opt_in")))
            return 404, {"error": "NOT_FOUND", "message": f"Unknown route {method} {path}"}
        except RelayError as exc:
            return exc.status_code, {"error": exc.code, "message": exc.message}

    def request_json(
        self,
        method: str,
        path: str,
        *,
        payload: Optional[Dict[str, Any]] = None,
        auth: Optional[tuple[str, str, bytes]] = None,
    ) -> Dict[str, Any]:
        body = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8") if payload is not None else b""
        hdrs = self._signed_headers(method=method, path=path, body=body, auth=auth)
        status, data = self._dispatch(method, path, hdrs, body)
        if status >= 400:
            raise RelayClientError(status, str(data.get("error", "RELAY_ERROR")), str(data.get("message", "")))
        return data

    def put_bytes(
        self,
        path: str,
        data: bytes,
        *,
        auth: tuple[str, str, bytes],
        extra_headers: Optional[Dict[str, str]] = None,
    ) -> Dict[str, Any]:
        hdrs = self._signed_headers(method="PUT", path=path, body=data, auth=auth, extra=extra_headers)
        status, resp = self._dispatch("PUT", path, hdrs, data)
        if status >= 400:
            raise RelayClientError(status, str(resp.get("error", "RELAY_ERROR")), str(resp.get("message", "")))
        return resp

    def get_bytes(self, path: str, *, auth: tuple[str, str, bytes]) -> bytes:
        hdrs = self._signed_headers(method="GET", path=path, body=b"", auth=auth)
        status, resp = self._dispatch("GET", path, hdrs, b"")
        if status >= 400:
            raise RelayClientError(status, str(resp.get("error", "RELAY_ERROR")), str(resp.get("message", "")))
        return resp


def _migrate_legacy_data_dir_if_needed(target_dir: Path) -> Optional[str]:
    """Non-destructively migrate data from legacy AURUM-IV-Aeternum directory if target is fresh."""
    legacy = target_dir.parent / "AURUM-IV-Aeternum"
    if not legacy.exists() or target_dir.exists() and any(target_dir.iterdir()):
        return None
    target_dir.mkdir(parents=True, exist_ok=True)
    for item in legacy.iterdir():
        dst = target_dir / item.name
        if item.is_dir():
            shutil.copytree(item, dst, dirs_exist_ok=True)
        else:
            shutil.copy2(item, dst)
    return str(legacy)


class NativeCoreIPCServer:
    """Stateful JSON-RPC 2.0 dispatcher hosting all AURUM IV business engines."""

    def __init__(self) -> None:
        self.client: Optional[AurumClient] = None
        self.data_dir: Optional[Path] = None
        self.migrated_from: Optional[str] = None
        self.domains: Optional[AurumDomainManager] = None
        self.vmail: Optional[VMailPrivateSDK] = None
        self.memory_engine: Optional[MemoryArchiveEngine] = None
        self.book_engine: Optional[LiberMemoriaeEngine] = None
        self.book_exporter: Optional[BookPrintExporter] = None
        self.rtc: Optional[VLensPrivateRTCBridge] = None
        self.collab: Optional[SharedWorkspace] = None
        self.payments: Optional[PaymentReadinessEngine] = None
        self._active_call_id: Optional[str] = None
        self._active_book_id: Optional[str] = None
        self._lock = threading.RLock()

    def _require_init(self) -> AurumClient:
        if self.client is None:
            raise RuntimeError("ipc_not_initialized: send `hello` first")
        return self.client

    def _ensure_relationship_engines(self) -> Optional[Dict[str, Any]]:
        client = self._require_init()
        status = client.binding_status()
        if not status.get("bound") or not status.get("binding"):
            return None
        b = status["binding"]
        rel_id = b["relationship_id"]
        peer_vid = b["peer_vid"]
        if not (self.memory_engine and self.collab and self.payments and self.vmail):
            raise RuntimeError("relationship_engines_not_initialized")
        self.memory_engine.register_relationship_members(rel_id, client.vid, peer_vid)
        self.collab.register_relationship(rel_id, client.vid, peer_vid)
        self.payments.register_relationship(rel_id, client.vid, peer_vid)
        try:
            self.vmail.get_domain(relationship_id=rel_id, requester_vid=client.vid)
        except Exception:
            dom = self.domains.provision_for_binding(
                relationship_id=rel_id,
                vid_a=client.vid,
                vid_b=peer_vid,
            )
            self.vmail.provision_private_domain(
                relationship_id=rel_id,
                vid_a=getattr(dom, "member_a_vid", None) or getattr(dom, "vid_a", client.vid),
                vid_b=getattr(dom, "member_b_vid", None) or getattr(dom, "vid_b", peer_vid),
            )
        return b

    def handle(self, method: str, params: Dict[str, Any]) -> Dict[str, Any]:
        with self._lock:
            if method == "hello":
                return self._cmd_hello(params)
            if method == "shutdown":
                return {"bye": True}
            if method == "ping":
                return {"pong": True, "version": VERSION, "code_name": CODE_NAME}
            if method == "state.snapshot":
                return self._cmd_snapshot()
            if method == "state.sync":
                client = self._require_init()
                sync_res = client.sync(wait_seconds=float(params.get("wait_seconds", 0.0)))
                snap = self._cmd_snapshot()
                snap["last_sync"] = sync_res
                return snap

            # Binding & AURUM DOMAIN
            if method == "binding.invite":
                return self._require_init().create_invite(ttl_hours=int(params.get("ttl_hours", 24)))
            if method == "binding.accept":
                return self._require_init().accept_invite(params["invite_code"], params["invite_token"])
            if method == "binding.confirm":
                res = self._require_init().confirm_invite(
                    params["invite_id"], expected_invitee_vid=params.get("expected_invitee_vid")
                )
                self._ensure_relationship_engines()
                return res
            if method == "binding.unbind":
                client = self._require_init()
                b = self._ensure_relationship_engines()
                res = client.unbind()
                if b and self.vmail:
                    try:
                        self.vmail.revoke_on_unbind(relationship_id=b["relationship_id"], actor_vid=client.vid)
                    except Exception:
                        pass
                return res
            if method == "domain.propose_alias":
                client = self._require_init()
                b = self._ensure_relationship_engines()
                if not b:
                    raise RuntimeError("not_bound")
                rec = self.domains.propose_custom_alias(
                    relationship_id=b["relationship_id"],
                    actor_vid=client.vid,
                    alias=params["alias"],
                )
                return rec.to_dict()
            if method == "domain.confirm_alias":
                client = self._require_init()
                b = self._ensure_relationship_engines()
                if not b:
                    raise RuntimeError("not_bound")
                rec = self.domains.confirm_custom_alias(
                    relationship_id=b["relationship_id"],
                    actor_vid=client.vid,
                )
                return rec.to_dict()

            # Chat
            if method == "chat.send_text":
                return self._require_init().send_text(params["text"], reply_to=params.get("reply_to"))
            if method == "chat.edit":
                return self._require_init().edit_message(params["msg_id"], params["new_text"])
            if method == "chat.recall":
                return self._require_init().recall_message(params["msg_id"])
            if method == "chat.favorite":
                return self._require_init().favorite_message(params["msg_id"], bool(params.get("favorited", True)))
            if method == "chat.react":
                return self._require_init().react_message(params["msg_id"], params["emoji"])
            if method == "chat.delete_local":
                ok = self._require_init().delete_local_message(params["msg_id"])
                return {"deleted": ok, "msg_id": params["msg_id"]}
            if method == "chat.send_file":
                return self._cmd_send_file(params)
            if method == "chat.download_attachment":
                return self._cmd_download_attachment(params)
            if method == "chat.search":
                return {"results": self._require_init().search_local_messages(params.get("query", ""))}

            # Letters (V-Mail Private)
            if method == "letters.send":
                return self._cmd_send_letter(params)
            if method == "letters.save_draft":
                return self._cmd_save_letter_draft(params)
            if method == "letters.star":
                return self._cmd_star_letter(params)
            if method == "letters.cancel_scheduled":
                return self._cmd_cancel_letter(params)
            if method == "letters.save_to_memory":
                return self._cmd_save_letter_to_memory(params)

            # Memory
            if method == "memory.publish":
                return self._cmd_publish_memory(params)
            if method == "memory.edit":
                return self._cmd_edit_memory(params)
            if method == "memory.revisions":
                return self._cmd_memory_revisions(params)
            if method == "memory.restore_revision":
                return self._cmd_memory_restore(params)
            if method == "memory.like":
                return self._cmd_memory_like(params)
            if method == "memory.comment":
                return self._cmd_memory_comment(params)
            if method == "memory.toggle_star":
                return self._cmd_memory_star(params)
            if method == "memory.delete":
                return self._cmd_memory_delete(params)
            if method == "memory.export_personal":
                return self._cmd_export_personal(params)
            if method == "constellation.get":
                return self.client.get_constellation(params.get("relationship_id"))

            # LIBER MEMORIAE
            if method == "book.status":
                return self._cmd_book_status(params)
            if method == "book.generate_draft":
                return self._cmd_book_generate(params)
            if method == "book.update_draft":
                return self._cmd_book_update(params)
            if method == "book.export_print_bundle":
                return self._cmd_book_export(params)

            # RTC (V-Lens 1:1 Private Bridge)
            if method == "rtc.start_call":
                return self._cmd_rtc_start(params)
            if method == "rtc.toggle_mute":
                return self._cmd_rtc_toggle_mute(params)
            if method == "rtc.toggle_camera":
                return self._cmd_rtc_toggle_camera(params)
            if method == "rtc.toggle_screen_share":
                return self._cmd_rtc_toggle_screen_share(params)
            if method == "rtc.request_recording":
                return self._cmd_rtc_recording(params)
            if method == "rtc.end_call":
                return self._cmd_rtc_end(params)
            if method == "rtc.status":
                return self._cmd_rtc_status()

            # Collab (Shared Notes / Calendar / Todos / Location)
            if method == "collab.list":
                return self._cmd_collab_list()
            if method == "collab.save_note":
                return self._cmd_collab_save_note(params)
            if method == "collab.add_event":
                return self._cmd_collab_add_event(params)
            if method == "collab.add_todo":
                return self._cmd_collab_add_todo(params)
            if method == "collab.toggle_todo":
                return self._cmd_collab_toggle_todo(params)
            if method == "collab.location_toggle":
                return self._cmd_collab_location(params)

            # Payments (Stage 1 Simulated Test Only)
            if method == "payments.summary":
                return self._cmd_payments_summary()
            if method == "payments.create_simulated":
                return self._cmd_payments_create(params)
            if method == "payments.create_licensed_checkout":
                return self._cmd_payments_licensed_checkout(params)

            # Security, Devices, Prefs, Backup, Diagnostics
            if method == "security.verify":
                return self._require_init().mark_safety_verified()
            if method == "devices.revoke":
                return self._require_init().revoke_device(params["target_device_id"])
            if method == "prefs.update":
                return self._require_init().update_quiet_prefs(params.get("updates", {}))
            if method == "backup.export":
                return self._cmd_backup_export(params)
            if method == "backup.restore":
                return self._cmd_backup_restore(params)
            if method == "capsule.create":
                return self._cmd_capsule_create(params)
            if method == "capsule.list":
                return self._cmd_capsule_list(params)
            if method == "diagnostics.get":
                return self._cmd_diagnostics()

            raise RuntimeError(f"unknown_method:{method}")

    # ── Implementation details ────────────────────────────────────────────

    def _cmd_hello(self, params: Dict[str, Any]) -> Dict[str, Any]:
        passphrase = params.get("passphrase")
        if not passphrase or not isinstance(passphrase, str):
            raise RuntimeError("passphrase_required_in_hello")
        raw_dir = params.get("data_dir") or str(Path.home() / "Library" / "Application Support" / "AURUM-IV")
        data_dir = Path(raw_dir).expanduser().resolve()
        require_existing = bool(params.get("require_existing_identity"))
        self.migrated_from = None if require_existing else _migrate_legacy_data_dir_if_needed(data_dir)
        data_dir.mkdir(parents=True, exist_ok=True)
        self.data_dir = data_dir

        relay_url = params.get("relay_url")
        display_name = params.get("display_name") or "Traveler"
        device_label = params.get("device_label") or "macOS Native"
        scrypt_n = int(params.get("scrypt_n", 2**12 if params.get("fast_kdf") else 2**14))

        existing = require_existing or (data_dir / "device").exists() or (data_dir / "relay").exists()
        if existing and not (data_dir / "device" / "aurum_client.sqlite3").is_file():
            raise RuntimeError("Missing hybrid identity database. Refusing to create a replacement.")

        if relay_url and str(relay_url).startswith(("http://", "https://")):
            self.client = AurumClient(
                data_dir / "device",
                str(relay_url),
                passphrase,
                display_name=display_name,
                device_label=device_label,
                prefer_olm=True,
                require_olm=True,
                require_existing_identity=existing,
                scrypt_n=scrypt_n,
            )
        else:
            relay_engine = AurumRelayEngine(data_dir / "relay")
            transport = InProcessRelayTransport(relay_engine)
            self.client = AurumClient(
                data_dir / "device",
                "inproc://aurum-local-relay",
                passphrase,
                display_name=display_name,
                device_label=device_label,
                prefer_olm=True,
                require_olm=True,
                require_existing_identity=existing,
                scrypt_n=scrypt_n,
                transport=transport,
            )

        self.domains = AurumDomainManager(data_dir / "domains")
        self.vmail = VMailPrivateSDK(data_dir / "vmail_private", domain_manager=self.domains)
        self.memory_engine = MemoryArchiveEngine(data_dir / "memory_archive")
        self._book_signing_key = self.client.account_priv
        self.book_engine = LiberMemoriaeEngine(self.memory_engine, signing_key=self._book_signing_key)
        self.book_exporter = BookPrintExporter()
        self.rtc = VLensPrivateRTCBridge()
        self.collab = SharedWorkspace(data_dir / "collab")
        self.payments = PaymentReadinessEngine()

        self._ensure_relationship_engines()
        snap = self._cmd_snapshot()
        snap["ipc_transport"] = "stdio-jsonrpc-2.0"
        snap["localhost_http_ui_server"] = False
        snap["migrated_from"] = self.migrated_from
        return snap

    def _cmd_snapshot(self) -> Dict[str, Any]:
        client = self._require_init()
        snap = client.client_snapshot()
        b = self._ensure_relationship_engines()

        # Enrich with V-Mail Private, MemoryArchiveEngine, Collab, Payments, RTC
        vmail_letters: List[Dict[str, Any]] = []
        archive_memories: List[Dict[str, Any]] = []
        collab_state: Dict[str, Any] = {"notes": [], "events": [], "todos": []}
        payment_state: Dict[str, Any] = {
            "banner": PaymentReadinessEngine.status_banner(),
            "reconciliation": {"currency": "CNY", "entry_count": 0, "balances": {}},
        }
        if b:
            rel_id = b["relationship_id"]
            if not (self.vmail and self.memory_engine and self.collab and self.payments):
                raise RuntimeError("relationship_engines_not_initialized")
            self.vmail.release_due_scheduled_letters()
            try:
                self.vmail.purge_plaintext_smuggled_letters(relationship_id=rel_id)
            except Exception:
                pass
            # Archive inbound Olm letters' opaque V-Mail blobs into the local private store (idempotent).
            try:
                from aurum_iv.crypto.primitives import b64d, sha256_hex

                for lt in client.list_letters(rel_id):
                    ct = lt.get("vmail_ciphertext_b64")
                    if not ct or not isinstance(ct, str):
                        continue
                    try:
                        sha = sha256_hex(b64d(ct))
                    except Exception:
                        continue
                    if self.vmail.has_ciphertext_sha256(relationship_id=rel_id, ciphertext_sha256=sha):
                        continue
                    sender = lt.get("sender_vid") or client.vid
                    try:
                        self.vmail.send_encrypted_letter(
                            relationship_id=rel_id,
                            sender_vid=sender,
                            ciphertext_b64=ct,
                            deliver_at=lt.get("deliver_at"),
                            schedule_mode=lt.get("schedule_mode") or "immediate",
                            draft=False,
                        )
                    except Exception:
                        # Isolation / membership edge cases must not break snapshot.
                        pass
            except Exception:
                pass
            vmail_letters = [
                x.to_dict() for x in self.vmail.list_letters(relationship_id=rel_id, requester_vid=client.vid)
            ]
            archive_memories = self.memory_engine.query_entries(
                relationship_id=rel_id,
                requester_vid=client.vid,
            )
            collab_state = {
                "notes": self.collab.list_notes(relationship_id=rel_id, requester_vid=client.vid),
                "events": self.collab.list_calendar_events(relationship_id=rel_id, requester_vid=client.vid),
                "todos": self.collab.list_todos(relationship_id=rel_id, requester_vid=client.vid),
            }
            payment_state["reconciliation"] = self.payments.reconcile_ledger(
                relationship_id=rel_id, requester_vid=client.vid
            )

        snap["vmail_private_letters"] = vmail_letters
        snap["archive_memories"] = archive_memories
        snap["collab"] = collab_state
        snap["payments"] = payment_state
        snap["rtc"] = self._cmd_rtc_status()
        snap["book_templates"] = [
            {
                "id": tid,
                "name": cfg.get("name", tid),
                "tagline": cfg.get("tagline") or cfg.get("description") or cfg.get("style", ""),
            }
            for tid, cfg in BOOK_TEMPLATES.items()
        ]
        snap["runtime_info"] = {
            "version": VERSION,
            "code_name": CODE_NAME,
            "ipc_transport": "stdio-jsonrpc-2.0",
            "localhost_http_ui_server": False,
            "webview_used": False,
            "data_dir": str(self.data_dir),
            "migrated_from": self.migrated_from,
            "security_posture": SECURITY_POSTURE,
        }
        return snap

    def _cmd_send_file(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        path = Path(params["file_path"]).expanduser()
        if not path.is_file():
            raise RuntimeError(f"file_not_found:{path}")
        raw = path.read_bytes()
        mime, _ = mimetypes.guess_type(path.name)
        mime = mime or "application/octet-stream"
        kind = params.get("kind")
        if not kind:
            if mime.startswith("image/"):
                kind = "image"
            elif mime.startswith("video/"):
                kind = "video"
            elif mime.startswith("audio/"):
                kind = "voice"
            else:
                kind = "file"
        caption = params.get("caption", "")
        if len(raw) > 256 * 1024:
            return client.send_chunked_attachment(
                path.name, mime, raw, kind=kind, caption=caption
            )
        return client.send_attachment(path.name, mime, raw, kind=kind, caption=caption)

    def _cmd_download_attachment(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        msg_id = params["msg_id"]
        msgs = client.list_messages()
        target = next((m for m in msgs if m.get("msg_id") == msg_id), None)
        if not target or not target.get("attachment"):
            raise RuntimeError("attachment_not_found")
        att = target["attachment"]
        b = client.binding_status().get("binding")
        if not b:
            raise RuntimeError("not_bound")
        if att.get("chunked"):
            plaintext = client.fetch_and_decrypt_chunked_attachment(b["relationship_id"], att)
        else:
            plaintext = client.fetch_and_decrypt_attachment(b["relationship_id"], att)
        out_dir = Path(params.get("output_dir") or tempfile.mkdtemp(prefix="aurum-att-"))
        out_dir.mkdir(parents=True, exist_ok=True)
        safe_name = Path(att.get("filename") or f"{msg_id}.bin").name
        out_path = out_dir / safe_name
        out_path.write_bytes(plaintext)
        return {
            "msg_id": msg_id,
            "filename": safe_name,
            "mime_type": att.get("mime_type", "application/octet-stream"),
            "size_bytes": len(plaintext),
            "saved_path": str(out_path),
        }

    def _cmd_send_letter(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        title = params.get("title", "").strip()
        body = params.get("body", "").strip()
        if not body:
            raise RuntimeError("letter_body_required")
        deliver_at = params.get("deliver_at") or None
        stationery = params.get("stationery") or "ivory_parchment"
        if deliver_at:
            res = client.create_time_capsule(
                title=title or "未来书信",
                message=body,
                unlock_at=deliver_at,
            )
        else:
            res = client.send_letter(
                title=title or "私人书信",
                body=body,
                stationery=stationery,
            )
        b = self._ensure_relationship_engines()
        if b and self.vmail:
            ct = res.get("vmail_ciphertext_b64")
            if not ct:
                raise RuntimeError("vmail_ciphertext_missing_after_send_letter")
            self.vmail.send_encrypted_letter(
                relationship_id=b["relationship_id"],
                sender_vid=client.vid,
                ciphertext_b64=ct,
                deliver_at=deliver_at,
                schedule_mode="server_scheduled_delivery" if deliver_at else "immediate",
                draft=False,
            )
        # Never echo seal keys or raw Olm envelopes back to the Swift UI layer.
        safe = dict(res)
        safe.pop("vmail_seal", None)
        safe.pop("vmail_envelopes", None)
        return safe

    def _cmd_save_letter_draft(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.vmail:
            raise RuntimeError("not_bound")
        title = params.get("title", "草稿")
        body = params.get("body", "")
        from aurum_iv.crypto.primitives import canonical_json
        from aurum_iv.vmail_private.seal import seal_letter_payload

        letter_id = "draft_" + uuid.uuid4().hex[:12]
        ct, seal = seal_letter_payload(
            canonical_json({"title": title, "body": body, "draft": True, "letter_id": letter_id}),
            relationship_id=b["relationship_id"],
            letter_id=letter_id,
        )
        letter = self.vmail.send_encrypted_letter(
            relationship_id=b["relationship_id"],
            sender_vid=client.vid,
            ciphertext_b64=ct,
            draft=True,
        )
        out = letter.to_dict()
        # Draft seal stays on-device in IPC response only (vault already holds draft plaintext via UI).
        out["vmail_seal_present"] = True
        out["vmail_crypto"] = seal.get("alg")
        return out

    def _cmd_star_letter(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.vmail:
            raise RuntimeError("not_bound")
        return self.vmail.toggle_star(
            relationship_id=b["relationship_id"],
            letter_id=params["letter_id"],
            requester_vid=client.vid,
            starred=bool(params.get("starred", True)),
        ).to_dict()

    def _cmd_cancel_letter(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.vmail:
            raise RuntimeError("not_bound")
        return self.vmail.cancel_scheduled_letter(
            relationship_id=b["relationship_id"],
            letter_id=params["letter_id"],
            sender_vid=client.vid,
        ).to_dict()

    def _cmd_save_letter_to_memory(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        title = params.get("title", "珍藏书信")
        body = params.get("body", "")
        return self._cmd_publish_memory(
            {
                "title": title,
                "body": body,
                "kind": "private_letter",
                "memory_date": datetime.now(timezone.utc).date().isoformat(),
                "star": True,
            }
        )

    def _cmd_publish_memory(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        title = params.get("title", "").strip()
        body = params.get("body", "").strip()
        kind = params.get("kind", "story")
        memory_date = params.get("memory_date") or datetime.now(timezone.utc).date().isoformat()
        tags = params.get("tags") or []
        media_paths = params.get("media_paths") or []
        strip_exif = bool(params.get("strip_exif", True))

        legacy_res = client.add_memory(
            title=title or "私人回忆",
            story=body,
            memory_type=kind if kind in ("moment", "milestone", "story", "photo") else "story",
            memory_date=memory_date,
            star_in_constellation=bool(params.get("star", False)),
        )
        b = self._ensure_relationship_engines()
        if b and self.memory_engine:
            media_ids: List[str] = []
            for p_str in media_paths:
                p = Path(p_str).expanduser()
                if p.is_file():
                    mime, _ = mimetypes.guess_type(p.name)
                    m = self.memory_engine.store_media(
                        relationship_id=b["relationship_id"],
                        uploader_vid=client.vid,
                        filename=p.name,
                        mime_type=mime or "application/octet-stream",
                        data=p.read_bytes(),
                        strip_exif=strip_exif,
                    )
                    media_ids.append(m["media_id"])
            entry = self.memory_engine.create_entry(
                relationship_id=b["relationship_id"],
                author_vid=client.vid,
                kind=kind,
                title=title or "私人回忆",
                body=body,
                memory_date=memory_date,
                media_ids=media_ids,
                tags=tags,
                allow_book_export=bool(params.get("allow_book_export", True)),
            )
            return {"entry": entry, "legacy_memory": legacy_res}
        return {"legacy_memory": legacy_res}

    def _cmd_edit_memory(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.memory_engine:
            raise RuntimeError("not_bound")
        return self.memory_engine.edit_entry(
            relationship_id=b["relationship_id"],
            entry_id=params["entry_id"],
            editor_vid=client.vid,
            title=params.get("title"),
            body=params.get("body"),
            expected_version=int(params["expected_version"]),
        )

    def _cmd_memory_revisions(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.memory_engine:
            raise RuntimeError("not_bound")
        return {
            "revisions": self.memory_engine.list_revisions(
                relationship_id=b["relationship_id"],
                entry_id=params["entry_id"],
                requester_vid=client.vid,
            )
        }

    def _cmd_memory_restore(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.memory_engine:
            raise RuntimeError("not_bound")
        return self.memory_engine.restore_revision(
            relationship_id=b["relationship_id"],
            entry_id=params["entry_id"],
            editor_vid=client.vid,
            target_version=int(params["target_version"]),
        )

    def _cmd_memory_like(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.memory_engine:
            raise RuntimeError("not_bound")
        return self.memory_engine.toggle_like(
            relationship_id=b["relationship_id"],
            entry_id=params["entry_id"],
            actor_vid=client.vid,
            liked=bool(params.get("liked", True)),
        )

    def _cmd_memory_comment(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.memory_engine:
            raise RuntimeError("not_bound")
        return self.memory_engine.add_comment(
            relationship_id=b["relationship_id"],
            entry_id=params["entry_id"],
            author_vid=client.vid,
            body=params["body"],
            reply_to_comment_id=params.get("reply_to_comment_id"),
        )

    def _cmd_memory_star(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        if params.get("archive_entry_id"):
            b = self._ensure_relationship_engines()
            if b and self.memory_engine:
                return self.memory_engine.toggle_favorite(
                    relationship_id=b["relationship_id"],
                    entry_id=params["archive_entry_id"],
                    actor_vid=client.vid,
                    favorited=bool(params.get("starred", True)),
                )
        return client.toggle_constellation_star(params["memory_id"], bool(params.get("starred", True)))

    def _cmd_memory_delete(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.memory_engine:
            raise RuntimeError("not_bound")
        ok = self.memory_engine.delete_own_entry(
            relationship_id=b["relationship_id"],
            entry_id=params["entry_id"],
            actor_vid=client.vid,
        )
        return {"deleted": ok, "entry_id": params["entry_id"]}

    def _cmd_export_personal(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        bundle = {
            "exported_at_utc": datetime.now(timezone.utc).isoformat(),
            "data_sovereignty_note": "Personal data export is ALWAYS unrestricted and never gated by the 1-year commemorative book timer.",
            "identity": {
                "vid": client.vid,
                "display_name": client.display_name,
                "device_id": client.device_keys.device_id,
                "device_label": client.device_keys.device_label,
            },
            "binding": b,
            "messages": client.list_messages(),
            "letters": client.list_letters(),
            "memories": client.list_memories(),
            "archive_memories": (
                self.memory_engine.export_personal_archive(relationship_id=b["relationship_id"], requester_vid=client.vid)
                if (b and self.memory_engine)
                else {}
            ),
        }
        out_path = params.get("output_path")
        if out_path:
            # Personal export is user-chosen (NSSavePanel); still reject traversal / non-file targets.
            raw = Path(str(out_path)).expanduser()
            if ".." in raw.parts:
                raise ValueError("invalid output_path")
            p = raw.resolve()
            if p.exists() and not p.is_file():
                raise ValueError("output_path must be a file")
            if p.suffix.lower() not in {".json", ".txt", ".aurum-export"}:
                raise ValueError("output_path suffix not allowed")
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(json.dumps(bundle, ensure_ascii=False, indent=2), encoding="utf-8")
            return {"saved_path": str(p), "entry_count": len(bundle["memories"]) + len(bundle["messages"])}
        return bundle

    def _build_attestation_for_binding(self, b: Dict[str, Any]):
        return issue_binding_attestation(
            signing_key=self._book_signing_key,
            relationship_id=b["relationship_id"],
            vid_a=b.get("vid_a") or self._require_init().vid,
            vid_b=b.get("vid_b") or b["peer_vid"],
            bound_at_utc=b["bound_at"],
        )

    def _cmd_book_status(self, params: Dict[str, Any]) -> Dict[str, Any]:
        b = self._ensure_relationship_engines()
        if not b:
            return {
                "unlocked": False,
                "reason": "Establish a 1:1 unique binding to begin accumulating anniversary time. Personal data export is always unrestricted.",
                "templates": [
                    {
                        "id": tid,
                        "name": cfg.get("name", tid),
                        "tagline": cfg.get("tagline") or cfg.get("description") or cfg.get("style", ""),
                    }
                    for tid, cfg in BOOK_TEMPLATES.items()
                ],
            }
        att = self._build_attestation_for_binding(b)
        now_utc = params.get("trusted_now_iso") or datetime.now(timezone.utc).isoformat()
        ev = evaluate_anniversary_eligibility(
            attestation=att,
            signing_key=self._book_signing_key,
            trusted_now_utc=now_utc,
        )
        out = ev.to_dict()
        out["templates"] = [
            {
                "id": tid,
                "name": cfg.get("name", tid),
                "tagline": cfg.get("tagline") or cfg.get("description") or cfg.get("style", ""),
            }
            for tid, cfg in BOOK_TEMPLATES.items()
        ]
        return out

    def _cmd_book_generate(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.book_engine:
            raise RuntimeError("not_bound")
        att = self._build_attestation_for_binding(b)
        now_utc = params.get("trusted_now_iso") or datetime.now(timezone.utc).isoformat()
        draft = self.book_engine.generate_book(
            attestation=att,
            requester_vid=client.vid,
            trusted_now_utc=now_utc,
            title=params.get("title", "LIBER MEMORIAE — 第一周年纪念书"),
            subtitle=params.get("subtitle", "Among billions, one connection."),
            preface=params.get("preface", ""),
            template_id=params.get("template_id", "ivory_hardcover"),
            page_size=params.get("page_size", "A5"),
        )
        self._active_book_id = draft.book_id
        return draft.to_dict()

    def _cmd_book_update(self, params: Dict[str, Any]) -> Dict[str, Any]:
        if not self.book_engine:
            raise RuntimeError("book_engine_unavailable")
        book_id = params.get("book_id") or self._active_book_id
        if not book_id:
            raise RuntimeError("book_id_required")
        draft = self.book_engine.edit_draft(
            book_id=book_id,
            title=params.get("title"),
            preface=params.get("preface"),
            template_id=params.get("template_id"),
            dedication=params.get("dedication"),
            chapter_order=params.get("chapter_order"),
        )
        return draft.to_dict()

    def _cmd_book_export(self, params: Dict[str, Any]) -> Dict[str, Any]:
        if not self.book_engine or not self.book_exporter or not self.data_dir:
            raise RuntimeError("book_exporter_unavailable")
        book_id = params.get("book_id") or self._active_book_id
        if not book_id:
            raise RuntimeError("book_id_required")
        draft = self.book_engine.get_draft(book_id)
        out_dir = Path(params.get("output_dir") or (self.data_dir / "exports" / book_id)).expanduser()
        out_dir.mkdir(parents=True, exist_ok=True)
        res = self.book_exporter.export_print_package(
            draft,
            out_dir,
            page_size=params.get("page_size", "A5"),
            binding_type=params.get("binding_type", "hardcover"),
            acknowledge_unencrypted_export=bool(params.get("acknowledge_unencrypted_export", False)),
        )
        return res

    def _cmd_rtc_start(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.rtc:
            raise RuntimeError("not_bound")
        sess = self.rtc.start_call(
            relationship_id=b["relationship_id"],
            caller_vid=client.vid,
            caller_device_id=client.device_keys.device_id,
            callee_vid=b["peer_vid"],
            media_kind=params.get("media_kind", "video"),
            relay_mode=params.get("relay_mode", "p2p_or_turn"),
        )
        self._active_call_id = sess.call_id
        return sess.to_dict()

    def _cmd_rtc_toggle_mute(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        if not self.rtc or not self._active_call_id:
            raise RuntimeError("no_active_call")
        return self.rtc.toggle_mute(
            call_id=self._active_call_id, actor_vid=client.vid, muted=bool(params.get("muted", True))
        ).to_dict()

    def _cmd_rtc_toggle_camera(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        if not self.rtc or not self._active_call_id:
            raise RuntimeError("no_active_call")
        return self.rtc.switch_media_mode(
            call_id=self._active_call_id,
            actor_vid=client.vid,
            video_enabled=bool(params.get("video_enabled", True)),
        ).to_dict()

    def _cmd_rtc_toggle_screen_share(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        if not self.rtc or not self._active_call_id:
            raise RuntimeError("no_active_call")
        return self.rtc.set_screen_share(
            call_id=self._active_call_id, actor_vid=client.vid, active=bool(params.get("active", True))
        ).to_dict()

    def _cmd_rtc_recording(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        if not self.rtc or not self._active_call_id:
            raise RuntimeError("no_active_call")
        return self.rtc.set_recording_consent(
            call_id=self._active_call_id, actor_vid=client.vid, consent=bool(params.get("consent", True))
        ).to_dict()

    def _cmd_rtc_end(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        if not self.rtc or not self._active_call_id:
            return {"active": False}
        res = self.rtc.hangup_call(call_id=self._active_call_id, actor_vid=client.vid).to_dict()
        self._active_call_id = None
        return res

    def _cmd_rtc_status(self) -> Dict[str, Any]:
        if not self.rtc or not self._active_call_id or not self.client:
            return {"active": False}
        try:
            return self.rtc.get_session(call_id=self._active_call_id, actor_vid=self.client.vid).to_dict()
        except Exception:
            return {"active": False}

    def _cmd_collab_list(self) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.collab:
            return {"notes": [], "events": [], "todos": []}
        rel_id = b["relationship_id"]
        return {
            "notes": self.collab.list_notes(relationship_id=rel_id, requester_vid=client.vid),
            "events": self.collab.list_calendar_events(relationship_id=rel_id, requester_vid=client.vid),
            "todos": self.collab.list_todos(relationship_id=rel_id, requester_vid=client.vid),
        }

    def _cmd_collab_save_note(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.collab:
            raise RuntimeError("not_bound")
        if params.get("note_id"):
            return self.collab.update_note(
                relationship_id=b["relationship_id"],
                note_id=params["note_id"],
                editor_vid=client.vid,
                title=params.get("title", "共同笔记"),
                content=params.get("content", ""),
                expected_version=int(params["expected_version"]),
            )
        return self.collab.create_note(
            relationship_id=b["relationship_id"],
            author_vid=client.vid,
            title=params.get("title", "共同笔记"),
            content=params.get("content", ""),
        )

    def _cmd_collab_add_event(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.collab:
            raise RuntimeError("not_bound")
        return self.collab.add_calendar_event(
            relationship_id=b["relationship_id"],
            creator_vid=client.vid,
            title=params["title"],
            event_date=params["event_date"],
            notes=params.get("notes", ""),
        )

    def _cmd_collab_add_todo(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.collab:
            raise RuntimeError("not_bound")
        return self.collab.add_todo(
            relationship_id=b["relationship_id"],
            creator_vid=client.vid,
            title=params["title"],
            due_date=params.get("due_date"),
        )

    def _cmd_collab_toggle_todo(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.collab:
            raise RuntimeError("not_bound")
        return self.collab.complete_todo(
            relationship_id=b["relationship_id"],
            todo_id=params["todo_id"],
            actor_vid=client.vid,
            completed=bool(params.get("completed", True)),
        )

    def _cmd_collab_location(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.collab:
            raise RuntimeError("not_bound")
        if params.get("stop") and params.get("share_id"):
            ok = self.collab.stop_temporary_location(
                relationship_id=b["relationship_id"],
                share_id=params["share_id"],
                actor_vid=client.vid,
            )
            return {"stopped": ok}
        return self.collab.start_temporary_location(
            relationship_id=b["relationship_id"],
            sharer_vid=client.vid,
            ttl_minutes=int(params.get("ttl_minutes", 15)),
            explicit_consent=bool(params.get("explicit_consent", False)),
        )

    def _cmd_payments_summary(self) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        banner = PaymentReadinessEngine.status_banner()
        if not b or not self.payments:
            return {"banner": banner, "reconciliation": {"currency": "CNY", "entry_count": 0, "balances": {}}}
        return {
            "banner": banner,
            "reconciliation": self.payments.reconcile_ledger(
                relationship_id=b["relationship_id"], requester_vid=client.vid
            ),
        }

    def _cmd_payments_create(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b or not self.payments:
            raise RuntimeError("not_bound")
        if bool(params.get("live_mode_requested", False)):
            raise RuntimeError(
                "Real-money transactions are strictly disabled until Stage 2 licensed PSP approval "
                "(payment_mode=SIMULATED_TEST_ONLY)"
            )
        # UI sends amount_minor (int fen); PaymentReadinessEngine expects decimal amount string.
        if "amount" in params and params.get("amount") not in (None, ""):
            amount_str = str(params["amount"])
        else:
            minor = int(params.get("amount_minor") or 0)
            amount_str = f"{minor / 100.0:.2f}"
        rec = self.payments.create_simulated_transaction(
            relationship_id=b["relationship_id"],
            sender_vid=client.vid,
            recipient_vid=b["peer_vid"],
            kind=params.get("kind", "red_packet"),
            amount=amount_str,
            currency=params.get("currency", "CNY"),
            blessing=params.get("blessing", ""),
            idempotency_key=params["idempotency_key"],
            live_mode_requested=False,
        )
        return rec.to_dict()

    def _cmd_payments_licensed_checkout(self, params: Dict[str, Any]) -> Dict[str, Any]:
        from aurum_iv.payments import PaymentComplianceError, create_licensed_checkout

        client = self._require_init()
        b = self._ensure_relationship_engines()
        if not b:
            raise RuntimeError("not_bound")
        if "amount" in params and params.get("amount") not in (None, ""):
            amount_str = str(params["amount"])
        else:
            minor = int(params.get("amount_minor") or 0)
            amount_str = f"{minor / 100.0:.2f}"
        try:
            return create_licensed_checkout(
                relationship_id=b["relationship_id"],
                sender_vid=client.vid,
                recipient_vid=b["peer_vid"],
                kind=params.get("kind", "red_packet"),
                amount=amount_str,
                currency=params.get("currency", "CNY"),
                idempotency_key=params["idempotency_key"],
            )
        except PaymentComplianceError as exc:
            raise RuntimeError(str(exc)) from exc

    def _cmd_backup_export(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        bp = params["backup_passphrase"]
        raw = client.export_backup(bp, scrypt_n=2**14)
        out_path = Path(params["output_path"]).expanduser()
        if ".." in out_path.parts:
            raise ValueError("invalid output_path")
        out_path = out_path.resolve()
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_bytes(raw)
        return {"saved_path": str(out_path), "size_bytes": len(raw)}

    def _cmd_backup_restore(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        bp = params.get("backup_passphrase") or ""
        if len(bp) < 8:
            raise RuntimeError("backup_passphrase_too_short")
        raw: bytes
        if params.get("backup_b64"):
            import base64

            raw = base64.b64decode(params["backup_b64"])
        else:
            path = params.get("input_path") or params.get("backup_path")
            if not path:
                raise RuntimeError("backup_input_required")
            p = Path(str(path)).expanduser()
            if ".." in p.parts:
                raise ValueError("invalid input_path")
            raw = p.resolve().read_bytes()
            # ZP envelope JSON → reject on Hybrid (different cipher envelope).
            try:
                obj = json.loads(raw.decode("utf-8"))
                if isinstance(obj, dict) and obj.get("format") == "AURUM_BACKUP_V1":
                    raise RuntimeError("zero_python_backup_requires_zero_python_mode")
            except (UnicodeDecodeError, json.JSONDecodeError):
                pass
        from aurum_iv.crypto.local_vault import import_encrypted_backup

        snapshot = import_encrypted_backup(bp, raw)
        counts = client.store.import_snapshot(snapshot)
        return {"restored": True, **counts}

    def _cmd_capsule_create(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        title = (params.get("title") or "时间胶囊").strip()
        message = (params.get("message") or "").strip()
        unlock_at = params.get("unlock_at")
        if not message:
            raise RuntimeError("capsule_message_required")
        if not unlock_at:
            raise RuntimeError("capsule_unlock_at_required")
        return client.create_time_capsule(title=title, message=message, unlock_at=str(unlock_at))

    def _cmd_capsule_list(self, params: Dict[str, Any]) -> Dict[str, Any]:
        client = self._require_init()
        items = client.list_time_capsules(params.get("relationship_id"))
        return {"capsules": items, "count": len(items)}

    def _cmd_diagnostics(self) -> Dict[str, Any]:
        client = self._require_init()
        snap = client.client_snapshot()
        return {
            "version": VERSION,
            "code_name": CODE_NAME,
            "ipc_transport": "stdio-jsonrpc-2.0",
            "localhost_http_ui_server": False,
            "webview_used": False,
            "data_dir": str(self.data_dir),
            "migrated_from": self.migrated_from,
            "security_posture": SECURITY_POSTURE,
            "sdk_status": snap.get("sdk_status"),
            "olm_available": snap.get("olm_available", True),
            "pid": os.getpid(),
        }


def serve_stdio() -> int:
    server = NativeCoreIPCServer()
    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        req_id: Any = None
        try:
            req = json.loads(line)
            req_id = req.get("id")
            method = req.get("method", "")
            params = req.get("params") or {}
            result = server.handle(method, params)
            resp = {"jsonrpc": "2.0", "id": req_id, "result": result}
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()
            if method == "shutdown":
                break
        except Exception as exc:
            resp = {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32000, "message": str(exc), "type": type(exc).__name__},
            }
            sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            sys.stdout.flush()
    return 0


if __name__ == "__main__":
    raise SystemExit(serve_stdio())
