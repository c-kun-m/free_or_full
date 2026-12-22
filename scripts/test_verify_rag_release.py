import copy
from pathlib import Path
import unittest
from unittest.mock import patch

import verify_rag_release as release
from eval_rag import Case


class ReleaseDecisions(unittest.TestCase):
    def test_compare_same_host_across_revisions_requires_complete_paired_runs(self):
        before, after = Path("before"), Path("after")
        with self.assertRaises(ValueError):
            release.same_host(before, None, None, None)
        with self.assertRaises(ValueError):
            release.same_host(before, before, after, None)

        def simulate(name, path):
            rev = "b" if path.name.startswith("before-") else "a"
            return dict(revision=rev * 40, run=dict(events=[dict(id=name, variant="indexed", refs=[0])]))

        def mixed(name, path):
            record = simulate(name, path)
            if path.name == "after-shared":
                record["revision"] = "e" * 40
            return record

        with (patch.object(release, "measured", side_effect=simulate) as read,
              patch.object(release, "profile", return_value={})):
            report = release.same_host(before, before.with_name("before-scale"), after, after.with_name("after-scale"))
            self.assertEqual((report["before"], report["after"]), ("b" * 40, "a" * 40))
            self.assertEqual(set(report["matched"]), set(release.parts.SETS) | {"scale"})
            read.side_effect = mixed
            with self.assertRaisesRegex(ValueError, "mix commits"):
                release.same_host(before, None, after, None)

    def test_aggregate_ties_do_not_hide_individual_changes(self):
        source = release.load(release.main_review.DEFAULT/"local-fresh.json")
        modified = copy.deepcopy(source)
        rows = [row for row in modified["run"]["events"] if row.get("variant") == "indexed" and row["refs"]]
        rows[0]["ms"] = .001
        modified["run"]["events"].reverse()
        self.assertEqual(release.check(source, modified, "fresh")["turns"], 252)
        rows[0]["refs"], rows[1]["refs"] = rows[1]["refs"], rows[0]["refs"]
        with self.assertRaisesRegex(ValueError, "refs"):
            release.check(source, modified, "fresh")

    def test_keep_scores_calls_controls_and_routes(self):
        item = dict(id="same", variant="indexed", queries=1, logits=[.11], route="indexed_reranked", refs=[4])
        before = dict(run=dict(events=[item]))
        for patch in ({"queries": 2}, {"logits": [.110001]}, {"route": "indexed_fallback"},
                      {"variant": "baseline"}, {"refs": [4.0]}):
            with self.subTest(patch=patch), self.assertRaises(ValueError):
                release.check(before, dict(run=dict(events=[dict(item, **patch)])), "comparison")
        with self.assertRaises(ValueError):
            release.decisions(dict(run=dict(events=[item, item])))

    def test_portable_comparison_distinguishes_empty_results_and_order(self):
        def record(revision, values):
            rows = [dict(id=str(i), variant="indexed", refs=refs, pair_refs=[1, 2], logits=[1, .5],
                         ranks={}, route="used" if refs else "empty") for i, refs in enumerate(values)]
            rows.append(dict(id="a", variant="baseline", refs=[1], route="control"))
            return dict(revision=revision, run=dict(events=rows))

        a = record("a", [[1, 2], [1], [], [1]])
        b = record("a", [[2, 1], [2], [], []])
        b["run"]["events"][1]["logits"] = [.99, .51]
        diff = release.cross_platform(a, b)
        self.assertEqual(diff["counts"], dict(queries=4, rawOrder=0, pairInputs=0, scores=1, route=1,
                                              empty=1, membership=2, orderOnly=1))
        self.assertEqual(len(diff["changes"]), 3)
        self.assertEqual(diff["changes"][1]["secondaryCandidates"], [1, 2])
        self.assertEqual(diff["changes"][1]["secondaryScores"], [.99, .51])
        with self.assertRaisesRegex(ValueError, "revision"):
            release.cross_platform(a, dict(b, revision="different"))
        b["run"]["events"][-1]["refs"] = [2]
        with self.assertRaisesRegex(ValueError, "control"):
            release.cross_platform(a, b)

    def test_scale_preserves_preview_rank_not_duration(self):
        item = dict(id="one", name="corpus", preview=dict(refs=[2, 3], ms=1), refs=[3])
        first = dict(run=dict(events=[item]))
        second = copy.deepcopy(first)
        preview = second["run"]["events"][0]["preview"]
        preview["ms"] = 100
        self.assertEqual(release.check(first, second, "same")["turns"], 1)
        preview["refs"].reverse()
        with self.assertRaisesRegex(ValueError, "preview"):
            release.check(first, second, "changed")

    def test_preview_is_a_menu_not_an_automatic_delivery_or_refusal(self):
        def entry(menu, sent):
            return dict(preview=dict(refs=menu), refs=sent)

        cases = {k: Case("s", ("a", "b", "c"), needs, "test") for k, needs in
                 (("menu", (0, 1)), ("auto", (1,)), ("miss", (0,)), ("none", ()), ("both", (2,)))}
        rows = dict(menu=entry([1, 2, 0], [0]), auto=entry([], [1]), miss=entry([2], []),
                    none=entry([0], []), both=entry([2], [2]))
        self.assertEqual(release.opportunity(rows, cases), dict(
            answerable=4, previewAt=[1, 1, 2, 2], automatic=2, previewOnly=1, automaticOnly=1, missedBoth=1,
            multi=1, previewMulti=1, automaticMulti=0, noAnswer=1, noAnswerWithMenu=1, noAnswerSent=0))
        del rows["menu"]
        with self.assertRaises(ValueError):
            release.opportunity(rows, cases)
