"""Exercise the synthetic manual-selection grader, including withheld and corrupted evidence."""

import copy
import hashlib
import json
from pathlib import Path
import tempfile
import unittest

from eval_rag import Case, FRESH_SHA, prompt_prefix, references
from eval_rag_selection import CheckError, Envelope, choose, replay, summarize
from verify_rag import DEFAULT, load


class Selection(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cases = references("fresh")
        cls.rows = {}
        for item in load(DEFAULT / "after.json")["run"]["events"]:
            if item.get("name") == "84-0" and "preview" in item:
                key = item["id"]
                menu = item["preview"]["refs"]
                selected = choose(menu, cases[key])
                cls.rows[key] = dict(menu=menu, sent=selected, calls=int(bool(selected)))

    def test_ideal_reader_preserves_order_and_requires_all_sources(self):
        ref = Case("fresh", ("甲", "乙", "丙"), (2, 0), "multi")
        self.assertEqual(choose([1, 0, 2], ref), [0, 2])
        self.assertEqual(choose([1, 2], ref), [])
        self.assertEqual(choose([0, 1, 2], Case("fresh", ref.notes, (), "absent-near")), [])
        self.assertEqual(summarize(self.rows), dict(questions=84, answerable=60, multi=12,
                                                noAnswerWithMenu=24, selected=59, multiSelected=12,
                                                sources=71, calls=59))

    def test_reject_missing_spurious_duplicate_and_out_of_range_results(self):
        for corrupt in (lambda r: r.pop("fresh/Q01"),
                        lambda r: r["fresh/Q13"].update(sent=[3], calls=1),
                        lambda r: r["fresh/Q47"]["sent"].reverse(),
                        lambda r: r["fresh/Q47"]["sent"].pop(),
                        lambda r: r["fresh/Q47"].update(calls=2),
                        lambda r: r["fresh/Q47"].update(calls=True),
                        lambda r: r["fresh/Q47"].update(menu=[1, 1]),
                        lambda r: r["fresh/Q47"].update(menu=[84]),
                        lambda r: r["fresh/Q47"].update(debug="extra")):
            trial = copy.deepcopy(self.rows)
            corrupt(trial)
            with self.assertRaises((ValueError, CheckError)):
                summarize(trial)

    def test_answer_boundary_checks_actual_text_and_hidden_context(self):
        notes = ["时间甲", "地点乙", "无关丙"]
        ask = "时间地点？"
        request = dict(model="pa-eye:1", stream=True, messages=[
            dict(role="system", content="测试"), dict(role="user", content=prompt_prefix(notes[:2], "indexed") + ask)])
        for mutation in (None, "extra", "order", "system", "history", "image", "stream", "call"):
            with self.subTest(mutation=mutation):
                probe, body = Envelope(), copy.deepcopy(request)
                messages = body["messages"]
                if mutation == "extra":
                    messages[-1]["content"] = prompt_prefix(notes, "indexed") + ask
                elif mutation == "order":
                    messages[-1]["content"] = prompt_prefix(notes[:2][::-1], "indexed") + ask
                elif mutation == "system":
                    messages[0]["content"] += notes[2]
                elif mutation == "history":
                    messages.insert(1, {"role": "assistant", "content": "旧回复"})
                elif mutation == "image":
                    messages[1]["images"] = ["abc"]
                elif mutation == "stream":
                    body["stream"] = False
                elif mutation == "call":
                    list(probe.respond("/api/chat", body))
                list(probe.respond("/api/chat", body))
                if mutation is None:
                    probe.check(0, ask, notes[:2], notes)
                else:
                    with self.assertRaises(CheckError):
                        probe.check(0, ask, notes[:2], notes)

    def test_replay_checks_binary_and_menus_even_if_summary_unchanged(self):
        with tempfile.TemporaryDirectory() as d:
            binary, receipt = Path(d) / "demo", Path(d) / "test.json"
            binary.write_bytes(b"test")
            data = dict(schema=1, questionsSha256=FRESH_SHA, binarySha256=hashlib.sha256(b"test").hexdigest(),
                        results=summarize(self.rows), receipts=copy.deepcopy(self.rows))
            receipt.write_text(json.dumps(data), encoding="utf-8")
            self.assertEqual(replay(receipt, binary, check_frozen=True), data["results"])
            binary.write_bytes(b"other")
            with self.assertRaises(CheckError):
                replay(receipt, binary)
            data["receipts"]["fresh/Q58"]["menu"].reverse()
            receipt.write_text(json.dumps(data), encoding="utf-8")
            self.assertEqual(replay(receipt), data["results"])
            with self.assertRaises(CheckError):
                replay(receipt, check_frozen=True)


if __name__ == "__main__":
    unittest.main()
