import copy
import unittest

from eval_rag import (AUDIT, MODES, ORDERS, Case, check_turn, expected_chars, meets_plan,
                      metric_refs, pinned_model, references, summarize)


def trial_receipt():
    # An intentionally imperfect system with a structurally valid empty
    # prediction for every review question. The grader must count all misses.
    suite = "fresh"
    name = AUDIT + "/" + suite
    cases = references(suite)
    models = {"vector_model": "local/bge-small-zh-v1.5", "reranker": "local/bge-reranker-v2-m3-int8"}
    rows = [
        dict(id="models", models=models, revision=pinned_model(), test=AUDIT, load_ms=500, suite=suite),
        dict(id="build/fresh", documents=84, batches=6, builds=2, bytes=84*2048,
             build_ms=200, refresh_ms=3, test=name),
    ]
    for key in cases:
        for mode, route in zip(MODES, ("", "focused_empty", "indexed_reranked_empty")):
            row = dict(id=key, variant=mode, refs=[], route=route, calls=1, checks=0, queries=0,
                       pairs=0, pair_count=0, query_ms=0, pair_ms=0, ms=10, chars=0,
                       extra=expected_chars([], mode), test=name)
            if mode == "indexed":
                row.update(queries=1, pairs=1, query_ms=1, pair_ms=2, logits=[-2], pair_refs=[1],
                           pair_count=1, ranks={m: [1] for m in ORDERS})
            rows.append(row)
    return dict(exit=0, tests={k: dict(status="pass") for k in (AUDIT, name)}, parse_errors=0, events=rows)


class RetrievalChecks(unittest.TestCase):
    def test_multisource_review_scopes_and_partial_credit(self):
        corpora = []
        for tag, n in (("parts_dev", 4), ("parts_check", 16)):
            cases = references(tag)
            corpus = set(next(iter(cases.values())).notes)
            self.assertEqual((len(corpus), len(cases)), (15*n, 6*n))
            self.assertTrue(all(case.corpus == tag and key.startswith(tag + "/") for key, case in cases.items()))
            self.assertEqual(sum(len(case.required) == 2 for case in cases.values()), 3*n)
            self.assertEqual(sum(not case.required for case in cases.values()), n)
            partial = next(c for c in cases.values() if c.group == "partial")
            source, = partial.required
            delivered = metric_refs([source, (source + 1) % len(corpus)], partial)
            self.assertEqual((delivered["hit"], delivered["extra_sources"], delivered["strict"]), (1, 1, 0))
            corpora.append(corpus)
        self.assertTrue(corpora[0].isdisjoint(corpora[1]))

    def test_reference_counts_and_remapping(self):
        direct, shared, review = (references(k) for k in ("regression", "shared", "fresh"))
        self.assertEqual(set(direct), set(shared))
        self.assertEqual(sum(bool(r.required) for r in direct.values()), 99)
        self.assertEqual(sum(not r.required for r in direct.values()), 29)
        self.assertEqual(sum(bool(r.required) for r in review.values()), 60)
        self.assertEqual(sum(len(r.required) == 2 for r in review.values()), 12)
        for key, value in direct.items():
            migrated = shared[key]
            self.assertEqual(len(migrated.notes), 1407)
            self.assertEqual([value.notes[i] for i in value.required],
                             [migrated.notes[i] for i in migrated.required])

    def test_rubric(self):
        both = Case("trial", ("a", "b", "c", "d"), (0, 2), "multi")
        miss = metric_refs([1, 2], both)
        self.assertEqual((miss["hit"], miss["first"], miss["matched"], miss["strict"]), (0, 0, 1, 0))
        self.assertEqual(miss["reciprocal"], .5)
        self.assertLess(miss["ndcg"], 1)
        self.assertEqual(metric_refs([2], both, 1)["ndcg"], 1)
        self.assertLess(metric_refs([2], both, 4)["ndcg"], 1)
        with self.assertRaises(ValueError):
            metric_refs([2, 0], both, 1)
        self.assertEqual(metric_refs([2, 0], both)["strict"], 1)
        self.assertEqual(metric_refs([2, 0, 1], both)["hit"], 1)
        self.assertEqual(metric_refs([2, 0, 1], both)["strict"], 0)
        empty = Case("trial", both.notes, (), "empty")
        self.assertEqual(metric_refs([], empty)["strict"], 1)
        self.assertEqual(metric_refs([1], empty)["wrong"], 1)
        self.assertEqual(metric_refs([1], empty)["hit"], 0)

    def test_all_empty_predictions_are_not_correct(self):
        result = summarize(trial_receipt(), "fresh", "local")
        self.assertEqual(result["totals"]["indexed"]["strict"], 24)
        self.assertEqual(result["totals"]["indexed"]["hit"], 0)
        self.assertEqual(len(result["differences"]["miss"]), 60)
        with self.assertRaises(ValueError):
            meets_plan(result)

    def test_invalidate_forged_receipts(self):
        original = trial_receipt()
        for change in (
                lambda r: r["events"].pop(),
                lambda r: r["events"].append(r["events"][2]),
                lambda r: r.update(exit=1),
                lambda r: r.update(parse_errors=1),
                lambda r: r["tests"].pop(AUDIT),
                lambda r: r["events"][0].update(suite="shared"),
                lambda r: r.update(exit=False),
                lambda r: r.update(parse_errors=None),
                lambda r: r["tests"].update(extra=dict(status="pass")),
                lambda r: r["events"][0].update(revision="a"*64),
                lambda r: r["events"][0].update(revision="bad"),
                lambda r: r["events"][0].update(models={}),
                lambda r: r["events"][1].update(documents=83),
                lambda r: r["events"][1].update(batches=7),
                lambda r: r["events"][1].update(bytes=0),
                lambda r: r["events"][4].update(route="indexed_fallback"),
                lambda r: r["events"][4].update(calls=2),
                lambda r: r["events"][4].update(query_ms=-1),
                lambda r: r["events"][4].update(ms=float("nan")),
                lambda r: r["events"][4].update(pair_count=12),
                lambda r: r["events"][4].update(logits=[float("inf")]),
                lambda r: r["events"][4].update(logits="x"),
                lambda r: r["events"][2].update(logits=[]),
                lambda r: r["events"][4].update(pair_refs=[True]),
                lambda r: r["events"][4].update(queries=2),
                lambda r: r["events"][4].update(extra=0),
                lambda r: r["events"][4].update(checks=1),
                lambda r: r["events"][4].update(test="different"),
                lambda r: r["events"][4]["ranks"].pop("bm25"),
                lambda r: r["events"][4]["ranks"].update(rrf=[0, 0]),
                lambda r: r["events"][4]["ranks"].update(vector=[84])):
            broken = copy.deepcopy(original)
            change(broken)
            with self.assertRaises(ValueError):
                summarize(broken, "fresh", "local")

    def test_incorrect_source_or_guard_cannot_pass(self):
        case = Case("trial", ("甲", "乙"), (0,), "literal")
        sample = trial_receipt()["events"][4]
        sample.update(refs=[1], checks=1, chars=1, extra=expected_chars(["乙"], "indexed"),
                      logits=[5.0], route="indexed_reranked")
        check_turn(sample, case, "local")
        self.assertEqual(metric_refs(sample["refs"], case)["hit"], 0)
        pair = {**sample, "pair_refs": [1, 0], "pair_count": 2, "refs": [1, 0], "chars": 2,
                "extra": expected_chars(["乙", "甲"], "indexed")}
        check_turn({**pair, "logits": [3., 2.]}, case, "local")
        with self.assertRaises(ValueError):
            check_turn({**pair, "logits": [2., 3.]}, case, "local")
        for changes in (dict(checks=0), dict(chars=2), dict(refs=[0]), dict(refs=[-1]),
                        dict(refs=[1, 1]), dict(refs=[True])):
            with self.assertRaises(ValueError):
                check_turn({**sample, **changes}, case, "local")

    def test_plan_thresholds_are_strict(self):
        stats = {"hit": 61, "first": 31, "wrong": 23, "extra": 12415}
        result = {"cohort": "regression", "totals": {"indexed": stats}}
        self.assertTrue(meets_plan(result))
        for k, value in dict(hit=60, first=30, wrong=24, extra=12416).items():
            result["totals"]["indexed"] = {**stats, k: value}
            self.assertFalse(meets_plan(result))


if __name__ == "__main__":
    unittest.main()
