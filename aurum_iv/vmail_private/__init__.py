"""V-Mail Private SDK (vmail-private-sdk/1.0) — isolated 1:1 private letters for AURUM IV (Chapter 8)."""
from __future__ import annotations

from .sdk import (
    VMAIL_PRIVATE_SDK_VERSION,
    PrivateLetter,
    PrivateMailDomain,
    VMailIsolationError,
    VMailPrivateError,
    VMailPrivateSDK,
)
from .seal import open_letter_payload, seal_letter_payload

__all__ = [
    "VMAIL_PRIVATE_SDK_VERSION",
    "PrivateLetter",
    "PrivateMailDomain",
    "VMailIsolationError",
    "VMailPrivateError",
    "VMailPrivateSDK",
    "seal_letter_payload",
    "open_letter_payload",
]
