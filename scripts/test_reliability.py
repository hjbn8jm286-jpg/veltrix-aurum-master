"""Run disposable Mac processes against an isolated relay with one interrupted upload."""
import os
from pathlib import Path
import secrets
import signal
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from aurum_iv.server import create_relay_server
from aurum_iv.server.engine import RelayError


def interrupt_packaged_app(app, folder, seed):
    # Reopen the very same queued vault in the actual offline Release bundle.
    executable = app.resolve() / 'Contents/MacOS/AURUM IV'
    root = folder / 'a'
    marker = root / 'modes/vita/.aurum_boot_marker.json'
    env = {k:v for k,v in os.environ.items() if not k.startswith('AURUM_')}
    env.update(AURUM_MODE="vita", AURUM_DATA_DIR=str(root), AURUM_PASSPHRASE=seed+"a",
               AURUM_ZERO_PYTHON="1", AURUM_RELAY_URL="", HOME=str(folder), CFFIXED_USER_HOME=str(folder))
    for attempt in range(2):
        marker.unlink(missing_ok=True)
        child = subprocess.Popen([executable], cwd=root, env=env)
        try:
            for _ in range(150):
                if marker.is_file():
                    break
                if child.poll() is not None:
                    raise RuntimeError("early app exit")
                time.sleep(.1)
            else:
                raise RuntimeError("missing boot marker")
            time.sleep(2)
            assert child.poll() is None
        finally:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=10)
        assert child.returncode == -9
    print("PASS forced quit and relaunch of Mac bundle on queued vault", flush=True)


def main():
    with tempfile.TemporaryDirectory(prefix='aurum-reliability-') as tmp:
        folder = Path(tmp)
        server, engine = create_relay_server(folder/'relay', '127.0.0.1', 0)
        uploads = []
        put = engine.native_upload_attachment

        def interrupt(*args):
            uploads.append(args[3])
            if len(uploads) == 8:
                raise RelayError(503, "INTERRUPTED", "interrupt eighth part")
            return put(*args)

        engine.native_upload_attachment = interrupt
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        env = dict(os.environ, AURUM_STRESS=str(folder), AURUM_STRESS_SEED=secrets.token_hex(16),
                   AURUM_TEST_RELAY='http://127.0.0.1:%d' % server.server_address[1])
        try:
            # Recent SwiftPM no longer includes the terminating signal in test output.
            # Run the disposable crash fixture directly so we can check the actual signal.
            package = ROOT / "native/macos/AURUMIV"
            locate = subprocess.run(["xcrun","--find","xctest"],capture_output=True,text=True)
            direct = locate.returncode == 0 and "AURUM_XCTEST_SOURCE" not in env
            if direct:
                subprocess.run(["swift","build","--build-tests","-j","4"],cwd=package,check=True)
                output = Path(subprocess.check_output(["swift","build","--show-bin-path"],cwd=package,text=True).strip())
                tests = list(output.glob("AURUMIV*Tests.xctest"))
                if len(tests) != 1:
                    raise RuntimeError("Expected one XCTest bundle")
            for phase in ('crash', 'resume'):
                cmd = [sys.executable, str(ROOT/'scripts/mac_tests.py'), 'ReliabilityTests']
                if phase == 'crash' and direct:
                    cmd = [locate.stdout.strip(), "-XCTest", "AURUMIVTests.ReliabilityTests/testRecoveryAndLoad", str(tests[0])]
                result = subprocess.run(cmd, cwd=package, env=dict(env,AURUM_PHASE=phase), capture_output=True,text=True)
                log = result.stdout + result.stderr
                if phase == 'crash':
                    killed = result.returncode == -signal.SIGKILL if direct else result.returncode != 0 and 'SIGKILL' in log
                    if not killed or not (folder/'queued').exists() or "error:" in log:
                        raise RuntimeError(log[-2500:])
                    print('PASS forced termination after durable enqueue', flush=True)
                    if len(sys.argv) > 1:
                        interrupt_packaged_app(Path(sys.argv[1]),folder,env["AURUM_STRESS_SEED"])
                else:
                    print(log, flush=True)
                    result.check_returncode()
            assert len(uploads) == 27 and len(set(uploads)) == 26 and uploads[7] == uploads[8], uploads
            print('PASS 25 parts + manifest, only interrupted part repeated')
        finally:
            server.shutdown()
            server.server_close()
            worker.join(3)


if __name__ == '__main__':
    main()
