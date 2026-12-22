"""AURUM IV Core Device Client — Identity, 1:1 Unique Binding, E2E Double Ratchet, and Romantica Spaces."""
from __future__ import annotations

import hashlib
import json
import math
import time
import urllib.parse
import uuid
import os
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

from .. import APP_ID, APP_NAME, PROTOCOL_VERSION, PROTOCOL_VERSION_OLM, SECURITY_POSTURE, TAGLINE_EN, TAGLINE_ZH, VERSION
from ..crypto import (
    CryptoError,
    CryptoVerificationError,
    DeviceKeyMaterial,
    DoubleRatchetSession,
    OlmRatchetSession,
    ProtocolDowngradeError,
    ProtocolNegotiationError,
    ReplayDetectedError,
    TamperDetectedError,
    b64d,
    b64e,
    canonical_json,
    compute_safety_number,
    create_inbound_olm_session,
    create_outbound_olm_session,
    decrypt_attachment,
    ed25519_generate,
    ed25519_sign,
    encrypt_attachment,
    encrypt_attachment_chunked,
    ChunkedAttachmentAssembler,
    export_encrypted_backup,
    import_encrypted_backup,
    resolve_session_crypto_policy,
    safety_number_svg,
    try_create_bridge,
    utc_now,
    verify_peer_bundle,
    vid_from_ed25519_pub,
    x3dh_initiate,
    x3dh_respond,
)
from ..crypto.protocol_policy import assert_inbound_protocol_allowed, assert_outbound_protocol_allowed
from ..sdk_bridge import AURUM_THEMES, VeltrixBridgeContext
from .storage import EncryptedClientStore
from .transport import RelayClientError, RelayHTTPClient

DEFAULT_QUIET_PREFS = {
    "read_receipts_enabled": False,
    "presence_opt_in": False,
    "quiet_mode": True,
    "quiet_hours": {"enabled": False, "start": "22:00", "end": "08:00"},
    "theme": "cosmos",
    "mode": "dark",
    "reduced_motion": False,
    "high_contrast": False,
}

STATIONERY_STYLES = ("ivory_parchment", "obsidian_ink", "gilded_folio", "midnight_vellum")


class AurumClient:
    """Full end-to-end encrypted device client for AURUM IV."""

    def __init__(
        self,
        data_dir: Path,
        relay_url: str,
        passphrase: str,
        *,
        display_name: str = "Traveler",
        device_label: str = "macOS Device",
        scrypt_n: int = 2**15,
        auto_register: bool = True,
        account_seed: Optional[Tuple[bytes, bytes]] = None,
        tls_ca_file: Optional[Path] = None,
        insecure_tls: bool = False,
        transport_retries: int = 4,
        prefer_olm: Optional[bool] = None,
        allow_legacy: Optional[bool] = None,
        require_olm: Optional[bool] = None,
        transport: Optional[Any] = None,
        require_existing_identity: bool = False,
    ):
        self.data_dir = Path(data_dir).resolve()
        self.sdk = VeltrixBridgeContext(self.data_dir)
        self.sdk.perms.require("vault.use")
        self.store = EncryptedClientStore(
            self.data_dir / "aurum_client.sqlite3",
            passphrase,
            scrypt_n=scrypt_n,
        )
        self.relay = transport if transport is not None else RelayHTTPClient(
            relay_url,
            ca_file=Path(tls_ca_file) if tls_ca_file else None,
            insecure_tls=insecure_tls,
            max_retries=transport_retries,
        )
        self.relay_url = relay_url
        # Aeternum: Olm is default for new sessions when crypto-core exists.
        # No silent legacy downgrade — see resolve_session_crypto_policy.
        self.crypto_policy = resolve_session_crypto_policy(
            prefer_olm=prefer_olm,
            allow_legacy=allow_legacy,
            require_olm=require_olm,
        )
        self.prefer_olm = self.crypto_policy.prefer_olm
        self.allow_legacy = self.crypto_policy.allow_legacy
        self.require_olm = self.crypto_policy.require_olm
        self._olm_bridge = None
        self._olm_account_pickle: Optional[str] = None
        self._olm_curve25519_b64: Optional[str] = None
        self._olm_ed25519_b64: Optional[str] = None
        if require_existing_identity:
            # The ordinary first-run path regenerates missing keys. Never do that on reopen.
            account = self.store.get_kv("identity", "account")
            device = self.store.get_kv("identity", "device_keys")
            olm = self.store.get_kv("identity", "olm_account") or {}
            if not (account and device and olm.get("account_pickle") and olm.get("pickle_key_b64")):
                raise RuntimeError("Incomplete hybrid identity. Restore the original device database.")
        self._load_or_create_identity(display_name=display_name, device_label=device_label, account_seed=account_seed)
        self._init_olm_account()
        if auto_register:
            self.register_on_relay()

    # ------------------------------------------------------------------
    # Identity & Device Key Management
    # ------------------------------------------------------------------

    def _load_or_create_identity(
        self,
        *,
        display_name: str,
        device_label: str,
        account_seed: Optional[Tuple[bytes, bytes]] = None,
    ) -> None:
        ident = self.store.get_kv("identity", "account")
        dev = self.store.get_kv("identity", "device_keys")
        if ident and dev:
            self.vid: str = ident["vid"]
            self.display_name: str = ident["display_name"]
            self.account_priv: bytes = b64d(ident["account_priv_b64"])
            self.account_pub: bytes = b64d(ident["account_pub_b64"])
            self.device_keys = DeviceKeyMaterial.from_dict(dev)
            return

        if account_seed is not None:
            acc_priv, acc_pub = account_seed
        else:
            acc_priv, acc_pub = ed25519_generate()
        self.vid = vid_from_ed25519_pub(acc_pub)
        self.display_name = display_name.strip()[:64] or self.vid[-8:]
        self.account_priv = acc_priv
        self.account_pub = acc_pub
        device_id = "dev_" + uuid.uuid4().hex[:14]
        self.device_keys = DeviceKeyMaterial.generate(
            vid=self.vid,
            account_priv_raw=acc_priv,
            account_pub_raw=acc_pub,
            device_id=device_id,
            device_label=device_label,
            opk_count=20,
        )
        self._persist_identity()

    def _persist_identity(self) -> None:
        self.store.set_kv(
            "identity",
            "account",
            {
                "vid": self.vid,
                "display_name": self.display_name,
                "account_priv_b64": b64e(self.account_priv),
                "account_pub_b64": b64e(self.account_pub),
            },
        )
        self.store.set_kv("identity", "device_keys", self.device_keys.to_dict())

    def _auth_tuple(self) -> Tuple[str, str, bytes]:
        return (self.vid, self.device_keys.device_id, b64d(self.device_keys.device_sig_priv_b64))

    def _init_olm_account(self) -> None:
        """Load or create a local Olm account when crypto-core is available."""
        stored = self.store.get_kv("identity", "olm_account")
        bridge = try_create_bridge()
        if bridge is None:
            self._olm_bridge = None
            return
        # Reuse caller's pickle key if we already have one sealed in the store.
        if stored and stored.get("pickle_key_b64"):
            import base64

            bridge.close()
            from ..crypto.vodozemac_bridge import VodozemacBridge

            bridge = VodozemacBridge(pickle_key=base64.b64decode(stored["pickle_key_b64"]))
            self._olm_bridge = bridge
            self._olm_account_pickle = stored["account_pickle"]
            self._olm_curve25519_b64 = stored["curve25519_b64"]
            self._olm_ed25519_b64 = stored["ed25519_b64"]
            return
        created = bridge.account_create(20)
        self._olm_bridge = bridge
        self._olm_account_pickle = created["account_pickle"]
        self._olm_curve25519_b64 = created["identity"]["curve25519_b64"]
        self._olm_ed25519_b64 = created["identity"]["ed25519_b64"]
        self.store.set_kv(
            "identity",
            "olm_account",
            {
                "account_pickle": self._olm_account_pickle,
                "curve25519_b64": self._olm_curve25519_b64,
                "ed25519_b64": self._olm_ed25519_b64,
                "pickle_key_b64": bridge.pickle_key_b64,
                "unpublished_otks": created.get("one_time_keys") or {},
            },
        )

    def _olm_registration_block(self) -> Optional[Dict[str, Any]]:
        if not self._olm_bridge or not self._olm_curve25519_b64:
            return None
        stored = self.store.get_kv("identity", "olm_account") or {}
        otks = stored.get("unpublished_otks") or {}
        if not otks:
            # Replenish so peers can start Olm sessions.
            res = self._olm_bridge.call("account_replenish_otk", account_pickle=self._olm_account_pickle, otk_count=20)
            self._olm_account_pickle = res["account_pickle"]
            otks = res.get("one_time_keys") or {}
            stored["account_pickle"] = self._olm_account_pickle
            stored["unpublished_otks"] = otks
            self.store.set_kv("identity", "olm_account", stored)
        return {
            "curve25519_b64": self._olm_curve25519_b64,
            "ed25519_b64": self._olm_ed25519_b64,
            "one_time_keys": otks,
        }

    def _persist_olm_account(self, account_pickle: str, *, clear_otks: bool = False) -> None:
        stored = self.store.get_kv("identity", "olm_account") or {}
        stored["account_pickle"] = account_pickle
        self._olm_account_pickle = account_pickle
        if clear_otks:
            stored["unpublished_otks"] = {}
        self.store.set_kv("identity", "olm_account", stored)

    def register_on_relay(self) -> Dict[str, Any]:
        self.sdk.perms.require("aurum.network")
        payload = self.device_keys.public_registration_payload()
        payload["display_name"] = self.display_name
        # Publish Olm identity/OTKs only when this device prefers the Aurelia Olm path,
        # so legacy regression clients do not burn peer Olm one-time keys on fetch.
        if self.prefer_olm:
            olm_block = self._olm_registration_block()
            if olm_block:
                payload["olm"] = olm_block
                self._persist_olm_account(self._olm_account_pickle or "", clear_otks=True)
        return self.relay.request_json("POST", "/v1/devices/register", payload=payload)

    def list_devices(self) -> List[Dict[str, Any]]:
        self.sdk.perms.require("aurum.network")
        res = self.relay.request_json("GET", "/v1/devices", auth=self._auth_tuple())
        return res.get("devices", [])

    def revoke_device(self, target_device_id: str) -> Dict[str, Any]:
        self.sdk.perms.require("aurum.crypto")
        ts = str(int(time.time()))
        msg = canonical_json(
            {
                "protocol": PROTOCOL_VERSION,
                "kind": "revoke_device",
                "vid": self.vid,
                "target_device_id": target_device_id,
                "timestamp": ts,
            }
        )
        sig = ed25519_sign(self.account_priv, msg)
        return self.relay.request_json(
            "POST",
            "/v1/devices/revoke",
            payload={
                "target_device_id": target_device_id,
                "timestamp": ts,
                "account_sig": b64e(sig),
            },
            auth=self._auth_tuple(),
        )

    def replenish_prekeys(self, count: int = 10) -> Dict[str, Any]:
        new_opks = self.device_keys.generate_more_opks(count)
        self._persist_identity()
        return self.relay.request_json(
            "POST",
            "/v1/prekeys/upload",
            payload={"opks": new_opks},
            auth=self._auth_tuple(),
        )

    def rotate_signed_prekey(self) -> Dict[str, Any]:
        spk = self.device_keys.rotate_signed_prekey()
        self._persist_identity()
        return self.relay.request_json("POST", "/v1/prekeys/upload", payload=spk, auth=self._auth_tuple())

    # ------------------------------------------------------------------
    # Unique 1:1 Binding Protocol
    # ------------------------------------------------------------------

    def binding_status(self) -> Dict[str, Any]:
        self.sdk.perms.require("aurum.bind")
        st = self.relay.request_json("GET", "/v1/bindings/status", auth=self._auth_tuple())
        if st.get("bound") and st.get("binding"):
            b = st["binding"]
            rel_id = b["relationship_id"]
            self.store.upsert_relationship(
                rel_id,
                "active",
                {
                    "peer_vid": b["peer_vid"],
                    "peer_display_name": b.get("peer_display_name", ""),
                    "peer_account_pub": b["peer_account_pub"],
                    "bound_at": b["bound_at"],
                    "peer_devices": b.get("peer_devices", []),
                },
            )
            self._check_peer_key_changes(rel_id, b)
        return st

    def _active_binding_required(self) -> Dict[str, Any]:
        st = self.binding_status()
        if not st.get("bound") or not st.get("binding"):
            raise RuntimeError("No active unique binding established")
        return st["binding"]

    def create_invite(self, ttl_hours: int = 24) -> Dict[str, Any]:
        self.sdk.perms.require("aurum.bind")
        inv = self.relay.request_json("POST", "/v1/bindings/invite", payload={"ttl_hours": ttl_hours}, auth=self._auth_tuple())
        inv["qr_svg"] = safety_number_svg(inv["invite_link"], accent_hex="#C9A86A", bg_hex="#0B0B0D")
        return inv

    def accept_invite(self, invite_code: str, invite_token: str) -> Dict[str, Any]:
        self.sdk.perms.require("aurum.bind")
        return self.relay.request_json(
            "POST",
            "/v1/bindings/accept",
            payload={"invite_code": invite_code, "invite_token": invite_token},
            auth=self._auth_tuple(),
        )

    def confirm_invite(self, invite_id: str, expected_invitee_vid: Optional[str] = None) -> Dict[str, Any]:
        self.sdk.perms.require("aurum.bind")
        res = self.relay.request_json(
            "POST",
            "/v1/bindings/confirm",
            payload={"invite_id": invite_id, "expected_invitee_vid": expected_invitee_vid},
            auth=self._auth_tuple(),
        )
        # Refresh local relationship state immediately
        self.binding_status()
        return res

    def unbind(self) -> Dict[str, Any]:
        self.sdk.perms.require("aurum.bind")
        res = self.relay.request_json("POST", "/v1/bindings/unbind", payload={}, auth=self._auth_tuple())
        rel_id = res["relationship_id"]
        self.store.mark_relationship_unbound(rel_id, self.vid)
        self.store.add_security_alert(
            f"unbind:{rel_id}",
            {
                "type": "relationship_unbound",
                "relationship_id": rel_id,
                "message": "Unique binding ended. Future relay & shared space access revoked immediately.",
            },
        )
        return res

    # ------------------------------------------------------------------
    # Safety Number, Key Pinning & Device-Change Alerts
    # ------------------------------------------------------------------

    def _check_peer_key_changes(self, relationship_id: str, binding: Dict[str, Any]) -> None:
        pinned = self.store.get_kv("pinned_keys", relationship_id)
        current_devices = {d["device_id"]: d["device_dh_pub"] for d in binding.get("peer_devices", [])}
        if not pinned:
            self.store.set_kv(
                "pinned_keys",
                relationship_id,
                {
                    "peer_vid": binding["peer_vid"],
                    "peer_account_pub": binding["peer_account_pub"],
                    "peer_devices": current_devices,
                    "verified": False,
                    "pinned_at": utc_now(),
                },
            )
            return

        changed = False
        reasons = []
        if pinned.get("peer_account_pub") != binding["peer_account_pub"]:
            changed = True
            reasons.append("Peer account Ed25519 identity key changed")
        old_devs = pinned.get("peer_devices", {})
        for did, pub in current_devices.items():
            if did not in old_devs:
                changed = True
                reasons.append(f"New peer device authorized: {did}")
            elif old_devs[did] != pub:
                changed = True
                reasons.append(f"Peer device {did} identity DH key changed (possible MITM)")
        for did in old_devs:
            if did not in current_devices:
                changed = True
                reasons.append(f"Peer device revoked or removed: {did}")

        if changed:
            pinned["peer_devices"] = current_devices
            pinned["peer_account_pub"] = binding["peer_account_pub"]
            pinned["verified"] = False
            pinned["changed_at"] = utc_now()
            self.store.set_kv("pinned_keys", relationship_id, pinned)
            self.store.add_security_alert(
                f"keychange:{relationship_id}:{uuid.uuid4().hex[:8]}",
                {
                    "type": "peer_key_or_device_changed",
                    "relationship_id": relationship_id,
                    "reasons": reasons,
                    "message": "Peer identity or device configuration changed. Re-verify Safety Number.",
                },
            )

    def safety_number(self, peer_device_id: Optional[str] = None) -> Dict[str, Any]:
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        peer_devs = b.get("peer_devices") or []
        if not peer_devs:
            raise RuntimeError("Peer has no active devices")
        target = None
        if peer_device_id:
            for d in peer_devs:
                if d["device_id"] == peer_device_id:
                    target = d
                    break
        if target is None:
            target = peer_devs[0]

        sn = compute_safety_number(
            self.vid,
            self.account_pub,
            b64d(self.device_keys.device_dh_pub_b64),
            b["peer_vid"],
            b64d(b["peer_account_pub"]),
            b64d(target["device_dh_pub"]),
        )
        pinned = self.store.get_kv("pinned_keys", rel_id) or {}
        sn["verified"] = bool(pinned.get("verified", False))
        sn["peer_device_id"] = target["device_id"]
        sn["relationship_id"] = rel_id
        sn["qr_svg"] = safety_number_svg(sn["raw"], accent_hex="#C9A86A", bg_hex="#0B0B0D")
        return sn

    def mark_safety_verified(self) -> Dict[str, Any]:
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        pinned = self.store.get_kv("pinned_keys", rel_id) or {}
        pinned["verified"] = True
        pinned["verified_at"] = utc_now()
        self.store.set_kv("pinned_keys", rel_id, pinned)
        return self.safety_number()

    # ------------------------------------------------------------------
    # Double Ratchet Session & Encrypted Transport Core
    # ------------------------------------------------------------------

    def _peer_offers_olm(self, peer_bundle: Dict[str, Any]) -> bool:
        olm = peer_bundle.get("olm") or {}
        return bool(olm.get("curve25519_b64") and (olm.get("otk") or {}).get("key_pub_b64"))

    def _get_or_init_session_for_peer_device(
        self,
        *,
        relationship_id: str,
        peer_vid: str,
        peer_account_pub_b64: str,
        peer_bundle: Dict[str, Any],
    ) -> Tuple[Any, Optional[Dict[str, Any]]]:
        peer_dev_id = peer_bundle["device_id"]
        existing = self.store.load_ratchet(relationship_id, peer_dev_id)
        if existing is not None:
            backend = existing.get("backend") or "legacy"
            assert_outbound_protocol_allowed(
                self.crypto_policy,
                existing_backend=backend,
                peer_offers_olm=self._peer_offers_olm(peer_bundle),
            )
            if backend == "olm":
                if self._olm_bridge is None:
                    raise ProtocolNegotiationError("Olm session exists but crypto-core bridge is not running")
                return OlmRatchetSession.from_dict(existing, self._olm_bridge), None
            return DoubleRatchetSession.from_dict(existing), None

        chosen = assert_outbound_protocol_allowed(
            self.crypto_policy,
            existing_backend=None,
            peer_offers_olm=self._peer_offers_olm(peer_bundle),
        )
        if chosen == "olm":
            if not self._olm_bridge or not self._olm_account_pickle or not self._olm_curve25519_b64:
                raise ProtocolNegotiationError("Olm selected but local crypto-core session is not ready")
            olm = peer_bundle["olm"]
            session, acct = create_outbound_olm_session(
                self._olm_bridge,
                account_pickle=self._olm_account_pickle or "",
                their_curve25519_b64=olm["curve25519_b64"],
                their_otk_b64=olm["otk"]["key_pub_b64"],
                relationship_id=relationship_id,
                local_vid=self.vid,
                local_device_id=self.device_keys.device_id,
                local_curve25519_b64=self._olm_curve25519_b64 or "",
                peer_vid=peer_vid,
                peer_device_id=peer_dev_id,
            )
            self._persist_olm_account(acct)
            return session, None

        # Explicit legacy path only (allow_legacy / migration harness)
        verify_peer_bundle(peer_vid, peer_account_pub_b64, peer_bundle)
        sk, x3dh_hdr = x3dh_initiate(
            self.device_keys,
            peer_bundle,
            expected_peer_account_pub_b64=peer_account_pub_b64,
        )
        session = DoubleRatchetSession.init_alice(
            shared_secret=sk,
            bob_ratchet_pub=b64d(peer_bundle["spk_pub"]),
            relationship_id=relationship_id,
            local_vid=self.vid,
            local_device_id=self.device_keys.device_id,
            peer_vid=peer_vid,
            peer_device_id=peer_dev_id,
        )
        return session, x3dh_hdr

    def _send_encrypted_payload(self, app_payload: Dict[str, Any], *, msg_id: Optional[str] = None) -> Tuple[str, str, List[Dict[str, Any]]]:
        """Encrypt app_payload with Olm (preferred) or legacy Double Ratchet and relay to peer devices."""
        self.sdk.perms.require("aurum.crypto")
        self.sdk.perms.require("aurum.network")
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        peer_vid = b["peer_vid"]
        peer_account_pub = b["peer_account_pub"]

        peer_devices = b.get("peer_devices") or []
        if not peer_devices:
            raise RuntimeError("Peer has no active devices to receive encrypted payload")

        need_bundles = any(self.store.load_ratchet(rel_id, d["device_id"]) is None for d in peer_devices)
        bundles_by_dev: Dict[str, Dict[str, Any]] = {}
        if need_bundles:
            pk_resp = self.relay.request_json(
                "GET",
                f"/v1/prekeys/{urllib.parse.quote(peer_vid, safe='')}",
                auth=self._auth_tuple(),
            )
            for bndl in pk_resp.get("bundles", []):
                bundles_by_dev[bndl["device_id"]] = bndl

        mid = msg_id or ("msg_" + uuid.uuid4().hex[:16])
        plaintext = canonical_json(app_payload)
        sent_envelopes = []

        for d in peer_devices:
            dev_id = d["device_id"]
            existing = self.store.load_ratchet(rel_id, dev_id)
            x3dh_hdr = None
            if existing is not None:
                if existing.get("backend") == "olm":
                    if self._olm_bridge is None:
                        raise ProtocolNegotiationError("Olm session exists but crypto-core bridge is not running")
                    session: Any = OlmRatchetSession.from_dict(existing, self._olm_bridge)
                else:
                    session = DoubleRatchetSession.from_dict(existing)
            else:
                bndl = bundles_by_dev.get(dev_id)
                if not bndl:
                    continue
                session, x3dh_hdr = self._get_or_init_session_for_peer_device(
                    relationship_id=rel_id,
                    peer_vid=peer_vid,
                    peer_account_pub_b64=peer_account_pub,
                    peer_bundle=bndl,
                )

            if isinstance(session, OlmRatchetSession):
                env = session.encrypt(plaintext, msg_id=mid)
            else:
                env = session.encrypt(plaintext, msg_id=mid, x3dh_init=x3dh_hdr)
            self.relay.request_json("POST", "/v1/relay/send", payload=env, auth=self._auth_tuple())
            self.store.save_ratchet(rel_id, dev_id, session.to_dict())
            sent_envelopes.append(env)

        return rel_id, mid, sent_envelopes

    # ------------------------------------------------------------------
    # Native E2E Communication (R2 & R3)
    # ------------------------------------------------------------------

    def send_text(self, text: str, *, reply_to: Optional[str] = None) -> Dict[str, Any]:
        clean = (text or "").strip()
        if not clean:
            raise ValueError("Message text cannot be empty")
        now = utc_now()
        rel_cur = self._current_rel_id()
        quote_preview = None
        if reply_to and rel_cur:
            orig = self.store.get_message(rel_cur, reply_to)
            if orig:
                quote_preview = (orig.get("text") or orig.get("caption") or (orig.get("attachment") or {}).get("filename") or "")[:120]
        payload = {
            "kind": "text",
            "text": clean,
            "reply_to": reply_to,
            "quote_preview": quote_preview,
            "sender_vid": self.vid,
            "sender_name": self.display_name,
            "sent_at": now,
        }
        rel_id, mid, _ = self._send_encrypted_payload(payload)
        self.store.save_message(
            msg_id=mid,
            relationship_id=rel_id,
            direction="out",
            created_at=now,
            delivery_status="delivered_to_relay",
            payload=payload,
        )
        return {"msg_id": mid, "relationship_id": rel_id, "delivery_status": "delivered_to_relay", **payload}

    RECALL_BOUNDARY_NOTE = (
        "Recall requests cooperative removal on both clients; it cannot delete copies, "
        "exports, or screenshots the recipient has already saved."
    )

    def edit_message(self, msg_id: str, new_text: str) -> Dict[str, Any]:
        clean = (new_text or "").strip()
        if not clean:
            raise ValueError("Edited message text cannot be empty")
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        orig = self.store.get_message(rel_id, msg_id)
        if not orig or orig.get("sender_vid") != self.vid:
            raise ValueError("Only your own sent message can be edited")
        if orig.get("recalled"):
            raise ValueError("Recalled message cannot be edited")
        now = utc_now()
        payload = {
            "kind": "message_edit",
            "target_msg_id": msg_id,
            "new_text": clean,
            "edited_at": now,
            "sender_vid": self.vid,
        }
        self._send_encrypted_payload(payload)
        history = list(orig.get("edit_history") or [])
        history.append({"text": orig.get("text", ""), "replaced_at": now})
        updated = self.store.mutate_message_payload(
            rel_id, msg_id, {"text": clean, "edited_at": now, "edit_history": history}
        )
        return updated or {"msg_id": msg_id, "text": clean, "edited_at": now}

    def recall_message(self, msg_id: str) -> Dict[str, Any]:
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        orig = self.store.get_message(rel_id, msg_id)
        if not orig or orig.get("sender_vid") != self.vid:
            raise ValueError("Only your own sent message can be recalled")
        now = utc_now()
        payload = {
            "kind": "message_recall",
            "target_msg_id": msg_id,
            "recalled_at": now,
            "sender_vid": self.vid,
            "recall_boundary_note": self.RECALL_BOUNDARY_NOTE,
        }
        self._send_encrypted_payload(payload)
        updated = self.store.mutate_message_payload(
            rel_id,
            msg_id,
            {
                "text": "",
                "caption": "",
                "recalled": True,
                "recalled_at": now,
                "recall_boundary_note": self.RECALL_BOUNDARY_NOTE,
            },
        )
        return updated or {"msg_id": msg_id, "recalled": True, "recall_boundary_note": self.RECALL_BOUNDARY_NOTE}

    def favorite_message(self, msg_id: str, favorited: bool = True) -> Dict[str, Any]:
        rel_id = self._current_rel_id()
        if not rel_id:
            raise RuntimeError("No active relationship")
        updated = self.store.mutate_message_payload(rel_id, msg_id, {"favorited": bool(favorited)})
        if updated is None:
            raise ValueError("Message not found")
        return updated

    def react_message(self, msg_id: str, emoji: str) -> Dict[str, Any]:
        em = (emoji or "").strip()[:12]
        if not em:
            raise ValueError("Reaction emoji required")
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        orig = self.store.get_message(rel_id, msg_id)
        if orig is None:
            raise ValueError("Message not found")
        now = utc_now()
        self._send_encrypted_payload(
            {"kind": "message_react", "target_msg_id": msg_id, "emoji": em, "actor_vid": self.vid, "at": now}
        )
        reactions = dict(orig.get("reactions") or {})
        reactions[self.vid] = em
        updated = self.store.mutate_message_payload(rel_id, msg_id, {"reactions": reactions})
        return updated or {"msg_id": msg_id, "reactions": reactions}

    def delete_local_message(self, msg_id: str) -> bool:
        """Delete a message locally on this device only (honestly does not delete peer's copy)."""
        rel_id = self._current_rel_id()
        if not rel_id:
            return False
        return self.store.delete_local_message(rel_id, msg_id)

    def send_attachment(
        self,
        data: bytes,
        *,
        filename: str,
        mime_type: str,
        kind: str = "file",
        caption: str = "",
        reply_to: Optional[str] = None,
    ) -> Dict[str, Any]:
        if kind not in ("image", "video", "voice", "file", "handwriting"):
            raise ValueError(f"Unsupported attachment kind: {kind}")
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        att_id = "att_" + uuid.uuid4().hex[:16]

        ciphertext, descriptor = encrypt_attachment(
            data,
            relationship_id=rel_id,
            attachment_id=att_id,
            filename=filename,
            mime_type=mime_type,
            kind=kind,
        )
        # Upload opaque ciphertext blob to zero-knowledge relay & cache encrypted locally in V-Drive
        self.relay.put_bytes(
            f"/v1/attachments/{urllib.parse.quote(rel_id, safe='')}/{urllib.parse.quote(att_id, safe='')}",
            ciphertext,
            auth=self._auth_tuple(),
            extra_headers={"X-Aurum-Ciphertext-SHA256": descriptor["ciphertext_sha256"]},
        )
        self.sdk.drive.put_encrypted_blob(rel_id, att_id, ciphertext)

        now = utc_now()
        payload = {
            "kind": "attachment",
            "caption": caption.strip(),
            "reply_to": reply_to,
            "attachment": descriptor,
            "sender_vid": self.vid,
            "sender_name": self.display_name,
            "sent_at": now,
        }
        _, mid, _ = self._send_encrypted_payload(payload)
        self.store.save_message(
            msg_id=mid,
            relationship_id=rel_id,
            direction="out",
            created_at=now,
            delivery_status="delivered_to_relay",
            payload=payload,
        )
        return {"msg_id": mid, "relationship_id": rel_id, "delivery_status": "delivered_to_relay", **payload}

    def fetch_and_decrypt_attachment(self, relationship_id: str, descriptor: Dict[str, Any]) -> bytes:
        if descriptor.get("chunked"):
            return self.fetch_and_decrypt_chunked_attachment(relationship_id, descriptor)
        att_id = descriptor["attachment_id"]
        ct = self.sdk.drive.get_encrypted_blob(relationship_id, att_id)
        if ct is None:
            ct = self.relay.get_bytes(
                f"/v1/attachments/{urllib.parse.quote(relationship_id, safe='')}/{urllib.parse.quote(att_id, safe='')}",
                auth=self._auth_tuple(),
            )
            self.sdk.drive.put_encrypted_blob(relationship_id, att_id, ct)
        return decrypt_attachment(ct, descriptor, relationship_id=relationship_id)

    def send_chunked_attachment(
        self,
        data: bytes,
        *,
        filename: str,
        mime_type: str,
        kind: str = "file",
        caption: str = "",
        chunk_size: int = 256 * 1024,
        thumbnail_bytes: bytes = b"",
    ) -> Dict[str, Any]:
        """Encrypt & upload large attachment in independently authenticated resumable chunks."""
        if kind not in ("image", "video", "voice", "file", "handwriting"):
            raise ValueError(f"Unsupported attachment kind: {kind}")
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        att_id = "att_" + uuid.uuid4().hex[:16]
        chunks_ct, descriptor = encrypt_attachment_chunked(
            data,
            relationship_id=rel_id,
            attachment_id=att_id,
            filename=filename,
            mime_type=mime_type,
            kind=kind,
            chunk_size=chunk_size,
            thumbnail_bytes=thumbnail_bytes,
        )
        for idx, ct in enumerate(chunks_ct):
            chunk_key = f"{att_id}_c{idx:04d}"
            # Resume-safe: skip re-upload if already cached locally in V-Drive with matching hash
            existing = self.sdk.drive.get_encrypted_blob(rel_id, chunk_key)
            if existing is None:
                self.relay.put_bytes(
                    f"/v1/attachments/{urllib.parse.quote(rel_id, safe='')}/{urllib.parse.quote(chunk_key, safe='')}",
                    ct,
                    auth=self._auth_tuple(),
                    extra_headers={"X-Aurum-Ciphertext-SHA256": descriptor["chunks"][idx]["ciphertext_sha256"]},
                )
                self.sdk.drive.put_encrypted_blob(rel_id, chunk_key, ct)
        now = utc_now()
        payload = {
            "kind": "attachment",
            "caption": caption.strip(),
            "attachment": descriptor,
            "sender_vid": self.vid,
            "sender_name": self.display_name,
            "sent_at": now,
        }
        _, mid, _ = self._send_encrypted_payload(payload)
        self.store.save_message(
            msg_id=mid,
            relationship_id=rel_id,
            direction="out",
            created_at=now,
            delivery_status="delivered_to_relay",
            payload=payload,
        )
        return {"msg_id": mid, "relationship_id": rel_id, "delivery_status": "delivered_to_relay", **payload}

    def fetch_and_decrypt_chunked_attachment(self, relationship_id: str, descriptor: Dict[str, Any]) -> bytes:
        """Resumable chunked download: skips chunks already cached in V-Drive and verifies every chunk + whole-file hash."""
        assembler = ChunkedAttachmentAssembler(descriptor, relationship_id=relationship_id)
        att_id = descriptor["attachment_id"]
        for idx in assembler.missing_indices():
            chunk_key = f"{att_id}_c{idx:04d}"
            ct = self.sdk.drive.get_encrypted_blob(relationship_id, chunk_key)
            if ct is None:
                ct = self.relay.get_bytes(
                    f"/v1/attachments/{urllib.parse.quote(relationship_id, safe='')}/{urllib.parse.quote(chunk_key, safe='')}",
                    auth=self._auth_tuple(),
                )
                self.sdk.drive.put_encrypted_blob(relationship_id, chunk_key, ct)
            assembler.add_chunk(idx, ct)
        return assembler.finalize()

    def send_read_receipt(self, target_msg_id: str) -> Optional[Dict[str, Any]]:
        prefs = self.get_quiet_prefs()
        if not prefs.get("read_receipts_enabled"):
            return None
        payload = {
            "kind": "receipt",
            "receipt_type": "read",
            "target_msg_id": target_msg_id,
            "at": utc_now(),
        }
        _, mid, _ = self._send_encrypted_payload(payload)
        return {"receipt_msg_id": mid, **payload}

    # ------------------------------------------------------------------
    # Romantica Original Features (R4 — E2E Encrypted)
    # ------------------------------------------------------------------

    def send_letter(
        self,
        *,
        title: str,
        body: str,
        stationery: str = "ivory_parchment",
        deliver_at: Optional[str] = None,
        handwriting_svg: Optional[str] = None,
    ) -> Dict[str, Any]:
        if stationery not in STATIONERY_STYLES:
            stationery = "ivory_parchment"
        now = utc_now()
        letter_id = "let_" + uuid.uuid4().hex[:14]
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        title_clean = (title or "Untitled Letter").strip()[:120]
        body_clean = body.strip()
        from ..vmail_private.seal import open_letter_payload, seal_letter_payload

        sealed_pt = canonical_json(
            {
                "title": title_clean,
                "body": body_clean,
                "stationery": stationery,
                "handwriting_svg": handwriting_svg,
                "deliver_at": deliver_at or None,
                "sender_vid": self.vid,
                "sender_name": self.display_name,
                "sent_at": now,
                "letter_id": letter_id,
            }
        )
        vmail_ciphertext_b64, vmail_seal = seal_letter_payload(
            sealed_pt, relationship_id=rel_id, letter_id=letter_id
        )
        # Sanity: sealed blob must open, and must not be plaintext JSON.
        opened = open_letter_payload(vmail_ciphertext_b64, vmail_seal)
        if opened != sealed_pt:
            raise RuntimeError("vmail_seal_roundtrip_mismatch")

        payload = {
            "kind": "letter",
            "letter_id": letter_id,
            "title": title_clean,
            "body": body_clean,
            "stationery": stationery,
            "deliver_at": deliver_at or None,
            "handwriting_svg": handwriting_svg,
            "schedule_mode": "client_scheduled_hide" if deliver_at else "immediate",
            "sender_vid": self.vid,
            "sender_name": self.display_name,
            "sent_at": now,
            # Opaque AEAD blob for V-Mail Private store (+ seal travels only inside Olm).
            "vmail_ciphertext_b64": vmail_ciphertext_b64,
            "vmail_seal": vmail_seal,
            "vmail_crypto": "AES-256-GCM/v1",
        }
        rel_id, mid, envelopes = self._send_encrypted_payload(payload)
        self.store.save_letter(letter_id, rel_id, now, deliver_at, payload)
        return {
            "letter_id": letter_id,
            "msg_id": mid,
            "relationship_id": rel_id,
            "vmail_envelopes": envelopes,
            **payload,
        }

    def list_letters(self, relationship_id: Optional[str] = None) -> List[Dict[str, Any]]:
        rel_id = relationship_id or self._current_rel_id()
        if not rel_id:
            return []
        now = utc_now()
        out = []
        for lt in self.store.list_letters(rel_id):
            deliver_at = lt.get("deliver_at")
            sealed_until = bool(deliver_at and deliver_at > now and lt.get("sender_vid") != self.vid)
            item = dict(lt)
            item["locked_until_delivery"] = sealed_until
            if sealed_until:
                item["body"] = ""
                item["handwriting_svg"] = None
            out.append(item)
        return out

    def add_memory(
        self,
        *,
        title: str,
        story: str,
        memory_type: str = "story",  # photo | story | voice | anniversary
        memory_date: Optional[str] = None,
        star_in_constellation: bool = True,
        attachment_data: Optional[bytes] = None,
        attachment_filename: Optional[str] = None,
        attachment_mime: Optional[str] = None,
    ) -> Dict[str, Any]:
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        now = utc_now()
        memory_id = "mem_" + uuid.uuid4().hex[:14]

        descriptor = None
        if attachment_data is not None and attachment_filename:
            att_id = "att_" + uuid.uuid4().hex[:16]
            ct, descriptor = encrypt_attachment(
                attachment_data,
                relationship_id=rel_id,
                attachment_id=att_id,
                filename=attachment_filename,
                mime_type=attachment_mime or "application/octet-stream",
                kind="voice" if memory_type == "voice" else "image",
            )
            self.relay.put_bytes(
                f"/v1/attachments/{urllib.parse.quote(rel_id, safe='')}/{urllib.parse.quote(att_id, safe='')}",
                ct,
                auth=self._auth_tuple(),
                extra_headers={"X-Aurum-Ciphertext-SHA256": descriptor["ciphertext_sha256"]},
            )
            self.sdk.drive.put_encrypted_blob(rel_id, att_id, ct)

        payload = {
            "kind": "memory",
            "memory_id": memory_id,
            "title": (title or "Shared Memory").strip()[:120],
            "story": story.strip(),
            "memory_type": memory_type,
            "memory_date": memory_date or now[:10],
            "starred": bool(star_in_constellation),
            "attachment": descriptor,
            "sender_vid": self.vid,
            "sender_name": self.display_name,
            "created_at": now,
        }
        _, mid, _ = self._send_encrypted_payload(payload)
        self.store.save_memory(memory_id, rel_id, now, bool(star_in_constellation), payload)
        return {"memory_id": memory_id, "msg_id": mid, "relationship_id": rel_id, **payload}

    def toggle_constellation_star(self, memory_id: str, starred: bool) -> Dict[str, Any]:
        b = self._active_binding_required()
        rel_id = b["relationship_id"]
        self.store.set_memory_starred(rel_id, memory_id, bool(starred))
        payload = {
            "kind": "constellation_toggle",
            "memory_id": memory_id,
            "starred": bool(starred),
            "by_vid": self.vid,
            "at": utc_now(),
        }
        self._send_encrypted_payload(payload)
        return {"ok": True, "memory_id": memory_id, "starred": bool(starred)}

    def list_memories(self, relationship_id: Optional[str] = None) -> List[Dict[str, Any]]:
        rel_id = relationship_id or self._current_rel_id()
        if not rel_id:
            return []
        return self.store.list_memories(rel_id)

    def get_constellation(self, relationship_id: Optional[str] = None) -> Dict[str, Any]:
        """Generate a unique deterministic dual-star visual identity & orbit map for this binding."""
        b = self._active_binding_required() if relationship_id is None else None
        rel_id = relationship_id or (b["relationship_id"] if b else None)
        if not rel_id:
            return {"bound": False}
        rel = self.store.get_relationship(rel_id) or {}
        peer_vid = (b["peer_vid"] if b else rel.get("peer_vid", ""))
        vids = sorted([self.vid, peer_vid])
        seed = hashlib.sha256(f"aurum-iv:constellation:{rel_id}:{vids[0]}:{vids[1]}".encode("utf-8")).digest()

        # Deterministic dual-star geometry unique to this relationship_id
        orbit_angle = (int.from_bytes(seed[0:2], "big") % 180)
        separation = 84 + (seed[2] % 34)  # px between the two primary stars
        catalog_code = f"AIV-{seed[3:6].hex().upper()}"

        memories = [m for m in self.store.list_memories(rel_id) if m.get("starred")]
        stars = []
        for idx, mem in enumerate(memories):
            h = hashlib.sha256(f"{rel_id}:{mem['memory_id']}".encode("utf-8")).digest()
            theta = (int.from_bytes(h[0:2], "big") / 65535.0) * 2.0 * math.pi
            radius = 58 + (h[2] % 95)
            x = round(220 + math.cos(theta) * radius * 1.35, 1)
            y = round(140 + math.sin(theta) * radius * 0.78, 1)
            stars.append(
                {
                    "memory_id": mem["memory_id"],
                    "title": mem["title"],
                    "memory_date": mem.get("memory_date"),
                    "memory_type": mem.get("memory_type"),
                    "x": x,
                    "y": y,
                    "magnitude": round(2.2 + (h[3] % 25) / 10.0, 2),
                }
            )

        return {
            "bound": True,
            "relationship_id": rel_id,
            "catalog_code": catalog_code,
            "orbit_angle_deg": orbit_angle,
            "binary_separation": separation,
            "primary_stars": [
                {"label": self.display_name, "x": round(220 - separation / 2, 1), "y": 140},
                {"label": (b.get("peer_display_name") if b else rel.get("peer_display_name", "Peer")), "x": round(220 + separation / 2, 1), "y": 140},
            ],
            "memory_stars": stars,
        }

    def create_time_capsule(
        self,
        *,
        title: str,
        message: str,
        unlock_at: str,
    ) -> Dict[str, Any]:
        """Create an E2E encrypted Time Capsule with honest client_scheduled_hide disclosure."""
        now = utc_now()
        capsule_id = "cap_" + uuid.uuid4().hex[:14]
        payload = {
            "kind": "time_capsule",
            "capsule_id": capsule_id,
            "title": (title or "Time Capsule").strip()[:120],
            "message": message.strip(),
            "unlock_at": unlock_at,
            "lock_mode": "client_scheduled_hide",
            "honest_security_note": (
                "End-to-end encrypted between both devices; unlock time is enforced by client UI gating "
                "(client_scheduled_hide), NOT cryptographic time-lock encryption (VDF/tlock)."
            ),
            "sender_vid": self.vid,
            "sender_name": self.display_name,
            "created_at": now,
        }
        rel_id, mid, _ = self._send_encrypted_payload(payload)
        self.store.save_time_capsule(capsule_id, rel_id, now, unlock_at, payload)
        return {"capsule_id": capsule_id, "msg_id": mid, "relationship_id": rel_id, **payload}

    def list_time_capsules(self, relationship_id: Optional[str] = None, *, now_override: Optional[str] = None) -> List[Dict[str, Any]]:
        rel_id = relationship_id or self._current_rel_id()
        if not rel_id:
            return []
        now = now_override or utc_now()
        out = []
        for cap in self.store.list_time_capsules(rel_id):
            is_unlocked = now >= cap["unlock_at"]
            item = dict(cap)
            item["unlocked"] = is_unlocked
            if not is_unlocked:
                item["message"] = None
            out.append(item)
        return out

    # ------------------------------------------------------------------
    # Quiet Space & Theme Preferences
    # ------------------------------------------------------------------

    def get_quiet_prefs(self) -> Dict[str, Any]:
        saved = self.store.get_kv("prefs", "quiet_space") or {}
        merged = dict(DEFAULT_QUIET_PREFS)
        merged.update(saved)
        return merged

    def update_quiet_prefs(self, updates: Dict[str, Any]) -> Dict[str, Any]:
        cur = self.get_quiet_prefs()
        for k in ("read_receipts_enabled", "presence_opt_in", "quiet_mode", "reduced_motion", "high_contrast"):
            if k in updates:
                cur[k] = bool(updates[k])
        if "theme" in updates and updates["theme"] in AURUM_THEMES:
            cur["theme"] = updates["theme"]
        if "mode" in updates and updates["mode"] in ("dark", "light"):
            cur["mode"] = updates["mode"]
        if "quiet_hours" in updates and isinstance(updates["quiet_hours"], dict):
            cur["quiet_hours"] = {
                "enabled": bool(updates["quiet_hours"].get("enabled", False)),
                "start": str(updates["quiet_hours"].get("start", "22:00"))[:5],
                "end": str(updates["quiet_hours"].get("end", "08:00"))[:5],
            }
        self.store.set_kv("prefs", "quiet_space", cur)
        if "presence_opt_in" in updates:
            try:
                self.relay.request_json(
                    "POST",
                    "/v1/presence",
                    payload={"opt_in": cur["presence_opt_in"]},
                    auth=self._auth_tuple(),
                )
            except RelayClientError:
                pass
        return cur

    # ------------------------------------------------------------------
    # Synchronization (Pull, Decrypt, Anti-Replay, Offline Catch-up)
    # ------------------------------------------------------------------

    def _current_rel_id(self) -> Optional[str]:
        try:
            st = self.binding_status()
            if st.get("bound") and st.get("binding"):
                return st["binding"]["relationship_id"]
        except Exception:
            pass
        return None

    def sync(self, wait_seconds: float = 0.0) -> Dict[str, Any]:
        """Pull queued encrypted envelopes & security events, decrypt locally, and ACK relay."""
        self.sdk.perms.require("aurum.crypto")
        self.sdk.perms.require("aurum.network")
        last_ev = int(self.store.get_kv("sync", "last_event_seq") or 0)
        q = f"/v1/relay/pull?after_event_seq={last_ev}"
        if wait_seconds > 0:
            q += f"&wait={wait_seconds:.2f}"
        pulled = self.relay.request_json("GET", q, auth=self._auth_tuple())

        events = pulled.get("security_events", [])
        for ev in events:
            last_ev = max(last_ev, int(ev["seq"]))
            etype = ev["event_type"]
            detail = ev.get("detail", {})
            if etype == "relationship_unbound":
                rel_id = detail.get("relationship_id")
                if rel_id:
                    self.store.mark_relationship_unbound(rel_id, detail.get("unbound_by", "peer"))
            self.store.add_security_alert(
                f"ev:{ev['seq']}:{etype}",
                {"type": etype, "detail": detail, "created_at": ev["created_at"]},
            )
        if events:
            self.store.set_kv("sync", "last_event_seq", last_ev)

        st = self.binding_status()
        active_binding = st.get("binding") if st.get("bound") else None

        received_items = []
        rejected_items = []
        to_ack: List[str] = []

        for item in pulled.get("envelopes", []):
            env = item["envelope"]
            msg_id = item["msg_id"]
            try:
                dec = self.receive_envelope(env, active_binding=active_binding)
                received_items.append(dec)
                to_ack.append(msg_id)
            except (
                ReplayDetectedError,
                TamperDetectedError,
                CryptoVerificationError,
                ProtocolDowngradeError,
                ProtocolNegotiationError,
                CryptoError,
            ) as exc:
                rejected_items.append({"msg_id": msg_id, "error": type(exc).__name__, "detail": str(exc)})
                to_ack.append(msg_id)
                self.store.add_security_alert(
                    f"sec_reject:{msg_id}:{uuid.uuid4().hex[:6]}",
                    {"type": "envelope_rejected", "msg_id": msg_id, "error": type(exc).__name__, "detail": str(exc)},
                )

        if to_ack:
            self.relay.request_json("POST", "/v1/relay/ack", payload={"msg_ids": to_ack}, auth=self._auth_tuple())

        return {
            "received": received_items,
            "rejected": rejected_items,
            "security_events": events,
            "binding": active_binding,
        }

    def receive_envelope(self, envelope: Dict[str, Any], *, active_binding: Optional[Dict[str, Any]] = None) -> Dict[str, Any]:
        """Decrypt and process a single Olm or legacy Double Ratchet envelope."""
        rel_id = envelope["relationship_id"]
        sender_vid = envelope["sender_vid"]
        sender_dev = envelope["sender_device_id"]
        msg_id = envelope["msg_id"]
        protocol = str(envelope.get("protocol") or PROTOCOL_VERSION)

        if active_binding is None:
            st = self.binding_status()
            active_binding = st.get("binding") if st.get("bound") else None

        if not active_binding or active_binding["relationship_id"] != rel_id or active_binding["peer_vid"] != sender_vid:
            raise CryptoVerificationError("Envelope rejected: relationship is not actively bound to sender")

        existing = self.store.load_ratchet(rel_id, sender_dev)
        existing_backend = None
        if existing is not None:
            existing_backend = existing.get("backend") or "legacy"
        # Normalize protocol detection for Olm envelopes that might omit protocol field.
        if envelope.get("olm") and protocol != PROTOCOL_VERSION_OLM:
            protocol = PROTOCOL_VERSION_OLM
        assert_inbound_protocol_allowed(
            self.crypto_policy,
            envelope_protocol=protocol,
            existing_backend=existing_backend,
        )
        opks_before: Optional[Dict[str, Any]] = None
        session: Any

        if protocol == PROTOCOL_VERSION_OLM:
            if not self._olm_bridge or not self._olm_account_pickle or not self._olm_curve25519_b64:
                raise CryptoError("Olm envelope received but local crypto-core is unavailable")
            if existing is not None and existing.get("backend") == "olm":
                session = OlmRatchetSession.from_dict(existing, self._olm_bridge)
                plaintext = session.decrypt(envelope)
            else:
                session, plaintext, acct = create_inbound_olm_session(
                    self._olm_bridge,
                    account_pickle=self._olm_account_pickle,
                    envelope=envelope,
                    relationship_id=rel_id,
                    local_vid=self.vid,
                    local_device_id=self.device_keys.device_id,
                    local_curve25519_b64=self._olm_curve25519_b64,
                    peer_vid=sender_vid,
                    peer_device_id=sender_dev,
                )
                self._persist_olm_account(acct)
            self.store.save_ratchet(rel_id, sender_dev, session.to_dict())
            payload = json.loads(plaintext.decode("utf-8"))
            kind = payload.get("kind")
            now = payload.get("sent_at") or payload.get("created_at") or utc_now()
            return self._dispatch_decrypted_payload(
                payload=payload, kind=kind, now=now, msg_id=msg_id, rel_id=rel_id
            )

        if existing is not None:
            session = DoubleRatchetSession.from_dict(existing)
        else:
            # Keep a copy so a forged/tampered first message cannot burn a one-time prekey.
            opks_before = {k: dict(v) for k, v in self.device_keys.opks.items()}
            x3dh_init = envelope.get("x3dh_init")
            if not x3dh_init:
                raise CryptoVerificationError("Missing X3DH initialization header for new peer device session")
            sk = x3dh_respond(
                self.device_keys,
                x3dh_init,
                expected_sender_vid=sender_vid,
                expected_sender_account_pub_b64=active_binding["peer_account_pub"],
            )
            # Persist consumed OPK removal immediately so OPK cannot be replayed
            self._persist_identity()
            session = DoubleRatchetSession.init_bob(
                shared_secret=sk,
                bob_ratchet_priv=b64d(self.device_keys.spk_priv_b64),
                bob_ratchet_pub=b64d(self.device_keys.spk_pub_b64),
                relationship_id=rel_id,
                local_vid=self.vid,
                local_device_id=self.device_keys.device_id,
                peer_vid=sender_vid,
                peer_device_id=sender_dev,
            )

        try:
            plaintext = session.decrypt(envelope)
        except Exception:
            if opks_before is not None:
                # First-message authentication failed: restore the consumed OPK (no session was created).
                self.device_keys.opks = opks_before
                self._persist_identity()
            raise
        self.store.save_ratchet(rel_id, sender_dev, session.to_dict())

        payload = json.loads(plaintext.decode("utf-8"))
        kind = payload.get("kind")
        now = payload.get("sent_at") or payload.get("created_at") or utc_now()
        return self._dispatch_decrypted_payload(
            payload=payload, kind=kind, now=now, msg_id=msg_id, rel_id=rel_id
        )

    def _dispatch_decrypted_payload(
        self,
        *,
        payload: Dict[str, Any],
        kind: Optional[str],
        now: str,
        msg_id: str,
        rel_id: str,
    ) -> Dict[str, Any]:

        if kind in ("text", "attachment"):
            self.store.save_message(
                msg_id=msg_id,
                relationship_id=rel_id,
                direction="in",
                created_at=now,
                delivery_status="delivered_to_peer",
                payload=payload,
            )
            # Send encrypted delivery acknowledgement back to sender
            try:
                self._send_encrypted_payload(
                    {"kind": "receipt", "receipt_type": "delivered", "target_msg_id": msg_id, "at": utc_now()}
                )
            except Exception:
                pass
        elif kind == "receipt":
            target = payload.get("target_msg_id")
            rtype = payload.get("receipt_type")
            if target and rtype in ("delivered", "read"):
                new_status = "read" if rtype == "read" else "delivered_to_peer"
                self.store.update_message_status(rel_id, target, new_status)
        elif kind == "message_edit":
            target = payload.get("target_msg_id")
            if target:
                orig = self.store.get_message(rel_id, target)
                if orig and orig.get("sender_vid") == payload.get("sender_vid") and not orig.get("recalled"):
                    hist = list(orig.get("edit_history") or [])
                    hist.append({"text": orig.get("text", ""), "replaced_at": payload.get("edited_at", now)})
                    self.store.mutate_message_payload(
                        rel_id,
                        target,
                        {"text": payload.get("new_text", ""), "edited_at": payload.get("edited_at", now), "edit_history": hist},
                    )
        elif kind == "message_recall":
            target = payload.get("target_msg_id")
            if target:
                orig = self.store.get_message(rel_id, target)
                if orig and orig.get("sender_vid") == payload.get("sender_vid"):
                    self.store.mutate_message_payload(
                        rel_id,
                        target,
                        {
                            "text": "",
                            "caption": "",
                            "recalled": True,
                            "recalled_at": payload.get("recalled_at", now),
                            "recall_boundary_note": payload.get("recall_boundary_note", self.RECALL_BOUNDARY_NOTE),
                        },
                    )
        elif kind == "message_react":
            target = payload.get("target_msg_id")
            if target:
                orig = self.store.get_message(rel_id, target)
                if orig:
                    reactions = dict(orig.get("reactions") or {})
                    reactions[str(payload.get("actor_vid") or "peer")] = str(payload.get("emoji") or "")[:12]
                    self.store.mutate_message_payload(rel_id, target, {"reactions": reactions})
        elif kind == "letter":
            self.store.save_letter(payload["letter_id"], rel_id, now, payload.get("deliver_at"), payload)
        elif kind == "memory":
            self.store.save_memory(payload["memory_id"], rel_id, now, bool(payload.get("starred")), payload)
        elif kind == "constellation_toggle":
            self.store.set_memory_starred(rel_id, payload["memory_id"], bool(payload.get("starred")))
        elif kind == "time_capsule":
            self.store.save_time_capsule(payload["capsule_id"], rel_id, now, payload["unlock_at"], payload)

        return {"msg_id": msg_id, "relationship_id": rel_id, "kind": kind, "payload": payload}

    # ------------------------------------------------------------------
    # Encrypted Local History, Search & Backup / Restore
    # ------------------------------------------------------------------

    def list_messages(self, relationship_id: Optional[str] = None) -> List[Dict[str, Any]]:
        rel_id = relationship_id or self._current_rel_id()
        if not rel_id:
            return []
        return self.store.list_messages(rel_id)

    def search_local_messages(self, query: str, relationship_id: Optional[str] = None) -> List[Dict[str, Any]]:
        rel_id = relationship_id or self._current_rel_id()
        if not rel_id:
            return []
        return self.store.search_messages(rel_id, query)

    def export_backup(self, backup_passphrase: str, *, scrypt_n: int = 2**15) -> bytes:
        self.sdk.perms.require("aurum.backup")
        snapshot = self.store.export_snapshot()
        return export_encrypted_backup(backup_passphrase, snapshot, scrypt_n=scrypt_n)

    @classmethod
    def restore_from_backup(
        cls,
        *,
        data_dir: Path,
        relay_url: str,
        new_vault_passphrase: str,
        backup_passphrase: str,
        backup_bytes: bytes,
        scrypt_n: int = 2**15,
        auto_register: bool = False,
    ) -> Tuple["AurumClient", Dict[str, int]]:
        snapshot = import_encrypted_backup(backup_passphrase, backup_bytes)
        store = EncryptedClientStore(Path(data_dir) / "aurum_client.sqlite3", new_vault_passphrase, scrypt_n=scrypt_n)
        counts = store.import_snapshot(snapshot)
        client = cls(
            data_dir=data_dir,
            relay_url=relay_url,
            passphrase=new_vault_passphrase,
            scrypt_n=scrypt_n,
            auto_register=auto_register,
        )
        return client, counts

    def _domain_and_book_snapshot(self, binding: Optional[Dict[str, Any]]) -> Tuple[Optional[Dict[str, Any]], Optional[Dict[str, Any]]]:
        if not binding:
            return None, None
        rel_id = binding["relationship_id"]
        peer_vid = binding["peer_vid"]
        bound_at = binding.get("bound_at") or utc_now()
        try:
            from ..domain import AurumDomainManager
            from ..book import evaluate_anniversary_eligibility, issue_binding_attestation

            dm = AurumDomainManager(self.data_dir / "aurum_domains.sqlite3")
            rec = dm.provision_for_binding(
                relationship_id=rel_id,
                vid_a=min(self.vid, peer_vid),
                vid_b=max(self.vid, peer_vid),
            )
            domain_dict = rec.to_dict()
            domain_dict["my_vmail_address"] = (
                f"a@{rec.vmail_private_domain}" if self.vid == rec.member_a_vid else f"b@{rec.vmail_private_domain}"
            )
            domain_dict["peer_vmail_address"] = (
                f"b@{rec.vmail_private_domain}" if self.vid == rec.member_a_vid else f"a@{rec.vmail_private_domain}"
            )
            signing_key = hashlib.sha256(f"aurum-local-attest|{rel_id}".encode("utf-8")).digest()
            att = issue_binding_attestation(
                signing_key=signing_key,
                relationship_id=rel_id,
                vid_a=rec.member_a_vid,
                vid_b=rec.member_b_vid,
                bound_at_utc=bound_at,
                status="active",
            )
            elig = evaluate_anniversary_eligibility(
                attestation=att,
                signing_key=signing_key,
                trusted_now_utc=utc_now(),
            )
            return domain_dict, elig.to_dict()
        except Exception:
            return None, None

    def client_snapshot(self) -> Dict[str, Any]:
        st = self.binding_status()
        binding = st.get("binding") if st.get("bound") else None
        rel_id = binding["relationship_id"] if binding else None
        sn = None
        constellation = None
        if rel_id:
            try:
                sn = self.safety_number()
                constellation = self.get_constellation(rel_id)
            except Exception:
                pass
        aurum_domain, book_eligibility = self._domain_and_book_snapshot(binding)
        return {
            "app": {
                "id": APP_ID,
                "name": APP_NAME,
                "version": VERSION,
                "tagline_en": TAGLINE_EN,
                "tagline_zh": TAGLINE_ZH,
                "main_tabs": ["chat", "letters", "memory", "me"],
                "security_posture": dict(SECURITY_POSTURE),
            },
            "identity": {
                "vid": self.vid,
                "display_name": self.display_name,
                "device_id": self.device_keys.device_id,
                "device_label": self.device_keys.device_label,
                "account_pub": b64e(self.account_pub),
            },
            "devices": self.list_devices(),
            "binding_status": st,
            "aurum_domain": aurum_domain,
            "liber_memoriae": book_eligibility,
            "safety_number": sn,
            "messages": self.list_messages(rel_id) if rel_id else [],
            "letters": self.list_letters(rel_id) if rel_id else [],
            "memories": self.list_memories(rel_id) if rel_id else [],
            "constellation": constellation,
            "time_capsules": self.list_time_capsules(rel_id) if rel_id else [],
            "security_alerts": self.store.list_security_alerts(),
            "quiet_prefs": self.get_quiet_prefs(),
            "themes": AURUM_THEMES,
            "sdk_status": self.sdk.probe_host_ecosystem(),
        }
