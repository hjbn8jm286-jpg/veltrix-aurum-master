"""Signed HTTP(S) transport client for AURUM IV zero-knowledge relay.

TLS (when enabled) is outer transport security only — never counted as E2EE.
Includes automatic reconnect with exponential backoff for transient network failures.
"""
from __future__ import annotations

import http.client
import json
import secrets
import socket
import ssl
import time
import urllib.parse
from pathlib import Path
from typing import Any, Dict, Optional, Tuple

from ..crypto import b64e, ed25519_sign, http_auth_message


class RelayClientError(RuntimeError):
    def __init__(self, status_code: int, code: str, message: str):
        super().__init__(f"[{status_code} {code}] {message}")
        self.status_code = status_code
        self.code = code
        self.message = message


class RelayHTTPClient:
    def __init__(
        self,
        base_url: str,
        timeout: float = 15.0,
        *,
        ssl_context: Optional[ssl.SSLContext] = None,
        ca_file: Optional[Path] = None,
        insecure_tls: bool = False,
        max_retries: int = 4,
        retry_backoff_sec: float = 0.35,
    ):
        parsed = urllib.parse.urlsplit(base_url.rstrip("/"))
        self.scheme = parsed.scheme or "http"
        self.host = parsed.hostname or "127.0.0.1"
        self.port = parsed.port or (443 if self.scheme == "https" else 80)
        self.timeout = timeout
        self.max_retries = max(0, int(max_retries))
        self.retry_backoff_sec = float(retry_backoff_sec)
        if ssl_context is not None:
            self.ssl_context = ssl_context
        elif self.scheme == "https":
            from ..server.tls import make_client_ssl_context

            self.ssl_context = make_client_ssl_context(ca_file=ca_file, insecure_skip_verify=insecure_tls)
        else:
            self.ssl_context = None

    def _conn(self) -> http.client.HTTPConnection:
        if self.scheme == "https":
            return http.client.HTTPSConnection(
                self.host,
                self.port,
                timeout=self.timeout,
                context=self.ssl_context,
            )
        return http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)

    def _signed_headers(
        self,
        *,
        method: str,
        path: str,
        body: bytes,
        vid: str,
        device_id: str,
        device_sig_priv: bytes,
        extra: Optional[Dict[str, str]] = None,
    ) -> Dict[str, str]:
        ts = str(int(time.time()))
        nonce = secrets.token_hex(16)
        msg = http_auth_message(method, path, ts, nonce, body)
        sig = ed25519_sign(device_sig_priv, msg)
        hdrs = {
            "X-Aurum-VID": vid,
            "X-Aurum-Device-ID": device_id,
            "X-Aurum-Timestamp": ts,
            "X-Aurum-Nonce": nonce,
            "X-Aurum-Signature": b64e(sig),
        }
        if extra:
            hdrs.update(extra)
        return hdrs

    def _transient(self, exc: BaseException) -> bool:
        # Certificate / pin failures must fail closed. Retrying them looks like a hang
        # and can hide a trust-anchor mismatch. SSLError is an OSError subclass.
        if isinstance(exc, ssl.SSLError):
            return False
        return isinstance(exc, (ConnectionError, TimeoutError, socket.timeout, http.client.HTTPException, OSError))

    def _with_retry(self, fn):
        last: Optional[BaseException] = None
        for attempt in range(self.max_retries + 1):
            try:
                return fn()
            except RelayClientError:
                raise
            except Exception as exc:
                last = exc
                if attempt >= self.max_retries or not self._transient(exc):
                    raise
                time.sleep(self.retry_backoff_sec * (2**attempt))
        if last is None:
            raise RelayClientError(0, "TRANSPORT_FAILED", "retry loop exited without an exception")
        raise last

    def request_json(
        self,
        method: str,
        path: str,
        *,
        payload: Optional[Dict[str, Any]] = None,
        auth: Optional[Tuple[str, str, bytes]] = None,
    ) -> Dict[str, Any]:
        body = json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8") if payload is not None else b""
        headers: Dict[str, str] = {"Accept": "application/json"}
        if payload is not None:
            headers["Content-Type"] = "application/json; charset=utf-8"
        if auth is not None:
            vid, device_id, sig_priv = auth
            headers.update(
                self._signed_headers(
                    method=method,
                    path=path,
                    body=body,
                    vid=vid,
                    device_id=device_id,
                    device_sig_priv=sig_priv,
                )
            )

        def once():
            conn = self._conn()
            try:
                conn.request(method, path, body=body, headers=headers)
                resp = conn.getresponse()
                raw = resp.read()
                status = resp.status
            finally:
                conn.close()
            data = json.loads(raw.decode("utf-8")) if raw else {}
            if status >= 400:
                raise RelayClientError(status, str(data.get("error", "HTTP_ERROR")), str(data.get("message", raw.decode("utf-8", "replace"))))
            return data

        return self._with_retry(once)

    def put_bytes(
        self,
        path: str,
        data: bytes,
        *,
        auth: Tuple[str, str, bytes],
        extra_headers: Optional[Dict[str, str]] = None,
    ) -> Dict[str, Any]:
        vid, device_id, sig_priv = auth
        headers = self._signed_headers(
            method="PUT",
            path=path,
            body=data,
            vid=vid,
            device_id=device_id,
            device_sig_priv=sig_priv,
            extra={"Content-Type": "application/octet-stream", **(extra_headers or {})},
        )

        def once():
            conn = self._conn()
            try:
                conn.request("PUT", path, body=data, headers=headers)
                resp = conn.getresponse()
                raw = resp.read()
                status = resp.status
            finally:
                conn.close()
            parsed = json.loads(raw.decode("utf-8")) if raw else {}
            if status >= 400:
                raise RelayClientError(status, str(parsed.get("error", "HTTP_ERROR")), str(parsed.get("message", "")))
            return parsed

        return self._with_retry(once)

    def get_bytes(self, path: str, *, auth: Tuple[str, str, bytes]) -> bytes:
        vid, device_id, sig_priv = auth
        headers = self._signed_headers(
            method="GET",
            path=path,
            body=b"",
            vid=vid,
            device_id=device_id,
            device_sig_priv=sig_priv,
        )

        def once():
            conn = self._conn()
            try:
                conn.request("GET", path, body=b"", headers=headers)
                resp = conn.getresponse()
                raw = resp.read()
                status = resp.status
            finally:
                conn.close()
            if status >= 400:
                try:
                    parsed = json.loads(raw.decode("utf-8"))
                except Exception:
                    parsed = {"error": "HTTP_ERROR", "message": raw.decode("utf-8", "replace")}
                raise RelayClientError(status, str(parsed.get("error", "HTTP_ERROR")), str(parsed.get("message", "")))
            return raw

        return self._with_retry(once)
