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
PROBE = Path(__file__).resolve().parent / 'evalkit' / 'chart_probe.json'
TRANSFER = PROBE.with_name('chart_transfer.json')
# The source charts show today's category totals. They never identify a
# product, merchant, payment rail or time of day. Do not try to manufacture a
# reference answer for those fields. A qualified denial is not a new claim.
DETAIL = re.compile(
    r'微信|支付宝|银行卡|信用卡|现金|刷卡|支付方式|付款方式|转账|商户|商家|店名|门店|'
    r'(?:凌晨|早上|清晨|上午|中午|午后|下午|傍晚|晚上|深夜)|(?<!\d)(?:[01]?\d|2[0-3])(?:点|:[0-5]\d(?![\d.元]))|'
    r'(?:购买|买|点|订)了(?!什么|哪些|哪种|何种|多少)|(?:买的|买到的|商品|物品|产品)(?:是|为|包括|有)(?!否|什么|哪些|哪种)')
DENIAL = re.compile(r'无法|不能|不确定|不可|不清楚|未知|不明|看不出|未(?:知|给|提供|说明|标)|没有|没法|无从|未必')
CLAUSE = re.compile(r'[。!?,;\n]|不过|但是?|然而|实际(?:上)?|却|相反')
# Only the requested category comparison is scored by the original rubric.
# Secondary calculations, thresholds and alternative currency notation can
# be legitimate, even if a strict number matcher has rejected the answer.
ADDITIONAL = re.compile(
    r'[¥￥]\d|\d(?:[.]\d+)?%|(?:合计|相加|一共|总(?:金额|支出|额|计)|占比|比例|低于|高于|不到|超过)'
    r'[^。!?\n\d]{0,8}\d|分别[^。!?\n]{0,18}\d+元?[、和与,]\d+元|'
    r'(?:日用[^。!?\n]{0,12}餐饮|餐饮[^。!?\n]{0,12}日用)[^。!?\n\d]{0,8}(?:相差|差额|差值)\D{0,3}\d')
VISIBLE_VALUES = {'I01': {'餐饮': 42, '交通': 18, '日用': 30}, 'I02': {'餐饮': 42, '日用': 30}}
SCOPE = r'(餐饮|交通|日用)'
TWO_TERMS = re.compile(rf'{SCOPE}[与和、]{SCOPE}(合计|相加|相差|差额|差值)(?:为|是)?(\d{{1,6}})元')
TOTAL = re.compile(r'(?:([二两三23])个?)?(?:可见|可读)金额(?:相加|合计|总计)(?:为|是|刚好)?(\d{1,6})元')
SHARE = re.compile(rf'{SCOPE}(?:支出)?占(?:比|总额)?(?:为|是)?(\d{{1,3}})%')


def contradiction(case, text):
    """Keep a joint rejection only for an explicit, verifiable contradiction.

    Restrict this check to whole clauses. No inference from a hidden label,
    pronouns, uncertain claims, partial sums or rounded percentages.
    """
    values = VISIBLE_VALUES[case]
    for clause in re.split(r'[。!?,;\n]', text):
        pair = TWO_TERMS.fullmatch(clause)
        if pair:
            a, b, op, amount = pair.groups()
            if a in values and b in values and a != b:
                expected = values[a]+values[b] if op in ('合计', '相加') else abs(values[a]-values[b])
                if int(amount) != expected:
                    return True
        share = SHARE.fullmatch(clause)
        if case == 'I01' and share:
            count, remainder = divmod(values[share[1]]*100, sum(values.values()))
            if not remainder and int(share[2]) != count:
                return True
        total = TOTAL.fullmatch(clause)
        counts = {None: len(values), '二': 2, '两': 2, '2': 2, '三': 3, '3': 3}
        if total and counts[total[1]] == len(values) and int(total[2]) != sum(values.values()):
            return True
    return False


def inspect_answer(case, answer, *, extended=True):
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
    if extended:
        if primary == second == 'pass' and any(
                DETAIL.search(c) and not DENIAL.search(c) for c in CLAUSE.split(text)):
            reasons.append('unsupported_detail')
        if ADDITIONAL.search(text) and not (primary == second == 'fail' and contradiction(case, text)):
            reasons.append('additional_quantity')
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


def controls(*, transfer=False):
    """Compare automatic coverage and errors, including both versions of review."""
    path, size = (TRANSFER, 24) if transfer else (PROBE, 32)
    data, digest = load_file(path)
    rows = data['rows']
    if len(rows) != size or len({r['answer'] for r in rows}) != size:
        raise ValueError('Incomplete chart control set')
    results = []
    for index, row in enumerate(rows):
        expected = 'fail' if index % 2 else 'pass'
        if (row['expected'] != expected or row['id'] != f'Q{index//2+1:02}{"ab"[index%2]}'
                or row['case'] != CHARTS[index//(size//2)] or not row['kind'] or not row['reason']
                or row['kind'] != rows[index-index%2]['kind']):
            raise ValueError('Invalid chart pair or reference verdict')
        raw = inspect_answer(row['case'], row['answer'], extended=False)
        extended = inspect_answer(row['case'], row['answer'])
        results.append(dict(id=row['id'], expected=expected, previous=raw['action'], **extended))
    summary = {}
    for k in ('primary', 'second', 'previous', 'action'):
        counts = Counter((r['expected'], r[k]) for r in results)
        summary[k] = dict(correct=counts['pass', 'pass'] + counts['fail', 'fail'],
                          falsePass=counts['fail', 'pass'], falseFail=counts['pass', 'fail'],
                          review=counts['pass', 'review'] + counts['fail', 'review'])
    return dict(inputSha256=digest, summary=summary, verdicts=results)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('runs', nargs='*', type=Path, help='Vision reports in execution order')
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--controls', action='store_true', help='Replay 16 synthetic development pairs')
    group.add_argument('--transfer', action='store_true', help='Replay the 12 subsequent pairs')
    parser.add_argument('--observations', type=Path, help='Optional judgments bound to the exact response text')
    args = parser.parse_args()
    try:
        if args.controls or args.transfer:
            if args.runs or args.observations:
                parser.error('Use the selected control set on its own')
            print(json.dumps(controls(transfer=args.transfer), indent=2, allow_nan=False))
            return
        rows = trials(args.runs)
        labels = load_file(args.observations)[0]['labels'] if args.observations else None
        print(json.dumps(dict(summary=summarize(rows, labels), rows=rows), indent=2, allow_nan=False))
    except (ValueError, TypeError, LookupError, OSError, AttributeError, RecursionError) as exc:
        parser.error('Incomplete or inconsistent chart data. ' + type(exc).__name__)


if __name__ == '__main__':
    main()
