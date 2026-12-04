"""TLS outer-transport tests for Aurelia relay (not E2EE claims)."""
from __future__ import annotations

import ssl
import threading
import unittest
from pathlib import Path

from aurum_iv.client import AurumClient, RelayClientError
from aurum_iv.server import create_relay_server
from aurum_iv.server.tls import generate_self_signed_cert
from tests.helpers import FAST_SCRYPT, RelayTestCase


class TlsRelayTests(unittest.TestCase):
    def setUp(self):
        import tempfile

        self.tmp = Path(tempfile.mkdtemp(prefix="aurum-tls-"))
        cert, key = generate_self_signed_cert(self.tmp / "certs", hosts=["127.0.0.1"])
        self.cert, self.key = cert, key
        self.server, self.engine = create_relay_server(
            self.tmp / "relay",
            "127.0.0.1",
            0,
            cert_file=cert,
            key_file=key,
        )
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"https://127.0.0.1:{self.port}"

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        import shutil

        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_https_e2ee_loop_with_pinned_cert(self):
        a = AurumClient(self.tmp / "a", self.url, "pass-A-12345678", display_name="A", scrypt_n=FAST_SCRYPT, tls_ca_file=self.cert)
        b = AurumClient(self.tmp / "b", self.url, "pass-B-12345678", display_name="B", scrypt_n=FAST_SCRYPT, tls_ca_file=self.cert)
        inv = a.create_invite()
        b.accept_invite(inv["invite_code"], inv["invite_token"])
        a.confirm_invite(inv["invite_id"], b.vid)
        a.send_text("over tls still e2ee")
        b.sync()
        self.assertEqual([m["text"] for m in b.list_messages() if m["direction"] == "in"], ["over tls still e2ee"])
        # plaintext still absent from relay dir
        blob = b""
        for p in self.tmp.rglob("*"):
            if p.is_file() and p.suffix not in (".key",):  # private key file is not plaintext chat
                blob += p.read_bytes()
        self.assertNotIn(b"over tls still e2ee", blob)

    def test_https_without_trust_anchor_fails(self):
        with self.assertRaises(Exception):
            AurumClient(
                self.tmp / "c",
                self.url,
                "pass-C-12345678",
                scrypt_n=FAST_SCRYPT,
                # default SSL context will reject self-signed
            )


if __name__ == "__main__":
    unittest.main()
