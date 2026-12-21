#!/usr/bin/env python3
"""Build a standalone Apple silicon Simulator Release, without modifying a working Xcode project."""
import argparse
import os
from pathlib import Path
import platform
import plistlib
import shutil
import subprocess
import tempfile
import zipfile

from simulator_inputs import staged_stamp, stage_swift

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=ROOT / '.local' / 'PhoneAssistant-Simulator.zip')
    args = parser.parse_args()
    if platform.system() != 'Darwin':
        parser.error('Xcode on a Mac is required')
    out = args.output.resolve()
    if out.suffix.lower() != '.zip':
        parser.error('Choose a .zip output')
    out.parent.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(prefix='pa-simulator-') as work:
        stage = Path(work)
        source = ROOT / 'apps' / 'ios'
        shutil.copy2(source / 'project.yml', stage)
        for group in ('PhoneAssistant', 'PhoneAssistantTests', 'PhoneAssistantUITests'):
            (stage / group).mkdir()
            stage_swift(source / group, stage / group)
        catalog = Path('PhoneAssistant') / 'Assets.xcassets'
        shutil.copytree(source / catalog, stage / catalog, ignore=shutil.ignore_patterns('.DS_Store'))
        stamp = staged_stamp(stage)
        subprocess.run(['xcodegen', 'generate'], cwd=stage, check=True)
        subprocess.run([
            'xcodebuild', 'build', '-project', 'PhoneAssistant.xcodeproj', '-scheme', 'PhoneAssistant',
            '-configuration', 'Release', '-destination', 'generic/platform=iOS Simulator',
            '-derivedDataPath', str(stage / 'out'), 'ONLY_ACTIVE_ARCH=NO', 'ARCHS=arm64',
            'CODE_SIGN_IDENTITY=-'
        ], cwd=stage, check=True)
        app = stage / 'out' / 'Build' / 'Products' / 'Release-iphonesimulator' / 'PhoneAssistant.app'
        info = plistlib.loads((app / 'Info.plist').read_bytes())
        if (info.get('CFBundleSupportedPlatforms') != ['iPhoneSimulator']
                or info.get('CFBundleIdentifier') != 'com.phoneassistant.mobile'
                or not info.get('NSLocationWhenInUseUsageDescription')
                or not info.get('NSLocationAlwaysAndWhenInUseUsageDescription')
                or not (app / 'PrivacyInfo.xcprivacy').is_file()
                or plistlib.loads((app / 'PrivacyInfo.xcprivacy').read_bytes()) !=
                   plistlib.loads((stage / 'PhoneAssistant/PrivacyInfo.xcprivacy').read_bytes())
                or not (app / 'Assets.car').is_file()
                or any(p.name in ('Loopback.json', 'LocalResearch.json', 'PaymentSync.json', 'Delivery.json',
                                  'LocalFeatures.json', 'LocalInference.json', 'panel-a.png', 'panel-b.png') or p.suffix == '.xctest'
                       for p in app.rglob('*'))):
            raise ValueError('Unexpected app contents')
        subprocess.run(['codesign', '--verify', '--strict', app], check=True)
        with tempfile.TemporaryDirectory(prefix='pa-zip-', dir=out.parent) as temp:
            bundle = Path(temp) / 'app.zip'
            subprocess.run(['ditto', '-c', '-k', '--keepParent', app, bundle], check=True)
            with zipfile.ZipFile(bundle, 'a') as z:
                z.comment = stamp
                if z.testzip() or not z.read('PhoneAssistant.app/PhoneAssistant').startswith(
                        b'\xcf\xfa\xed\xfe\x0c\x00\x00\x01'):
                    raise ValueError('Invalid arm64 archive')
            os.replace(bundle, out)
        print(f'Built iOS Simulator {info["CFBundleShortVersionString"]} at {out}')


if __name__ == '__main__':
    main()
