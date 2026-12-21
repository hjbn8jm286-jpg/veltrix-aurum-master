"""Synthetic Mac foreground peers. No API key, user data or manual sync calls."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT))
from aurum_iv.server import create_relay_server


def main():
    with tempfile.TemporaryDirectory(prefix="aurum-wake-") as folder:
        server, engine = create_relay_server(Path(folder),"127.0.0.1",0)
        states = []
        wait = engine.native_wait
        def track(*args):
            result = wait(*args)
            states.append(result["state"])
            return result
        engine.native_wait = track
        worker = threading.Thread(target=server.serve_forever,daemon=True)
        worker.start()
        try:
            url = "http://127.0.0.1:%d" % server.server_address[1]
            subprocess.run([sys.executable, str(ROOT/"scripts/mac_tests.py"),"WakeFlowTests"],
                           cwd=ROOT/"native/macos/AURUMIV",check=True,
                           env=dict(os.environ,AURUM_TEST_RELAY=url))
            assert "ready" in states
            print("PASS: QR invitation + reply, automatic session, foreground wake, 30 ordered messages, offline resume")
        finally:
            server.shutdown()
            server.server_close()
            worker.join(3)


if __name__ == "__main__":
    main()
