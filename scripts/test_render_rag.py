import json
import re
import unittest

from eval_rag import COHORTS, ORDERS
from render_rag import MARKER, PAGE, PLANS, encode, payload, render
from verify_rag import DEFAULT, verify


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
            for key in PLANS:
                stats = group["stats"][key]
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


if __name__ == "__main__":
    unittest.main()
