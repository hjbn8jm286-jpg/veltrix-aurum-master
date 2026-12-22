"""Run the actual XCTest cases with Xcode or a pinned swift-corelibs-xctest checkout."""
import os
from pathlib import Path
import re
import subprocess as sp
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PACKAGE = ROOT / 'native/macos/AURUMIV'
PIN = '18494ea84411109c3bc124fe94d93ac2521b30d4'


def run(*args, **kwargs):
    sp.run(args, check=True, cwd=PACKAGE, **kwargs)


def run_suite(*args, **kwargs):
    # SwiftPM on Command Line Tools can exit 0 after linking without running XCTest.
    result = sp.run(args, cwd=PACKAGE, stdout=sp.PIPE, stderr=sp.STDOUT,
                    text=True, errors='replace', **kwargs)
    print(result.stdout, end='', flush=True)
    result.check_returncode()
    if not re.search(r'Executed [1-9]\d* tests?[, ]', result.stdout):
        raise SystemExit('No completed XCTest run was reported')


def main(group=None):
    env = dict(os.environ, AURUM_CONTINUUM_LOOPBACK='1')
    if 'AURUM_XCTEST_SOURCE' not in env and sp.run(
            ['xcrun', '--find', 'xctest'], capture_output=True).returncode == 0:
        run_suite('swift', 'test', '-j', '4', *(['--filter', group] if group else []), env=env)
        return
    source = Path(env.get('AURUM_XCTEST_SOURCE', ROOT / '.test-tools/xctest')).resolve()
    if not source.exists():
        source.parent.mkdir(exist_ok=True)
        run('git', 'clone', '--no-checkout', 'https://github.com/swiftlang/swift-corelibs-xctest.git', source)
        run('git', '-C', source, 'checkout', '--detach', PIN)
    if sp.check_output(['git', '-C', source, 'rev-parse', 'HEAD'], text=True).strip() != PIN:
        raise SystemExit('Unexpected corelibs-xctest revision')
    run('swift', 'build', '--package-path', source, '-j', '4', '-Xswiftc', '-DUSE_FOUNDATION_FRAMEWORK', '-Xswiftc', '-swift-version', '-Xswiftc', '5')
    run('swift', 'build', '--target', 'AURUMCore', '-j', '4')
    bd = (PACKAGE / '.build/debug').resolve()
    xc = (source / '.build/debug').resolve()
    core = ROOT / 'native/aurum-core'
    files = sorted((PACKAGE / 'Tests/AURUMIVTests').glob('*.swift'))
    cases = []
    for path in files:
        text = path.read_text()
        cls = re.findall(r'final class (\w+)\s*:\s*XCTestCase', text)
        if len(cls) != 1:
            raise SystemExit(f'Update XCTest discovery for {path}')
        if group and group != cls[0]:
            continue
        methods = re.findall(r'func (test\w+)\(\)([^\n{]*)', text)
        if not methods or len(methods) != len(re.findall(r'func test\w+\(', text)):
            raise SystemExit(f'Unrecognized tests in {path}')
        entries = []
        for name, sig in methods:
            call = f'{cls[0]}.{name}'
            if 'async' in sig:
                call = f'asyncTest({call})'
            entries.append(f'("{name}", {call})')
        cases.append('testCase([' + ', '.join(entries) + '])')
    if not cases:
        raise SystemExit('No matching XCTest cases')
    with tempfile.TemporaryDirectory() as tmp:
        main_file = Path(tmp) / 'main.swift'
        main_file.write_text('import XCTest\nimport AppKit\nlet _ = NSApplication.shared\nXCTMain([\n'
                             + ',\n'.join(cases) + '\n])\n')
        exe = Path(tmp) / 'AurumTests'
        run('swiftc','-F',bd,'-framework','LiveKitWebRTC','-Xlinker','-rpath','-Xlinker',bd, '-module-name', 'AURUMIVTests', '-swift-version', '5',
            '-target', 'arm64-apple-macosx13.0', '-whole-module-optimization',
            '-I', xc/'Modules', '-I', bd/'Modules', '-I', core/'include',
            *files, main_file, *(bd/'AURUMCore.build').glob('*.swift.o'),
            core/'target/release/libaurum_core.a', '-L', xc, '-lXCTest',
            '-Xlinker', '-rpath', '-Xlinker', xc, '-o', exe)
        run_suite(exe, env=env, timeout=900 if group == "ReliabilityTests" else 240)


if __name__ == '__main__':
    main(*sys.argv[1:])
