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


DEFAULT_CHUNK_SIZE = 256 * 1024  # 256 KiB per encrypted chunk


def encrypt_attachment_chunked(
    plaintext: bytes,
    *,
    relationship_id: str,
    attachment_id: str,
    filename: str,
    mime_type: str,
    kind: str = "file",
    chunk_size: int = DEFAULT_CHUNK_SIZE,
    thumbnail_bytes: bytes = b"",
) -> Tuple[list[bytes], Dict[str, Any]]:
    """Split large file into independently authenticated AES-256-GCM chunks for resumable transfer."""
    if chunk_size < 1024:
        raise ValueError("chunk_size must be at least 1024 bytes")
    file_key = secrets.token_bytes(32)
    chunks_ct: list[bytes] = []
    chunk_meta: list[Dict[str, Any]] = []
    total_len = len(plaintext)
    if total_len == 0:
        slices = [b""]
    else:
        slices = [plaintext[i : i + chunk_size] for i in range(0, total_len, chunk_size)]

    for idx, part in enumerate(slices):
        nonce = secrets.token_bytes(12)
        aad = f"aurum-iv/attachment-chunk/v1|{relationship_id}|{attachment_id}|{idx}|{len(slices)}".encode("utf-8")
        ct = aes_gcm_encrypt(file_key, nonce, part, aad)
        chunks_ct.append(ct)
        chunk_meta.append(
            {
                "index": idx,
                "nonce": b64e(nonce),
                "ciphertext_bytes": len(ct),
                "ciphertext_sha256": sha256_hex(ct),
            }
        )

    enc_thumb = None
    if thumbnail_bytes:
        tnonce = secrets.token_bytes(12)
        taad = f"aurum-iv/attachment-thumb/v1|{relationship_id}|{attachment_id}".encode("utf-8")
        tct = aes_gcm_encrypt(file_key, tnonce, thumbnail_bytes, taad)
        enc_thumb = {
            "nonce": b64e(tnonce),
            "ciphertext_b64": b64e(tct),
            "ciphertext_sha256": sha256_hex(tct),
        }

    descriptor = {
        "attachment_id": attachment_id,
        "kind": kind,
        "filename": filename,
        "mime_type": mime_type,
        "chunked": True,
        "chunk_size": chunk_size,
        "chunk_count": len(chunks_ct),
        "size_bytes": total_len,
        "file_key": b64e(file_key),
        "plaintext_sha256": sha256_hex(plaintext),
        "chunks": chunk_meta,
        "encrypted_thumbnail": enc_thumb,
    }
    return chunks_ct, descriptor


class ChunkedAttachmentAssembler:
    """Resumable chunked download/decrypt state machine with per-chunk and whole-file integrity verification."""

    def __init__(self, descriptor: Dict[str, Any], *, relationship_id: str):
        self.descriptor = descriptor
        self.relationship_id = relationship_id
        self.attachment_id = str(descriptor["attachment_id"])
        self.file_key = b64d(descriptor["file_key"])
        self.chunks_meta = list(descriptor["chunks"])
        self.total_chunks = len(self.chunks_meta)
        self._decrypted_parts: Dict[int, bytes] = {}

    def missing_indices(self) -> list[int]:
        return [i for i in range(self.total_chunks) if i not in self._decrypted_parts]

    @property
    def progress(self) -> float:
        if self.total_chunks == 0:
            return 1.0
        return round(len(self._decrypted_parts) / self.total_chunks, 4)

    def add_chunk(self, index: int, ciphertext: bytes) -> None:
        if index < 0 or index >= self.total_chunks:
            raise TamperDetectedError("Chunk index out of bounds")
        meta = self.chunks_meta[index]
        if not hmac.compare_digest(str(meta["ciphertext_sha256"]), sha256_hex(ciphertext)):
            raise TamperDetectedError(f"Chunk {index} ciphertext SHA-256 mismatch")
        nonce = b64d(meta["nonce"])
        aad = f"aurum-iv/attachment-chunk/v1|{self.relationship_id}|{self.attachment_id}|{index}|{self.total_chunks}".encode("utf-8")
        pt = aes_gcm_decrypt(self.file_key, nonce, ciphertext, aad)
        self._decrypted_parts[index] = pt

    def finalize(self) -> bytes:
        missing = self.missing_indices()
        if missing:
            raise TamperDetectedError(f"Cannot finalize chunked attachment; missing chunks: {missing}")
        assembled = b"".join(self._decrypted_parts[i] for i in range(self.total_chunks))
        if not hmac.compare_digest(str(self.descriptor["plaintext_sha256"]), sha256_hex(assembled)):
            raise TamperDetectedError("Assembled attachment plaintext SHA-256 mismatch")
        return assembled

