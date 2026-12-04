"""Standard audited cryptographic primitives via Python cryptography (OpenSSL-backed).

Zero custom cryptographic algorithms. All primitives use RFC-standardized constructions:
- Ed25519 (RFC 8032)
- X25519 (RFC 7748)
- HKDF-SHA256 (RFC 5869)
- HMAC-SHA256 (RFC 2104)
- AES-256-GCM (NIST SP 800-38D / RFC 5116)
- Scrypt (RFC 7914)
"""
from __future__ import annotations

import base64
import datetime as _dt
import hashlib
import hmac as _hmac
import json
from typing import Any, Tuple

from cryptography.exceptions import InvalidSignature, InvalidTag
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import (
    Ed25519PrivateKey,
    Ed25519PublicKey,
)
from cryptography.hazmat.primitives.asymmetric.x25519 import (
    X25519PrivateKey,
    X25519PublicKey,
)
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF
from cryptography.hazmat.primitives.kdf.scrypt import Scrypt

from .. import PROTOCOL_VERSION


class CryptoError(Exception):
    """Base error for AURUM IV cryptographic operations."""


class CryptoVerificationError(CryptoError):
    """Raised when signature, bundle, or key authenticity verification fails."""


class TamperDetectedError(CryptoError):
    """Raised when AEAD authentication tag or integrity digest verification fails."""


class ReplayDetectedError(CryptoError):
    """Raised when a replayed message ID or consumed ratchet counter is detected."""


def utc_now() -> str:
    return _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def b64e(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


def b64d(text: str) -> bytes:
    return base64.b64decode(text.encode("ascii"), validate=True)


def canonical_json(obj: Any) -> bytes:
    return json.dumps(obj, ensure_ascii=False, sort_keys=True, separators=(",", ":")).encode("utf-8")


def sha256_bytes(data: bytes) -> bytes:
    return hashlib.sha256(data).digest()


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def ed25519_generate() -> Tuple[bytes, bytes]:
    priv = Ed25519PrivateKey.generate()
    priv_raw = priv.private_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PrivateFormat.Raw,
        encryption_algorithm=serialization.NoEncryption(),
    )
    pub_raw = priv.public_key().public_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PublicFormat.Raw,
    )
    return priv_raw, pub_raw


def ed25519_sign(priv_raw: bytes, message: bytes) -> bytes:
    priv = Ed25519PrivateKey.from_private_bytes(priv_raw)
    return priv.sign(message)


def ed25519_verify(pub_raw: bytes, message: bytes, signature: bytes) -> bool:
    try:
        pub = Ed25519PublicKey.from_public_bytes(pub_raw)
        pub.verify(signature, message)
        return True
    except (InvalidSignature, ValueError):
        return False


def x25519_generate() -> Tuple[bytes, bytes]:
    priv = X25519PrivateKey.generate()
    priv_raw = priv.private_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PrivateFormat.Raw,
        encryption_algorithm=serialization.NoEncryption(),
    )
    pub_raw = priv.public_key().public_bytes(
        encoding=serialization.Encoding.Raw,
        format=serialization.PublicFormat.Raw,
    )
    return priv_raw, pub_raw


def x25519_dh(priv_raw: bytes, peer_pub_raw: bytes) -> bytes:
    priv = X25519PrivateKey.from_private_bytes(priv_raw)
    peer = X25519PublicKey.from_public_bytes(peer_pub_raw)
    shared = priv.exchange(peer)
    # RFC 7748 §6.1: reject all-zero shared secret from low-order points.
    if _hmac.compare_digest(shared, b"\x00" * 32):
        raise CryptoVerificationError("Rejected low-order X25519 public key (all-zero DH output)")
    return shared


def hkdf_sha256(ikm: bytes, salt: bytes, info: bytes, length: int) -> bytes:
    kdf = HKDF(
        algorithm=hashes.SHA256(),
        length=length,
        salt=salt if salt else None,
        info=info,
    )
    return kdf.derive(ikm)


def hmac_sha256(key: bytes, data: bytes) -> bytes:
    return _hmac.new(key, data, hashlib.sha256).digest()


def aes_gcm_encrypt(key: bytes, nonce: bytes, plaintext: bytes, aad: bytes = b"") -> bytes:
    if len(key) != 32:
        raise ValueError("AES-256-GCM requires a 32-byte key")
    if len(nonce) != 12:
        raise ValueError("AES-256-GCM requires a 12-byte nonce")
    return AESGCM(key).encrypt(nonce, plaintext, aad)


def aes_gcm_decrypt(key: bytes, nonce: bytes, ciphertext: bytes, aad: bytes = b"") -> bytes:
    if len(key) != 32:
        raise ValueError("AES-256-GCM requires a 32-byte key")
    if len(nonce) != 12:
        raise ValueError("AES-256-GCM requires a 12-byte nonce")
    try:
        return AESGCM(key).decrypt(nonce, ciphertext, aad)
    except InvalidTag as exc:
        raise TamperDetectedError("AEAD authentication tag verification failed") from exc


def scrypt_derive(
    passphrase: str,
    salt: bytes,
    length: int = 32,
    n: int = 2**15,
    r: int = 8,
    p: int = 1,
) -> bytes:
    kdf = Scrypt(salt=salt, length=length, n=n, r=r, p=p)
    return kdf.derive(passphrase.encode("utf-8"))


def vid_from_ed25519_pub(account_pub_raw: bytes) -> str:
    return f"vid:aurum:{sha256_hex(account_pub_raw)[:16]}"


def device_auth_message(
    vid: str,
    device_id: str,
    device_sig_pub_b64: str,
    device_dh_pub_b64: str,
    issued_at: str,
) -> bytes:
    return canonical_json(
        {
            "protocol": PROTOCOL_VERSION,
            "kind": "device_auth",
            "vid": vid,
            "device_id": device_id,
            "device_sig_pub": device_sig_pub_b64,
            "device_dh_pub": device_dh_pub_b64,
            "issued_at": issued_at,
        }
    )


def ik_dh_sign_message(device_id: str, device_dh_pub_b64: str) -> bytes:
    return canonical_json(
        {
            "protocol": PROTOCOL_VERSION,
            "kind": "ik_dh_binding",
            "device_id": device_id,
            "device_dh_pub": device_dh_pub_b64,
        }
    )


def spk_sign_message(spk_id: int, spk_pub_b64: str) -> bytes:
    return canonical_json(
        {
            "protocol": PROTOCOL_VERSION,
            "kind": "signed_prekey",
            "spk_id": spk_id,
            "spk_pub": spk_pub_b64,
        }
    )


def http_auth_message(
    method: str,
    path: str,
    timestamp: str,
    nonce: str,
    body_bytes: bytes,
) -> bytes:
    return canonical_json(
        {
            "protocol": PROTOCOL_VERSION,
            "kind": "http_request",
            "method": method.upper(),
            "path": path,
            "timestamp": timestamp,
            "nonce": nonce,
            "body_sha256": sha256_hex(body_bytes),
        }
    )
