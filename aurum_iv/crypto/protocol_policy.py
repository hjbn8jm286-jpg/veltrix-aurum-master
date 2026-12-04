"""Aeternum session-protocol negotiation and anti-downgrade policy.

Olm (aurum-iv/2 via vodozemac) is the default for new sessions when the
crypto-core binary is available. Legacy aurum-iv/1 is never selected silently
when Olm is required — attackers cannot induce a silent downgrade.
"""
from __future__ import annotations

import os
from dataclasses import dataclass
from typing import Any, Dict, Optional

from .. import PROTOCOL_VERSION, PROTOCOL_VERSION_OLM
from .primitives import CryptoError
from .vodozemac_bridge import find_crypto_core_binary


class ProtocolNegotiationError(CryptoError):
    """Raised when peers cannot agree on a permitted session protocol."""


class ProtocolDowngradeError(CryptoError):
    """Raised when an inbound envelope attempts a forbidden protocol downgrade."""


@dataclass(frozen=True)
class SessionCryptoPolicy:
    """Resolved local policy for one device."""

    prefer_olm: bool
    require_olm: bool
    allow_legacy: bool
    crypto_core_available: bool

    @property
    def default_wire_protocol(self) -> str:
        if self.require_olm or self.prefer_olm:
            return PROTOCOL_VERSION_OLM
        return PROTOCOL_VERSION

    def describe(self) -> Dict[str, Any]:
        return {
            "prefer_olm": self.prefer_olm,
            "require_olm": self.require_olm,
            "allow_legacy": self.allow_legacy,
            "crypto_core_available": self.crypto_core_available,
            "default_wire_protocol": self.default_wire_protocol,
            "legacy_protocol": PROTOCOL_VERSION,
            "olm_protocol": PROTOCOL_VERSION_OLM,
        }


def _env_flag(name: str) -> Optional[bool]:
    raw = os.environ.get(name)
    if raw is None:
        return None
    v = raw.strip().lower()
    if v in ("1", "true", "yes", "on"):
        return True
    if v in ("0", "false", "no", "off"):
        return False
    return None


def resolve_session_crypto_policy(
    *,
    prefer_olm: Optional[bool] = None,
    allow_legacy: Optional[bool] = None,
    require_olm: Optional[bool] = None,
) -> SessionCryptoPolicy:
    """Aeternum defaults: Olm on when crypto-core exists; no silent legacy fallback."""
    core = find_crypto_core_binary() is not None
    env_prefer = _env_flag("AURUM_PREFER_OLM")
    env_allow = _env_flag("AURUM_ALLOW_LEGACY")
    env_require = _env_flag("AURUM_REQUIRE_OLM")

    if prefer_olm is None:
        prefer_olm = env_prefer if env_prefer is not None else core
    else:
        prefer_olm = bool(prefer_olm)

    if require_olm is None:
        # When Olm is preferred and core is present, require it for NEW sessions.
        require_olm = env_require if env_require is not None else (prefer_olm and core)
    else:
        require_olm = bool(require_olm)

    if allow_legacy is None:
        # Legacy only for explicit migration / historical regression harness.
        allow_legacy = env_allow if env_allow is not None else False
    else:
        allow_legacy = bool(allow_legacy)

    if require_olm and not core:
        raise ProtocolNegotiationError(
            "Olm is required but aurum-crypto-core is not available. "
            "Build native/crypto-core or set AURUM_REQUIRE_OLM=0 with AURUM_ALLOW_LEGACY=1 for migration only."
        )
    if prefer_olm and not core:
        # Cannot prefer what we cannot run — fall back only if legacy explicitly allowed.
        if not allow_legacy:
            raise ProtocolNegotiationError(
                "prefer_olm=True but aurum-crypto-core missing; refusing silent legacy fallback"
            )
        prefer_olm = False
        require_olm = False

    return SessionCryptoPolicy(
        prefer_olm=prefer_olm,
        require_olm=require_olm,
        allow_legacy=allow_legacy,
        crypto_core_available=core,
    )


def assert_outbound_protocol_allowed(
    policy: SessionCryptoPolicy,
    *,
    existing_backend: Optional[str],
    peer_offers_olm: bool,
) -> str:
    """Return backend to use ('olm'|'legacy') or raise."""
    if existing_backend == "olm":
        return "olm"
    if existing_backend == "legacy":
        if policy.allow_legacy:
            return "legacy"
        raise ProtocolDowngradeError(
            "Existing legacy session cannot continue under Olm-required policy; "
            "unbind/rebind to migrate, or set AURUM_ALLOW_LEGACY=1 for migration only"
        )
    # New session
    if policy.require_olm or policy.prefer_olm:
        if not peer_offers_olm:
            raise ProtocolNegotiationError(
                "Peer does not offer Olm (aurum-iv/2) prekeys; refusing silent legacy downgrade"
            )
        return "olm"
    if not policy.allow_legacy:
        raise ProtocolNegotiationError("Legacy sessions are disabled by local policy")
    return "legacy"


def assert_inbound_protocol_allowed(
    policy: SessionCryptoPolicy,
    *,
    envelope_protocol: str,
    existing_backend: Optional[str],
) -> None:
    is_olm = envelope_protocol == PROTOCOL_VERSION_OLM
    is_legacy = envelope_protocol == PROTOCOL_VERSION or (
        not is_olm and envelope_protocol.startswith("aurum-iv/")
    )

    if existing_backend == "olm" and not is_olm:
        raise ProtocolDowngradeError("Rejecting legacy envelope against an established Olm session")
    if existing_backend == "legacy" and is_olm and not policy.prefer_olm and not policy.require_olm:
        # Allow upgrade path into Olm when policy permits prefer/require.
        pass

    if is_olm:
        if not policy.crypto_core_available:
            raise ProtocolNegotiationError("Olm envelope received but crypto-core unavailable")
        return

    # Legacy inbound
    if existing_backend == "legacy" and policy.allow_legacy:
        return
    if existing_backend is None and policy.require_olm:
        raise ProtocolDowngradeError(
            "Rejecting legacy first message under Olm-required policy (anti-downgrade)"
        )
    if existing_backend is None and not policy.allow_legacy:
        raise ProtocolDowngradeError(
            "Rejecting legacy first message; legacy not permitted for new sessions"
        )
    if not policy.allow_legacy and existing_backend != "legacy":
        raise ProtocolDowngradeError("Legacy protocol is not permitted by local policy")
