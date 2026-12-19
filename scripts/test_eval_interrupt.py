"""Adversarial checks for the paired interrupt trial and replay."""

import unittest

from eval_interrupt import PAIRS, ROUNDS, TEST, report, summarize


class InterruptTests(unittest.TestCase):
    def setUp(self):
        cases = [TEST, *(f"{TEST}/{r}" for r in ROUNDS)]
        rows = []
        for r in ROUNDS:
            for pair in PAIRS:
                for pos in (0, 1):
                    signal = (pair + pos + r) % 2 == 0
                    rows.append(dict(id="PBUSY", test=f"{TEST}/{r}", round=r, pair=pair, position=pos,
                                     signal=signal, verified=True, hold_ms=80, ack_ms=82 if signal else 83,
                                     provider_ms=0.5 if signal else 81))
        self.run_data = dict(tests={case: dict(status="pass") for case in cases},
                             exit=0, parse_errors=0, events=rows)
        self.rows = rows

    def test_paired_gain_and_reordered_rows(self):
        self.rows.reverse()
        stats = summarize(self.run_data)
        self.assertEqual(stats["median_paired_gain_ms"], {"provider_ms": 80.5, "ack_ms": 1})
        self.assertEqual(stats["https"]["before_release"], 0)
        self.assertEqual(stats["wss_https"]["before_release"], 150)
        self.assertIn("150/150", report("fixture", stats))

    def test_missed_signals_are_counted_and_not_censored(self):
        # The model may observe cancellation after the HTTP client gets its response.
        self.rows[0]["provider_ms"] = 120
        stats = summarize(self.run_data)["wss_https"]
        self.assertEqual(stats["before_release"], 149)
        self.assertEqual(stats["ms"]["provider_ms"]["pooled"]["max"], 120)

    def test_rejects_untrustworthy_origin_and_order(self):
        for key, value in [("id", "other"), ("test", TEST), ("verified", 1), ("round", True),
                           ("pair", 1.0), ("position", 2), ("signal", False), ("signal", 1)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                summarize({**self.run_data, "events": [{**self.rows[0], key: value}, *self.rows[1:]]})
        with self.assertRaises(ValueError):
            summarize({**self.run_data, "events": self.rows[:-1]})
        with self.assertRaises(ValueError):
            summarize({**self.run_data, "events": [self.rows[-1], *self.rows[1:]]})

    def test_rejects_invalid_timings_and_early_receipts(self):
        for key, value in [("provider_ms", 0), ("hold_ms", float("nan")), ("ack_ms", float("inf")),
                           ("provider_ms", True), ("hold_ms", -1), ("ack_ms", 79)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                summarize({**self.run_data, "events": [{**self.rows[0], key: value}, *self.rows[1:]]})
        self.rows[1]["provider_ms"] = 79
        with self.assertRaises(ValueError):
            summarize(self.run_data)

    def test_rejects_errors_and_failures(self):
        for key, value in [("exit", False), ("exit", 2), ("parse_errors", 1)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                summarize({**self.run_data, key: value})
        self.run_data["tests"][f"{TEST}/3"]["status"] = "fail"
        with self.assertRaises(ValueError):
            summarize(self.run_data)


if __name__ == "__main__":
    unittest.main()
