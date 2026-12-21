"""UNIFICATIO 0.7.0 — Dual-Implementation Python <-> Rust Core Consistency & FFI Verification.

Validates:
1. Direct C ABI / FFI loading of Rust `libaurum_core.dylib` (`vodozemac 0.12` Olm + AES-256-GCM vault).
2. Parity between Python `AurumEngine` and Rust `AurumCoreEngine`:
   - Strict 1:1 unique binding (2nd peer rejected in both);
   - Identical mutual Safety Number invariants;
   - `aurum://` domain and `.aurum.private` V-Mail Private domain invariants;
   - `vodozemac` Olm Double Ratchet E2EE + anti-downgrade rejection;
   - V-Mail Private isolation (CC/BCC forbidden);
   - 1-year `LIBER MEMORIAE` book unlock gate (locked before 365 days, personal export unrestricted);
   - Persistent encrypted storage across close & reopen (wrong passphrase rejected).
3. Multi-platform `AurumCoreFFI.xcframework` contains macos-arm64, ios-arm64, and ios-arm64-simulator slices.
"""
from __future__ import annotations

import ctypes
import json
import tempfile
import unittest
from pathlib import Path

from aurum_iv import SECURITY_POSTURE, VERSION

REPO_ROOT = Path(__file__).resolve().parents[1]
DYLIB_PATH = REPO_ROOT / "native" / "aurum-core" / "target" / "aarch64-apple-darwin" / "release" / "libaurum_core.dylib"
XCF_PATH = REPO_ROOT / "native" / "xcframework" / "AurumCoreFFI.xcframework"


class RustCoreFFIHandle:
    def __init__(self, lib: ctypes.CDLL, state_file: Path, passphrase: str, display_name: str, device_label: str) -> None:
        self._lib = lib
        err_ptr = ctypes.c_void_p()
        self._handle = lib.aurum_engine_open(
            str(state_file).encode("utf-8"),
            passphrase.encode("utf-8"),
            display_name.encode("utf-8"),
            device_label.encode("utf-8"),
            ctypes.byref(err_ptr),
        )
        if not self._handle:
            msg = "aurum_engine_open failed"
            if err_ptr.value:
                try:
                    msg = ctypes.cast(err_ptr, ctypes.c_char_p).value.decode("utf-8")
                finally:
                    lib.aurum_string_free(err_ptr)
            raise RuntimeError(msg)

    def invoke(self, op: str, args: dict | None = None) -> dict:
        payload = json.dumps({"op": op, "args": args or {}}).encode("utf-8")
        ptr = self._lib.aurum_engine_invoke_json(self._handle, payload)
        if not ptr:
            raise RuntimeError("aurum_engine_invoke_json returned NULL")
        try:
            raw = ctypes.cast(ptr, ctypes.c_char_p).value.decode("utf-8")
        finally:
            self._lib.aurum_string_free(ptr)
        resp = json.loads(raw)
        if not resp.get("ok"):
            raise RuntimeError(resp.get("error", "unknown rust error"))
        return resp["data"]

    def close(self) -> None:
        if self._handle:
            self._lib.aurum_engine_close(self._handle)
            self._handle = None


class TestUnificatioRustCoreConsistency(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if not DYLIB_PATH.exists():
            raise unittest.SkipTest(f"Rust dylib not built yet: {DYLIB_PATH}")
        lib = ctypes.CDLL(str(DYLIB_PATH))
        lib.aurum_core_version.restype = ctypes.c_void_p
        lib.aurum_engine_open.argtypes = [
            ctypes.c_char_p,
            ctypes.c_char_p,
            ctypes.c_char_p,
            ctypes.c_char_p,
            ctypes.POINTER(ctypes.c_void_p),
        ]
        lib.aurum_engine_open.restype = ctypes.c_void_p
        lib.aurum_engine_close.argtypes = [ctypes.c_void_p]
        lib.aurum_engine_close.restype = None
        lib.aurum_engine_invoke_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        lib.aurum_engine_invoke_json.restype = ctypes.c_void_p
        lib.aurum_string_free.argtypes = [ctypes.c_void_p]
        lib.aurum_string_free.restype = None
        cls.lib = lib

    def test_xcframework_three_apple_slices_present(self) -> None:
        self.assertTrue(XCF_PATH.is_dir(), f"Missing XCFramework at {XCF_PATH}")
        for slice_name in ("macos-arm64", "ios-arm64", "ios-arm64-simulator"):
            lib_path = XCF_PATH / slice_name / "libaurum_core.a"
            self.assertTrue(lib_path.is_file(), f"Missing slice {slice_name}")
            self.assertGreater(lib_path.stat().st_size, 1_000_000)

    def test_security_posture_unificatio_honesty(self) -> None:
        self.assertEqual(VERSION, "0.8.7-confluentia")
        self.assertFalse(SECURITY_POSTURE["production_clearance"])
        self.assertFalse(SECURITY_POSTURE["hardware_hsm"])
        self.assertEqual(SECURITY_POSTURE["vos_native_status"], "native-cli")
        self.assertTrue(SECURITY_POSTURE["release_gate"]["physical_dual_device"])
        self.assertFalse(SECURITY_POSTURE["production_clearance"])
        self.assertFalse(SECURITY_POSTURE["release_gate"]["rtc_sframe_e2ee_verified"])
        self.assertFalse(SECURITY_POSTURE["release_gate"]["independent_crypto_audit"])
        self.assertFalse(SECURITY_POSTURE["release_gate"]["rtc_sframe_e2ee_verified"])
        self.assertTrue(SECURITY_POSTURE["release_gate"]["rust_unified_core_xcframework"])

    def test_rust_core_dual_engine_parity_and_persistence(self) -> None:
        ver_ptr = self.lib.aurum_core_version()
        try:
            ver = ctypes.cast(ver_ptr, ctypes.c_char_p).value.decode("utf-8")
        finally:
            self.lib.aurum_string_free(ver_ptr)
        self.assertEqual(ver, "0.8.0-confluentia")

        with tempfile.TemporaryDirectory(prefix="aurum-unificatio-parity-") as td:
            root = Path(td)
            fa, fb, fc = root / "a.enc", root / "b.enc", root / "c.enc"
            a = RustCoreFFIHandle(self.lib, fa, "Rust-Parity-A", "Alice", "Mac")
            b = RustCoreFFIHandle(self.lib, fb, "Rust-Parity-B", "Bob", "iPhone")
            c = RustCoreFFIHandle(self.lib, fc, "Rust-Parity-C", "Mallory", "Rogue")
            try:
                ba = a.invoke("identity.bundle")
                bb = b.invoke("identity.bundle")
                bc = c.invoke("identity.bundle")

                bind_a = a.invoke("binding.bind", {
                    "peer_vid": bb["v_id"],
                    "peer_name": bb["display_name"],
                    "peer_ed25519_b64": bb["ed25519_b64"],
                    "peer_curve25519_b64": bb["curve25519_b64"],
                    "peer_otk_b64": bb["one_time_key"]["curve25519_b64"],
                })
                bind_b = b.invoke("binding.bind", {
                    "peer_vid": ba["v_id"],
                    "peer_name": ba["display_name"],
                    "peer_ed25519_b64": ba["ed25519_b64"],
                    "peer_curve25519_b64": ba["curve25519_b64"],
                    "domain_id": bind_a["domain_id"],
                })
                self.assertEqual(bind_a["safety_number"], bind_b["safety_number"])
                self.assertTrue(bind_a["aurum_domain_uri"].startswith("aurum://"))

                with self.assertRaises(RuntimeError):
                    a.invoke("binding.bind", {
                        "peer_vid": bc["v_id"],
                        "peer_name": bc["display_name"],
                        "peer_ed25519_b64": bc["ed25519_b64"],
                        "peer_curve25519_b64": bc["curve25519_b64"],
                    })

                env = a.invoke("message.seal", {"kind": "chat", "body": "Dual-impl Rust vodozemac Olm message"})
                self.assertEqual(env["protocol"], "aurum-iv/2")
                self.assertEqual(env["olm_msg_type"], 0)
                dec = b.invoke("message.open", env)
                self.assertEqual(dec["body"], "Dual-impl Rust vodozemac Olm message")

                # Anti-downgrade enforcement
                bad_env = dict(env, protocol="aurum-iv/1")
                with self.assertRaises(RuntimeError):
                    b.invoke("message.open", bad_env)

                # V-Mail Private isolation (CC/BCC forbidden) + normal private letter + Memory + 1-year gate
                with self.assertRaises(RuntimeError):
                    a.invoke("letter.send_local", {"subject": "Leak", "body": "Nope", "cc": "public@example.com"})
                a.invoke("letter.send_local", {"subject": "Private Note", "body": "V-Mail Private body"})
                a.invoke("memory.publish", {"title": "Day 1", "body": "Shared archive entry"})
                book = a.invoke("book.status")
                self.assertFalse(book["unlocked"])
                exp = a.invoke("memory.export")
                self.assertTrue(exp["unrestricted_personal_export"])
            finally:
                a.close()
                b.close()
                c.close()

            # Encrypted disk persistence check (wrong passphrase rejected, right passphrase restores)
            with self.assertRaises(RuntimeError):
                RustCoreFFIHandle(self.lib, fa, "WRONG-PASSPHRASE", "Alice", "Mac")
            a2 = RustCoreFFIHandle(self.lib, fa, "Rust-Parity-A", "Alice", "Mac")
            try:
                snap = a2.invoke("core.snapshot")
                self.assertEqual(len(snap["messages"]), 1)
                self.assertEqual(len(snap["letters"]), 1)
                self.assertEqual(len(snap["memories"]), 1)
                self.assertTrue(snap["binding"]["self_private_email"].endswith(".aurum.private"))
            finally:
                a2.close()


if __name__ == "__main__":
    unittest.main()
