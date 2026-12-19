"""Measure a device-scoped stop signal while the only SQLite connection is held."""

import argparse
import json
import math
from pathlib import Path
from statistics import median

from evalkit.memory import distribution
from evalkit.runtime import go_test, source_revision

TEST = "TestEvaluationBusyInterrupt"
ROUNDS = range(1, 4)
PAIRS = range(1, 51)
TIMES = ("provider_ms", "hold_ms", "ack_ms")
ARMS = {False: "https", True: "wss_https"}


def summarize(run):
    if (type(run.get("exit")) is not int or run["exit"] or type(run.get("parse_errors")) is not int
            or run["parse_errors"] or run["tests"].get(TEST, {}).get("status") != "pass"):
        raise ValueError("failed interrupt trial")
    samples = {}
    for e in run["events"]:
        if any(type(e.get(k)) is not int for k in ("round", "pair", "position")):
            raise ValueError("invalid sample index")
        r, p, pos = e["round"], e["pair"], e["position"]
        signal = (r + p + pos) % 2 == 0
        name = f"{TEST}/{r}"
        if (e.get("id") != "PBUSY" or r not in ROUNDS or p not in PAIRS or pos not in (0, 1)
                or e.get("test") != name or run["tests"].get(name, {}).get("status") != "pass"
                or e.get("verified") is not True or e.get("signal") is not signal
                or (r, p, signal) in samples):
            raise ValueError("unexpected, duplicate or unverified interrupt trial")
        for k in TIMES:
            ms = e.get(k)
            if type(ms) not in (float, int) or not math.isfinite(ms) or ms <= 0:
                raise ValueError(f"invalid {k}")
        if e["ack_ms"] < e["hold_ms"] or (not signal and e["provider_ms"] < e["hold_ms"]):
            raise ValueError("early HTTP receipt or invalid database hold")
        samples[r, p, signal] = e
    if len(samples) != len(ROUNDS) * len(PAIRS) * 2:
        raise ValueError("missing interrupt trials")

    result = {}
    for signal, label in ARMS.items():
        rows = [samples[r, p, signal] for r in ROUNDS for p in PAIRS]
        ms = {}
        for k in TIMES:
            rounds = [distribution([e[k] for e in rows if e["round"] == r]) for r in ROUNDS]
            ms[k] = dict(rounds=rounds, median_p95=median(v["p95"] for v in rounds),
                         pooled=distribution([e[k] for e in rows]))
        before = sum(e["provider_ms"] < e["hold_ms"] for e in rows)
        result[label] = dict(n=len(rows), before_release=before, ms=ms)
    result["median_paired_gain_ms"] = {
        k: median(samples[r, p, False][k] - samples[r, p, True][k] for r in ROUNDS for p in PAIRS)
        for k in ("provider_ms", "ack_ms")
    }
    return result


def report(revision, stats):
    lines = [
        "# 数据库忙时的对话打断", "",
        f"版本 {revision}。在同一台电脑上使用真实 TLS、WSS 和 SQLite。用受控上游等待取消信号。"
        "每次开始生成后占用唯一的数据库连接约 80 毫秒，再从客户端发起打断。"
        "3 轮，每轮热身一对后测 50 对，交替两种方式的先后顺序。"
        "每个样本核对 HTTP 回执、事件序号、终态与数据库版本。", "",
        "以下汇总各组全部样本，时间单位为毫秒。模型感知指上游协程观察到取消。"
        "该值不代表实际 GPU 停算、手机网络延迟或扬声器停声。", "",
        "| 路径 | 释放前感知 | 模型感知 P50 / P95 / 最大 | 实际占用 P50 / P95 / 最大 | 回执 P50 / P95 / 最大 |",
        "|---|---:|---:|---:|---:|",
    ]
    for label, name in [("https", "仅 HTTPS"), ("wss_https", "WSS 信号和 HTTPS")]:
        row = stats[label]
        cells = [" / ".join(f'{row["ms"][k]["pooled"][q]:.3f}' for q in ("p50", "p95", "max")) for k in TIMES]
        lines.append(f'| {name} | {row["before_release"]}/{row["n"]} | {" | ".join(cells)} |')
    gains = stats["median_paired_gain_ms"]
    lines.extend(["", f'按配对计算耗时差的中位数，模型感知提前 {gains["provider_ms"]:.3f} 毫秒，'
                  f'回执提前 {gains["ack_ms"]:.3f} 毫秒。负数表示更慢。'])
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--replay", type=Path, help="Recheck an earlier interrupt.json without network or Go")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("provide a new output directory")
    if args.replay:
        run = json.loads(args.replay.read_text(encoding="utf-8"))
    else:
        run = {"revision": source_revision(), **go_test([TEST], ["gateway"], perf=True, timeout=120)}
    stats = summarize(run)
    text = report(run["revision"], stats)
    args.output.mkdir(parents=True)
    (args.output / "interrupt.json").write_text(
        json.dumps({**run, "summary": stats}, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    (args.output / "report.md").write_text(text, encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
