import copy
import json
import re
import unittest

from eval_rag import COHORTS, ORDERS, references
from render_rag import MARKER, PAGE, PLANS, encode, paired_evidence, payload, render, token_summary
from verify_rag import DEFAULT, load, verify


class OfflineReview(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.data = payload()

    def test_checked_in_page_has_no_remote_inputs(self):
        page = PAGE.read_text(encoding="utf-8")
        self.assertEqual(render(page, self.data), page)
        self.assertLess(len(page.encode("utf-8")), 1 << 20)
        self.assertIn("default-src 'none'", page)
        self.assertIn("connect-src 'none'", page)
        self.assertNotRegex(page, r'(?i)(?:https?://|websocket|XMLHttpRequest|fetch\(|innerHTML|localStorage)')
        ids = re.findall(r' id="([^"]+)"', page)
        self.assertEqual(len(ids), len(set(ids)))
        with self.assertRaises(ValueError):
            render(page + MARKER, self.data)

    def test_inert_text_cannot_close_the_embedded_data_block(self):
        example = {"source": "</script><script>bad()</script>&\u2028\u2029"}
        encoded = encode(example)
        self.assertEqual(json.loads(encoded), example)
        self.assertNotRegex(encoded, "[<>&\u2028\u2029]")

    def test_reconstruct_metrics_and_rankings_from_displayed_evidence(self):
        report = verify(DEFAULT)["results"]
        for cohort in COHORTS:
            group = self.data["runs"][cohort]
            rows = group["rows"]
            self.assertEqual(len({r["id"] for r in rows}), len(rows))
            for key in (*PLANS, "apple"):
                stats = group["stats"][key] if key != "apple" else group["paired"]["secondary"]
                refs = [(set(row["want"]), set(row["methods"][key]["s"])) for row in rows]
                self.assertEqual(stats["hit"], sum(bool(want) and want <= got for want, got in refs))
                self.assertEqual(stats["wrong"], sum(not want and bool(got) for want, got in refs))
                self.assertEqual(stats["strict"], sum(want == got for want, got in refs))
                self.assertEqual(stats["extra"], sum(r["methods"][key]["c"] for r in rows))
                self.assertTrue(all(0 <= i < len(self.data["sources"]) for w, g in refs for i in w | g))
            orders = report["local-" + cohort]["raw_orders"]
            for n, key in enumerate(ORDERS):
                refs = [(set(row["want"]), set(row["ranks"][n])) for row in rows]
                self.assertEqual(orders[key]["4"]["hit"], sum(bool(w) and w <= g for w, g in refs))
                self.assertEqual(orders[key]["4"]["wrong"], sum(not w and bool(g) for w, g in refs))
            self.assertEqual(group["stats"]["indexed"]["total"], len(rows))

    def test_compare_the_same_candidates_and_reject_unmatched_evidence(self):
        cases = references("fresh")
        source = load(DEFAULT/"local-fresh.json")
        report = load(DEFAULT.with_name("v011-platforms.json"))["comparison"]["fresh"]
        changed = [r for r in self.data["runs"]["fresh"]["rows"] if r["pairs"]["mac"] is not None]
        self.assertEqual({r["id"] for r in changed}, {"fresh/Q04", "fresh/Q16", "fresh/Q81"})
        shoe = next(r for r in changed if r["id"] == "fresh/Q16")
        self.assertEqual(shoe["want"], shoe["methods"]["indexed"]["s"])
        self.assertEqual(shoe["methods"]["apple"]["s"], [])
        self.assertGreater(shoe["pairs"]["win"][0], -1)
        self.assertLess(shoe["pairs"]["mac"][0], -1)
        for key in ("primary", "secondary", "secondaryScores", "secondaryCandidates"):
            with self.subTest(key=key):
                bad = copy.deepcopy(report)
                bad["changes"][0][key].pop()
                with self.assertRaises(ValueError):
                    paired_evidence(cases, source, bad)
        report["counts"]["rawOrder"] = 1
        with self.assertRaises(ValueError):
            paired_evidence(cases, source, report)

    def test_offline_token_table_and_changed_input(self):
        stats = self.data["runs"]["fresh"]["stats"]
        self.assertEqual(stats["indexed"]["tokens"]["added"], 2480)
        self.assertEqual(stats["baseline"]["tokens"]["added"], 3966)
        tokens = load(DEFAULT.with_name("v011-tokens.json"))
        summary = load(DEFAULT/"summary.json")
        for field in ("receiptSha256", "counts"):
            trial = copy.deepcopy(tokens)
            if field == "receiptSha256":
                trial["receiptSha256"]["local-fresh"] = "unknown"
            else:
                trial["results"]["local-fresh"]["totals"]["indexed"]["added"] += 1
            with self.assertRaises(ValueError):
                token_summary(trial, "local-fresh", summary, 84)

    def test_preview_records_are_actual_menus_on_the_same_corpus_only(self):
        items = self.data["runs"]["fresh"]["rows"]
        def menu(row):
            return bool(row["want"]) and set(row["want"]) <= set(row["menu"])

        self.assertEqual(sum(map(menu, items)), 59)
        self.assertEqual(sum(menu(r) and len(r["want"]) == 2 for r in items), 12)
        self.assertEqual(sum(not r["want"] and bool(r["menu"]) for r in items), 24)
        self.assertTrue(all("menu" not in r for r in self.data["runs"]["shared"]["rows"]))
        self.assertEqual(self.data["scale"][0]["coverage"]["previewAt"], [43, 57, 59, 59])


if __name__ == "__main__":
    unittest.main()
