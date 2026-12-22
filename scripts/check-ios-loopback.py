#!/usr/bin/env python3
"""Run the real iOS transport against a disposable, loopback-only Go demo."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'apps' / 'ios'
CHARTS = {
    'panel-a.png': 'fbd7d455c7bb9d0f745fd50277b8857e900b70a4d9f65b5ab5db664022c32a30',
    'panel-b.png': '68614a7509e86580922981b42744402e72d8ca11c90aa153db3f860a9f4439fb',
}


def copy_chart(name, destination):
    expected = CHARTS[name]
    source = ROOT / 'backend/internal/harness/testdata/eval' / name
    data = source.read_bytes()
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError('Expected a fixed synthetic chart')
    path = destination / name
    with path.open('xb') as out:
        out.write(data)
    return path


def checked_features(log):
    cases = ['testLocalPhotoStopAndHybridMemory', 'testOnlyVisibleChartValuesAreCompared']
    passed = re.findall(r"^Test Case '-\[PhoneAssistantTests\.LocalFeatureTests (\w+)\]' passed ",
                        log, re.MULTILINE)
    if sorted(passed) != sorted(cases):
        raise ValueError('Missing or duplicate local feature checks')
    return cases


def first_iphone(requested=None):
    raw = subprocess.check_output(['xcrun', 'simctl', 'list', 'devices', 'available', '-j'])
    for runtime, items in json.loads(raw)['devices'].items():
        for device in items:
            if ('.iOS-' in runtime and device['isAvailable']
                    and device.get('deviceTypeIdentifier', '').split('.')[-1].startswith('iPhone-')
                    and (not requested or device['udid'] == requested)):
                return device['udid']
    raise RuntimeError('No matching iPhone simulator available')


def summarize_loopback(log):
    """Allowlist test names and measured values only. Never archive raw logs or pairings."""
    cases = ('testLibraryRestrictionSurvivesConfirmationAndQuota',
             'testOnlyReviewedPaymentSignalsReachThePairedBook',
             'testPinnedPairingDreamingRecallAndInterruption',
             'testVisibleTextTimingAndInterruptAfterFirstContent')
    passed = re.findall(r"^Test Case '-\[PhoneAssistantTests\.CompanionLoopbackTests (\w+)\]' passed ",
                        log, re.MULTILINE)
    lines = log.splitlines()
    if sorted(passed) != sorted(cases) or lines.count('** TEST SUCCEEDED **') != 1:
        raise ValueError('Loopback test run incomplete')
    timings = {}
    for key in ('accept', 'cancel', 'firstText', 'finalText'):
        prefix = 'iOS loopback ' + key + ' '
        samples = [line[len(prefix):] for line in lines if line.startswith(prefix)]
        pattern = r'n=100 P50=(\d{1,6}\.\d{3})ms P95=(\d{1,6}\.\d{3})ms max=(\d{1,6}\.\d{3})ms'
        if key.endswith('Text'):
            pattern += r' partial=([1-9]\d?|100)'
        row = re.fullmatch(pattern, samples[0]) if len(samples) == 1 else None
        if not row:
            raise ValueError('Missing or invalid timing for ' + key)
        p50, p95, maximum = map(float, row.groups()[:3])
        if not 0 < p50 <= p95 <= maximum:
            raise ValueError('Unordered timing for ' + key)
        timings[key] = dict(n=100, p50=p50, p95=p95, max=maximum)
        if key.endswith('Text'):
            timings[key]['partial'] = int(row[4])
    if any(timings['firstText'][k] > timings['finalText'][k] for k in ('p50', 'p95', 'max')) or (
            timings['firstText']['partial'] != timings['finalText']['partial']):
        raise ValueError('Inconsistent text samples')
    payment = dict(accepted=5, unreviewedOnHost=0, confirmed=2, totalFen=3750,
                   duplicateCandidates=2, refunds=1, replayedWithoutExtraWrites=True)
    stop = dict(stoppedAfterFirstText=10, reconnectChecked=10)
    for prefix, expected in (('payment ', payment), ('stoppedAfterFirstText=', stop)):
        rows = [line for line in lines if line.startswith('iOS loopback ' + prefix)]
        want = ' '.join(f'{k}={str(v).lower()}' for k, v in expected.items())
        if rows != ['iOS loopback ' + ('payment ' if expected is payment else '') + want]:
            raise ValueError('Incomplete payment or stop checks')
    return dict(schema=1, environment='ios-simulator-go-loopback', reply='offline-demo',
                passed=list(cases), timingMs=timings, syntheticPayment=payment, interruption=stop)


@contextlib.contextmanager
def companion(binary, temp, *, library=False, name=None, features=False, inference=None,
              deepseek_consent=False, rag_dir=None):
    # No live key is inherited by any test server. The library instance
    # exposes the price sheet but tests select only the built-in extractor.
    name = name or ('library' if library else 'demo')
    flags = ['--demo']
    if rag_dir and (not features or library or inference or deepseek_consent):
        raise ValueError('Offline index requires its own simulated feature host')
    if deepseek_consent:
        if library or features or inference or name != 'consent':
            raise ValueError('Cloud consent needs its own isolated host')
        flags = ['--deepseek-vision']
    if features:
        flags = ['--ollama-local', 'pa-eye:1', '--ollama-vision', 'pa-eye:1',
                 '--ollama-embedding', 'pa-rank:1']
        flags += ['--rag-dir', str(rag_dir.resolve(strict=True))] if rag_dir else ['--rag-ollama']
    if inference:
        vision, embedding = inference
        flags = ['--ollama-local', vision, '--ollama-vision', vision, '--ollama-embedding', embedding]
    if library:
        docs = temp / 'public'
        docs.mkdir()
        (docs / 'tea.md').write_text('红茶产地资料，只供离线研究', encoding='utf8')
        outside = temp / 'outside.txt'
        outside.write_text('红茶产地，禁止引用', encoding='utf8')
        (docs / 'alias.md').symlink_to(outside)
        (docs / 'indirect').symlink_to(temp, target_is_directory=True)
        flags = ['--deepseek', 'deepseek-flash', '--deepseek-daily-fen', '500',
                 '--deepseek-monthly-fen', '3000', '--research-dir', str(docs),
                 '--openai', 'gpt-5-nano-2025-08-07', '--gemini', 'gemini-3.1-flash-lite',
                 '--usd-models', 'openai/gpt-5-nano-2025-08-07,gemini/gemini-3.1-flash-lite',
                 '--usd-daily-cents', '50', '--usd-monthly-cents', '300']
    log = temp / (name + '.log')
    environment = {'PATH': os.defpath}
    if deepseek_consent:
        environment['ds-apikey'] = 'fixture-only'
    if os.name == 'nt':
        environment['SYSTEMROOT'] = os.environ['SYSTEMROOT']
        environment.update(TEMP=str(temp), TMP=str(temp))
    if library:
        environment.update(DEEPSEEK_API_KEY='fixture-only', OPENAI_API_KEY='fixture-only',
                           GEMINI_API_KEY='fixture-only')
    with log.open('wb') as stream:
        server = subprocess.Popen([str(binary), *flags, '--listen', '127.0.0.1:0',
                                   '--data', str(temp / name)], cwd=temp, stdout=stream,
                                  env=environment, creationflags=getattr(subprocess,'CREATE_NO_WINDOW',0))
        try:
            for _ in range(600 if rag_dir else 200):
                if server.poll() is not None:
                    raise RuntimeError('Local demo exited before pairing')
                banner = log.read_text(encoding='utf8',errors='replace')
                address = re.search(r'Address: (https://127\.0\.0\.1:\d+)\n', banner)
                if address and ('LIVE' if library or features or inference or deepseek_consent else 'OFFLINE DEMO') in banner:
                    yield dict(address=address[1],
                               fingerprint=re.search(r'SHA-256: ([0-9a-f]{64})', banner)[1],
                               code=re.search(r'minutes\): ([0-9a-f]{32})', banner)[1])
                    return
                time.sleep(0.05)
            raise RuntimeError('Timed out starting local demo')
        finally:
            server.terminate()
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()


def isolated_bundle(temp, prefix):
    # Disposable bundle ID and separate entry point. No fixture files or
    # preloaded payments are copied into a production build or a user's app.
    probe = f'com.phoneassistant.{prefix}.t' + uuid.uuid4().hex
    spec = temp / 'project.yml'
    config = spec.read_text(encoding='utf-8')
    if config.count('com.phoneassistant.mobile') != 1:
        raise ValueError('Unexpected simulator bundle configuration')
    spec.write_text(config.replace('com.phoneassistant.mobile', probe), encoding='utf-8')
    return probe


def payment_flow(temp, device, result, channel=False):
    kind = 'Channel' if channel else 'Payment'
    probe = isolated_bundle(temp, kind.lower() + 'probe')
    fixtures = IOS / 'PhoneAssistantIntegrationTests'
    shutil.copy2(fixtures / f'{kind}ProbeApp.swift', temp / 'PhoneAssistant' / 'PhoneAssistantApp.swift')
    shutil.copy2(fixtures / f'{kind}FlowUITests.swift', temp / 'PhoneAssistantUITests')
    subprocess.run(['xcodegen', 'generate'], cwd=temp, check=True)
    args = ['xcodebuild', 'test', '-project', 'PhoneAssistant.xcodeproj', '-scheme', 'PhoneAssistant',
            '-destination', f'platform=iOS Simulator,id={device}', '-derivedDataPath', str(temp/'build'),
            '-parallel-testing-enabled', 'NO', '-enableCodeCoverage', 'NO',
            f'-only-testing:PhoneAssistantUITests/{kind}FlowUITests',
            'CODE_SIGNING_ALLOWED=NO']
    if result:
        args.extend(['-resultBundlePath', str(result.resolve())])
    try:
        subprocess.run(args, cwd=temp, check=True, timeout=900)
    finally:
        subprocess.run(['xcrun', 'simctl', 'uninstall', device, probe], check=False)


def main():
    # check-ios.sh and CI use runpy from outside scripts/ to load the
    # simulator selector only. Staging is needed only in the executable.
    from simulator_inputs import stage_swift

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, default=ROOT / '.local' / 'assistant')
    parser.add_argument('--device', help='iPhone simulator UDID')
    parser.add_argument('--report', type=Path, help='Save checked loopback metrics in a new JSON file')
    parser.add_argument('--local-features', action='store_true',
                        help='Also verify local vision and ranking with an isolated fixture on unused 127.0.0.1:11434')
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--payment-flow', action='store_true', help='Run the isolated payment UI test without Go')
    modes.add_argument('--channel-flow', action='store_true', help='Run channel queries and in-report review without Go')
    parser.add_argument('--payment-result', type=Path, help='Save the payment test in a new .xcresult bundle')
    args = parser.parse_args()
    standalone = args.payment_flow or args.channel_flow
    if standalone and args.local_features:
        parser.error('Use --local-features only with the Go integration tests')
    if args.payment_result and (not standalone or args.payment_result.exists()
                                or args.payment_result.suffix != '.xcresult'):
        parser.error('Select an unused .xcresult path with --payment-flow or --channel-flow')
    if args.report and (standalone or args.report.exists() or args.report.suffix != '.json'):
        parser.error('Select an unused .json path for the Go loopback report')
    device = first_iphone(args.device or os.environ.get('PA_IOS_SIMULATOR'))
    with tempfile.TemporaryDirectory(prefix='phone-assistant-test-') as scratch:
        temp = Path(scratch)
        # The real project and the app target never receive the one-time fixture.
        for group in ['PhoneAssistant', 'PhoneAssistantTests', 'PhoneAssistantUITests']:
            (temp / group).mkdir()
            stage_swift(IOS / group, temp / group)
        catalog = Path('PhoneAssistant') / 'Assets.xcassets'
        shutil.copytree(IOS / catalog, temp / catalog)
        shutil.copy2(IOS / 'project.yml', temp)
        if standalone:
            payment_flow(temp, device, args.payment_result, args.channel_flow)
            return
        tests = temp / 'PhoneAssistantTests'
        probe = isolated_bundle(temp, 'loopback')
        shutil.copy2(IOS / 'PhoneAssistantIntegrationTests' / 'CompanionLoopbackTests.swift', tests)
        binary = args.binary.resolve(strict=True)
        # Independent pairings keep the timing cohort outside the policy and
        # interruption tests' request counters and the ledger initially empty.
        with contextlib.ExitStack() as stack:
            config = stack.enter_context(companion(binary, temp))
            local = stack.enter_context(companion(binary, temp, library=True))
            payment_host = stack.enter_context(companion(binary, temp, name='payment'))
            delivery_host = stack.enter_context(companion(binary, temp, name='delivery'))
            targets = ['-only-testing:PhoneAssistantTests/CompanionLoopbackTests']
            if args.local_features:
                from local_model_fixture import SimulatorModels, local_bridge
                models = SimulatorModels()
                stack.enter_context(local_bridge(models.respond))
                feature_host = stack.enter_context(companion(binary, temp, name='features', features=True))
                (tests / 'LocalFeatures.json').write_text(json.dumps(feature_host))
                shutil.copy2(IOS / 'PhoneAssistantIntegrationTests' / 'LocalFeatureTests.swift', tests)
                for chart in CHARTS:
                    copy_chart(chart, tests)
                targets.append('-only-testing:PhoneAssistantTests/LocalFeatureTests')
            (tests / 'Loopback.json').write_text(json.dumps(config))
            (tests / 'LocalResearch.json').write_text(json.dumps(local))
            (tests / 'PaymentSync.json').write_text(json.dumps(payment_host))
            (tests / 'Delivery.json').write_text(json.dumps(delivery_host))
            subprocess.run(['xcodegen', 'generate'], cwd=temp, check=True)
            try:
                run = subprocess.run([
                    'xcodebuild', 'test', '-project', 'PhoneAssistant.xcodeproj',
                    '-scheme', 'PhoneAssistant', '-destination', f'platform=iOS Simulator,id={device}',
                    '-derivedDataPath', str(temp / 'build'), '-parallel-testing-enabled', 'NO',
                    *targets,
                    'CODE_SIGNING_ALLOWED=NO'
                ], cwd=temp, timeout=480, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                    text=True, errors='replace')
                print(run.stdout, end='')
                run.check_returncode()
                if args.local_features:
                    feature_checks = checked_features(run.stdout)
                    verified = models.verified_counts()
                if args.report:
                    report = summarize_loopback(run.stdout)
                    if args.local_features:
                        report['passed'].extend(feature_checks)
                        report['syntheticLocalModels'] = verified
                    report['binarySha256'] = hashlib.sha256(binary.read_bytes()).hexdigest()
                    args.report.parent.mkdir(parents=True, exist_ok=True)
                    with args.report.open('x', encoding='utf-8') as out:
                        json.dump(report, out, indent=2)
                        out.write('\n')
            finally:
                subprocess.run(['xcrun', 'simctl', 'uninstall', device, probe], check=False)


if __name__ == '__main__':
    main()
