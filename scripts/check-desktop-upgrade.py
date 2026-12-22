#!/usr/bin/env python3
"""Check a trusted 0.11 binary against a pinned 0.9 or 0.10 desktop release.

Only launches disposable offline demos bound to loopback. Intentionally kills
the child while a synthetic answer and an unapproved demo task are in flight.
Never accepts an existing database, network address, account or pairing code.
"""
import argparse
from contextlib import contextmanager, closing
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import sqlite3
import ssl
import subprocess
import tempfile
import threading
import time


LEGACY = {
    'windows/amd64': '73b9d1c79e7082d49b0502c843d82bd2c793d6991b31940ab8f15ee9edd72f2a',
    'darwin/arm64': '8bb8a613cd53271ec8742b7ef605e7db1b84222bf5c36112bfbb40ff21828e3a',
    'darwin/amd64': '6e6162f1495d5ecd47b62b799d15f8392620ef6cdbd7b953b90a6db03622b967',
}
V010 = {
    'windows/amd64': '9dc3e6624a65c1d931f9ea3bcff4c414290e0f9618da3c7bc229ebdddd48e664',
    'darwin/arm64': '614ee77a02c3b6af1cb7a2330ba440649deec2652f1f582136b652290e1ffcb1',
    'darwin/amd64': '3b54ef1741fb643e76b87ac78e56ce5dbfb2518c99c3e26ddf6d2708838a6fdc',
}
PREVIOUS = {'0.9.0': ('65c0ddcca3bf', LEGACY), '0.10.0': ('45be8151bbc3', V010)}
QUESTION = '星帆展馆门票多少钱？'
TICKET = '星帆展馆票价每人五十元。'
PARKING = '星帆展馆停车费每小时三元。'


def require(ok, message):
    if not ok:
        raise ValueError(message)


def environment(temp):
    values = {name: os.environ[name] for name in ('SYSTEMROOT', 'WINDIR') if name in os.environ}
    values.update(TMPDIR=str(temp), TMP=str(temp), TEMP=str(temp), HOME=str(temp), USERPROFILE=str(temp))
    return values


def identify(path, legacy, temp):
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if legacy:
        require(any(digest in hashes.values() for _, hashes in PREVIOUS.values()), 'Unrecognized legacy executable')
    version = subprocess.run([str(path), '--version'], cwd=temp, env=environment(temp),
                             capture_output=True, check=True, timeout=15, stdin=subprocess.DEVNULL,
                             creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0)).stdout.decode().strip()
    found = re.fullmatch(r'Phone Assistant (0\.(?:9|10|11)\.0) ([a-z0-9]+/[a-z0-9]+) ([a-f0-9]{12})', version)
    require(found and (found[1] in PREVIOUS if legacy else found[1] == '0.11.0'), 'Expected a clean versioned build')
    if legacy:
        revision, hashes = PREVIOUS[found[1]]
        require(hashes.get(found[2]) == digest and found[3] == revision, 'Wrong legacy build')
    return dict(version=found[1], platform=found[2], revision=found[3], sha256=digest)


class Demo:
    def __init__(self, stdout, data, previous_pin):
        text = ''
        for _ in range(12):
            line = stdout.readline(512).decode('utf8')
            if not line:
                break
            text += line
            if line.startswith('Address: '):
                break
        address = re.search(r'^Address: https://127\.0\.0\.1:(\d+)$', text, re.M)
        pin = re.search(r'^TLS certificate SHA-256: ([0-9a-f]{64})$', text, re.M)
        code = re.search(r'^Pairing code \(one use, 5 minutes\): ([0-9a-f]{32})$', text, re.M)
        require('OFFLINE DEMO' in text and address and pin and code, 'Offline loopback startup failed')
        pem = (data/'demo-identity.pem').read_text(encoding='ascii')
        match = re.search(r'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----', pem, re.S)
        require(match and hashlib.sha256(ssl.PEM_cert_to_DER_cert(match[0])).hexdigest() == pin[1],
                'The temporary certificate did not match its displayed fingerprint')
        require(previous_pin in (None, pin[1]), 'Upgrade replaced the paired certificate')
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        tls.load_verify_locations(cadata=match[0] + '\n')
        self.conn = http.client.HTTPSConnection('127.0.0.1', int(address[1]), timeout=8, context=tls)
        self.code, self.pin, self.token = code[1], pin[1], ''

    def api(self, route, body=None, expected=200, *, method=None):
        headers = {'Content-Type': 'application/json'}
        if self.token:
            headers['Authorization'] = 'Bearer ' + self.token
        method = method or ('GET' if body is None else 'POST')
        self.conn.request(method, route, json.dumps(body).encode() if body is not None else None, headers)
        response = self.conn.getresponse()
        payload = response.read(1 << 20)
        require(response.status == expected,
                f'Unexpected {method} {route.split("/")[2]} status {response.status}')
        return json.loads(payload) if expected < 400 else None

    def claim(self):
        result = self.api('/v1/pairings/claim', dict(code=self.code, name='Upgrade check'), 201)
        self.token = result['token']
        return result['device_id']

    def turn(self, command, status='succeeded', route='/v1/chats'):
        row = self.api(route, command, 202)
        until = time.monotonic() + 8
        while row['status'] != status or (status == 'running' and not row['output']):
            require(time.monotonic() < until and row['status'] in ('queued', 'running'),
                    'Unexpected synthetic turn state or timeout')
            time.sleep(0.025)
            row = self.api(route + '/' + row['id'])
        return row


@contextmanager
def running(binary, temp, previous_pin=None):
    data = temp/'data'
    args = [str(binary), '--demo', '--data', str(data), '--listen', '127.0.0.1:0']
    with subprocess.Popen(args, cwd=temp, env=environment(temp), stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0)) as process:
        watchdog = threading.Timer(45, process.kill)
        watchdog.start()
        try:
            client = Demo(process.stdout, data, previous_pin)
            with closing(client.conn):
                yield client
                require(process.poll() is None, 'Unexpected exit during upgrade check')
        finally:
            watchdog.cancel()
            watchdog.join()
            if process.poll() is None:
                process.kill()
            process.wait(timeout=10)


def check_recovery(before, after, status):
    require(type(after['version']) is int and after['status'] == status and
            after['version'] == before['version'] + 1 and after['device_id'] == before['device_id'] and
            after['id'] == before['id'] and after['request_id'] == before['request_id'] and
            after['output'] == before['output'] and after.get('approval') is None and
            '重启' in (after['error'] or ''),
            'Interrupted operation did not recover exactly once')


def prepare_dream(client):
    note = '我周末喜欢去海边画画'
    source = client.api('/v2/dreams/sources', dict(request_id='old-source', category='memory', text=note), 202)
    preset = client.api('/v2/background/presets')['light']
    # The scheduler uses fixed UTC+8, regardless of the computer's locale.
    preset.update(dream_enabled=True, dream_at=time.strftime('%H:%M', time.gmtime(time.time()+8*3600)))
    saved = client.api('/v2/background/policy', preset, method='PUT')
    deadline = time.monotonic()+8
    while True:
        memories = client.api('/v2/memories')
        if memories and memories[0]['state'] == 'pending':
            item = memories[0]
            if client.api('/v2/runs/'+item['run_id'])['status'] == 'succeeded':
                break
        require(time.monotonic() < deadline, 'Legacy offline Dreaming did not complete')
        time.sleep(0.05)
    paused = client.api('/v2/background/pause', dict(version=saved['version']))
    require(paused['paused'] is True and item['text'] == '• ' + note, 'Missing paused policy or pending item')
    return paused, item, source['id'], client.api('/v2/usage')['day_resets']


def check_dream(client, frozen):
    paused, item, source, boundary = frozen
    require(client.api('/v2/background/policy') == paused, 'Background limits or pause state changed')
    require(client.api('/v2/memories/'+item['id']) == item, 'Pending evidence was approved or modified')
    evidence = client.api('/v2/runs/'+item['run_id']+'/sources')
    require([row['id'] for row in evidence] == [source], 'Lost the pending source')
    usage = client.api('/v2/usage')
    require(all(type(usage[k]) is int for k in ('held_today', 'unknown_today', 'today')) and
            usage['held_today'] == 0 and usage['unknown_today'] == 0 and
            usage['today'] == (1 if usage['day_resets'] == boundary else 0), 'Unexpected background usage')


def exercise(legacy, current, temp, previous_version):
    original = dict(request_id='before', prompt=QUESTION, use_memory=True)
    focused = dict(original, request_id='after', focused_memory=True)
    waiting = dict(request_id='interrupted', prompt='hold')
    task = dict(request_id='unapproved', prompt='approval')
    early = dict(request_id='already-stopped', prompt='hold')
    with running(legacy, temp) as old:
        owner = old.claim()
        info = old.api('/v1/info')['assistant']
        supports_focus = previous_version == '0.10.0'
        require(info['demo'] is True and info.get('focused_memory', False) is supports_focus and
                not info.get('memory_index'), 'Unexpected legacy service')
        if not supports_focus:
            old.api('/v1/chats', focused, 400)
        old.api('/v1/chats', dict(original, memory_index='a'*64), 400)
        frozen = prepare_dream(old)
        item = old.api('/v2/memories', {'text': TICKET})
        old.api('/v2/memories', {'text': PARKING})
        saved = old.turn(original)
        require(TICKET in saved['output'], 'Legacy memory not recalled')
        if supports_focus:
            old_cmd = dict(focused, request_id='previous-focused')
            old_focus = old.turn(old_cmd)
            require(old_focus['recall_route'] == 'focused' and TICKET in old_focus['output'] and
                    PARKING not in old_focus['output'], 'Legacy focus failed')
        old.api('/v2/chat-stops', dict(request_id=early['request_id']))
        pending = old.turn(task, 'waiting_approval', '/v1/tasks')
        require(pending['approval']['id'], 'Legacy task did not request approval')
        active = old.turn(waiting, 'running')
        cursor = old.api('/v1/snapshot')['cursor']
    # No graceful close. Only this check's isolated child process was killed.
    with running(current, temp, old.pin) as host:
        require(host.code != old.code, 'Startup reused a pairing code')
        host.api('/v1/pairings/claim', dict(code=old.code, name='Expired'), 401)
        host.token = old.token
        info = host.api('/v1/info')['assistant']
        capabilities = ('demo', 'research_events', 'research_notices', 'focused_memory')
        require(info['device_id'] == owner and all(info.get(k) is True for k in capabilities),
                'Missing device or capabilities')
        check_dream(host, frozen)
        require(host.api('/v2/goals/results') == [], 'Unexpected research result')
        require(host.api('/v1/chats', original, 202) == saved, 'Replay changed the previous answer')
        require(not info.get('indexed_models') and not info.get('memory_selection'),
                'Upgrade unexpectedly enabled a retrieval model')
        status = host.api('/v2/memory-index')
        require(not status['enabled'] and not status['ready'] and status['stored'] == 0 and
                status['eligible'] == 2, 'Automatic embedding, unconfirmed source, or missing memory after upgrade')
        if supports_focus:
            require(host.api('/v1/chats', old_cmd, 202) == old_focus, 'Previous consent or focus answer changed')
        paused = host.api('/v1/chats', waiting, 202)
        uncertain = host.api('/v1/tasks', task, 202)
        check_recovery(active, paused, 'cancelled')
        check_recovery(pending, uncertain, 'unknown')
        host.api('/v1/tasks/'+uncertain['id']+'/approval',
                 dict(approval_id=pending['approval']['id'], allow=True), 409)
        host.api('/v1/chats', early, 409)
        require(host.api('/v1/snapshot')['cursor'] == cursor+2, 'Recovery emitted unexpected events')
        unconfirmed = host.turn(dict(focused, request_id='awaiting-review', prompt='周末喜欢去哪里画画？'))
        require(unconfirmed['recall_route'] == 'focused_empty' and '海边' not in unconfirmed['output'],
                'Pending suggestion influenced the answer without confirmation')
        new = host.turn(focused)
        require(new['recall_route'] == 'focused' and TICKET in new['output'] and PARKING not in new['output'],
                'Focused recall failed after upgrade')
        archived = host.api('/v2/memories/' + item['id'] + '/manage',
                            dict(action='archive', version=item['version']))
        require(archived['archived'] is True and archived['version'] == item['version']+1, 'Failed to archive')
        host.api('/v1/chats', dict(focused, focused_memory=False), 409)
        before = host.api('/v1/snapshot')
    with running(current, temp, old.pin) as again:
        again.token = old.token
        check_dream(again, frozen)
        require(again.api('/v1/chats', focused, 202) == new and again.api('/v1/snapshot') == before,
                'Restart repeated recovery or changed an accepted answer')
        hidden = again.turn(dict(focused, request_id='no-result'))
        require(hidden['recall_route'] == 'focused_empty' and TICKET not in hidden['output'] and
                PARKING not in hidden['output'], 'Archived memory was still used')
        again.token = ''
        other = again.claim()
        require(other != owner and again.api('/v2/memories') == [] and again.api('/v1/snapshot')['chats'] == [],
                'Another device inherited data')
        again.api('/v1/chats/' + saved['id'], expected=404)
        other_token = again.token
        again.token = old.token
        again.api('/v2/device/revoke', {'confirm': True})
        again.api('/v1/info', expected=401)
    with running(current, temp, old.pin) as final:
        final.token = old.token
        final.api('/v1/info', expected=401)
        final.token = other_token
        require(final.api('/v1/info')['assistant']['device_id'] == other, 'Revocation affected another device')
    with closing(sqlite3.connect((temp/'data'/'go-demo.sqlite').as_uri()+'?mode=ro', uri=True)) as db:
        require(db.execute('PRAGMA integrity_check').fetchall() == [('ok',)], 'Damaged test database')
    return ['credential-continuity', 'legacy-replay', 'chat-cancelled', 'approval-cleared', 'early-stop',
            'single-recovery', 'pending-source', 'paused-budget', 'focused', 'archive', 'consent-conflict',
            'device-isolation', 'revoke', 'integrity']


def run(legacy, current):
    legacy, current = legacy.resolve(strict=True), current.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix='pa-offline-upgrade-') as directory:
        temp = Path(directory).resolve()
        previous = identify(legacy, True, temp)
        candidate = identify(current, False, temp)
        require(previous['platform'] == candidate['platform'], 'Choose the same platform and architecture')
        stages = exercise(legacy, current, temp, previous['version'])
        stages += ['no-auto-index']
        if previous['version'] == '0.10.0':
            stages += ['focused-replay']
        return dict(schema=1, demo=True, previous=previous, current=candidate, stages=stages)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--legacy', type=Path, required=True, help='Pinned 0.9 or 0.10 desktop executable')
    parser.add_argument('--binary', type=Path, required=True, help='Trusted local clean 0.11 desktop executable')
    parser.add_argument('--report', type=Path, help='New location for aggregate results ending in .json')
    args = parser.parse_args()
    if args.report and (args.report.exists() or args.report.suffix != '.json'):
        parser.error('Choose an unused .json path')
    try:
        checked = run(args.legacy, args.binary)
    except (OSError, ValueError, subprocess.SubprocessError, KeyError, sqlite3.Error) as exc:
        parser.error(str(exc))
    if args.report:
        with args.report.open('x', encoding='utf8') as stream:
            json.dump(checked, stream, indent=2)
            stream.write('\n')
    print('Verified desktop upgrade', checked['current']['platform'], ', '.join(checked['stages']))


if __name__ == '__main__':
    main()
