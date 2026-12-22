"""Small synthetic tests of the public-corpus rubric. No public data or model is needed."""

import copy
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

import eval_rag_transfer as score


class SpanAudit(unittest.TestCase):
    def setUp(self):
        self.docs = ["天依住在南边。星期二去东桥。", "天依去东桥。"]
        self.ref = score.Question("哪天？", 0, ((7, 10),))

    def obs(self, *items):
        return dict(ms=1, calls=0, route="semantic", spans=[score.coordinates(self.docs, s) for s in items])

    def test_exact_offset_beats_same_word_or_correct_document(self):
        first = score.grade(self.docs, self.ref, self.obs("天依去东桥。", "星期二去东桥。"), "preview")
        self.assertEqual((first["article"], first["first"], first["span"], first["extra"]), (1, 0, 1, 1))
        partial = score.grade(self.docs, self.ref, self.obs("住在南边。星期"), "preview")
        self.assertEqual((partial["article"], partial["span"]), (1, 0))
        none = score.grade(self.docs, self.ref, self.obs(), "preview")
        self.assertEqual((none["empty"], none["article"], none["span"]), (1, 0, 0))
        offsets = score.spans("问甲答乙", [dict(text="乙", answer_start=n) for n in [-1, 0, 3, 3]] +
                              [dict(text="", answer_start=0)])
        self.assertEqual(offsets, ((3, 4),))

    def test_ambiguous_excerpt_has_no_optimistic_match(self):
        bridge = score.Question("去哪里？", 0, ((11, 13),))
        amb = self.obs("东桥")
        result = score.grade(self.docs, bridge, amb, "preview")
        self.assertEqual((result["article"], result["span"], result["ambiguous"]), (0, 0, 1))
        amb["spans"][0].pop()
        with self.assertRaises(score.CheckError):
            score.grade(self.docs, bridge, amb, "preview")
        repeated = ["早班八点，晚班八点"]
        q = score.Question("晚班几点？", 0, ((7, 9),))
        obs = dict(ms=2, calls=0, route="semantic", spans=[score.coordinates(repeated, "八点")])
        self.assertFalse(score.grade(repeated, q, obs, "preview")["span"])
        self.assertEqual(len(score.coordinates(["哈哈哈"], "哈哈")), 2)

    def test_invalid_route_bounds_counts_and_duplicate_excerpts(self):
        valid = self.obs("星期二")
        for patch in (dict(ms=float("nan")), dict(ms=0), dict(calls=False), dict(calls=1), dict(route="unknown"),
                      dict(spans=valid["spans"] * 2), dict(spans=[[[1, 0, 0]]]), dict(spans=[[[True, 0, 1]]]),
                      dict(spans=[[[0, 1, 800]]]), dict(text="not public")):
            with self.assertRaises(score.CheckError):
                score.grade(self.docs, self.ref, dict(valid, **patch), "preview")
        empty = dict(self.obs(), calls=1, route="indexed_fallback_empty")
        self.assertEqual(score.grade(self.docs, self.ref, empty, "indexed")["fallback"], 1)
        with self.assertRaises(score.CheckError):
            score.grade(self.docs, self.ref, dict(empty, route="indexed_reranked"), "indexed")

    def test_verify_prompt_verbatim_even_with_escapes(self):
        question, excerpts = "谁？", ['名字“甲”<乙>&\n"丙"']
        for mode in ("indexed", "baseline"):
            for evidence in ([], excerpts):
                text = score.prompt_prefix(evidence, mode) + question
                body = dict(model="pa-eye:1", stream=True, messages=[dict(role="user", content=text)])
                self.assertEqual(score.read_prompt(body, mode, question), evidence)
                with self.assertRaises(score.CheckError):
                    score.read_prompt(body, mode, "另一问")
                body["messages"].insert(0, dict(role="assistant", content="permitted history?"))
                with self.assertRaises(score.CheckError):
                    score.read_prompt(body, mode, question)

    def test_polling_is_bounded_and_waits_for_delivery(self):
        probe = score.DeliveryProbe()
        list(probe.respond("/api/show", {"model": "pa-eye:1"}))
        self.assertFalse(probe.arrived.is_set())
        list(probe.respond("/api/chat", {}))
        self.assertTrue(probe.arrived.is_set())
        still = dict(id="pending", status="running")
        done = dict(id="done", status="succeeded")
        phone = Mock()
        with patch.object(probe.arrived, "wait") as wait, patch.object(score.time, "sleep"):
            self.assertEqual(score.completion(phone, probe, done), done)
            wait.assert_not_called()
            phone.call.return_value = still
            self.assertEqual(score.completion(phone, probe, still), still)
            wait.assert_called_once_with(8)
            self.assertEqual(phone.call.call_count, 12)
            phone.call.reset_mock()
            phone.call.side_effect = [still, done]
            self.assertEqual(score.completion(phone, probe, still), done)
            self.assertEqual(phone.call.call_count, 2)

    def test_cross_run_differences_include_timeouts_but_separate_normal_pairs(self):
        row = dict(baseline=dict(self.obs("住在南边"), calls=1, route=""),
                   preview=self.obs("星期二", "天依去东桥。"),
                   indexed=dict(self.obs("星期二"), calls=1, route="indexed_reranked"))
        old = dict(rows=[copy.deepcopy(row) for _ in range(4)], passages=10)
        new = copy.deepcopy(old)
        old["rows"][0]["indexed"] = dict(self.obs(), calls=1, route="indexed_fallback_empty")
        new["rows"][1]["indexed"]["route"] = "indexed_fallback"
        new["rows"][2]["indexed"] = dict(self.obs(), calls=1, route="indexed_reranked_empty")
        new["rows"][3]["preview"]["spans"].reverse()
        diff = score.compare(old, new)
        self.assertEqual(diff["indexed"], dict(changed=[0, 2], bothNormal=2, changedBothNormal=[2],
                                                recovered=[0], newFallback=[1]))
        self.assertEqual(diff["preview"]["changedBothNormal"], [3])
        self.assertEqual(diff["baseline"]["changed"], [])
        with self.assertRaises(score.CheckError):
            score.compare(old, dict(new, passages=11))

    def test_pairwise_totals_cannot_conflate_abstention_with_article_hit(self):
        qs = [self.ref] * score.N
        rows = [dict(baseline=dict(self.obs("住在南边"), calls=1, route=""),
                     preview=self.obs("星期二"), indexed=dict(self.obs(), calls=1, route="indexed_hybrid_empty"))
                for _ in qs]
        rows[0]["indexed"] = dict(self.obs("星期二"), calls=1, route="indexed_reranked")
        rows[1]["baseline"] = dict(self.obs("星期二"), calls=1, route="")
        data = dict(schema=1, dataset=score.CORPUS, sample=score.SAMPLE, binarySha256="1" * 64, passages=10, rows=rows)
        report = score.summarize(data, self.docs, qs)
        self.assertEqual(report["paired"]["indexed"], dict(gained=[0], lost=[1]))
        counts = score.count_tokens(rows, self.docs, qs, len)
        self.assertEqual(set(counts["totals"]), {"baseline", "indexed"})
        for mode, costs in counts["totals"].items():
            self.assertEqual(costs["added"], report["modes"][mode]["characters"])
        with self.assertRaises(ValueError):
            score.count_tokens(rows[:-1], self.docs, qs, len)
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "report.json"
            p.write_text(json.dumps(dict(record=data, summary=report)), encoding="utf-8")
            self.assertEqual(score.replay(p, self.docs, qs), report)
            self.assertEqual(score.replay(p, self.docs, qs, previous=p)["comparison"]["indexed"]["changed"], [])
            prior = Path(d) / "prior.json"
            prior.write_bytes(p.read_bytes())
            bad = copy.deepcopy(data)
            bad["rows"][1]["indexed"] = rows[0]["indexed"]
            p.write_text(json.dumps(dict(record=bad, summary=report)), encoding="utf-8")
            with self.assertRaises(score.CheckError):
                score.replay(p, self.docs, qs)
            with self.assertRaises(score.CheckError):
                score.replay(prior, self.docs, qs, previous=p)
            with self.assertRaises(score.CheckError):
                score.dataset(p)


if __name__ == "__main__":
    unittest.main()
