"""V-Federation blind ciphertext routing adapter (Chapter 9).

Preserves and integrates with V-Federation without modifying, replacing, downgrading,
or bypassing Treaty, node trust, Pulse, or Sovereign governance.

Wire compatibility verified against `veltrix-federation`:
- `vf-pulse/0.1`: 18-field canonical signed JSON + `vf.v1.<domain>.direct.<recipient>` subject
- `vf-federation/0.1` (Treaty): `payload_digest = sha256({"ciphertext": encrypted_payload})`,
  `hop_count <= hop_limit`, non-transitive trust, zero plaintext/keys on federation control plane.
- Private domains are marked `discovery_visibility = "private_hidden"` and refuse public node ingress.
"""
from __future__ import annotations

import hashlib
import json
import secrets
from dataclasses import dataclass
from typing import Any, Dict, Iterable, List, Optional, Set

from .crypto import utc_now
from .sdk_bridge import IsolationViolationError

VF_PULSE_PROTOCOL = "vf-pulse/0.1"
VF_TREATY_PROTOCOL = "vf-federation/0.1"
MAX_HOP_LIMIT = 4

PULSE_SIGNED_FIELDS = (
    "protocol_version",
    "message_id",
    "correlation_id",
    "causation_id",
    "sender_identity_id",
    "recipient_identity_id",
    "source_domain_id",
    "target_domain_id",
    "group_id",
    "channel_type",
    "message_type",
    "priority",
    "created_at",
    "expires_at",
    "delivery_policy",
    "sequence_number",
    "encryption_metadata",
    "ciphertext",
)

FORBIDDEN_WIRE_KEYS: Set[str] = {
    "plaintext",
    "body_plaintext",
    "body_text",
    "private_key",
    "account_priv",
    "device_dh_priv",
    "pickle_key",
    "olm_pickle",
    "file_key_b64",
}


class FederationBoundaryError(IsolationViolationError):
    pass


def _canonical_json(obj: Dict[str, Any]) -> bytes:
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode("utf-8")


def _assert_no_plaintext_or_keys(obj: Any, path: str = "") -> None:
    if isinstance(obj, dict):
        for k, v in obj.items():
            kl = str(k).lower()
            if kl in FORBIDDEN_WIRE_KEYS:
                raise FederationBoundaryError(
                    f"Sensitive/plaintext field '{path}{k}' forbidden on V-Federation wire"
                )
            _assert_no_plaintext_or_keys(v, f"{path}{k}.")
    elif isinstance(obj, list):
        for idx, item in enumerate(obj):
            _assert_no_plaintext_or_keys(item, f"{path}[{idx}].")


@dataclass(frozen=True)
class FederationNodeGrant:
    node_id: str
    domain_id: str
    relationship_id: str
    trust_verified: bool
    treaty_active: bool


class VFederationBlindAdapter:
    """Blind ciphertext routing adapter bridging AURUM IV & V-Mail Private onto V-Federation."""

    def __init__(self, *, local_node_id: str = "vos-local-node"):
        self.local_node_id = local_node_id
        self._authorized_nodes: Dict[str, Set[str]] = {}  # relationship_id -> allowed node_ids
        self._treaty_grants: Dict[str, FederationNodeGrant] = {}

    def register_authorized_node(self, grant: FederationNodeGrant) -> None:
        """Non-transitive trust: node must be explicitly trust-verified AND treaty-active."""
        if not grant.trust_verified or not grant.treaty_active:
            raise FederationBoundaryError(
                "V-Federation non-transitive trust requires both trust_verified=True and treaty_active=True"
            )
        self._authorized_nodes.setdefault(grant.relationship_id, set()).add(grant.node_id)
        self._treaty_grants[f"{grant.relationship_id}:{grant.node_id}"] = grant

    def revoke_relationship_nodes(self, relationship_id: str) -> None:
        self._authorized_nodes.pop(relationship_id, None)
        for k in list(self._treaty_grants.keys()):
            if k.startswith(f"{relationship_id}:"):
                self._treaty_grants.pop(k, None)

    def assert_node_authorized(self, *, relationship_id: str, node_id: str) -> None:
        allowed = self._authorized_nodes.get(relationship_id, set())
        if node_id not in allowed:
            raise FederationBoundaryError(
                f"Public/unauthorized federation node '{node_id}' denied access to private domain '{relationship_id}'"
            )

    def wrap_pulse_direct_envelope(
        self,
        *,
        relationship_id: str,
        source_domain_id: str,
        target_domain_id: str,
        sender_vid: str,
        recipient_vid: str,
        ciphertext_b64: str,
        message_type: str = "aurum.chat.ciphertext",
        protocol_marker: str = "aurum-iv/2",
        sequence_number: int = 1,
        channel_type: str = "reliable",
        extra_meta: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        """Produce a wire-compatible `vf-pulse/0.1` direct ciphertext envelope."""
        if extra_meta:
            _assert_no_plaintext_or_keys(extra_meta)
        if not ciphertext_b64:
            raise FederationBoundaryError("Empty ciphertext rejected on V-Federation Pulse")
        if channel_type not in ("fast", "reliable"):
            raise FederationBoundaryError("AURUM IV 1:1 traffic must use direct fast/reliable Pulse channels only")

        msg_id = "vfp_" + secrets.token_hex(12)
        envelope: Dict[str, Any] = {
            "protocol_version": VF_PULSE_PROTOCOL,
            "message_id": msg_id,
            "correlation_id": relationship_id,
            "causation_id": None,
            "sender_identity_id": sender_vid,
            "recipient_identity_id": recipient_vid,
            "source_domain_id": source_domain_id,
            "target_domain_id": target_domain_id,
            "group_id": None,
            "channel_type": channel_type,
            "message_type": message_type,
            "priority": 5,
            "created_at": utc_now(),
            "expires_at": None,
            "delivery_policy": "at_least_once" if channel_type == "reliable" else "volatile",
            "sequence_number": int(sequence_number),
            "encryption_metadata": {
                "e2ee_protocol": protocol_marker,
                "discovery_visibility": "private_hidden",
                "federation_holds_keys": False,
                **(extra_meta or {}),
            },
            "ciphertext": ciphertext_b64,
        }
        _assert_no_plaintext_or_keys(envelope)
        signed_payload = {k: envelope.get(k) for k in PULSE_SIGNED_FIELDS}
        envelope["signature_digest"] = hashlib.sha256(_canonical_json(signed_payload)).hexdigest()
        envelope["subject"] = f"vf.v1.{target_domain_id}.direct.{recipient_vid}"
        return envelope

    def wrap_treaty_envelope(
        self,
        *,
        relationship_id: str,
        origin_node_id: str,
        target_node_id: str,
        source_domain_id: str,
        target_domain_id: str,
        encrypted_payload: str,
        service_kind: str = "aurum-iv",  # aurum-iv | vmail-private
        hop_count: int = 0,
        hop_limit: int = 3,
        visited_nodes: Optional[Iterable[str]] = None,
    ) -> Dict[str, Any]:
        """Produce a wire-compatible `vf-federation/0.1` Treaty blind-relay envelope."""
        if not encrypted_payload:
            raise FederationBoundaryError("Empty ciphertext rejected on V-Federation Treaty")
        if hop_limit < 1 or hop_limit > MAX_HOP_LIMIT:
            raise FederationBoundaryError(f"hop_limit must be in 1..{MAX_HOP_LIMIT}")
        if hop_count > hop_limit:
            raise FederationBoundaryError("Treaty envelope exceeded hop_limit")
        visited = list(visited_nodes or [origin_node_id])
        if target_node_id in visited and target_node_id != origin_node_id:
            raise FederationBoundaryError("Routing loop detected in Treaty envelope")

        self.assert_node_authorized(relationship_id=relationship_id, node_id=origin_node_id)
        self.assert_node_authorized(relationship_id=relationship_id, node_id=target_node_id)

        payload_digest = hashlib.sha256(_canonical_json({"ciphertext": encrypted_payload})).hexdigest()
        env = {
            "protocol_version": VF_TREATY_PROTOCOL,
            "wire_version": "0.1",
            "envelope_id": "vft_" + secrets.token_hex(12),
            "service_kind": service_kind,
            "relationship_id": relationship_id,
            "origin_node_id": origin_node_id,
            "target_node_id": target_node_id,
            "source_domain_id": source_domain_id,
            "target_domain_id": target_domain_id,
            "hop_count": int(hop_count),
            "hop_limit": int(hop_limit),
            "visited_nodes": visited,
            "discovery_visibility": "private_hidden",
            "public_directory_publish": False,
            "encrypted_payload": encrypted_payload,
            "payload_digest": payload_digest,
            "created_at": utc_now(),
        }
        _assert_no_plaintext_or_keys(env)
        return env

    def verify_treaty_envelope(self, env: Dict[str, Any], *, receiving_node_id: str) -> bool:
        _assert_no_plaintext_or_keys(env)
        if env.get("protocol_version") != VF_TREATY_PROTOCOL:
            raise FederationBoundaryError("Unexpected federation protocol version")
        if env.get("discovery_visibility") != "private_hidden":
            raise FederationBoundaryError("Private AURUM traffic cannot use public discovery visibility")
        if int(env.get("hop_count", 0)) > int(env.get("hop_limit", 0)):
            raise FederationBoundaryError("Hop limit exceeded")
        rel_id = str(env.get("relationship_id") or "")
        self.assert_node_authorized(relationship_id=rel_id, node_id=receiving_node_id)
        expected_digest = hashlib.sha256(
            _canonical_json({"ciphertext": env.get("encrypted_payload", "")})
        ).hexdigest()
        if expected_digest != env.get("payload_digest"):
            raise FederationBoundaryError("Treaty payload_digest mismatch (tampered ciphertext)")
        return True

    def public_discovery_listing(self) -> List[Dict[str, Any]]:
        """Private AURUM domains are NEVER exported to public federation discovery."""
        return []
