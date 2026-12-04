"""Shared fixtures for AURUM IV tests: a REAL relay on an ephemeral localhost port plus REAL clients."""
from __future__ import annotations

import shutil
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from typing import List

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from aurum_iv.client import AurumClient  # noqa: E402
from aurum_iv.server import create_relay_server  # noqa: E402

FAST_SCRYPT = 2**12  # tests only; production default is 2**15


class RelayTestCase(unittest.TestCase):
    """Starts a fresh real HTTP relay per test (no mocks of the network or crypto)."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="aurum-test-"))
        self.relay_dir = self.tmp / "relay"
        self.server, self.engine = create_relay_server(self.relay_dir, "127.0.0.1", 0)
        self.port = self.server.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}"
        self._thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self._thread.start()
        self._n = 0
        self.clients: List[AurumClient] = []

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def new_client(self, name: str, **kw) -> AurumClient:
        """Default Aeternum client: Olm required when crypto-core is present."""
        self._n += 1
        c = AurumClient(
            self.tmp / f"client_{name}_{self._n}",
            self.url,
            f"vault-pass-{name}-123",
            display_name=name,
            scrypt_n=FAST_SCRYPT,
            **kw,
        )
        self.clients.append(c)
        return c

    def new_legacy_client(self, name: str, **kw) -> AurumClient:
        """Explicit aurum-iv/1 harness — migration/compat only; never the silent default."""
        kw.setdefault("prefer_olm", False)
        kw.setdefault("require_olm", False)
        kw.setdefault("allow_legacy", True)
        return self.new_client(name, **kw)

    def bind(self, a: AurumClient, b: AurumClient) -> str:
        inv = a.create_invite()
        b.accept_invite(inv["invite_code"], inv["invite_token"])
        res = a.confirm_invite(inv["invite_id"], b.vid)
        b.binding_status()
        return res["relationship_id"]

    def db_rows(self, sql: str, args=()):
        with self.engine.db.read() as conn:
            return [dict(r) for r in conn.execute(sql, args).fetchall()]

    def all_bytes_under(self, root: Path) -> bytes:
        blob = b""
        for p in sorted(Path(root).rglob("*")):
            if p.is_file():
                blob += p.read_bytes()
        return blob
