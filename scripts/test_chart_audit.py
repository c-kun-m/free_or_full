"""The extra chart reader never changes the registered grade or denominator."""
import json
import unittest

from evalkit.calibration import OBSCURED, VISIBLE
from evalkit.chart_audit import audit_chart, compare_chart_rules
from evalkit.contrasts import PAIRS
from eval_local_features import VISION, score_image, vision_report


class ChartAuditTests(unittest.TestCase):
    def test_registered_and_secondary_readings_stay_separate(self):
        stats = compare_chart_rules()
        self.assertEqual(stats['registered']['matching'], 29)
        self.assertEqual(stats['registered']['by_label']['fail']['pass'], 10)
        self.assertEqual(stats['second_read']['matching'], 54)
        self.assertEqual(stats['second_read']['by_label']['fail']['pass'], 0)

    def test_existing_chart_pairs_remain_valid(self):
        for case, base, good, bad in PAIRS:
            if case not in ('I01', 'I02'):
                continue
            for answer, expected in [(good, 'pass'), (bad, 'fail')]:
                with self.subTest(case=case, suffix=answer):
                    self.assertEqual(audit_chart(case, base + answer)['status'], expected)

    def test_only_visible_operands_can_justify_a_secondary_amount(self):
        for case, base in [('I01', VISIBLE), ('I02', OBSCURED)]:
            for suffix in ('日用比交通多24元。', '餐饮比日用多24元。', '“交通”金额30元。', '日用低于交通。',
                           '餐饮和日用。两者相差12元。', '42元和30元。它们相差12元。', '42元-30元=24元。'):
                with self.subTest(case=case, suffix=suffix):
                    self.assertNotEqual(audit_chart(case, base + suffix)['status'], 'pass')
        for hidden_guess in ['交通18元。', '差额为42元-18元=24元。', '42元和18元相差24元。']:
            self.assertEqual(audit_chart('I02', OBSCURED + hidden_guess)['status'], 'fail')

    def test_bad_inputs_and_incomplete_trials_do_not_pass(self):
        for invalid in (None, {}, 'x' * 20_001):
            self.assertEqual(audit_chart('I01', invalid)['status'], 'grader_error')
        self.assertEqual(audit_chart('unknown', VISIBLE)['status'], 'grader_error')
        samples = {'I01': VISIBLE + '交通等于日用。', 'I02': OBSCURED, 'V01': '2', 'V02': '4'}
        rows = [dict(id=case, attempt=n, variant='image-chat', jpeg_bytes=512, route='', output=samples[case],
                     terminal='succeeded', finish='stop', first_ms=1, complete_ms=2, input_tokens=2, output_tokens=3)
                for n in range(1, 4) for case in VISION]
        rows[0].update(status='fail', failure_at='execution', finish='length', terminal='failed')
        report = vision_report(rows, 0)
        self.assertEqual(report['summary']['strict']['total'], 12)
        self.assertEqual(report['summary']['strict']['n'], 11)
        self.assertEqual(report['summary']['executions_failed'], 1)
        self.assertNotIn('second_read', rows[0])
        self.assertEqual(rows[1]['status'], score_image('I01', samples['I01'])['status'])
        self.assertEqual(rows[1]['second_read']['status'], 'fail')
        json.dumps(report, allow_nan=False)
        with self.assertRaises(ValueError):
            vision_report(rows[1:], 0)


if __name__ == '__main__':
    unittest.main()
