#!/usr/bin/env python3
"""Time the shipping JPEG path in a temporary iOS Simulator XCTest host.

No model server or user library is involved. The sampled process includes
the test harness. Simulator footprints cannot establish real-device limits.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import runpy
import shutil
import statistics
import subprocess
import tempfile

from simulator_inputs import staged_stamp

LOOP = runpy.run_path(str(Path(__file__).with_name('check-ios-loopback.py')))
IOS = LOOP['IOS']
ROUNDS = 31  # First pair is shown separately.


def summarize(rows, settled):
    expected = [(mp, i) for i in range(ROUNDS) for mp in ([12,48] if i % 2 == 0 else [48,12])]
    if (not isinstance(rows, list) or len(rows) != len(expected)
            or type(settled) is not int or settled < 1):
        raise ValueError('incomplete photo measurements')
    for (mp, i), row in zip(expected, rows):
        if (not isinstance(row, dict) or set(row) != {'mp','iteration','fileBytes','jpegBytes','width','height',
                'preparationUs','before','withInput','sampledMax','after','readings'}
                or any(type(v) is not int or v < 0 for v in row.values())
                or (row['mp'],row['iteration']) != (mp,i)
                or (row['width'],row['height']) != ((1440,1080) if mp==12 else (1080,1440))
                or not 0 < row['fileBytes'] <= 20_000_000 or not 0 < row['jpegBytes'] <= 768*1024
                or not 0 < row['preparationUs'] or row['readings'] < 4
                or min(row['before'],row['withInput'],row['after']) <= 0
                or max(row['before'],row['withInput'],row['after']) > row['sampledMax']):
            raise ValueError('bad load observation')
    result = {'before':rows[0]['before'], 'settled':settled, 'sampledMax':max(r['sampledMax'] for r in rows)}
    for mp in (12,48):
        initial, *others = [r for r in rows if r['mp']==mp]
        if any(row['fileBytes'] != initial['fileBytes'] for row in others):
            raise ValueError('different input within run')
        samples = sorted(r['preparationUs'] for r in others)
        result[str(mp)] = dict(n=len(samples), firstMs=initial['preparationUs']/1000,
                               p50Ms=statistics.median(samples)/1000, p95Ms=samples[(len(samples)*95-1)//100]/1000,
                               maxMs=max(samples)/1000, fileBytes=initial['fileBytes'],
                               maxJpeg=max(r['jpegBytes'] for r in [initial,*others]),
                               maxIncrease=max(r['sampledMax']-r['before'] for r in [initial,*others]))
    return result


def capture(cmd, folder):
    proc = subprocess.run(cmd, cwd=folder, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          text=True, errors='replace', timeout=540)
    if proc.returncode:
        for line in proc.stdout.splitlines():
            if 'error:' in line or 'failed (' in line or 'fatal error' in line.lower():
                print(line[:280])
        raise RuntimeError('Photo preparation checks failed')
    return proc.stdout


def parse(log):
    rows = [json.loads(line[14:]) for line in log.splitlines() if line.startswith('PA_PHOTO_LOAD ')]
    settled = re.findall(r'^PA_PHOTO_SETTLED (\d+)$',log,re.M)
    cases = re.findall(r"^Test Case '-\[PhoneAssistantTests\.PhotoLoadTests testFullResolutionInputs\]' passed ",log,re.M)
    if len(settled)!=1 or len(cases)!=1 or log.splitlines().count('** TEST EXECUTE SUCCEEDED **') != 1:
        raise ValueError('expected a completed XCTest run')
    return dict(rows=rows, settled=int(settled[0]), summary=summarize(rows,int(settled[0])))


def measure(device, repeats):
    target = LOOP['first_iphone'](device)
    with tempfile.TemporaryDirectory(prefix='photo-load-') as work:
        root = Path(work)
        stage = root/'app'
        stage.mkdir()
        shutil.copy2(IOS/'project.yml', stage)
        host = stage/'PhoneAssistant'
        host.mkdir()
        for src in (IOS/'PhoneAssistant').glob('*.swift'):
            shutil.copy2(src, host)
        shutil.copytree(IOS/'PhoneAssistant/Assets.xcassets',host/'Assets.xcassets',
                        ignore=shutil.ignore_patterns('.DS_Store'))
        stamp = staged_stamp(stage)
        bundle = LOOP['isolated_bundle'](stage,'photoload')
        tests = stage/'PhoneAssistantTests'
        tests.mkdir()
        ui = stage/'PhoneAssistantUITests'
        ui.mkdir()
        (ui/'Empty.swift').write_text('import XCTest\n')
        src = IOS/'PhoneAssistantIntegrationTests'
        shutil.copy2(src/'PhotoLoadTests.swift',tests)
        # Generate synthetic JPEGs outside the measured process.
        subprocess.run(['xcrun','swiftc','-O','-parse-as-library',src/'PhotoLoadFixture.swift',
                        '-o',root/'generate'],cwd=root,check=True)
        subprocess.run([root/'generate',tests],cwd=root,check=True)
        inputs = {}
        for mp in ('12','48'):
            data = (tests/f'photo-{mp}.jpg').read_bytes()
            if not 0 < len(data) <= 20_000_000:
                raise ValueError(f'{mp} MP fixture exceeds the normal input limit')
            inputs[mp] = dict(size=len(data),sha256=hashlib.sha256(data).hexdigest())
        subprocess.run(['xcodegen','generate'],cwd=stage,check=True)
        args = ['-project','PhoneAssistant.xcodeproj','-scheme','PhoneAssistant','-configuration','Release',
                '-destination','platform=iOS Simulator,id='+target,'-derivedDataPath',str(root/'out'),
                '-enableCodeCoverage','NO','-parallel-testing-enabled','NO',
                '-only-testing:PhoneAssistantTests/PhotoLoadTests','ENABLE_TESTABILITY=YES','CODE_SIGNING_ALLOWED=NO']
        results = []
        try:
            capture(['xcodebuild','build-for-testing',*args],stage)
            for _ in range(repeats):
                result = parse(capture(['xcodebuild','test-without-building',*args],stage))
                if any(result['summary'][mp]['fileBytes'] != entry['size'] for mp,entry in inputs.items()):
                    raise ValueError('different inputs in simulator')
                results.append(result)
                print(json.dumps(result['summary']),flush=True)
        finally:
            subprocess.run(['xcrun','simctl','uninstall',target,bundle],check=False)
    return dict(schema=1, platform='iOS Simulator', build='Release with testability',
                sourceStamp=stamp.decode('ascii'), fixtures=inputs, rounds=results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device',required=True,help='Explicit iPhone simulator UDID')
    parser.add_argument('--rounds',type=int,default=3,choices=range(1,6))
    parser.add_argument('--report',type=Path,required=True)
    args = parser.parse_args()
    if args.report.suffix != '.json' or args.report.exists():
        parser.error('Choose an unused JSON file')
    results = measure(args.device,args.rounds)
    with args.report.open('x',encoding='utf8') as dest:
        json.dump(results,dest,allow_nan=False,indent=2)
        dest.write('\n')


if __name__ == '__main__':
    main()
