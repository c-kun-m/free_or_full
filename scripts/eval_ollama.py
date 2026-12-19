#!/usr/bin/env python3
"""Opt-in benchmark of an installed, trusted offline Ollama using synthetic data.

Uses the same Go handlers, cases and registered graders as eval_local_features.
The benchmark runs Go tests and never starts or reconfigures the model daemon.
"""
import argparse
import json
import math
from pathlib import Path
import re

from eval_local_features import (SETS, cases_for, execution_failed, memory_report,
                                 vision_report)
from evalkit.runtime import go_test, source_revision


def local_name(value):
    if (not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9._:/-]{0,99}', value) or '..' in value
            or '://' in value or 'cloud' in value.lower() or value.lower().startswith('sk-')):
        raise argparse.ArgumentTypeError('expected one explicitly installed local model tag')
    return value


def duration(x):
    return type(x) in (float, int) and math.isfinite(x) and x > 0


def tokens(value):
    if value is not None and (type(value) is not int or value < 0):
        raise ValueError('invalid local usage')
    return value


def inspect_trial(row, index, image):
    sample = row.pop('native')
    if (not isinstance(sample, dict) or sample.get('invalid') is not False
            or not isinstance(sample.get('evidence'), list) or len(sample['evidence']) > 4
            or any(not isinstance(t, str) or not t for t in sample['evidence'])
            or type(sample.get('jpeg_bytes')) is not int or not 0 <= sample['jpeg_bytes'] <= 768*1024
            or row['terminal'] not in ('succeeded','failed') or not isinstance(row['output'], str)
            or type(row['first_ms']) not in (int,float) or not duration(row['complete_ms'])
            or not 0 <= row['first_ms'] <= row['complete_ms']):
        raise ValueError('invalid synthetic trial')
    chat = sample['chat']
    row.update(evidence=sample['evidence'], jpeg_bytes=sample['jpeg_bytes'])
    if image and (sample['rank'] is not None or row['evidence']) or not image and row['jpeg_bytes']:
        raise ValueError('unexpected image or memory crossing')
    if chat is None:
        if row['terminal'] != 'failed' or row['jpeg_bytes'] or row['evidence']:
            raise ValueError('missing dispatch')
        row.update(not_dispatched=True, input_tokens=None, output_tokens=None, finish='no_dispatch')
    else:
        if (type(chat.get('count')) is not int or chat['count'] != 1 or not duration(chat.get('elapsed_ms'))
                or image != bool(row['jpeg_bytes'])):
            raise ValueError('invalid chat observation')
        row.update(input_tokens=tokens(chat.get('input_tokens')), output_tokens=tokens(chat.get('output_tokens')),
                   cached_input_tokens=tokens(chat.get('cached_input_tokens')), inference_ms=chat['elapsed_ms'],
                   finish=chat.get('finish', 'missing'))
    if execution_failed(row):
        row.update(status='fail', failure_at='execution')
    rank = sample['rank']
    if rank is not None:
        return dict(before_answer=index, count=rank['count'], input_tokens=tokens(rank.get('input_tokens')),
                    inference_ms=rank['elapsed_ms'])


def run_trials(model, embedding=None, group='development', *, archive=False):
    model = local_name(model)
    env = {'PA_NATIVE_TRIAL':'offline-synthetic-only', 'PA_NATIVE_CHAT': model}
    if embedding is None:
        test, n = 'TestLocalFeatureVision', 12
    else:
        env['PA_NATIVE_RANK'] = local_name(embedding)
        if archive:
            env['PA_EVAL_ARCHIVE'] = 'same-owner'
        test, n = SETS[group][1], len(cases_for(group))*2
    result = go_test([test], ['gateway'], session=env, timeout=1800)
    rows = result['events']
    if (result['exit'] or result['parse_errors'] or len(rows) != n
            or result['tests'].get(test, {}).get('status') != 'pass'
            or any(result['tests'].get(row['test'], {}).get('status') != 'pass' for row in rows)):
        raise RuntimeError(f"incomplete trial set, code={result['exit']}, received={len(rows)}, expected={n}")
    batches = []
    for i, row in enumerate(rows):
        batch = inspect_trial(row, i, embedding is None)
        if batch is not None:
            batches.append(batch)
    report = (vision_report(rows, None) if embedding is None else
              memory_report(group, rows, batches, None, None, native=True, archive=archive))
    report['usage_gaps'] = dict(
        missing_generation_usage=sum(row['input_tokens'] is None or row['output_tokens'] is None for row in rows),
        missing_embedding_usage=sum(b['input_tokens'] is None for b in batches),
        not_dispatched=sum(bool(row.get('not_dispatched')) for row in rows))
    return report


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--confirm-offline', action='store_true',
                   help='I verified the trusted, offline-only daemon on 127.0.0.1:11434')
    p.add_argument('--model', type=local_name, required=True, help='Local chat model tag')
    p.add_argument('--vision', action='store_true', help='Send 12 fixed synthetic images to this model')
    p.add_argument('--embedding', type=local_name, help='Also compare retrieval using this local embedding tag')
    p.add_argument('--cohort', choices=SETS, default='development')
    p.add_argument('--archive', action='store_true', help='Seed 768 older notes per device before the memory trials')
    p.add_argument('--output', type=Path, required=True)
    args = p.parse_args()
    if (not args.confirm_offline or not (args.vision or args.embedding)
            or not args.embedding and (args.archive or args.cohort != 'development')):
        p.error('Confirm offline mode and choose --vision and/or --embedding. Cohorts are for memory trials.')
    if args.output.exists() or args.output.suffix != '.json':
        p.error('Choose an unused JSON path')
    report = dict(schema=1, source=source_revision(), model=args.model, embedding=args.embedding,
                  transport='Go httptest with authentication, local Ollama, production generation settings')
    if args.vision:
        report['vision'] = run_trials(args.model)
    if args.embedding:
        report['memory'] = run_trials(args.model, args.embedding, args.cohort, archive=args.archive)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.open('x', encoding='utf8') as f:
        json.dump(report, f, indent=2, ensure_ascii=False, allow_nan=False)
        f.write('\n')
    for kind in ('vision', 'memory'):
        if kind in report:
            rows = report[kind]['rows']
            print(kind, sum(r['status']=='pass' for r in rows), '/', len(rows), report[kind]['usage_gaps'])


if __name__ == '__main__':
    main()
