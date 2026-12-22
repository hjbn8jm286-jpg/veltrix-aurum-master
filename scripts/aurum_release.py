"""Validate release inputs and stage only the Mac runtime payload."""
from pathlib import Path
import json
import os
import plistlib
import re
import shutil
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from aurum_iv import VERSION, BUILD_NUMBER, CODE_NAME

SHORT = VERSION.partition("-")[0]
MAC = ROOT / "native/macos/AURUMIV/Sources/AURUMCore"
IOS = ROOT / "native/ios/AURUMIV/Sources/AURUMIV"
MANIFEST = Path("manifests/aurum-iv.manifest.json")


def verify():
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", SHORT) or not BUILD_NUMBER.isdigit():
        raise ValueError("Invalid product version")
    expected = f"# AURUM IV · {CODE_NAME} {SHORT} ({BUILD_NUMBER})"
    if (ROOT / "README.md").read_text().splitlines()[0] != expected:
        raise ValueError("README release header mismatch")
    metadata = json.loads((ROOT / MANIFEST).read_text())
    if metadata["version"] != VERSION or metadata["crypto_profile"]["production_clearance"] is not False:
        raise ValueError("Manifest version or release gate mismatch")
    if not metadata["summary"].startswith(f"AURUM IV {CODE_NAME} {SHORT}:"):
        raise ValueError("Manifest summary mismatch")
    for path in [MAC / "Models.swift", IOS / "DesignTokens.swift"]:
        text = path.read_text()
        for field, value in dict(shortVersion=SHORT, buildNumber=BUILD_NUMBER, releaseName=VERSION, codeName=CODE_NAME).items():
            if f'public static let {field} = "{value}"' not in text:
                raise ValueError(f"{path.name} has inconsistent {field}")
    if (IOS / "OperaLocalProbe.swift").read_bytes() != (MAC / "OperaLocalProbe.swift").read_bytes():
        raise ValueError("OPERA probe drift")
    if (IOS / "AurumZeroPythonRelay.swift").read_bytes() != (MAC / "AurumZeroPythonRelay.swift").read_bytes():
        raise ValueError("VITA delivery drift")
    if (IOS / "PrivateMedia.swift").read_bytes() != (MAC / "PrivateMedia.swift").read_bytes():
        raise ValueError("VITA media drift")
    for name in ("DatagramPath.swift","CallOpus.swift","RTCPath.swift", "InternetCall.swift", "CallLink.swift", "AurumCallSignalChannel.swift", "AurumCallMediaBridge.swift", "AurumMicCapture.swift", "RemoteVoice.swift", "CallVideoBudget.swift", "DeviceSync.swift", "PairingPanel.swift", "FirstConnection.swift", "ClipCamera.swift", "AurumContinuum.swift", "MediaShelf.swift", "ContinuumTrial.swift", "ContinuumTransport.swift", "MediaPath.swift"):
        if (IOS / name).read_bytes() != (MAC / name).read_bytes():
            raise ValueError(f"{name} drift")


def payload():
    return [MANIFEST, Path("native/core_ipc_service.py")] + sorted(
        f.relative_to(ROOT) for f in (ROOT / "aurum_iv").rglob("*.py")
        if not any(k.startswith(".") or k in ("static", "__pycache__") for k in f.relative_to(ROOT).parts)
    )


def stage(dest):
    for rel in payload():
        source = ROOT / rel
        if source.resolve() != source or not source.is_file():
            raise ValueError(f"Invalid runtime file {rel}")
        (dest / rel).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, dest / rel)


def audit(app):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if (info["CFBundleShortVersionString"], info["CFBundleVersion"]) != (SHORT, BUILD_NUMBER):
        raise ValueError("Application metadata mismatch")
    root = app / "Contents/Resources/AURUM-IV"
    allowed = set(payload()) | {Path("native/bin/aurum-crypto-core"), Path("native/bin/prisma-opera-bridge")}
    for p in app.rglob("*"):
        if p.is_symlink() and p.is_relative_to(app/"Contents/Frameworks/LiveKitWebRTC.framework"):
            if not p.resolve(strict=True).is_relative_to((app/"Contents/Frameworks/LiveKitWebRTC.framework").absolute()):
                raise ValueError("Invalid framework link")
            continue
        if p.is_symlink() or p.name.startswith(".") or p.suffix.lower() in {
            ".sqlite", ".sqlite3", ".db", ".sqlite3-shm", ".sqlite3-wal", ".env", ".pem", ".key", ".pyc"
        }:
            raise ValueError(f"Unexpected build artifact: {p.relative_to(app)}")
    if not all((root / f).is_file() for f in allowed):
        raise ValueError("Missing required AURUM runtime or OPERA helper")
    files = {p.relative_to(root) for p in root.rglob("*") if p.is_file()}
    if not set(payload()).issubset(files) or not files.issubset(allowed):
        raise ValueError("Runtime payload differs from allowlist")
    for rel in payload():
        if (root / rel).read_bytes() != (ROOT / rel).read_bytes():
            raise ValueError(f"Runtime payload mismatch: {rel}")
    helpers = [
        root / "native/bin/aurum-crypto-core",
        root / "native/bin/prisma-opera-bridge",
        app / "Contents/Resources/OperaHost/prisma-opera-bridge",
    ]
    if any(not f.is_file() or not os.access(f, os.X_OK) for f in helpers):
        raise ValueError("Missing or non-executable runtime helper")
    if helpers[1].read_bytes() != helpers[2].read_bytes():
        raise ValueError("OPERA helper copies differ")
    print(f"Runtime payload verified ({len(files)} files)")


if __name__ == "__main__":
    verify()
    if len(sys.argv) == 1:
        print(SHORT, BUILD_NUMBER)
    elif len(sys.argv) == 3 and sys.argv[1] in {"stage", "audit"}:
        (stage if sys.argv[1] == "stage" else audit)(Path(sys.argv[2]))
    else:
        raise SystemExit("Expected stage or audit and destination")
