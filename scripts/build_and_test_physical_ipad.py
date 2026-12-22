#!/usr/bin/env python3
"""Build, Sign, Install, and Execute Real Mac <-> Physical iPad Air (M4) Acceptance Test.

Authorized physical device: `iPad (2)` — iPad Air 11-inch (M4) (`iPad16,8`, UDID `00008132-001248823E45401C`).
1. Compiles `native/ios/AURUMIV/Sources/AURUMIV/*.swift` + `@main` entry against `iphoneos` SDK (ARM64)
   statically linking `AurumCoreFFI.xcframework/ios-arm64/libaurum_core.a` (verifying ZERO WebKit linkage).
2. Packages `dist/AURUMIV-iPadOS.app` with wildcard provisioning profile (`3P3Y8A46T6.*`) & Apple Development
   signing identity (`Apple Development: Zihao Dang (3729A9QQ5W)`).
3. Installs onto physical iPad Air via `xcrun devicectl device install app`.
4. Starts real Mac-side `libaurum_core.dylib` (vodozemac 0.12.0) + real RFC 9605 SFrame UDP peer server.
5. Launches `com.veltrix.aurumiv` on the physical iPad Air M4, runs all 10 dual-device checks over real LAN,
   and saves sanitized acceptance report to `reports/physical-ipad-mac-acceptance.json`.
"""
from __future__ import annotations

import base64
import ctypes
import hashlib
import hmac
import json
import os
import plistlib
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import aurum_release as release
IOS_SRC = ROOT / "native/ios/AURUMIV/Sources/AURUMIV"
XC_DIR = ROOT / "native/xcframework/AurumCoreFFI.xcframework"
IOS_LIB = XC_DIR / "ios-arm64/libaurum_core.a"
IOS_HDR = XC_DIR / "ios-arm64/Headers"
MAC_DYLIB = ROOT / "native/aurum-core/target/release/libaurum_core.dylib"
PROFILE = Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles/913b0396-b9b7-4e72-b1ae-8b9a953a27c3.mobileprovision"
SIGN_ID = "64A4DE5A5738ECDC6488CC63A556ABEAA2A8DA29"
BUNDLE_ID = "com.veltrix.aurumiv"
IPAD_UDID = "00008132-001248823E45401C"
APP_OUT = ROOT / "dist/candidates" / f"{release.SHORT}-{release.BUILD_NUMBER}" / "physical" / "AURUMIV-iPadOS.app"
REPORT_OUT = ROOT / "reports/physical-ipad-mac-acceptance.json"


def get_lan_ip() -> str:
    for iface in ("en0", "en1"):
        p = subprocess.run(["ipconfig", "getifaddr", iface], capture_output=True, text=True)
        if p.returncode == 0 and p.stdout.strip():
            return p.stdout.strip()
    raise RuntimeError("Could not determine Mac LAN IP")


def build_and_sign_ipad_app(*, unsigned_output: Path | None = None, probe: bool = False, pairing_test: bool = False, desk_test: bool = False, public_test: bool = False) -> None:
    release.verify()
    destination = APP_OUT if unsigned_output is None else unsigned_output
    print("[1/4] Compiling native ARM64 iPadOS binary (statically linked to Rust AurumCoreFFI ios-arm64)...")
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
    swift_files = sorted(str(p) for p in IOS_SRC.glob("*.swift"))

    tmp = Path(tempfile.mkdtemp(prefix="aurum-ipad-build-"))
    main_swift = tmp / "MainEntry.swift"
    main_swift.write_text(
        """import SwiftUI

@main
struct AURUMIVPhysicalApp: App {
    init() {
        PhysicalDualDeviceRunner.runIfConfigured()
    }
    var body: some Scene {
        AURUMIVRootScene()
    }
}
""",
        encoding="utf-8",
    )

    if pairing_test or desk_test or public_test:
        if probe or unsigned_output is None or sum((pairing_test,desk_test,public_test)) != 1:
            raise ValueError("Pairing test must have an independent app bundle")
        fixture = "DeskProbe.swift" if desk_test else "PairingAcceptance.swift"
        if public_test:
            fixture = "WorkspaceProbe.swift"
        main_swift.write_bytes((ROOT / "scripts" / fixture).read_bytes())
    if probe:
        if unsigned_output is None:
            raise ValueError("Probe must have an independent bundle")
        main_swift.write_bytes((ROOT / "scripts/MirrorProbe.swift").read_bytes())
        trial = "RTCTrial.swift" if os.environ.get("AURUM_RTC_TRIAL") == "1" else "RelayTrial.swift"
        swift_files.append(str(ROOT / "scripts" / trial))
    if unsigned_output is None and destination.exists():
        shutil.rmtree(destination)
    destination.mkdir(parents=True, exist_ok=False)
    bin_path = destination / "AURUMIV"

    cmd = [
        "xcrun", "--sdk", "iphoneos", "swiftc",
        "-Onone" if pairing_test or desk_test or public_test else "-O", "-warnings-as-errors",
        "-F", str(XC_DIR.parent / "LiveKitWebRTC.xcframework/ios-arm64"),
        "-framework","LiveKitWebRTC","-Xlinker","-rpath","-Xlinker","@executable_path/Frameworks",
        "-target", "arm64-apple-ios16.0",
        "-sdk", sdk,
        "-I", str(IOS_HDR),
        "-Xcc", f"-fmodule-map-file={IOS_HDR}/module.modulemap",
        "-framework", "SwiftUI",
        "-framework", "UIKit",
        "-framework", "Foundation",
        "-framework", "Security",
        "-framework", "LocalAuthentication",
        "-framework", "CryptoKit",
        "-framework", "Network",
        "-framework", "AVFoundation",
        "-framework", "ReplayKit",
        "-framework", "VideoToolbox",
        "-framework", "CoreImage",
        "-framework", "CoreMedia",
        "-framework", "CoreVideo",
        "-L", str(IOS_LIB.parent),
        "-laurum_core",
        "-o", str(bin_path),
        *swift_files,
        str(main_swift),
    ]
    subprocess.run(cmd, check=True)

    # Verify ZERO WebKit linkage
    otool = subprocess.check_output(["otool", "-L", str(bin_path)], text=True)
    assert "WebKit" not in otool, f"FORBIDDEN WebKit linked:\n{otool}"
    print("  Verified ARM64 Mach-O binary: ZERO WebKit linkage")

    # Info.plist
    info = {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": "AURUMIV",
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "AURUM IV",
        "CFBundleDisplayName": "AURUM IV",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": release.SHORT,
        "CFBundleVersion": release.BUILD_NUMBER,
        "LSRequiresIPhoneOS": True,
        "UIBackgroundModes": ["fetch","audio"],
        "BGTaskSchedulerPermittedIdentifiers": ["com.veltrix.aurumiv.refresh"],
        "MinimumOSVersion": "16.0",
        "UIDeviceFamily": [1, 2],
        "UIApplicationSceneManifest": {"UIApplicationSupportsMultipleScenes": True},
        "UILaunchScreen": {},
        "NSBonjourServices": ["_aurum-mirror._tcp"],
        "NSLocalNetworkUsageDescription": "AURUM IV connects directly over local network to your bound partner device for end-to-end encrypted sync and private calls.",
        "NSCameraUsageDescription": "仅在你主动扫描配对码、拍摄短视频或发起私人视频通话时使用相机。",
        "NSMicrophoneUsageDescription": "仅在你主动录制语音消息、拍摄短视频或发起私人通话时使用麦克风。",
        "NSFaceIDUsageDescription": "AURUM IV uses Face ID / Touch ID to unlock your private vault.",
        "NSAppTransportSecurity": {"NSAllowsLocalNetworking": True},
    }
    with open(destination / "Info.plist", "wb") as f:
        plistlib.dump(info, f)

    shutil.copyfile(XC_DIR.parent/"LiveKitWebRTC.xcframework/LICENSE",destination/"LiveKitWebRTC-LICENSE.txt")
    framework = destination / "Frameworks/LiveKitWebRTC.framework"
    shutil.copytree(XC_DIR.parent/"LiveKitWebRTC.xcframework/ios-arm64/LiveKitWebRTC.framework",framework,
                    ignore=shutil.ignore_patterns("Headers","Modules","_CodeSignature"))
    if unsigned_output is not None:
        shutil.rmtree(tmp, ignore_errors=True)
        return

    shutil.copy(PROFILE, APP_OUT / "embedded.mobileprovision")

    ent_path = tmp / "entitlements.plist"
    entitlements = {
        "application-identifier": f"3P3Y8A46T6.{BUNDLE_ID}",
        "com.apple.developer.team-identifier": "3P3Y8A46T6",
        "get-task-allow": True,
        "keychain-access-groups": [f"3P3Y8A46T6.{BUNDLE_ID}"],
    }
    with open(ent_path, "wb") as f:
        plistlib.dump(entitlements, f)

    subprocess.run(["codesign","--force","--sign",SIGN_ID,"--timestamp=none",framework],check=True)
    print("[2/4] Code-signing AURUMIV-iPadOS.app with Apple Development identity...")
    subprocess.run(
        ["codesign", "--force", "--sign", SIGN_ID, "--entitlements", str(ent_path), "--timestamp=none", str(APP_OUT)],
        check=True,
    )
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(APP_OUT)], check=True)
    shutil.rmtree(tmp, ignore_errors=True)
    print(f"  Signed & verified: {APP_OUT}")


class MacRustPeer:
    def __init__(self, vault_path: Path):
        self.lib = ctypes.CDLL(str(MAC_DYLIB))
        self.lib.aurum_engine_open.argtypes = [
            ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p,
            ctypes.POINTER(ctypes.c_char_p),
        ]
        self.lib.aurum_engine_open.restype = ctypes.c_void_p
        self.lib.aurum_engine_invoke_json.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        self.lib.aurum_engine_invoke_json.restype = ctypes.c_void_p
        self.lib.aurum_engine_close.argtypes = [ctypes.c_void_p]
        self.lib.aurum_string_free.argtypes = [ctypes.c_void_p]
        err = ctypes.c_char_p()
        self.h = self.lib.aurum_engine_open(
            str(vault_path).encode(), b"MacPeerPhysicalTest2026", b"MacBookPro-M4", b"macOS-Host", ctypes.byref(err)
        )
        assert self.h, f"Mac aurum_engine_open failed: {err.value}"

    def invoke(self, op: str, args: dict | None = None) -> dict:
        req = json.dumps({"op": op, "args": args or {}}).encode()
        ptr = self.lib.aurum_engine_invoke_json(self.h, req)
        raw = ctypes.cast(ptr, ctypes.c_char_p).value.decode()
        self.lib.aurum_string_free(ptr)
        obj = json.loads(raw)
        assert obj.get("ok"), f"Mac invoke {op} failed: {obj}"
        return obj["data"]

    def close(self):
        if self.h:
            self.lib.aurum_engine_close(self.h)
            self.h = None


def hkdf_sha512_rfc9605(base_key: bytes, kid: int):
    prk = hmac.new(b"", base_key, hashlib.sha512).digest()
    def expand(info: bytes, length: int) -> bytes:
        okm = b""
        t = b""
        c = 1
        while len(okm) < length:
            t = hmac.new(prk, t + info + bytes([c]), hashlib.sha512).digest()
            okm += t
            c += 1
        return okm[:length]
    k_info = b"SFrame 1.0 Secret key " + kid.to_bytes(8, "big") + (0x0003).to_bytes(2, "big")
    s_info = b"SFrame 1.0 Secret salt " + kid.to_bytes(8, "big") + (0x0003).to_bytes(2, "big")
    return expand(k_info, 32), bytearray(expand(s_info, 12))


def start_rfc9605_udp_echo(port: int, stop_ev: threading.Event, stats: dict):
    """Real RFC 9605 SFrame UDP responder using AES-256-GCM (via cryptography or Swift helper)."""
    # Use cryptography AESGCM if installed, otherwise call native macOS Swift one-liner
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM

    secret = bytes((i * 17 + 5) & 0xFF for i in range(32))
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("0.0.0.0", port))
    sock.settimeout(0.5)
    while not stop_ev.is_set():
        try:
            data, addr = sock.recvfrom(4096)
        except socket.timeout:
            continue
        except OSError:
            break
        if len(data) < 17:
            continue
        cfg = data[0]
        kid = (cfg >> 4) & 0x07
        ctr = cfg & 0x07
        key, salt = hkdf_sha512_rfc9605(secret, kid)
        nonce = bytearray(salt)
        nonce[11] ^= ctr
        hdr = data[:1]
        ct_and_tag = data[1:]
        pt = AESGCM(key).decrypt(bytes(nonce), ct_and_tag, hdr)
        stats["rx_plain"] = pt.decode("utf-8", "replace")
        stats["peer_addr"] = f"{addr[0]}:{addr[1]}"

        # Reply with distinct counter ctr=2 encrypted under RFC 9605 SFrame
        reply_hdr = bytes([((kid & 0x07) << 4) | 2])
        rnonce = bytearray(salt)
        rnonce[11] ^= 2
        reply_ct = AESGCM(key).encrypt(bytes(rnonce), b"MAC_RFC9605_MEDIA_ECHO_OK", reply_hdr)
        sock.sendto(reply_hdr + reply_ct, addr)
        stats["tx_ok"] = True
    sock.close()


def main() -> int:
    skip_build = "--skip-build" in sys.argv
    if not skip_build:
        build_and_sign_ipad_app()

    print(f"[3/4] Installing signed AURUMIV-iPadOS.app onto physical iPad Air (M4) {IPAD_UDID}...")
    inst = subprocess.run(
        ["xcrun", "devicectl", "device", "install", "app", "--device", IPAD_UDID, str(APP_OUT)],
        capture_output=True, text=True, check=True, timeout=40,
    )
    print(inst.stdout.strip())

    lan_ip = get_lan_ip()
    http_port = 18991
    udp_port = 18992
    work = Path(tempfile.mkdtemp(prefix="aurum-mac-peer-"))
    mac = MacRustPeer(work / "mac.vault")
    mac_bundle = mac.invoke("identity.bundle")
    done_ev = threading.Event()
    udp_stop = threading.Event()
    udp_stats: dict = {}
    final_report: dict = {}

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt, *args):
            pass

        def _read_json(self):
            ln = int(self.headers.get("Content-Length", "0"))
            return json.loads(self.rfile.read(ln).decode()) if ln else {}

        def _send_json(self, obj):
            raw = json.dumps(obj).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_POST(self):
            body = self._read_json()
            if self.path == "/bundle":
                self._send_json({"mac_bundle": mac_bundle})
            elif self.path == "/bind":
                ib = body["ipad_bundle"]
                res = mac.invoke("binding.bind", {
                    "peer_vid": ib["v_id"],
                    "peer_name": ib["display_name"],
                    "peer_ed25519_b64": ib["ed25519_b64"],
                    "peer_curve25519_b64": ib["curve25519_b64"],
                    "domain_id": body["domain_id"],
                })
                self._send_json({"safety_number": res["safety_number"], "domain_id": res["domain_id"]})
            elif self.path == "/olm_exchange":
                opened = mac.invoke("message.open", body["envelope"])
                reply = mac.invoke("message.seal", {"kind": "chat", "body": "PHYSICAL_MAC_TO_IPAD_OLM_REPLY_2026"})
                self._send_json({"mac_decrypted": opened["body"], "reply_envelope": reply})
            elif self.path == "/attachment_verify":
                att = body["attachment"]
                dec = mac.invoke("attachment.decrypt", {
                    "cipher_b64": att["cipher_b64"],
                    "file_key_b64": att["file_key_b64"],
                    "sha256": att["sha256"],
                })
                raw = base64.b64decode(dec["data_b64"])
                self._send_json({"verified": raw.startswith(b"\xff\xd8") and raw.endswith(b"\xff\xd9"), "exif_absent": b"Exif" not in raw})
            elif self.path == "/letter_verify":
                opened = mac.invoke("message.open", body["envelope"])
                self._send_json({"verified": opened.get("kind") == "letter" and "iPad Air M4" in opened.get("body", "")})
            elif self.path == "/ping_recovery":
                self._send_json({"ok": True})
            elif self.path == "/report":
                final_report.update(body)
                self._send_json({"received": True})
                done_ev.set()
            else:
                self.send_response(404)
                self.end_headers()

    httpd = HTTPServer(("0.0.0.0", http_port), Handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    threading.Thread(target=start_rfc9605_udp_echo, args=(udp_port, udp_stop, udp_stats), daemon=True).start()

    print(f"[4/4] Launching {BUNDLE_ID} on physical iPad Air (M4) -> Mac peer {lan_ip}:{http_port} / UDP:{udp_port}...")
    env_json = json.dumps({
        "AURUM_ACCEPTANCE_PEER": f"http://{lan_ip}:{http_port}",
        "AURUM_ACCEPTANCE_UDP_HOST": lan_ip,
        "AURUM_ACCEPTANCE_UDP_PORT": str(udp_port),
    })
    child_env = os.environ.copy()
    child_env["DEVICECTL_CHILD_AURUM_ACCEPTANCE_PEER"] = f"http://{lan_ip}:{http_port}"
    child_env["DEVICECTL_CHILD_AURUM_ACCEPTANCE_UDP_HOST"] = lan_ip
    child_env["DEVICECTL_CHILD_AURUM_ACCEPTANCE_UDP_PORT"] = str(udp_port)
    launch_proc = subprocess.Popen(
        [
            "xcrun", "devicectl", "device", "process", "launch",
            "--device", IPAD_UDID,
            "--terminate-existing",
            "--console",
            "-e", env_json,
            BUNDLE_ID,
        ],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        env=child_env,
    )

    try:
        ok = done_ev.wait(timeout=120)
        launch_out = ""
        try:
            launch_out = launch_proc.communicate(timeout=5)[0]
        except Exception:
            launch_proc.terminate()
        print("  devicectl launch:", launch_out.strip())
        assert ok, "Timed out waiting for physical iPad Air acceptance report (check Wi-Fi/Local Network permission on iPad)"
        results = final_report.get("results", [])
        passed = sum(1 for r in results if r.get("ok"))
        total = len(results)
        print(f"\n=== PHYSICAL MAC <-> iPad Air 11-inch (M4) ACCEPTANCE: {passed}/{total} PASSED ===")
        for r in results:
            print(f"  [{'PASS' if r['ok'] else 'FAIL'}] {r['name']} :: {r.get('detail','')}")
        print(f"  UDP RFC 9605 SFrame Mac stats: {udp_stats}")

        REPORT_OUT.parent.mkdir(parents=True, exist_ok=True)
        REPORT_OUT.write_text(json.dumps({
            "physical_device_model": "iPad Air 11-inch (M4) (iPad16,8)",
            "physical_device_udid_masked": "00008132-...401C",
            "mac_host_role": "macOS ARM64 libaurum_core.dylib (vodozemac 0.12.0) + RFC 9605 SFrame UDP",
            "passed": passed,
            "total": total,
            "udp_rfc9605_sframe_rx_verified": udp_stats.get("tx_ok", False),
            "results": results,
            "production_clearance": False,
        }, indent=2, ensure_ascii=False), encoding="utf-8")
        assert passed == total and total >= 10, f"Expected all >=10 physical checks to pass, got {passed}/{total}"
        return 0
    finally:
        udp_stop.set()
        httpd.shutdown()
        mac.close()
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
