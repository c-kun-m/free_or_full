import copy
from pathlib import Path
import tempfile
import unittest

from verify_rag import (DEFAULT, NAMES, canonical, evaluate, load, publish,
                        reproduce, verify)


class Replay(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.records = {k: load(DEFAULT / (k + ".json")) for k in NAMES}

    def test_delivered_bundle(self):
        result = verify(DEFAULT)
        self.assertTrue(result["gates"]["local"])
        self.assertFalse(result["gates"]["ollama"])
        self.assertEqual(result["comparison"]["queries"], 336)
        self.assertIn("preview", result["comparison"]["changed"])
        # A good ranking by itself cannot stand in for abstention.
        cases = result["results"]["local-fresh"]
        self.assertGreater(cases["raw_orders"]["relative"]["4"]["wrong"],
                           cases["totals"]["indexed"]["wrong"])

    def test_reject_cross_run_controls_and_revisions(self):
        for change in (
            lambda r: r.pop("after"),
            lambda r: r["ollama-fresh"].update(revision="b"*40),
            lambda r: r["ollama-regression"]["run"]["events"][0].update(revision="f"*64),
        ):
            damaged = copy.deepcopy(self.records)
            change(damaged)
            with self.assertRaises(ValueError):
                reproduce(damaged)
        mismatched = copy.deepcopy(self.records)
        baseline = next(r for r in mismatched["ollama-fresh"]["run"]["events"]
                        if r.get("variant") == "baseline" and len(r["refs"]) > 1)
        baseline["refs"].reverse()
        with self.assertRaisesRegex(ValueError, "mismatched control"):
            reproduce(mismatched)

    def test_allowlist_rejects_extra_text(self):
        for key in ("before", "local-fresh", "ollama-regression"):
            damaged = copy.deepcopy(self.records[key])
            damaged["run"]["events"][2]["prompt"] = "extra"
            with self.assertRaisesRegex(ValueError, "fields"):
                evaluate(key, damaged)

    def test_round_trip_and_untrusted_inputs(self):
        with tempfile.TemporaryDirectory() as d:
            temp = Path(d)
            data = {}
            for name, obj in self.records.items():
                destination = data[name] = temp / name
                destination.mkdir()
                (destination / "summary.json").write_text(canonical(evaluate(name, obj)), encoding="utf-8")
                (destination / "receipts.json").write_text(canonical(obj["run"]), encoding="utf-8")
            target = temp / "export"
            publish(data, target)
            self.assertEqual(verify(target), verify(DEFAULT))
            with self.assertRaises(ValueError):
                publish(data, target)
            tamper = target / "after.json"
            changed = load(tamper)
            changed["run"]["events"][0]["load_ms"] += 1
            tamper.write_text(canonical(changed), encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "inputs changed"):
                verify(target)
            (target / "extra.txt").touch()
            with self.assertRaisesRegex(ValueError, "file set"):
                verify(target)
            for invalid in ('{"s":1,"s":1}', '{"a":NaN}', '{"a":Infinity}'):
                tamper.write_text(invalid, encoding="utf-8")
                with self.assertRaises(ValueError):
                    load(tamper)
            (data["after"] / "summary.json").write_text('{"revision":"' + "a" * 40 + '"}', encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "stale summary"):
                publish(data, temp / "damaged")
            self.assertFalse((temp / "damaged").exists())


if __name__ == "__main__":
    unittest.main()
