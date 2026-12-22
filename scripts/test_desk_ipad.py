"""Exercise workspace replication between two throwaway vaults over LAN."""
import argparse
import os
from pathlib import Path
import subprocess
import tempfile
import time

from test_device_sync import ROOT, build_and_sign_ipad_app, sign


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--device", required=True)
    parser.add_argument("--profile", type=Path, required=True)
    args = parser.parse_args()
    bundle = "com.veltrix.aurumiv.deskcheck099"

    def device(action, obj, *extra, **options):
        subprocess.run(["xcrun", "devicectl", "device", action, obj, "--device", args.device, *extra],
                       check=True, timeout=90, **options)

    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp)
        app = folder / "DeskProbe.app"
        build_and_sign_ipad_app(unsigned_output=app, desk_test=True)
        sign(app, args.profile, args.device, bundle)
        device("install", "app", app)
        host = None
        try:
            host = subprocess.Popen(["swift", "test", "-j", "4", "--filter", "DeskSyncTests.testDeskSync"],
                                    cwd=ROOT / "native/macos/AURUMIV",
                                    env=dict(os.environ, AURUM_DESK_TEST_DIR=tmp))
            deadline = time.monotonic() + 180
            while not (folder / "code").exists():
                if time.monotonic() >= deadline or host.poll() is not None:
                    raise RuntimeError("Mac failed to open workspace sync")
                time.sleep(0.2)
            env = dict(os.environ, DEVICECTL_CHILD_AURUM_DESK_CODE=(folder / "code").read_text(),
                       DEVICECTL_CHILD_AURUM_DESK_ADDRESS=(folder / "address").read_text())
            device("process", "launch", "--terminate-existing", bundle, env=env)
            if host.wait(timeout=195):
                raise RuntimeError("Workspace test failed")
        finally:
            if host and host.poll() is None:
                host.terminate()
                host.wait(timeout=15)
            device("uninstall", "app", bundle)


if __name__ == "__main__":
    main()
