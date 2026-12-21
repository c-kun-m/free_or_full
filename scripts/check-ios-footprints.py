#!/usr/bin/env python3
"""Verify map gestures and a text/photo/movie round trip on a new disposable simulator."""
import argparse
from contextlib import closing
import json
from math import hypot
from pathlib import Path
import runpy
import shutil
import sqlite3
import subprocess
import tempfile
from uuid import UUID

from simulator_inputs import stage_swift

local = runpy.run_path(str(Path(__file__).with_name('check-ios-local-ui.py')))
ios = local['IOS']
simctl = local['simctl']


def verify_storage(container):
    root = container / 'Library/Application Support/PersonalFootprints'
    db = root / 'trips.sqlite'
    with closing(sqlite3.connect(db.as_uri() + '?mode=ro', uri=True)) as con:
        if con.execute('PRAGMA quick_check').fetchall() != [('ok',)] or con.execute('PRAGMA foreign_key_check').fetchone():
            raise RuntimeError('Inconsistent footprint database')
        (place,) = [json.loads(row[0]) for row in con.execute('SELECT payload FROM spots')]
        (note,) = [json.loads(row[0]) for row in con.execute('SELECT payload FROM notes WHERE spot IS NOT NULL')]
        asset_ids = {row[0] for row in con.execute('SELECT id FROM assets WHERE note=?', (note['id'],))}
    point = place['point']
    meters = hypot((point['latitude'] - 30.25) * 111000, (point['longitude'] - 120.15) * 96500)
    if not 5 < meters < 900 or note['spotID'] != place['id'] or note['visited'] or note['text'] != '下次坐窗边':
        raise RuntimeError('Wrong pin, visit, attachment parent or text after relaunch')
    assets = note['assets']
    if (len(assets) != 2 or {a['kind'] for a in assets} != {'photo', 'movie'}
            or {a['id'] for a in assets} != asset_ids):
        raise RuntimeError('Expected exactly one paired photo and movie')
    for asset in assets:
        path = root / 'Assets' / str(UUID(asset['id'])).upper()
        (original,) = list(path.glob('original.*'))
        if original.stat().st_size != asset['bytes'] or (path / 'preview.jpg').stat().st_size <= 0:
            raise RuntimeError('Incomplete file after relaunch')
        if asset['kind'] == 'movie' and not 3.7 < asset['seconds'] < 4.3:
            raise RuntimeError('Wrong video fixture')
    print('Verified saved position, note ownership, photo, four-second movie and both previews')


def verify_city_transition(path, pending):
    with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)) as con:
        lit = con.execute('SELECT city, count(*) FROM notes WHERE visited=1 GROUP BY city').fetchall()
        waiting = con.execute('SELECT city FROM arrivals').fetchall()
    # TrailCity.id also case-folds the ISO country code.
    if lit != [('cn||杭州', 1)] or waiting != ([('cn||宁波',)] if pending else []):
        raise RuntimeError('Expected only one confirmed city and the right pending state')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--compact', action='store_true', help='Test on a new iPhone SE 3.')
    parser.add_argument('--profile', type=int, choices=(20, 80), nargs='?', const=20,
                        help='Measure 20 repeated opens of the saved detail, or pass 80 for a longer run.')
    parser.add_argument('--online', action='store_true', help='Also require live Apple Maps city and landmark results.')
    parser.add_argument('--chinese', action='store_true', help='Launch the app with Simplified Chinese preferences.')
    parser.add_argument('--advice', action='store_true', help='Opt into a nearby recommendation and check its destination.')
    parser.add_argument('--journey', action='store_true', help='Require live maps, visit a second city and revoke permission.')
    parser.add_argument('--result', type=Path, help='Optional unused .xcresult path with synthetic screenshots')
    args = parser.parse_args()
    if args.result and (args.result.exists() or args.result.suffix != '.xcresult'):
        parser.error('Select an unused .xcresult path')
    if args.journey:
        args.online = True
        if args.result:
            revoked = args.result.with_name(args.result.stem + '-revoked.xcresult').resolve()
            if revoked.exists():
                parser.error('The revocation result path must also be unused')
    inputs = ios / 'PhoneAssistantIntegrationTests'
    with tempfile.TemporaryDirectory(prefix='map-proof-') as work:
        temp = Path(work)
        video = temp / 'travel.mov'
        subprocess.run(['xcrun', 'swiftc', '-parse-as-library', str(inputs / 'TripFixture.swift'),
                        '-o', str(temp / 'fixture')], check=True, timeout=120)
        subprocess.run([str(temp / 'fixture'), str(video)], check=True, timeout=60)
        for group in ('PhoneAssistant', 'PhoneAssistantTests', 'PhoneAssistantUITests'):
            (temp / group).mkdir()
            stage_swift(ios / group, temp / group)
        catalog = Path('PhoneAssistant/Assets.xcassets')
        shutil.copytree(ios / catalog, temp / catalog)
        shutil.copy2(ios / 'project.yml', temp)
        bundle = local['loop']['isolated_bundle'](temp, 'tripprobe')
        shutil.copy2(inputs / 'FootprintFlowUITests.swift', temp / 'PhoneAssistantUITests')
        subprocess.run(['xcodegen', 'generate'], cwd=temp, check=True)
        # This context manager only yields a simulator created and verified by this run.
        # Never seed an existing library or change any real device's permissions.
        with local['disposable_iphone'](args.compact, photo_folder=temp) as device:
            simctl('addmedia', device, str(video))
            cmd = ['xcodebuild', '-project', 'PhoneAssistant.xcodeproj', '-scheme', 'PhoneAssistant',
                   '-destination', 'platform=iOS Simulator,id=' + device, '-derivedDataPath', str(temp / 'build'),
                   '-parallel-testing-enabled', 'NO', '-enableCodeCoverage', 'NO',
                   '-only-testing:PhoneAssistantUITests/FootprintFlowUITests', 'CODE_SIGNING_ALLOWED=NO']
            flags = [key for key, enabled in [('TRIP_PROFILE', args.profile), ('TRIP_EXTENDED_PROFILE', args.profile == 80),
                                              ('TRIP_ONLINE', args.online),
                                              ('TRIP_CHINESE', args.chinese), ('TRIP_ADVICE', args.advice),
                                              ('TRIP_JOURNEY', args.journey)] if enabled]
            if flags:
                cmd.append('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) ' + ' '.join(flags))
            subprocess.run([*cmd, 'build-for-testing'], cwd=temp, check=True, timeout=600)
            app = temp / 'build/Build/Products/Debug-iphonesimulator/PhoneAssistant.app'
            simctl('install', device, str(app))
            simctl('privacy', device, 'grant', 'location', bundle)
            output = ['-resultBundlePath', str(args.result.resolve())] if args.result else []
            subprocess.run([*cmd, *output, 'test-without-building'], cwd=temp, check=True, timeout=900)
            container = Path(simctl('get_app_container', device, bundle, 'data'))
            verify_storage(container)
            path = container / 'Library/Application Support/PersonalFootprints/trips.sqlite'
            if args.advice:
                with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True)) as con:
                    count, = con.execute("SELECT count(*) FROM suggestion_seen WHERE id='nearby-daily'").fetchone()
                    if count != 1:
                        raise RuntimeError('Expected one durable nearby receipt')
            if args.journey:
                verify_city_transition(path, pending=True)
                simctl('privacy', device, 'revoke', 'location', bundle)
                check = [arg for arg in cmd if not arg.startswith('-only-testing:')]
                check.append('-only-testing:PhoneAssistantUITests/FootprintRevocationUITests')
                if args.result:
                    check.extend(['-resultBundlePath', str(revoked)])
                subprocess.run([*check, 'test-without-building'], cwd=temp, check=True, timeout=360)
                container = Path(simctl('get_app_container', device, bundle, 'data'))
                verify_storage(container)
                verify_city_transition(container / 'Library/Application Support/PersonalFootprints/trips.sqlite', pending=False)
                print('Revocation cleared only pending location evidence after restart')
    print('iOS footprints verified long press, mixed Photos import, relaunch and playback controls')


if __name__ == '__main__':
    main()
