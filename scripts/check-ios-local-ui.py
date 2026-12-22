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
import time
import uuid

from local_model_fixture import SimulatorModels, local_bridge
from simulator_inputs import stage_swift

loop = runpy.run_path(str(Path(__file__).with_name('check-ios-loopback.py')))
IOS = loop['IOS']


class RecoveryModels(SimulatorModels):
    """Force one invalid embedding batch, then require a new authorized, successful lookup."""

    expected_rankings = 2

    def __init__(self, *, offline_index=False):
        super().__init__(simulate_cold_start=True)
        self.offline_index = offline_index
        if offline_index:
            self.expected_index_calls = (0, 0)
        self.invalid_batches = self.lexical_answers = self.rank_checks = 0
        self.last_rank_check = None
        self.rank_started = None
        self.rank_durations_ms = []

    def respond(self, path, body):
        if path == '/api/show' and body.get('model') == 'pa-rank:1':
            self.rank_checks += 1
            self.last_rank_check = time.monotonic()
        if path == '/api/embed' and len(body.get('input', [])) == 7:
            # Verify the same strict, seven-element request in both cases.
            reply, = super().respond(path, body)
            # Previews also check the model. Never include time spent by
            # the person choosing an excerpt in the reranking diagnostic.
            self.rank_started, self.last_rank_check = self.last_rank_check, None
            if not self.invalid_batches:
                self.invalid_batches += 1
                yield {**reply, 'embeddings': reply['embeddings'][:-1]}
                return
            yield reply
            return
        if path == '/api/chat':
            if self.rank_started is not None:
                self.rank_durations_ms.append(round((time.monotonic() - self.rank_started)*1000))
                self.rank_started = None
            if self.invalid_batches and not self.lexical_answers:
                entries = body['messages']
                user = entries[-1]
                prompt = user['content']
                if (body.get('stream') is not True or body.get('model') != 'pa-eye:1' or
                        len(entries) not in (1, 2) or len(entries) == 2 and entries[0].get('role') != 'system' or
                        any('images' in item for item in entries) or user.get('role') != 'user' or
                        '\n茶园\n' not in prompt):
                    raise ValueError('unexpected fallback context')
                found = json.loads(prompt.splitlines()[1])
                allowed = {'茶园 ' + s for s in ('最早去南门', '备用去西门', '有红茶', '可以散步', '可以停车', '午后休息')}
                if (not isinstance(found, list) or len(found) != 4 or len(set(found)) != 4 or
                        not set(found) <= allowed or prompt.count('茶园') != 5):
                    raise ValueError('invalid lexical fallback')
                self.lexical_answers += 1
                yield {'message': {'role': 'assistant', 'content': '已核对四条关键词记录'}, 'done': True}
                return
            if self.offline_index:
                message = body['messages'][-1]
                if message['content'].endswith('\n茶园最早去哪个门'):
                    if (body.get('stream') is not True or body.get('model') != 'pa-eye:1' or
                            message.get('role') != 'user' or 'images' in message or
                            json.loads(message['content'].splitlines()[1]) != ['茶园 最早去南门']):
                        raise ValueError('wrong verified index evidence')
                    self.index_answers += 1
                    yield {'message': {'role': 'assistant', 'content': '最早从南门入园'}, 'done': True}
                    return
        yield from super().respond(path, body)

    def verified_counts(self):
        if (self.invalid_batches, self.lexical_answers) != (1, 1):
            raise ValueError('missing fallback or duplicate generation')
        return super().verified_counts()

    def counts(self):
        # Only counts and elapsed time. Never print test input, pairing or raw model bodies.
        return dict(rankChecks=self.rank_checks, invalid=self.invalid_batches, lexical=self.lexical_answers,
                    rankings=self.rankings, answers=self.answers, rankCheckToChatMs=self.rank_durations_ms,
                    builds=self.index_batches, queries=self.index_queries,
                    indexed=self.index_answers, selected=self.selected_answers)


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


def result_bundles(result):
    if not result:
        return {'cloud': None, 'local': None}
    if result.suffix != '.xcresult':
        raise ValueError('Select an unused .xcresult path')
    paths = {'cloud': result.with_name(result.stem + '-consent.xcresult'), 'local': result}
    if any(path.exists() or path.is_symlink() for path in paths.values()):
        raise ValueError('Select unused .xcresult paths for both photo and consent tests')
    return paths


def run_photo_cases(temp, device, binary, results):
    # Account for a cold build and the first UI test separately. Neither may
    # consume the next one-use pairing's lifetime on a slow hosted simulator.
    fixture = temp / 'PhoneAssistant/LocalFeatures.json'
    fixture.write_text('{}', encoding='utf8')
    subprocess.run(['xcodegen', 'generate'], cwd=temp, check=True)
    common = ['-project', 'PhoneAssistant.xcodeproj', '-scheme', 'PhoneAssistant',
              '-destination', 'platform=iOS Simulator,id=' + device,
              '-derivedDataPath', str(temp / 'build'), '-parallel-testing-enabled', 'NO',
              '-enableCodeCoverage', 'NO', 'CODE_SIGNING_ALLOWED=NO']
    subprocess.run(['xcodebuild', 'build-for-testing', *common], cwd=temp, check=True, timeout=900)
    cases = [('cloud', 'testDeepSeekConsentBeforeChatAndEveryPhoto', dict(name='consent', deepseek_consent=True)),
             ('local', 'testPhotoConfirmationAndSingleUseMemory', dict(name='features', features=True))]
    for key, method, options in cases:
        cmd = ['xcodebuild', 'test', *common, '-only-testing:PhoneAssistantUITests/LocalFlowUITests/' + method]
        if results[key]:
            cmd.extend(['-resultBundlePath', str(results[key].resolve())])
        with loop['companion'](binary, temp, **options) as pairing:
            try:
                # The incremental build copies just this case's fresh resource.
                fixture.write_text(json.dumps({key: pairing}), encoding='utf8')
                result = subprocess.run(cmd, cwd=temp, timeout=900, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, text=True, errors='replace')
                passed = re.findall(r"^Test Case '-\[PhoneAssistantUITests\.LocalFlowUITests (\w+)\]' passed ",
                                    result.stdout, re.MULTILINE)
                if result.returncode or passed != [method] or '** TEST SUCCEEDED **' not in result.stdout:
                    lines = re.findall(r'LocalFlowUITests\.swift:(\d+):', result.stdout)
                    raise RuntimeError(f'Incomplete UI test {method}, exit {result.returncode}, Swift lines {lines}')
                print('Passed', method, flush=True)
            finally:
                fixture.write_text('{}', encoding='utf8')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, required=True)
    parser.add_argument('--compact', action='store_true', help='Use a fresh iPhone SE (3rd generation).')
    parser.add_argument('--result', type=Path, help='New .xcresult path. Consent uses a separate -consent.xcresult sibling.')
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    try:
        results = result_bundles(args.result)
    except ValueError as exc:
        parser.error(str(exc))
    inputs = IOS / 'PhoneAssistantIntegrationTests'
    models = RecoveryModels()
    with (tempfile.TemporaryDirectory(prefix='photo-test-') as work, local_bridge(models.respond),
          disposable_iphone(args.compact, photo_folder=Path(work)) as device):
        temp = Path(work)
        for group in ('PhoneAssistant','PhoneAssistantTests','PhoneAssistantUITests'):
            (temp / group).mkdir()
            stage_swift(IOS / group, temp / group)
        catalog = Path('PhoneAssistant/Assets.xcassets')
        shutil.copytree(IOS / catalog,temp / catalog)
        shutil.copy2(IOS / 'project.yml',temp)
        loop['isolated_bundle'](temp, 'localprobe')
        shutil.copy2(inputs / 'LocalProbeApp.swift', temp / 'PhoneAssistant/PhoneAssistantApp.swift')
        shutil.copy2(inputs / 'LocalFlowUITests.swift', temp / 'PhoneAssistantUITests')
        try:
            run_photo_cases(temp, device, binary, results)
        finally:
            print('Synthetic retrieval counters', json.dumps(models.counts()), flush=True)
        models.verified_counts()
        print('iOS local UI verified photos, fallback, recovery, automatic and selected excerpts, source review, clear and consent reset')
        # Each companion holds its SQLite directory exclusively until it stops.
        db = temp / 'consent/go-live.sqlite'
        with contextlib.closing(sqlite3.connect(db.as_uri() + '?mode=ro', uri=True)) as con:
            paired, turns = con.execute('SELECT (SELECT COUNT(*) FROM devices), (SELECT COUNT(*) FROM records)').fetchone()
            if paired != 1 or turns:
                raise RuntimeError('Expected one paired device and no submissions on the consent host')
        print('iOS verified Flash opt-in and photo cancellation twice without creating a cloud turn')


if __name__ == '__main__':
    main()
