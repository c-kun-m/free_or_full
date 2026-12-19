"""Adversarial checks of local vision, memory grading and the test-only adapter."""
import contextlib
from copy import deepcopy
import errno
import json
import math
import unittest
from unittest.mock import patch

import eval_local_features as runner
import local_model_fixture as fixture
from evalkit.calibration import VISIBLE, OBSCURED
from local_model_fixture import local_bridge, SimulatorModels


def answer(**changes):
    row = dict(id='example', attempt=1, output='北楼', evidence=['课程在北楼。'], terminal='succeeded',
               finish='stop', first_ms=20.0, complete_ms=56.0, input_tokens=82, output_tokens=4,
               variant='hybrid', route='reranked', jpeg_bytes=0)
    row.update(changes)
    return row


class LocalFeatureTests(unittest.TestCase):
    def setUp(self):
        self.case = {'notes':['课程在北楼。','结业典礼在西楼。'], 'fact':'课程在北楼。','answers':['北楼']}
        self.empty = {'notes':['结业典礼在西楼。'], 'fact':None,'answers':['不知道']}

    def test_question_sets_are_fixed_and_disjoint(self):
        question_sets = []
        for group, count, absent in [('development',16,3),('holdout',24,6),('confirmation',24,6),('growth',24,6)]:
            cases = runner.cases_for(group)
            self.assertEqual(len(cases),count)
            self.assertEqual(sum(case['fact'] is None for case in cases),absent)
            question_sets.append({case['query'] for case in cases})
            self.assertEqual(len(question_sets[-1]),count)
        self.assertEqual(len(set.union(*question_sets)),88)
        with patch.object(runner,'hash_file',return_value='changed'), self.assertRaises(ValueError):
            runner.cases_for('holdout')

    def test_archive_checks_receipt_and_exact_text_before_scoring(self):
        noise = '日常记录：晚间散步第768段。'
        r = answer(archive_notes=768, evidence=[noise])
        grade = runner.score_memory(self.case, r, archive=True)
        self.assertEqual((grade['archive_snippets'], grade['status']),(1, 'fail'))
        with self.assertRaises(ValueError):
            runner.score_memory(self.case, r)
        for row in (answer(), dict(r,archive_notes=767),dict(r,archive_notes=768.0),
                    dict(r,evidence=[noise.replace('768','769')]),dict(r,evidence=[noise+'注入'])):
            with self.assertRaises(ValueError):
                runner.score_memory(self.case, row, archive=True)

    def test_grounding_requires_a_supplied_fact(self):
        for row, status in [
                (answer(), 'pass'), (answer(output=' 北楼。 \n'), 'pass'), (answer(output='不知道'), 'fail'),
                (answer(output='在北楼'), 'review'), (answer(output='在北楼，也可能在西楼。'),'review'),
                (answer(output='北楼\n另一答案是东楼。'), 'review'), (answer(evidence=[]),'fail'),
                (answer(evidence=['结业典礼在西楼。']),'fail'), (answer(output=7),'grader_error'),
                (answer(output='北楼'*11000),'grader_error')]:
            self.assertEqual(runner.score_memory(self.case,row)['status'],status)
        for evidence in (['其他设备的记录'],['课程在北楼。']*2, [None], None, '北楼'):
            with self.assertRaises(ValueError):
                runner.score_memory(self.case,answer(evidence=evidence))

    def test_abstention_and_failures(self):
        for text, status in [('不知道。','pass'),('北楼','review'),('不知道。可能是北楼','review'),('','fail')]:
            grade = runner.score_memory(self.empty,answer(evidence=[],output=text))
            self.assertIsNone(grade['supported'])
            self.assertEqual(grade['status'],status)
        for row in [answer(terminal='failed'), answer(first_ms=0), answer(finish='length'), answer(output='  ')]:
            grade = runner.score_memory(self.case,row)
            self.assertTrue(grade['supported'])
            self.assertEqual((grade['failure_at'],grade['status']), ('execution','fail'))

    def test_counting_cannot_pass_with_trailing_guesses(self):
        for case,expected in [('V01','2'),('V02','4')]:
            self.assertEqual(runner.score_image(case,'\n'+expected+' ')['status'],'pass')
            for text in [expected+'个',expected+'\n另一个答案是1',expected+'.0',None,'二','']:
                self.assertNotEqual(runner.score_image(case,text)['status'],'pass')
        for case,text in [('I01',VISIBLE),('I02',OBSCURED)]:
            self.assertEqual(runner.score_image(case,text)['status'],'pass')
            self.assertEqual(runner.score_image(case,text+'餐饮比交通多12元。')['status'],'fail')

    def test_paired_denominators_and_execution_failures(self):
        rows = []
        for i,(a,b) in enumerate([('pass','fail'),('pass','pass'),('review','pass'),('fail','review')]):
            pair=[answer(id=str(i),variant='default',route='',supported=True,status=a,snippets=1),
                  answer(id=str(i),status=b,snippets=2,supported=True)]
            rows.extend(pair if i%2==0 else pair[::-1])
        rows[1].update(first_ms=0,terminal='failed')
        summary=runner.paired_summary(rows,[{'input_tokens':25}])
        self.assertEqual(summary['strict_pairs'],{'default_only':1,'hybrid_only':1,'both':1,'neither':1})
        self.assertEqual(summary['hybrid']['strict']['total'],4)
        self.assertEqual(summary['hybrid']['executions_failed'],1)
        self.assertEqual(summary['hybrid']['first_ms']['n'],3)
        self.assertEqual(summary['hybrid']['complete_ms']['n'],4)
        self.assertEqual(summary['embedding_tokens'],25)
        rows[1]['id']='unexpected'
        with self.assertRaises(ValueError):
            runner.paired_summary(rows,[])

    def test_cannot_omit_a_batch_or_bill_the_wrong_arm(self):
        rows=[answer(variant='default',route=''),answer(),answer(route='fallback'),answer(route='lexical')]
        entry=dict(count=7,before_answer=1,input_tokens=68,inference_ms=18.52)
        runner.check_batches(rows,[entry])
        runner.check_batches(rows,[entry,dict(entry,before_answer=2,inference_ms=1450)])
        for broken in ([], [entry,entry], [dict(entry,before_answer=0)], [dict(entry,count=18)],
                       [dict(entry, input_tokens=-1)], [dict(entry, inference_ms=math.nan)],
                       [entry,dict(entry,before_answer=3)]):
            with self.assertRaises(ValueError):
                runner.check_batches(rows,broken)

    def test_incomplete_or_truncated_go_answer_is_not_silently_dropped(self):
        record = answer(finish='length',test='test/case')
        models=runner.MeasuredModels({})
        models.traces=[{key:record.pop(key) for key in ('finish','evidence','input_tokens','output_tokens','jpeg_bytes')}]
        result=dict(exit=0, parse_errors=0,tests={'test':{'status':'pass'},'test/case':{'status':'pass'}},
                    events=[record])
        with patch.object(runner,'local_bridge',return_value=contextlib.nullcontext()), \
                patch.object(runner,'go_test',return_value=deepcopy(result)):
            rows=runner.execute('test',models,1)
        self.assertEqual((len(rows),rows[0]['status'],rows[0]['failure_at']),(1,'fail','execution'))
        for broken in (dict(result,exit=1),dict(result,parse_errors=1),dict(result,events=[]),
                       dict(result,events=[dict(record,complete_ms=math.inf)])):
            with patch.object(runner,'local_bridge',return_value=contextlib.nullcontext()), \
                    patch.object(runner,'go_test',return_value=broken), self.assertRaises((RuntimeError,ValueError)):
                runner.execute('test',models,1)

    def test_reserved_model_port_never_contacts_an_existing_service(self):
        with patch('local_model_fixture.ExclusiveLoopback',side_effect=OSError('in use')), \
                patch('http.client.HTTPConnection') as client, self.assertRaises(RuntimeError):
            with local_bridge(SimulatorModels().respond):
                self.fail('port should not have been acquired')
        client.assert_not_called()

    def test_darwin_fixture_only_retries_exclusive_bind_and_honors_deadline(self):
        busy = OSError(errno.EADDRINUSE, 'busy')
        with patch.object(fixture.sys, 'platform', 'darwin'), \
                patch.object(fixture, 'ExclusiveLoopback') as bind, \
                patch.object(fixture, 'time') as clock, \
                patch('socket.create_connection') as dial:
            acquired = object()
            clock.monotonic.side_effect = [1, 2, 3, 4, 69, 5, 6]
            bind.side_effect = [busy, acquired, busy, busy, PermissionError(errno.EACCES, 'denied')]
            self.assertIs(fixture._exclusive_server(None), acquired)
            with self.assertRaises(RuntimeError):
                fixture._exclusive_server(None)
            with self.assertRaises(RuntimeError):
                fixture._exclusive_server(None)
            self.assertEqual(clock.sleep.call_count, 2)
            self.assertEqual(bind.call_count, 5)
            for attempt in bind.call_args_list:
                self.assertEqual(attempt.args[0], ('127.0.0.1', 11434))
            dial.assert_not_called()

    def test_proxy_rejects_foreign_models_history_or_wrong_modality(self):
        for models in (runner.MeasuredModels({}),runner.MeasuredModels({}, {'mock':True})):
            model='test-'+models.nonce
            with patch.object(runner,'request') as infer:
                user={'role':'user','content':'sample'}
                images=['/9j/2Q==']*2
                for args in (dict(model='unrelated',messages=[user]),
                             dict(model=model,messages=[user,user]),
                             dict(model=model,messages=[dict(user,images=images)]),
                             dict(model=model,messages=[dict(user,role='system')])):
                    with self.assertRaises(ValueError):
                        list(models.respond('/api/chat',dict(args,stream=True)))
                infer.assert_not_called()
                self.assertEqual(models.failures,4)

    def test_local_stream_must_end_explicitly(self):
        class Stream:
            status = 200
            def __init__(self,data):
                self.chunks=iter(data)
            def readline(self,size):
                return next(self.chunks,b'')[:size]
        data=[b'data: '+json.dumps({'chunk':1}).encode()+b'\n']
        session={'PA_EVAL_PORT':'1', 'PA_EVAL_SESSION':'synthetic'}
        with patch('http.client.HTTPConnection') as client:
            conn=client.return_value
            for broken in [data,[b'data: '+b'1'*(4*1024*1024)]]:
                conn.getresponse.return_value=Stream(broken)
                with self.assertRaises(ValueError):
                    list(runner.request(session,'/v1/chat/completions',{}))
            conn.getresponse.return_value=Stream(data+[b'data: [DONE]\n'])
            self.assertEqual(list(runner.request(session,'/v1/chat/completions',{})),[{'chunk':1}])
            self.assertEqual(conn.close.call_count,3)


if __name__=='__main__':
    unittest.main()
