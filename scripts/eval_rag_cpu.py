"""Measure ONNX intra-op parallelism on fixed synthetic requests. CPU time is not energy."""

import argparse
import gc
import hashlib
import json
import math
from pathlib import Path
import re
import runpy
from statistics import median
import subprocess
import time

SPEC = Path(__file__).resolve().parents[1] / "backend/internal/localrag/manifest.json"
ORDER = (4, 6, 8, 5, 5, 8, 6, 4)
REPEATS = 12
WIDTHS = dict(long=(228, 211, 197, 221, 232, 203, 230, 164),
              mixed=(18, 20, 110, 14, 32, 114, 13, 235),
              short=(19, 12, 18, 23, 27, 29, 17, 11))


def request(kind, number):
    heads = ("访客请走南门。", "北边的门只给员工通行。", "西门正在维修。", "参观时间为早晨九点到下午七点。",
             "雨具存放在东门。", "停车场在西面。", "老师约定在一楼大厅见面。", "团体在周末需要预约。")
    pad = ("沿着展馆的河边步道，有介绍飞鸟与当地湿地保护的泡沫展板。"
           "东面的长廊布置了关于本地历史与传统民俗活动的资料，每张照片后面附有年代与地点。")
    return dict(mode="pairs", query="展览馆的访客应该从什么地方进入？",
                texts=[(t + "参观记录" + str(230 + number) + "。" + pad * 5)[:n]
                       for t, n in zip(heads, WIDTHS[kind], strict=True)])


def batch(infer, models, kind, digest):
    jobs = [request(kind, i) for i in range(REPEATS)]
    infer(models, jobs[0])
    times = dict(ms=[], cpu=[])
    for job in jobs:
        start = time.perf_counter()
        cpu = time.process_time()
        out = infer(models, job)
        times["cpu"].append(round(1000 * (time.process_time() - cpu), 3))
        times["ms"].append(round(1000 * (time.perf_counter() - start), 3))
        if len(out["scores"]) != 8:
            raise ValueError("incomplete score batch")
        digest.update(json.dumps(out, sort_keys=True, allow_nan=False).encode())
    return times


def measure():
    worker = runpy.run_path(str(SPEC.with_name("worker.py")))
    load, create = worker["load_models"], worker["cpu_session"]
    pins = json.loads(SPEC.read_bytes())
    rows = []
    for count in ORDER:
        def with_threads(data, options):
            options.intra_op_num_threads = count
            return create(data, options)

        # In this disposable interpreter only, vary one ORT setting at load time.
        load.__globals__["cpu_session"] = with_threads
        models = load(pins)
        digest = hashlib.sha256()
        samples = {k: batch(worker["infer"], models, k, digest) for k in WIDTHS}
        rows.append(dict(count=count, digest=digest.hexdigest(), measurements=samples))
        del models
        gc.collect()
    return rows


def summarize(rows):
    if not isinstance(rows, list) or len(rows) != len(ORDER):
        raise ValueError("missing one side of the CPU comparison")
    groups = {}
    for n, row in zip(ORDER, rows, strict=True):
        if (set(row) != {"count", "measurements", "digest"} or type(row["count"]) is not int
                or row["count"] != n or set(row["measurements"]) != set(WIDTHS)
                or not re.fullmatch("[0-9a-f]{64}", row["digest"]) or row["digest"] != rows[0]["digest"]):
            raise ValueError("changed trial order, score or number of workloads")
        for k, timings in row["measurements"].items():
            if set(timings) != {"ms", "cpu"}:
                raise ValueError("missing wall time or CPU time")
            for field, values in timings.items():
                if (not isinstance(values, list) or len(values) != REPEATS or
                        any(type(v) not in (int, float) or not 0 < v < 600_000 for v in values)):
                    raise ValueError("invalid measurement")
                groups.setdefault((n, k, field), []).extend(values)
    result = {}
    for n in sorted(set(ORDER)):
        row = {}
        for k in WIDTHS:
            wall = sorted(groups[n, k, "ms"])
            cpu = median(groups[n, k, "cpu"])
            row[k] = dict(ms=round(median(wall), 3), p95=wall[math.ceil(len(wall) * .95) - 1],
                          cpu=round(cpu, 3), cpuRatio=round(cpu / median(groups[4, k, "cpu"]), 5))
        result[n] = row
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rag-dir", type=Path)
    actions = parser.add_mutually_exclusive_group(required=True)
    actions.add_argument("--worker", action="store_true", help=argparse.SUPPRESS)
    actions.add_argument("--replay", type=Path)
    actions.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.worker:
        return measure()

    from verify_rag import load
    if args.replay:
        if args.rag_dir:
            parser.error("replay does not load any models")
        return summarize(load(args.replay))

    import setup_rag
    if args.output.exists() or not args.output.parent.is_dir() or not args.rag_dir:
        parser.error("supply --rag-dir and an unused output filename")
    home = args.rag_dir.resolve(strict=True)
    cmd = [str(setup_rag.interpreter(home)), "-I", "-B", "-X", "utf8", str(Path(__file__).resolve()), "--worker"]
    rows = json.loads(subprocess.check_output(cmd, env=setup_rag.offline_env(home), cwd=home, timeout=1200))
    summary = summarize(rows)
    with args.output.open("x", encoding="utf-8", newline="\n") as f:
        json.dump(rows, f, allow_nan=False)
        f.write("\n")
    return summary


if __name__ == "__main__":
    print(json.dumps(main(), indent=2, allow_nan=False))
