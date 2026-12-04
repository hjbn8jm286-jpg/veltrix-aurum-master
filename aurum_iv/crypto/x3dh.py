"""Signal X3DH (Extended Triple Diffie-Hellman) key bundle and agreement implementation.

Uses Ed25519 for device authorization & prekey signatures, X25519 for DH agreement,
and HKDF-SHA256 for root secret derivation.
"""
from __future__ import annotations

from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Tuple

from .primitives import (
    CryptoVerificationError,
    b64d,
    b64e,
    device_auth_message,
    ed25519_generate,
    ed25519_sign,
    ed25519_verify,
    hkdf_sha256,
    ik_dh_sign_message,
    spk_sign_message,
    utc_now,
    x25519_dh,
    x25519_generate,
)

X3DH_INFO = b"AURUM-IV-X3DH-v1"
X3DH_F = b"\xff" * 32
X3DH_SALT = b"\x00" * 32


@dataclass
class DeviceKeyMaterial:
    vid: str
    device_id: str
    device_label: str
    account_pub_b64: str
    device_sig_priv_b64: str
    device_sig_pub_b64: str
    device_dh_priv_b64: str
    device_dh_pub_b64: str
    ik_dh_sig_b64: str
    device_auth_sig_b64: str
    device_auth_issued_at: str
    spk_id: int
    spk_priv_b64: str
    spk_pub_b64: str
    spk_sig_b64: str
    opks: Dict[str, Dict[str, str]] = field(default_factory=dict)  # opk_id -> {priv_b64, pub_b64}
    next_opk_id: int = 1

    @classmethod
    def generate(
        cls,
        vid: str,
        account_priv_raw: bytes,
        account_pub_raw: bytes,
        device_id: str,
        device_label: str,
        opk_count: int = 20,
    ) -> "DeviceKeyMaterial":
        sig_priv, sig_pub = ed25519_generate()
        dh_priv, dh_pub = x25519_generate()
        spk_priv, spk_pub = x25519_generate()

        account_pub_b64 = b64e(account_pub_raw)
        sig_pub_b64 = b64e(sig_pub)
        dh_pub_b64 = b64e(dh_pub)
        spk_pub_b64 = b64e(spk_pub)
        issued_at = utc_now()

        dev_auth_sig = ed25519_sign(
            account_priv_raw,
            device_auth_message(vid, device_id, sig_pub_b64, dh_pub_b64, issued_at),
        )
        ik_dh_sig = ed25519_sign(sig_priv, ik_dh_sign_message(device_id, dh_pub_b64))
        spk_sig = ed25519_sign(sig_priv, spk_sign_message(1, spk_pub_b64))

        mat = cls(
            vid=vid,
            device_id=device_id,
            device_label=device_label,
            account_pub_b64=account_pub_b64,
            device_sig_priv_b64=b64e(sig_priv),
            device_sig_pub_b64=sig_pub_b64,
            device_dh_priv_b64=b64e(dh_priv),
            device_dh_pub_b64=dh_pub_b64,
            ik_dh_sig_b64=b64e(ik_dh_sig),
            device_auth_sig_b64=b64e(dev_auth_sig),
            device_auth_issued_at=issued_at,
            spk_id=1,
            spk_priv_b64=b64e(spk_priv),
            spk_pub_b64=spk_pub_b64,
            spk_sig_b64=b64e(spk_sig),
        )
        mat.generate_more_opks(opk_count)
        return mat

    def generate_more_opks(self, count: int) -> List[Dict[str, Any]]:
        created = []
        for _ in range(count):
            oid = self.next_opk_id
            self.next_opk_id += 1
            priv, pub = x25519_generate()
            pub_b64 = b64e(pub)
            self.opks[str(oid)] = {"priv_b64": b64e(priv), "pub_b64": pub_b64}
            created.append({"opk_id": oid, "opk_pub": pub_b64})
        return created

    def rotate_signed_prekey(self) -> Dict[str, Any]:
        self.spk_id += 1
        spk_priv, spk_pub = x25519_generate()
        self.spk_priv_b64 = b64e(spk_priv)
        self.spk_pub_b64 = b64e(spk_pub)
        sig = ed25519_sign(b64d(self.device_sig_priv_b64), spk_sign_message(self.spk_id, self.spk_pub_b64))
        self.spk_sig_b64 = b64e(sig)
        return {"spk_id": self.spk_id, "spk_pub": self.spk_pub_b64, "spk_sig": self.spk_sig_b64}

    def public_registration_payload(self) -> Dict[str, Any]:
        return {
            "vid": self.vid,
            "device_id": self.device_id,
            "device_label": self.device_label,
            "account_pub": self.account_pub_b64,
            "device_sig_pub": self.device_sig_pub_b64,
            "device_dh_pub": self.device_dh_pub_b64,
            "ik_dh_sig": self.ik_dh_sig_b64,
            "device_auth_sig": self.device_auth_sig_b64,
            "device_auth_issued_at": self.device_auth_issued_at,
            "spk_id": self.spk_id,
            "spk_pub": self.spk_pub_b64,
            "spk_sig": self.spk_sig_b64,
            "opks": [
                {"opk_id": int(k), "opk_pub": v["pub_b64"]}
                for k, v in sorted(self.opks.items(), key=lambda kv: int(kv[0]))
            ],
        }

    def to_dict(self) -> Dict[str, Any]:
        return {
            "vid": self.vid,
            "device_id": self.device_id,
            "device_label": self.device_label,
            "account_pub_b64": self.account_pub_b64,
            "device_sig_priv_b64": self.device_sig_priv_b64,
            "device_sig_pub_b64": self.device_sig_pub_b64,
            "device_dh_priv_b64": self.device_dh_priv_b64,
            "device_dh_pub_b64": self.device_dh_pub_b64,
            "ik_dh_sig_b64": self.ik_dh_sig_b64,
            "device_auth_sig_b64": self.device_auth_sig_b64,
            "device_auth_issued_at": self.device_auth_issued_at,
            "spk_id": self.spk_id,
            "spk_priv_b64": self.spk_priv_b64,
            "spk_pub_b64": self.spk_pub_b64,
            "spk_sig_b64": self.spk_sig_b64,
            "opks": self.opks,
            "next_opk_id": self.next_opk_id,
        }

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "DeviceKeyMaterial":
        return cls(**data)


def verify_peer_bundle(expected_vid: str, expected_account_pub_b64: Optional[str], bundle: Dict[str, Any]) -> None:
    """Cryptographically verify a peer device prekey bundle against MITM / key substitution."""
    vid = bundle.get("vid")
    device_id = bundle.get("device_id")
    account_pub_b64 = bundle.get("account_pub")
    dev_sig_pub_b64 = bundle.get("device_sig_pub")
    dev_dh_pub_b64 = bundle.get("device_dh_pub")
    ik_dh_sig_b64 = bundle.get("ik_dh_sig")
    dev_auth_sig_b64 = bundle.get("device_auth_sig")
    issued_at = bundle.get("device_auth_issued_at")
    spk_id = bundle.get("spk_id")
    spk_pub_b64 = bundle.get("spk_pub")
    spk_sig_b64 = bundle.get("spk_sig")

    if vid != expected_vid:
        raise CryptoVerificationError(f"Bundle VID mismatch: expected {expected_vid}, got {vid}")
    if expected_account_pub_b64 and account_pub_b64 != expected_account_pub_b64:
        raise CryptoVerificationError("Peer account identity key changed (possible MITM or key rotation)")
    if not all([device_id, account_pub_b64, dev_sig_pub_b64, dev_dh_pub_b64, ik_dh_sig_b64, dev_auth_sig_b64, issued_at, spk_pub_b64, spk_sig_b64]):
        raise CryptoVerificationError("Incomplete peer prekey bundle")

    account_pub = b64d(account_pub_b64)
    # Verify VID actually hashes to account_pub
    from .primitives import vid_from_ed25519_pub
    if vid_from_ed25519_pub(account_pub) != expected_vid:
        raise CryptoVerificationError("Bundle account_pub does not match expected V-ID fingerprint")

    # 1. Verify account Ed25519 signature over device authorization certificate
    auth_msg = device_auth_message(vid, device_id, dev_sig_pub_b64, dev_dh_pub_b64, issued_at)
    if not ed25519_verify(account_pub, auth_msg, b64d(dev_auth_sig_b64)):
        raise CryptoVerificationError("Invalid account signature on peer device certificate")

    dev_sig_pub = b64d(dev_sig_pub_b64)
    # 2. Verify device Ed25519 signature over IK_dh binding
    if not ed25519_verify(dev_sig_pub, ik_dh_sign_message(device_id, dev_dh_pub_b64), b64d(ik_dh_sig_b64)):
        raise CryptoVerificationError("Invalid device signature over identity DH key")

    # 3. Verify device Ed25519 signature over Signed PreKey
    if not ed25519_verify(dev_sig_pub, spk_sign_message(int(spk_id), spk_pub_b64), b64d(spk_sig_b64)):
        raise CryptoVerificationError("Invalid device signature over Signed PreKey (MITM blocked)")


def x3dh_initiate(
    our_keys: DeviceKeyMaterial,
    peer_bundle: Dict[str, Any],
    expected_peer_account_pub_b64: Optional[str] = None,
) -> Tuple[bytes, Dict[str, Any]]:
    """Alice initiates an X3DH key agreement with Bob's verified prekey bundle."""
    verify_peer_bundle(peer_bundle["vid"], expected_peer_account_pub_b64, peer_bundle)

    our_ik_dh_priv = b64d(our_keys.device_dh_priv_b64)
    peer_ik_dh_pub = b64d(peer_bundle["device_dh_pub"])
    peer_spk_pub = b64d(peer_bundle["spk_pub"])

    ek_priv, ek_pub = x25519_generate()

    dh1 = x25519_dh(our_ik_dh_priv, peer_spk_pub)
    dh2 = x25519_dh(ek_priv, peer_ik_dh_pub)
    dh3 = x25519_dh(ek_priv, peer_spk_pub)

    ikm = X3DH_F + dh1 + dh2 + dh3
    used_opk_id: Optional[int] = None
    opk = peer_bundle.get("opk")
    if opk and opk.get("opk_pub"):
        dh4 = x25519_dh(ek_priv, b64d(opk["opk_pub"]))
        ikm += dh4
        used_opk_id = int(opk["opk_id"])

    sk = hkdf_sha256(ikm=ikm, salt=X3DH_SALT, info=X3DH_INFO, length=32)
    header = {
        "sender_vid": our_keys.vid,
        "sender_device_id": our_keys.device_id,
        "sender_account_pub": our_keys.account_pub_b64,
        "sender_device_sig_pub": our_keys.device_sig_pub_b64,
        "sender_ik_dh_pub": our_keys.device_dh_pub_b64,
        "sender_ik_dh_sig": our_keys.ik_dh_sig_b64,
        "sender_device_auth_sig": our_keys.device_auth_sig_b64,
        "sender_device_auth_issued_at": our_keys.device_auth_issued_at,
        "ek_pub": b64e(ek_pub),
        "used_spk_id": int(peer_bundle["spk_id"]),
        "used_opk_id": used_opk_id,
    }
    return sk, header


def x3dh_respond(
    our_keys: DeviceKeyMaterial,
    x3dh_header: Dict[str, Any],
    expected_sender_vid: str,
    expected_sender_account_pub_b64: Optional[str] = None,
) -> bytes:
    """Bob completes X3DH upon receiving Alice's initial message header and consumes OPK."""
    if x3dh_header.get("sender_vid") != expected_sender_vid:
        raise CryptoVerificationError("X3DH sender VID mismatch")

    sender_account_pub_b64 = x3dh_header["sender_account_pub"]
    if expected_sender_account_pub_b64 and sender_account_pub_b64 != expected_sender_account_pub_b64:
        raise CryptoVerificationError("Sender account identity key mismatch")

    sender_account_pub = b64d(sender_account_pub_b64)
    from .primitives import vid_from_ed25519_pub
    if vid_from_ed25519_pub(sender_account_pub) != expected_sender_vid:
        raise CryptoVerificationError("X3DH sender account_pub does not match VID")

    # Verify sender's device authorization certificate and IK_dh signature
    auth_msg = device_auth_message(
        expected_sender_vid,
        x3dh_header["sender_device_id"],
        x3dh_header["sender_device_sig_pub"],
        x3dh_header["sender_ik_dh_pub"],
        x3dh_header["sender_device_auth_issued_at"],
    )
    if not ed25519_verify(sender_account_pub, auth_msg, b64d(x3dh_header["sender_device_auth_sig"])):
        raise CryptoVerificationError("Invalid sender device authorization signature in X3DH header")
    if not ed25519_verify(
        b64d(x3dh_header["sender_device_sig_pub"]),
        ik_dh_sign_message(x3dh_header["sender_device_id"], x3dh_header["sender_ik_dh_pub"]),
        b64d(x3dh_header["sender_ik_dh_sig"]),
    ):
        raise CryptoVerificationError("Invalid sender IK_dh signature in X3DH header")

    if int(x3dh_header["used_spk_id"]) != our_keys.spk_id:
        raise CryptoVerificationError(f"Unknown Signed PreKey ID {x3dh_header['used_spk_id']}")

    sender_ik_dh_pub = b64d(x3dh_header["sender_ik_dh_pub"])
    sender_ek_pub = b64d(x3dh_header["ek_pub"])
    our_ik_dh_priv = b64d(our_keys.device_dh_priv_b64)
    our_spk_priv = b64d(our_keys.spk_priv_b64)

    dh1 = x25519_dh(our_spk_priv, sender_ik_dh_pub)
    dh2 = x25519_dh(our_ik_dh_priv, sender_ek_pub)
    dh3 = x25519_dh(our_spk_priv, sender_ek_pub)

    ikm = X3DH_F + dh1 + dh2 + dh3
    used_opk_id = x3dh_header.get("used_opk_id")
    if used_opk_id is not None:
        opk_key = str(int(used_opk_id))
        opk_entry = our_keys.opks.pop(opk_key, None)
        if not opk_entry:
            raise CryptoVerificationError(f"One-Time PreKey {used_opk_id} already consumed or missing (replay blocked)")
        dh4 = x25519_dh(b64d(opk_entry["priv_b64"]), sender_ek_pub)
        ikm += dh4

    return hkdf_sha256(ikm=ikm, salt=X3DH_SALT, info=X3DH_INFO, length=32)
