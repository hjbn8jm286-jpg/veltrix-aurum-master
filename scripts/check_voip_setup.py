#!/usr/bin/env python3
"""Compare local VoIP metadata. No signing, credential loading or network requests."""
import argparse
import datetime as dt
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess


def read_signature(app):
    raw = subprocess.run(['/usr/bin/codesign', '-d', '--entitlements', '-', app],
                         capture_output=True, check=True).stdout
    if raw.startswith(b'[Dict]'):
        # Recent codesign displays DER entitlements as an indented dictionary.
        return dict(re.findall(
            r'^\t\[Key\] (application-identifier|aps-environment)\n'
            r'\t\[Value\]\n\t\t\[String\] ([^\n]+)$', raw.decode(), re.MULTILINE))
    return plistlib.loads(raw)


def read_profile(path):
    # Check CMS message integrity without a trust-chain lookup.
    return plistlib.loads(subprocess.run(
        ['/usr/bin/openssl', 'smime', '-verify', '-inform', 'DER', '-noverify', '-in', path],
        capture_output=True, check=True).stdout)


BUNDLE = re.compile(r'[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*')


def check(app=None, profile=None, config=None):
    bundles, environments, identifiers = set(), set(), set()
    failures = []

    def report(label, value, valid):
        print(f"{label}: {value if valid else 'missing or invalid'}")
        if not valid:
            failures.append(label)

    def metadata(source, bundle, env):
        valid = isinstance(bundle, str) and BUNDLE.fullmatch(bundle)
        report(source + ' bundle', bundle, valid)
        report(source + ' aps-environment', env, env in ('development', 'production'))
        if valid:
            bundles.add(bundle)
        environments.add(env)

    def inspect_profile(source, path):
        data = read_profile(path)
        ent = data['Entitlements']
        identifier = ent.get('application-identifier', '')
        identifiers.add(identifier)
        prefix, _, bundle = identifier.partition('.')
        metadata(source, bundle, ent.get('aps-environment'))
        report(source + ' prefix matches', True, bool(prefix) and prefix in data['ApplicationIdentifierPrefix'])
        expiry = data.get('ExpirationDate')
        if isinstance(expiry, dt.datetime):
            print(f"{source} expiry (UTC): {expiry.isoformat()}Z")
            if expiry <= dt.datetime.now(dt.timezone.utc).replace(tzinfo=None):
                failures.append(source + ' expired')
        else:
            failures.append(source + ' missing expiry')

    if app:
        info = plistlib.loads((app / 'Info.plist').read_bytes())
        bundle = info.get('CFBundleIdentifier')
        report('Info.plist bundle', bundle, isinstance(bundle, str) and BUNDLE.fullmatch(bundle))
        bundles.add(bundle)
        modes = info.get('UIBackgroundModes')
        for name, enabled in [('AurumVoIP', info.get('AurumVoIP') is True),
                              ('UIBackgroundModes includes voip', isinstance(modes, list) and 'voip' in modes)]:
            print(f'{name}: {enabled}')
            if not enabled:
                failures.append(name)
        inspect_profile('embedded profile', app / 'embedded.mobileprovision')
        ent = read_signature(app)
        identifier = ent.get('application-identifier', '')
        identifiers.add(identifier)
        metadata('signature', identifier.partition('.')[2], ent.get('aps-environment'))
    if profile:
        inspect_profile('profile', profile)
    if config:
        push = json.loads(config.read_bytes()).get('push')
        if not isinstance(push, dict):
            print('FAIL: missing or invalid push block')
            return False
        sandbox = push.get('sandbox')
        report('push sandbox', sandbox, isinstance(sandbox, bool))
        env = ('development' if sandbox else 'production') if isinstance(sandbox, bool) else None
        metadata('push', push.get('bundle'), env)
        for field in ('certificate', 'key'):
            path = push.get(field)
            readable = isinstance(path, str) and os.path.isfile(path) and os.access(path, os.R_OK)
            print(f'push {field} readable file: {readable}')
            if not readable:
                failures.append(field)
    for label, values in [('bundle', bundles), ('aps-environment', environments),
                          ('application-identifier', identifiers)]:
        if len(values) > 1:
            failures.append(label + ' mismatch')
    print('FAIL: ' + ', '.join(failures) if failures else 'PASS: supplied VoIP metadata is consistent')
    return not failures


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    for name in ('app', 'profile', 'config'):
        parser.add_argument('--' + name, type=Path)
    args = parser.parse_args()
    if not any(vars(args).values()):
        parser.error('provide --app, --profile or --config')
    try:
        return 0 if check(**vars(args)) else 1
    except Exception:
        # Never echo subprocess diagnostics, plist/JSON fragments or credential paths.
        print('FAIL: cannot read or decode required metadata')
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
