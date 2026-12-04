"""Deterministic 60-digit Safety Number and verification visual matrix SVG.

Follows Signal's iterative SHA-512 fingerprint design (5200 iterations per party,
sorted symmetrically so both endpoints always derive the exact same 60-digit code).
"""
from __future__ import annotations

import hashlib
from typing import Dict, Tuple

SAFETY_NUMBER_VERSION = b"\x00\x01"
SAFETY_NUMBER_ITERATIONS = 5200


def _party_fingerprint(vid: str, account_pub_raw: bytes, device_dh_pub_raw: bytes) -> str:
    seed = SAFETY_NUMBER_VERSION + account_pub_raw + device_dh_pub_raw + vid.encode("utf-8")
    digest = seed
    for _ in range(SAFETY_NUMBER_ITERATIONS):
        digest = hashlib.sha512(digest + account_pub_raw).digest()
    # Extract 6 chunks of 5 bytes -> 6 groups of 5 decimal digits = 30 digits per party
    groups = []
    for i in range(6):
        chunk = int.from_bytes(digest[i * 5 : (i + 1) * 5], "big") % 100000
        groups.append(f"{chunk:05d}")
    return "".join(groups)


def compute_safety_number(
    vid_a: str,
    account_pub_a: bytes,
    device_dh_pub_a: bytes,
    vid_b: str,
    account_pub_b: bytes,
    device_dh_pub_b: bytes,
) -> Dict[str, str]:
    parties: Tuple[Tuple[str, bytes, bytes], Tuple[str, bytes, bytes]] = tuple(
        sorted(
            [
                (vid_a, account_pub_a, device_dh_pub_a),
                (vid_b, account_pub_b, device_dh_pub_b),
            ],
            key=lambda x: (x[0], x[1], x[2]),
        )
    )
    fp1 = _party_fingerprint(*parties[0])
    fp2 = _party_fingerprint(*parties[1])
    raw60 = fp1 + fp2
    groups = [raw60[i : i + 5] for i in range(0, 60, 5)]
    formatted = " ".join(groups)
    rows = [" ".join(groups[0:4]), " ".join(groups[4:8]), " ".join(groups[8:12])]
    digest_hex = hashlib.sha256(raw60.encode("ascii")).hexdigest()
    return {
        "raw": raw60,
        "formatted": formatted,
        "rows": "\n".join(rows),
        "short_fingerprint": digest_hex[:12].upper(),
        "verify_uri": f"aurum4://verify?sn={raw60}",
    }


def _place_finder(grid, r0: int, c0: int) -> None:
    for r in range(7):
        for c in range(7):
            on = (
                r in (0, 6)
                or c in (0, 6)
                or (2 <= r <= 4 and 2 <= c <= 4)
            )
            grid[r0 + r][c0 + c] = 1 if on else 0


def safety_number_svg(safety_raw: str, accent_hex: str = "#C9A86A", bg_hex: str = "#0B0B0D") -> str:
    """Render a deterministic 21x21 visual verification code SVG with finder patterns."""
    size = 21
    grid = [[-1 for _ in range(size)] for _ in range(size)]
    _place_finder(grid, 0, 0)
    _place_finder(grid, 0, size - 7)
    _place_finder(grid, size - 7, 0)
    # Separator quiet margins around finders
    for i in range(8):
        for r, c in [
            (7, i), (i, 7),
            (7, size - 1 - i), (i, size - 8),
            (size - 8, i), (size - 1 - i, 7),
        ]:
            if 0 <= r < size and 0 <= c < size and grid[r][c] == -1:
                grid[r][c] = 0

    # Fill remaining cells deterministically from SHA-512 stream of safety_raw
    stream = bytearray()
    ctr = 0
    while len(stream) < 64:
        stream.extend(hashlib.sha512(f"aurum-qr:{safety_raw}:{ctr}".encode("ascii")).digest())
        ctr += 1

    bit_idx = 0
    for r in range(size):
        for c in range(size):
            if grid[r][c] == -1:
                byte = stream[bit_idx // 8]
                bit = (byte >> (7 - (bit_idx % 8))) & 1
                grid[r][c] = bit
                bit_idx += 1

    cell = 8
    pad = 16
    dim = size * cell + pad * 2
    rects = []
    for r in range(size):
        for c in range(size):
            if grid[r][c] == 1:
                x = pad + c * cell
                y = pad + r * cell
                rects.append(f'<rect x="{x}" y="{y}" width="{cell}" height="{cell}" rx="1.2" fill="{accent_hex}"/>')

    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {dim} {dim}" '
        f'width="{dim}" height="{dim}" role="img" aria-label="AURUM IV Safety Verification Code">'
        f'<rect width="{dim}" height="{dim}" rx="12" fill="{bg_hex}" stroke="{accent_hex}" stroke-opacity="0.35"/>'
        + "".join(rects)
        + "</svg>"
    )
