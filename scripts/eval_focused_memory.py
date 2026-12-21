"""Pair ordinary and focused memory on the original 24 questions, without a live model."""
from __future__ import annotations

import argparse
import json
import math
from pathlib import Path

from evalkit.memory import SPLITS, coverage, distribution, question_set
from evalkit.runtime import FIXTURE, go_test, source_revision

AUDIT = "TestFocusedRetrievalAudit"
SUPPORT = ["TestFocusedIndependentQuestions", "TestFocusedHardNegatives", "TestFocusedRuntimeAndGuard",
           "TestFocusedOnlyOnePreviousUserTurnAndBoundedReads", "TestFocusedCannotBypassExistingMemoryConsent",
           "TestFocusedIgnoresAssistantTextAndRejectsOverlongQueries", "TestFocusedChecksFullUserLabelBeforeUsingTagOnlyMatch",
           "TestFocusedNeverBorrowsTagsFromPrivateDuplicate", "TestFocusedEverydayContexts",
           "TestFocusedScopeRelations", "TestFocusedContextGuardAndNegativeControls", "TestFocusedHabitExclusions",
           "TestFocusedContextConflicts", "TestFocusedDetailGuards", "TestFocusedDetailPermutations",
           "TestFocusedDetailOpposites", "TestFocusedWidePoolIsBounded"]


def cases():
    originals = question_set()
    temporary = {}
    for split in SPLITS:
        path = FIXTURE.parent / f"memory_{split}.json"
        for item in json.loads(path.read_text(encoding="utf-8")):
            temporary[item["id"]] = bool(item.get("temporary"))
    return {key: (*value, temporary[key]) for key, value in originals.items()}


def assess(event, expected, repeats):
    split, required, temporary = expected
    samples = event["samples_ms"]
    if samples is None and temporary:
        samples = []
    if (event["split"] != split or event["temporary"] is not temporary or type(event["focused"]) is not bool
            or not isinstance(samples, list) or len(samples) != (0 if temporary else repeats)
            or any(type(x) not in (int, float) or not math.isfinite(x) or x < 0 for x in samples)):
        raise ValueError("Unexpected cohort or incomplete timing")
    for key in ("needed", "matched", "snippets", "chars", "extra_prompt_chars", "checks", "calls"):
        if type(event[key]) is not int or event[key] < 0:
            raise ValueError("Invalid counter")
    n = event["snippets"]
    groups = event["matches"]
    if (event["calls"] != 1 or event["checks"] != int(n > 0) or event["needed"] != required or n > 4
            or bool(n) != bool(event["chars"]) or event["chars"] > event["extra_prompt_chars"]
            or temporary and (n or event["extra_prompt_chars"])):
        raise ValueError("Unexpected side effect, temporary recall, or missing permission check")
    if (not isinstance(groups, list) or len(groups) != n or
            any(not isinstance(group, list) or any(type(x) is not int or not 0 <= x < required for x in group)
                or len(group) != len(set(group)) for group in groups)):
        raise ValueError("Invalid evidence references")
    if len({x for group in groups for x in group}) != event["matched"]:
        raise ValueError("Coverage and source labels disagree")
    _, _, complete = coverage([{"matches": group} for group in groups], required)
    ungrounded = sum(not group for group in groups)
    outcome = ("missing_evidence" if required and not complete else
               "unrelated_evidence" if not required and n else
               "surplus_evidence" if ungrounded else "pass")
    return {key: event[key] for key in ("id", "split", "needed", "matched", "chars", "extra_prompt_chars",
                                        "snippets", "temporary")} | {"outcome": outcome, "unmatched": ungrounded, "samples_ms": samples}


def summarize(run, repeats):
    if run["exit"] or run["parse_errors"] or any(
            run["tests"].get(name, {}).get("status") != "pass" for name in [AUDIT, *SUPPORT]):
        raise ValueError("Go capture or scope controls did not complete")
    expected = cases()
    paired = {"baseline": {}, "focused": {}}
    for row in run["events"]:
        key = row["id"]
        variant = "focused" if row["focused"] else "baseline"
        test = f"{AUDIT}/{key}/{variant}"
        if (key not in expected or key in paired[variant] or row["test"] != test
                or run["tests"].get(test, {}).get("status") != "pass"):
            raise ValueError("Missing, duplicate or mislabeled observation")
        paired[variant][key] = assess(row, expected[key], repeats)
    totals = {}
    for variant, table in paired.items():
        if set(table) != set(expected):
            raise ValueError("Missing comparison cases")
        latency = distribution([sample for r in table.values() for sample in r["samples_ms"]])
        totals[variant] = dict(
            evidence_cases=sum(r["needed"] > 0 for r in table.values()),
            no_evidence_cases=sum(not r["needed"] for r in table.values()),
            misses=sorted(k for k, r in table.items() if r["outcome"] == "missing_evidence"),
            irrelevant=sorted(k for k, r in table.items() if r["outcome"] == "unrelated_evidence"),
            snippets=sum(r["snippets"] for r in table.values()),
            unmatched=sum(r["unmatched"] for r in table.values()),
            surplus=sorted(k for k, r in table.items() if r["needed"] and r["unmatched"]),
            exact=sum(r["outcome"] == "pass" and not r["unmatched"] for r in table.values()),
            chars=sum(r["chars"] for r in table.values()),
            extra_prompt_chars=sum(r["extra_prompt_chars"] for r in table.values()),
            lookup_ms=latency)
    wins, losses = [], []
    for key in sorted(expected):
        before = paired["baseline"][key]["outcome"] == "pass"
        after = paired["focused"][key]["outcome"] == "pass"
        if before != after:
            (wins if after else losses).append(key)
    return {"totals": totals, "wins": wins, "losses": losses, "observations": paired,
            "metadata": {"revision": source_revision(), "repeats": repeats, "live_model": False,
                         "layer": "retrieval", "synthetic_regression": True}}


def describe(summary):
    lines = ["# 单次精简记忆对照", "",
             "同一批合成问题分别通过普通和精简检索。捕获生成接口实际收到的摘录，独立按来源、证据组与禁止外发条件评分。",
             "没有调用生成或向量模型。已见过的回归题不能证明泛化能力。字符数包含中文标点，不等于 token 数或真实费用。", "",
             "| 方式 | 证据齐全 | 无证据时误传 | 未命中标注的片段 | 齐全且无额外片段 | 记忆字符 | 新增提示字符 | 检索 P95 |",
             "|---|---:|---:|---:|---:|---:|---:|---:|"]
    for key, name in [("baseline", "普通"), ("focused", "精简")]:
        r = summary["totals"][key]
        a, b = r["evidence_cases"], r["no_evidence_cases"]
        lines.append(f"| {name} | {a - len(r['misses'])}/{a} | {len(r['irrelevant'])}/{b} | "
                     f"{r['unmatched']}/{r['snippets']} | {r['exact']}/{a+b} | {r['chars']} | {r['extra_prompt_chars']} | {r['lookup_ms']['p95']:.3f} ms |")
    lines.extend(["", "逐条片段检查来源和证据组。带出未命中任何标注的片段会降低严格通过率，即使同一问题的答案证据已经找齐。"
                  "该指标衡量与合成标注的一致性，不能证明片段的全部文字都有用。"])
    current = summary["totals"]["focused"]
    for label, keys in [("改善", summary["wins"]), ("退步", summary["losses"]),
                        ("精简检索缺证据", current["misses"]), ("精简检索误传", current["irrelevant"]),
                        ("带有额外未标注片段", current["surplus"])]:
        lines.extend(["", f"- {label}的题目有 {'、'.join(keys)}。" if keys else f"- 未发现{label}的题目。"])
    lines.extend(["", f"每种方式计时 {current['lookup_ms']['n']} 次。临时消息跳过检索，计时不含网络、生成和发送前的再次权限检查。",
                  "两侧均须通过权限、重复请求、临时消息和工具调用检查。独立的词句筛选和困难反例属于开发测试，不计入上述 24 题。"])
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True, help="Unused output folder")
    parser.add_argument("--repeats", type=int, default=100)
    parser.add_argument("--strict", action="store_true", help="Fail on any focused lookup error, including known misses")
    args = parser.parse_args()
    if not 1 <= args.repeats <= 500 or args.output.exists():
        parser.error("Choose 1 to 500 repeats and a new output folder")
    run = go_test([AUDIT, *SUPPORT], ["harness"], extra={"PA_EVAL_FOCUS_LOOPS": str(args.repeats)}, timeout=300)
    summary = summarize(run, args.repeats)
    report = describe(summary)
    args.output.mkdir(parents=True)
    (args.output / "summary.json").write_text(json.dumps(summary, indent=2, allow_nan=False), encoding="utf-8")
    (args.output / "report.md").write_text(report, encoding="utf-8")
    print(report)
    focused = summary["totals"]["focused"]
    return 1 if summary["losses"] or args.strict and (focused["misses"] or focused["irrelevant"] or focused["surplus"]) else 0


if __name__ == "__main__":
    raise SystemExit(main())
