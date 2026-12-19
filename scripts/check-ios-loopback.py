#!/usr/bin/env python3
"""Run the real iOS transport against a disposable, loopback-only Go demo."""
import argparse
import contextlib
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


def first_iphone():
    raw = subprocess.check_output(['xcrun', 'simctl', 'list', 'devices', 'available', '-j'])
    for runtime, items in json.loads(raw)['devices'].items():
        for device in items:
            if '.iOS-' in runtime and device['isAvailable'] and device['name'].startswith('iPhone'):
                return device['udid']
    raise RuntimeError('No iPhone simulator available')


@contextlib.contextmanager
def companion(binary, temp, *, library=False):
    # No live key is inherited by either test server. The second instance
    # exposes the price sheet but tests select only the built-in extractor.
    name = 'library' if library else 'demo'
    flags = ['--demo']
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
    with log.open('wb') as stream:
        server = subprocess.Popen([str(binary), *flags, '--listen', '127.0.0.1:0',
                                   '--data', str(temp / name)], cwd=temp, stdout=stream,
                                  env={'PATH': os.defpath, 'DEEPSEEK_API_KEY': 'fixture-only',
                                       'OPENAI_API_KEY': 'fixture-only', 'GEMINI_API_KEY': 'fixture-only'})
        try:
            for _ in range(200):
                if server.poll() is not None:
                    raise RuntimeError('Local demo exited before pairing')
                banner = log.read_text()
                address = re.search(r'Address: (https://127\.0\.0\.1:\d+)\n', banner)
                if address and ('LIVE' if library else 'OFFLINE DEMO') in banner:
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


def payment_flow(temp, device, result):
    # Disposable bundle ID and separate entry point. No fixture files or
    # preloaded payments are copied into a production build or a user's app.
    probe = 'com.phoneassistant.paymentprobe.t' + uuid.uuid4().hex
    spec = temp / 'project.yml'
    config = spec.read_text(encoding='utf-8')
    if config.count('com.phoneassistant.mobile') != 1:
        raise ValueError('Unexpected simulator bundle configuration')
    spec.write_text(config.replace('com.phoneassistant.mobile', probe), encoding='utf-8')
    fixtures = IOS / 'PhoneAssistantIntegrationTests'
    shutil.copy2(fixtures / 'PaymentProbeApp.swift', temp / 'PhoneAssistant' / 'PhoneAssistantApp.swift')
    shutil.copy2(fixtures / 'PaymentFlowUITests.swift', temp / 'PhoneAssistantUITests')
    subprocess.run(['xcodegen', 'generate'], cwd=temp, check=True)
    args = ['xcodebuild', 'test', '-project', 'PhoneAssistant.xcodeproj', '-scheme', 'PhoneAssistant',
            '-destination', f'platform=iOS Simulator,id={device}', '-derivedDataPath', str(temp/'build'),
            '-parallel-testing-enabled', 'NO', '-only-testing:PhoneAssistantUITests/PaymentFlowUITests',
            'CODE_SIGNING_ALLOWED=NO']
    if result:
        args.extend(['-resultBundlePath', str(result.resolve())])
    try:
        subprocess.run(args, cwd=temp, check=True, timeout=480)
    finally:
        subprocess.run(['xcrun', 'simctl', 'uninstall', device, probe], check=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, default=ROOT / '.local' / 'assistant')
    parser.add_argument('--device', help='iPhone simulator UDID')
    parser.add_argument('--payment-flow', action='store_true', help='Run the isolated payment UI test without Go')
    parser.add_argument('--payment-result', type=Path, help='Save the payment test in a new .xcresult bundle')
    args = parser.parse_args()
    if args.payment_result and (not args.payment_flow or args.payment_result.exists()
                                or args.payment_result.suffix != '.xcresult'):
        parser.error('Select an unused .xcresult path with --payment-flow')
    device = args.device or first_iphone()
    if not re.fullmatch(r'[A-Fa-f0-9-]{36}', device):
        parser.error('Invalid simulator UDID')
    with tempfile.TemporaryDirectory(prefix='phone-assistant-test-') as scratch:
        temp = Path(scratch)
        # The real project and the app target never receive the one-time fixture.
        for group in ['PhoneAssistant', 'PhoneAssistantTests', 'PhoneAssistantUITests']:
            (temp / group).mkdir()
            for file in (IOS / group).glob('*.swift'):
                shutil.copy2(file, temp / group)
        catalog = Path('PhoneAssistant') / 'Assets.xcassets'
        shutil.copytree(IOS / catalog, temp / catalog)
        shutil.copy2(IOS / 'project.yml', temp)
        if args.payment_flow:
            payment_flow(temp, device, args.payment_result)
            return
        tests = temp / 'PhoneAssistantTests'
        shutil.copy2(IOS / 'PhoneAssistantIntegrationTests' / 'CompanionLoopbackTests.swift', tests)
        binary = args.binary.resolve(strict=True)
        with companion(binary, temp) as config, companion(binary, temp, library=True) as local:
            (tests / 'Loopback.json').write_text(json.dumps(config))
            (tests / 'LocalResearch.json').write_text(json.dumps(local))
            subprocess.run(['xcodegen', 'generate'], cwd=temp, check=True)
            subprocess.run([
                'xcodebuild', 'test', '-project', 'PhoneAssistant.xcodeproj',
                '-scheme', 'PhoneAssistant', '-destination', f'platform=iOS Simulator,id={device}',
                '-derivedDataPath', str(temp / 'build'), '-parallel-testing-enabled', 'NO',
                '-only-testing:PhoneAssistantTests/CompanionLoopbackTests',
                'CODE_SIGNING_ALLOWED=NO'
            ], cwd=temp, check=True, timeout=480)


if __name__ == '__main__':
    main()
