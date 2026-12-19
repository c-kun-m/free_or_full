"""Offline contract checks. No model port or paid key is required."""
import argparse
import contextlib
import io
import math
import unittest
from unittest.mock import patch

import eval_ollama as native
from eval_local_features import check_batches, describe, paired_summary


def row(**changes):
    data = dict(id='example', attempt=1, terminal='succeeded', complete_ms=60,
                first_ms=50, route='reranked', variant='hybrid', output='测试',
                native=dict(invalid=False, jpeg_bytes=0, evidence=['测试事实'],
                            chat=dict(count=1, elapsed_ms=21, finish='stop', input_tokens=6, output_tokens=2),
                            rank=dict(count=6, elapsed_ms=8, input_tokens=23)))
    data.update(changes)
    return data


class OllamaTrials(unittest.TestCase):
    def test_no_implicit_execution_or_external_model(self):
        with patch.object(native,'go_test') as run, contextlib.redirect_stderr(io.StringIO()):
            for name in ('x,y', 'sk-secret', 'Cloud', 'large:cloud', '../folder', 'http://host', ' a', ''):
                with self.assertRaises(argparse.ArgumentTypeError):
                    native.local_name(name)
            for args in ([], ['--vision'], ['--confirm-offline'], ['--confirm-offline','--vision','--cohort','holdout']):
                with patch('sys.argv',['script','--output','unused-07-test.json','--model','eye',*args]), \
                        self.assertRaises(SystemExit):
                    native.main()
            run.assert_not_called()

    def test_incomplete_set_has_no_successful_summary(self):
        with patch.object(native, 'go_test', return_value={
                'events':[], 'tests':{}, 'exit':0, 'parse_errors':0}) as run:
            with self.assertRaises(RuntimeError):
                native.run_trials('eye')
            self.assertEqual(run.call_args.kwargs['session'],
                             {'PA_NATIVE_TRIAL':'offline-synthetic-only','PA_NATIVE_CHAT':'eye'})

    def test_batch_belongs_to_one_hybrid_question(self):
        r = row()
        b = native.inspect_trial(r, 0, False)
        check_batches([r],[b],allow_unreported=True)
        for bad in ([b,b], [dict(b, before_answer=1)], [dict(b,input_tokens=-1)], []):
            with self.assertRaises(ValueError):
                check_batches([r], bad, allow_unreported=True)
        r['variant'] = 'default'
        with self.assertRaises(ValueError):
            check_batches([r], [b], allow_unreported=True)

    def test_missing_billing_evidence_never_becomes_zero(self):
        a,b = row(variant='default',route=''),row(route='fallback')
        a['native']['rank'] = None
        b['native']['rank']['input_tokens'] = None
        b['native']['chat']['output_tokens'] = None
        b['native']['chat']['finish'] = 'length'
        self.assertIsNone(native.inspect_trial(a,0,False))
        batch = native.inspect_trial(b,1,False)
        self.assertEqual(b['failure_at'],'execution')
        check_batches([a,b],[batch],allow_unreported=True)
        with self.assertRaises(ValueError):
            check_batches([a,b],[batch])
        for t in [a,b]:
            t.update(snippets=1,supported=True)
        a['status']='pass'
        summary = paired_summary([a,b],[batch])
        self.assertIsNone(summary['embedding_tokens'])
        self.assertIsNone(summary['hybrid']['output_tokens'])
        self.assertEqual(summary['default']['output_tokens'],2)
        self.assertEqual(summary['embedding_calls'],1)
        self.assertEqual(summary['strict_pairs'],{'default_only':1})

    def test_rejected_requests_keep_their_denominator(self):
        r = row(output='',terminal='failed',first_ms=0,route='')
        r['native'].update(chat=None,rank=None,evidence=[])
        self.assertIsNone(native.inspect_trial(r,0,True))
        self.assertTrue(r['not_dispatched'])
        summary = describe([r])
        self.assertEqual(summary['strict']['total'],1)
        self.assertIsNone(summary['input_tokens'])
        self.assertEqual(summary['executions_failed'],1)

    def test_invalid_metadata_and_cross_modality(self):
        for field, value in [('evidence', 'a'), ('jpeg_bytes', -2), ('invalid', True), ('jpeg_bytes', True)]:
            r=row()
            r['native'][field]=value
            with self.assertRaises(ValueError):
                native.inspect_trial(r,0,False)
        for field, value in [('input_tokens',True), ('elapsed_ms',math.nan), ('count',2), ('output_tokens',-1)]:
            r=row()
            r['native']['chat'][field]=value
            with self.assertRaises(ValueError):
                native.inspect_trial(r,0,False)
        with self.assertRaises(ValueError):
            native.inspect_trial(row(),0,True)
        for excluded in (None, -1, math.inf, math.nan):
            with self.assertRaises(ValueError):
                native.inspect_trial(row(first_ms=excluded),0,False)


if __name__ == '__main__':
    unittest.main()
