"""Run an isolated Mac + Apple client convergence check. No existing vault is used."""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess as sp
import sys
import tempfile
import time
from build_and_test_physical_ipad import build_and_sign_ipad_app, IOS_SRC, IOS_HDR, ROOT, release

BUNDLE = "com.veltrix.aurumiv.mirrorprobe"
SERVICE = "_aurum-mirror._tcp"


def run(*items, **kwargs):
    return sp.run(items, check=True, **kwargs)


def catalyst(destination):
    sdk = Path(sp.check_output(["xcrun","--sdk","macosx","--show-sdk-path"],text=True).strip())
    support = sdk/"System/iOSSupport"
    lib = ROOT/"native/aurum-core/target/aarch64-apple-ios-macabi/release"
    run("cargo","rustc","--locked","--release","--manifest-path",ROOT/"native/aurum-core/Cargo.toml",
        "--lib","--crate-type","staticlib","--target","aarch64-apple-ios-macabi")
    exe = destination/"Contents/MacOS/MirrorProbe"
    exe.parent.mkdir(parents=True)
    rtc=ROOT/"native/xcframework/LiveKitWebRTC.xcframework/ios-arm64_x86_64-maccatalyst"
    # The upstream Catalyst slice is unsigned. Embed and sign a private copy for the test process.
    framework=destination/"Contents/Frameworks/LiveKitWebRTC.framework"
    framework.parent.mkdir(parents=True,exist_ok=True)
    run("ditto","--noextattr","--norsrc","--arch","arm64",rtc/framework.name,framework)
    run("codesign","--force","--sign","-","--timestamp=none",framework)
    run("swiftc","-F",rtc,"-framework","LiveKitWebRTC","-Xlinker","-rpath","-Xlinker","@executable_path/../Frameworks","-swift-version","5","-target","arm64-apple-ios16.0-macabi","-sdk",sdk,
        "-Fsystem",support/"System/Library/Frameworks","-I",support/"usr/include",
        "-I",IOS_HDR,"-Xcc","-fmodule-map-file="+str(IOS_HDR/"module.modulemap"),
        *sorted(IOS_SRC.glob("*.swift")),ROOT/"scripts/MirrorProbe.swift",ROOT/"scripts/RelayTrial.swift",
        "-L",lib,"-laurum_core","-o",exe)
    info = dict(CFBundleExecutable=exe.name,CFBundleIdentifier=BUNDLE,CFBundleName="MirrorProbe",
                CFBundlePackageType="APPL",CFBundleVersion=release.BUILD_NUMBER,
                CFBundleShortVersionString=release.SHORT,NSBonjourServices=[SERVICE],
                NSLocalNetworkUsageDescription="Verify AURUM device sync on your network.")
    (destination/"Contents/Info.plist").write_bytes(plistlib.dumps(info))
    run("codesign","--force","--sign","-","--timestamp=none",destination)
    return exe


def sign(app,profile,device,bundle):
    p = plistlib.loads(sp.check_output(["security","cms","-D","-i",profile]))
    team = p["TeamIdentifier"][0]
    prefix = p["ApplicationIdentifierPrefix"][0]
    assert p["ExpirationDate"] > datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
    allowed = p["Entitlements"]["application-identifier"]
    assert allowed in (prefix+".*",prefix+"."+bundle)
    push = p["Entitlements"].get("aps-environment") if allowed == prefix+"."+bundle and bundle != BUNDLE else None
    assert device in p["ProvisionedDevices"], "Profile does not list this iPad"
    identities = sp.check_output(["security","find-identity","-v","-p","codesigning"],text=True)
    choices = [hashlib.sha1(der).hexdigest().upper() for der in p["DeveloperCertificates"]]
    identity = next(sha for sha in choices if sha in identities)
    (app/"embedded.mobileprovision").write_bytes(profile.read_bytes())
    path = app/"Info.plist"
    info = plistlib.loads(path.read_bytes())
    info.update(CFBundleIdentifier=bundle,CFBundleDisplayName="AURUM Probe" if bundle == BUNDLE else "AURUM "+release.SHORT)
    if push in ("development","production"):
        info["AurumVoIP"] = True
        info["UIBackgroundModes"] = ["fetch","audio","voip"]
    path.write_bytes(plistlib.dumps(info))
    ent = {"application-identifier":prefix+"."+bundle,"com.apple.developer.team-identifier":team,
           "keychain-access-groups":[prefix+"."+bundle]}
    if info.get("AurumVoIP"):
        ent["aps-environment"] = push
    with tempfile.TemporaryDirectory() as tmp:
        entitlement = Path(tmp)/"entitlements.plist"
        entitlement.write_bytes(plistlib.dumps(ent))
        # Finder may add metadata while building under a synced Documents folder.
        # Only remove these two signing-incompatible attributes in the staging app.
        for node in (app, *app.rglob("*")):
            if node.is_symlink():
                continue
            if node.is_dir() and node.suffix in {".app", ".framework"}:
                attrs = sp.check_output(["/usr/bin/xattr",node],text=True).splitlines()
                for attr in set(attrs) & {"com.apple.FinderInfo","com.apple.ResourceFork"}:
                    run("/usr/bin/xattr","-d",attr,node)
        run("codesign","--force","--sign",identity,"--timestamp=none",app/"Frameworks/LiveKitWebRTC.framework")
        run("codesign","--force","--sign",identity,"--entitlements",entitlement,"--timestamp=none",app)
    run("codesign","--verify","--strict","--deep",app)


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--catalyst",action="store_true")
    parser.add_argument("--profile",type=Path)
    parser.add_argument("--device")
    parser.add_argument("--reuse",type=Path)
    args=parser.parse_args()
    release.verify()
    if not args.catalyst and not (args.device and args.profile):
        parser.error("Choose --catalyst or provide --device and --profile")
    with tempfile.TemporaryDirectory(prefix="aurum-device-") as tmp:
        root=Path(tmp)
        app=root/"MirrorProbe.app"
        if args.catalyst:
            exe=args.reuse or catalyst(app)
        else:
            if args.reuse:
                app=args.reuse
                assert plistlib.loads((app/"Info.plist").read_bytes())["CFBundleIdentifier"] == BUNDLE
            else:
                build_and_sign_ipad_app(unsigned_output=app,probe=True)
                sign(app,args.profile,args.device,BUNDLE)
            run("xcrun","devicectl","device","install","app","--device",args.device,app,timeout=120)
        host=sp.Popen([sys.executable,ROOT/"scripts/mac_tests.py","AppleMirrorTests"],cwd=ROOT,
                      env=dict(os.environ,AURUM_MIRROR_TEST_DIR=str(root),AURUM_PHYSICAL_LINK="0" if args.catalyst else "1"))
        client=None
        try:
            for _ in range(600):
                if (root/"code").is_file() or host.poll() is not None:
                    break
                time.sleep(.1)
            code=(root/"code").read_text()
            if not re.fullmatch(r'AURUM92\|Aurum-[\w-]{12}\|[A-Za-z0-9/+]{43}=',code):
                raise RuntimeError("Unexpected session code format")
            if args.catalyst:
                client=sp.Popen([exe],env=dict(os.environ,AURUM_MIRROR_PROBE=code,
                                               HOME=tmp,CFFIXED_USER_HOME=tmp))
            else:
                run("xcrun","devicectl","device","process","launch","--device",args.device,
                    "--terminate-existing",BUNDLE,env=dict(os.environ,DEVICECTL_CHILD_AURUM_MIRROR_PROBE=code,
                        DEVICECTL_CHILD_AURUM_MIRROR_ADDRESS=(root/"address").read_text().strip()),
                    timeout=60)
            if host.wait(timeout=210):
                raise RuntimeError("Apple peer test failed")
            if client and client.poll() is not None:
                raise RuntimeError("Catalyst client exited early")
            print("PASS Mac +", "Catalyst" if args.catalyst else "physical iPad")
        finally:
            for process in (host,client):
                if process and process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=5)
                    except sp.TimeoutExpired:
                        process.kill()
                        process.wait()


if __name__ == "__main__":
    main()
