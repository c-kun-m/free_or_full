import copy
import unittest

import eval_rag
import verify_rag_parts as trial


class PartsReview(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.info = trial.verify()
        cls.before, cls.after = [trial.load(trial.FOLDER / (role+"-parts_check.json")) for role in trial.ROLES]

    def test_published_trial_failed_the_partial_evidence_condition(self):
        self.assertFalse(self.info["eligible"])
        self.assertEqual({k for k, v in self.info["gates"].items() if not v}, {"partial"})
        self.assertEqual(len(self.info["changes"]["parts_check"]), 3)
        for group in eval_rag.COHORTS:
            self.assertEqual(self.info["changes"][group], [])

    def test_control_or_score_change_in_one_turn_is_detected(self):
        for variant, key in (("baseline", "refs"), ("indexed", "logits"), ("indexed", "pair_refs")):
            damaged = copy.deepcopy(self.after)
            event = next(t for t in damaged["run"]["events"] if t.get("variant") == variant and t.get(key))
            event[key][0] += 1
            with self.assertRaisesRegex(ValueError, "changed control"):
                trial.paired(self.before, damaged)

    def test_new_single_disclosure_still_fails_even_with_better_totals(self):
        before = eval_rag.summarize(self.before["run"], "parts_check", "local")
        after = eval_rag.summarize(self.after["run"], "parts_check", "local")
        solo = next(k for k, case in eval_rag.references("parts_check").items() if case.group == "single")
        reg = dict(cohort="regression", totals=dict(indexed=self.info["results"]["trial"]["regression"]["totals"]))
        checks = trial.gates(before, after, [{"question": solo}], reg)
        self.assertFalse(checks["single"])
        after["totals"]["indexed"]["extra"] *= 2
        self.assertFalse(trial.gates(before, after, [], reg)["characters"])
