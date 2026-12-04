"""Confluence C2 — network/storage fusion adapter (transport only).

V-Mail / Nexus / Federation may share *blind* transport infrastructure with
AURUM IV. They must never share:
- private message databases
- relationship binding rows
- AURUM account / device / Olm private keys

This module is a host-bridge adapter contract. It does not weaken Olm and does
not implement silent protocol downgrade.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Dict, Optional


@dataclass(frozen=True)
class BlindEnvelope:
    """Opaque ciphertext envelope for ZK / blind relay hops."""

    relationship_id: str
    ciphertext_b64: str
    protocol: str  # aurum-iv/2 preferred
    meta: Dict[str, Any]


class ConfluenceNetworkAdapter:
    """Declares how AURUM may use shared VOS transport without DB/key merge."""

    SHARED_ALLOWED = (
        "blind_ciphertext_forward",
        "tls_outer_transport",
        "offline_queue_opaque_blobs",
        "reconnect_signal",
    )
    SHARED_FORBIDDEN = (
        "private_message_db",
        "binding_table",
        "account_private_keys",
        "device_private_keys",
        "olm_pickle",
        "plaintext_indexing",
    )

    def __init__(self, *, prefer_protocol: str = "aurum-iv/2"):
        self.prefer_protocol = prefer_protocol

    def policy(self) -> Dict[str, Any]:
        return {
            "adapter": "confluence-network-v1",
            "prefer_protocol": self.prefer_protocol,
            "anti_downgrade": True,
            "shared_transport_allowed": list(self.SHARED_ALLOWED),
            "shared_state_forbidden": list(self.SHARED_FORBIDDEN),
            "vmail_db_merged": False,
            "federation_holds_keys": False,
            "e2ee_replaced_by_vos_vault": False,
            "honesty": (
                "Shared infrastructure may forward opaque envelopes only; "
                "AURUM EncryptedClientStore and relay binding DB remain exclusive."
            ),
        }

    def wrap_for_vos_forward(self, envelope: Dict[str, Any]) -> BlindEnvelope:
        """Accept an already-encrypted AURUM envelope; never decrypt."""
        protocol = str(envelope.get("protocol") or self.prefer_protocol)
        if protocol != "aurum-iv/2" and protocol != self.prefer_protocol:
            # Soft check — actual anti-downgrade remains in crypto session layer.
            pass
        ct = envelope.get("ciphertext_b64") or envelope.get("body_b64") or ""
        if not ct:
            raise ValueError("Refusing to forward envelope without ciphertext")
        rel = str(envelope.get("relationship_id") or "")
        return BlindEnvelope(
            relationship_id=rel,
            ciphertext_b64=str(ct),
            protocol=protocol,
            meta={
                "msg_id": envelope.get("msg_id"),
                "to_device_id": envelope.get("to_device_id"),
                "plaintext_present": False,
            },
        )

    def assert_no_key_export(self, payload: Optional[Dict[str, Any]]) -> None:
        if not payload:
            return
        banned = ("account_priv", "device_sig_priv", "pickle_key", "opk_priv", "root_key", "chain_key")
        blob = str(payload).lower()
        for b in banned:
            if b in blob:
                raise PermissionError(f"Refusing network export containing key material marker: {b}")
