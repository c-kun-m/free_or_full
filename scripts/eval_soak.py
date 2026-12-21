#!/usr/bin/env python3
"""Exercise one test-only HTTPS/WSS server continuously. No device, cloud or personal data."""
import argparse
from collections import Counter, defaultdict
import json
import math
from pathlib import Path
import re
import statistics
import subprocess
import sys
import time

from evalkit.runtime import BACKEND, clean_env, source_revision

TEST = 'TestGatewaySoak'


def within_image_rate(cycles, interval):
    # Two image turns per eight operations. Each upload is retried to
    # exercise idempotency, and all four POSTs cost rate-limit credits.
    # The same slot recurs after three groups (12 credits).
    return cycles <= 24 or 24 * interval >= 60_000


def phase_report(rows, replace_every, research=False, focused=False):
    """Validate ordered client-side timings against each independent Go window."""
    by_step = defaultdict(list)
    slow, seen = Counter(), 0
    for row in rows:
        record = row.get('phases_us')
        if not isinstance(record, list) or len(record) != row['n']:
            raise ValueError('incomplete timing window')
        totals = []
        faults = iter(row.get('replacements_ms', []))
        for pair in record:
            if (not isinstance(pair, list) or len(pair) != 2 or type(pair[0]) is not int
                    or pair[0] != seen+1 or not isinstance(pair[1], dict)):
                raise ValueError('timing order mismatch')
            slot = seen % 8
            seen += 1
            expected = {'submit', 'events', 'read', 'retry', 'verify'}
            if slot in (1, 3, 7):
                expected.add('stop')
            if focused and slot in (0, 5):
                expected.add('focus')
            if slot == 3 and research:
                expected.add('research')
            if slot == 5:
                expected.add('replay')
            elif slot == 6:
                expected = {'stop', 'reject', 'verify'}
            elif slot == 7 and replace_every:
                expected.add('faultCheck')
            parts = pair[1]
            if (set(parts) != expected or any(type(v) is not int or v < 0 for v in parts.values())
                    or not 0 < sum(parts.values()) < 60_000_000):
                raise ValueError('wrong timing phases')
            for step, us in parts.items():
                if step == 'faultCheck':
                    if seen % replace_every:
                        continue
                    if next(faults, math.inf) > us / 1000:
                        raise ValueError('connection replacement outside timing interval')
                by_step[step].append(us)
            totals.append(sum(parts.values()))
            by_step['cycle'].append(totals[-1])
            if totals[-1] >= 100_000:
                slow[max(sorted(parts), key=parts.get)] += 1
        totals.sort()
        if (totals[-1]/1000 != row['max_ms'] or totals[(len(totals)*95-1)//100]/1000 != row['p95_ms']):
            raise ValueError('cycle times disagree with window')
    times = {}
    for step, values in sorted(by_step.items()):
        values.sort()
        n = len(values)
        times[step] = dict(n=n, p50=statistics.median(values)/1000, p95=values[(n*95-1)//100]/1000,
                           p99=values[(n*99-1)//100]/1000, maximum=values[-1]/1000)
    return dict(times_ms=times, largest_step_in_cycles_ge_100_ms=dict(slow))


def check(rows, cycles, interval, replace_every=0, signals=False, phases=False, research=False, focused=False):
    if (type(cycles) is not int or type(interval) is not int or not 8 <= cycles <= 36000 or cycles % 8
            or not 1000 <= interval <= 60000 or cycles * interval > 36_000_000 or not isinstance(rows, list)
            or type(replace_every) is not int or not 0<=replace_every<=cycles or replace_every%8
            or type(signals) is not bool or type(phases) is not bool or type(research) is not bool
            or type(focused) is not bool or research and not signals):
        raise ValueError('invalid workload')
    replacements = []
    seen, previous_events, previous_elapsed = 0, 0, -1
    window = max(8, (300000 // interval) // 8 * 8)
    for row in rows:
        if not isinstance(row, dict) or row.get('id') != 'soak':
            raise ValueError('invalid window')
        steps = row.get('n')
        expected_steps = 8 if not seen else min(window - seen % window, cycles - seen)
        if type(steps) is not int or steps <= 0 or steps != expected_steps:
            raise ValueError('incomplete window')
        seen += steps
        totals = row.get('counts')
        if (not isinstance(totals, dict) or 'Events' not in totals or
                any(type(value) is not int for value in totals.values())):
            raise ValueError('invalid counters')
        groups = seen // 8
        expected = dict(Iter=seen, Completed=groups*4, Stopped=groups*3, Images=groups*2, Rankings=groups,
                        EarlyStops=groups, Retries=groups*7, Reconnects=groups, Replays=groups)
        if set(totals) != expected.keys() | {'Events'} or any(totals.get(k) != n for k,n in expected.items()):
            raise ValueError('inconsistent lifecycle counts')
        if signals:
            if type(row.get('signals_sent')) is not int or row['signals_sent'] != groups*4:
                raise ValueError('invalid stop signal count')
        elif 'signals_sent' in row:
            raise ValueError('unexpected stop signal count')
        if research:
            # Socket zero subscribes initially and reconnects in groups 1, 4, 7, ...
            expected_results = dict(starts=1+(groups+2)//3, completions=groups, withdrawals=groups)
            observed = row.get('research')
            if (observed != expected_results or any(type(v) is not int for v in observed.values())):
                raise ValueError('inconsistent subscriptions, live completions or withdrawals')
        elif 'research' in row:
            raise ValueError('unexpected research samples')
        if focused:
            expected_focus = dict(visible=groups, hidden=groups, calls=groups*2,
                                  changes=groups*2, conflicts=groups*2)
            observed = row.get('focused')
            if observed != expected_focus or any(type(v) is not int for v in observed.values()):
                raise ValueError('unexpected memory exposure, change, conflict or model call count')
        elif 'focused' in row:
            raise ValueError('unexpected focused samples')
        # A 45ms answer may complete before its partial timer on a busy machine.
        if not 16*(steps//8) <= totals['Events']-previous_events <= 21*(steps//8):
            raise ValueError('unexpected event count')
        previous_events = totals['Events']
        if (any(type(row.get(k)) is not int or row[k] <= 0
                for k in ('db_bytes','heap_bytes','goroutines','db_connections','elapsed_s'))
                or any(type(row.get(k)) not in (float, int) or not math.isfinite(row[k])
                       for k in ('p95_ms','max_ms'))
                or row['db_connections'] != 1 or not 0 < row['p95_ms'] <= row['max_ms']
                or row['elapsed_s'] < previous_elapsed or row['elapsed_s'] + 1 < (seen-1)*interval/1000):
            raise ValueError('invalid timeline or resource values')
        previous_elapsed = row['elapsed_s']
        if replace_every:
            durations = row.get('replacements_ms')
            expected = seen//replace_every - (seen-steps)//replace_every
            if (not isinstance(durations, list) or len(durations)!=expected
                    or any(type(d) not in (int,float) or not math.isfinite(d) or not 0<d<=row['max_ms']
                           for d in durations)):
                raise ValueError('missing or invalid connection replacement')
            replacements.extend(durations)
        elif 'replacements_ms' in row:
            raise ValueError('unexpected connection fault')
    if seen != cycles:
        raise ValueError('incomplete workload')
    def median(field, group):
        return statistics.median(r[field] for r in group)
    width = max(1, len(rows)//4)
    result = dict(counts=rows[-1]['counts'], runtime_s=rows[-1]['elapsed_s'], windows=len(rows),
                median_window_p95_ms=median('p95_ms', rows), maximum_cycle_ms=max(r['max_ms'] for r in rows),
                resources={k:dict(first_quarter_median=median(k, rows[:width]),
                                  last_quarter_median=median(k, rows[-width:]), peak=max(r[k] for r in rows))
                           for k in ('heap_bytes','goroutines','db_bytes')})
    if replace_every:
        result['replacements'] = dict(count=len(replacements), median_ms=statistics.median(replacements),
                                      maximum_ms=max(replacements))
    if signals:
        result['signals_sent'] = rows[-1]['signals_sent']
    if research:
        result['research_counts'] = rows[-1]['research']
    if focused:
        result['focused_counts'] = rows[-1]['focused']
    if phases:
        result['breakdown'] = phase_report(rows, replace_every, research, focused)
    elif any('phases_us' in r for r in rows):
        raise ValueError('unexpected detailed timings')
    return result


def replay(folder):
    """Recompute windows and require the completed run's final checks."""
    info = json.loads((folder/'run.json').read_text(encoding='utf8'))
    required = {'schema', 'revision', 'cycles', 'interval_ms', 'platform', 'start_unix', 'upstream', 'sockets'}
    if (not isinstance(info, dict) or not required <= info.keys() <= required | {'signals', 'replace_every', 'phases', 'research', 'focused'}
            or type(info['schema']) is not int or info['schema'] != 1 or info['upstream'] != 'controlled'
            or type(info['sockets']) is not int or info['sockets'] != 3
            or type(info['start_unix']) is not int or info['start_unix'] <= 0
            or not isinstance(info['platform'], str) or not info['platform']
            or not isinstance(info['revision'], str)
            or not re.fullmatch(r'(?:[0-9a-f]{40}|[0-9a-f]{64}|unknown)', info['revision'])):
        raise ValueError('invalid run description')
    rows = [json.loads(line) for line in (folder/'samples.jsonl').read_text(encoding='utf8').splitlines()]
    result = check(rows, info['cycles'], info['interval_ms'], info.get('replace_every', 0),
                   info.get('signals', False), info.get('phases', False), info.get('research', False),
                   info.get('focused', False))
    saved = json.loads((folder/'summary.json').read_text(encoding='utf8'))
    # Compare the JSON representations so booleans cannot stand in for counts.
    combined = dict(**info, **result, passed=True)
    if json.dumps(combined, sort_keys=True) != json.dumps(saved, sort_keys=True):
        raise ValueError('summary does not match complete windows')
    return combined


def run(args):
    folder = args.output
    folder.mkdir(parents=True, exist_ok=False)
    info = dict(schema=1, revision=source_revision(), cycles=args.cycles, interval_ms=args.interval_ms,
                platform=sys.platform, start_unix=int(time.time()), upstream='controlled', sockets=3)
    if args.replace_every:
        info.update(replace_every=args.replace_every)
    if args.signals:
        info.update(signals=True)
    if args.research:
        info.update(research=True)
    if args.focused:
        info.update(focused=True)
    if args.phases:
        info.update(phases=True)
    (folder/'run.json').write_text(json.dumps(info, indent=2), encoding='utf8')
    env = clean_env()
    env.update(PA_SOAK_CYCLES=str(args.cycles), PA_SOAK_INTERVAL_MS=str(args.interval_ms))
    if args.replace_every:
        env['PA_SOAK_REPLACE_EVERY']=str(args.replace_every)
    if args.signals:
        env['PA_SOAK_SIGNALS']='1'
    if args.research:
        env['PA_SOAK_RESEARCH']='1'
    if args.focused:
        env['PA_SOAK_FOCUSED']='1'
    if args.phases:
        env['PA_SOAK_PHASES']='1'
    cmd = ['go', 'test', '-tags', 'evalperf', '-count=1', '-json',
           '-timeout', str(args.cycles*args.interval_ms//1000+240)+'s', '-run', '^'+TEST+'$', './internal/gateway']
    rows, passed, pending = [], False, []
    reason = ''
    with (folder/'samples.jsonl').open('x',encoding='utf8') as stream, subprocess.Popen(
            cmd, cwd=BACKEND, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
        try:
            for line in proc.stdout:
                event = json.loads(line)
                if event.get('Test') != TEST:
                    continue
                if event['Action'] == 'pass':
                    passed = True
                elif 'unexpected reply POST /v2/image-chats 429 ' in event.get('Output', ''):
                    reason = ' Image rate limit reached. Allow at least 3000 ms between cycles.'
                elif event['Action'] == 'output' and 'PA_PHASES ' in event.get('Output',''):
                    pending.append(json.loads(event['Output'].split('PA_PHASES ', 1)[1]))
                elif event['Action'] == 'output' and 'PA_EVAL ' in event.get('Output',''):
                    row = json.loads(event['Output'].split('PA_EVAL ', 1)[1])
                    if pending:
                        row['phases_us'], pending = pending, []
                    rows.append(row)
                    stream.write(json.dumps(row,ensure_ascii=True)+'\n')
                    stream.flush()
                    print('cycles',row['counts']['Iter'],'events',row['counts']['Events'],
                          'heap',row['heap_bytes'],'elapsed',row['elapsed_s'],flush=True)
            if proc.wait()!=0 or not passed or pending:
                raise RuntimeError('Soak test did not pass. Partial windows retained.' + reason)
        finally:
            if proc.poll() is None:
                proc.terminate()
    result = check(rows,args.cycles,args.interval_ms,args.replace_every,args.signals,args.phases,args.research,args.focused)
    (folder/'summary.json').write_text(json.dumps(dict(**info,**result, passed=True),indent=2)+'\n',encoding='utf8')
    print('passed',json.dumps(result),flush=True)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    paths = parser.add_mutually_exclusive_group(required=True)
    paths.add_argument('--replay', type=Path, help='Recheck a completed output directory, no other flags')
    paths.add_argument('--output', type=Path)
    parser.add_argument('--cycles',type=int,help='Positive multiple of 8 (default 16)')
    parser.add_argument('--phases', action='store_true', help='Record and reconcile each client wait in microseconds')
    parser.add_argument('--interval-ms',type=int,help='Interval in milliseconds (default 1000)')
    parser.add_argument('--signals', action='store_true',
                        help='Send an extra interrupt hint on one authenticated socket before each HTTPS stop')
    parser.add_argument('--research',action='store_true',
                        help='On the signal socket verify opted-in research updates, cancellation, withdrawal and rejoin')
    parser.add_argument('--focused',action='store_true',
                        help='Alternate recall and archive, check exact model input and consent on retries')
    parser.add_argument('--replace-every',type=int,
                        help='Discard the test SQLite connection during image generation every N cycles, multiple of 8')
    args=parser.parse_args()
    if args.replay:
        if args.signals or args.phases or args.research or args.focused or any(v is not None for v in (args.cycles, args.interval_ms, args.replace_every)):
            parser.error('Do not supply workload overrides during replay')
        print(json.dumps(replay(args.replay), indent=2))
        return
    if args.research and not args.signals:
        parser.error('--research requires --signals')
    if args.cycles is None:
        args.cycles = 16
    if args.interval_ms is None:
        args.interval_ms = 1000
    if args.replace_every is None:
        args.replace_every = 0
    if (not 8<=args.cycles<=36000 or args.cycles%8 or not 1000<=args.interval_ms<=60000
            or args.cycles*args.interval_ms>36_000_000):
        parser.error('At most 10 hours, with 1–60 seconds between cycles')
    if not 0<=args.replace_every<=args.cycles or args.replace_every%8:
        parser.error('Choose 0 (no faults) or a multiple of 8 no larger than the cycle count')
    if not within_image_rate(args.cycles, args.interval_ms):
        parser.error('The workload would exceed 12 image POSTs per minute including retries. '
                     'Use --interval-ms 3000 or limit a short run to 24 cycles.')
    run(args)


if __name__=='__main__':
    main()
