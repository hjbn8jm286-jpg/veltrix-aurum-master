"""TLS helpers for the Aurelia zero-knowledge relay (outer transport only — not E2EE)."""
from __future__ import annotations

import datetime as dt
import ipaddress
import socket
import ssl
from pathlib import Path
from typing import Iterable, List, Optional, Tuple


def _require_cryptography():
    try:
        from cryptography import x509
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import rsa
        from cryptography.x509.oid import NameOID
    except ImportError as exc:  # pragma: no cover
        raise RuntimeError("cryptography package required for TLS cert generation") from exc
    return x509, hashes, serialization, rsa, NameOID


def generate_self_signed_cert(
    cert_dir: Path,
    *,
    common_name: str = "aurum-iv-relay.local",
    hosts: Optional[Iterable[str]] = None,
    days: int = 825,
) -> Tuple[Path, Path]:
    """Create a local development CA-less server certificate (NOT for public trust).

    Intended for LAN peer-hosted relays. Clients must pin or trust this cert explicitly.
    """
    x509, hashes, serialization, rsa, NameOID = _require_cryptography()
    cert_dir = Path(cert_dir)
    cert_dir.mkdir(parents=True, exist_ok=True)
    key_path = cert_dir / "relay.key"
    cert_path = cert_dir / "relay.crt"

    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    subject = issuer = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common_name)])
    alt_names: List[x509.GeneralName] = [x509.DNSName(common_name), x509.DNSName("localhost")]
    for h in hosts or ():
        h = h.strip()
        if not h:
            continue
        try:
            alt_names.append(x509.IPAddress(ipaddress.ip_address(h)))
        except ValueError:
            alt_names.append(x509.DNSName(h))
    # Always include common LAN interface addresses when resolvable.
    try:
        hostname = socket.gethostname()
        alt_names.append(x509.DNSName(hostname))
    except Exception:
        pass

    builder = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=5))
        .not_valid_after(dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=days))
        .add_extension(x509.SubjectAlternativeName(alt_names), critical=False)
        .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
    )
    cert = builder.sign(key, hashes.SHA256())
    key_path.write_bytes(
        key.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.TraditionalOpenSSL,
            encryption_algorithm=serialization.NoEncryption(),
        )
    )
    cert_path.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    try:
        key_path.chmod(0o600)
        cert_path.chmod(0o644)
    except OSError:
        pass
    return cert_path, key_path


def make_server_ssl_context(cert_file: Path, key_file: Path) -> ssl.SSLContext:
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(certfile=str(cert_file), keyfile=str(key_file))
    return ctx


def make_client_ssl_context(
    *,
    ca_file: Optional[Path] = None,
    insecure_skip_verify: bool = False,
) -> ssl.SSLContext:
    """Client TLS context. Prefer pinning via ca_file (the relay's self-signed cert)."""
    if insecure_skip_verify:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        return ctx
    ctx = ssl.create_default_context(cafile=str(ca_file) if ca_file else None)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    if ca_file:
        # Self-signed relay cert used as trust anchor; hostname still checked against SAN.
        ctx.check_hostname = True
        ctx.verify_mode = ssl.CERT_REQUIRED
    return ctx
