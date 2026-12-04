#!/usr/bin/env python3
"""
CIVITAS Chapter 11: Independent RFC 9605 SFrame Reference Implementation & Cross-Interop Test.

Independently implements RFC 9605 cipher suite 0x0005 (AES_256_GCM_SHA512_128) using Python's
`cryptography` (OpenSSL backend) directly from RFC 9605 Sections 4.2, 4.3, 4.4, and 4.5.1,
and cross-verifies byte-for-byte against the compiled Swift CryptoKit `AurumSFrameCipher`
implementation in AURUMCore.
"""
from __future__ import annotations

import hashlib
import hmac
import os
import re
import struct
import subprocess
import sys
from pathlib import Path

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

SUITE_AES_256_GCM_SHA512_128 = 0x0005  # RFC 9605 Section 4.5.1 Table 1


def hkdf_sha512_extract(salt: bytes, ikm: bytes) -> bytes:
    if not salt:
        salt = b"\x00" * 64
    return hmac.new(salt, ikm, hashlib.sha512).digest()


def hkdf_sha512_expand(prk: bytes, info: bytes, length: int) -> bytes:
    out = b""
    t = b""
    counter = 1
    while len(out) < length:
        t = hmac.new(prk, t + info + bytes([counter]), hashlib.sha512).digest()
        out += t
        counter += 1
    return out[:length]


def rfc9605_derive_key_salt(base_key: bytes, kid: int, suite_id: int = SUITE_AES_256_GCM_SHA512_128) -> tuple[bytes, bytes]:
    """RFC 9605 Section 4.3 key derivation."""
    prk = hkdf_sha512_extract(b"", base_key)
    key_label = b"SFrame 1.0 Secret key " + struct.pack(">QH", kid, suite_id)
    salt_label = b"SFrame 1.0 Secret salt " + struct.pack(">QH", kid, suite_id)
    key = hkdf_sha512_expand(prk, key_label, 32)
    salt = hkdf_sha512_expand(prk, salt_label, 12)
    return key, salt


def rfc9605_min_be(v: int) -> bytes:
    raw = struct.pack(">Q", v).lstrip(b"\x00")
    return raw if raw else b"\x00"


def rfc9605_encode_header(kid: int, ctr: int) -> bytes:
    """RFC 9605 Section 4.2 minimal header encoding."""
    cfg = 0
    k_bytes = b""
    if kid < 8:
        cfg |= (kid & 0x07) << 4
    else:
        k_bytes = rfc9605_min_be(kid)
        cfg |= 0x80 | ((len(k_bytes) - 1) << 4)
    c_bytes = b""
    if ctr < 8:
        cfg |= ctr & 0x07
    else:
        c_bytes = rfc9605_min_be(ctr)
        cfg |= 0x08 | (len(c_bytes) - 1)
    return bytes([cfg]) + k_bytes + c_bytes


def rfc9605_nonce(salt: bytes, ctr: int) -> bytes:
    """RFC 9605 Section 4.4: nonce = salt XOR zero_pad_12(be64(ctr))."""
    ctr_12 = b"\x00\x00\x00\x00" + struct.pack(">Q", ctr)
    return bytes(a ^ b for a, b in zip(salt, ctr_12))


def rfc9605_seal(base_key: bytes, kid: int, ctr: int, plaintext: bytes, metadata: bytes = b"") -> bytes:
    key, salt = rfc9605_derive_key_salt(base_key, kid)
    header = rfc9605_encode_header(kid, ctr)
    nonce = rfc9605_nonce(salt, ctr)
    aad = header + metadata
    ct_and_tag = AESGCM(key).encrypt(nonce, plaintext, aad)
    return header + ct_and_tag


def rfc9605_open(base_key: bytes, packet: bytes, metadata: bytes = b"") -> tuple[int, int, bytes]:
    cfg = packet[0]
    x = (cfg & 0x80) != 0
    k_field = (cfg >> 4) & 0x07
    s = (cfg & 0x08) != 0
    l_field = cfg & 0x07
    pos = 1
    if not x:
        kid = k_field
    else:
        klen = k_field + 1
        kb = packet[pos : pos + klen]
        assert kb[0] != 0, "non-minimal KID"
        kid = int.from_bytes(kb, "big")
        assert kid >= 8, "non-minimal KID < 8"
        pos += klen
    if not s:
        ctr = l_field
    else:
        clen = l_field + 1
        cb = packet[pos : pos + clen]
        assert cb[0] != 0, "non-minimal CTR"
        ctr = int.from_bytes(cb, "big")
        assert ctr >= 8, "non-minimal CTR < 8"
        pos += clen
    header = packet[:pos]
    key, salt = rfc9605_derive_key_salt(base_key, kid)
    nonce = rfc9605_nonce(salt, ctr)
    pt = AESGCM(key).decrypt(nonce, packet[pos:], header + metadata)
    return kid, ctr, pt


def main() -> int:
    repo = Path(__file__).resolve().parent.parent
    macos_pkg = repo / "native" / "macos" / "AURUMIV"

    # 1. Compute reference RFC 9605 vector in independent Python/OpenSSL implementation
    base_key = bytes(range(32))
    kid = 0x1234
    ctr = 0
    pt = b"RFC9605-CIVITAS-VECTOR-AES256GCM-SHA512"
    meta = b"aurum-aad-meta"
    py_pkt = rfc9605_seal(base_key, kid, ctr, pt, meta)
    py_hex = py_pkt.hex()
    d_kid, d_ctr, d_pt = rfc9605_open(base_key, py_pkt, meta)
    assert (d_kid, d_ctr, d_pt) == (kid, ctr, pt)

    # 2. Invoke Swift XCTest to compute the exact same vector with CryptoKit AurumSFrameCipher
    env = dict(os.environ)
    env["CIVITAS_PRINT_RFC9605_VECTOR"] = "1"
    proc = subprocess.run(
        ["swift", "test", "--filter", "testCivitasRFC9605ComplianceAndCrossImplementationVector"],
        cwd=str(macos_pkg),
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    combined = proc.stdout + "\n" + proc.stderr
    if proc.returncode != 0:
        print(combined)
        return proc.returncode

    m = re.search(r"CIVITAS_RFC9605_SWIFT_HEX=([0-9a-f]+)", combined)
    if not m:
        print("ERROR: Swift test did not emit CIVITAS_RFC9605_SWIFT_HEX")
        print(combined)
        return 1
    swift_hex = m.group(1)

    # 3. Byte-for-byte comparison & cross-decryption!
    assert swift_hex == py_hex, f"MISMATCH:\n  python={py_hex}\n  swift ={swift_hex}"
    cross_kid, cross_ctr, cross_pt = rfc9605_open(base_key, bytes.fromhex(swift_hex), meta)
    assert (cross_kid, cross_ctr, cross_pt) == (kid, ctr, pt)

    print("=== CIVITAS Chapter 11: RFC 9605 (0x0005) Independent Cross-Impl Interop PASS ===")
    print(f"  Cipher Suite  : 0x{SUITE_AES_256_GCM_SHA512_128:04X} (AES_256_GCM_SHA512_128)")
    print(f"  Header bytes  : {py_pkt[:3].hex()} (KID=0x{kid:x}, CTR={ctr})")
    print(f"  Python/OpenSSL: {py_hex}")
    print(f"  Swift/CryptoKt: {swift_hex}")
    print("  Byte-for-byte : EXACT MATCH (100%)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
