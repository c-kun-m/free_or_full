"""Adversarial controls for the delivery checks. No simulator, service or model."""
from copy import deepcopy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import verify_v08 as check


class DeliveryTests(unittest.TestCase):
    def test_live_followups_require_distinct_samples_and_the_packaged_executable(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(check, 'followups', return_value={}) as compute:
            folder = Path(tmp)
            binary = folder / 'sample.exe'
            binary.write_bytes(b'offline test')
            sha = hashlib.sha256(binary.read_bytes()).hexdigest()
            for n in (1, 2, 3):
                sample = dict(binarySha256=sha, rows=[{'example': n}])
                (folder / f'run-{n}.json').write_text(json.dumps(sample), encoding='utf8')
            self.assertTrue(check.followup_runs(folder, binary)['binaryChecked'])
            binary.write_bytes(b'different')
            with self.assertRaises(ValueError):
                check.followup_runs(folder, binary)
            (folder / 'run-1.json').write_bytes((folder / 'run-3.json').read_bytes())
            with self.assertRaises(ValueError):
                check.followup_runs(folder)
            (folder / 'run-1.json').unlink()
            with self.assertRaises(ValueError):
                check.followup_runs(folder)
            compute.assert_called_once_with(folder)

    def test_text_judgment_cannot_depend_on_the_source_or_claim_unseen_results(self):
        answer = dict(status='pass', output='公交', failed=False, supported=True)
        report = dict(receipt='trial', items=[dict(id='H01', trial=1, default=answer, hybrid=answer)])
        votes = [dict(id='H01', trial=1, variant=k, revealed=True, rating='correct') for k in ('default', 'hybrid')]
        ratings = dict(schema=1, receipt='trial', decisions=votes)
        count, tally = check.assess_text(report, ratings)
        self.assertEqual(count, 1)
        self.assertEqual(tally['after']['overall']['compared'], 2)
        for changed in [votes[:1], [votes[0], {**votes[1], 'revealed': False}],
                        [votes[0], {**votes[1], 'rating': 'incorrect'}]]:
            with self.assertRaises(ValueError):
                check.assess_text(report, {**ratings, 'decisions': changed})

    def test_test_receipts_cannot_replace_a_missing_case_with_a_second_success(self):
        expected = [('PhoneAssistantTests.Channel', 'testA'), ('PhoneAssistantUITests.Flow', 'testB')]
        lines = [f"Test Case '-[{group} {name}]' passed (0.002 seconds)." for group, name in expected]
        clean = '\n'.join([*lines, '** TEST SUCCEEDED **', ''])
        self.assertEqual(check.verify_suite(clean, expected), 2)
        for change in (clean.replace(lines[1], lines[0]), clean.replace('Flow', 'Unrelated'),
                       clean.replace('passed', 'skipped'), clean.replace('passed', 'failed'),
                       clean + lines[1], clean.replace('SUCCEEDED', 'FAILED')):
            with self.assertRaises(ValueError):
                check.verify_suite(change, expected)

    def test_upgrade_requires_the_entire_sequence_on_the_right_screen(self):
        previous, current = {'version': '0.7.0'}, {'version': '0.8.0'}
        positive = dict(schema=1, platform='iOS Simulator', compact=False, previous=previous, current=current,
                        stages=['empty', 'seeded', 'preserved', 'unmarked', 'retagged', 'reopened'])
        check.upgrade(positive, False, previous, current)
        for key, value in [('compact', 0), ('compact', True), ('current', previous), ('previous', current),
                           ('stages', positive['stages'][:-1]), ('stages', positive['stages'][::-1])]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                check.upgrade({**positive, key: value}, False, previous, current)

    def test_release_keeps_model_access_separate_from_plain_pairing(self):
        current = dict(archiveSha256='a'*64, executableSha256='b'*64, sourceStamp='test')
        counts = dict(imageUploads=2, embeddingBatches=1, memoryAnswers=1)
        positive = dict(schema=1, platform='iOS Simulator', compact=True, companionSha256='c'*64,
                        stages=list(check.RELEASE['FEATURE_STEPS']), simulatedModels=counts, **current)
        check.release(positive, True, True, current, 'c'*64)
        for key, value in [('simulatedModels', None), ('simulatedModels', {**counts, 'embeddingBatches': True}),
                           ('simulatedModels', {**counts, 'memoryAnswers': 2}), ('archiveSha256', 'b'*64),
                           ('stages', check.RELEASE['STEPS']), ('companionSha256', 'd'*64)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                check.release({**positive, key: value}, True, True, current, 'c'*64)
        with self.assertRaises(ValueError):
            check.release(positive, True, False, current, 'c'*64)

    def test_companion_receipt_rejects_scope_leaks_bad_cancellation_and_inconsistent_counts(self):
        previous = check.read(check.HERE.parent / 'docs/V07_MAC_RELEASE.json')['loopback']
        loop = {**previous, 'timingMs': previous['timingMs'][0]}
        companion = loop['binarySha256']
        check.check_loop(loop, companion)
        for path, new in [
            (('syntheticPayment', 'unreviewedOnHost'), 1), (('syntheticPayment', 'confirmed'), 3),
            (('syntheticPayment', 'totalFen'), 3751), (('syntheticPayment', 'replayedWithoutExtraWrites'), 1),
            (('interruption', 'reconnectChecked'), 9), (('syntheticLocalModels', 'memoryAnswers'), 2),
            (('timingMs', 'firstText', 'partial'), -1), (('timingMs', 'cancel', 'n'), 99),
            (('timingMs', 'accept', 'p95'), float('nan')), (('timingMs', 'finalText', 'max'), 0),
            (('passed',), loop['passed'] + loop['passed'][:1]), (('binarySha256',), 'a'*64)
        ]:
            changed = deepcopy(loop)
            node = changed
            for key in path[:-1]:
                node = node[key]
            node[path[-1]] = new
            with self.subTest(path=path), self.assertRaises(ValueError):
                check.check_loop(changed, companion)

    def test_performance_receipt_from_another_app_cannot_use_the_release_label(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            (folder / 'reference.json').write_text('{}', encoding='utf8')
            (folder / 'candidate.json').write_text('{"sourceStamp":"obsolete"}', encoding='utf8')
            with patch.dict(check.BENCH, {'compare': lambda *_: self.fail('wrong version reached scoring')}):
                with self.assertRaises(ValueError):
                    check.ledger(folder)


if __name__ == '__main__':
    unittest.main()
