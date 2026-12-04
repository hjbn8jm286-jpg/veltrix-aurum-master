"""Encrypted local vault (at-rest SQLite payload encryption) and authenticated encrypted backup.

Uses Scrypt (memory-hard KDF) + AES-256-GCM.
Honest disclosure: software vault on Host Bridge (hardware_hsm=False).
"""
from __future__ import annotations

import json
import secrets
from typing import Any, Dict, Optional

from .primitives import (
    TamperDetectedError,
    aes_gcm_decrypt,
    aes_gcm_encrypt,
    b64d,
    b64e,
    canonical_json,
    hkdf_sha256,
    scrypt_derive,
    utc_now,
)

BACKUP_FORMAT_VERSION = "aurum-iv-backup-v1"
VAULT_ENVELOPE_VERSION = "aurum-iv-local-v1"
DEFAULT_SCRYPT_N = 2**15


class LocalVault:
    """Protects private keys, ratchet state, and local database payloads at rest."""

    def __init__(self, master_key: bytes, *, scrypt_n: int = DEFAULT_SCRYPT_N):
        if len(master_key) != 32:
            raise ValueError("Master key must be 32 bytes")
        self._master_key = master_key
        self.scrypt_n = scrypt_n

    @classmethod
    def from_passphrase(
        cls,
        passphrase: str,
        salt: bytes,
        *,
        scrypt_n: int = DEFAULT_SCRYPT_N,
    ) -> "LocalVault":
        if len(passphrase) < 6:
            raise ValueError("Vault passphrase must be at least 6 characters")
        mk = scrypt_derive(passphrase, salt, length=32, n=scrypt_n)
        return cls(mk, scrypt_n=scrypt_n)

    def _subkey(self, purpose: str) -> bytes:
        return hkdf_sha256(
            ikm=self._master_key,
            salt=b"aurum-iv-local-subkey",
            info=purpose.encode("utf-8"),
            length=32,
        )

    def verifier_token(self) -> str:
        return b64e(self._subkey("vault:passphrase-verifier"))

    def seal_bytes(self, plaintext: bytes, *, purpose: str, aad: str = "") -> str:
        key = self._subkey(purpose)
        nonce = secrets.token_bytes(12)
        aad_bytes = f"{VAULT_ENVELOPE_VERSION}|{purpose}|{aad}".encode("utf-8")
        ct = aes_gcm_encrypt(key, nonce, plaintext, aad_bytes)
        return json.dumps(
            {
                "v": VAULT_ENVELOPE_VERSION,
                "p": purpose,
                "n": b64e(nonce),
                "c": b64e(ct),
            },
            separators=(",", ":"),
        )

    def open_bytes(self, sealed_json: str, *, purpose: str, aad: str = "") -> bytes:
        try:
            env = json.loads(sealed_json)
            if env.get("v") != VAULT_ENVELOPE_VERSION or env.get("p") != purpose:
                raise TamperDetectedError("Local vault envelope header mismatch")
            nonce = b64d(env["n"])
            ct = b64d(env["c"])
        except TamperDetectedError:
            raise
        except Exception as exc:
            raise TamperDetectedError(f"Corrupted local vault envelope: {exc}") from exc
        key = self._subkey(purpose)
        aad_bytes = f"{VAULT_ENVELOPE_VERSION}|{purpose}|{aad}".encode("utf-8")
        return aes_gcm_decrypt(key, nonce, ct, aad_bytes)

    def seal_json(self, obj: Any, *, purpose: str, aad: str = "") -> str:
        raw = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        return self.seal_bytes(raw, purpose=purpose, aad=aad)

    def open_json(self, sealed_json: str, *, purpose: str, aad: str = "") -> Any:
        raw = self.open_bytes(sealed_json, purpose=purpose, aad=aad)
        return json.loads(raw.decode("utf-8"))


def export_encrypted_backup(
    passphrase: str,
    payload: Dict[str, Any],
    *,
    scrypt_n: int = DEFAULT_SCRYPT_N,
) -> bytes:
    """Create a portable Scrypt + AES-256-GCM authenticated encrypted backup bundle."""
    if len(passphrase) < 8:
        raise ValueError("Backup passphrase must be at least 8 characters")
    salt = secrets.token_bytes(16)
    nonce = secrets.token_bytes(12)
    key = scrypt_derive(passphrase, salt, length=32, n=scrypt_n)
    header = {
        "format": BACKUP_FORMAT_VERSION,
        "kdf": "scrypt",
        "scrypt_n": scrypt_n,
        "scrypt_r": 8,
        "scrypt_p": 1,
        "salt": b64e(salt),
        "nonce": b64e(nonce),
        "created_at": utc_now(),
    }
    aad = canonical_json(header)
    ct = aes_gcm_encrypt(key, nonce, canonical_json(payload), aad)
    bundle = {
        "header": header,
        "ciphertext": b64e(ct),
    }
    return canonical_json(bundle)


def import_encrypted_backup(passphrase: str, bundle_bytes: bytes) -> Dict[str, Any]:
    """Authenticate and decrypt a portable AURUM IV encrypted backup bundle."""
    try:
        bundle = json.loads(bundle_bytes.decode("utf-8"))
        header = bundle["header"]
        if header.get("format") != BACKUP_FORMAT_VERSION:
            raise TamperDetectedError("Unsupported backup format version")
        salt = b64d(header["salt"])
        nonce = b64d(header["nonce"])
        ct = b64d(bundle["ciphertext"])
        n = int(header["scrypt_n"])
        r = int(header["scrypt_r"])
        p = int(header["scrypt_p"])
    except TamperDetectedError:
        raise
    except Exception as exc:
        raise TamperDetectedError(f"Malformed backup bundle: {exc}") from exc

    # Bound attacker-controlled KDF cost so a hostile bundle cannot exhaust memory/CPU.
    if n < 2**10 or n > 2**20 or n & (n - 1) or not (1 <= r <= 16) or not (1 <= p <= 4):
        raise TamperDetectedError("Backup KDF parameters outside accepted bounds")
    key = scrypt_derive(passphrase, salt, length=32, n=n, r=r, p=p)
    aad = canonical_json(header)
    pt = aes_gcm_decrypt(key, nonce, ct, aad)
    return json.loads(pt.decode("utf-8"))
