"""Adversarial checks for the paired CPU cancellation evaluator."""

from copy import deepcopy
import json
from pathlib import Path
import tempfile
import unittest

import eval_rag_interrupt as ev


class InterruptEvaluator(unittest.TestCase):
    def setUp(self):
        self.revision = "c" * 40
        self.rows = [dict(id="interruption", n=i, work="embed" if i in (2, 4) else "rerank",
                          replaced=i == 0, equal=True, calls=2, revision=ev.pinned_model(),
                          dispatch_ms=8.1, release_ms=i+.5, resume_ms=1200 if not i else i*10)
                     for i in range(6)]

    def test_compare_matching_work_separately(self):
        result = ev.summarize(self.rows, 1, self.revision)["profiles"]
        self.assertEqual(result["warm_rerank"]["resume_ms"], dict(n=3, p50=30, p95=50, maximum=50))
        self.assertEqual(result["warm_embed"]["resume_ms"]["n"], 2)
        self.assertEqual(result["warm_all"]["resume_ms"]["n"], 5)
        self.assertEqual(result["restart_rerank"]["resume_ms"]["p50"], 1200)

    def test_no_ambiguous_or_foreign_runs(self):
        for revision, rounds, rows in (("unknown", 1, self.rows), (self.revision, True, self.rows),
                                      (self.revision, 2, self.rows), (self.revision, 1, self.rows[::-1]),
                                      (self.revision, 1, self.rows[:-1]), (self.revision, 0, [])):
            with self.assertRaises(ValueError):
                ev.summarize(rows, rounds, revision)

    def test_fail_closed_on_wrong_controls_leaked_fields_bad_clocks_or_wrong_scores(self):
        for key, value in [("n", False), ("work", "embed"), ("replaced", 1), ("replaced", False),
                           ("revision", "c"*64), ("query", "unwanted"), ("calls", 2.0), ("calls", 3),
                           ("equal", 1), ("equal", False), ("dispatch_ms", 0), ("release_ms", 750.1),
                           ("release_ms", -1), ("resume_ms", True), ("resume_ms", float("nan")),
                           ("resume_ms", float("inf")), ("resume_ms", 0)]:
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                ev.summarize([dict(self.rows[0], **{key: value}), *self.rows[1:]], 1, self.revision)

    def test_require_passing_live_test(self):
        run = dict(exit=0, parse_errors=0, tests={ev.TEST: dict(status="pass")},
                   events=[dict(row, test=ev.TEST) for row in self.rows])
        self.assertEqual(ev.measured(run, 1), self.rows)
        for patch in ({"exit": 1}, {"parse_errors": 1}, {"tests": {ev.TEST: dict(status="skip")}},
                      {"events": run["events"][:-1]}, {"events": [dict(test="Other")]*6}):
            with self.assertRaises(ValueError):
                ev.measured(dict(run, **patch), 1)

    def test_replay_detects_rounded_away_changes_and_duplicate_keys(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)/"trials"
            report = ev.save(folder, self.rows, 1, self.revision)
            self.assertEqual(ev.replay(folder), report)
            rows = deepcopy(self.rows)
            rows[1]["resume_ms"] += .00001
            (folder/"events.json").write_text(json.dumps(rows))
            with self.assertRaises(ValueError):
                ev.replay(folder)
            (folder/"events.json").write_text('[{"n":1,"n":1}]')
            with self.assertRaises(ValueError):
                ev.load(folder/"events.json")


if __name__ == "__main__":
    unittest.main()
