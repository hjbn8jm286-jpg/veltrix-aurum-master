"""Local, synthetic macOS to iPad simulator integration test."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from aurum_iv.server import create_relay_server


def main():
    # Do not consume the peer rendezvous window compiling the Mac test executable.
    subprocess.run(["swift","build","--build-tests","-j","3"],cwd=ROOT/"native/macos/AURUMIV",check=True)
    sims = json.loads(subprocess.check_output(["xcrun","simctl","list","devices","available","-j"]))["devices"]
    device = next(d for group in sims.values() for d in group if d["name"].startswith("iPad Air") and d["state"]=="Shutdown")
    codes = {}
    ready = threading.Event()
    class Pairing(BaseHTTPRequestHandler):
        def log_message(self,*args):
            pass
        def do_POST(self):
            if self.path not in ("/invite","/reply","/relationship","/digest","/audio","/video","/done","/confirmed","/transfer","/ack","/sourceMedia","/targetMedia","/window"):
                return self.send_error(404)
            codes[self.path] = self.rfile.read(min(8192,int(self.headers["Content-Length"])))
            if self.path == "/invite":
                ready.set()
            self.send_response(200)
            self.end_headers()
        def do_GET(self):
            self.send_response(200)
            self.end_headers()
            self.wfile.write(codes.get(self.path,b""))
    with tempfile.TemporaryDirectory(prefix="aurum-ios-") as tmp:
        mailbox, _ = create_relay_server(Path(tmp)/"mail","127.0.0.1",0)
        control = ThreadingHTTPServer(("127.0.0.1",0),Pairing)
        for server in (control,mailbox):
            threading.Thread(target=server.serve_forever,daemon=True).start()
        env = dict(os.environ)
        for name,server in (("AURUM_TEST_RELAY",mailbox),("AURUM_TEST_EXCHANGE",control)):
            env[name] = env["TEST_RUNNER_"+name] = "http://127.0.0.1:%d" % server.server_port
        mac = None
        ios = None
        try:
            # The macOS Python launcher may export a host SDKROOT. Limit the
            # simulator SDK to this process so the Mac peer keeps its native SDK.
            sim_sdk = subprocess.check_output(
                ["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True
            ).strip()
            ios = subprocess.Popen(["xcodebuild","test","-sdk",sim_sdk,"-scheme","AURUMIV","-destination","id="+device["udid"],
                "-parallel-testing-enabled","NO","-derivedDataPath",str(Path(tmp)/"Derived"),"-jobs","3",
                # The XCTest product has no App Intents or associated metadata.
                "-disableAutomaticPackageResolution","EXTRACT_APP_INTENTS_METADATA=NO",
                "SWIFT_TREAT_WARNINGS_AS_ERRORS=YES","GCC_TREAT_WARNINGS_AS_ERRORS=YES","-quiet"],
                cwd=ROOT/"native/ios/AURUMIV",env=dict(env, SDKROOT=sim_sdk))
            for _ in range(310):
                if ready.wait(1) or ios.poll() is not None:
                    break
            if ready.is_set():
                mac = subprocess.Popen(["swift","test","--skip-build","--filter","ApplePeerTests"],cwd=ROOT/"native/macos/AURUMIV",env=env)
                mac_status = mac.wait(timeout=140)
                if mac_status != 0:
                    print("Test milestones",sorted(codes.keys()))
                    raise AssertionError("Mac peer failed")
            assert ios.wait(timeout=100)==0, "simulator suite failed"
            assert codes.get("/confirmed")==b"yes" and codes.get("/done")==b"yes", "missing reciprocal delivery proof"
            assert codes.get("/transfer") and codes.get("/ack")
            assert all(codes.get("/"+k)==b"verified" for k in ("sourceMedia","targetMedia","window"))
            print("PASS: two-way UDP encrypted PCM and H264 trial, scoped media shelf and background batch")
            print("PASS: sealed handoff request and probe-only ACK over local test exchange")
            assert codes.get("/audio") and codes.get("/video")
            print("PASS: queued and round-trip AAC + MP4 hashes, audio samples and decoded video frames")
            print("PASS macOS +",device["name"],"simulator: matched relationship, two-way chat, encrypted receipts, file and GPS-stripped photo byte equality")
        finally:
            for proc in (mac,ios):
                if proc and proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=15)
            if ios and ios.returncode:
                for result in Path(tmp).glob("Derived/Logs/Test/*.xcresult"):
                    info = subprocess.run(["xcrun","xcresulttool","get","test-results","summary","--path",str(result)],
                                          capture_output=True,text=True,timeout=20)
                    if info.returncode == 0:
                        for failure in json.loads(info.stdout).get("testFailures",[]):
                            print("Failed:",failure.get("testName"),str(failure.get("failureText",""))[:300])
            for server in (mailbox,control):
                server.shutdown()
                server.server_close()
            subprocess.run(["xcrun","simctl","shutdown",device["udid"]],capture_output=True)


if __name__ == "__main__":
    main()
