"""Assemble the static Apple slices without running an iOS app linker."""
import plistlib
import shutil
import subprocess
import tempfile
from pathlib import Path

NATIVE = Path(__file__).resolve().parents[1] / 'native'
CORE = NATIVE / 'aurum-core'
OUTPUT = NATIVE / 'xcframework' / 'AurumCoreFFI.xcframework'
SLICES = {'macos-arm64': '', 'ios-arm64': 'aarch64-apple-ios',
          'ios-arm64-simulator': 'aarch64-apple-ios-sim'}


def assemble():
    OUTPUT.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUTPUT.parent) as tmp:
        bundle = Path(tmp) / OUTPUT.name
        libs = []
        for name, target in SLICES.items():
            archive = CORE / 'target' / target / 'release/libaurum_core.a'
            subprocess.run(['lipo', str(archive), '-verify_arch', 'arm64'], check=True)
            folder = bundle / name
            shutil.copytree(CORE / 'include', folder / 'Headers')
            shutil.copyfile(archive, folder / archive.name)
            entry = dict(LibraryIdentifier=name, LibraryPath=archive.name,
                         BinaryPath=archive.name, HeadersPath='Headers',
                         SupportedArchitectures=['arm64'], SupportedPlatform=name.split('-')[0])
            if name.endswith('simulator'):
                entry['SupportedPlatformVariant'] = 'simulator'
            libs.append(entry)
        info = dict(AvailableLibraries=libs, CFBundlePackageType='XFWK', XCFrameworkFormatVersion='1.0')
        (bundle / 'Info.plist').write_bytes(plistlib.dumps(info))
        old = Path(tmp) / 'previous'
        if OUTPUT.exists():
            OUTPUT.rename(old)
        try:
            bundle.rename(OUTPUT)
        except OSError:
            if old.exists():
                old.rename(OUTPUT)
            raise


if __name__ == '__main__':
    assemble()
