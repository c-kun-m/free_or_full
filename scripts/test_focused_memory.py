import math
import unittest

from eval_focused_memory import assess, cases, summarize, AUDIT, SUPPORT


class FocusedGraderTests(unittest.TestCase):
    def setUp(self):
        self.event = dict(split="dev", temporary=False, focused=True, needed=2, matched=2, matches=[[1], [0]],
                          id="x", snippets=2, chars=18, extra_prompt_chars=64, checks=1, calls=1, samples_ms=[0.9])
        self.expected = "dev", 2, False

    def test_repeated_fact_is_not_a_second_piece_of_evidence(self):
        valid = assess(self.event, self.expected, 1)
        self.assertEqual(valid["outcome"], "pass")
        duplicate = dict(self.event, matched=1, matches=[[0], [0]])
        self.assertEqual(assess(duplicate, self.expected, 1)["outcome"], "missing_evidence")
        combined = dict(self.event, snippets=1, matches=[[1, 0]])
        self.assertEqual(assess(combined, self.expected, 1)["outcome"], "pass")

    def test_rejects_invented_coverage_and_impossible_timing(self):
        for change in (dict(calls=2), dict(checks=0), dict(samples_ms=[math.inf]), dict(samples_ms=[-1.0]),
                       dict(samples_ms=[]), dict(temporary=True), dict(snippets=5),
                       dict(matched=1), dict(matches=[[1], [2]]), dict(matches=[[1], [False]]),
                       dict(matches=[[1, 1], [0]]), dict(matches=[]), dict(extra_prompt_chars=2)):
            with self.subTest(change=change), self.assertRaises(ValueError):
                assess(dict(self.event, **change), self.expected, 1)

    def test_complete_coverage_does_not_hide_surplus_evidence(self):
        full = assess(self.event, self.expected, 1)
        self.assertEqual(full["unmatched"], 0)
        data = dict(self.event, snippets=3, matches=[[1], [], [0]])
        mixed = assess(data, self.expected, 1)
        self.assertEqual(mixed["outcome"], "surplus_evidence")
        self.assertEqual(mixed["unmatched"], 1)

    def test_no_evidence_and_temporary_gate(self):
        none = dict(self.event, needed=0, matched=0, matches=[[], []])
        self.assertEqual(assess(none, ("dev", 0, False), 1)["outcome"], "unrelated_evidence")
        none.update(temporary=True, samples_ms=None)
        with self.assertRaises(ValueError):
            assess(none, ("dev", 0, True), 1)
        none.update(matches=[], checks=0, snippets=0, chars=0, extra_prompt_chars=0)
        self.assertEqual(assess(none, ("dev", 0, True), 1)["outcome"], "pass")

    def test_surplus_changes_paired_score_in_both_directions(self):
        run = dict(exit=0, parse_errors=0, tests={name: {"status": "pass"} for name in [AUDIT, *SUPPORT]},
                   events=[])
        targets = []
        for key, (split, needed, temporary) in cases().items():
            for variant in ("baseline", "focused"):
                name = f"{AUDIT}/{key}/{variant}"
                run["tests"][name] = {"status": "pass"}
                event = dict(test=name, id=key, split=split, temporary=temporary, focused=variant == "focused",
                             needed=needed, matched=needed, matches=[list(range(needed))] if needed else [],
                             snippets=int(bool(needed)), chars=8 if needed else 0,
                             extra_prompt_chars=64 if needed else 0, checks=int(bool(needed)), calls=1,
                             samples_ms=[] if temporary else [0.5])
                if needed and len(targets) < 2 and event["focused"] == bool(targets):
                    if not targets or key != targets[0]:
                        event.update(snippets=2, chars=12)
                        event["matches"].append([])
                        targets.append(key)
                run["events"].append(event)
        result = summarize(run, 1)
        self.assertEqual(result["wins"], targets[:1])
        self.assertEqual(result["losses"], targets[1:])
        for variant, key in zip(("baseline", "focused"), targets, strict=True):
            self.assertEqual(result["totals"][variant]["exact"], 23)
            self.assertEqual(result["totals"][variant]["unmatched"], 1)
            self.assertEqual(result["totals"][variant]["surplus"], [key])

    def test_neither_skipped_nor_missing_cases_can_improve_rate(self):
        run = dict(exit=0, parse_errors=0, tests={key: dict(status="pass") for key in [AUDIT, *SUPPORT]}, events=[])
        with self.assertRaisesRegex(ValueError, "Missing comparison"):
            summarize(run, 1)
        run["tests"][SUPPORT[0]]["status"] = "skip"
        with self.assertRaisesRegex(ValueError, "scope controls"):
            summarize(run, 1)
        self.assertEqual(len(cases()), 24)


if __name__ == "__main__":
    unittest.main()
