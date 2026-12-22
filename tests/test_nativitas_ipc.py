"""NATIVITAS P0 Native Architecture Verification — Zero-localhost-HTTP Stdio JSON-RPC Core IPC tests."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
IPC_SCRIPT = ROOT / "native" / "core_ipc_service.py"


class _IPCProc:
    def __init__(self) -> None:
        self.proc = subprocess.Popen(
            [sys.executable, str(IPC_SCRIPT)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            cwd=str(ROOT),
        )
        self._id = 0

    def call(self, method: str, params: dict | None = None) -> dict:
        self._id += 1
        req = {"jsonrpc": "2.0", "id": self._id, "method": method, "params": params or {}}
        assert self.proc.stdin and self.proc.stdout
        self.proc.stdin.write(json.dumps(req, ensure_ascii=False) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"IPC exited unexpectedly: {err}")
        resp = json.loads(line)
        if "error" in resp:
            raise RuntimeError(f"RPC error: {resp['error']}")
        return resp["result"]

    def close(self) -> None:
        try:
            self.call("shutdown")
        except Exception:
            pass
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=5)
        finally:
            for pipe in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
                if pipe is not None:
                    pipe.close()


class TestNativitasCoreIPC(unittest.TestCase):
    def test_hybrid_reopen_and_incomplete_identity(self) -> None:
        import secrets
        import sqlite3

        with tempfile.TemporaryDirectory() as td:
            params = dict(data_dir=td, passphrase=secrets.token_hex(), fast_kdf=True)

            def boot():
                worker = _IPCProc()
                try:
                    return worker.call("hello", params)["identity"]
                finally:
                    worker.close()

            original = boot()
            self.assertTrue(original == boot())
            db = Path(td) / "device" / "aurum_client.sqlite3"
            with sqlite3.connect(db) as conn:
                conn.execute("DELETE FROM sealed_kv WHERE namespace='identity' AND key='olm_account'")
            with self.assertRaisesRegex(RuntimeError, "Incomplete hybrid identity"):
                boot()
            with sqlite3.connect(db) as conn:
                self.assertEqual(conn.execute("SELECT count(*) FROM sealed_kv WHERE namespace='identity' AND key='olm_account'").fetchone()[0], 0)

    def test_stdio_ipc_full_lifecycle_and_zero_http_ui_server(self) -> None:
        with tempfile.TemporaryDirectory(prefix="aurum-ipc-test-") as td:
            p = _IPCProc()
            try:
                hello = p.call(
                    "hello",
                    {
                        "passphrase": "Native-Keychain-Secret-Test-2026",
                        "data_dir": td,
                        "display_name": "Lin (Native)",
                        "device_label": "macOS Native",
                        "fast_kdf": True,
                    },
                )
                self.assertEqual(hello["ipc_transport"], "stdio-jsonrpc-2.0")
                self.assertFalse(hello["localhost_http_ui_server"])
                self.assertFalse(hello["runtime_info"]["webview_used"])
                self.assertIn("identity", hello)
                self.assertFalse(hello["binding_status"]["bound"])

                # Create real 1:1 invite via in-process Ed25519-authenticated relay (no HTTP port!)
                inv = p.call("binding.invite", {"ttl_hours": 12})
                self.assertIn("invite_code", inv)
                self.assertIn("invite_token", inv)

                # Diagnostics verify zero WebView / zero localhost HTTP UI
                diag = p.call("diagnostics.get")
                self.assertEqual(diag["version"], "0.9.9-confluentia")
                self.assertIn(diag["code_name"], ("NATIVITAS", "UNIFICATIO", "CONFLUENTIA"))
                self.assertFalse(diag["localhost_http_ui_server"])
                self.assertFalse(diag["webview_used"])
                self.assertFalse(diag["security_posture"]["production_clearance"])

                # Personal export works even before binding / before 1 year
                export_path = Path(td) / "personal_export.json"
                exp = p.call("memory.export_personal", {"output_path": str(export_path)})
                self.assertTrue(export_path.exists())
                self.assertEqual(Path(exp["saved_path"]).resolve(), export_path.resolve())

                # Prefs update works over native IPC
                prefs = p.call("prefs.update", {"updates": {"quiet_mode": True, "high_contrast": True}})
                self.assertTrue(prefs["quiet_mode"])
                self.assertTrue(prefs["high_contrast"])

                # Book status honestly locked when unbound
                book_st = p.call("book.status")
                self.assertFalse(book_st["unlocked"])
            finally:
                p.close()

    def test_no_webkit_or_wkwebview_in_macos_native_sources(self) -> None:
        # Enforced after NATIVITAS macOS SwiftUI reconstruction
        macos_src = ROOT / "native" / "macos" / "AURUMIV" / "Sources"
        ios_src = ROOT / "native" / "ios" / "AURUMIV" / "Sources"
        for src_dir in (macos_src, ios_src):
            for swift_file in src_dir.rglob("*.swift"):
                text = swift_file.read_text(encoding="utf-8")
                self.assertNotIn("import WebKit", text, f"WebKit forbidden in {swift_file}")
                self.assertNotIn("WKWebView", text, f"WKWebView forbidden in {swift_file}")
                self.assertNotIn("LocalWebView", text, f"LocalWebView forbidden in {swift_file}")
                self.assertNotIn("127.0.0.1:8791", text, f"localhost HTTP UI forbidden in {swift_file}")


if __name__ == "__main__":
    unittest.main()
