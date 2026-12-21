"""Adversarial controls for the footprint scorecard. All inputs are synthetic."""
import json
import unittest

import eval_footprints as score


def native_log():
    rows = ["TRAIL_JUDGE acceptedBad=0/19 rejectedGood=0/3",
            "TRAIL_BENCH 1000 spots + 3000 visits, seed=1.20s cold=22.345 ms visible=35"]
    for label in ("SQLite", "warm", "filter", "search", "markers", "notes", "month"):
        rows.append(f"TRAIL_BENCH {label} n=100 P50=1.123 P95=2.345 max=3.456 ms")
    for label in ("stage+preview", "files+SQL"):
        rows.append(f"TRAIL_IMPORT {label} 1920x1080 H.264 bytes=6783022 n=20 P50=1 P95=8 max=123 ms")
    for count in (253, 10):
        rows.extend(["Test Suite 'All tests' passed at example.",
                     f"\t Executed {count} tests, with 0 failures (0 unexpected) in 33 seconds"])
    return "\n".join([*rows, "** TEST SUCCEEDED **"])


def ui_log(extended=False):
    n = 80 if extended else 20
    rows = ["private-notes-never-output", "TRIP_UI map-controls=1.8s", "TRIP_UI photo-movie=4.45s",
            "TRIP_UI map-controls=2.0s"]
    for name, size in (("Memory Peak Physical", 121000), ("Absolute Memory Physical", 110000)):
        series = ", ".join(str(size + i * 100) for i in range(n))
        rows.append(f"test measured [{name} (device-id-never-output), kB] mean, values: [{series}]")
    if not extended:
        rows += ["TRIP_UI " + step for step in score.STEPS]
        rows += ["** TEST EXECUTE SUCCEEDED **", score.STORAGE,
                 "Revocation cleared only pending location evidence after restart"]
    return "\n".join([*rows, "** TEST EXECUTE SUCCEEDED **", score.STORAGE, score.DONE])


class TestFootprintScorecard(unittest.TestCase):
    def test_missing_replayed_and_failed_runs_are_rejected(self):
        native, journey = native_log(), ui_log()
        for bad in (native + "\n" + native, native.replace("TRAIL_BENCH notes", "X"), native.replace("TRAIL_BENCH month", "X"),
                    native.replace("253 tests, with 0", "253 tests, with 1"),
                    native.replace("0/19", "1/19"), native.replace("0/3", "0/0"),
                    native.replace("0/19", "0/11"), native.replace("0/3", "0/2"),
                    native.replace("bytes=6783022", "bytes=11", 1),
                    native.replace("n=100", "n=1", 1), native.replace("P50=1.123", "P50=5.0", 1),
                    native.replace("visible=35", "visible=900"), native.replace("** TEST SUCCEEDED **", "")):
            with self.assertRaises(ValueError):
                score.summarize(bad, journey)

    def test_malformed_memory_results_and_missing_consent_proofs_fail(self):
        native, journey = native_log(), ui_log()
        for bad in (journey + "\n" + journey, journey.replace("121000, ", ""),
                    journey.replace("kB]", "MB]"), journey.replace("121000", "NaN"),
                    journey.replace("Revocation cleared", "DID NOT CLEAR"), journey.replace(score.STORAGE, "", 1),
                    journey.replace("TRIP_UI note-only", "skipped"), journey.replace("1.8s", "0s"),
                    "Test Case 'example' failed\n" + journey, ui_log(extended=True)):
            with self.assertRaises(ValueError):
                score.summarize(native, bad)
        with self.assertRaises(ValueError):
            score.summarize(native, journey, journey)

    def test_budget_is_separate_from_integrity(self):
        native = native_log().replace("notes n=100 P50=1.123 P95=2.345 max=3.456",
                                      "notes n=100 P50=20 P95=100 max=122")
        result = score.summarize(native, ui_log())
        self.assertFalse(result["under_100_ms"])
        self.assertIn("未达到", score.report(result))

    def test_aggregate_only_and_units(self):
        result = score.summarize(native_log(), ui_log(), ui_log(extended=True))
        self.assertTrue(result["under_100_ms"])
        self.assertEqual(result["native"]["suites"], [253, 10])
        self.assertEqual(result["journey"]["iterations"], 20)
        self.assertEqual(result["journey"]["peak_mb"], 122.9)
        self.assertEqual(result["journey"]["last_vs_first_5_mb"], 1.5)
        self.assertEqual(result["extended"]["iterations"], 80)
        self.assertEqual(result["extended"]["last_vs_previous_5_mb"], 0.5)
        self.assertNotIn("never-output", score.report(result) + json.dumps(result))


if __name__ == "__main__":
    unittest.main()
