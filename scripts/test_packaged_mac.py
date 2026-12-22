"""Start an isolated copy of the actual app twice and verify its local state persists."""
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time
import aurum_release as release


def smoke(app):
    release.verify()
    release.audit(app)
    executable = app / 'Contents/MacOS/AURUM IV'
    with tempfile.TemporaryDirectory(prefix='aurum-mac-') as tmp:
        root = Path(tmp).resolve()
        vault = root / 'modes/vita'
        marker = vault / '.aurum_boot_marker.json'
        state = vault / 'aurum_rust_state.enc'
        env = {k: v for k, v in os.environ.items() if not k.startswith('AURUM_')}
        env.update(AURUM_MODE='vita', AURUM_DATA_DIR=str(root), AURUM_ZERO_PYTHON='1',
                   AURUM_PASSPHRASE=secrets.token_urlsafe(32), AURUM_DISPLAY_NAME='Local test',
                   AURUM_RELAY_URL='', CFFIXED_USER_HOME=tmp, HOME=tmp)
        bridge = app / 'Contents/Resources/OperaHost/prisma-opera-bridge'
        for action in ('create', 'verify'):
            subprocess.run([bridge, action, root / 'disposable', 'local-fixture-only'],
                           check=True, cwd=root, env=env, timeout=30, stdout=subprocess.DEVNULL)
        print('OPERA helper: temporary test container created and verified')
        for attempt in (1, 2):
            if attempt == 2:
                env.pop('AURUM_ZERO_PYTHON')
            marker.unlink(missing_ok=True)
            proc = subprocess.Popen([executable], cwd=root, env=env)
            try:
                for _ in range(150):
                    if proc.poll() is not None:
                        raise RuntimeError(f'Unexpected app exit {proc.returncode}')
                    if marker.exists() and state.is_file() and state.stat().st_size:
                        break
                    time.sleep(.1)
                else:
                    raise RuntimeError('No app boot marker and vault within 15 seconds')
                data = json.loads(marker.read_text())
                if data['zero_python'] != 'true':
                    raise RuntimeError('Rust-only vault selected Python IPC')
                if data['product_mode'] != 'vita' or Path(data['data_dir']).resolve() != vault:
                    raise RuntimeError('Incorrect data directory or mode')
                time.sleep(2)
                if proc.poll() is not None:
                    raise RuntimeError('App did not remain running')
                print(f'Mac launch {attempt}: isolated VITA, boot marker and nonempty state OK')
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait()


if __name__ == '__main__':
    smoke(Path(sys.argv[1]).resolve())
