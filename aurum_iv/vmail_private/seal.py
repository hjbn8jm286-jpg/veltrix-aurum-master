"""Client-side sealing for V-Mail Private letter bodies.

V-Mail Private SQLite / relay may only persist opaque AEAD ciphertext.
Content keys travel exclusively inside the Olm/Double-Ratchet E2EE payload
(`vmail_seal`), never beside plaintext title/body on the V-Mail store.
"""
from __future__ import annotations

import json
import secrets
from typing import Any, Dict, Tuple

from ..crypto.primitives import (
    TamperDetectedError,
    aes_gcm_decrypt,
    aes_gcm_encrypt,
    b64d,
    b64e,
    sha256_hex,
)

VMAIL_SEAL_VERSION = 1
VMAIL_SEAL_ALG = "AES-256-GCM"
_AAD_PREFIX = b"aurum-iv/vmail-private/letter/v1|"


def _aad(relationship_id: str, letter_id: str) -> bytes:
    return _AAD_PREFIX + f"{relationship_id}|{letter_id}".encode("utf-8")


def seal_letter_payload(
    plaintext: bytes,
    *,
    relationship_id: str,
    letter_id: str,
) -> Tuple[str, Dict[str, Any]]:
    """AES-256-GCM seal letter JSON bytes → (ciphertext_b64, vmail_seal descriptor)."""
    if not plaintext:
        raise ValueError("letter plaintext cannot be empty")
    key = secrets.token_bytes(32)
    nonce = secrets.token_bytes(12)
    aad = _aad(relationship_id, letter_id)
    ct = aes_gcm_encrypt(key, nonce, plaintext, aad)
    # blob = version(1) || nonce(12) || ciphertext+tag
    blob = bytes([VMAIL_SEAL_VERSION]) + nonce + ct
    seal = {
        "v": VMAIL_SEAL_VERSION,
        "alg": VMAIL_SEAL_ALG,
        "key_b64": b64e(key),
        "nonce_b64": b64e(nonce),
        "letter_id": letter_id,
        "relationship_id": relationship_id,
        "plaintext_sha256": sha256_hex(plaintext),
        "ciphertext_sha256": sha256_hex(blob),
    }
    return b64e(blob), seal


def open_letter_payload(ciphertext_b64: str, seal: Dict[str, Any]) -> bytes:
    """Open a sealed V-Mail letter blob using the Olm-delivered seal descriptor."""
    if not isinstance(seal, dict):
        raise TamperDetectedError("vmail_seal missing or invalid")
    if int(seal.get("v") or 0) != VMAIL_SEAL_VERSION:
        raise TamperDetectedError(f"unsupported vmail_seal version: {seal.get('v')}")
    if seal.get("alg") != VMAIL_SEAL_ALG:
        raise TamperDetectedError(f"unsupported vmail_seal alg: {seal.get('alg')}")

    blob = b64d(ciphertext_b64)
    expected_ct = str(seal.get("ciphertext_sha256") or "")
    if expected_ct and sha256_hex(blob) != expected_ct:
        raise TamperDetectedError("V-Mail ciphertext SHA-256 mismatch")

    if len(blob) < 1 + 12 + 16:
        raise TamperDetectedError("V-Mail ciphertext too short")
    if blob[0] != VMAIL_SEAL_VERSION:
        raise TamperDetectedError("V-Mail ciphertext version mismatch")

    nonce = blob[1:13]
    ct = blob[13:]
    # Prefer nonce from blob; seal.nonce_b64 must match when present.
    if seal.get("nonce_b64") and b64d(str(seal["nonce_b64"])) != nonce:
        raise TamperDetectedError("V-Mail nonce mismatch")

    key = b64d(str(seal["key_b64"]))
    aad = _aad(str(seal["relationship_id"]), str(seal["letter_id"]))
    plaintext = aes_gcm_decrypt(key, nonce, ct, aad)

    expected_pt = str(seal.get("plaintext_sha256") or "")
    if expected_pt and sha256_hex(plaintext) != expected_pt:
        raise TamperDetectedError("V-Mail plaintext SHA-256 mismatch")
    return plaintext


def looks_like_plaintext_json_letter(ct_raw: bytes) -> bool:
    """True when ciphertext_b64 is smuggling UTF-8 JSON with letter plaintext fields."""
    try:
        obj = json.loads(ct_raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError, ValueError):
        return False
    if not isinstance(obj, dict):
        return False
    return any(k in obj for k in ("body", "title", "subject", "plaintext", "body_text", "body_html"))
