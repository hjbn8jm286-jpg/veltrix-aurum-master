"""Local HTTP UI server for a single AURUM IV device client (Host Bridge)."""
from __future__ import annotations

import base64
import json
import mimetypes
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, Tuple

from ..client import AurumClient, RelayClientError

STATIC_DIR = Path(__file__).resolve().parent / "static"
SAFE_INLINE_IMAGE_TYPES = frozenset({"image/png", "image/jpeg", "image/gif", "image/webp"})  # never SVG/HTML


class AurumClientWebServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, server_address: Tuple[str, int], client: AurumClient):
        super().__init__(server_address, _ClientUIHandler)
        self.client = client


class _ClientUIHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
        return

    @property
    def client(self) -> AurumClient:
        return self.server.client  # type: ignore[attr-defined]

    def _read_json(self) -> Dict[str, Any]:
        length = int(self.headers.get("Content-Length") or "0")
        if length <= 0:
            return {}
        if length > 20 * 1024 * 1024:
            raise ValueError("Request too large")
        return json.loads(self.rfile.read(length).decode("utf-8"))

    # -- local-origin hardening (CSRF / DNS-rebinding / hostile attachment types) --------------
    def _local_host_ok(self) -> bool:
        """Only answer requests addressed to the loopback name we are bound to (blocks DNS rebinding)."""
        host = (self.headers.get("Host") or "").strip().lower()
        port = self.server.server_address[1]
        return host in (f"127.0.0.1:{port}", f"localhost:{port}", f"[::1]:{port}")

    def _origin_ok(self) -> bool:
        origin = self.headers.get("Origin")
        if origin is None:
            return True  # same-origin navigations / non-browser clients do not send Origin on GET
        host = (self.headers.get("Host") or "").strip().lower()
        return origin.strip().lower() in (f"http://{host}",)

    def _guard(self, *, write: bool) -> bool:
        if not self._guard_inner(write=write):
            self.close_connection = True  # request body (if any) was not consumed
            return False
        return True

    def _guard_inner(self, *, write: bool) -> bool:
        if not self._local_host_ok():
            self._send_json(403, {"error": "BAD_HOST", "message": "Host header not permitted"})
            return False
        if not self._origin_ok():
            self._send_json(403, {"error": "BAD_ORIGIN", "message": "Cross-origin requests are refused"})
            return False
        if write:
            ctype = (self.headers.get("Content-Type") or "").split(";")[0].strip().lower()
            if ctype != "application/json":
                # Non-JSON bodies are CORS-"simple" requests; refusing them closes cross-site form/text POSTs.
                self._send_json(415, {"error": "JSON_REQUIRED", "message": "Content-Type must be application/json"})
                return False
        return True

    def _security_headers(self) -> None:
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Cross-Origin-Resource-Policy", "same-origin")
        self.send_header(
            "Content-Security-Policy",
            "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
            "connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        )

    def _send_json(self, status: int, obj: Any) -> None:
        raw = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self._security_headers()
        self.end_headers()
        self.wfile.write(raw)

    def _send_bytes(self, status: int, data: bytes, content_type: str, *, extra: Dict[str, str] = None) -> None:  # type: ignore[assignment]
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self._security_headers()
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(data)

    def _serve_static(self, rel: str) -> None:
        rel_clean = "index.html" if rel in ("", "/") else rel.lstrip("/")
        full = (STATIC_DIR / rel_clean).resolve()
        if not str(full).startswith(str(STATIC_DIR.resolve())) or not full.is_file():
            self._send_json(404, {"error": "NOT_FOUND"})
            return
        ctype, _ = mimetypes.guess_type(str(full))
        self._send_bytes(200, full.read_bytes(), ctype or "application/octet-stream")

    def do_GET(self) -> None:  # noqa: N802
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path
        query = urllib.parse.parse_qs(parsed.query)
        if not self._guard(write=False):
            return
        try:
            if path == "/api/state":
                self.client.sync()
                self._send_json(200, self.client.client_snapshot())
                return
            if path == "/api/search":
                q = (query.get("q") or [""])[0]
                self._send_json(200, {"results": self.client.search_local_messages(q)})
                return
            if path == "/api/attachment":
                msg_id = (query.get("msg_id") or [""])[0]
                rel_id = self.client._current_rel_id()
                if not rel_id:
                    self._send_json(404, {"error": "NOT_BOUND"})
                    return
                target = None
                for m in self.client.list_messages(rel_id):
                    if m["msg_id"] == msg_id and m.get("attachment"):
                        target = m["attachment"]
                        break
                if not target:
                    self._send_json(404, {"error": "ATTACHMENT_NOT_FOUND"})
                    return
                raw = self.client.fetch_and_decrypt_attachment(rel_id, target)
                # The MIME type is chosen by the PEER and is untrusted: only a fixed raster-image allowlist is
                # rendered inline; everything else is a forced download with no sniffing and a sandbox CSP.
                declared = (target.get("mime_type") or "").lower()
                if declared in SAFE_INLINE_IMAGE_TYPES:
                    self._send_bytes(200, raw, declared)
                else:
                    self._send_bytes(
                        200,
                        raw,
                        "application/octet-stream",
                        extra={"Content-Disposition": 'attachment; filename="attachment.bin"', "Content-Security-Policy": "sandbox; default-src 'none'"},
                    )
                return
            self._serve_static(path)
        except RelayClientError as exc:
            self._send_json(exc.status_code, {"error": exc.code, "message": exc.message})
        except Exception as exc:
            self._send_json(500, {"error": "INTERNAL_ERROR", "message": str(exc)})

    def do_POST(self) -> None:  # noqa: N802
        path = urllib.parse.urlsplit(self.path).path
        if not self._guard(write=True):
            return
        try:
            data = self._read_json()
            if path == "/api/sync":
                self._send_json(200, self.client.sync())
                return
            if path == "/api/binding/invite":
                self._send_json(200, self.client.create_invite(ttl_hours=int(data.get("ttl_hours", 24))))
                return
            if path == "/api/binding/accept":
                self._send_json(200, self.client.accept_invite(data["invite_code"], data["invite_token"]))
                return
            if path == "/api/binding/confirm":
                self._send_json(200, self.client.confirm_invite(data["invite_id"], data.get("expected_invitee_vid")))
                return
            if path == "/api/binding/unbind":
                self._send_json(200, self.client.unbind())
                return
            if path == "/api/security/verify":
                self._send_json(200, self.client.mark_safety_verified())
                return
            if path == "/api/devices/revoke":
                self._send_json(200, self.client.revoke_device(data["target_device_id"]))
                return
            if path == "/api/messages/text":
                self._send_json(200, self.client.send_text(data["text"], reply_to=data.get("reply_to")))
                return
            if path == "/api/messages/edit":
                self._send_json(200, self.client.edit_message(data["msg_id"], data["text"]))
                return
            if path == "/api/messages/recall":
                self._send_json(200, self.client.recall_message(data["msg_id"]))
                return
            if path == "/api/messages/favorite":
                self._send_json(200, self.client.favorite_message(data["msg_id"], bool(data.get("favorited", True))))
                return
            if path == "/api/messages/react":
                self._send_json(200, self.client.react_message(data["msg_id"], data["emoji"]))
                return
            if path == "/api/messages/delete":
                self._send_json(200, {"ok": self.client.delete_local_message(data["msg_id"])})
                return
            if path == "/api/export/personal":
                rel_id = self.client._current_rel_id()
                self._send_json(
                    200,
                    {
                        "ok": True,
                        "restricted_by_one_year_book_gate": False,
                        "relationship_id": rel_id,
                        "messages": self.client.list_messages(rel_id) if rel_id else [],
                        "letters": self.client.list_letters(rel_id) if rel_id else [],
                        "memories": self.client.list_memories(rel_id) if rel_id else [],
                    },
                )
                return
            if path == "/api/messages/attachment":
                raw = base64.b64decode(data["data_b64"])
                self._send_json(
                    200,
                    self.client.send_attachment(
                        raw,
                        filename=data.get("filename", "file.bin"),
                        mime_type=data.get("mime_type", "application/octet-stream"),
                        kind=data.get("kind", "file"),
                        caption=data.get("caption", ""),
                        reply_to=data.get("reply_to"),
                    ),
                )
                return
            if path == "/api/messages/read":
                res = self.client.send_read_receipt(data["msg_id"])
                self._send_json(200, {"ok": True, "sent": bool(res)})
                return
            if path == "/api/letters":
                self._send_json(
                    200,
                    self.client.send_letter(
                        title=data.get("title", ""),
                        body=data.get("body", ""),
                        stationery=data.get("stationery", "ivory_parchment"),
                        deliver_at=data.get("deliver_at") or None,
                        handwriting_svg=data.get("handwriting_svg") or None,
                    ),
                )
                return
            if path == "/api/memories":
                self._send_json(
                    200,
                    self.client.add_memory(
                        title=data.get("title", ""),
                        story=data.get("story", ""),
                        memory_type=data.get("memory_type", "story"),
                        memory_date=data.get("memory_date") or None,
                        star_in_constellation=bool(data.get("starred", True)),
                    ),
                )
                return
            if path == "/api/constellation/toggle":
                self._send_json(200, self.client.toggle_constellation_star(data["memory_id"], bool(data["starred"])))
                return
            if path == "/api/capsules":
                self._send_json(
                    200,
                    self.client.create_time_capsule(
                        title=data.get("title", ""),
                        message=data.get("message", ""),
                        unlock_at=data["unlock_at"],
                    ),
                )
                return
            if path == "/api/prefs":
                self._send_json(200, self.client.update_quiet_prefs(data))
                return
            if path == "/api/backup/export":
                bundle = self.client.export_backup(data["passphrase"])
                self._send_json(200, {"ok": True, "bundle_b64": base64.b64encode(bundle).decode("ascii"), "bytes": len(bundle)})
                return
            self._send_json(404, {"error": "NOT_FOUND"})
        except RelayClientError as exc:
            self._send_json(exc.status_code, {"error": exc.code, "message": exc.message})
        except Exception as exc:
            self._send_json(400, {"error": "BAD_REQUEST", "message": str(exc)})


def create_client_web_server(
    client: AurumClient,
    host: str = "127.0.0.1",
    port: int = 8791,
) -> AurumClientWebServer:
    return AurumClientWebServer((host, port), client)
