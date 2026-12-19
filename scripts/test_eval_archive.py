import unittest
from copy import deepcopy
from unittest.mock import patch

import eval_archive as audit


def call(n):
    return dict(count=n, elapsed_ms=1.5, input_tokens=n * 5)


def example(answers):
    cases, texts = audit.fixtures()
    four = sorted(audit.ARCHIVE)[:4]
    rows = [
        dict(
            id="index",
            count=1207,
            dimensions=1024,
            batches=[call(16) for _ in range(75)] + [call(7)],
            build_ms=1234,
        )
    ]
    for i, case in enumerate(cases):
        for j in range(len(audit.METHODS)):
            method = audit.METHODS[(i + j) % len(audit.METHODS)]
            data = dict(id=case["id"], variant=method, lookup_ms=1.0, rank=None, evidence=[])
            if method in ("dense", "packed", "fusion", "selective"):
                data.update(rank=call(1), evidence=four[:])
                if method in ("dense", "packed"):
                    data.update(scan_ms=0.05)
                else:
                    data.update(lookup_ms=2.1)
                if method == "selective":
                    data["evidence"] = four[:2]
            if method == "hybrid":
                data.update(route="lexical", evidence=[case["fact"]] if case["fact"] else [])
            if answers:
                data.update(
                    first_ms=5,
                    answer_ms=10,
                    output=case["answers"][0],
                    terminal="succeeded",
                    finish="stop",
                    chat=dict(**call(1), finish="stop", output_tokens=3),
                )
            rows.append(data)
    return rows


class ArchiveTests(unittest.TestCase):
    def test_fresh_daemon_answer_method(self):
        rows = example(False)
        for i, x in enumerate(example(True)[1:], 1):
            if x["variant"] == "hybrid":
                rows[i] = x
        report = audit.analyze(rows, True, only="hybrid")
        self.assertNotIn("strict", report["summary"]["default"])
        self.assertEqual(report["summary"]["hybrid"]["strict"], 88)
        with self.assertRaises(ValueError):
            audit.analyze(deepcopy(rows), True, only="dense")
        with self.assertRaises(ValueError):
            audit.analyze(deepcopy(rows), True, only="scoped_hybrid")

    def test_cache_control_sweeps(self):
        rows = example(True)
        rows[1]["chat"]["cached_input_tokens"] = 2
        width = len(audit.METHODS)
        with self.assertRaises(ValueError):
            audit.analyze(deepcopy(rows), True, separate=True)
        interleaved = [rows[0]] + [rows[j + 1 + width * i] for j in range(width) for i in range(88)]
        result = audit.analyze(interleaved, True, separate=True)
        self.assertEqual(result["rows"][1]["generation_number"], 89)
        self.assertEqual(result["rows"][width]["generation_number"], 2)
        self.assertEqual(result["summary"]["default"]["cached_input"]["missing"], 87)
        self.assertEqual(result["summary"]["hybrid"]["strict"], 88)

    def test_scope_corpus_and_cost(self):
        cases, texts = audit.fixtures("new")
        self.assertEqual((len(cases), len(texts)), (40, 1407))
        self.assertEqual(len(audit.fixtures("original")[0]), 88)
        rows = [
            dict(
                id="index",
                count=1407,
                dimensions=64,
                batches=[call(16) for _ in range(87)] + [call(15)],
                build_ms=10,
            )
        ]
        for i, case in enumerate(cases):
            for j in range(len(audit.SCOPED)):
                method = audit.SCOPED[(i + j) % len(audit.SCOPED)]
                row = dict(
                    id=case["id"], variant=method, rank=None, lookup_ms=3, evidence=case["notes"][:2]
                )
                if "hybrid" in method:
                    row.update(route="reranked", rank=call(6))
                elif method != "default":
                    row["rank"] = call(1)
                    if method == "packed":
                        row.update(scan_ms=1, evidence=case["notes"][:4])
                rows.append(row)
        result = audit.analyze(rows, False, "new")
        self.assertEqual(result["summary"]["scoped_hybrid"]["embedding"]["calls"], 40)
        self.assertEqual([x["compact"]["positive"] for x in result["themes"].values()], [8] * 4)
        rows[6]["evidence"].reverse()
        with self.assertRaises(ValueError):
            audit.analyze(rows, False, "new")
        rows[6]["evidence"].reverse()
        rows[3]["rank"] = call(4)
        with self.assertRaises(ValueError):
            audit.analyze(rows, False, "new")

    def test_full_grader(self):
        report = audit.analyze(example(True), True)
        hybrid = report["summary"]["hybrid"]
        self.assertEqual((hybrid["strict"], hybrid["first"], hybrid["abstained"]), (88, 67, 21))
        self.assertEqual(hybrid["mrr"], 1)
        self.assertEqual(report["summary"]["dense"]["strict"], 21)
        self.assertEqual(report["summary"]["selective"]["older"], 176)
        self.assertEqual(report["compression"]["same_first"], 88)
        self.assertEqual(report["without_ambiguous"]["dense"]["n"], 85)
        self.assertEqual(report["index"]["packed_bytes"], 1207 * 1028)

    def test_missing_usage_and_timeout(self):
        rows = example(True)
        rows[0]["batches"][1]["input_tokens"] = None
        rows[1]["chat"]["input_tokens"] = None
        rows[3].update(terminal="failed", chat=None, finish="", first_ms=0)
        rows[9].update(finish="length")
        rows[9]["chat"]["finish"] = "length"
        report = audit.analyze(rows, True)
        self.assertIsNone(report["index"]["embedding"]["tokens"])
        self.assertIsNone(report["summary"]["default"]["input"]["tokens"])
        h = report["summary"]["hybrid"]
        self.assertEqual(
            (h["strict"], h["truncated"], h["not_dispatched"], h["execution_failed"]), (86, 1, 1, 2)
        )

    def test_direct_selective(self):
        rows = example(False)
        first = rows[5]["evidence"][0]
        for j in (2, 7):
            rows[j].update(evidence=[first], rank=None, lookup_ms=1.0)
        report = audit.analyze(rows, False)
        self.assertNotIn("strict", report["summary"]["default"])
        self.assertEqual(report["summary"]["selective"]["embedding"]["calls"], 87)
        self.assertEqual(report["summary"]["dense"]["embedding"]["calls"], 88)
        self.assertEqual(report["summary"]["focus"]["other"], 0)

    def test_invalid_rows(self):
        rows = example(False)
        for index, change in (
            (0, {"dimensions": 1}),
            (1, {"id": "T01"}),
            (1, {"rank": call(1)}),
            (2, {"variant": "default"}),
            (2, {"evidence": ["unknown"]}),
            (3, {"route": "reranked"}),
            (4, {"rank": call(2)}),
            (5, {"scan_ms": 2}),
            (6, {"evidence": rows[6]["evidence"][::-1]}),
            (7, {"rank": None}),
            (4, {"output": "extra"}),
            (5, {"lookup_ms": float("inf")}),
        ):
            with self.subTest(index=index, change=change):
                bad = deepcopy(rows)
                bad[index].update(change)
                with self.assertRaises(ValueError):
                    audit.analyze(bad, False)
        with self.assertRaises(ValueError):
            audit.analyze(rows[:-1], False)

    def test_opt_in(self):
        with patch.object(audit, "go_test") as dispatch, patch("sys.stderr"), patch(
            "sys.argv",
            ["eval_archive", "--model", "local", "--embedding", "local", "--output", "unused.json"],
        ):
            with self.assertRaises(SystemExit):
                audit.main()
            dispatch.assert_not_called()


if __name__ == "__main__":
    unittest.main()
