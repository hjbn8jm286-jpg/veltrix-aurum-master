"""AURUM IV — Strict one-to-one E2E encrypted private communication & shared archive under Veltrix OS.

Among billions, one connection.
"""
from __future__ import annotations

APP_ID = "aurum-iv"
APP_NAME = "AURUM IV"
VERSION = "0.6.0-nativitas"
CODE_NAME = "NATIVITAS"
PROTOCOL_VERSION = "aurum-iv/1"  # legacy ratchet (migration / explicit allow_legacy only)
PROTOCOL_VERSION_OLM = "aurum-iv/2"  # default: vodozemac Olm session envelopes
RUNTIME_KIND = "host-bridge"
TAGLINE_EN = "Among billions, one connection."
TAGLINE_ZH = "亿万人海，唯一连接。"

MAIN_TABS = ("chat", "letters", "memory", "me")

SECURITY_POSTURE = {
    "runtime": RUNTIME_KIND,
    "release": VERSION,
    "code_name": CODE_NAME,
    "macos_client_architecture": "native-swiftui-appkit-pdfkit-avfoundation-zero-webview-stdio-ipc",
    "ios_client_architecture": "native-swiftui-uikit-zero-webview",
    "webview_in_macos_core_ui": False,
    "localhost_http_ui_required": False,
    "lineage": [
        "0.1.0-alpha (2002926)",
        "0.2.0-aurelia (ae77377)",
        "0.3.0-aeternum (d4fa914 -> aef9599)",
        "0.4.0-confluence",
        "0.5.0-master (b8ffd37)",
        "0.6.0-nativitas",
    ],
    "hardware_hsm": False,
    "independent_audit": "not_performed",
    "static_scan_aikido": "completed_for_aeternum_blocked_network_timeout_for_0.5.0_rescan_required",
    "production_clearance": False,
    "time_capsule_mode": "server_scheduled_or_client_hide_not_crypto_timelock",
    "default_session_crypto": "vodozemac-olm (Apache-2.0) when aurum-crypto-core is built",
    "legacy_session_crypto": "aurum-iv/1 X3DH+Double Ratchet — migration/compat only; no silent downgrade",
    "anti_downgrade": True,
    "tls_role": "outer transport only — never counted as E2EE",
    "rtc_crypto_honesty": "dtls_srtp_transport_only_until_sframe_e2ee_verified",
    "vos_identity_keys_unified": False,  # V-ID map != shared crypto keys
    "public_domain_deployed": False,  # VOS private aurum:// + local test domain only
    "real_payments_enabled": False,  # simulated test spec only; no live money movement
    "internal_experimental_only": True,
    "release_gate": {
        "olm_default": True,
        "anti_downgrade": True,
        "physical_dual_device": False,
        "independent_crypto_audit": False,
        "key_management_verified": False,
        "confluence_c1_identity": True,
        "confluence_c2_vault_ns": True,
        "aurum_domain_isolation": True,
        "vmail_private_isolation": True,
        "vfederation_regression": True,
        "four_tab_ui_refactor": True,
        "macos_native_zero_webview": True,
        "liber_memoriae_one_year_gate": True,
        "shell_deep_integration": False,
        "native_el0": False,
    },
}
