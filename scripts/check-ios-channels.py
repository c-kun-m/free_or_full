#!/usr/bin/env python3
"""Compare two versions of the on-device spending report with a synthetic disk ledger.

Run once with --reference-ios pointing at apps/ios from 7d509ef and once without
it on the same dedicated iPhone simulator. --compare needs Python only.
"""
import argparse
import hashlib
import json
import platform
from pathlib import Path
import re
import runpy
import shutil
from statistics import median
import subprocess
import tempfile

from simulator_inputs import staged_stamp

LOOP = runpy.run_path(str(Path(__file__).with_name('check-ios-loopback.py')))
IOS = LOOP['IOS']
FIXTURE = IOS/'PhoneAssistantIntegrationTests/ChannelLoadTests.swift'
REFERENCE = 'phone-assistant-ios-inputs-v1:2422f7fa01e966f5b315f3da3c4fefd1ba50972aa05efc63f39bca97d556c8d1'
NAMES = ('all', 'wechat', 'transport', 'empty')


def expected(name):
    """An independent per-entry computation, with April before March."""
    selected = {
        'all': lambda n: True,
        'wechat': lambda n: n % 5 < 2,
        'transport': lambda n: n % 5 < 2 and n % 2 == 1,
        'empty': lambda n: False,
    }[name]
    rows = [[i % 327 + 1 for i in month if selected(i)]
            for month in (range(5000, 10000), range(5000))]
    return [len(row) for row in rows], [sum(row) for row in rows]


def summarize(rows, reference):
    if not isinstance(rows, list) or [r['name'] for r in rows] != list(NAMES[:1] if reference else NAMES):
        raise ValueError('Wrong report sequence')
    result = {}
    for row in rows:
        name = row['name']
        if (set(row) != {'name', 'fen', 'counts', 'ns'}
                or (row['counts'], row['fen']) != expected(name)
                or not isinstance(row['ns'], list) or len(row['ns']) != 101
                or any(type(n) is not int or n <= 0 for n in row['ns'])
                or any(type(n) is not int for k in ('counts', 'fen') for n in row[k])):
            raise ValueError('Invalid measurement or incorrect amounts for '+name)
        cold, *warm = row['ns']
        warm.sort()
        result[name] = dict(n=len(warm), openMs=cold/1e6, p50Ms=median(warm)/1e6,
                            p95Ms=warm[94]/1e6, maxMs=warm[-1]/1e6)
    return result


def parse(log, reference):
    result = [json.loads(line.removeprefix('PA_LEDGER_RESULT ')) for line in log.splitlines()
              if line.startswith('PA_LEDGER_RESULT ')]
    disk = re.findall(r'^PA_LEDGER_DISK (\d+)$', log, re.M)
    if (len(disk) != 1 or int(disk[0]) < 1 or log.splitlines().count('** TEST EXECUTE SUCCEEDED **') != 1
            or len(re.findall(r"^Test Case '-\[PhoneAssistantTests\.ChannelLoadTests testTwoMonthsOnDisk\]' passed ", log, re.M)) != 1):
        raise ValueError('Missing or duplicate benchmark test')
    return dict(rows=result, mainDatabaseBytes=int(disk[0]), summary=summarize(result, reference))


def fixture_hash():
    return hashlib.sha256(FIXTURE.read_bytes().replace(b'\r\n', b'\n')).hexdigest()


def compare(before, after):
    medians = []
    for data, reference in ((before, True), (after, False)):
        if (data['reference'] is not reference or data['fixtureSha256'] != fixture_hash()
                or (data['sourceStamp'] == REFERENCE) != reference or len(data['rounds']) != 3
                or not re.fullmatch(r'phone-assistant-ios-inputs-v1:[0-9a-f]{64}', data['sourceStamp'])
                or data['configuration'] != 'Release' or data['platform'] != 'iOS Simulator'):
            raise ValueError('Mismatched benchmark provenance')
        groups = []
        for run in data['rounds']:
            recomputed = summarize(run['rows'], reference)
            if (run['summary'] != recomputed or type(run['mainDatabaseBytes']) is not int
                    or run['mainDatabaseBytes'] <= 0):
                raise ValueError('Inconsistent score')
            groups.append(recomputed)
        medians.append({k: median(g[k]['p95Ms'] for g in groups) for k in groups[0]})
    if before['environment'] != after['environment']:
        raise ValueError('Different simulator or toolchain')
    a, b = medians
    return dict(referenceP95Ms=a['all'], medianP95Ms=b, change=b['all']/a['all']-1,
                within10Percent=b['all'] <= 1.10*a['all'],
                channelsBelow20Ms=all(b[k] < 20 for k in NAMES[1:]))


def capture(args, folder):
    p = subprocess.run(['xcodebuild', *args], cwd=folder, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, errors='replace', timeout=600)
    if p.returncode:
        for line in p.stdout.splitlines():
            if 'error:' in line or 'failed (' in line or 'fatal error' in line.lower():
                print(line[:300])
        raise RuntimeError('Spending report measurements failed')
    return p.stdout


def environment(target):
    sims = json.loads(subprocess.check_output(['xcrun', 'simctl', 'list', 'devices', 'available', '-j']))
    runtime, model = next((rt, d['deviceTypeIdentifier']) for rt, devices in sims['devices'].items()
                          for d in devices if d['udid'] == target)
    return dict(macOS=platform.mac_ver()[0], architecture=platform.machine(), runtime=runtime, model=model,
                xcode=subprocess.check_output(['xcodebuild', '-version'], text=True).strip(),
                simulatorID=hashlib.sha256(target.encode()).hexdigest()[:16])


def measure(device, reference_ios):
    target = LOOP['first_iphone'](device)
    env = environment(target)
    reference = reference_ios is not None
    source = reference_ios or IOS
    with tempfile.TemporaryDirectory(prefix='pa-ledger-') as work:
        root = Path(work)
        stage = root/'app'
        stage.mkdir()
        shutil.copy2(source/'project.yml', stage)
        host = stage/'PhoneAssistant'
        host.mkdir()
        for f in (source/'PhoneAssistant').glob('*.swift'):
            shutil.copy2(f, host)
        shutil.copytree(source/'PhoneAssistant/Assets.xcassets', host/'Assets.xcassets',
                        ignore=shutil.ignore_patterns('.DS_Store'))
        stamp = staged_stamp(stage).decode()
        if (stamp == REFERENCE) != reference:
            raise ValueError('Use apps/ios from 7d509ef as --reference-ios and the current app for the other run')
        bundle = LOOP['isolated_bundle'](stage, 'channels')
        tests = stage/'PhoneAssistantTests'
        tests.mkdir()
        shutil.copy2(FIXTURE, tests)
        ui = stage/'PhoneAssistantUITests'
        ui.mkdir()
        (ui/'Empty.swift').write_text('import XCTest\n', encoding='utf8')
        subprocess.run(['xcodegen','generate'],cwd=stage,check=True)
        args = ['-project','PhoneAssistant.xcodeproj','-scheme','PhoneAssistant','-configuration','Release',
                '-destination','platform=iOS Simulator,id='+target, '-derivedDataPath', str(root/'out'),
                '-enableCodeCoverage','NO','-parallel-testing-enabled','NO',
                '-only-testing:PhoneAssistantTests/ChannelLoadTests','ENABLE_TESTABILITY=YES','CODE_SIGNING_ALLOWED=NO']
        if reference:
            args.append('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) LEDGER_REFERENCE')
        rounds = []
        try:
            capture(['build-for-testing', *args], stage)
            for _ in range(3):
                result = parse(capture(['test-without-building', *args], stage), reference)
                print(json.dumps(result['summary']), flush=True)
                rounds.append(result)
        finally:
            subprocess.run(['xcrun','simctl','uninstall',target,bundle],check=False,capture_output=True)
    return dict(platform='iOS Simulator', configuration='Release', reference=reference, environment=env,
                sourceStamp=stamp, fixtureSha256=fixture_hash(), rounds=rounds)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', help='Dedicated test iPhone simulator UDID')
    parser.add_argument('--reference-ios', type=Path)
    parser.add_argument('--report', type=Path)
    parser.add_argument('--compare', nargs=2, type=Path, metavar=('BEFORE','AFTER'))
    args = parser.parse_args()
    if args.compare:
        if any((args.device, args.reference_ios, args.report)):
            parser.error('Use --compare on its own')
        result = compare(*(json.loads(p.read_bytes()) for p in args.compare))
        print(json.dumps(result, indent=2, allow_nan=False))
        if not result['within10Percent'] or not result['channelsBelow20Ms']:
            raise SystemExit(1)
        return
    if not args.device or not args.report or args.report.suffix != '.json' or args.report.exists():
        parser.error('Choose a dedicated --device and an unused .json --report')
    data = measure(args.device, args.reference_ios)
    with args.report.open('x', encoding='utf8') as f:
        json.dump(data, f, ensure_ascii=False, allow_nan=False, indent=2)
        f.write('\n')


if __name__ == '__main__':
    main()
