#!/usr/bin/env python3
"""Upgrade a pinned 0.7, 0.9 or 0.10 archive on a single newly created simulator.

Only accepts recognized simulator digests. The app data container is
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
# A separate input and stage list keeps the historic 0.7 verification intact.
CHANNEL_CASES = {
    'testSeedChannelLedger': ['unpaired', 'marked'],
    'testReadChannelAndSaveMap': ['carried', 'pin', 'reopened']
}
FOOTPRINT_CASES = {
    'testSeedMapAndLedger': ['unpaired', 'marked', 'pin', 'reopened'],
    'testReadExistingMapAndLedger': ['carried', 'retained', 'reopened']
}
V010 = {
    'version': '0.10.0',
    'archiveSha256': '341e0a15e62e79c5b902aa7587092f7ecc1e07aa340f43ed6e0f72509526134f',
    'executableSha256': '35279ee034ba29a2e587b987354d82dbabf0ba4b9a3cbf2df62f6e4be975d228',
    'sourceStamp': 'phone-assistant-ios-inputs-v1:00c08410e01325cf8a27654d81dbb6a31114075936963263dce098321992cc91',
}
V09 = {
    'version': '0.9.0',
    'archiveSha256': '5a7fd2a89eaf9c4304cd3d7070adae469e0923bb00585373bf60bb70847bd8a3',
    'executableSha256': '7ee316ef7dd1c721d41f43775f6c8337d8b7957f17f5578a6f8af046f9847dd5',
    'sourceStamp': 'phone-assistant-ios-inputs-v1:ec83f95cac7eb517f1b613d8479e0edbee39fea22443f1ca05d2269328589db5',
}


def inspect(raw, *, legacy):
    if legacy:
        digest = hashlib.sha256(raw).hexdigest()
        if digest == V010['archiveSha256']:
            old = V010
        elif digest == V09['archiveSha256']:
            old = V09
        else:
            old = json.loads((HERE.parent/'docs/V07_MAC_RELEASE.json').read_bytes())['app']
            if old['version'] != '0.7.0' or digest != old['archiveSha256']:
                raise ValueError('The old package must match a known simulator archive')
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
    cases = CASES | CHANNEL_CASES | FOOTPRINT_CASES
    if (returncode or case not in cases or stages != cases[case] or succeeded != [case]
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
        cases = {'0.7.0': CASES, '0.9.0': CHANNEL_CASES, '0.10.0': FOOTPRINT_CASES}[previous['version']]
        for case, raw, info in zip(cases, (old, new), (previous, current)):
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
