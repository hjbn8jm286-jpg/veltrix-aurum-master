"""Python bridge to the Apache-2.0 Matrix vodozemac (Olm) crypto-core sidecar.

This is the preferred Double Ratchet backend for AURUM IV Aurelia 0.2 when the
native binary is available. It is NOT a hand-rolled ratchet: all ratchet
cryptography is performed inside `aurum-crypto-core` (vodozemac 0.12).
"""
from __future__ import annotations

import base64
import json
import os
import secrets
import subprocess
from pathlib import Path
from typing import Any, Dict, Optional, Tuple

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_BIN_CANDIDATES = [
    ROOT / "native" / "bin" / "aurum-crypto-core",
    ROOT / "native" / "crypto-core" / "target" / "release" / "aurum-crypto-core",
    ROOT / "native" / "crypto-core" / "target" / "debug" / "aurum-crypto-core",
]


class VodozemacUnavailable(RuntimeError):
    pass


class VodozemacError(RuntimeError):
    pass


def find_crypto_core_binary() -> Optional[Path]:
    env = os.environ.get("AURUM_CRYPTO_CORE")
    if env:
        p = Path(env)
        if p.is_file() and os.access(p, os.X_OK):
            return p
    for p in DEFAULT_BIN_CANDIDATES:
        if p.is_file() and os.access(p, os.X_OK):
            return p
    return None


class VodozemacBridge:
    """One long-lived subprocess speaking newline-delimited JSON."""

    def __init__(self, binary: Optional[Path] = None, pickle_key: Optional[bytes] = None):
        self.binary = Path(binary) if binary else find_crypto_core_binary()
        if self.binary is None:
            raise VodozemacUnavailable(
                "aurum-crypto-core binary not found. Build with: "
                "cargo build --release --manifest-path native/crypto-core/Cargo.toml"
            )
        self.pickle_key = pickle_key or secrets.token_bytes(32)
        self._proc = subprocess.Popen(
            [str(self.binary)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            bufsize=1,
        )

    @property
    def pickle_key_b64(self) -> str:
        return base64.b64encode(self.pickle_key).decode("ascii")

    def close(self) -> None:
        if not self._proc:
            return
        try:
            if self._proc.stdin:
                self._proc.stdin.close()
        except Exception:
            pass
        try:
            if self._proc.stdout:
                self._proc.stdout.close()
        except Exception:
            pass
        if self._proc.poll() is None:
            self._proc.terminate()
            try:
                self._proc.wait(timeout=2)
            except Exception:
                self._proc.kill()
        self._proc = None

    def __del__(self) -> None:  # pragma: no cover
        try:
            self.close()
        except Exception:
            pass

    def call(self, op: str, **args: Any) -> Dict[str, Any]:
        if self._proc is None or self._proc.poll() is not None:
            raise VodozemacError("crypto-core process is not running")
        payload = {"op": op, "args": {**args, "pickle_key_b64": self.pickle_key_b64}}
        stdin = self._proc.stdin
        stdout = self._proc.stdout
        if stdin is None or stdout is None:
            raise VodozemacError("crypto-core stdio is not connected")
        stdin.write(json.dumps(payload, separators=(",", ":")) + "\n")
        stdin.flush()
        line = stdout.readline()
        if not line:
            raise VodozemacError("crypto-core closed stdout unexpectedly")
        resp = json.loads(line)
        if not resp.get("ok"):
            raise VodozemacError(str(resp.get("error", resp)))
        return resp

    def ping(self) -> Dict[str, Any]:
        return self.call("ping")

    def account_create(self, otk_count: int = 20) -> Dict[str, Any]:
        return self.call("account_create", otk_count=otk_count)

    def session_outbound(self, account_pickle: str, their_curve25519_b64: str, their_otk_b64: str) -> Dict[str, Any]:
        return self.call(
            "session_outbound",
            account_pickle=account_pickle,
            their_curve25519_b64=their_curve25519_b64,
            their_one_time_key_b64=their_otk_b64,
        )

    def encrypt(self, session_pickle: str, plaintext: bytes) -> Dict[str, Any]:
        return self.call(
            "encrypt",
            session_pickle=session_pickle,
            plaintext_b64=base64.b64encode(plaintext).decode("ascii"),
        )

    def session_inbound(
        self,
        account_pickle: str,
        their_curve25519_b64: str,
        message_type: int,
        message_b64: str,
    ) -> Dict[str, Any]:
        return self.call(
            "session_inbound",
            account_pickle=account_pickle,
            their_curve25519_b64=their_curve25519_b64,
            message_type=message_type,
            message_b64=message_b64,
        )

    def decrypt(self, session_pickle: str, message_type: int, message_b64: str) -> Dict[str, Any]:
        return self.call(
            "decrypt",
            session_pickle=session_pickle,
            message_type=message_type,
            message_b64=message_b64,
        )


def olm_roundtrip_selftest() -> Tuple[bool, str]:
    """Deterministic smoke used by tests and the Aurelia doctor command."""
    try:
        bridge = VodozemacBridge()
    except VodozemacUnavailable as exc:
        return False, str(exc)
    try:
        info = bridge.ping()
        a = bridge.account_create(5)
        b = bridge.account_create(5)
        otk = next(iter(b["one_time_keys"].values()))
        s = bridge.session_outbound(a["account_pickle"], b["identity"]["curve25519_b64"], otk)
        e = bridge.encrypt(s["session_pickle"], b"aurelia-olm-selftest")
        ib = bridge.session_inbound(
            b["account_pickle"],
            a["identity"]["curve25519_b64"],
            int(e["message_type"]),
            e["message_b64"],
        )
        pt = base64.b64decode(ib["plaintext_b64"])
        if pt != b"aurelia-olm-selftest":
            return False, f"plaintext mismatch: {pt!r}"
        return True, f"ok impl={info.get('impl')} license={info.get('license')}"
    except Exception as exc:
        return False, repr(exc)
    finally:
        bridge.close()
