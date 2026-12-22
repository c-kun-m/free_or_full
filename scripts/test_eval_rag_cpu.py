"""The CPU experiment can be checked without importing ONNX Runtime or using the network."""

import copy
import hashlib
import unittest

import eval_rag_cpu as cpu


class ThreadStudy(unittest.TestCase):
    def test_workloads_and_batch_boundaries(self):
        for kind, lengths in cpu.WIDTHS.items():
            job = cpu.request(kind, 0)
            self.assertEqual(job["mode"], "pairs")
            self.assertEqual(tuple(map(len, job["texts"])), lengths)
            calls = []

            def fake(models, request):
                calls.append(request)
                return {"scores": [0.25] * 8}

            times = cpu.batch(fake, None, kind, hashlib.sha256())
            self.assertEqual(calls, [job] + [cpu.request(kind, i) for i in range(cpu.REPEATS)])
            self.assertEqual({name: len(t) for name, t in times.items()},
                             {"ms": cpu.REPEATS, "cpu": cpu.REPEATS})
            with self.assertRaises(ValueError):
                cpu.batch(lambda *_: {"scores": [0.0]}, None, kind, hashlib.sha256())

    def test_pool_two_trials_and_reject_changed_scores_or_broken_samples(self):
        def measures(i, n):
            return {k: dict(ms=list(range(1 + i, 13 + i)), cpu=[n * 10] * 12) for k in cpu.WIDTHS}

        rows = [dict(count=n, digest="1" * 64, measurements=measures(i, n)) for i, n in enumerate(cpu.ORDER)]
        result = cpu.summarize(rows)
        self.assertEqual(result[4]["mixed"], dict(ms=10.0, p95=18, cpu=40, cpuRatio=1))
        self.assertEqual(result[6]["short"]["cpuRatio"], 1.5)
        for corrupt in (lambda r: r.pop(),
                        lambda r: r[0].update(count=6),
                        lambda r: r[0].update(count=4.0),
                        lambda r: r[-1].update(digest="0" * 64),
                        lambda r: r[2]["measurements"].pop("long"),
                        lambda r: r[3]["measurements"]["mixed"].pop("ms"),
                        lambda r: r[3]["measurements"]["mixed"]["cpu"].pop(),
                        lambda r: r[4]["measurements"]["short"].update(ms=[float("nan")] * 12),
                        lambda r: r[5]["measurements"]["long"].update(cpu=[True] * 12),
                        lambda r: r[6]["measurements"]["long"].update(cpu=[0] * 12)):
            broken = copy.deepcopy(rows)
            corrupt(broken)
            with self.assertRaises(ValueError):
                cpu.summarize(broken)


if __name__ == "__main__":
    unittest.main()
