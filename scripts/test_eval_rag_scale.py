import copy
import math
import unittest

from eval_rag import references
from eval_rag_scale import SIZES, TEST, pinned_model, summarize


def capture():
    cases = references("fresh")
    events = [dict(id="setup", test=TEST, revision=pinned_model(), load_ms=15)]
    tests = {TEST: dict(status="pass")}
    for size in SIZES:
        count = int(size.split("-")[0])
        test = TEST + "/" + size
        tests[test] = dict(status="pass")
        events.append(dict(id="build", test=test, name=size, documents=count, bytes=2048*count, db_delta=4096*count,
                           batches=math.ceil(count/16), times=[1]*math.ceil(count/64), build_ms=count, refresh_ms=1))
        for name, case in cases.items():
            refs = list(case.required)
            events.append(dict(id=name, test=test, name=size, ms=15, query_ms=2, pair_ms=10,
                               queries=1, calls=1, checks=int(bool(refs)), pairs=1, pair_count=8, refs=refs,
                               chars=sum(len(case.notes[i]) for i in refs),
                               route="indexed_reranked" if refs else "indexed_reranked_empty",
                               preview=dict(ms=5, vector_ms=2, refs=refs or [1])))
        events.append(dict(id="edit", test=test, name=size, changed=1, update_ms=4, clear_ms=5))
    return dict(exit=0, parse_errors=0, tests=tests, events=events)


class ScaleTest(unittest.TestCase):
    def test_profiles_are_independent_and_lookup_is_not_an_answer(self):
        result = summarize(capture())["results"]
        self.assertEqual(set(result), set(SIZES))
        for row in result.values():
            self.assertEqual(row["chat"]["strict"], 84)
            self.assertEqual(row["preview"]["strict"], 60)
            self.assertEqual(row["preview"]["wrong"], 24)
            self.assertEqual(row["preview"]["p95"], 5)
            self.assertEqual(row["chat"]["p95"], 15)

    def test_reject_bad_model_size_work_or_permission_receipts(self):
        run = capture()
        for index, changes in [(0, dict(revision="1"*64)), (1, dict(times=[1])), (1, dict(bytes=0)),
                               (2, dict(id="fresh/Q75")), (2, dict(ms=-1)), (2, dict(calls=True)),
                               (2, dict(pair_ms=20)), (2, dict(refs=[84])), (2, dict(checks=0)),
                               (2, dict(preview=dict(ms=3, vector_ms=1, refs=[3, 3]))),
                               (2, dict(preview=dict(ms=1, vector_ms=2, refs=[]))),
                               (2, dict(route="indexed_fallback")), (-1, dict(changed=2))]:
            altered = copy.deepcopy(run)
            altered["events"][index].update(changes)
            with self.subTest(index=index, changes=changes), self.assertRaises(ValueError):
                summarize(altered)

    def test_missing_or_duplicated_run_is_not_a_sample(self):
        run = capture()
        for field, bad in (("events", run["events"][:-1]), ("events", run["events"]+run["events"][-1:]),
                           ("tests", {TEST: {"status":"pass"}}), ("exit", 1), ("parse_errors", 1)):
            with self.subTest(field=field), self.assertRaises(ValueError):
                summarize({**run, field:bad})


if __name__ == "__main__":
    unittest.main()
