#!/usr/bin/env python3
"""Exercise one test-only HTTPS/WSS server continuously. No device, cloud or personal data."""
import argparse
import json
from pathlib import Path
import statistics
import subprocess
import sys
import time

from evalkit.runtime import BACKEND, clean_env, source_revision

TEST = 'TestGatewaySoak'


def check(rows, cycles, interval):
    seen, previous_events = 0, 0
    for row in rows:
        steps = row['n']
        if type(steps) is not int or steps <= 0 or steps % 8 != 0 or row.get('id') != 'soak':
            raise ValueError('incomplete window')
        seen += steps
        totals = row['counts']
        if any(type(value) is not int for value in totals.values()):
            raise ValueError('invalid counters')
        groups = seen // 8
        expected = dict(Iter=seen, Completed=groups*4, Stopped=groups*3, Images=groups*2, Rankings=groups,
                        EarlyStops=groups, Retries=groups*7, Reconnects=groups, Replays=groups)
        if any(totals.get(k) != n for k,n in expected.items()):
            raise ValueError('inconsistent lifecycle counts')
        # A 45ms answer may complete before its partial timer on a busy machine.
        if not 16*(steps//8) <= totals['Events']-previous_events <= 21*(steps//8):
            raise ValueError('unexpected event count')
        previous_events = totals['Events']
        if (row['db_connections'] != 1 or not 0 < row['p95_ms'] <= row['max_ms']
                or any(row[k] <= 0 for k in ('db_bytes', 'heap_bytes', 'goroutines'))
                or row['elapsed_s'] + 1 < (seen-1)*interval/1000):
            raise ValueError('invalid timeline or resource values')
    if seen != cycles:
        raise ValueError('incomplete workload')
    def median(field, group):
        return statistics.median(r[field] for r in group)
    width = max(1, len(rows)//4)
    return dict(counts=rows[-1]['counts'], runtime_s=rows[-1]['elapsed_s'], windows=len(rows),
                median_window_p95_ms=median('p95_ms', rows), maximum_cycle_ms=max(r['max_ms'] for r in rows),
                resources={k:dict(first_quarter_median=median(k, rows[:width]),
                                  last_quarter_median=median(k, rows[-width:]), peak=max(r[k] for r in rows))
                           for k in ('heap_bytes','goroutines','db_bytes')})


def run(args):
    folder = args.output
    folder.mkdir(parents=True, exist_ok=False)
    info = dict(schema=1, revision=source_revision(), cycles=args.cycles, interval_ms=args.interval_ms,
                platform=sys.platform, start_unix=int(time.time()), upstream='controlled', sockets=3)
    (folder/'run.json').write_text(json.dumps(info, indent=2), encoding='utf8')
    env = clean_env()
    env.update(PA_SOAK_CYCLES=str(args.cycles), PA_SOAK_INTERVAL_MS=str(args.interval_ms))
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
    result = check(rows,args.cycles,args.interval_ms)
    (folder/'summary.json').write_text(json.dumps(dict(**info,**result, passed=True),indent=2)+'\n',encoding='utf8')
    print('passed',json.dumps(result),flush=True)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--cycles',type=int,default=16,help='Positive multiple of 8')
    parser.add_argument('--interval-ms',type=int,default=1000)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args()
    if (not 8<=args.cycles<=36000 or args.cycles%8 or not 1000<=args.interval_ms<=60000
            or args.cycles*args.interval_ms>36_000_000):
        parser.error('At most 10 hours, with 1–60 seconds between cycles')
    run(args)


if __name__=='__main__':
    main()
