import copy
import unittest

import verify_rag_release as release


class ReleaseDecisions(unittest.TestCase):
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
