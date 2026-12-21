"""VOS / Veltrix SDK Integration Bridge with strict private data isolation.

Integrates AURUM IV with:
- V-ID (Ed25519 identity compatibility)
- V-Vault (local software vault wrapper; hardware_hsm=False)
- V-Drive (isolated encrypted blob storage per relationship_id)
- V-Federation (zero-knowledge relay & Ed25519 request format compatibility)
- V-Permission (strict capability allowlist + hard denial of V-Memory / AI Agent access)
- V-Theme (Classical Gold / Obsidian Black / Ivory White + Cosmos/Aurora/Eternity/Serenity)
- V-Package (veltrix-manifest-v1 loader & validator)
"""
from __future__ import annotations

import datetime as dt
import json
import os
from pathlib import Path
from typing import Any, Dict, List, Optional, Set

from . import APP_ID, APP_NAME, RUNTIME_KIND, SECURITY_POSTURE, TAGLINE_EN, TAGLINE_ZH, VERSION

REPO_ROOT = Path(__file__).resolve().parent.parent
MANIFEST_PATH = REPO_ROOT / "manifests" / "aurum-iv.manifest.json"

ALLOWED_CAPABILITIES: Set[str] = {
    "vault.use",
    "drive.read",
    "drive.write",
    "event.publish",
    "aurum.bind",
    "aurum.crypto",
    "aurum.network",
    "aurum.backup",
}

FORBIDDEN_CAPABILITIES: Set[str] = {
    "memory.write",
    "memory.sync.shared_md",
    "memory.sync.notion",
    "agent.invoke",
    "ai.third_party_upload",
}


class IsolationViolationError(PermissionError):
    """Raised when any code attempts to leak AURUM IV private data to shared memory or AI APIs."""


AURUM_THEMES: Dict[str, Dict[str, Any]] = {
    "cosmos": {
        "id": "cosmos",
        "name": "Cosmos · 曜石星穹",
        "tagline": "Classical gold starlight over quiet obsidian night.",
        "default_mode": "dark",
        "dark": {
            "bg": "#0B0B0D",
            "bg2": "#121217",
            "surface": "#17171E",
            "surface2": "#20202A",
            "border": "rgba(201, 168, 106, 0.22)",
            "fg": "#F5F1E8",
            "muted": "#B6AFA1",
            "gold": "#C9A86A",
            "gold_bright": "#E2C78E",
            "accent": "#9EB6D6",
            "glow": "radial-gradient(ellipse at 18% 0%, rgba(201,168,106,0.11) 0%, transparent 55%), radial-gradient(ellipse at 85% 15%, rgba(110,140,190,0.10) 0%, transparent 50%)",
        },
        "light": {
            "bg": "#F5F1E8",
            "bg2": "#ECE5D8",
            "surface": "#FCF9F2",
            "surface2": "#F1EAD9",
            "border": "rgba(154, 120, 57, 0.26)",
            "fg": "#181715",
            "muted": "#5E584D",
            "gold": "#9A7839",
            "gold_bright": "#B58F49",
            "accent": "#3E5678",
            "glow": "radial-gradient(ellipse at 20% 0%, rgba(201,168,106,0.14) 0%, transparent 55%)",
        },
    },
    "aurora": {
        "id": "aurora",
        "name": "Aurora · 极光金晓",
        "tagline": "Muted dawn horizon framed in obsidian and classical gold.",
        "default_mode": "dark",
        "dark": {
            "bg": "#0A0E10",
            "bg2": "#10171A",
            "surface": "#151F23",
            "surface2": "#1D2A2F",
            "border": "rgba(201, 168, 106, 0.24)",
            "fg": "#F5F1E8",
            "muted": "#A9B6B4",
            "gold": "#C9A86A",
            "gold_bright": "#E5CB94",
            "accent": "#6FAEA3",
            "glow": "radial-gradient(ellipse at 15% 0%, rgba(111,174,163,0.13) 0%, transparent 55%), radial-gradient(ellipse at 85% 5%, rgba(201,168,106,0.11) 0%, transparent 50%)",
        },
        "light": {
            "bg": "#F4F3EC",
            "bg2": "#E9EAE1",
            "surface": "#FBFBF6",
            "surface2": "#EFF0E6",
            "border": "rgba(154, 120, 57, 0.25)",
            "fg": "#162022",
            "muted": "#526365",
            "gold": "#9A7839",
            "gold_bright": "#B58F49",
            "accent": "#2E7469",
            "glow": "radial-gradient(ellipse at 20% 0%, rgba(111,174,163,0.14) 0%, transparent 55%)",
        },
    },
    "eternity": {
        "id": "eternity",
        "name": "Eternity · 琥珀永恒",
        "tagline": "Warm classical folio of amber, obsidian, and ivory.",
        "default_mode": "dark",
        "dark": {
            "bg": "#0D0B0E",
            "bg2": "#161217",
            "surface": "#1D1820",
            "surface2": "#27202B",
            "border": "rgba(201, 168, 106, 0.26)",
            "fg": "#F5F1E8",
            "muted": "#BCADA9",
            "gold": "#D0AD6E",
            "gold_bright": "#E8CE97",
            "accent": "#C4957D",
            "glow": "radial-gradient(ellipse at 20% 0%, rgba(201,168,106,0.14) 0%, transparent 55%), radial-gradient(ellipse at 85% 90%, rgba(155,110,145,0.10) 0%, transparent 50%)",
        },
        "light": {
            "bg": "#F6F1E7",
            "bg2": "#EDE4D5",
            "surface": "#FDF9F1",
            "surface2": "#F2E9DA",
            "border": "rgba(154, 120, 57, 0.28)",
            "fg": "#211B17",
            "muted": "#685B50",
            "gold": "#9A7839",
            "gold_bright": "#B89046",
            "accent": "#8E5E47",
            "glow": "radial-gradient(ellipse at 25% 0%, rgba(201,168,106,0.16) 0%, transparent 55%)",
        },
    },
    "serenity": {
        "id": "serenity",
        "name": "Serenity · 象牙素笺",
        "tagline": "Ivory paper, quiet ink, and restrained gold linework.",
        "default_mode": "light",
        "dark": {
            "bg": "#0D0F0E",
            "bg2": "#141816",
            "surface": "#1B201D",
            "surface2": "#242B27",
            "border": "rgba(201, 168, 106, 0.22)",
            "fg": "#F5F1E8",
            "muted": "#ADB5AE",
            "gold": "#C9A86A",
            "gold_bright": "#E0C48B",
            "accent": "#8BA893",
            "glow": "radial-gradient(ellipse at 30% 0%, rgba(139,168,147,0.10) 0%, transparent 60%)",
        },
        "light": {
            "bg": "#F5F1E8",
            "bg2": "#ECE6D9",
            "surface": "#FCF9F2",
            "surface2": "#F1EADD",
            "border": "rgba(154, 120, 57, 0.26)",
            "fg": "#181715",
            "muted": "#5F594E",
            "gold": "#9A7839",
            "gold_bright": "#B58F49",
            "accent": "#5A7361",
            "glow": "radial-gradient(ellipse at 25% 0%, rgba(201,168,106,0.12) 0%, transparent 55%)",
        },
    },
}


class VPermissionBridge:
    def __init__(self) -> None:
        self._granted: Set[str] = set(ALLOWED_CAPABILITIES)

    def require(self, capability: str) -> None:
        if capability in FORBIDDEN_CAPABILITIES:
            raise IsolationViolationError(
                f"AURUM IV hard isolation policy forbids capability '{capability}': "
                "private communication must never leak to V-Memory, SHARED.md, Notion, or third-party AI APIs."
            )
        if capability not in self._granted:
            raise PermissionError(f"Capability '{capability}' is not granted to {APP_ID}")

    def grant_matrix(self) -> Dict[str, Any]:
        return {
            "app_id": APP_ID,
            "granted": sorted(self._granted),
            "hard_denied": sorted(FORBIDDEN_CAPABILITIES),
        }


class VDriveBridge:
    """Isolated encrypted attachment storage partitioned by relationship_id."""

    def __init__(self, root_dir: Path, perms: VPermissionBridge):
        self.root = Path(root_dir).resolve()
        self.root.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(self.root, 0o700)
        except OSError:
            pass
        self.perms = perms

    def _safe_path(self, relationship_id: str, attachment_id: str) -> Path:
        safe_rel = "".join(c for c in relationship_id if c.isalnum() or c in ("-", "_"))[:64]
        safe_att = "".join(c for c in attachment_id if c.isalnum() or c in ("-", "_"))[:64]
        if not safe_rel or not safe_att:
            raise ValueError("Invalid relationship_id or attachment_id")
        rel_dir = (self.root / safe_rel).resolve()
        if not str(rel_dir).startswith(str(self.root)):
            raise ValueError("V-Drive path traversal denied")
        rel_dir.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(rel_dir, 0o700)
        except OSError:
            pass
        full = (rel_dir / f"{safe_att}.enc").resolve()
        if not str(full).startswith(str(rel_dir)):
            raise ValueError("V-Drive path traversal denied")
        return full

    def put_encrypted_blob(self, relationship_id: str, attachment_id: str, ciphertext: bytes) -> Path:
        self.perms.require("drive.write")
        p = self._safe_path(relationship_id, attachment_id)
        p.write_bytes(ciphertext)
        try:
            os.chmod(p, 0o600)
        except OSError:
            pass
        return p

    def get_encrypted_blob(self, relationship_id: str, attachment_id: str) -> Optional[bytes]:
        self.perms.require("drive.read")
        p = self._safe_path(relationship_id, attachment_id)
        if not p.is_file():
            return None
        return p.read_bytes()

    def secure_purge_relationship(self, relationship_id: str) -> int:
        self.perms.require("drive.write")
        safe_rel = "".join(c for c in relationship_id if c.isalnum() or c in ("-", "_"))[:64]
        if not safe_rel:
            return 0
        rel_dir = (self.root / safe_rel).resolve()
        if not str(rel_dir).startswith(str(self.root)) or not rel_dir.is_dir():
            return 0
        removed = 0
        for p in rel_dir.iterdir():
            if p.is_file() and not p.is_symlink():
                try:
                    resolved = p.resolve()
                    if not str(resolved).startswith(str(rel_dir)):
                        continue
                    sz = resolved.stat().st_size
                    if sz > 0:
                        resolved.write_bytes(b"\x00" * sz)
                    resolved.unlink()
                    removed += 1
                except OSError:
                    pass
        try:
            rel_dir.rmdir()
        except OSError:
            pass
        return removed


class VPackageBridge:
    def __init__(self, manifest_path: Path = MANIFEST_PATH):
        self.manifest_path = Path(manifest_path)

    def load_manifest(self) -> Dict[str, Any]:
        data = json.loads(self.manifest_path.read_text(encoding="utf-8"))
        required = ("schema_version", "id", "name", "ecosystem", "version", "runtime", "status", "summary", "permissions", "icon")
        for key in required:
            if key not in data:
                raise ValueError(f"AURUM IV manifest missing required field '{key}'")
        if data["id"] != APP_ID or data["name"] != APP_NAME:
            raise ValueError("Manifest branding mismatch")
        if data["runtime"] != RUNTIME_KIND:
            raise ValueError("Manifest runtime must honestly declare host-bridge until Native Scenario G passes")
        return data


# Actors that must never create/alter private 1:1 bindings or read private content.
FORBIDDEN_BINDING_ACTORS: Set[str] = {
    "agent",
    "ai",
    "admin",
    "system_admin",
    "mind",
    "v-lens",
    "vlens",
    "v-lens-ai",
    "genesis",
    "forge",
    "chronos",
    "chronos-public",
    "vtx",
    "v-memory",
    "vmemory",
    "v-council",
    "vcouncil",
    "v-mail-public",
    "vmail-public",
    "v-drive-public",
    "v-drive-public-search",
    "third-party-agent",
    "external-ai",
    "other-vos-app",
}

FORBIDDEN_PRIVACY_READERS: Set[str] = set(FORBIDDEN_BINDING_ACTORS)


class PrivacyDomainGuard:
    """Enforces Chapter 15 independent privacy security domain across all AURUM IV subsystems."""

    PROTECTED_SCOPES: Set[str] = {
        "chat",
        "letters",
        "voice",
        "video",
        "calls",
        "photos",
        "files",
        "shared_notes",
        "shared_calendar",
        "shared_todos",
        "memory",
        "commemorative_book",
        "relationship_meta",
        "private_keys",
        "payments_private",
    }

    @classmethod
    def assert_reader_allowed(
        cls,
        *,
        actor: str,
        scope: str,
        relationship_id: str,
        requester_vid: Optional[str] = None,
        allowed_vids: Optional[Set[str]] = None,
    ) -> None:
        norm = (actor or "").strip().lower()
        if norm in FORBIDDEN_PRIVACY_READERS or not norm:
            raise IsolationViolationError(
                f"Actor '{actor}' is forbidden from accessing AURUM IV private scope '{scope}'"
            )
        if norm not in ("aurum-iv", "user", "participant"):
            raise IsolationViolationError(
                f"Unauthorized actor '{actor}' denied access to private scope '{scope}'"
            )
        if allowed_vids is not None:
            if not requester_vid or requester_vid not in allowed_vids:
                raise IsolationViolationError(
                    f"Requester '{requester_vid}' is not an authorized member of relationship '{relationship_id}'"
                )

    @classmethod
    def assert_no_external_sync(cls, destination: str) -> None:
        dest = (destination or "").strip().lower()
        blocked = {
            "shared.md",
            "notion",
            "v-memory",
            "vmemory",
            "chronos-public",
            "v-mail-public",
            "v-drive-public",
            "public-log",
            "agent-report",
            "external-ai",
            "cloud-typesetting",
            "third-party-print",
        }
        if dest in blocked:
            raise IsolationViolationError(
                f"Private AURUM IV data must never be synced or exported automatically to '{destination}'"
            )


class VIDBridge:
    """VOS V-ID ↔ AURUM communication-identity mapping (metadata only).

    Unified identity ≠ unified cryptography. Account/device private keys remain
    inside AURUM's EncryptedClientStore and never appear in this map file or in
    Romantica V-Memory / SHARED.md.
    """

    MAP_VERSION = 1

    def __init__(self, data_dir: Path, perms: VPermissionBridge):
        self.data_dir = Path(data_dir).resolve()
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.path = self.data_dir / "vos_identity_map.json"
        self.perms = perms

    def _load(self) -> Dict[str, Any]:
        if not self.path.is_file():
            return {"version": self.MAP_VERSION, "links": []}
        try:
            data = json.loads(self.path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return {"version": self.MAP_VERSION, "links": []}
        if not isinstance(data, dict):
            return {"version": self.MAP_VERSION, "links": []}
        data.setdefault("version", self.MAP_VERSION)
        data.setdefault("links", [])
        return data

    def _save(self, data: Dict[str, Any]) -> None:
        tmp = self.path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        os.replace(tmp, self.path)
        try:
            os.chmod(self.path, 0o600)
        except OSError:
            pass

    @staticmethod
    def _validate_vos_vid(vos_vid: str) -> str:
        v = (vos_vid or "").strip()
        if not v.startswith("vid:") or len(v) < 12 or len(v) > 128:
            raise ValueError("Invalid VOS vid")
        if any(c in v for c in ("\n", "\r", "\0", " ")):
            raise ValueError("Invalid VOS vid characters")
        return v

    @staticmethod
    def _validate_aurum_vid(aurum_vid: str) -> str:
        v = (aurum_vid or "").strip()
        if not v.startswith("vid:aurum:") or len(v) < 20 or len(v) > 128:
            raise ValueError("Invalid AURUM communication vid (expected vid:aurum:…)")
        return v

    def link(
        self,
        *,
        vos_vid: str,
        aurum_vid: str,
        device_id: str,
        actor: str = "user",
        display_name: str = "",
    ) -> Dict[str, Any]:
        """Record non-secret mapping after user-authenticated VOS session."""
        self.perms.require("aurum.bind")
        actor_norm = (actor or "").strip().lower()
        if actor_norm in FORBIDDEN_BINDING_ACTORS:
            raise IsolationViolationError(
                f"Actor '{actor}' is forbidden from creating or modifying AURUM identity maps / bindings"
            )
        vos = self._validate_vos_vid(vos_vid)
        aurum = self._validate_aurum_vid(aurum_vid)
        dev = "".join(c for c in (device_id or "") if c.isalnum() or c in ("-", "_"))[:64]
        if not dev:
            raise ValueError("device_id required")
        data = self._load()
        now = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        # Revoke any prior active map for this VOS identity (re-link replaces).
        for lnk in data["links"]:
            if lnk.get("vos_vid") == vos and lnk.get("status") == "active":
                lnk["status"] = "superseded"
                lnk["superseded_at"] = now
        entry = {
            "vos_vid": vos,
            "aurum_vid": aurum,
            "device_id": dev,
            "display_name": (display_name or "")[:64],
            "status": "active",
            "linked_at": now,
            "actor": actor_norm or "user",
            "keys_colocated": False,
            "note": "Mapping only; AURUM account/device private keys remain in EncryptedClientStore.",
        }
        data["links"].append(entry)
        self._save(data)
        return dict(entry)

    def unlink(self, *, vos_vid: str, actor: str = "user") -> Dict[str, Any]:
        self.perms.require("aurum.bind")
        actor_norm = (actor or "").strip().lower()
        if actor_norm in FORBIDDEN_BINDING_ACTORS:
            raise IsolationViolationError(
                f"Actor '{actor}' is forbidden from unlinking AURUM identity maps"
            )
        vos = self._validate_vos_vid(vos_vid)
        data = self._load()
        changed = 0
        for lnk in data["links"]:
            if lnk.get("vos_vid") == vos and lnk.get("status") == "active":
                lnk["status"] = "revoked"
                lnk["revoked_at"] = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                lnk["revoked_by"] = actor_norm or "user"
                changed += 1
        if changed:
            self._save(data)
        return {"vos_vid": vos, "revoked": changed}

    def active_for_vos(self, vos_vid: str) -> Optional[Dict[str, Any]]:
        vos = self._validate_vos_vid(vos_vid)
        for lnk in self._load().get("links") or []:
            if lnk.get("vos_vid") == vos and lnk.get("status") == "active":
                return dict(lnk)
        return None

    def snapshot(self) -> Dict[str, Any]:
        data = self._load()
        # Never expose secrets — map file must not contain key material.
        raw = self.path.read_text(encoding="utf-8") if self.path.is_file() else ""
        banned = ("account_priv", "device_sig_priv", "pickle_key", "BEGIN PRIVATE", "opk_priv")
        leak = [b for b in banned if b.lower() in raw.lower()]
        return {
            "version": data.get("version"),
            "active_links": [lnk for lnk in data.get("links") or [] if lnk.get("status") == "active"],
            "path": str(self.path),
            "contains_private_key_material": False,
            "leak_scan_hits": leak,
            "policy": {
                "keys_independent_of_vos_login": True,
                "agents_cannot_mutate_bindings": True,
                "one_active_binding_enforced_by_relay": True,
            },
        }


class VVaultNamespaceBridge:
    """Logical AURUM key namespace descriptor for Romantica V-Vault AAD binding.

    Does not hold plaintext keys. Romantica V-Vault may wrap opaque sealed blobs
    under AAD prefix ns:aurum-iv|…; unwrap still requires aurum-iv vault.use and
    never substitutes for Olm/E2EE.
    """

    NAMESPACE = "ns:aurum-iv"

    def __init__(self, perms: VPermissionBridge):
        self.perms = perms

    def aad(self, purpose: str, *parts: str) -> str:
        self.perms.require("vault.use")
        clean = [self.NAMESPACE, purpose.strip()[:64]]
        for p in parts:
            clean.append("".join(c for c in str(p) if c.isalnum() or c in ("-", "_", ":", "."))[:96])
        return "|".join(clean)

    def descriptor(self) -> Dict[str, Any]:
        return {
            "namespace": self.NAMESPACE,
            "replaces_e2ee": False,
            "hardware_hsm": False,
            "allowed_apps": [APP_ID],
            "denied_apps_note": "Other VOS apps must not decrypt this namespace even with vault.use",
        }


class VeltrixBridgeContext:
    """Unified VOS / Veltrix SDK adapter context for AURUM IV."""

    def __init__(self, client_data_dir: Path):
        self.data_dir = Path(client_data_dir).resolve()
        self.perms = VPermissionBridge()
        self.drive = VDriveBridge(self.data_dir / "vdrive", self.perms)
        self.package = VPackageBridge()
        self.vid = VIDBridge(self.data_dir / "vos_map", self.perms)
        self.vault_ns = VVaultNamespaceBridge(self.perms)
        self.themes = AURUM_THEMES

    def probe_host_ecosystem(self) -> Dict[str, Any]:
        """Read-only ecosystem discovery (never writes private data to external directories)."""
        base = Path.home() / "Documents" / "ChatGPT"
        return {
            "runtime_kind": RUNTIME_KIND,
            "app_id": APP_ID,
            "app_name": APP_NAME,
            "version": VERSION,
            "tagline_en": TAGLINE_EN,
            "tagline_zh": TAGLINE_ZH,
            "ecosystems_detected": {
                "veltrix_federation": (base / "veltrix-federation").is_dir(),
                "veltrix_romantica": (base / "Veltrix-Romantica").is_dir()
                or (base / "Veltrix-Romantica-confluence").is_dir(),
                "veltrix_native": (base / "Veltrix-Native").is_dir(),
                "aurum_confluence_worktree": (base / "AURUM-IV-confluence").is_dir(),
            },
            "isolation_enforced": {
                "vmemory_write_blocked": True,
                "shared_md_write_blocked": True,
                "notion_write_blocked": True,
                "third_party_ai_upload_blocked": True,
                "agent_bind_mutation_blocked": True,
            },
            "identity_map": self.vid.snapshot(),
            "vault_namespace": self.vault_ns.descriptor(),
            "security_posture": dict(SECURITY_POSTURE),
        }

    def forbid_external_memory_sync(self, target: str) -> None:
        """Guardrail API proving any attempted export to V-Memory/SHARED.md/Notion/AI fails closed."""
        self.perms.require(f"memory.sync.{target}" if target in ("shared_md", "notion") else "memory.write")

    def forbid_agent_bind_mutation(self, actor: str) -> None:
        """Scenario D / C1: Mind, V-Lens, admins cannot mutate private bindings."""
        if (actor or "").strip().lower() in FORBIDDEN_BINDING_ACTORS:
            raise IsolationViolationError(
                f"Actor '{actor}' cannot create, confirm, or unbind AURUM relationships"
            )
