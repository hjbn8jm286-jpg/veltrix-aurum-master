"""Cold-start the candidate scene in an isolated iPad simulator application."""
import json
from pathlib import Path
import plistlib
import subprocess
import shutil
import tempfile
import time
import uuid

import aurum_release as release

ROOT = Path(__file__).resolve().parents[1]


def run(*args, timeout=150):
    return subprocess.check_output(args, text=True, timeout=timeout).strip()


def main():
    release.verify()
    sims = json.loads(run("xcrun","simctl","list","devices","available","-j"))["devices"]
    device = next(d for group in sims.values() for d in group
                  if d["name"].startswith("iPad Air") and d["state"] == "Shutdown")
    udid = device["udid"]
    bundle = "com.veltrix.aurumiv.smoke" + uuid.uuid4().hex
    candidate = ROOT/"dist/candidates"/f"{release.SHORT}-{release.BUILD_NUMBER}"/"AURUMIV-iPadOS.app"
    if not candidate.exists():
        candidate = candidate.parent/"device"/candidate.name
    info = plistlib.loads((candidate/"Info.plist").read_bytes())
    assert info["CFBundleVersion"] == release.BUILD_NUMBER
    assert info["UIBackgroundModes"] == (["fetch","audio","voip"] if info.get("AurumVoIP") else ["fetch","audio"])
    assert info["BGTaskSchedulerPermittedIdentifiers"] == ["com.veltrix.aurumiv.refresh"]
    info["CFBundleIdentifier"] = bundle
    info["CFBundleSupportedPlatforms"] = ["iPhoneSimulator"]
    lib = ROOT/"native/xcframework/AurumCoreFFI.xcframework/ios-arm64-simulator"
    sdk = run("xcrun","--sdk","iphonesimulator","--show-sdk-path")
    with tempfile.TemporaryDirectory(prefix="aurum-launch-") as folder:
        app = Path(folder)/"AURUMIV.app"
        app.mkdir()
        (app/"Info.plist").write_bytes(plistlib.dumps(info))
        entry = Path(folder)/"Entry.swift"
        entry.write_text("""import SwiftUI
@main
struct Smoke: App {
    var body: some Scene { AURUMIVRootScene() }
}
""")
        rtc=ROOT/"native/xcframework/LiveKitWebRTC.xcframework/ios-arm64_x86_64-simulator"
        framework=app/"Frameworks/LiveKitWebRTC.framework"
        shutil.copytree(rtc/framework.name,framework,ignore=shutil.ignore_patterns("Headers","Modules","_CodeSignature"))
        run("codesign","-s","-","--force",str(framework))
        run("xcrun","--sdk","iphonesimulator","swiftc","-F",str(rtc),"-framework","LiveKitWebRTC",
            "-Xlinker","-rpath","-Xlinker","@executable_path/Frameworks","-parse-as-library","-sdk",sdk,
            "-target","arm64-apple-ios16.0-simulator","-I",str(lib/"Headers"),"-Xcc",
            f"-fmodule-map-file={lib}/Headers/module.modulemap","-L",str(lib),"-laurum_core",
            "-o",str(app/info["CFBundleExecutable"]),*sorted(str(p) for p in release.IOS.glob("*.swift")),str(entry))
        run("codesign","-s","-","--force",str(app))
        installed = False
        run("xcrun","simctl","boot",udid)
        try:
            run("xcrun","simctl","bootstatus",udid)
            # Installation can wait on simulator services even after bootstatus.
            # Budget that separately from the two cold starts and the survival checks.
            print("Installing isolated smoke app on", device["name"], flush=True)
            try:
                run("xcrun","simctl","install",udid,str(app),timeout=330)
                installed = True
            except (subprocess.TimeoutExpired, subprocess.CalledProcessError):
                installed = subprocess.run(["xcrun","simctl","get_app_container",udid,bundle],
                                           capture_output=True,timeout=30).returncode == 0
                raise
            for attempt in range(2):
                print("Cold launch", attempt+1, flush=True)
                result = run("xcrun","simctl","launch",udid,bundle)
                pid = int(result.rsplit(":",1)[-1])
                time.sleep(6)
                executable = run("ps","-p",str(pid),"-o","comm=")
                assert executable.endswith("/AURUMIV.app/AURUMIV"), "App did not survive launch"
                run("xcrun","simctl","terminate",udid,bundle)
            print("PASS: two cold launches of the candidate scene on",device["name"],"simulator")
        finally:
            try:
                if installed:
                    run("xcrun","simctl","uninstall",udid,bundle,timeout=300)
                    assert bundle not in run("xcrun","simctl","listapps",udid)
            finally:
                run("xcrun","simctl","shutdown",udid)


if __name__ == "__main__":
    main()
