"""Measure the time to decoded chat text with a controlled upstream and a real TLS gateway."""
import argparse
import json
import math
from pathlib import Path
from statistics import median

from evalkit.memory import distribution
from evalkit.runtime import go_test, source_revision

TEST = "TestEvaluationTextDelivery"
KINDS = {"short": "短答", "stream": "连续输出", "stop": "首段后打断"}
TIMINGS = ("accepted_ms", "upstream_ms", "delivery_ms", "first_ms", "complete_ms", "stop_ack_ms")


def validate(row):
    for key in ("round", "sample", "versions", "reads"):
        if type(row[key]) is not int or row[key] < 1:
            raise ValueError(f"invalid {key}")
    for key in TIMINGS:
        ms = row[key]
        if type(ms) not in (float, int) or not math.isfinite(ms) or ms < 0:
            raise ValueError(f"invalid {key}")
    first, done = row["first_ms"], row["complete_ms"]
    if (row["accepted_ms"] > first or first > done
            or not math.isclose(row["upstream_ms"] + row["delivery_ms"], first, abs_tol=1e-6)
            or row["versions"] <= row["reads"]):
        raise ValueError("inconsistent delivery timeline")
    if row["kind"] == "stop":
        if (row["versions"] < 3 or row["stop_ack_ms"] <= 0
                or not math.isclose(done - first, row["stop_ack_ms"], abs_tol=1e-6)):
            raise ValueError("invalid cancellation receipt")
    elif row["stop_ack_ms"]:
        raise ValueError("unexpected cancellation")


def summarize(run):
    if run["exit"] or run["parse_errors"] or run["tests"].get(TEST, {}).get("status") != "pass":
        raise ValueError("failed text delivery trial")
    expected = {(kind, r, i) for kind in KINDS for r in range(1, 4) for i in range(1, 101)}
    for e in run["events"]:
        validate(e)
        key = e["kind"], e["round"], e["sample"]
        if (e["id"] != "PREAD" or key not in expected or e["test"] != f'{TEST}/{key[0]}-{key[1]}'
                or run["tests"].get(e["test"], {}).get("status") != "pass"):
            raise ValueError("unknown, failed or duplicate text delivery sample")
        expected.remove(key)
    if expected:
        raise ValueError("missing text delivery samples")

    result = {}
    for kind in KINDS:
        rows = [e for e in run["events"] if e["kind"] == kind]
        metrics = {}
        for name in TIMINGS:
            per_round = [distribution([e[name] for e in rows if e["round"] == r]) for r in range(1, 4)]
            metrics[name] = {"rounds": per_round, "median_p95": median(p["p95"] for p in per_round),
                             "pooled": distribution([e[name] for e in rows])}
        result[kind] = {"ms": metrics, "n": len(rows), "reads": sum(e["reads"] for e in rows),
                        "versions": sum(e["versions"] for e in rows)}
    return result


def report(revision, stats):
    lines = ["# 从提交到读出第一段文字", "", f"版本 {revision}。合成上游，单个本机 HTTPS 客户端和一条 WSS。"
             "按事件版本拉取并解码非空正文。每组每轮预热 1 次，随后测 100 次，共 3 轮。"
             "连续输出从第一段起再间隔 25 毫秒发 8 段。打断组收到正文后马上取消，检查迟到文本和持久化终态。"
             "短答和连续输出计到读出最终正文，打断计到收到取消回执。未计手机网络、界面渲染和语音。", "",
             "下列时间为各轮 P95 的中位数，单位毫秒。读取和写入为各组累计 GET 次数和提交版本数。", "",
             "| 方式 | 提交至接收确认 | 提交至上游首段 | 上游首段至读取 | 提交至读取首段 | 提交至完成 | 取消回执 | 读取 / 写入 |",
             "|---|---:|---:|---:|---:|---:|---:|---:|"]
    for kind, name in KINDS.items():
        row = stats[kind]
        values = [f'{row["ms"][key]["median_p95"]:.3f}' for key in TIMINGS]
        if kind != "stop":
            values[-1] = "—"
        lines.append(f'| {name} | {" | ".join(values)} | {row["reads"]} / {row["versions"]} |')
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--replay", type=Path, help="recheck a previous delivery.json without rerunning the service")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("provide a new output directory")
    if args.replay:
        run = json.loads(args.replay.read_text(encoding="utf-8"))
    else:
        run = {"revision": source_revision(), **go_test([TEST], ["gateway"], perf=True, timeout=360)}
    stats = summarize(run)
    text = report(run["revision"], stats)
    args.output.mkdir(parents=True)
    (args.output / "delivery.json").write_text(json.dumps({**run, "summary": stats}, ensure_ascii=False, indent=2)
                                              + "\n", encoding="utf-8")
    (args.output / "report.md").write_text(text, encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
