"""Olm session helpers wrapping the vodozemac crypto-core sidecar.

Preferred Aurelia path when prefer_olm=True and aurum-crypto-core is built.
Legacy DoubleRatchetSession remains the default for aurum-iv/1 regressions.
"""
from __future__ import annotations

import base64
from typing import Any, Dict, List, Optional, Tuple

from .. import PROTOCOL_VERSION_OLM
from .primitives import CryptoError, ReplayDetectedError, TamperDetectedError
from .vodozemac_bridge import VodozemacBridge, VodozemacUnavailable

MAX_SEEN_IDS = 512


class OlmRatchetSession:
    """Stateful Olm session stored alongside legacy ratchets (backend='olm')."""

    def __init__(
        self,
        *,
        bridge: VodozemacBridge,
        session_pickle: str,
        relationship_id: str,
        local_vid: str,
        local_device_id: str,
        peer_vid: str,
        peer_device_id: str,
        local_curve25519_b64: str,
        peer_curve25519_b64: str,
        seen_msg_ids: Optional[List[str]] = None,
    ):
        self.bridge = bridge
        self.session_pickle = session_pickle
        self.relationship_id = relationship_id
        self.local_vid = local_vid
        self.local_device_id = local_device_id
        self.peer_vid = peer_vid
        self.peer_device_id = peer_device_id
        self.local_curve25519_b64 = local_curve25519_b64
        self.peer_curve25519_b64 = peer_curve25519_b64
        self.seen_msg_ids: List[str] = list(seen_msg_ids or [])

    def to_dict(self) -> Dict[str, Any]:
        return {
            "backend": "olm",
            "session_pickle": self.session_pickle,
            "relationship_id": self.relationship_id,
            "local_vid": self.local_vid,
            "local_device_id": self.local_device_id,
            "peer_vid": self.peer_vid,
            "peer_device_id": self.peer_device_id,
            "local_curve25519_b64": self.local_curve25519_b64,
            "peer_curve25519_b64": self.peer_curve25519_b64,
            "seen_msg_ids": list(self.seen_msg_ids),
        }

    @classmethod
    def from_dict(cls, data: Dict[str, Any], bridge: VodozemacBridge) -> "OlmRatchetSession":
        if data.get("backend") != "olm":
            raise CryptoError("Not an Olm session state")
        return cls(
            bridge=bridge,
            session_pickle=str(data["session_pickle"]),
            relationship_id=str(data["relationship_id"]),
            local_vid=str(data["local_vid"]),
            local_device_id=str(data["local_device_id"]),
            peer_vid=str(data["peer_vid"]),
            peer_device_id=str(data["peer_device_id"]),
            local_curve25519_b64=str(data["local_curve25519_b64"]),
            peer_curve25519_b64=str(data["peer_curve25519_b64"]),
            seen_msg_ids=list(data.get("seen_msg_ids") or []),
        )

    def encrypt(self, plaintext: bytes, msg_id: str) -> Dict[str, Any]:
        res = self.bridge.encrypt(self.session_pickle, plaintext)
        self.session_pickle = res["session_pickle"]
        return {
            "protocol": PROTOCOL_VERSION_OLM,
            "msg_id": msg_id,
            "relationship_id": self.relationship_id,
            "sender_vid": self.local_vid,
            "sender_device_id": self.local_device_id,
            "recipient_vid": self.peer_vid,
            "recipient_device_id": self.peer_device_id,
            "olm": {
                "message_type": int(res["message_type"]),
                "ciphertext_b64": res["message_b64"],
                "sender_curve25519_b64": self.local_curve25519_b64,
            },
        }

    def decrypt(self, envelope: Dict[str, Any]) -> bytes:
        msg_id = str(envelope.get("msg_id") or "")
        if not msg_id:
            raise TamperDetectedError("Missing msg_id in Olm envelope")
        if msg_id in self.seen_msg_ids:
            raise ReplayDetectedError(f"Replayed msg_id rejected: {msg_id}")
        if (
            envelope.get("relationship_id") != self.relationship_id
            or envelope.get("sender_vid") != self.peer_vid
            or envelope.get("sender_device_id") != self.peer_device_id
            or envelope.get("recipient_vid") != self.local_vid
            or envelope.get("recipient_device_id") != self.local_device_id
        ):
            raise TamperDetectedError("Envelope routing context mismatch")
        olm = envelope.get("olm") or {}
        try:
            mt = int(olm["message_type"])
            ct = str(olm["ciphertext_b64"])
        except (KeyError, TypeError, ValueError) as exc:
            raise TamperDetectedError(f"Malformed Olm ciphertext block: {exc}") from exc
        try:
            res = self.bridge.decrypt(self.session_pickle, mt, ct)
        except Exception as exc:
            raise TamperDetectedError(f"Olm decrypt failed: {exc}") from exc
        self.session_pickle = res["session_pickle"]
        self.seen_msg_ids.append(msg_id)
        if len(self.seen_msg_ids) > MAX_SEEN_IDS:
            self.seen_msg_ids = self.seen_msg_ids[-MAX_SEEN_IDS:]
        return base64.b64decode(res["plaintext_b64"])


def create_outbound_olm_session(
    bridge: VodozemacBridge,
    *,
    account_pickle: str,
    their_curve25519_b64: str,
    their_otk_b64: str,
    relationship_id: str,
    local_vid: str,
    local_device_id: str,
    local_curve25519_b64: str,
    peer_vid: str,
    peer_device_id: str,
) -> Tuple[OlmRatchetSession, str]:
    """Returns (session, updated_account_pickle)."""
    res = bridge.session_outbound(account_pickle, their_curve25519_b64, their_otk_b64)
    session = OlmRatchetSession(
        bridge=bridge,
        session_pickle=res["session_pickle"],
        relationship_id=relationship_id,
        local_vid=local_vid,
        local_device_id=local_device_id,
        peer_vid=peer_vid,
        peer_device_id=peer_device_id,
        local_curve25519_b64=local_curve25519_b64,
        peer_curve25519_b64=their_curve25519_b64,
    )
    return session, res.get("account_pickle") or account_pickle


def create_inbound_olm_session(
    bridge: VodozemacBridge,
    *,
    account_pickle: str,
    envelope: Dict[str, Any],
    relationship_id: str,
    local_vid: str,
    local_device_id: str,
    local_curve25519_b64: str,
    peer_vid: str,
    peer_device_id: str,
) -> Tuple[OlmRatchetSession, bytes, str]:
    """Create inbound Olm session from first PreKey message. Returns (session, plaintext, account_pickle)."""
    olm = envelope.get("olm") or {}
    try:
        sender_curve = str(olm["sender_curve25519_b64"])
        mt = int(olm["message_type"])
        ct = str(olm["ciphertext_b64"])
    except (KeyError, TypeError, ValueError) as exc:
        raise TamperDetectedError(f"Missing Olm PreKey fields: {exc}") from exc
    if mt != 0:
        raise TamperDetectedError("First Olm message must be PreKey type 0")
    try:
        res = bridge.session_inbound(account_pickle, sender_curve, mt, ct)
    except Exception as exc:
        raise TamperDetectedError(f"Olm inbound session failed: {exc}") from exc
    session = OlmRatchetSession(
        bridge=bridge,
        session_pickle=res["session_pickle"],
        relationship_id=relationship_id,
        local_vid=local_vid,
        local_device_id=local_device_id,
        peer_vid=peer_vid,
        peer_device_id=peer_device_id,
        local_curve25519_b64=local_curve25519_b64,
        peer_curve25519_b64=sender_curve,
        seen_msg_ids=[str(envelope["msg_id"])],
    )
    return session, base64.b64decode(res["plaintext_b64"]), res.get("account_pickle") or account_pickle


def try_create_bridge() -> Optional[VodozemacBridge]:
    try:
        return VodozemacBridge()
    except VodozemacUnavailable:
        return None
