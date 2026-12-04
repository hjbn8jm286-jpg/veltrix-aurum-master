"""Client-side E2E encrypted attachment sealing & opening (AES-256-GCM + SHA-256).

The relay server and V-Drive store only opaque ciphertext blobs. File keys,
nonces, filenames, MIME types, and plaintext digests travel exclusively inside
Double Ratchet E2E encrypted messages.
"""
from __future__ import annotations

import hmac
import secrets
from typing import Any, Dict, Tuple

from .primitives import (
    TamperDetectedError,
    aes_gcm_decrypt,
    aes_gcm_encrypt,
    b64d,
    b64e,
    sha256_hex,
)


def _attachment_aad(relationship_id: str, attachment_id: str) -> bytes:
    return f"aurum-iv/attachment/v1|{relationship_id}|{attachment_id}".encode("utf-8")


def encrypt_attachment(
    plaintext: bytes,
    *,
    relationship_id: str,
    attachment_id: str,
    filename: str,
    mime_type: str,
    kind: str = "file",
) -> Tuple[bytes, Dict[str, Any]]:
    file_key = secrets.token_bytes(32)
    file_nonce = secrets.token_bytes(12)
    aad = _attachment_aad(relationship_id, attachment_id)
    ciphertext = aes_gcm_encrypt(file_key, file_nonce, plaintext, aad)
    descriptor = {
        "attachment_id": attachment_id,
        "kind": kind,  # "image" | "voice" | "file" | "handwriting"
        "filename": filename,
        "mime_type": mime_type,
        "size_bytes": len(plaintext),
        "ciphertext_bytes": len(ciphertext),
        "file_key": b64e(file_key),
        "file_nonce": b64e(file_nonce),
        "plaintext_sha256": sha256_hex(plaintext),
        "ciphertext_sha256": sha256_hex(ciphertext),
    }
    return ciphertext, descriptor


def decrypt_attachment(
    ciphertext: bytes,
    descriptor: Dict[str, Any],
    *,
    relationship_id: str,
) -> bytes:
    att_id = str(descriptor["attachment_id"])
    expected_ct_hash = str(descriptor["ciphertext_sha256"])
    actual_ct_hash = sha256_hex(ciphertext)
    if not hmac.compare_digest(expected_ct_hash, actual_ct_hash):
        raise TamperDetectedError("Attachment ciphertext SHA-256 digest mismatch")

    file_key = b64d(descriptor["file_key"])
    file_nonce = b64d(descriptor["file_nonce"])
    aad = _attachment_aad(relationship_id, att_id)
    plaintext = aes_gcm_decrypt(file_key, file_nonce, ciphertext, aad)

    expected_pt_hash = str(descriptor["plaintext_sha256"])
    actual_pt_hash = sha256_hex(plaintext)
    if not hmac.compare_digest(expected_pt_hash, actual_pt_hash):
        raise TamperDetectedError("Attachment plaintext SHA-256 digest mismatch")
    return plaintext
