#!/usr/bin/env python3
"""Pair, restart and interrupt the already packaged Release app on a new simulator."""

import argparse
import contextlib
import hashlib
import json
from pathlib import Path
import re
import runpy
import shutil
import subprocess
import tempfile
import zipfile

from local_model_fixture import local_bridge
from simulator_inputs import app_stamp, is_app_input

HERE = Path(__file__).resolve().parent
UI = runpy.run_path(str(HERE / 'check-ios-local-ui.py'))
LOOP = UI['loop']
IOS = LOOP['IOS']
BUNDLE = 'com.phoneassistant.mobile'
STEPS = ('launch', 'address', 'fingerprint', 'submit', 'paired', 'partial', 'restored', 'cancelled', 'terminal', 'answered')
FEATURE_STEPS = STEPS[:5] + ('model', 'facts', 'exercised', 'reopened')


def check_run(output, exit_code, features=False):
    required = FEATURE_STEPS if features else STEPS
    stages = re.findall(r'^Release check ([a-z]+)\s*$', output, re.M)
    passed = re.findall(r"^Test Case '-\[PhoneAssistantUITests\.ReleaseFlowUITests "
                        r"testPackagedAppPairsRestoresAndInterrupts\]' passed ", output, re.M)
    if exit_code or tuple(stages) != required or len(passed) != 1 or '** TEST SUCCEEDED **' not in output:
        # No XCTest action trace, screenshots, temporary address or code in the report.
        progress = [s for s in stages if s in required]
        lines = re.findall(r'(ReleaseFlowUITests|LocalFlowUITests|VerifiedInput)\.swift:(\d+):', output)
        categories = [key for key in ('keyboard focus', 'not hittable', 'timed out', 'multiple matching',
                                      'failed to synthesize', 'not equal to', 'failed to get matching snapshot',
                                      'unexpected restored draft', 'typed text must exactly match',
                                      'synthetic input changed before submission')
                      if key in output.lower()]
        raise ValueError(f"Release UI check failed after {progress}, check Swift lines {lines}, {categories}")
    return stages


def executable(device, digest):
    target = Path(UI['simctl']('get_app_container', device, BUNDLE, 'app'))
    if hashlib.sha256((target / 'PhoneAssistant').read_bytes()).hexdigest() != digest:
        raise ValueError("Installed app differs from the packaged Release")


def prepare_runner(temp, cases):
    # Build a runner whose declared target has a different ID. Only the
    # runner receives the short-lived fixture, never the installed app.
    for group in ('PhoneAssistant', 'PhoneAssistantTests', 'PhoneAssistantUITests'):
        (temp / group).mkdir()
    shutil.copy2(IOS / 'project.yml', temp)
    LOOP['isolated_bundle'](temp, 'releaserunner')
    (temp / 'PhoneAssistant/Stub.swift').write_text(
        'import SwiftUI\n@main struct Stub: App { var body: some Scene { WindowGroup { Text("Runner") } } }\n')
    shutil.copytree(IOS / 'PhoneAssistant/Assets.xcassets', temp / 'PhoneAssistant/Assets.xcassets')
    (temp / 'PhoneAssistantTests/Stub.swift').write_text('import XCTest\n')
    tests = temp / 'PhoneAssistantUITests'
    for name in cases:
        shutil.copy2(IOS / 'PhoneAssistantIntegrationTests' / name, tests)
    shutil.copy2(IOS / 'PhoneAssistantUITests/VerifiedInput.swift', tests)
    return tests


def run(archive, binary, features=False, compact=False, rag_dir=None):
    if rag_dir and not features:
        raise ValueError('Use --rag-dir only with --local-features')
    # Verify the app before installation, and again after the runner exits.
    pack = runpy.run_path(str(HERE / 'package-preview.py'))
    raw = archive.read_bytes()
    stamp = staged_stamp_for_release()
    pack['check_sim'](raw, stamp)
    with zipfile.ZipFile(archive) as z:
        digest = hashlib.sha256(z.read("PhoneAssistant.app/PhoneAssistant")).hexdigest()
    with tempfile.TemporaryDirectory(prefix='release-check-') as work, \
            UI['disposable_iphone'](compact, photo_folder=Path(work) if features else None) as device:
        temp = Path(work)
        subprocess.run(['ditto', '-x', '-k', archive, temp], check=True)
        app = temp / 'PhoneAssistant.app'
        subprocess.run(['codesign', '--verify', '--strict', app], check=True)
        UI['simctl']('install', device, str(app))
        executable(device, digest)
        tests = prepare_runner(temp, ('ReleaseFlowUITests.swift', 'LocalFlowUITests.swift'))
        fixture = tests / 'ReleaseFixture.json'
        fixture.write_text('{}', encoding='utf8')
        subprocess.run(['xcodegen', 'generate'], cwd=temp, check=True)
        common = ['-project', 'PhoneAssistant.xcodeproj', '-scheme', 'PhoneAssistant',
                  '-destination', 'platform=iOS Simulator,id=' + device, '-derivedDataPath', str(temp / 'build'),
                  '-parallel-testing-enabled', 'NO', '-enableCodeCoverage', 'NO',
                  '-only-testing:PhoneAssistantUITests/ReleaseFlowUITests', 'CODE_SIGNING_ALLOWED=NO']
        # No one-use code exists while the hosted runner compiles from cold.
        subprocess.run(['xcodebuild', 'build-for-testing', *common], cwd=temp, timeout=900, check=True)
        counts = None
        with contextlib.ExitStack() as stack:
            if features:
                models = UI['RecoveryModels'](offline_index=bool(rag_dir))
                stack.enter_context(local_bridge(models.respond))
            pairing = stack.enter_context(LOOP['companion'](binary, temp, features=features, rag_dir=rag_dir))
            try:
                fixture.write_text(json.dumps(dict(pairing, features=features, offlineIndex=bool(rag_dir))), encoding='utf8')
                result = subprocess.run(['xcodebuild', 'test', *common], cwd=temp, timeout=900,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors='replace')
                stages = check_run(result.stdout, result.returncode, features)
            finally:
                fixture.write_text('{}', encoding='utf8')
                if features:
                    print('Synthetic retrieval counters', json.dumps(models.counts()), flush=True)
        if features:
            counts = dict(models.verified_counts(), invalidEmbeddings=models.invalid_batches,
                          lexicalAnswers=models.lexical_answers)
        executable(device, digest)
    return dict(schema=1, platform="iOS Simulator", stages=stages, simulatedModels=counts,
                verifiedOfflineIndex=bool(rag_dir),
                archiveSha256=hashlib.sha256(raw).hexdigest(), executableSha256=digest,
                companionSha256=hashlib.sha256(binary.read_bytes()).hexdigest(),
                sourceStamp=stamp.decode("ascii"), compact=compact)


def staged_stamp_for_release():
    # Avoid scanning DerivedData or developer configs in the checkout.
    paths = [IOS / 'project.yml', *(IOS / 'PhoneAssistant').rglob('*')]
    return app_stamp({p.relative_to(IOS).as_posix(): p.read_bytes() for p in paths
                      if p.is_file() and p.name != '.DS_Store' and is_app_input(p.relative_to(IOS).as_posix())})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--archive', type=Path, required=True)
    parser.add_argument('--binary', type=Path, required=True)
    parser.add_argument('--report', type=Path)
    parser.add_argument('--compact', action='store_true', help='Use a fresh iPhone SE (3rd generation).')
    parser.add_argument('--local-features', action='store_true',
                        help='Use isolated simulated models and Photos on a new simulator. Needs a free port 11434.')
    parser.add_argument('--rag-dir', type=Path, help='Use an installed, verified CPU index instead of simulated vectors')
    args = parser.parse_args()
    if args.rag_dir and not args.local_features:
        parser.error('Use --rag-dir only with --local-features')
    if args.report and (args.report.exists() or args.report.suffix != '.json'):
        parser.error('Select an unused JSON path')
    report = run(args.archive.resolve(strict=True), args.binary.resolve(strict=True), args.local_features, args.compact,
                 args.rag_dir.resolve(strict=True) if args.rag_dir else None)
    if args.report:
        with args.report.open('x', encoding='utf-8') as stream:
            json.dump(report, stream, indent=2)
            stream.write('\n')
    print("Release verified", *report['stages'])


if __name__ == '__main__':
    main()
