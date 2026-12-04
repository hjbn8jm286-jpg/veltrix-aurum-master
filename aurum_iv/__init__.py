"""AURUM IV — Strict one-to-one E2E encrypted private communication under Veltrix Romantica.

Among billions, one connection.
"""
from __future__ import annotations

APP_ID = "aurum-iv"
APP_NAME = "AURUM IV"
VERSION = "0.4.0-confluence"
CODE_NAME = "Confluence"
PROTOCOL_VERSION = "aurum-iv/1"  # legacy ratchet (migration / explicit allow_legacy only)
PROTOCOL_VERSION_OLM = "aurum-iv/2"  # default: vodozemac Olm session envelopes
RUNTIME_KIND = "host-bridge"
TAGLINE_EN = "Among billions, one connection."
TAGLINE_ZH = "亿万人海，唯一连接。"

SECURITY_POSTURE = {
    "runtime": RUNTIME_KIND,
    "release": VERSION,
    "code_name": CODE_NAME,
    "baseline_aeternum": "0.3.0-aeternum / d4fa914",
    "hardware_hsm": False,
    "independent_audit": "not_performed",
    "static_scan_aikido": "not_completed",
    "production_clearance": False,
    "time_capsule_mode": "client_scheduled_hide",
    "default_session_crypto": "vodozemac-olm (Apache-2.0) when aurum-crypto-core is built",
    "legacy_session_crypto": "aurum-iv/1 X3DH+Double Ratchet — migration/compat only; no silent downgrade",
    "anti_downgrade": True,
    "tls_role": "outer transport only — never counted as E2EE",
    "vos_identity_keys_unified": False,  # V-ID map ≠ shared crypto keys
    "internal_experimental_only": True,
    "release_gate": {
        "olm_default": True,
        "physical_dual_device": False,
        "independent_crypto_audit": False,
        "key_management_verified": False,
        "confluence_c1_identity": True,
        "confluence_c2_vault_ns": True,
        "shell_deep_integration": False,
        "native_el0": False,
    },
}
