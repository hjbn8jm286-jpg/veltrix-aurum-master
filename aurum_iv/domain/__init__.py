"""AURUM DOMAIN — Unique per-binding private communication domain system (Chapter 7)."""
from __future__ import annotations

from .manager import (
    AurumDomainError,
    AurumDomainManager,
    DomainAccessDeniedError,
    DomainAlreadyRetiredError,
    DomainRecord,
    VOS_PRIVATE_SCHEME,
)

__all__ = [
    "AurumDomainError",
    "AurumDomainManager",
    "DomainAccessDeniedError",
    "DomainAlreadyRetiredError",
    "DomainRecord",
    "VOS_PRIVATE_SCHEME",
]
