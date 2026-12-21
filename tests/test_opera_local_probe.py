"""macOS integration checks for the identical Apple client source."""
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import aurum_bridge_always_on as bridge
import aurum_release as release


@unittest.skipUnless(sys.platform == "darwin", "Uses Swift and Darwin")
class ProbeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        release.verify()
        tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(tmp.cleanup)
        cls.probe = Path(tmp.name) / "probe"
        main = Path(tmp.name) / "main.swift"
        main.write_text("""import Foundation
let start = DispatchTime.now().uptimeNanoseconds
let ready = OperaLocalProbe.ready()
let ms = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
print(ready ? "ready" : "down", ms)
""")
        subprocess.run(["swiftc", str(release.MAC / "OperaLocalProbe.swift"),
                        str(main), "-o", str(cls.probe)], check=True)

    def run_probe(self, addr, disabled=False):
        env = dict(os.environ, AURUM_BRIDGE_ADDR=addr, AURUM_BRIDGE_DISABLE=str(int(disabled)))
        state, elapsed = subprocess.check_output([str(self.probe)], text=True, env=env, timeout=20).split()
        self.assertLess(int(elapsed), 550)
        return state

    def serve(self, handler):
        server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        thread = threading.Thread(target=server.serve_forever, args=(.02,), daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join, 1)
        self.addCleanup(server.shutdown)
        return f"127.0.0.1:{server.server_port}"

    def test_valid_and_disabled(self):
        address = self.serve(bridge.Handler)
        self.assertEqual(self.run_probe(address), "ready")
        self.assertEqual(self.run_probe(address, True), "down")

    def test_wrong_service_replay_redirect_timeout(self):
        class Other(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                if self.server.mode == "slow":
                    time.sleep(.65)
                    return
                if self.server.mode == "redirect":
                    self.send_response(302)
                    self.send_header("Location", "/aurum/v1/health")
                    self.end_headers()
                    return
                body = b"other" if self.server.mode == "other" else b"aurum-cross-os/1 " + b"a" * 32 + b"\n"
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        for mode in ["other", "replay", "redirect", "slow"]:
            with self.subTest(mode=mode):
                class Fixture(Other):
                    def do_GET(self):
                        self.server.mode = self.mode
                        super().do_GET()
                Fixture.mode = mode
                address = self.serve(Fixture)
                self.assertEqual(self.run_probe(address), "down")

    def test_invalid_endpoint_and_stopped(self):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.assertEqual(self.run_probe("127.0.0.1:%s" % sock.getsockname()[1]), "down")
        for val in ["", "0.0.0.0:18766", "127.0.0.1:0", "127.0.0.1:99999"]:
            self.assertEqual(self.run_probe(val), "down")


if __name__ == "__main__":
    unittest.main()
