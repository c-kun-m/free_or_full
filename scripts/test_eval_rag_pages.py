"""Synthetic directional, permission and grading checks for local long-note browsing."""

import copy
import unittest
from unittest.mock import Mock

import eval_rag_pages as p


class ReadAdjacent(unittest.TestCase):
    def setUp(self):
        self.texts = ["公园北门进站。走到中央大厅。结束时南门集合。", "另一条资料。"]
        self.q = p.long.Question("集合地点？", 0, ((17, 19),))
        self.lookup = dict(spans=[[[0, 0, 8]]], route="semantic", calls=0, ms=1.0)
        self.old = dict(rows=[dict(preview=self.lookup)])
        self.trace = [dict(part=0, count=3), dict(positions=[[0, 6, 15]], ms=3),
                      dict(positions=[[0, 12, len(self.texts[0])]], ms=8)]
        self.record = dict(schema=1, sample=p.long.SAMPLE, calls=0, binarySha256="0" * 64, rows=[self.trace])

    def test_replay_forward_backward_and_no_correct_note(self):
        def summary():
            return p.summarize(self.record, self.texts, [self.q], self.old)
        self.assertEqual(summary(), dict(initial=0, reached=1, notes=1, gained=[0], turns=2, p50=3, p95=8, answerCalls=0))
        self.lookup["spans"] = [self.trace[-1]["positions"]]
        self.trace[0]["part"] = 2
        self.trace[-1]["positions"] = [[0, 0, 8]]
        self.q = p.long.Question("从哪里进站？", 0, ((2, 4),))
        self.assertEqual(summary()["reached"], 1)
        self.lookup["spans"] = [[[1, 0, len(self.texts[1])]]]
        self.record["rows"] = [[]]
        self.assertEqual(summary()["reached"], 0)
        self.lookup["spans"] = [[[0, 0, 8]]]
        self.assertEqual((summary()["initial"], summary()["turns"]), (1, 0))
        self.assertIsNone(p.direction(self.q, [[[0, 7, 9], [1, 2, 4]]]))

    def test_replay_rejects_skipping_truncating_leaking_or_duplicate_reads(self):
        for edit in (lambda r: r.update(calls=1), lambda r: r.update(calls=False), lambda r: r.update(text="private"),
                     lambda r: r["rows"].pop(), lambda r: r["rows"][0].pop(),
                     lambda r: r["rows"][0].append(self.trace[-1]),
                     lambda r: r["rows"][0][0].update(part=1), lambda r: r["rows"][0][0].update(part=False),
                     lambda r: r["rows"][0][0].update(count=2), lambda r: r["rows"][0][0].update(count=4097),
                     lambda r: r["rows"][0][1].update(ms=float("nan")),
                     lambda r: r["rows"][0][1].update(positions=[[0, 9, 15]]),
                     lambda r: r["rows"][0][1].update(positions=[[1, 0, 3]]),
                     lambda r: r["rows"][0][1].update(positions=[[0, 0, 7]])):
            bad = copy.deepcopy(self.record)
            edit(bad)
            with self.assertRaises(p.long.CheckError):
                p.summarize(bad, self.texts, [self.q], self.old)

    def test_requests_do_not_include_answer_and_replies_must_chain(self):
        phone, pace = Mock(), Mock()
        key = "a"*64
        text = self.texts[0]
        menu = dict(snapshot=key, excerpts=[text[:8]], choices=["1"*64], positions=[self.trace[0]], semantic=True)
        second = {"snapshot": key, "from": "1"*64, "choice": "2"*64, "position": dict(part=1, count=3),
                  "excerpt": text[6:15]}
        third = {"snapshot": key, "from": "2"*64, "choice": "3"*64, "position": dict(part=2, count=3),
                 "excerpt": text[12:]}
        phone.call.side_effect = [menu, second, third]

        def visit():
            return p.visit(phone, pace, self.texts, self.q, key, self.lookup)
        with unittest.mock.patch.object(p.time, "perf_counter", side_effect=[1., 1.003, 2., 2.008]):
            self.assertEqual(visit(), self.trace)
        self.assertEqual(pace.wait.call_count, 2)
        self.assertEqual(phone.call.call_count, 3)
        self.assertEqual(phone.call.call_args.args,
                         ("POST", p.long.INDEX + "/neighbor", {"q": self.q.query, "snapshot": key, "step": 1, "from": "2"*64}))
        for change in ({"choice": "2"*64}, {"from": "1"*64}, {"position": dict(part=1, count=3)},
                       {"snapshot": "0"*64}, {"other": "irrelevant"}):
            phone.call.side_effect = [menu, second, dict(third, **change)]
            with self.assertRaises(p.long.CheckError):
                visit()


if __name__ == "__main__":
    unittest.main()
