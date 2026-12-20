#!/usr/bin/env python3
"""Offline checks for the 0.8 evidence bundle, with optional packaged binaries.

Read only files in the given evidence directory. Never run a supplied app or
model. Verifying consistency is separate from all individual gates passing.
"""
import argparse
from collections import Counter
import hashlib
import json
import math
from pathlib import Path
import re
import runpy
import tempfile
import zipfile

import eval_delivery
import eval_interrupt
import eval_soak
import review_charts
from eval_local_features import score_image
from evalkit.chart_audit import audit_chart
from evalkit.paired_memory import assessment, compare, load_file, page
from evalkit.rescore import audit
from verify_evidence import followups, manifest, paired, require, same

HERE = Path(__file__).resolve().parent
BENCH = runpy.run_path(str(HERE / 'check-ios-channels.py'))
UPGRADE = runpy.run_path(str(HERE / 'check-ios-upgrade.py'))
RELEASE = UPGRADE['RELEASE']
IOS = RELEASE['IOS']
SCREENS = ('main', 'compact')
GROUPS = ('development', 'holdout', 'confirmation', 'growth')


def read(path):
    return load_file(path)[0]


def verify_suite(text, expected):
    """Check individual passed tests, not just the final Xcode status."""
    found = re.findall(r"^Test Case '-\[(PhoneAssistant(?:UI)?Tests\.\w+) (test\w+)\]' passed ", text, re.M)
    require(Counter(found) == Counter(expected) and bool(expected)
            and len(found) == len(re.findall(r'^Test Case ', text, re.M))
            and text.splitlines().count('** TEST SUCCEEDED **') == 1 and '** TEST FAILED **' not in text,
            'missing, duplicate or failed XCTest')
    return len(found)


def names(folder, suite):
    for file in sorted(folder.glob('*.swift')):
        for name in re.findall(r'^\s*(?:@MainActor )?func (test\w+)\(', file.read_text(encoding='utf8'), re.M):
            yield (suite+'.'+file.stem, name)


def screens(folder):
    expected = [case for name in ('PhoneAssistantTests', 'PhoneAssistantUITests')
                for case in names(IOS / name, name)]
    checks = {}
    for size in SCREENS:
        entry = {}
        suite = (folder / (size+'-suite.log')).read_text(encoding='utf8')
        entry['suite'] = verify_suite(suite, expected)
        for flow in ('channel', 'payment'):
            path = IOS / 'PhoneAssistantIntegrationTests' / (flow.capitalize()+'FlowUITests.swift')
            name = re.findall(r'func (test\w+)\(', path.read_text(encoding='utf8'))
            log = (folder / f'{size}-{flow}.log').read_text(encoding='utf8')
            entry[flow] = verify_suite(log, [('PhoneAssistantUITests.'+path.stem, case) for case in name])
            if flow == 'channel':
                timings = re.findall(r'^PA_CHANNEL_UI (\w+) tap_to_accessible_ms=(\d+\.\d+)$', log, re.M)
                require([key for key, _ in timings] == ['wechat', 'transport', 'pending']
                        and all(math.isfinite(float(v)) and float(v) > 0 for _, v in timings), 'missing UI timings')
                entry['tapToAccessibleMs'] = {key: float(v) for key, v in timings}
        checks[size] = entry
    return checks


def upgrade(run, compact, previous, current):
    require(same(run, dict(schema=1, platform='iOS Simulator', compact=compact, previous=previous,
                           current=current, stages=[stage for steps in UPGRADE['CASES'].values() for stage in steps])),
            'wrong upgrade sequence or simulator build')


def release(run, compact, features, current, companion):
    steps = RELEASE['FEATURE_STEPS' if features else 'STEPS']
    counts = dict(imageUploads=2, embeddingBatches=1, memoryAnswers=1) if features else None
    require(same(run, dict(schema=1, platform='iOS Simulator', compact=compact, stages=steps,
                           simulatedModels=counts, archiveSha256=current['archiveSha256'],
                           executableSha256=current['executableSha256'], companionSha256=companion,
                           sourceStamp=current['sourceStamp'])), 'different release, device or model exercise')


def positive_ms(row):
    return (same(row['n'], 100) and all(type(row[k]) in (float, int) and math.isfinite(row[k])
                                       for k in ('p50', 'p95', 'max'))
            and 0 < row['p50'] <= row['p95'] <= row['max'])


def check_loop(run, companion):
    expected = {'testLibraryRestrictionSurvivesConfirmationAndQuota', 'testOnlyReviewedPaymentSignalsReachThePairedBook',
                'testPinnedPairingDreamingRecallAndInterruption', 'testVisibleTextTimingAndInterruptAfterFirstContent',
                'testLocalPhotoStopAndHybridMemory', 'testOnlyVisibleChartValuesAreCompared'}
    require(run['binarySha256'] == companion and run['environment'] == 'ios-simulator-go-loopback'
            and run['reply'] == 'offline-demo' and same(run['schema'], 1)
            and set(run['passed']) == expected and len(run['passed']) == len(expected)
            and same(run['syntheticPayment'], dict(accepted=5, unreviewedOnHost=0, confirmed=2, totalFen=3750,
                                                   duplicateCandidates=2, refunds=1, replayedWithoutExtraWrites=True))
            and same(run['syntheticLocalModels'], dict(imageUploads=2, embeddingBatches=1, memoryAnswers=1))
            and same(run['interruption'], dict(stoppedAfterFirstText=10, reconnectChecked=10)),
            'incomplete simulator companion exchange')
    times = run['timingMs']
    require(set(times) == {'accept', 'cancel', 'firstText', 'finalText'} and all(map(positive_ms, times.values()))
            and same(times['firstText']['partial'], times['finalText']['partial'])
            and type(times['firstText']['partial']) is int and 0 < times['firstText']['partial'] <= 100
            and all(times['firstText'][k] <= times['finalText'][k] for k in ('p50', 'p95', 'max')),
            'wrong timing samples')
    return {k: v['p95'] for k, v in times.items()}


def simulator(folder, app=None, binary=None):
    previous = read(HERE.parent / 'docs/V07_MAC_RELEASE.json')['app']
    previous = {k: previous[k] for k in ('version', 'archiveSha256', 'executableSha256', 'sourceStamp')}
    current = read(folder / 'upgrade.json')['current']
    companion = read(folder / 'release.json')['companionSha256']
    stamp = RELEASE['staged_stamp_for_release']().decode()
    require(current['sourceStamp'] == stamp and current['version'] == '0.8.0'
            and set(current) == set(previous)
            and current['executableSha256'] != previous['executableSha256']
            and all(re.fullmatch('[0-9a-f]{64}', d) for d in
                    (companion, current['archiveSha256'], current['executableSha256'])), 'wrong application')
    if app is not None:
        require(same(UPGRADE['inspect'](app.read_bytes(), legacy=False), current), 'different simulator app')
    if binary is not None:
        require(hashlib.sha256(binary.read_bytes()).hexdigest() == companion, 'different Mac binary')
    for compact in (False, True):
        suffix = '-compact' if compact else ''
        upgrade(read(folder / ('upgrade'+suffix+'.json')), compact, previous, current)
        for features in (False, True):
            name = 'features' if features else 'release'
            release(read(folder / (name+suffix+'.json')), compact, features, current, companion)
    loops = [read(folder / f'loop-{n}.json') for n in range(1, 4)]
    require(len({json.dumps(r, sort_keys=True) for r in loops}) == 3, 'duplicate loopback round')
    measurements = [check_loop(r, companion) for r in loops]
    return dict(appChecked=app is not None, binaryChecked=binary is not None,
                releaseTrials=4, upgradeTrials=2, loopP95Ms=measurements)


def ledger(folder):
    before, after = (read(folder / (name+'.json')) for name in ('reference', 'candidate'))
    require(after['sourceStamp'] == RELEASE['staged_stamp_for_release']().decode(), 'wrong ledger version')
    for name, record in [('REFERENCE', before), ('CANDIDATE', after)]:
        require(same(record, read(HERE.parent / 'docs' / ('V08_LEDGER_'+name+'.json'))),
                'measurement differs from published samples')
    return BENCH['compare'](before, after)


def assess_text(report, ratings):
    # Repeated answers to the same question share one textual judgment.
    # Aggregate grades were already visible. Do not count this as blind review.
    tally = assessment(report, ratings)
    require(tally['unrated'] == 0 and tally['before']['overall']['total'] == 0, 'unexpected review scope')
    choices = {(r['id'], r['trial'], r['variant']): r['rating'] for r in ratings['decisions']}
    decisions = {}
    for item in report['items']:
        for variant in ('default', 'hybrid'):
            key = (item['id'], item[variant]['output'])
            rating = choices[(item['id'], item['trial'], variant)]
            require(decisions.setdefault(key, rating) == rating, 'inconsistent judgment of identical text')
    return len(decisions), tally


def memory(folder):
    groups = [[folder / f'run-{i}-{k}.json' for k in GROUPS] for i in range(1, 4)]
    report = compare(groups)
    summary = {k: v for k, v in report.items() if k not in ('items', 'tasks')}
    summary['questions'] = len(report['tasks'])
    require(summary['questions'] == 88 and len(report['items']) == 264 and report['profile']['native'] is True
            and report['profile']['archive_notes'] == 768
            and same(summary, read(folder / 'review/summary.json'))
            and page(report) == (folder / 'review/index.html').read_text(encoding='utf8'),
            'paired recall review differs')
    ratings, digest = load_file(folder / 'review/assistant.json')
    count, tally = assess_text(report, ratings)
    recorded = read(folder / 'review/assessment.json')
    require(recorded['decisionsSha256'] == digest and same(recorded['uniqueQuestionAnswers'], count)
            and same(recorded['assessment'], tally), 'changed assessment')
    return dict(strict=[{k: r[k]['strict']['n'] for k in ('default', 'hybrid')} for r in summary['rounds']],
                textReview=tally['after']['overall'])


def vision(folder):
    passes = Counter()
    for i in range(1, 4):
        run = read(folder / f'run-{i}-vision.json')
        pending = {(key, n) for key in ('I01', 'I02', 'V01', 'V02') for n in range(1, 4)}
        require(run['model'] == 'qwen3-vl:2b-instruct' and run['embedding'] is None, 'wrong vision model')
        for row in run['vision']['rows']:
            case, answer = row['id'], row['output']
            pending.remove((case, row['attempt']))
            grade = score_image(case, answer)
            require(row['terminal'] == 'succeeded' and type(row['attempt']) is int
                    and same({k: row[k] for k in grade}, grade), 'wrong image verdict')
            if case.startswith('I'):
                require(same(row['second_read'], audit_chart(case, answer)), 'wrong second image verdict')
            passes[case] += int(grade['status'] == 'pass')
        require(not pending, 'missing image trials')
    answers = review_charts.trials([folder / f'run-{i}-vision.json' for i in range(1, 4)])
    labels = read(folder / 'observations.json')['labels']
    summary = review_charts.summarize(answers, labels)
    require(same(dict(summary=summary, rows=answers), read(folder / 'review/queue.json')),
            'different chart samples or review decisions')
    checks = {}
    for name, path in [('controls', review_charts.PROBE), ('transfer', review_charts.TRANSFER)]:
        results = review_charts.controls(transfer=name == 'transfer')
        raw = folder / 'review' / (name + '.json')
        require(raw.read_bytes() == path.read_bytes()
                and same(results, read(folder / 'review' / (name + '-results.json'))),
                'different chart challenges or review results')
        checks[name] = results['summary']
    return dict(passes=passes, review=summary, **checks)


def scores(folder):
    with tempfile.TemporaryDirectory(prefix='ledger-recheck-') as tmp:
        file = Path(tmp) / 'rescore.json'
        totals = audit(folder, file)
        require(same(read(file), read(folder / 'rescore.json')), 'changed model evaluation')
    require(totals['regraded'] + totals['preserved_failures'] == 192 and totals['changed_verdicts'] == 0,
            'incomplete local task set')
    return totals


def followup_runs(folder, windows=None):
    expected = [folder / f'run-{n}.json' for n in range(1, 4)]
    require(sorted(folder.glob('run-*.json')) == expected, 'missing follow-up round')
    runs = [read(path) for path in expected]
    require(len({json.dumps(r['rows'], sort_keys=True) for r in runs}) == 3, 'duplicate follow-up samples')
    if windows is not None:
        sha = hashlib.sha256(windows.read_bytes()).hexdigest()
        require(all(r['binarySha256'] == sha for r in runs), 'different Windows binary')
    return dict(binaryChecked=windows is not None, **followups(folder))


def performance(folder, windows=None):
    for name, module in [('delivery', eval_delivery), ('interrupt', eval_interrupt)]:
        data = read(folder / name / (name+'.json'))
        require(same(module.summarize(data), data['summary']), 'different performance observations')
    soak = eval_soak.replay(folder / 'soak')
    require(same((soak['cycles'], soak['interval_ms'], soak['replace_every'], soak['phases'], soak['signals']),
                 (1200, 3000, 40, True, True)), 'different soak conditions')
    return dict(cycles=soak['counts']['Iter'], followups=followup_runs(folder / 'followup', windows),
                original=paired(folder / 'original', False),
                diagnostic=paired(folder / 'diagnostic', True))


def recheck(folder, app=None, binary=None, *, agent_only=False, windows=None):
    files = manifest(folder)
    agent = dict(files=files, tasks=scores(folder / 'tasks'),
                memory=memory(folder / 'models'), images=vision(folder / 'models'),
                performance=performance(folder / 'performance', windows))
    if agent_only:
        return dict(scope='agent only, iOS and release not checked', **agent)
    return dict(scope='full evidence', ledger=ledger(folder / 'ios'), screens=screens(folder / 'ios'),
                simulator=simulator(folder / 'ios', app, binary), **agent)


def main():
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument('folder', type=Path, help='Extracted PhoneAssistant-v08-Evidence directory')
    args.add_argument('--simulator', type=Path, help='Also verify the standalone simulator ZIP')
    args.add_argument('--binary', type=Path, help='Also match the packaged Mac arm64 companion')
    args.add_argument('--windows', type=Path, help='Match the Windows executable used for real-model follow-ups')
    args.add_argument('--agent-only', action='store_true', help='Check model and agent trials only, excluding iOS')
    options = args.parse_args()
    if options.agent_only and (options.simulator or options.binary):
        args.error('Release checks require the complete iOS evidence')
    try:
        result = recheck(options.folder, options.simulator, options.binary, agent_only=options.agent_only,
                         windows=options.windows)
        print(json.dumps(result, indent=2, allow_nan=False))
    except (OSError, ValueError, TypeError, LookupError, OverflowError,
            RecursionError, AttributeError, zipfile.BadZipFile) as exc:
        args.error('Evidence mismatch. Use the matching source and unmodified 0.8 files. ' + type(exc).__name__)


if __name__ == '__main__':
    main()
