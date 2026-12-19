#!/usr/bin/env python3
"""Explicit local-only test with a running, trusted offline Ollama on the test host.

Does not pull models or modify an installation. Uses an isolated Go service,
a temporary simulator bundle and fixed artificial inputs. No account required.
"""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import tempfile

loop = runpy.run_path(str(Path(__file__).with_name('check-ios-loopback.py')))
IOS = loop['IOS']


def model_name(value):
    if (not re.fullmatch(r'[A-Za-z0-9][a-zA-Z0-9._:/-]{0,99}', value) or '..' in value
            or 'cloud' in value.lower() or value.lower().startswith(('sk-', 'ollama/'))):
        raise argparse.ArgumentTypeError('Use a local model name without the ollama/ prefix')
    return value


def result_lines(log):
    cases = re.findall(r"^Test Case '-\[PhoneAssistantTests\.LocalInferenceTests (\w+)\]' passed ",
                       log, re.MULTILINE)
    fields = [
        r'count firstMs=(\d+) completeMs=(\d+) status=succeeded route=none',
        r'book firstMs=(\d+) completeMs=(\d+) status=succeeded route=reranked',
        r'afterText stopMs=(\d+) status=cancelled',
    ]
    lines = [s for s in log.splitlines() if s.startswith('iOS inference ')]
    if (cases != ['testLocalModelImageRecallAndStop'] or log.splitlines().count('** TEST SUCCEEDED **') != 1
            or len(lines) != len(fields)):
        raise ValueError('Missing local model checks')
    for pattern,line in zip(fields,lines,strict=True):
        match = re.fullmatch('iOS inference '+pattern, line)
        if not match or not 0 < int(match[1]) <= int(match.groups()[-1]) < 150000:
            raise ValueError('Invalid local timing')
    return lines


def run_probe(fixture, device):
    device = loop['first_iphone'](device)
    with tempfile.TemporaryDirectory(prefix='inference-probe-') as work:
        temp = Path(work)
        for group in ('PhoneAssistant', 'PhoneAssistantTests', 'PhoneAssistantUITests'):
            (temp/group).mkdir()
            for src in (IOS/group).glob('*.swift'):
                shutil.copy2(src,temp/group)
        shutil.copytree(IOS/'PhoneAssistant/Assets.xcassets',temp/'PhoneAssistant/Assets.xcassets')
        shutil.copy2(IOS/'project.yml',temp)
        app = loop['isolated_bundle'](temp,'inference')
        tests = temp/'PhoneAssistantTests'
        shutil.copy2(IOS/'PhoneAssistantIntegrationTests/LocalInferenceTests.swift',tests)
        (tests/'LocalInference.json').write_text(json.dumps(fixture),encoding='utf8')
        subprocess.run(['xcodegen','generate'],cwd=temp,check=True,stdout=subprocess.DEVNULL)
        try:
            proc = subprocess.run([
                'xcodebuild','test','-project','PhoneAssistant.xcodeproj','-scheme','PhoneAssistant',
                '-destination','platform=iOS Simulator,id='+device,'-derivedDataPath',str(temp/'build'),
                '-parallel-testing-enabled','NO','-only-testing:PhoneAssistantTests/LocalInferenceTests',
                'CODE_SIGNING_ALLOWED=NO'
            ],cwd=temp,timeout=540,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,errors='replace')
            if proc.returncode:
                for line in proc.stdout.splitlines():
                    if 'LocalInferenceTests.swift:' in line and 'error:' in line or line.startswith('iOS inference '):
                        print(line[:320],flush=True)
                raise RuntimeError('Failed simulator inference checks')
            for line in result_lines(proc.stdout):
                print(line,flush=True)
        finally:
            subprocess.run(['xcrun','simctl','uninstall',device,app],check=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, required=True)
    parser.add_argument('--vision', type=model_name, required=True)
    parser.add_argument('--embedding', type=model_name, required=True)
    parser.add_argument('--device', default=os.environ.get('PA_IOS_SIMULATOR'))
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='inference-host-') as work:
        with loop['companion'](args.binary.resolve(strict=True), Path(work), name='inference',
                               inference=(args.vision,args.embedding)) as pairing:
            run_probe(dict(**pairing, vision='ollama/'+args.vision, embedding='ollama/'+args.embedding), args.device)


if __name__=='__main__':
    main()
