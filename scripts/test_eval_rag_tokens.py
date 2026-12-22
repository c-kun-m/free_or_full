"""Check prompt reconstruction and token accounting without any tokenizer, model or network."""

import copy
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import eval_rag_tokens as costs


class TokenAccounting(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.record = costs.load(costs.review.DEFAULT/"local-fresh.json")

    def test_character_control_matches_the_harness(self):
        counts = costs.count(self.record, "fresh", len)
        self.assertEqual(counts["questions"], 84)
        for method, expected in zip(costs.audit.MODES, (6995, 5611, 4406)):
            row = counts["totals"][method]
            self.assertEqual(row["added"], expected)
            self.assertEqual(counts["questionOnly"] + expected, row["currentUserText"])
            self.assertEqual(row["shorter"] + row["longer"] + row["unchanged"], 84)
        self.assertEqual(costs.audit.prompt_prefix([], "baseline"), "")
        self.assertIn("不可猜测", costs.audit.prompt_prefix([], "indexed"))
        self.assertIn(r"\u003c\u0026\u003e\u2028", costs.audit.prompt_prefix(["<&>\u2028"], "indexed"))

    def test_cannot_sum_tokenized_segments(self):
        with patch.object(costs.audit, "references", return_value={"k": costs.audit.Case("fresh", ("abc",), (), "x")}), \
                patch.object(costs, "questions", return_value={"k": "QUESTION"}):
            rows = [dict(id="k", variant=v, refs=[0], extra=len(costs.audit.prompt_prefix(["abc"], v)))
                    for v in costs.audit.MODES]

            def nonadditive(text):
                return 9 if "\nQUESTION" in text else 2

            totals = costs.count(dict(run=dict(events=rows)), "fresh", nonadditive)["totals"]
            self.assertEqual(totals["indexed"]["added"], 7)

    def test_missing_duplicate_or_wrong_envelope(self):
        for change in ("drop", "duplicate", "extra"):
            record = copy.deepcopy(self.record)
            rows = record["run"]["events"]
            turn = next(row for row in rows if row.get("variant") == "indexed")
            if change == "drop":
                rows.remove(turn)
            elif change == "duplicate":
                rows.append(turn)
            else:
                turn["extra"] += 1
            with self.assertRaises(ValueError):
                costs.count(record, "fresh", len)

    def test_reject_different_archive_or_json_before_native_loading(self):
        with tempfile.TemporaryDirectory() as work:
            for name in ("tokenizer.zip", "tokenizer.json"):
                file = Path(work)/name
                file.write_bytes(b'{"model":{}}')
                with self.assertRaisesRegex(ValueError, "Unrecognized"):
                    costs.load_data(file)

    def test_published_token_measurement_uses_the_reviewed_sources(self):
        data = costs.load(costs.review.DEFAULT.with_name("v011-tokens.json"))
        frozen = costs.load(costs.review.DEFAULT/"summary.json")
        self.assertEqual(data["tokenizerSha256"], costs.MODEL)
        self.assertEqual(data["tokenizers"], costs.TOKENIZERS)
        self.assertEqual(set(data["receiptSha256"]), set(data["results"]))
        self.assertEqual(len(data["results"]), 6)
        for cohort, receipt in data["receiptSha256"].items():
            self.assertEqual(receipt, frozen["recordSha256"][cohort])
            profile = data["results"][cohort]
            for counts in profile["totals"].values():
                self.assertEqual(counts["currentUserText"], counts["added"] + profile["questionOnly"])
                self.assertEqual(profile["questions"], sum(counts[k] for k in ("shorter", "longer", "unchanged")))
