"""Offline checks for the ledger benchmark. No Xcode or phone access."""
from copy import deepcopy
import json
from pathlib import Path
import runpy
import unittest

BENCH = runpy.run_path(str(Path(__file__).with_name('check-ios-channels.py')))


def fixture(reference):
    names = BENCH['NAMES'][:1] if reference else BENCH['NAMES']
    rows = []
    for name in names:
        counts, fen = BENCH['expected'](name)
        rows.append(dict(name=name, counts=counts, fen=fen, ns=[80_000_000]+[1_000_000]*94+[2_000_000]*6))
    run = dict(rows=rows, mainDatabaseBytes=9000, summary=BENCH['summarize'](rows, reference))
    return dict(platform='iOS Simulator', configuration='Release', reference=reference,
                fixtureSha256=BENCH['fixture_hash'](), environment=dict(model='test'),
                sourceStamp=BENCH['REFERENCE'] if reference else 'phone-assistant-ios-inputs-v1:'+'0'*64,
                rounds=[deepcopy(run) for _ in range(3)])


class LedgerEvidenceTests(unittest.TestCase):
    def test_independent_totals_and_percentile(self):
        before, after = fixture(True), fixture(False)
        result = BENCH['compare'](before, after)
        self.assertEqual(result['medianP95Ms']['all'], 2)
        self.assertTrue(result['within10Percent'])
        self.assertTrue(result['channelsBelow20Ms'])
        summary = after['rounds'][0]['summary']['wechat']
        self.assertEqual((summary['openMs'], summary['p50Ms'],summary['maxMs']), (80,1,2))
        self.assertEqual(BENCH['expected']('all')[0], [5000,5000])
        self.assertEqual(BENCH['expected']('wechat')[0], [2000,2000])
        self.assertEqual(BENCH['expected']('transport')[0], [1000,1000])
        self.assertEqual(BENCH['expected']('empty'), ([0,0],[0,0]))

    def test_timing_failure_stays_visible_even_if_the_summary_is_rebuilt(self):
        before, after = fixture(True), fixture(False)
        for r in after['rounds'][1:]:
            r['rows'][0]['ns'][-6:] = [2_200_001]*6
            r['rows'][1]['ns'][-6:] = [20_000_000]*6
            r['summary'] = BENCH['summarize'](r['rows'], False)
        result = BENCH['compare'](before, after)
        self.assertFalse(result['within10Percent'])
        self.assertFalse(result['channelsBelow20Ms'])

    def test_reject_missing_or_unmatched_evidence(self):
        before, after = fixture(True), fixture(False)
        for path, replacement in [
            (('environment','model'), 'wrong'), (('configuration',), 'Debug'),
            (('fixtureSha256',), ''), (('rounds',), after['rounds'][:2]),
            (('rounds',1,'summary','all','p95Ms'), 0.1),
            (('rounds',0,'rows',2,'ns'), [123]*100),
            (('rounds',2,'rows',0,'ns',5), True), (('rounds',1,'rows',0,'ns',0), 0),
            (('rounds',1,'rows',1,'name'), 'all'),
            (('rounds',0,'rows',1,'fen'), BENCH['expected']('wechat')[1][::-1]),
            (('rounds',0,'rows',1,'counts'), [2000,2001]),
            (('rounds',0,'rows',2,'fen'), BENCH['expected']('wechat')[1]),
            (('rounds',0,'rows',3,'counts'), [False,False]),
        ]:
            changed = deepcopy(after)
            ptr = changed
            for key in path[:-1]:
                ptr = ptr[key]
            ptr[path[-1]] = replacement
            with self.subTest(path=path), self.assertRaises(ValueError):
                BENCH['compare'](before, changed)

    def test_parse_requires_a_passing_xctest(self):
        case = "Test Case '-[PhoneAssistantTests.ChannelLoadTests testTwoMonthsOnDisk]' passed (1.0 seconds)."
        row = fixture(True)['rounds'][0]['rows'][0]
        log = '\n'.join(['PA_LEDGER_DISK 9000', 'PA_LEDGER_RESULT '+json.dumps(row),
                         case, '** TEST EXECUTE SUCCEEDED **'])
        self.assertEqual(BENCH['parse'](log, True)['rows'], [row])
        for bad in (log+ '\n'+case, log.replace('passed','failed'), log.replace('SUCCEEDED','FAILED')):
            with self.assertRaises(ValueError):
                BENCH['parse'](bad, True)


if __name__ == '__main__':
    unittest.main()
