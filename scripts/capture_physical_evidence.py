#!/usr/bin/env python3
"""Assemble a physical dual-device evidence report. Never invent a second device."""
from __future__ import annotations

import argparse
import hashlib
import json
from datetime import datetime, timezone
from pathlib import Path


FORBIDDEN_MARKERS = ("ZEBRA-", "secret love", "top secret", "OLM-", "QUOKKA-")


def _scan_plaintext(root: Path) -> list[str]:
    hits = []
    if not root.exists():
        return [f"missing:{root}"]
    for p in root.rglob("*"):
        if not p.is_file():
            continue
        if p.suffix.lower() in {".png", ".jpg", ".jpeg", ".webp", ".pdf"}:
            continue
        try:
            data = p.read_bytes()
        except OSError as exc:
            hits.append(f"unreadable:{p}:{exc}")
            continue
        for marker in FORBIDDEN_MARKERS:
            if marker.encode() in data:
                hits.append(f"{p}:contains:{marker}")
        # Heuristic: long ASCII runs that look like chat bodies in SQLite pages are hard;
        # rely on explicit markers planted during the manual test protocol.
    return hits


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host-dir", required=True, type=Path)
    ap.add_argument("--peer-dir", required=True, type=Path)
    ap.add_argument("--out", required=True, type=Path)
    ap.add_argument("--peer-is-physical", choices=("yes", "no", "unknown"), default="unknown")
    args = ap.parse_args()

    host_hits = _scan_plaintext(args.host_dir / "relay")
    meta = {
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "peer_is_separate_physical_device": args.peer_is_physical,
        "host_plaintext_scan": "FAIL" if host_hits else "PASS",
        "host_hits": host_hits[:50],
        "host_files": sorted(str(p.relative_to(args.host_dir)) for p in args.host_dir.rglob("*") if p.is_file())[:200],
        "peer_files": sorted(str(p.relative_to(args.peer_dir)) for p in args.peer_dir.rglob("*") if p.is_file())[:200],
    }
    # Fingerprint evidence dirs without uploading private content.
    def digest_tree(root: Path) -> str:
        h = hashlib.sha256()
        for p in sorted(root.rglob("*")):
            if p.is_file():
                h.update(str(p.relative_to(root)).encode())
                h.update(p.read_bytes())
        return h.hexdigest()

    meta["host_tree_sha256"] = digest_tree(args.host_dir) if args.host_dir.exists() else None
    meta["peer_tree_sha256"] = digest_tree(args.peer_dir) if args.peer_dir.exists() else None

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(
        "# Aeternum physical evidence\n\n"
        f"- Generated: `{meta['generated_at']}`\n"
        f"- Peer is separate physical device: **{meta['peer_is_separate_physical_device']}**\n"
        f"- Host relay plaintext scan: **{meta['host_plaintext_scan']}**\n"
        f"- Host tree sha256: `{meta['host_tree_sha256']}`\n"
        f"- Peer tree sha256: `{meta['peer_tree_sha256']}`\n\n"
        "```json\n" + json.dumps(meta, indent=2) + "\n```\n"
        "\nIf `peer_is_separate_physical_device` is not `yes`, this is **not** dual-device acceptance.\n",
        encoding="utf-8",
    )
    print(args.out)
    print("plaintext_scan=", meta["host_plaintext_scan"])
    print("physical=", meta["peer_is_separate_physical_device"])
    return 0 if meta["peer_is_separate_physical_device"] == "yes" and meta["host_plaintext_scan"] == "PASS" else 2


if __name__ == "__main__":
    raise SystemExit(main())
