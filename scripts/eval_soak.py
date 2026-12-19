#!/usr/bin/env python3
"""Exercise one test-only HTTPS/WSS server continuously. No device, cloud or personal data."""
import argparse
import json
import math
from pathlib import Path
import statistics
import subprocess
import sys
import time

from evalkit.runtime import BACKEND, clean_env, source_revision

TEST = 'TestGatewaySoak'


def check(rows, cycles, interval, replace_every=0, signals=False):
    if (type(cycles) is not int or type(interval) is not int or not 8 <= cycles <= 36000 or cycles % 8
            or not 1000 <= interval <= 60000 or cycles * interval > 36_000_000 or not isinstance(rows, list)
            or type(replace_every) is not int or not 0<=replace_every<=cycles or replace_every%8
            or type(signals) is not bool):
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
    return result


def run(args):
    folder = args.output
    folder.mkdir(parents=True, exist_ok=False)
    info = dict(schema=1, revision=source_revision(), cycles=args.cycles, interval_ms=args.interval_ms,
                platform=sys.platform, start_unix=int(time.time()), upstream='controlled', sockets=3)
    if args.replace_every:
        info.update(replace_every=args.replace_every)
    if args.signals:
        info.update(signals=True)
    (folder/'run.json').write_text(json.dumps(info, indent=2), encoding='utf8')
    env = clean_env()
    env.update(PA_SOAK_CYCLES=str(args.cycles), PA_SOAK_INTERVAL_MS=str(args.interval_ms))
    if args.replace_every:
        env['PA_SOAK_REPLACE_EVERY']=str(args.replace_every)
    if args.signals:
        env['PA_SOAK_SIGNALS']='1'
    cmd = ['go', 'test', '-tags', 'evalperf', '-count=1', '-json',
           '-timeout', str(args.cycles*args.interval_ms//1000+240)+'s', '-run', '^'+TEST+'$', './internal/gateway']
    rows, passed = [], False
    with (folder/'samples.jsonl').open('x',encoding='utf8') as stream, subprocess.Popen(
            cmd, cwd=BACKEND, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
        try:
            for line in proc.stdout:
                event = json.loads(line)
                if event.get('Test') != TEST:
                    continue
                if event['Action'] == 'pass':
                    passed = True
                elif event['Action'] == 'output' and 'PA_EVAL ' in event.get('Output',''):
                    row = json.loads(event['Output'].split('PA_EVAL ', 1)[1])
                    rows.append(row)
                    stream.write(json.dumps(row,ensure_ascii=True)+'\n')
                    stream.flush()
                    print('cycles',row['counts']['Iter'],'events',row['counts']['Events'],
                          'heap',row['heap_bytes'],'elapsed',row['elapsed_s'],flush=True)
            if proc.wait()!=0 or not passed:
                raise RuntimeError('soak test did not pass, partial windows retained')
        finally:
            if proc.poll() is None:
                proc.terminate()
    result = check(rows,args.cycles,args.interval_ms,args.replace_every,args.signals)
    (folder/'summary.json').write_text(json.dumps(dict(**info,**result, passed=True),indent=2)+'\n',encoding='utf8')
    print('passed',json.dumps(result),flush=True)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cycles',type=int,default=16,help='Positive multiple of 8')
    parser.add_argument('--interval-ms',type=int,default=1000)
    parser.add_argument('--signals', action='store_true',
                        help='Send an extra interrupt hint on one authenticated socket before each HTTPS stop')
    parser.add_argument('--replace-every',type=int,default=0,
                        help='Discard the test SQLite connection during image generation every N cycles, multiple of 8')
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    if (not 8<=args.cycles<=36000 or args.cycles%8 or not 1000<=args.interval_ms<=60000
            or args.cycles*args.interval_ms>36_000_000):
        parser.error('At most 10 hours, with 1–60 seconds between cycles')
    if not 0<=args.replace_every<=args.cycles or args.replace_every%8:
        parser.error('Choose 0 (no faults) or a multiple of 8 no larger than the cycle count')
    run(args)


if __name__=='__main__':
    main()
