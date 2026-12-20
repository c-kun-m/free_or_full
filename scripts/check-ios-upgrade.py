#!/usr/bin/env python3
"""Exercise a real 0.7 to 0.8 update on a single newly created simulator.

Only accepts the published v07 simulator digest. The app data container is
never erased, prepared by a test host or edited between installations.
"""
import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import zipfile

HERE = Path(__file__).resolve().parent
RELEASE = runpy.run_path(str(HERE/'check-ios-release.py'))
PACK = runpy.run_path(str(HERE/'package-preview.py'))
UI = RELEASE['UI']
CASES = {
    'testSeedLegacyLedger': ['empty', 'seeded'],
    'testReadAndRetagLegacyLedger': ['preserved', 'unmarked', 'retagged', 'reopened']
}


def inspect(raw, *, legacy):
    if legacy:
        old = json.loads((HERE.parent/'docs/V07_MAC_RELEASE.json').read_bytes())['app']
        if old['version'] != '0.7.0' or hashlib.sha256(raw).hexdigest() != old['archiveSha256']:
            raise ValueError('The old package must match the published 0.7 simulator archive')
        version = old['version']
        stamp = old['sourceStamp'].encode('ascii')
    else:
        version = PACK['VERSION']
        stamp = RELEASE['staged_stamp_for_release']()
    PACK['check_sim'](raw, stamp, expected_version=version)
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        executable = hashlib.sha256(archive.read('PhoneAssistant.app/PhoneAssistant')).hexdigest()
    if legacy and executable != old['executableSha256']:
        raise ValueError('Old app executable does not match the published build')
    return dict(version=version, archiveSha256=hashlib.sha256(raw).hexdigest(),
                executableSha256=executable, sourceStamp=stamp.decode('ascii'))


def check_run(output, returncode, case):
    stages = re.findall(r'^Ledger upgrade ([a-z]+)$', output, re.M)
    succeeded = re.findall(r"^Test Case '-\[PhoneAssistantUITests\.UpgradeFlowUITests (\w+)\]' passed ",
                           output, re.M)
    if (returncode or case not in CASES or stages != CASES[case] or succeeded != [case]
            or output.splitlines().count('** TEST SUCCEEDED **') != 1):
        lines = re.findall(r'(UpgradeFlowUITests|VerifiedInput)\.swift:(\d+):', output)
        raise ValueError(f'Upgrade check failed at {case}, lines {lines}')
    return stages


def run(before, after, compact):
    # Verify before extracting, then install those same bytes. Both
    # installations must target the same disposable simulator and bundle.
    old, new = before.read_bytes(), after.read_bytes()
    previous = inspect(old, legacy=True)
    current = inspect(new, legacy=False)
    if current['executableSha256'] == previous['executableSha256']:
        raise ValueError('Expected different application binaries')
    stages = []
    with tempfile.TemporaryDirectory(prefix='pa-upgrade-') as work, UI['disposable_iphone'](compact) as device:
        temp = Path(work)
        RELEASE['prepare_runner'](temp, ('UpgradeFlowUITests.swift',))
        subprocess.run(['xcodegen', 'generate'], cwd=temp, check=True)
        for case, raw, info in zip(CASES, (old, new), (previous, current)):
            folder = temp/info['version']
            folder.mkdir()
            archive = folder/'release.zip'
            archive.write_bytes(raw)
            subprocess.run(['ditto', '-x', '-k', archive, folder], check=True)
            app = folder/'PhoneAssistant.app'
            subprocess.run(['codesign', '--verify', '--strict', app], check=True)
            UI['simctl']('install', device, str(app))
            RELEASE['executable'](device, info['executableSha256'])
            result = subprocess.run([
                'xcodebuild', 'test', '-project', 'PhoneAssistant.xcodeproj', '-scheme', 'PhoneAssistant',
                '-destination', 'platform=iOS Simulator,id=' + device, '-derivedDataPath', str(temp/'build'),
                '-parallel-testing-enabled', 'NO', '-enableCodeCoverage', 'NO',
                '-only-testing:PhoneAssistantUITests/UpgradeFlowUITests/' + case,
                'CODE_SIGNING_ALLOWED=NO'
            ], cwd=temp, timeout=480, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
            stages += check_run(result.stdout, result.returncode, case)
            RELEASE['executable'](device, info['executableSha256'])
    return dict(schema=1, platform='iOS Simulator', compact=compact, previous=previous, current=current, stages=stages)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--legacy', required=True, type=Path)
    parser.add_argument('--archive', required=True, type=Path)
    parser.add_argument('--report', required=True, type=Path)
    parser.add_argument('--compact', action='store_true', help='Use a fresh iPhone SE (3rd generation)')
    args = parser.parse_args()
    if args.report.exists() or args.report.suffix != '.json':
        parser.error('Choose a new .json output')
    result = run(args.legacy, args.archive, args.compact)
    with args.report.open('x', encoding='utf8') as f:
        json.dump(result, f, ensure_ascii=False, indent=2)
        f.write('\n')
    print('Verified upgrade:', ', '.join(result['stages']))


if __name__ == '__main__':
    main()
