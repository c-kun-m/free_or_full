"""Independent checks for the long-running experiment, with no live service."""
from copy import deepcopy
import json
from pathlib import Path
import tempfile
import unittest

from eval_soak import check, replay, within_image_rate


def sample(total, n):
    groups = total // 8
    return {
        'id':'soak', 'elapsed_s':12*(total-1), 'n':n, 'p95_ms':71.4, 'max_ms':83.2,
        'db_bytes':5200*groups, 'heap_bytes':1500000+groups, 'db_connections':1, 'goroutines':13,
        'counts':dict(Iter=total, Completed=4*groups, Stopped=3*groups, Images=2*groups,
                      Rankings=groups, EarlyStops=groups, Retries=7*groups, Reconnects=groups,
                      Replays=groups, Events=20*groups),
    }


class SoakReportTests(unittest.TestCase):
    def test_pacing_accounts_for_image_retries(self):
        self.assertTrue(within_image_rate(24, 1000))
        self.assertFalse(within_image_rate(32, 1000))
        self.assertFalse(within_image_rate(4320, 2499))
        self.assertTrue(within_image_rate(1440, 3000))

    def setUp(self):
        self.rows = [sample(8,8), sample(24,16), sample(48,24), sample(56,8)]

    def test_complete(self):
        report = check(json.loads(json.dumps(self.rows)), 56, 12000)
        self.assertEqual(report['resources']['db_bytes'],
                         dict(first_quarter_median=5200, last_quarter_median=36400, peak=36400))
        self.assertEqual(report['counts']['Replays'], 7)
        self.assertEqual(report['maximum_cycle_ms'], 83.2)
        self.assertEqual(report['windows'], 4)
        self.assertEqual(check([sample(8,8)],8,12000)['runtime_s'],84)

    def test_research_reconnects_and_withdrawals_must_match_every_window(self):
        # These counts come from the initial subscription and the first,
        # fourth and seventh reconnects of three rotating sockets.
        rows = self.rows
        for row, groups, starts in zip(rows, [1, 3, 6, 7], [2, 2, 3, 4]):
            row['signals_sent'] = groups*4
            row['research'] = dict(starts=starts, completions=groups, withdrawals=groups)
        result = check(rows, 56, 12000, signals=True, research=True)
        self.assertEqual(result['research_counts'], dict(starts=4, completions=7, withdrawals=7))
        with self.assertRaises(ValueError):
            check(rows, 56, 12000, signals=True)
        with self.assertRaises(ValueError):
            check(rows, 56, 12000, research=True)
        for field, value in [('starts', 1), ('completions', True), ('withdrawals', 0), ('other', 1)]:
            bad = json.loads(json.dumps(rows))
            bad[0]['research'][field] = value
            with self.assertRaises(ValueError):
                check(bad, 56, 12000, signals=True, research=True)
        rows[1].pop('research')
        with self.assertRaises(ValueError):
            check(rows, 56, 12000, signals=True, research=True)

    def test_focused_counts_track_archive_restore_conflicts_and_provider(self):
        for row in self.rows:
            groups = row['counts']['Iter'] // 8
            row['focused'] = dict(visible=groups, hidden=groups, changes=groups*2, conflicts=groups*2, calls=groups*2)
        result = check(self.rows, 56, 12000, focused=True)
        self.assertEqual(result['focused_counts'], dict(visible=7, hidden=7, changes=14, conflicts=14, calls=14))
        for flag in (False, 1):
            with self.assertRaises(ValueError):
                check(self.rows, 56, 12000, focused=flag)
        for field, value in [('visible', True), ('hidden', 0), ('calls', 3), ('conflicts', 1),
                             ('changes', 2.0), ('extra', 0)]:
            bad = deepcopy(self.rows)
            bad[0]['focused'][field] = value
            with self.subTest(field=field), self.assertRaises(ValueError):
                check(bad, 56, 12000, focused=True)
        self.rows[1].pop('focused')
        with self.assertRaises(ValueError):
            check(self.rows, 56, 12000, focused=True)

    def test_detail_conserves_each_window_and_separates_faults(self):
        row = sample(8, 8)
        row.update(replacements_ms=[10], phases_us=[], p95_ms=110, max_ms=110)
        for i in range(1, 9):
            parts = dict(submit=5000, events=45000, read=700, retry=1200, verify=5)
            if i in (2, 4, 8):
                parts['stop'] = 2300
            if i == 6:
                parts['replay'] = 58095
            if i == 7:
                parts = dict(stop=2600, reject=1200, verify=0)
            if i == 8:
                parts['faultCheck'] = 10001
            row['phases_us'].append([i, parts])
        result = check([row], 8, 12000, 8, phases=True)['breakdown']
        self.assertEqual(result['times_ms']['stop']['n'], 4)
        self.assertEqual(result['times_ms']['cycle']['maximum'], 110)
        self.assertEqual(result['times_ms']['faultCheck']['n'], 1)
        self.assertEqual(result['largest_step_in_cycles_ge_100_ms'], {'replay': 1})
        consent = deepcopy(row)
        consent['focused'] = dict(visible=1, hidden=1, changes=2, conflicts=2, calls=2)
        consent['phases_us'][0][1]['focus'] = 1000
        with self.assertRaises(ValueError):
            check([consent], 8, 12000, 8, phases=True, focused=True)
        consent['phases_us'][5][1]['focus'] = 1000
        consent.update(max_ms=111, p95_ms=111)
        proof = check([consent], 8, 12000, 8, phases=True, focused=True)
        self.assertEqual(proof['breakdown']['times_ms']['focus']['n'], 2)
        consent['phases_us'][1][1]['focus'] = 1000
        with self.assertRaises(ValueError):
            check([consent], 8, 12000, 8, phases=True, focused=True)
        live = json.loads(json.dumps(row))
        live.update(signals_sent=4, research=dict(starts=2, completions=1, withdrawals=1))
        with self.assertRaises(ValueError):
            check([live], 8, 12000, 8, signals=True, phases=True, research=True)
        live['phases_us'][3][1]['research'] = 2000
        stats = check([live], 8, 12000, 8, signals=True, phases=True, research=True)
        self.assertEqual(stats['breakdown']['times_ms']['research']['p95'], 2.0)
        live['phases_us'][0][1]['research'] = 2000
        with self.assertRaises(ValueError):
            check([live], 8, 12000, 8, signals=True, phases=True, research=True)
        with self.assertRaises(ValueError):
            check([row], 8, 12000, 8)
        for change in ('phase', 'time', 'order', 'fault', 'drop', 'type'):
            bad = deepcopy(row)
            seq = bad['phases_us']
            if change == 'phase':
                seq[0][1]['stop'] = 0
            elif change == 'time':
                seq[5][1]['replay'] -= 1
            elif change == 'order':
                seq[3][0] = 5
            elif change == 'fault':
                seq[-1][1]['faultCheck'] = 9999
            elif change == 'type':
                seq[-2][1]['verify'] = False
            else:
                seq.pop()
            with self.subTest(change=change), self.assertRaises(ValueError):
                check([bad], 8, 12000, 8, phases=True)

    def test_replay_requires_the_original_run_and_complete_summary(self):
        info = dict(schema=1, revision='a'*40, platform='win32', sockets=3, upstream='controlled',
                    start_unix=1234567, interval_ms=12000, cycles=56, signals=True)
        for row in self.rows:
            row['signals_sent'] = row['counts']['Iter']//2
        summary = {**info, **check(self.rows,56,12000,signals=True), 'passed':True}
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            run, data, out = (path / name for name in ('run.json','samples.jsonl','summary.json'))
            data.write_text(''.join(json.dumps(row)+'\n' for row in self.rows))
            run.write_text(json.dumps(info))
            with self.assertRaises(FileNotFoundError):
                replay(path)
            for k, v in [('passed',1),('windows',4.0),('signals_sent',27),('start_unix',1234568),
                         ('revision','b'*40),('counts',{}),('resources',{})]:
                out.write_text(json.dumps({**summary,k:v}))
                with self.subTest(field=k), self.assertRaises(ValueError):
                    replay(path)
            out.write_text(json.dumps(summary))
            self.assertEqual(replay(path),summary)
            for k,v in [('schema',True), ('revision','unexpected'), ('sockets',1), ('upstream','different')]:
                run.write_text(json.dumps({**info,k:v}))
                with self.subTest(field=k), self.assertRaises(ValueError):
                    replay(path)
            run.write_text(json.dumps(info))
            data.write_text(''.join(json.dumps(row)+'\n' for row in self.rows[:-1]))
            with self.assertRaises(ValueError):
                replay(path)

    def test_cycles_and_windows(self):
        for bad in [[], None, self.rows[:-1], self.rows[1:], self.rows[::-1],
                    self.rows+[self.rows[-1]], [sample(8,8),sample(56,48)],
                    [self.rows[0],None]+self.rows[2:]]:
            with self.assertRaises(ValueError):
                check(bad,56,12000)
        for cycles,interval in [(0,1), (7,1000), (56,100), (56,65000), (50,12000), (56.0,12000)]:
            with self.assertRaises(ValueError):
                check(self.rows, cycles,interval)

    def test_replacement_count_and_time_match_the_window(self):
        rows=deepcopy(self.rows)
        for row,values in zip(rows,[[],[1.5],[2,3.1],[]],strict=True):
            row['replacements_ms']=values
        self.assertEqual(check(rows,56,12000,16)['replacements'],dict(count=3,median_ms=2,maximum_ms=3.1))
        for freq in (0,True,2,57,-8,24,64):
            with self.assertRaises(ValueError):
                check(rows,56,12000,freq)
        for field in (None,[],[True],[float('nan')],[0],[84],[2,2]):
            rows[1]['replacements_ms']=field
            with self.assertRaises(ValueError):
                check(rows,56,12000,16)

    def test_signals_sent_in_every_window(self):
        rows=deepcopy(self.rows)
        for row in rows:
            row['signals_sent']=row['counts']['Iter']//2
        self.assertEqual(check(rows,56,12000,signals=True)['signals_sent'],28)
        with self.assertRaises(ValueError):
            check(rows,56,12000)
        for value in [True, None, 0, 11, 12.0, 13]:
            rows[1]['signals_sent']=value
            with self.assertRaises(ValueError):
                check(rows,56,12000,signals=True)

    def test_inconsistent_counts(self):
        for key in self.rows[0]['counts']:
            rows = deepcopy(self.rows)
            rows[0]['counts'][key] = -1
            with self.assertRaises(ValueError, msg=key):
                check(rows,56,12000)
            rows[0]['counts'].pop(key)
            with self.assertRaises(ValueError, msg=key):
                check(rows,56,12000)
        rows = deepcopy(self.rows)
        rows[1]['counts']['Events'] = 64
        with self.assertRaises(ValueError):
            check(rows,56,12000)

    def test_reject_bad_samples(self):
        for key,value in [('n', False),('id','other'),('elapsed_s',1),('elapsed_s',9999),
                          ('goroutines',0),('heap_bytes',-23),('db_bytes',None),('db_connections',2),
                          ('p95_ms',84.0),('max_ms',float('inf')),('p95_ms',float('nan')),
                          ('p95_ms',False),('db_connections',True),('counts',{})]:
            rows = deepcopy(self.rows)
            rows[1][key] = value
            with self.assertRaises(ValueError,msg=key):
                check(rows,56,12000)
            del rows[1][key]
            with self.assertRaises(ValueError,msg=key):
                check(rows,56,12000)


if __name__=='__main__':
    unittest.main()
