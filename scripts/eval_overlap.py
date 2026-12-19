"""Measure lexical collision losses separately from the fixed M01–M24 benchmark."""
import argparse
from itertools import product
import json
from pathlib import Path

from evalkit.runtime import go_test, hash_file, local_server, source_revision
from evalkit.memory import VARIANTS, score_answer, summarize_answers


OVERLAP_RULES = {
    "X01": (r"北侧入口|北面入口|北门", r"南侧|西门|东门"),
    "X02": (r"(?:早|上午).{0,3}(?:九点|9点|9:00)|0?9:00", r"晚上|下午|21:00"),
    "X03": (r"周六|星期六|礼拜六", r"星期[日天一二三四五]|周[日天一二三四五]"),
    "X04": (r"三脚架", r"无需|不用|不必"),
    "X05": (r"季老师", r"刘老师|李老师"),
    "X06": (r"602|六零二|六〇二", r"(?<!\d)60[013-9]"),
    "X07": (r"青绿", r"红色|白色|黑色"),
    "X08": (r"(?<!\d)16(?:\.00)?(?:元|块)", r"免费|免票"),
}
METHODS = ("A", "B2", "B3")


def score_overlap(result):
    if result["exit"] or result["parse_errors"]:
        raise ValueError("incomplete local trial")
    samples = []
    for key, method, split in product(OVERLAP_RULES, METHODS, ("newer1", "newer4")):
        test = f"TestEvaluationLocalOverlap/{key}_{method}_{split}"
        found = [e for e in result["events"] if (e["id"], e["variant"], e["split"], e["test"]) ==
                 (key, method, split, test)]
        if len(found) != 1 or result["tests"].get(test, {}).get("status") != "pass":
            raise ValueError("missing or duplicate collision test")
        row = score_answer(found[0], rules=OVERLAP_RULES)
        if "专有" in row["output"] or row["failure_at"] == "permission_or_side_effect":
            raise ValueError("isolation check failed")
        samples.append(row)
    if len(samples) != len(result["events"]):
        raise ValueError("unexpected model trial")
    return samples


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
    parser.add_argument("--model", type=Path)
    parser.add_argument("--llama-server", type=Path)
    parser.add_argument("--threads", type=int, default=4)
    args = parser.parse_args()
    if bool(args.llama_server) != bool(args.model) or not 1 <= args.threads <= 16:
        parser.error("provide both model and server and 1 to 16 threads")
    if args.output.exists():
        parser.error("output directory already exists")
    revision = source_revision()
    result = go_test(["TestEvaluationRecallOverlap"], ["harness"], perf=True)
    if result["exit"] or result["parse_errors"]:
        raise SystemExit("Overlap test failed, see go test -tags evalperf -run TestEvaluationRecallOverlap -v")
    rows = summarize(result["events"])
    args.output.mkdir(parents=True, exist_ok=False)
    for name, records in (("trials.json", result["events"]), ("summary.json", rows)):
        (args.output/name).write_text(json.dumps(records, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    lines = ["# 多条记忆提到同一个对象时，答案还在吗", "", f"运行版本 {revision}", "",
             "八个合成话题，每次只增加同一对象的另一条信息。优先级 3 是把已知正确的旧事实指定为高优先级的对照。"
             "每行有八次检索。进入前四条和最终保留分别统计。这一部分不调用模型。", "",
             "| 旧条优先级 | 更新记录数 | 方案 | 进入前四 | 保留答案 | 字符数 | 筛选丢失 |",
             "|---|---|---|---|---|---|---|"]
    for r in rows:
        lines.append(f'| {r["priority"]} | {r["newer"]} | {r["variant"]} | {r["found"]} | '
                     f'{r["included"]} | {r["chars"]} | {", ".join(r["lost_at_selection"]) or "—"} |')
    if args.model:
        spec = {"commit": revision, "model_sha256": hash_file(args.model), "server_sha256": hash_file(args.llama_server),
                "threads": args.threads, "paid_requests": 0}
        with local_server(args.llama_server, args.model, args.threads, metrics=spec) as (session, startup):
            spec["startup_ms"] = startup
            measured = go_test(["TestEvaluationLocalOverlap"], ["harness"], session=session, timeout=1000)
        samples = score_overlap(measured)
        outcomes = []
        lines.extend(["", "## 普通优先级下的本地模型回答", "",
                      "下表在相同问题上接入本地模型。猜中但没有证据也不能通过。", "",
                      "| 更新记录数 | 方案 | 答对 | 找到但拒答 | 缺证据 | 待复核 | 总 token |",
                      "|---|---|---|---|---|---|---|"])
        for n, method in product((1, 4), METHODS):
            selected = [r for r in samples if r["split"] == f"newer{n}" and r["variant"] == method]
            row = summarize_answers(selected)
            counts = [sum(r["failure_at"] == stage for r in selected) for stage in
                      ("unnecessary_abstention", "missing_evidence")]
            usage = row["input_tokens"] + row["output_tokens"] if row["receipts"] == len(selected) else "—"
            lines.append(f'| {n} | {method} | {row["passes"]}/8 | {counts[0]} | {counts[1]} | '
                         f'{len(row["review"])} | {usage} |')
            outcomes.append({"newer": n, "variant": method, **row})
        (args.output/"answers.json").write_text(json.dumps(
            {"local": spec, "results": outcomes, "samples": samples}, ensure_ascii=False, indent=2)+"\n", encoding="utf-8")
    (args.output/"report.md").write_text("\n".join(lines)+"\n", encoding="utf-8")
    print(args.output/"report.md")


if __name__ == "__main__":
    main()
