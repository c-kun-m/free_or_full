#!/usr/bin/env python3
"""Exercise the real Photos picker and one-question consent on a newly created simulator."""
import argparse
import contextlib
import json
from pathlib import Path
import re
import runpy
import shutil
import sqlite3
import subprocess
import tempfile
import uuid

from local_model_fixture import SimulatorModels, local_bridge

loop = runpy.run_path(str(Path(__file__).with_name('check-ios-loopback.py')))
IOS = loop['IOS']


def simctl(*args):
    return subprocess.check_output(['xcrun', 'simctl', *args], text=True).strip()


def select_device_type(devices, compact=False):
    """Select a runtime and model, never the identifier of a user's device."""
    choices = [(runtime, phone['deviceTypeIdentifier']) for runtime, items in devices.items()
               if re.fullmatch(r'.*\.iOS-\d+(?:-\d+)*', runtime)
               and int(runtime.split('.iOS-')[1].split('-')[0]) >= 18
               for phone in items if phone.get('isAvailable')
               and '.iPhone-' in phone.get('deviceTypeIdentifier', '')]
    if not choices:
        raise ValueError('Install an iPhone simulator running iOS 18 or later first')
    runtime, kind = max(choices, key=lambda item: (tuple(map(int,item[0].split('.iOS-')[1].split('-'))),
                                                   item[1].endswith('.iPhone-17')))
    if compact:
        kind = 'com.apple.CoreSimulator.SimDeviceType.iPhone-SE-3rd-generation'
    return runtime, kind


@contextlib.contextmanager
def disposable_iphone(compact=False, *, photo_folder=None):
    devices = json.loads(simctl('list', 'devices', 'available', '-j'))['devices']
    runtime, kind = select_device_type(devices, compact)
    name = 'PhoneAssistant-UI-' + uuid.uuid4().hex
    target = simctl('create', name, kind, runtime)
    if not re.fullmatch('[a-fA-F0-9-]{36}', target) or any(
            phone['udid'] == target for items in devices.values() for phone in items):
        raise ValueError('Expected a fresh simulator')
    try:
        if not any(p['name'] == name and p['udid'] == target and p.get('deviceTypeIdentifier') == kind for p in
                   json.loads(simctl('list', 'devices', '-j'))['devices'].get(runtime, [])):
            raise RuntimeError('Cannot verify the newly created simulator')
        subprocess.run(['xcrun','simctl','bootstatus',target,'-b'],check=True,timeout=180)
        if photo_folder is not None:
            # On a cold hosted simulator the picker may still be on the
            # Photos loading screen when the first XCTest opens the sheet.
            # Let Photos initialize while the UI test host is being built.
            # Only touch this newly created device, before issuing pairing codes.
            chart = loop['copy_chart']('panel-b.png', photo_folder)
            simctl('addmedia', target, str(chart))
            simctl('launch', target, 'com.apple.mobileslideshow', '-AppleLanguages', '(en)')
        yield target
    finally:
        if any(p['name'] == name and p['udid'] == target for p in
               json.loads(simctl('list', 'devices', '-j'))['devices'].get(runtime, [])):
            subprocess.run(['xcrun','simctl','shutdown',target],check=False)
            simctl('delete',target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, required=True)
    parser.add_argument('--compact', action='store_true', help='Use a fresh iPhone SE (3rd generation).')
    parser.add_argument('--result', type=Path, help='Optional new .xcresult path for synthetic UI attachments')
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    if args.result and (args.result.exists() or args.result.suffix != '.xcresult'):
        parser.error('Select an unused .xcresult path')
    inputs = IOS / 'PhoneAssistantIntegrationTests'
    models = SimulatorModels(simulate_cold_start=True)
    with (tempfile.TemporaryDirectory(prefix='photo-test-') as work, local_bridge(models.respond),
          disposable_iphone(args.compact, photo_folder=Path(work)) as device):
        temp = Path(work)
        for group in ('PhoneAssistant','PhoneAssistantTests','PhoneAssistantUITests'):
            (temp / group).mkdir()
            for src in (IOS / group).glob('*.swift'):
                shutil.copy2(src, temp / group)
        catalog = Path('PhoneAssistant/Assets.xcassets')
        shutil.copytree(IOS / catalog,temp / catalog)
        shutil.copy2(IOS / 'project.yml',temp)
        loop['isolated_bundle'](temp, 'localprobe')
        shutil.copy2(inputs / 'LocalProbeApp.swift', temp / 'PhoneAssistant/PhoneAssistantApp.swift')
        shutil.copy2(inputs / 'LocalFlowUITests.swift', temp / 'PhoneAssistantUITests')
        with loop['companion'](binary,temp,name='features',features=True) as pairing, \
                loop['companion'](binary,temp,name='consent',deepseek_consent=True) as consent:
            (temp / 'PhoneAssistant/LocalFeatures.json').write_text(json.dumps(dict(local=pairing, cloud=consent)))
            subprocess.run(['xcodegen','generate'],cwd=temp,check=True)
            cmd = ['xcodebuild','test','-project','PhoneAssistant.xcodeproj','-scheme','PhoneAssistant',
                   '-destination','platform=iOS Simulator,id='+device,'-derivedDataPath',str(temp / 'build'),
                   '-parallel-testing-enabled','NO','-enableCodeCoverage','NO',
                   '-only-testing:PhoneAssistantUITests/LocalFlowUITests',
                   'CODE_SIGNING_ALLOWED=NO']
            if args.result:
                cmd.extend(['-resultBundlePath',str(args.result.resolve())])
            # Native tests already collect coverage. On a hosted Mac the UI
            # case passed but xcodebuild was still serializing results at 480s.
            subprocess.run(cmd,cwd=temp,check=True,timeout=900)
            models.verified_counts()
            print('iOS local UI verified one answered photo, one interrupted before text, one ranking and consent reset')
        # Each companion holds its SQLite directory exclusively until it stops.
        db = temp / 'consent/go-live.sqlite'
        with contextlib.closing(sqlite3.connect(db.as_uri() + '?mode=ro', uri=True)) as con:
            paired, turns = con.execute('SELECT (SELECT COUNT(*) FROM devices), (SELECT COUNT(*) FROM records)').fetchone()
            if paired != 1 or turns:
                raise RuntimeError('Expected one paired device and no submissions on the consent host')
        print('iOS verified Flash opt-in and photo cancellation twice without creating a cloud turn')


if __name__ == '__main__':
    main()
