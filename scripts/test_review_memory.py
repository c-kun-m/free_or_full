import json
from pathlib import Path
import tempfile
import unittest

from eval_local_features import SETS, cases_for, memory_report
from evalkit.paired_memory import assessment, compare, page


def fixture(group="development", attempt=1, archive=False):
    rows = []
    for i, case in enumerate(cases_for(group)):
        for name in ("default", "hybrid") if i % 2 == 0 else ("hybrid", "default"):
            row = dict(
                id=case["id"],
                variant=name,
                attempt=1,
                route="lexical" if name == "hybrid" else "",
                test=SETS[group][1] + "/" + case["id"] + "_" + name,
                output=case["answers"][0],
                evidence=[case["fact"]] if case["fact"] else [],
                terminal="succeeded",
                first_ms=12 + attempt,
                complete_ms=21 + attempt,
                jpeg_bytes=0,
                finish="stop",
                input_tokens=24,
                output_tokens=3,
            )
            if i == 0 and name == "default":
                row.update(evidence=[], output="不知道")
            if i == 0 and name == "hybrid" and attempt == 1:
                row["output"] = "我不确定。</script><script>throw 1</script>"
            if i == 1 and name == "hybrid":
                row["input_tokens"] = None
            if archive:
                row["archive_notes"] = 768
            rows.append(row)
    return dict(
        source="1" * 40,
        schema=1,
        model="example",
        embedding="local",
        transport="Go httptest with authentication, local Ollama, production generation settings",
        memory=memory_report(group, rows, [], None, None, native=True, archive=archive),
    )


class MemoryReviewTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name)
        self.index = 0

    def write(self, value):
        self.index += 1
        result = self.path / str(self.index)
        result.write_text(json.dumps(value) if not isinstance(value, str) else value, encoding="utf8")
        return result

    def test_disjoint_cases_and_stability_with_alternating_pairs(self):
        one = self.write(fixture())
        two = self.write(fixture(attempt=2))
        x = compare([[one], [two]])
        self.assertEqual(len(x["tasks"]), 16)
        self.assertEqual(len(x["items"]), 32)
        self.assertEqual(sum(v["left"] == "default" for v in x["items"]), 16)
        self.assertEqual(x["items"][1]["hybrid"]["output"], cases_for("development")[1]["answers"][0])
        self.assertEqual(x["stability"]["default"]["always_unsupported"], ["H01"])
        self.assertEqual(x["stability"]["hybrid"]["every"]["n"], 15)
        self.assertEqual(x["stability"]["hybrid"]["any"]["n"], 16)
        self.assertIsNone(x["rounds"][0]["hybrid"]["generation_tokens_per_pass"])
        self.assertEqual(x["rounds"][0]["default"]["unsupported"], 1)
        self.assertEqual(x["rounds"][0]["hybrid"]["available_missed"], 1)
        self.assertNotIn("</script><script>throw", page(x))
        self.assertIn(r"\u003c/script", page(x))
        self.assertEqual(x["receipt"], compare([[one], [two]])["receipt"])

    def test_compatible_cohorts_may_be_reordered(self):
        a, b = self.write(fixture()), self.write(fixture("growth"))
        self.assertEqual(compare([[a, b]]), compare([[b, a]]))
        self.assertEqual(len(compare([[b, a]])["tasks"]), 40)
        with self.assertRaises(ValueError):
            compare([[a, b], [self.write(fixture(attempt=2))]])

    def test_mixed_duplicate_or_truncated_rounds_rejected(self):
        f = fixture()
        a = self.write(f)
        for bad in (
            [[a], [a]],
            [[a, a]],
            [[a], [self.write(json.dumps(f, indent=4))]],
            [[a], [self.write(fixture(archive=True))]],
            [[a], [self.write(dict(f, source="b" * 40))]],
            [[a], [self.write(dict(f, model="other"))]],
            [[a], [self.write(dict(f, embedding="other"))]],
            [[]],
            [],
        ):
            with self.assertRaises(ValueError):
                compare(bad)
        for text in ('{"schema":1,"schema":1}', '{"x":NaN}', '{"x":Infinity}'):
            with self.assertRaises(ValueError):
                compare([[self.write(text)]])

    def test_invalid_measurements_or_labels_rejected(self):
        for mutate in (
            lambda m: m["rows"].pop(),
            lambda m: m.update(fixture_sha256="wrong"),
            lambda m: m["rows"][0].update(test="unrelated"),
            lambda m: m["rows"][0].update(evidence=["另一个人的记录"]),
            lambda m: m["rows"][0].update(status="pass"),
            lambda m: m["rows"][0].update(input_tokens=-1),
            lambda m: m["rows"][0].update(first_ms=3000),
            lambda m: m["rows"][0].update(output_tokens=True),
            lambda m: m["rows"][0].update(supported=0),
            lambda m: m["rows"][0].update(not_dispatched=True),
            lambda m: m["summary"].update(embedding_calls=3),
            lambda m: m["rows"][1].update(route="reranked"),
        ):
            f = fixture()
            mutate(f["memory"])
            with self.assertRaises(ValueError):
                compare([[self.write(f)]])

    def test_review_does_not_mix_prior_exposure_or_override_missing_evidence(self):
        report = compare([[self.write(fixture())]])
        d = dict(trial=1, id="H01", variant="default", rating="correct", revealed=False)
        rows = [
            d,
            dict(d, variant="hybrid"),
            dict(d, id="H02", rating="incorrect"),
            dict(d, id="H02", variant="hybrid", revealed=True),
            dict(d, id="H03", rating="uncertain"),
        ]
        form = dict(schema=1, receipt=report["receipt"], decisions=rows, seen=["1-H02"])
        result = assessment(report, form)
        before = result["before"]["overall"]
        self.assertEqual(before["compared"], 1)
        self.assertEqual(before["false_pass"], 1)
        self.assertEqual(before["review_correct"], 1)
        self.assertEqual(before["unsupported_or_failed"], 1)
        self.assertEqual(before["uncertain"], 1)
        self.assertEqual(result["after"]["hybrid"]["true_pass"], 1)
        self.assertIsNone(result["after"]["default"]["agreement"])
        self.assertEqual(result["unrated"], 27)
        for bad in (
            dict(form, receipt="a" * 64),
            dict(form, decisions=rows + [d]),
            dict(form, seen=["H40"]),
            dict(form, decisions=[dict(d, id="H55")]),
            dict(form, decisions=[dict(d, trial=True)]),
            dict(form, decisions=[dict(d, variant="before")]),
            dict(form, decisions=[dict(d, rating="good")]),
        ):
            with self.assertRaises(ValueError):
                assessment(report, bad)


if __name__ == "__main__":
    unittest.main()
