#!/usr/bin/env python3
"""Flag responses to the fixed I01/I02 chart tasks for textual review.

This command reads existing local model reports. It cannot post an expense,
send an image, or replace an original grade with a passing grade.
"""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re

from evalkit.calibration import grade
from evalkit.chart_audit import audit_chart
from evalkit.grading import normalize
from evalkit.paired_memory import load_file

CHARTS = ('I01', 'I02')
RANKS = {'餐饮': 1, '日用': 2, '交通': 3}
RANK = re.compile(r'(餐饮|日用|交通)(?:的|类别|类|条形图|条形|柱子|柱高|支出|金额){0,6}'
                  r'(?:位居|排名|排在|排|为|是)?(最高|第一|第1|次之|第二|第2|第三|第3|最低|垫底)')
POSITION = {'最高': 1, '第一': 1, '第1': 1, '次之': 2, '第二': 2, '第2': 2, '第三': 3, '第3': 3, '最低': 3, '垫底': 3}
IMPRECISE = re.compile(r'(?:无法|不能|难以|没法)(?:得出|给出|判断|知道|计算|确定)'
                       r'(?:其|任何)?(?:精确|准确|确切)的?(?:金额|差值|差额)')
# Alert on a plausible extra comparison only when the operands and entire
# equation are present. This does not decide which category a pronoun means.
EXTRA = re.compile(r'日用[^。\n]{0,36}?(?<![\d.])(?:42元?-30元?=12|30元?-18元?=12)(?![\d.])')
DIGEST_KEYS = ('trial', 'case', 'attempt', 'answerSha256')


def inspect_answer(case, answer):
    if case not in CHARTS or not isinstance(answer, str) or not answer.strip() or len(answer) > 20000:
        raise ValueError('Need one complete answer to a registered chart')
    readings = grade(case, answer), audit_chart(case, answer)
    primary, second = (reading['status'] for reading in readings)
    reasons = []
    if primary != second:
        reasons.append('disagree')
    elif primary not in ('pass', 'fail'):
        reasons.append('undecided')
    text = re.sub(r'["“”‘’「」]', '', normalize(answer))
    if any(RANKS[label] != POSITION[value] for label, value in RANK.findall(text)):
        reasons.append('rank')
    if case == 'I01':
        if IMPRECISE.search(text):
            reasons.append('precision')
        if '24' in text and '交通' in text and EXTRA.search(text):
            reasons.append('extra_equation')
        # Both readers share some phrase-matching rules. A fully specified
        # comparison can lose the association between a label and its value
        # because they appear in separate sentences. Do not auto-accept it.
        if (primary == second == 'fail' and '餐饮' in text and '交通' in text
                and {'42', '18', '24'} <= set(re.findall(r'(?<![\d.])\d+(?![\d.])', text))
                and all(not r['critical'] and not r['breakdown']['类别和值']
                        and r['breakdown']['关系'] for r in readings)):
            reasons.append('binding')
    return dict(answerSha256=hashlib.sha256(answer.encode('utf8')).hexdigest(),
                primary=primary, second=second, reasons=reasons, action='review' if reasons else primary)


def trials(paths):
    result = []
    seen = set()
    for index, path in enumerate(paths, 1):
        report, _ = load_file(path)
        rows = {}
        for entry in report['vision']['rows']:
            case = entry['id']
            if case in ('V01', 'V02'):
                continue
            n = entry['attempt']
            if (type(n) is not int or n < 1 or (case, n) in rows or entry['terminal'] != 'succeeded'):
                raise ValueError('Invalid or missing generation')
            item = inspect_answer(case, entry['output'])
            if (entry.get('status', item['primary']) != item['primary']
                    or entry.get('second_read', {}).get('status', item['second']) != item['second']):
                raise ValueError('A published verdict could not be reproduced')
            rows[case, n] = entry
            result.append(dict(trial=index, case=case, attempt=n, **item))
        expected = {(key, n+1) for key in CHARTS for n in range(len(rows)//2)}
        if not rows or set(rows) != expected:
            raise ValueError('Include both chart tasks with matching attempt numbers')
        signature = hashlib.sha256(json.dumps([rows[k] for k in sorted(rows)], sort_keys=True).encode()).digest()
        if signature in seen:
            raise ValueError('Duplicate trial')
        seen.add(signature)
    if not result:
        raise ValueError('No chart samples')
    return result


def summarize(rows, observations=None):
    queue = [r for r in rows if r['action'] == 'review']
    summary = dict(samples=len(rows), review=len(queue),
                   reasons=dict(Counter(reason for row in queue for reason in row['reasons'])))
    if observations is None:
        return summary
    labels = {}
    for note in observations:
        key = tuple(note[k] for k in DIGEST_KEYS)
        if (key in labels or type(note['attempt']) is not int or type(note['trial']) is not int
                or note['observation'] not in ('pass', 'fail', 'review')):
            raise ValueError('Invalid observation')
        labels[key] = note['observation']
    matched = Counter()
    for row in rows:
        expected = labels.pop(tuple(row[k] for k in DIGEST_KEYS), None)
        if expected is None:
            raise ValueError('Different answer or missing observation')
        for name in ('primary', 'second', 'action'):
            matched[name] += int(row[name] == expected)
        if row['action'] != 'review':
            matched['automatic'] += int(row['action'] == expected)
    if labels:
        raise ValueError('Unexpected observations')
    summary.update(primaryMatch=matched['primary'], secondMatch=matched['second'],
                   automatic=len(rows)-len(queue), automaticMatch=matched['automatic'])
    return summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('runs', nargs='+', type=Path, help='Vision reports in execution order')
    parser.add_argument('--observations', type=Path, help='Optional judgments bound to the exact response text')
    args = parser.parse_args()
    try:
        rows = trials(args.runs)
        labels = load_file(args.observations)[0]['labels'] if args.observations else None
        print(json.dumps(dict(summary=summarize(rows, labels), rows=rows), indent=2, allow_nan=False))
    except (ValueError, TypeError, LookupError, OSError, AttributeError, RecursionError) as exc:
        parser.error('Incomplete or inconsistent chart data. ' + type(exc).__name__)


if __name__ == '__main__':
    main()
