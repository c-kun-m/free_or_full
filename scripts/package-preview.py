#!/usr/bin/env python3
"""Build desktop previews from a clean Git checkout and an existing simulator Release archive."""
import argparse
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import stat
import subprocess
import time
import zipfile

from simulator_inputs import archive_stamp

ROOT = Path(__file__).resolve().parents[1]
VERSION = '0.11.0'
SERIES = 'v' + ''.join(VERSION.split('.')[:2])
APP = 'PhoneAssistant.app/'
SHOTS = ('chat-screen', 'pairing-screen', 'activity-trend', 'local-spending-summary',
         'notification-delivery-state', 'sticker-studio')
SOURCE = ['backend', 'apps', 'docs', 'scripts', 'packages', '.github/workflows',
          '.gitattributes', '.gitignore', 'package.json', 'README.md', 'TECHNICAL_ARCHITECTURE.md',
          'pnpm-lock.yaml', 'pnpm-workspace.yaml', 'tsconfig.json']
ALLOWED = {'.swift', '.go', '.ts', '.mjs', '.json', '.yaml', '.yml', '.ps1', '.sh', '.py',
           '.mod', '.sum', '.md', '.png', '.jpg'}
SIM = 'PhoneAssistant-Simulator.zip'
CHARTS = {
    'docs/v011/build.png': 'a3287131d3a7da744c925c6adef343e5a03133effac49b62e84888a316830313',
    'docs/v011/select.png': 'a5ed8436a73d692dc75b7b3405f22fa3b08cc2eb7efa98c415a9ee9093dd7398',
    'docs/v011/confirm.png': '1cc40a905917621bd0912db44fbfb3c1d7a28b8516ef95e3dd98ee42b7d5cfbd',
    'docs/v011/source.png': '09b79f6fffa3e809fe9625c0d0fc060a79da539b3db8d76950dc7de0218245b2',
    'backend/internal/harness/testdata/eval/panel-a.png': 'fbd7d455c7bb9d0f745fd50277b8857e900b70a4d9f65b5ab5db664022c32a30',
    'backend/internal/harness/testdata/eval/panel-b.png': '68614a7509e86580922981b42744402e72d8ca11c90aa153db3f860a9f4439fb',
    'backend/internal/harness/testdata/eval/panel-a.jpg': '0f02f096f826196fb4b4f3e7fded500b919a8671bf926bf4a5a954b32e3ebbd6',
    'backend/internal/harness/testdata/eval/panel-b.jpg': '8f611ff76a5eae6d868b94dcaaed524a3df19f4c228a5db7250220e51c1ecbe8',
}
TARGETS = {'Mac': [('darwin', 'arm64'), ('darwin', 'amd64')], 'Windows': [('windows', 'amd64')]}
SECRET = re.compile(rb'(?:\bsk-[a-zA-Z0-9_-]{26,}|(?:^|\n)[ \t]*-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----)')


def invoke(*args, env=None):
    return subprocess.check_output(args, cwd=ROOT, env=env)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def relative(name):
    path = PurePosixPath(name)
    if (not name or path.is_absolute() or '..' in path.parts or ':' in name or '\\' in name
            or '.local' in path.parts or name != str(path)):
        raise ValueError(f'unsafe archive name {name!r}')


def check_sim(raw, expected_stamp=None, *, expected_version=VERSION):
    with zipfile.ZipFile(io.BytesIO(raw)) as archive:
        if expected_stamp is not None and archive.comment != expected_stamp:
            raise ValueError('Simulator build is missing its source stamp or uses different iOS sources. Rebuild it.')
        if archive.testzip():
            raise ValueError('damaged simulator archive')
        names = set()
        for member in archive.infolist():
            name = member.filename
            relative(name.rstrip('/'))
            if not name.startswith(APP) or name in names or stat.S_ISLNK(member.external_attr >> 16):
                raise ValueError('unexpected simulator member')
            names.add(name)
            if not member.is_dir() and not re.fullmatch(
                    r'(PhoneAssistant|Info\.plist|PrivacyInfo\.xcprivacy|PkgInfo|Assets\.car|AppIcon[^/]*\.png|_CodeSignature/CodeResources|'
                    r'Metadata\.appintents/(?:version\.json|extract\.actionsdata))',
                    name[len(APP):]):
                raise ValueError(f'unexpected simulator file {name}')
        info = plistlib.loads(archive.read(APP + 'Info.plist'))
        if expected_version == VERSION:
            check_location_privacy(archive, info)
        try:
            data = json.loads(archive.read(APP + 'Metadata.appintents/extract.actionsdata'))
            action = data['actions']['ReceivePaymentIntent']
            params = {x['name'] for x in action['parameters']}
            if (action['isDiscoverable'] is not True or action['openAppWhenRun'] is not False or
                    len(params) != len(action['parameters']) or
                    not {'source', 'notificationTitle', 'subtitle', 'body', 'notificationDate', 'deliveryID',
                         'checkOnly'} <= params):
                raise ValueError('incompatible payment shortcut')
        except (KeyError, TypeError, json.JSONDecodeError) as exc:
            raise ValueError('missing or malformed payment shortcut') from exc
        if (info.get('CFBundleIdentifier') != 'com.phoneassistant.mobile'
                or info.get('CFBundleShortVersionString') != expected_version
                or info.get('CFBundleSupportedPlatforms') != ['iPhoneSimulator']
                or not info.get('NSAlarmKitUsageDescription')
                or not archive.read(APP + 'Assets.car')
                or not archive.read(APP + 'PhoneAssistant').startswith(b'\xcf\xfa\xed\xfe\x0c\x00\x00\x01')):
            raise ValueError('wrong version, platform, or architecture')


def check_location_privacy(archive, info):
    if (not info.get('NSLocationWhenInUseUsageDescription')
            or not info.get('NSLocationAlwaysAndWhenInUseUsageDescription')):
        raise ValueError('Missing location permission text')
    required = {'UserDefaults': {'CA92.1'}, 'DiskSpace': {'E174.1'}, 'FileTimestamp': {'C617.1', '3B52.1'}}
    try:
        manifest = plistlib.loads(archive.read(APP + 'PrivacyInfo.xcprivacy'))
        actual = {item['NSPrivacyAccessedAPIType']: set(item['NSPrivacyAccessedAPITypeReasons'])
                  for item in manifest['NSPrivacyAccessedAPITypes']}
    except (KeyError, TypeError, plistlib.InvalidFileException) as exc:
        raise ValueError('Missing or malformed app privacy manifest') from exc
    for category, reasons in required.items():
        if not reasons <= actual.get('NSPrivacyAccessedAPICategory' + category, set()):
            raise ValueError('Missing API declaration for ' + category)


def sources(revision):
    # Never use untracked files, local configuration, test reports, or development credentials.
    raw = invoke('git', 'archive', '--format=zip', revision, '--', *SOURCE)
    result = {}
    with zipfile.ZipFile(io.BytesIO(raw)) as z:
        for member in z.infolist():
            if member.is_dir():
                continue
            name = member.filename
            relative(name)
            if stat.S_ISLNK(member.external_attr >> 16) or (PurePosixPath(name).suffix not in ALLOWED
                                                              and name not in {'.gitattributes', '.gitignore',
                                                                               'apps/ios/PhoneAssistant/PrivacyInfo.xcprivacy',
                                                                               'scripts/evalkit/inspection.html',
                                                                               'scripts/evalkit/paired_memory.html',
                                                                               'scripts/evalkit/archive_budget.html',
                                                                               'docs/V06_DEVICE_TEST.html',
                                                                               'docs/V011_REVIEW.html',
                                                                               'docs/V010_FIELD_TEST.html'}):
                raise ValueError(f'unexpected source file {name}')
            data = z.read(member)
            if ((name.endswith('.jpg') or (name.endswith('.png') and not name.startswith('apps/ios/PhoneAssistant/Assets.xcassets/')))
                    and CHARTS.get(name) != digest(data)):
                raise ValueError(f'unexpected source image {name}')
            if SECRET.search(data):
                raise ValueError(f'potential embedded credential in {name}')
            result[name] = data
    return result


def third_party(env):
    out = {'licenses/go/LICENSE': (Path(invoke('go', 'env', 'GOROOT', env=env).decode().strip()) / 'LICENSE').read_bytes()}
    template = '{{if .Module}}{{if not .Module.Main}}{{.Module.Path}}@{{.Module.Version}}|{{.Module.Dir}}{{end}}{{end}}'
    modules = invoke('go', '-C', 'backend', 'list', '-deps', '-f', template, './cmd/assistant', env=env)
    for item in sorted(set(modules.decode().splitlines())):
        if not item:
            continue
        name, folder = item.split('|', 1)
        files = [p for p in Path(folder).iterdir() if p.is_file() and p.name.startswith(('LICENSE', 'COPYING', 'NOTICE'))]
        if not files:
            raise ValueError(f'no license for {name}')
        for file in files:
            out[f'licenses/{name}/{file.name}'] = file.read_bytes()
    return out


def build(output, target, revision):
    files = {}
    for system, arch in TARGETS[target]:
        env = {**os.environ, 'GOOS': system, 'GOARCH': arch, 'CGO_ENABLED': '0', 'GOWORK': 'off'}
        name = 'assistant.exe' if system == 'windows' else f'assistant-{system}-{arch}'
        exe = output / 'bin' / name
        invoke('go', '-C', 'backend', 'build', '-trimpath', '-buildvcs=true', '-o', exe, './cmd/assistant', env=env)
        metadata = invoke('go', 'version', '-m', exe, env=env).decode()
        for expected in ('vcs.revision=' + revision, 'vcs.modified=false', 'GOOS=' + system, 'GOARCH=' + arch, 'CGO_ENABLED=0'):
            if expected not in metadata:
                raise ValueError(f'check {name} build information for {expected}')
        files[target.lower() + '/' + name] = exe.read_bytes()
        files.update(third_party(env))
    return files


def write_zip(path, entries, stamp):
    root = path.stem + '/'
    with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_DEFLATED) as archive:
        for name, data in sorted(entries.items()):
            relative(name)
            meta = zipfile.ZipInfo(root + name, stamp)
            meta.create_system = 3
            executable = name.startswith('mac/') or name.endswith(('.sh', '.py'))
            meta.external_attr = (stat.S_IFREG | (0o755 if executable else 0o644)) << 16
            archive.writestr(meta, data, compress_type=zipfile.ZIP_DEFLATED)
    with zipfile.ZipFile(path) as z:
        if z.testzip() or {p.filename for p in z.infolist()} != {root + name for name in entries}:
            raise ValueError('failed verification for ' + path.name)
        for name, data in entries.items():
            if z.read(root + name) != data:
                raise ValueError('written data mismatch for ' + name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--simulator', required=True, type=Path)
    parser.add_argument('--screenshots', type=Path, help='Optional folder of reviewed, synthetic UI test screenshots')
    parser.add_argument('--output', type=Path, default=ROOT / '.local' / (SERIES + '-dist'))
    args = parser.parse_args()
    output = args.output.resolve()
    (output / 'bin').mkdir(exist_ok=True, parents=True)
    revision = invoke('git', 'rev-parse', 'HEAD').decode().strip()
    stamp = time.gmtime(int(invoke('git', 'log', '-1', '--format=%ct')))[:6]
    app = args.simulator.read_bytes()
    common = sources(revision)
    check_sim(app, archive_stamp(common))
    common['REVISION.txt'] = ('Phone Assistant ' + VERSION + '\n' + revision + '\n').encode()
    if args.screenshots:
        for name in SHOTS:
            filename = 'ui-' + name + '.png'
            raw = (args.screenshots / filename).read_bytes()
            if not raw.startswith(b'\x89PNG\r\n\x1a\n'):
                raise ValueError(filename)
            common['screenshots/' + filename] = raw
    standalone = f'PhoneAssistant-Simulator-{SERIES}.zip'
    products = {standalone: digest(app)}
    (output / standalone).write_bytes(app)
    for target in TARGETS:
        files = {**common, **build(output, target, revision)}
        if target == 'Mac':
            files['simulator/' + SIM] = app
        filename = f'PhoneAssistant-{SERIES}-{target}.zip'
        write_zip(output / filename, files, stamp)
        products[filename] = digest((output / filename).read_bytes())
    checksums = ''.join(f'{value}  {name}\n' for name, value in sorted(products.items()))
    (output / 'SHA256SUMS.txt').write_bytes(checksums.encode())
    print(checksums, end='')


if __name__ == '__main__':
    main()
