"""Exercise both native clients with throwaway identities on a trusted USB-connected iPad."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
import uuid

from build_and_test_physical_ipad import ROOT, build_and_sign_ipad_app
from test_device_sync import sign

BUNDLE = "com.veltrix.aurumiv.connectiontest099"
MAC = ROOT / "native/macos/AURUMIV"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--device", required=True)
    parser.add_argument("--profile", required=True, type=Path)
    parser.add_argument("--screenshot", type=Path)
    args = parser.parse_args()
    batch = str(uuid.uuid4())

    def device(command, action, *extra, check=True):
        invocation = ["xcrun", "devicectl", "device", command, action, "--device", args.device, *extra]
        return subprocess.run(invocation, timeout=90, capture_output=True, check=check,
                              env=dict(os.environ, DEVICECTL_CHILD_AURUM_PAIRING_BATCH=batch))

    with tempfile.TemporaryDirectory(prefix="aurum-pair-") as tmp:
        folder = Path(tmp)
        app = folder / "PairTrial.app"
        build_and_sign_ipad_app(unsigned_output=app, pairing_test=True)
        sign(app, args.profile, args.device, BUNDLE)
        device("install", "app", app)
        runner = subprocess.Popen(
            ["swift", "test", "-j", "3", "--filter", "IntroductionTests.testDeviceExchange"],
            env=dict(os.environ, AURUM_PAIRING_TEST_FOLDER=tmp), cwd=MAC)

        def transfer(name, receive=True):
            remote = "Documents/" + batch + "-" + name
            local = folder / name
            src, dst = (remote, local) if receive else (local, remote)
            return device("copy", "from" if receive else "to", "--domain-type", "appDataContainer",
                          "--domain-identifier", BUNDLE, "--source", src, "--destination", dst,
                          check=not receive).returncode == 0

        def wait(name, receive=False):
            until = time.monotonic() + 110
            while time.monotonic() < until:
                if receive:
                    if transfer(name):
                        return
                    if transfer("failure.json"):
                        raise RuntimeError(json.loads((folder / "failure.json").read_text())["failed"])
                elif (folder / name).is_file():
                    transfer(name, False)
                    return
                if runner.poll() is not None:
                    raise RuntimeError("Mac test stopped before " + name)
                time.sleep(0.6)
            raise TimeoutError(name)

        try:
            wait("input.json")
            device("process", "launch", "--terminate-existing", BUNDLE)
            wait("output.json", True)
            wait("return.json")
            wait("result.json", True)
            if runner.wait(timeout=20):
                raise RuntimeError("Mac peer checks failed")
            if args.screenshot:
                if not transfer("ipad-home.png"):
                    raise RuntimeError("Missing iPad capture")
                args.screenshot.write_bytes((folder / "ipad-home.png").read_bytes())
            print("PASS Mac and iPad over USB: invitation, reply, matching safety numbers, two-way messages")
        finally:
            if runner.poll() is None:
                runner.terminate()
                runner.wait(timeout=20)


if __name__ == "__main__":
    main()
