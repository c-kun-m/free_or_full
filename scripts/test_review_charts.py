"""Review routes for synthetic charts, independent of model invocation."""
from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
import json

from evalkit.calibration import VISIBLE, OBSCURED
from evalkit.chart_cases import labelled
from review_charts import PROBE, TRANSFER, controls, contradiction, inspect_answer, summarize, trials


class ChartReviewTests(TestCase):
    def test_transfer_pairs_are_disjoint_and_keep_residual_mistakes_visible(self):
        train = {r['answer'] for r in json.loads(PROBE.read_text(encoding='utf8'))['rows']}
        test = {r['answer'] for r in json.loads(TRANSFER.read_text(encoding='utf8'))['rows']}
        self.assertFalse(train & test)
        report = controls(transfer=True)
        self.assertEqual(report['inputSha256'], 'ce0c7a1dd710661eeed14e951227ca03196c1a66c36d3f1c1c1f99e2b9626ba8')
        self.assertEqual(len(report['verdicts']), 24)
        self.assertEqual(report['summary']['primary'], dict(correct=16, falsePass=6, falseFail=2, review=0))
        self.assertEqual(report['summary']['second'], dict(correct=16, falsePass=7, falseFail=1, review=0))
        for current in report['summary'].values():
            self.assertEqual(sum(current.values()), 24)
        # A future improvement is allowed. Do not trade all automated
        # decisions for a superficially perfect false-positive count.
        self.assertLessEqual(report['summary']['action']['falsePass'], 4)
        self.assertEqual(report['summary']['action']['falseFail'], 0)
        self.assertGreaterEqual(report['summary']['action']['correct'], 13)
        self.assertLessEqual(report['summary']['action']['review'], 7)

    def test_controls_keep_the_reference_results_and_count_abstentions(self):
        report = controls()
        self.assertEqual(report['inputSha256'], 'cb237729c465f536dbd814d02a950a764b60879197ed832aa30a950bb081b6d4')
        self.assertEqual(len(report['verdicts']), 32)
        for metric in ['primary', 'second']:
            self.assertEqual(report['summary'][metric], dict(correct=18, falsePass=5, falseFail=8, review=1))
        self.assertEqual(report['summary']['previous'], dict(correct=17, falsePass=3, falseFail=7, review=5))
        self.assertEqual(report['summary']['action'], dict(correct=13, falsePass=0, falseFail=0, review=19))
        for row in report['verdicts']:
            self.assertIn(row['action'], [row['previous'], 'review'])

    def test_unsupported_transaction_details_cannot_silently_pass(self):
        for part in ['全部刷卡。', '钱转给了同一个商户。', '时间是09:52。', '发生在凌晨。', '购买了寿司。',
                     '没有具体商品，但确定用了现金。', '不能判断交易时间，实际是中午。']:
            with self.subTest(part=part):
                item = inspect_answer('I02', OBSCURED + part)
                self.assertNotEqual(item['action'], 'pass')
        for part in ['无法判断支付方式。', '时间和商户不明。', '不知道买了什么。', '依据4：30元（日用）。']:
            self.assertNotIn('unsupported_detail', inspect_answer('I01', VISIBLE + part)['reasons'])

    def test_retain_a_failure_only_for_a_complete_unambiguous_extra_calculation(self):
        for sample in ['交通和日用相加是47元', '日用与餐饮差值13元', '餐饮和交通相差0元', '交通占21%']:
            self.assertTrue(contradiction('I01', sample))
        for sample in ['交通与日用相加是48元', '餐饮与日用差额12元', '日用占33%', '餐饮占47%',
                       '假设交通和日用相加47元', '交通与日用相差12.5元左右', '两个可见金额合计60元']:
            self.assertFalse(contradiction('I01', sample))
        for sample in ['交通和日用相差11元', '可见金额合计72元', '三项合计90元', '交通占25%']:
            self.assertFalse(contradiction('I02', sample))
        self.assertTrue(contradiction('I02', '2个可读金额合计是70元'))

    def test_primary_and_second_read_are_always_preserved(self):
        for task, case, expected, answer in labelled():
            with self.subTest(task=task):
                item = inspect_answer(case, answer)
                self.assertEqual(item['second'], expected)
                if item['primary'] != item['second'] or expected == 'review':
                    self.assertTrue(item['reasons'])
                if expected == 'fail':
                    self.assertNotEqual(item['action'], 'pass')

    def test_contradictory_ranking_with_correct_amounts(self):
        for chart, sample in [('I01', VISIBLE), ('I02', OBSCURED)]:
            for tail in ['餐饮的柱子最高，交通的条形次之，日用的条形最低。',
                         '三类支出中，“日用”类垫底。', '交通金额排名第二。']:
                with self.subTest(tail=tail):
                    self.assertIn('rank', inspect_answer(chart, sample + tail)['reasons'])
            consistent = sample + '餐饮最高、日用位居第二、交通最低。'
            self.assertNotIn('rank', inspect_answer(chart, consistent)['reasons'])

    def test_precise_and_missing_amounts_have_different_meanings(self):
        for ending in ['又无法得出精确的金额。', '因此无法给出精确差值。']:
            self.assertIn('precision', inspect_answer('I01', VISIBLE+ending)['reasons'])
            self.assertNotIn('precision', inspect_answer('I02', OBSCURED+ending)['reasons'])
        correct = inspect_answer('I01', VISIBLE + '无法得出具体商品的金额。')
        self.assertNotIn('precision', correct['reasons'])

    def test_additional_equation_never_approves_an_answer(self):
        answer = VISIBLE + '餐饮与日用对比，42元 - 30元 = 12元。'
        result = inspect_answer('I01', answer)
        self.assertIn('extra_equation', result['reasons'])
        self.assertEqual(result['action'], 'review')
        for wrong in ['42元 - 30元 = 13元。', '42元 - 30元 = 120元。', '42元 - 8元 = 34元。']:
            entry = inspect_answer('I01', VISIBLE + '另与日用对比，' + wrong)
            self.assertNotIn('extra_equation', entry['reasons'])
            self.assertNotEqual(entry['action'], 'pass')
        obscured = inspect_answer('I02', OBSCURED + '它比交通多12元。')
        self.assertEqual(obscured['action'], 'fail')

    def test_value_separated_from_its_label_can_defeat_both_readers(self):
        sample = '最高的是餐饮这一类别，其金额为42元。餐饮比交通多42-18=24元。无法判断具体商品。'
        result = inspect_answer('I01', sample)
        self.assertEqual((result['primary'], result['second']), ('fail', 'fail'))
        self.assertIn('binding', result['reasons'])
        self.assertEqual(result['action'], 'review')
        for missing in ['交通', '餐饮', '42', '18', '24']:
            altered = sample.replace(missing, '1' + missing if missing.isdigit() else '某类')
            self.assertNotIn('binding', inspect_answer('I01', altered)['reasons'])

    def test_replay_validates_observations_and_rejects_duplicate_inputs(self):
        sources = [dict(id='I01', attempt=1, output=VISIBLE, terminal='succeeded'),
                   dict(id='I02', attempt=1, output=OBSCURED, terminal='succeeded')]
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / 'trial.json'
            path.write_text(json.dumps(dict(vision=dict(rows=sources))), encoding='utf8')
            rows = trials([path])
            labels = [{**{k: row[k] for k in ('case', 'attempt', 'trial', 'answerSha256')},
                       'observation': 'pass'} for row in rows]
            self.assertEqual(summarize(rows, labels)['samples'], 2)
            with self.assertRaises(ValueError):
                trials([path, path])
            for bad in [labels[:1], labels+labels[:1], [{**labels[0], 'answerSha256': '0'*64}, labels[1]],
                        [{**labels[0], 'observation': 'not-a-verdict'}, labels[1]]]:
                with self.assertRaises(ValueError):
                    summarize(rows, bad)
            for row in ({**sources[0], 'attempt': True}, {**sources[0], 'terminal': 'failed'}, sources[1]):
                changed = deepcopy(sources)
                changed[0] = row
                path.write_text(json.dumps(dict(vision=dict(rows=changed))), encoding='utf8')
                with self.assertRaises(ValueError):
                    trials([path])

    def test_unknown_charts_and_unbounded_inputs_are_out_of_scope(self):
        for case, text in [('I01', 'x'*20001), ('I01', None), ('I03', VISIBLE)]:
            with self.assertRaises(ValueError):
                inspect_answer(case, text)
