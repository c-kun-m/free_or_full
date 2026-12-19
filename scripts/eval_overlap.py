"""Measure lexical collision losses separately from the fixed M01–M24 benchmark."""
import argparse
from itertools import product
import json
from pathlib import Path

from evalkit.runtime import go_test
from evalkit.memory import VARIANTS


def summarize(events, methods=VARIANTS):
    topics = [f"X{i:02}" for i in range(1, 9)]
    expected = set(product(topics, methods, (1, 3), range(5)))
    observed = set()
    for e in events:
        observed.add((e["id"], e["variant"], e["priority"], e["newer"]))
        if (type(e["included"]) is not bool or not 0 <= e["rank"] <= e["ranked"] <= 4
                or not 0 <= e["sent"] <= e["ranked"] or e["chars"] < 0 or (e["included"] and not e["rank"])):
            raise ValueError("invalid sample")
    if observed != expected or len(events) != len(expected):
        raise ValueError("missing, unexpected or duplicate samples")
    rows = []
    for priority, n, variant in product((1, 3), range(5), methods):
        group = [e for e in events if (e["priority"], e["newer"], e["variant"]) == (priority, n, variant)]
        rows.append({"priority": priority, "newer": n, "variant": variant, "n": len(group),
                     "found": sum(bool(r["rank"]) for r in group),
                     "included": sum(r["included"] for r in group), "chars": sum(r["chars"] for r in group),
                     "lost_at_retrieval": sorted(r["id"] for r in group if not r["rank"]),
                     "lost_at_selection": sorted(r["id"] for r in group if r["rank"] and not r["included"])})
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path, help="New directory for the challenge results")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("output directory already exists")
    result = go_test(["TestEvaluationRecallOverlap"], ["harness"], perf=True)
    if result["exit"] or result["parse_errors"]:
        raise SystemExit("Overlap test failed, see go test -tags evalperf -run TestEvaluationRecallOverlap -v")
    rows = summarize(result["events"])
    args.output.mkdir(parents=True, exist_ok=False)
    for name, records in (("trials.json", result["events"]), ("summary.json", rows)):
        (args.output/name).write_text(json.dumps(records, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    lines = ["# 多条记忆提到同一个对象时，答案还在吗", "",
             "八个合成话题，每次只增加同一对象的另一条信息。优先级 3 是把已知正确的旧事实指定为高优先级的对照。"
             "每行有八次检索。进入前四条和最终传给模型分别统计。未调用模型。", "",
             "| 旧条优先级 | 更新记录数 | 方案 | 进入前四 | 保留答案 | 字符数 | 筛选丢失 |",
             "|---|---|---|---|---|---|---|"]
    for r in rows:
        lines.append(f'| {r["priority"]} | {r["newer"]} | {r["variant"]} | {r["found"]} | '
                     f'{r["included"]} | {r["chars"]} | {", ".join(r["lost_at_selection"]) or "—"} |')
    (args.output/"report.md").write_text("\n".join(lines)+"\n", encoding="utf-8")
    print(args.output/"report.md")


if __name__ == "__main__":
    main()
