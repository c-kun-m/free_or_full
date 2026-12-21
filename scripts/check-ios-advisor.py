#!/usr/bin/env python3
"""Deliver and recheck synthetic research results on a new simulator and a loopback-only demo."""
import argparse
from contextlib import closing
import json
from pathlib import Path
import runpy
import shutil
import sqlite3
import subprocess
import tempfile

from simulator_inputs import stage_swift

local = runpy.run_path(str(Path(__file__).with_name('check-ios-local-ui.py')))
ios = local['IOS']
loop = local['loop']


def verify_client(file, withdrawn):
    with closing(sqlite3.connect(file.as_uri() + '?mode=ro', uri=True)) as con:
        offered = [row[0][len('offered-'):] for row in con.execute(
            "SELECT id FROM suggestion_seen WHERE id LIKE 'offered-goal-%'")]
        seen = [row[0] for row in con.execute("SELECT id FROM suggestion_seen WHERE id LIKE 'goal-%'")]
        trips = con.execute('SELECT (SELECT COUNT(*) FROM spots), (SELECT COUNT(*) FROM notes)').fetchone()
    if len(offered) != 1 or seen != ([] if withdrawn else offered) or trips != (0, 0):
        raise RuntimeError('Expected exactly one offered result, correct read status and no location writes')


def verify_host(file, withdrawn):
    with closing(sqlite3.connect(file.as_uri() + '?mode=ro', uri=True)) as con:
        goals = con.execute("SELECT state, json_extract(body, '$.attempts') FROM goals").fetchall()
        chat_count = con.execute("SELECT COUNT(*) FROM records").fetchone()[0]
        tombstones = con.execute("SELECT COUNT(*) FROM goal_tombstones").fetchone()[0]
    if goals != [('done', 1)] * (2 - int(withdrawn)) or tombstones != int(withdrawn) or chat_count != 0:
        raise RuntimeError('Unexpected rerun, deletion, or extra chat request in the demo')


def verify_window(support, host):
    def column(file, sql):
        with closing(sqlite3.connect(file.as_uri() + '?mode=ro', uri=True)) as con:
            rows = con.execute(sql).fetchall()
            if len(rows) != 1 or type(rows[0][0]) is not int:
                raise RuntimeError('Missing unique timestamp for quiet window verification')
            return rows[0][0]
    offer = column(support / 'PersonalFootprints/trips.sqlite',
                   "SELECT stamp FROM suggestion_seen WHERE id LIKE 'offered-goal-%'")
    agenda = column(support / 'PrivateDayBook/daybook.sqlite', "SELECT stamp FROM day_entries WHERE kind='agenda'")
    finished = column(host, "SELECT json_extract(body, '$.steps[#-1].finished_ms') FROM goals WHERE priority=1")
    end = agenda + 15 * 60_000
    if not agenda < finished < end <= offer < end + 15_000:
        raise RuntimeError('Expected research during the meeting and an offer only after the quiet interval')
    print('RESEARCH_WINDOW completed_before_ms', end - finished, 'offered_after_ms', offer - end)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary', type=Path, required=True)
    parser.add_argument('--compact', action='store_true')
    parser.add_argument('--while-open', action='store_true',
                        help='Finish research after the user is already idle on the chat screen.')
    parser.add_argument('--after-agenda', action='store_true',
                        help='Complete during a meeting and check exact offer times without navigating away.')
    parser.add_argument('--withdraw', action='store_true', help='Remove the latest result before opening the offer.')
    parser.add_argument('--result', type=Path, help='Optional unused .xcresult path.')
    args = parser.parse_args()
    if args.after_agenda:
        if args.withdraw:
            parser.error('--after-agenda checks the completion time and requires the result to remain available')
        args.while_open = True
    binary = args.binary.resolve(strict=True)
    if args.result and (args.result.exists() or args.result.suffix != '.xcresult'):
        parser.error('Select an unused .xcresult path')
    inputs = ios / 'PhoneAssistantIntegrationTests'
    with tempfile.TemporaryDirectory(prefix='result-check-') as work:
        temp = Path(work)
        for group in ('PhoneAssistant', 'PhoneAssistantTests', 'PhoneAssistantUITests'):
            (temp / group).mkdir()
            stage_swift(ios / group, temp / group)
        catalog = Path('PhoneAssistant/Assets.xcassets')
        shutil.copytree(ios / catalog, temp / catalog)
        shutil.copy2(ios / 'project.yml', temp)
        bundle = loop['isolated_bundle'](temp, 'researchprobe')
        shutil.copy2(inputs / 'ResearchProbeApp.swift', temp / 'PhoneAssistant/PhoneAssistantApp.swift')
        shutil.copy2(inputs / 'ResearchAdviceUITests.swift', temp / 'PhoneAssistantUITests')
        with local['disposable_iphone'](args.compact) as device:
            with loop['companion'](binary, temp, name='results') as fixture:
                (temp / 'PhoneAssistant/SyntheticResearch.json').write_text(json.dumps(fixture), encoding='utf8')
                subprocess.run(['xcodegen', 'generate'], cwd=temp, check=True)
                cmd = ['xcodebuild', 'test', '-project', 'PhoneAssistant.xcodeproj', '-scheme', 'PhoneAssistant',
                       '-destination', 'platform=iOS Simulator,id=' + device,
                       '-derivedDataPath', str(temp / 'build'), '-parallel-testing-enabled', 'NO',
                       '-enableCodeCoverage', 'NO', '-only-testing:PhoneAssistantUITests/ResearchAdviceUITests',
                       'CODE_SIGNING_ALLOWED=NO']
                flags = [key for key, enabled in [('WITHDRAW_RESULT', args.withdraw),
                                                  ('RESULT_WHILE_OPEN', args.while_open),
                                                  ('RESULT_AFTER_AGENDA', args.after_agenda)] if enabled]
                if flags:
                    cmd.append('SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) ' + ' '.join(flags))
                if args.result:
                    cmd.extend(['-resultBundlePath', str(args.result.resolve())])
                subprocess.run(cmd, cwd=temp, check=True, timeout=720)
                container = Path(local['simctl']('get_app_container', device, bundle, 'data'))
                verify_client(container / 'Library/Application Support/PersonalFootprints/trips.sqlite', args.withdraw)
            # The companion holds its SQLite database exclusively until shutdown.
            # Retain the disposable simulator while comparing both clocks.
            if args.after_agenda:
                verify_window(container / 'Library/Application Support', temp / 'results/go-demo.sqlite')
            verify_host(temp / 'results/go-demo.sqlite', args.withdraw)
    print('Verified prior consent, one result offer, actual read status, no reruns, no chat or location writes')


if __name__ == '__main__':
    main()
