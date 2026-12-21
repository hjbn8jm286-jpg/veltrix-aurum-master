"""HTTP(S) Zero-Knowledge Relay Server for AURUM IV (pure stdlib ThreadingHTTPServer).

TLS, when enabled, is outer transport only and never substitutes for application-layer E2EE.
"""
from __future__ import annotations

import json
import ssl
import urllib.parse
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, Optional, Tuple

from .engine import AurumRelayEngine, RelayError


class AurumRelayHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address: Tuple[str, int], engine: AurumRelayEngine):
        super().__init__(server_address, _RelayRequestHandler)
        self.engine = engine


class _RelayRequestHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def handle_one_request(self) -> None:
        # A foreground wait may be cancelled between keep-alive requests,
        # before _dispatch has had a chance to run.
        try:
            super().handle_one_request()
        except (ConnectionResetError, BrokenPipeError):
            self.close_connection = True

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        # Never log bodies or private metadata to stderr by default
        return

    @property
    def engine(self) -> AurumRelayEngine:
        return self.server.engine  # type: ignore[attr-defined]

    def _read_body(self) -> bytes:
        length = int(self.headers.get("Content-Length") or "0")
        if length < 0 or length > 20 * 1024 * 1024:
            raise RelayError(413, "PAYLOAD_TOO_LARGE", "Request body exceeds limit")
        return self.rfile.read(length) if length > 0 else b""

    def _send_json(self, status: int, obj: Dict[str, Any]) -> None:
        raw = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(raw)

    def _send_bytes(self, status: int, data: bytes, content_type: str = "application/octet-stream") -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def _auth(self, method: str, path: str, body: bytes) -> Tuple[str, str]:
        return self.engine.authenticate_request(
            method=method,
            path=path,
            headers=dict(self.headers.items()),
            body_bytes=body,
        )

    def _dispatch(self, method: str) -> None:
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        query = urllib.parse.parse_qs(parsed.query)
        try:
            body = self._read_body()

            # Public unauthenticated routes (health / security posture / signed device registration)
            if method == "GET" and path == "/v1/health":
                self._send_json(200, {"ok": True, "service": "aurum-iv-relay"})
                return
            if method == "GET" and path == "/v1/server/security-posture":
                self._send_json(200, self.engine.security_posture())
                return
            if method == "POST" and path == "/v1/devices/register":
                payload = json.loads(body.decode("utf-8")) if body else {}
                self._send_json(200, self.engine.register_device(payload))
                return

            # Zero-Python native mailbox (Bearer token). Register is unauthenticated.
            if method == "POST" and path == "/v1/native/register":
                payload = json.loads(body.decode("utf-8")) if body else {}
                self._send_json(200, self.engine.native_register(payload))
                return
            if path.startswith("/v1/native/"):
                n_vid, n_dev = self.engine.native_auth(dict(self.headers.items()))
                if method == "POST" and path == "/v1/native/bind_announce":
                    payload = json.loads(body.decode("utf-8"))
                    self._send_json(200, self.engine.native_bind_announce(n_vid, n_dev, payload))
                    return
                if method == "POST" and path == "/v1/native/send":
                    payload = json.loads(body.decode("utf-8"))
                    self._send_json(200, self.engine.native_send(n_vid, n_dev, payload))
                    return
                if method == "GET" and path in ("/v1/native/pull", "/v1/native/wait"):
                    page = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
                    def number(field, default):
                        values = page.get(field, [default])
                        val = values[0]
                        if len(values) != 1 or len(val) > 19 or not val.isascii() or not val.isdecimal():
                            raise RelayError(400, "INVALID_PAGE", "Expected one unsigned integer")
                        return int(val)
                    if path == "/v1/native/wait":
                        self._send_json(200, self.engine.native_wait(n_vid, n_dev, number("after", "0"), number("wait_ms", "6000")))
                        return
                    self._send_json(200, self.engine.native_pull(n_vid, n_dev, number("after", "0"), number("limit", "200")))
                    return
                if method == "POST" and path == "/v1/native/ack":
                    payload = json.loads(body.decode("utf-8"))
                    self._send_json(200, self.engine.native_ack(n_vid, n_dev, payload.get("msg_ids") if isinstance(payload, dict) else None))
                    return
                if method == "GET" and path == "/v1/native/peer_device":
                    q = urllib.parse.parse_qs(parsed.query)
                    domain_id = (q.get("domain_id") or [""])[0]
                    peer = self.engine.native_peer_device(domain_id, n_vid)
                    self._send_json(200, {"peer_device_id": peer})
                    return
                if method == "PUT" and path.startswith("/v1/native/attachments/"):
                    parts = path[len("/v1/native/attachments/") :].split("/")
                    if len(parts) != 2:
                        raise RelayError(400, "INVALID_PATH", "Expected /v1/native/attachments/{domain_id}/{attachment_id}")
                    domain_id, att_id = urllib.parse.unquote(parts[0]), urllib.parse.unquote(parts[1])
                    ct_sha = self.headers.get("X-Aurum-Ciphertext-SHA256", "")
                    self._send_json(200, self.engine.native_upload_attachment(n_vid, n_dev, domain_id, att_id, body, ct_sha))
                    return
                if method == "GET" and path.startswith("/v1/native/attachments/"):
                    parts = path[len("/v1/native/attachments/") :].split("/")
                    if len(parts) != 2:
                        raise RelayError(400, "INVALID_PATH", "Expected /v1/native/attachments/{domain_id}/{attachment_id}")
                    domain_id, att_id = urllib.parse.unquote(parts[0]), urllib.parse.unquote(parts[1])
                    blob = self.engine.native_download_attachment(n_vid, n_dev, domain_id, att_id)
                    self._send_bytes(200, blob)
                    return
                raise RelayError(404, "NOT_FOUND", f"Unknown native route {method} {path}")

            # All other routes require Ed25519 device request signature authentication
            vid, device_id = self._auth(method, self.path, body)

            if method == "GET" and path == "/v1/devices":
                self._send_json(200, {"vid": vid, "devices": self.engine.list_devices(vid)})
                return

            if method == "POST" and path == "/v1/devices/revoke":
                payload = json.loads(body.decode("utf-8"))
                res = self.engine.revoke_device(
                    caller_vid=vid,
                    target_device_id=str(payload["target_device_id"]),
                    account_sig_b64=str(payload["account_sig"]),
                    timestamp=str(payload["timestamp"]),
                )
                self._send_json(200, res)
                return

            if method == "POST" and path == "/v1/prekeys/upload":
                payload = json.loads(body.decode("utf-8"))
                self._send_json(200, self.engine.upload_prekeys(vid, device_id, payload))
                return

            if method == "GET" and path.startswith("/v1/prekeys/"):
                target_vid = urllib.parse.unquote(path[len("/v1/prekeys/") :])
                self._send_json(200, self.engine.fetch_peer_prekeys(vid, target_vid))
                return

            if method == "GET" and path == "/v1/bindings/status":
                self._send_json(200, self.engine.binding_status(vid))
                return

            if method == "POST" and path == "/v1/bindings/invite":
                payload = json.loads(body.decode("utf-8")) if body else {}
                ttl = int(payload.get("ttl_hours", 24))
                self._send_json(200, self.engine.create_invite(vid, ttl_hours=ttl))
                return

            if method == "POST" and path == "/v1/bindings/accept":
                payload = json.loads(body.decode("utf-8"))
                self._send_json(
                    200,
                    self.engine.accept_invite(
                        vid,
                        invite_code=str(payload["invite_code"]),
                        invite_token=str(payload["invite_token"]),
                    ),
                )
                return

            if method == "POST" and path == "/v1/bindings/confirm":
                payload = json.loads(body.decode("utf-8"))
                self._send_json(
                    200,
                    self.engine.confirm_invite(
                        vid,
                        invite_id=str(payload["invite_id"]),
                        expected_invitee_vid=payload.get("expected_invitee_vid"),
                    ),
                )
                return

            if method == "POST" and path == "/v1/bindings/unbind":
                self._send_json(200, self.engine.unbind(vid))
                return

            if method == "POST" and path == "/v1/relay/send":
                payload = json.loads(body.decode("utf-8"))
                self._send_json(200, self.engine.relay_send(vid, device_id, payload))
                return

            if method == "GET" and path == "/v1/relay/pull":
                after_ev = int((query.get("after_event_seq") or ["0"])[0])
                wait_s = float((query.get("wait") or ["0"])[0])
                res = self.engine.relay_pull(vid, device_id, after_event_seq=after_ev)
                if wait_s > 0 and not res["envelopes"] and not res["security_events"]:
                    self.engine.wait_for_updates(device_id, timeout=wait_s)
                    res = self.engine.relay_pull(vid, device_id, after_event_seq=after_ev)
                self._send_json(200, res)
                return

            if method == "POST" and path == "/v1/relay/ack":
                payload = json.loads(body.decode("utf-8"))
                self._send_json(200, self.engine.relay_ack(vid, device_id, payload.get("msg_ids") or []))
                return

            if method == "PUT" and path.startswith("/v1/attachments/"):
                parts = path[len("/v1/attachments/") :].split("/")
                if len(parts) != 2:
                    raise RelayError(400, "INVALID_PATH", "Expected /v1/attachments/{relationship_id}/{attachment_id}")
                rel_id, att_id = urllib.parse.unquote(parts[0]), urllib.parse.unquote(parts[1])
                ct_sha = self.headers.get("X-Aurum-Ciphertext-SHA256", "")
                res = self.engine.upload_attachment(vid, rel_id, att_id, body, ct_sha)
                self._send_json(200, res)
                return

            if method == "GET" and path.startswith("/v1/attachments/"):
                parts = path[len("/v1/attachments/") :].split("/")
                if len(parts) != 2:
                    raise RelayError(400, "INVALID_PATH", "Expected /v1/attachments/{relationship_id}/{attachment_id}")
                rel_id, att_id = urllib.parse.unquote(parts[0]), urllib.parse.unquote(parts[1])
                blob = self.engine.download_attachment(vid, rel_id, att_id)
                self._send_bytes(200, blob)
                return

            if method == "POST" and path == "/v1/presence":
                payload = json.loads(body.decode("utf-8"))
                self._send_json(200, self.engine.set_presence_opt_in(vid, device_id, bool(payload.get("opt_in"))))
                return

            self._send_json(404, {"error": "NOT_FOUND", "message": f"Unknown route {method} {path}"})
        except (BrokenPipeError, ConnectionResetError):
            # Local sends and lifecycle changes cancel in-flight wait requests.
            self.close_connection = True
        except RelayError as exc:
            self._send_json(exc.status_code, {"error": exc.code, "message": exc.message})
        except json.JSONDecodeError as exc:
            self._send_json(400, {"error": "INVALID_JSON", "message": str(exc)})
        except KeyError as exc:
            self._send_json(400, {"error": "MISSING_FIELD", "message": f"Missing required field: {exc}"})
        except Exception as exc:
            self._send_json(500, {"error": "INTERNAL_ERROR", "message": str(exc)})

    def do_GET(self) -> None:  # noqa: N802
        self._dispatch("GET")

    def do_POST(self) -> None:  # noqa: N802
        self._dispatch("POST")

    def do_PUT(self) -> None:  # noqa: N802
        self._dispatch("PUT")


def create_relay_server(
    data_dir: Path,
    host: str = "127.0.0.1",
    port: int = 8790,
    *,
    ssl_context: Optional[ssl.SSLContext] = None,
    cert_file: Optional[Path] = None,
    key_file: Optional[Path] = None,
) -> Tuple[AurumRelayHTTPServer, AurumRelayEngine]:
    engine = AurumRelayEngine(data_dir)
    srv = AurumRelayHTTPServer((host, port), engine)
    if ssl_context is None and cert_file and key_file:
        from .tls import make_server_ssl_context

        ssl_context = make_server_ssl_context(Path(cert_file), Path(key_file))
    if ssl_context is not None:
        srv.socket = ssl_context.wrap_socket(srv.socket, server_side=True)
    return srv, engine
