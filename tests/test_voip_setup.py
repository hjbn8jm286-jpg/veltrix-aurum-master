import contextlib
import datetime
import io
import json
import plistlib
import unittest
from pathlib import Path
from unittest.mock import patch

from scripts import check_voip_setup as checker
from scripts.voip_signing import PROBE_BUNDLE, push_environment


class VoIPTests(unittest.TestCase):
    bundle = 'com.example.app'

    def setUp(self):
        self.ent = {'application-identifier': 'TEAM.' + self.bundle, 'aps-environment': 'development'}
        self.profile = {'ApplicationIdentifierPrefix': ['TEAM'], 'Entitlements': self.ent,
                        'ExpirationDate': datetime.datetime(2099, 1, 1)}

    def test_explicit(self):
        self.assertEqual(push_environment(self.profile, self.bundle), 'development')

    def test_wildcard(self):
        self.ent['application-identifier'] = 'TEAM.*'
        self.assertIsNone(push_environment(self.profile, self.bundle))

    def test_missing_environment(self):
        del self.ent['aps-environment']
        self.assertIsNone(push_environment(self.profile, self.bundle))

    def test_probe(self):
        self.ent['application-identifier'] = 'TEAM.' + PROBE_BUNDLE
        self.assertIsNone(push_environment(self.profile, PROBE_BUNDLE))

    @patch('scripts.check_voip_setup.subprocess.run')
    def test_signature_formats(self, run):
        display = '[Dict]\n' + ''.join(
            f'\t[Key] {key}\n\t[Value]\n\t\t[String] {value}\n' for key, value in self.ent.items())
        for raw in (display.encode(), plistlib.dumps(self.ent)):
            run.return_value.stdout = raw
            self.assertEqual(checker.read_signature(Path('app')), self.ent)

    def test_compare_metadata(self):
        info = dict(CFBundleIdentifier=self.bundle, AurumVoIP=True, UIBackgroundModes=['voip'])
        push = dict(bundle=self.bundle, sandbox=True, certificate='hidden', key='hidden')
        signature = self.ent.copy()
        output = io.StringIO()

        def read(path):
            return plistlib.dumps(info) if path.name == 'Info.plist' else json.dumps({'push': push}).encode()

        def check():
            return checker.check(app=Path('app'), config=Path('config'))

        with contextlib.redirect_stdout(output), patch.object(Path, 'read_bytes', read), \
                patch.object(checker, 'read_profile', return_value=self.profile), \
                patch.object(checker, 'read_signature', return_value=signature), \
                patch('os.path.isfile', return_value=True), patch('os.access', return_value=True) as access:
            self.assertTrue(check())
            for obj, field, value in [(push, 'sandbox', False), (push, 'sandbox', 'true'),
                                      (signature, 'aps-environment', 'production'),
                                      (info, 'CFBundleIdentifier', 'com.example.other'),
                                      (info, 'AurumVoIP', False), (info, 'UIBackgroundModes', []),
                                      (self.profile, 'ExpirationDate', datetime.datetime(2000, 1, 1))]:
                with self.subTest(field=field), patch.dict(obj, {field: value}):
                    self.assertFalse(check())
            access.return_value = False
            self.assertFalse(check())
        self.assertNotIn('hidden', output.getvalue())
