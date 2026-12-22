import copy
import unittest

from eval_rag import pinned_model
from eval_rag_load import MODES, ROUTES, TEST, summarize, valid


def capture():
    resources = dict(test=TEST, go_heap=1024, goroutines=5, sqlite=4096)
    events = [dict(resources, id="setup", rounds=8, interval=10, revision=pinned_model(), phones=4, passages=128)]
    for n, mode in enumerate(MODES):
        turns = [dict(phone=i, mode=mode, route=ROUTES[mode], ms=2, preview=3 if mode == "chosen" else 0,
                      replayed=True) for i in range(4)]
        events.append(dict(test=TEST, id="round", n=n, turns=turns, edited=0 if n == 6 else -1, elapsed=n*10+8))
    events.append(dict(resources, id="finish", calls=32, guards=24, texts=545, pairs=16,
                       records=32, integrity="ok"))
    return dict(exit=0, parse_errors=0, tests={TEST: dict(status="pass")}, events=events)


class LoadChecks(unittest.TestCase):
    def test_workload(self):
        self.assertTrue(valid(1200, 3000))
        for args in [(0, 0), (9, 10), (5000, 10), (16, True), (8, -1), (8, 5001)]:
            self.assertFalse(valid(*args))
        result = summarize(capture(), 8, 10)
        self.assertEqual(result["edits"], 1)
        self.assertEqual(result["timings"]["auto"]["n"], 16)
        self.assertEqual(result["timings"]["chosen_with_preview"]["p95"], 5)
        self.assertEqual(result["timings"]["chosen"]["p95"], 2)

    def test_reject_incomplete_or_misattributed_bursts(self):
        run = capture()
        for mutate in (
            lambda v: v.update(exit=False),
            lambda v: v["events"].pop(3),
            lambda v: v["events"][0].update(revision="a"*64),
            lambda v: v["events"][2].update(n=True),
            lambda v: v["events"][2].update(elapsed=9),
            lambda v: v["events"][7].update(edited=False),
            lambda v: v["events"][5]["turns"].pop(),
            lambda v: v["events"][1]["turns"][3].update(phone=2),
            lambda v: v["events"][1]["turns"][1].update(replayed=1),
            lambda v: v["events"][1]["turns"][0].update(ms=float("inf")),
            lambda v: v["events"][4]["turns"][0].update(preview=0),
            lambda v: v["events"][2]["turns"][1].update(route="indexed_fallback"),
            lambda v: v["events"][-1].update(texts=546),
            lambda v: v["events"][-1].update(calls=33),
            lambda v: v["events"][-1].update(guards=23),
            lambda v: v["events"][-1].update(records=64),
            lambda v: v["events"][-1].update(integrity="damaged"),
        ):
            damaged = copy.deepcopy(run)
            mutate(damaged)
            with self.subTest(line=mutate.__code__.co_firstlineno), self.assertRaises(ValueError):
                summarize(damaged, 8, 10)


if __name__ == "__main__":
    unittest.main()
