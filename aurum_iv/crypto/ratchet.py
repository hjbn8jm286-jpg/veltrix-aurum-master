"""Signal Double Ratchet Protocol implementation over audited primitives.

Provides:
- Per-message Forward Secrecy (symmetric KDF chain deletes used message keys immediately)
- Post-Compromise Security / Key Rotation (X25519 DH ratchet on each conversational turn)
- Out-of-order message tolerance (bounded skipped-key store, MAX_SKIP = 256)
- Authenticated encryption with full header & relationship binding (AES-256-GCM + AAD)
- Strict replay protection (consumed (dh_pub, n) counters + seen msg_id tracking)
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Tuple

from .. import PROTOCOL_VERSION
from .primitives import (
    CryptoError,
    ReplayDetectedError,
    TamperDetectedError,
    aes_gcm_decrypt,
    aes_gcm_encrypt,
    b64d,
    b64e,
    canonical_json,
    hkdf_sha256,
    hmac_sha256,
    x25519_dh,
    x25519_generate,
)

DR_ROOT_INFO = b"AURUM-IV-DR-ROOT-v1"
DR_NONCE_INFO_PREFIX = b"AURUM-IV-NONCE-v1:"
MAX_SKIP = 256
MAX_SEEN_IDS = 10000


def _kdf_rk(rk: bytes, dh_out: bytes) -> Tuple[bytes, bytes]:
    derived = hkdf_sha256(ikm=dh_out, salt=rk, info=DR_ROOT_INFO, length=64)
    return derived[:32], derived[32:]


def _kdf_ck(ck: bytes) -> Tuple[bytes, bytes]:
    mk = hmac_sha256(ck, b"\x01")
    next_ck = hmac_sha256(ck, b"\x02")
    return next_ck, mk


def _derive_nonce(mk: bytes, msg_id: str) -> bytes:
    return hkdf_sha256(ikm=mk, salt=b"", info=DR_NONCE_INFO_PREFIX + msg_id.encode("utf-8"), length=12)


def _build_aad(
    *,
    relationship_id: str,
    sender_vid: str,
    sender_device_id: str,
    recipient_vid: str,
    recipient_device_id: str,
    dh_pub_b64: str,
    pn: int,
    n: int,
    msg_id: str,
) -> bytes:
    return canonical_json(
        {
            "protocol": PROTOCOL_VERSION,
            "relationship_id": relationship_id,
            "sender_vid": sender_vid,
            "sender_device_id": sender_device_id,
            "recipient_vid": recipient_vid,
            "recipient_device_id": recipient_device_id,
            "dh_pub": dh_pub_b64,
            "pn": pn,
            "n": n,
            "msg_id": msg_id,
        }
    )


@dataclass
class DoubleRatchetSession:
    relationship_id: str
    local_vid: str
    local_device_id: str
    peer_vid: str
    peer_device_id: str
    dhs_priv: bytes
    dhs_pub: bytes
    dhr_pub: Optional[bytes]
    rk: bytes
    cks: Optional[bytes]
    ckr: Optional[bytes]
    ns: int = 0
    nr: int = 0
    pn: int = 0
    # Key: f"{dh_pub_b64}:{n}" -> mk_b64
    mk_skipped: Dict[str, str] = field(default_factory=dict)
    # Replay tracking: consumed msg_ids and consumed (dh_pub_b64, n) slots
    seen_msg_ids: List[str] = field(default_factory=list)
    consumed_slots: List[str] = field(default_factory=list)
    dh_ratchet_epochs: int = 0

    @classmethod
    def init_alice(
        cls,
        *,
        shared_secret: bytes,
        bob_ratchet_pub: bytes,
        relationship_id: str,
        local_vid: str,
        local_device_id: str,
        peer_vid: str,
        peer_device_id: str,
    ) -> "DoubleRatchetSession":
        dhs_priv, dhs_pub = x25519_generate()
        rk, cks = _kdf_rk(shared_secret, x25519_dh(dhs_priv, bob_ratchet_pub))
        return cls(
            relationship_id=relationship_id,
            local_vid=local_vid,
            local_device_id=local_device_id,
            peer_vid=peer_vid,
            peer_device_id=peer_device_id,
            dhs_priv=dhs_priv,
            dhs_pub=dhs_pub,
            dhr_pub=bob_ratchet_pub,
            rk=rk,
            cks=cks,
            ckr=None,
            dh_ratchet_epochs=1,
        )

    @classmethod
    def init_bob(
        cls,
        *,
        shared_secret: bytes,
        bob_ratchet_priv: bytes,
        bob_ratchet_pub: bytes,
        relationship_id: str,
        local_vid: str,
        local_device_id: str,
        peer_vid: str,
        peer_device_id: str,
    ) -> "DoubleRatchetSession":
        return cls(
            relationship_id=relationship_id,
            local_vid=local_vid,
            local_device_id=local_device_id,
            peer_vid=peer_vid,
            peer_device_id=peer_device_id,
            dhs_priv=bob_ratchet_priv,
            dhs_pub=bob_ratchet_pub,
            dhr_pub=None,
            rk=shared_secret,
            cks=None,
            ckr=None,
            dh_ratchet_epochs=0,
        )

    def encrypt(
        self,
        plaintext: bytes,
        msg_id: str,
        x3dh_init: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        if self.cks is None:
            raise CryptoError("Sending chain not initialized; peer must initiate first")
        self.cks, mk = _kdf_ck(self.cks)
        n = self.ns
        self.ns += 1
        dh_pub_b64 = b64e(self.dhs_pub)
        aad = _build_aad(
            relationship_id=self.relationship_id,
            sender_vid=self.local_vid,
            sender_device_id=self.local_device_id,
            recipient_vid=self.peer_vid,
            recipient_device_id=self.peer_device_id,
            dh_pub_b64=dh_pub_b64,
            pn=self.pn,
            n=n,
            msg_id=msg_id,
        )
        nonce = _derive_nonce(mk, msg_id)
        ct = aes_gcm_encrypt(mk, nonce, plaintext, aad)
        # Forward secrecy: mk is never stored after encryption
        envelope: Dict[str, Any] = {
            "protocol": PROTOCOL_VERSION,
            "msg_id": msg_id,
            "relationship_id": self.relationship_id,
            "sender_vid": self.local_vid,
            "sender_device_id": self.local_device_id,
            "recipient_vid": self.peer_vid,
            "recipient_device_id": self.peer_device_id,
            "header": {
                "dh_pub": dh_pub_b64,
                "pn": self.pn,
                "n": n,
            },
            "ciphertext": b64e(ct),
        }
        if x3dh_init is not None:
            envelope["x3dh_init"] = x3dh_init
        return envelope

    def _record_consumed(self, msg_id: str, slot: str) -> None:
        self.seen_msg_ids.append(msg_id)
        if len(self.seen_msg_ids) > MAX_SEEN_IDS:
            self.seen_msg_ids = self.seen_msg_ids[-MAX_SEEN_IDS:]
        self.consumed_slots.append(slot)
        if len(self.consumed_slots) > MAX_SEEN_IDS:
            self.consumed_slots = self.consumed_slots[-MAX_SEEN_IDS:]

    def _skip_message_keys(self, until: int) -> None:
        if self.ckr is None or self.dhr_pub is None:
            return
        if self.nr + MAX_SKIP < until:
            raise CryptoError(f"Too many skipped messages ({until - self.nr} > {MAX_SKIP})")
        dhr_b64 = b64e(self.dhr_pub)
        while self.nr < until:
            self.ckr, mk = _kdf_ck(self.ckr)
            self.mk_skipped[f"{dhr_b64}:{self.nr}"] = b64e(mk)
            self.nr += 1
            if len(self.mk_skipped) > MAX_SKIP * 4:
                oldest = next(iter(self.mk_skipped))
                del self.mk_skipped[oldest]

    def _dh_ratchet(self, new_peer_dh_pub: bytes) -> None:
        self.pn = self.ns
        self.ns = 0
        self.nr = 0
        self.dhr_pub = new_peer_dh_pub
        self.rk, self.ckr = _kdf_rk(self.rk, x25519_dh(self.dhs_priv, self.dhr_pub))
        self.dhs_priv, self.dhs_pub = x25519_generate()
        self.rk, self.cks = _kdf_rk(self.rk, x25519_dh(self.dhs_priv, self.dhr_pub))
        self.dh_ratchet_epochs += 1

    def decrypt(self, envelope: Dict[str, Any]) -> bytes:
        msg_id = str(envelope.get("msg_id", ""))
        if not msg_id:
            raise TamperDetectedError("Missing msg_id in envelope")
        if msg_id in self.seen_msg_ids:
            raise ReplayDetectedError(f"Replayed msg_id rejected: {msg_id}")

        # Verify envelope routing matches this session
        if (
            envelope.get("relationship_id") != self.relationship_id
            or envelope.get("sender_vid") != self.peer_vid
            or envelope.get("sender_device_id") != self.peer_device_id
            or envelope.get("recipient_vid") != self.local_vid
            or envelope.get("recipient_device_id") != self.local_device_id
        ):
            raise TamperDetectedError("Envelope routing context mismatch")

        hdr = envelope.get("header") or {}
        dh_pub_b64 = str(hdr.get("dh_pub", ""))
        pn = int(hdr.get("pn", -1))
        n = int(hdr.get("n", -1))
        if not dh_pub_b64 or pn < 0 or n < 0:
            raise TamperDetectedError("Malformed Double Ratchet header")

        slot = f"{dh_pub_b64}:{n}"
        if slot in self.consumed_slots:
            raise ReplayDetectedError(f"Replayed ratchet counter rejected: {slot}")

        ct = b64d(envelope["ciphertext"])
        aad = _build_aad(
            relationship_id=self.relationship_id,
            sender_vid=self.peer_vid,
            sender_device_id=self.peer_device_id,
            recipient_vid=self.local_vid,
            recipient_device_id=self.local_device_id,
            dh_pub_b64=dh_pub_b64,
            pn=pn,
            n=n,
            msg_id=msg_id,
        )

        # Case 1: Out-of-order skipped message key
        if slot in self.mk_skipped:
            mk = b64d(self.mk_skipped[slot])
            plaintext = aes_gcm_decrypt(mk, _derive_nonce(mk, msg_id), ct, aad)
            # Only delete skipped key and record consumed AFTER authentication succeeds
            del self.mk_skipped[slot]
            self._record_consumed(msg_id, slot)
            return plaintext

        peer_dh_pub = b64d(dh_pub_b64)
        # Snapshot state so failed/tampered decryptions NEVER corrupt ratchet state
        snapshot = self.to_dict()
        try:
            if self.dhr_pub is None or peer_dh_pub != self.dhr_pub:
                if self.dhr_pub is not None:
                    self._skip_message_keys(pn)
                self._dh_ratchet(peer_dh_pub)
            if n < self.nr:
                raise ReplayDetectedError(f"Old ratchet counter {n} < {self.nr} (no skipped key)")
            self._skip_message_keys(n)
            if self.ckr is None:
                raise CryptoError("Receiving chain missing after ratchet step")
            self.ckr, mk = _kdf_ck(self.ckr)
            self.nr += 1
            plaintext = aes_gcm_decrypt(mk, _derive_nonce(mk, msg_id), ct, aad)
            self._record_consumed(msg_id, slot)
            return plaintext
        except Exception:
            # Roll back ratchet state on tampered/invalid message
            restored = DoubleRatchetSession.from_dict(snapshot)
            self.__dict__.update(restored.__dict__)
            raise

    def to_dict(self) -> Dict[str, Any]:
        return {
            "relationship_id": self.relationship_id,
            "local_vid": self.local_vid,
            "local_device_id": self.local_device_id,
            "peer_vid": self.peer_vid,
            "peer_device_id": self.peer_device_id,
            "dhs_priv": b64e(self.dhs_priv),
            "dhs_pub": b64e(self.dhs_pub),
            "dhr_pub": b64e(self.dhr_pub) if self.dhr_pub is not None else None,
            "rk": b64e(self.rk),
            "cks": b64e(self.cks) if self.cks is not None else None,
            "ckr": b64e(self.ckr) if self.ckr is not None else None,
            "ns": self.ns,
            "nr": self.nr,
            "pn": self.pn,
            "mk_skipped": dict(self.mk_skipped),
            "seen_msg_ids": list(self.seen_msg_ids),
            "consumed_slots": list(self.consumed_slots),
            "dh_ratchet_epochs": self.dh_ratchet_epochs,
        }

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "DoubleRatchetSession":
        return cls(
            relationship_id=data["relationship_id"],
            local_vid=data["local_vid"],
            local_device_id=data["local_device_id"],
            peer_vid=data["peer_vid"],
            peer_device_id=data["peer_device_id"],
            dhs_priv=b64d(data["dhs_priv"]),
            dhs_pub=b64d(data["dhs_pub"]),
            dhr_pub=b64d(data["dhr_pub"]) if data.get("dhr_pub") else None,
            rk=b64d(data["rk"]),
            cks=b64d(data["cks"]) if data.get("cks") else None,
            ckr=b64d(data["ckr"]) if data.get("ckr") else None,
            ns=int(data["ns"]),
            nr=int(data["nr"]),
            pn=int(data["pn"]),
            mk_skipped=dict(data.get("mk_skipped", {})),
            seen_msg_ids=list(data.get("seen_msg_ids", [])),
            consumed_slots=list(data.get("consumed_slots", [])),
            dh_ratchet_epochs=int(data.get("dh_ratchet_epochs", 0)),
        )
