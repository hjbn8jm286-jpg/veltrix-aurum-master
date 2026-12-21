"""Negative packaging checks using temporary files only."""
import json
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

from scripts import aurum_release as release


class ReleaseInputs(unittest.TestCase):
    def test_version(self):
        release.verify()
        self.assertEqual(release.VERSION, f"{release.SHORT}-{release.CODE_NAME.lower()}")

    def test_manifest_drift(self):
        data = json.loads((release.ROOT / release.MANIFEST).read_text())
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'manifest.json'
            for key in ('version', 'summary'):
                path.write_text(json.dumps({**data, key: 'old version'}))
                with patch.object(release, 'MANIFEST', path), self.assertRaises(ValueError):
                    release.verify()

    def test_app_rejects_stray_files_and_different_helpers(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp)
            res = app / 'Contents/Resources'
            root = res / 'AURUM-IV'
            release.stage(root)
            info = dict(CFBundleShortVersionString=release.SHORT, CFBundleVersion=release.BUILD_NUMBER)
            (app / 'Contents/Info.plist').write_bytes(plistlib.dumps(info))
            bridge = res / 'OperaHost/prisma-opera-bridge'
            for f in (root/'native/bin/aurum-crypto-core', root/'native/bin/prisma-opera-bridge', bridge):
                f.parent.mkdir(exist_ok=True, parents=True)
                f.write_bytes(b'fixture')
                f.chmod(0o700)
            release.audit(app)
            db = res / 'example.sqlite3'
            db.touch()
            with self.assertRaisesRegex(ValueError, 'Unexpected build artifact'):
                release.audit(app)
            db.unlink()
            bridge.write_bytes(b'different')
            with self.assertRaisesRegex(ValueError, 'copies differ'):
                release.audit(app)
