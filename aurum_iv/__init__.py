"""AURUM IV — Strict one-to-one E2E encrypted private communication & shared archive under Veltrix OS.

Among billions, one connection.
"""
from __future__ import annotations

APP_ID = "aurum-iv"
APP_NAME = "AURUM IV"
VERSION = "0.10.0-confluentia"
BUILD_NUMBER = "100"
CODE_NAME = "CONFLUENTIA"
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
    "macos_client_architecture": "native-swiftui-appkit-pdfkit-avfoundation-rust-xcframework-zero-webview",
    "ios_client_architecture": "native-swiftui-uikit-rust-xcframework-zero-webview",
    "vos_native_status": "native-cli",
    "webview_in_macos_core_ui": False,
    "localhost_http_ui_required": False,
    "lineage": [
        "0.1.0-alpha (2002926)",
        "0.2.0-aurelia (ae77377)",
        "0.3.0-aeternum (d4fa914 -> aef9599)",
        "0.4.0-confluence",
        "0.5.0-master (b8ffd37)",
        "0.6.0-nativitas (b3513ac)",
        "0.7.0-unificatio",
        "0.7.1-unificatio",
        "0.9.0-civitas (rust core lineage)",
        "0.8.0-confluentia (macOS VITA/OPERA dual-mode sync)",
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
        "physical_dual_device": True,  # Mac <-> physical iPad Air M4 10/10 @ reports/physical-ipad-mac-acceptance.json
        "independent_crypto_audit": False,
        "key_management_verified": False,
        "confluence_c1_identity": True,
        "confluence_c2_vault_ns": True,
        "aurum_domain_isolation": True,
        "vmail_private_isolation": True,
        "vfederation_regression": True,
        "four_tab_ui_refactor": True,
        "vita_opera_dual_mode_macos": True,
        "macos_native_zero_webview": True,
        "liber_memoriae_one_year_gate": True,
        "rust_unified_core_xcframework": True,
        "ios_real_rust_core_simulator": True,
        "vlens_media_codec_extracted": True,
        "rtc_sframe_e2ee_verified": False,
        "shell_deep_integration": False,
        "native_el0_cli": True,
        "native_el0_gui": False,
        "native_el0": False,
    },
}
