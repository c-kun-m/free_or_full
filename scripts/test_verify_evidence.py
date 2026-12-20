"""Check independent evidence replay with small artificial artifacts."""
import hashlib
from copy import deepcopy
import json
from pathlib import Path
import tempfile
import unittest

from eval_archive import analyze, fixtures
from evalkit import archive_budget
from test_eval_archive import example
from verify_evidence import (HOSTS, distribution, followup, manifest, mixed_archive, pacing_failure,
                             paired, paired_inference)


def write_pairs(folder):
    profile = dict(mode='original', legacy=dict(journal='wal', initial=1, synchronous=1),
                   native=dict(journal='wal', initial=2, synchronous=2))
    result = dict(connections=50, rounds=10, unit='ms', persistence=profile)
    samples = {h: [dict(first=[2]*50, cancelled=[2 if h == 'legacy' else 3]*50)]*2 for h in HOSTS}
    for i in range(1, 11):
        run = dict(round=i, sequence=list(HOSTS if i % 2 else HOSTS[::-1]), samples=samples,
                   persistence=profile)
        (folder / f'round-{i:02}.json').write_text(json.dumps(run), encoding='utf8')
    for key, b in [('first', 2), ('cancelled', 3)]:
        old = dict(n=100, p50=2, p95=2, max=2)
        new = dict(n=100, p50=b, p95=b, max=b)
        result[key] = dict(perRound=[dict(round=i, legacy=old, native=new) for i in range(1, 11)],
                           pooled=dict(legacy=dict(old, n=1000, p99=2), native=dict(new, n=1000, p99=b)),
                           medianP95=dict(legacy=2, native=b, deltaMs=b-2, relative=b/2-1),
                           medianPairedDeltaMs=b-2, roundsWithin10Percent=10 if b == 2 else 0,
                           within10Percent=b == 2)
    (folder/'summary.json').write_text(json.dumps(result), encoding='utf8')


class EvidenceTests(unittest.TestCase):
    def test_rate_limit_failures_cannot_be_silently_replaced_with_successes(self):
        phases = [json.dumps(dict(Output='soak_test.go:400: PA_PHASES '+json.dumps([i, {}])))
                  for i in range(1, 27)]
        error = json.dumps(dict(Output='soak_test.go:395: unexpected reply POST /v2/image-chats 429 <nil>'))
        failure = json.dumps(dict(Action='fail'))
        self.assertEqual(pacing_failure(phases+[error, failure]), 27)
        for bad in (phases[1:]+[error, failure], phases+[error.replace('429','500'), failure],
                    phases+[error, json.dumps(dict(Action='pass'))], phases+[failure], []):
            with self.assertRaises(ValueError):
                pacing_failure(bad)

    def test_followup_checks_raw_answers_and_detects_composite_clock_errors(self):
        rows = []
        times = dict(partialMs=50, ackMs=2, submitGapMs=0, nextMs=40, stopToNextMs=42, completeMs=40)
        for i in range(40):
            pair = 1+i//2
            rows.append(dict(pair=pair, signal=(pair+i%2)%2==0, partialVersion=2, stopVersion=3,
                             answer=str(730+pair), correct=True, stable=True, partialChars=4,
                             completeAtFirstRead=True, **times))
        summary = dict(correct=20, completeAtFirstRead=20,
                       **{k: dict(n=20, p50=x, p95=x, max=x) for k, x in times.items()})
        run = dict(schema=1, model='qwen3-vl:2b-instruct', warmupPairs=1, binarySha256='a'*64,
                   rows=rows, summary=dict(http=summary, signal=summary))
        self.assertEqual(len(followup(run)), 40)
        for patch in [dict(answer='wrong'), dict(stable=False), dict(ackMs=True), dict(pair=True),
                      dict(stopVersion=2), dict(signal=0), dict(stopToNextMs=45), dict(partialChars=0)]:
            with self.subTest(patch=patch), self.assertRaises(ValueError):
                bad = deepcopy(run)
                bad['rows'][0].update(patch)
                followup(bad)

    def test_gpu_warmup_requires_timing_and_ranked_answers_in_counterbalanced_order(self):
        models = [dict(name=n, size=1, vram=1) for n in ('qwen3-vl:2b-instruct','qwen3-embedding:0.6b')]
        lines = ['iOS inference count firstMs=10 completeMs=10 status=succeeded route=none',
                 'iOS inference book firstMs=12 completeMs=13 status=succeeded route=reranked',
                 'iOS inference afterText stopMs=9 status=cancelled']
        rows = []
        for i in range(8):
            warm = i%4 in (1,2)
            item = dict(trial=i+1, warm=warm, status='pass', models=models, lines=lines)
            if warm:
                item.update(probe=dict(synthetic_image=True, chat_ms=3,
                            ranking=dict(first_ms=2, chat_recheck_ms=1, recheck_ms=1, budget_ms=1200)))
            rows.append(item)
        with tempfile.TemporaryDirectory() as tmp:
            f = Path(tmp)/'test.jsonl'
            def save():
                f.write_text(''.join(json.dumps(q)+'\n' for q in rows), encoding='utf8')
                return paired_inference(f)
            self.assertEqual(save()['prepared'], dict(imageMs=10, bookMs=13, stopMs=9, prepareMs=7))
            rows[1]['warm'] = False
            with self.assertRaises(ValueError):
                save()
            rows[1]['warm'] = True
            lines[1] = lines[1].replace('reranked', 'fallback')
            with self.assertRaises(ValueError):
                save()

    def test_budget_uses_the_median_of_full_runs_and_every_original_answer(self):
        reports = [analyze(example(True), True) for _ in range(3)]
        questions = {q['id']: q for q in fixtures()[0]}
        for run, ms, used in zip(reports, (1, 3.5, 80), (100, 401, 204)):
            result = run['summary']['hybrid']
            result['lookup_ms']['p95'] = ms
            result['input']['tokens'] = used
        result = archive_budget.method_stats('hybrid', reports, questions)
        self.assertEqual((result['p95'], result['input']), (3.5, 204))
        self.assertEqual(result['passes'], [88, 88, 88])
        self.assertEqual([len(batch) for batch in result['snippets']], [88, 88, 88])
        for issue in ('duplicate', 'missing', 'truncated'):
            bad = deepcopy(reports)
            if issue == 'truncated':
                bad[2]['summary']['hybrid']['truncated'] = 1
            else:
                row = next(x for x in bad[0]['rows'] if x['variant'] == 'hybrid')
                if issue == 'missing':
                    bad[0]['rows'].remove(row)
                else:
                    bad[0]['rows'].append(row)
            with self.subTest(issue=issue), self.assertRaises(ValueError):
                archive_budget.method_stats('hybrid', bad, questions)

    def test_budget_page_escapes_generated_html_and_refuses_nan(self):
        value = {'output': '</script><div>&@@data@@'}
        page = archive_budget.render(value).decode()
        self.assertEqual(page.count('</script>'), 1)
        self.assertNotIn(value['output'], page)
        self.assertEqual(json.loads(page.split('const db=', 1)[1].split(';\n', 1)[0]), value)
        with self.assertRaises(ValueError):
            archive_budget.render({'n': float('nan')})

    def test_shared_experiments_require_actual_grades_and_complete_usage_receipts(self):
        run = analyze(example(True), True)
        run.update(answers=True, source='b'*40)
        self.assertEqual(mixed_archive(run), 616)
        for error in ('missing', 'support', 'usage', 'order'):
            bad = deepcopy(run)
            if error == 'missing':
                bad['rows'].pop()
            elif error == 'support':
                bad['summary']['default']['supported'] += 1
            elif error == 'usage':
                bad['rows'][0]['chat']['input_tokens'] += 1
            else:
                bad['rows'].reverse()
            with self.subTest(error=error), self.assertRaises(ValueError):
                mixed_archive(bad)

    def test_nearest_rank_not_interpolated_across_slow_outliers(self):
        samples = list(range(1000, 0, -1))
        self.assertEqual(distribution(samples), dict(n=1000, p50=500, p95=950, p99=990, max=1000))
        self.assertNotIn('p99', distribution(samples[:100]))

    def test_failing_target_is_a_valid_measurement(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_pairs(root)
            data = paired(root, False)
            self.assertTrue(data['first']['within10Percent'])
            self.assertFalse(data['cancelled']['within10Percent'])
            with self.assertRaises(ValueError):
                paired(root, True)
            file = root/'summary.json'
            base = json.loads(file.read_bytes())
            for key, value in [('within10Percent', True), ('within10Percent', 0), ('roundsWithin10Percent', 1)]:
                changed = dict(base, cancelled=dict(base['cancelled'], **{key: value}))
                file.write_text(json.dumps(changed), encoding='utf8')
                with self.assertRaises(ValueError):
                    paired(root, False)

    def test_rejects_round_order_drift_incomplete_or_invalid_raw_samples(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_pairs(root)
            path = root/'round-02.json'
            original = path.read_bytes()
            for problem in ('order', 'missing', 'boolean', 'outlier', 'persistence'):
                with self.subTest(problem=problem):
                    obj = json.loads(original)
                    sample = obj['samples']['native'][0]['cancelled']
                    if problem == 'order':
                        obj['sequence'].reverse()
                    elif problem == 'missing':
                        sample.pop()
                    elif problem == 'boolean':
                        sample[13] = True
                    elif problem == 'outlier':
                        sample[-1] = 300
                    else:
                        obj['persistence']['legacy']['synchronous'] = 2
                    path.write_text(json.dumps(obj), encoding='utf8')
                    with self.assertRaises(ValueError):
                        paired(root, False)

    def test_manifest_checks_every_file_and_rejects_unsafe_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            index = root/'SHA256SUMS.txt'
            app = root/'data/sample.json'
            app.parent.mkdir()
            app.write_bytes(b'[]')
            digest = hashlib.sha256(app.read_bytes()).hexdigest()
            entry = digest + '  data/sample.json\n'
            index.write_text(entry, encoding='utf8')
            self.assertEqual(manifest(root), 1)
            for text in ['', entry*2, entry + digest + '  ../file', digest + '  other.json']:
                index.write_text(text, encoding='utf8')
                with self.assertRaises(ValueError):
                    manifest(root)
            index.write_text(entry, encoding='utf8')
            app.write_bytes(b'{}')
            with self.assertRaises(ValueError):
                manifest(root)


if __name__ == '__main__':
    unittest.main()
