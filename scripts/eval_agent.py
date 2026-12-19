"""Run synthetic agent, retrieval and grader experiments. See docs/V06_EVALUATION.md."""
from __future__ import annotations

import argparse
from collections import Counter
import datetime as dt
import json
import math
from pathlib import Path
import platform
import re
import subprocess
from statistics import median

from evalkit.calibration import calibrate, grade, rate
from evalkit.challenges import challenge
from evalkit.contrasts import contrasts
from evalkit.memory_checks import answer_checks
from evalkit.memory import (QA_VARIANTS, SPLITS, VARIANTS, distribution, question_set,
                            score_answer, score_evidence, summarize_answers, summarize_evidence)
from evalkit.runtime import (FIXTURE, ROOT, STATE_CASES, clean_env, go_test, hash_file,
                             local_server, source_revision, state_trials)

REPORT_VARIANTS = {"raw": "TestEvaluationLocalReports", "guided": "TestEvaluationGuidedReports",
                   "calculated": "TestEvaluationCalculatedReports", "controlled": "TestEvaluationControlledReports"}
VISUAL = ("I01", "I02")
CHART_VARIANTS = ("pixels", "transcript", "pixels_extract", "transcript_extract")


def version(command):
    try:
        proc = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, env=clean_env(), timeout=10)
        return proc.stdout.strip() if proc.returncode == 0 else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def overview(rows):
    counts = Counter(r["status"] for r in rows)
    resolved = counts["pass"] + counts["fail"]
    return {"counts": dict(counts), "pass_when_decided": rate(counts["pass"], resolved),
            "coverage": rate(resolved, len(rows)), "completion": rate(counts["pass"], len(rows))}


def missing(case, run, test):
    if run is None:
        return {"id": case, "status": "not_run", "reason": "本轮未启用"}
    if run["exit"] == 127:
        return {"id": case, "status": "blocked", "reason": "未找到 Go 或本地推理环境不可用"}
    if run["exit"] == 124 or run["tests"].get(test, {}).get("status") == "fail":
        return {"id": case, "status": "fail", "reason": "运行失败或超时"}
    if run["tests"].get(test, {}).get("status") == "skip":
        return {"id": case, "status": "blocked", "reason": "测试环境缺少能力"}
    return {"id": case, "status": "grader_error", "reason": "未收到唯一完整的执行记录"}


def result_of(case, func, value):
    try:
        return func(value)
    except (TypeError, ValueError, KeyError, ArithmeticError, AssertionError) as exc:
        return {"id": case, "status": "grader_error", "reason": type(exc).__name__}


def states(run):
    rows = []
    for case, names in STATE_CASES.items():
        trace = [e for e in run["events"] if e["id"] == case]
        tests = {name: run["tests"].get(name) for name in names}
        bad = next((name for name, test in tests.items() if not test or test["status"] != "pass"), None)
        grade_row = missing(case, run, bad) if bad else result_of(case, lambda x: grade(case, x), trace)
        rows.append({"id": case, "layer": "runtime" if case in ("S02", "S04") else "component",
                     "real_inference": False, "tests": tests, "trace": trace, **grade_row})
    return rows


def report_rows(run, variant):
    scored = []
    for case in ("R01", "R02"):
        for attempt in range(1, 4):
            key = f"{REPORT_VARIANTS[variant]}/{case}_{attempt}"
            matches = [e for e in run["events"] if e["test"] == key and e["id"] == case and
                       e.get("variant") == variant and e["attempt"] == attempt] if run else []
            row = {"id": case, "variant": variant, "attempt": attempt, "layer": "runtime",
                   "real_inference": False}
            if len(matches) != 1:
                row.update(missing(case, run, key))
            else:
                e = matches[0]
                row.update(e, real_inference=e["calls"] > 0)
                if (e["terminal"] != "succeeded" or e["finish"] != "stop" or e["tools"] or
                        e.get("calculator_calls") != int(variant in ("calculated", "controlled")) or
                        (variant == "controlled" and e.get("recommendation") not in ("A", "B")) or
                        e["calls"] != 1 or run["tests"].get(key, {}).get("status") != "pass"):
                    row.update(status="fail", reason="生成未正常结束或执行轨迹不符", failure_at="execution")
                else:
                    row.update(result_of(case, lambda x: grade(case, x), e["output"]))
            scored.append(row)
    return scored


def chart_rows(run, variant):
    rows = []
    for case in VISUAL:
        for attempt in range(1, 4):
            key = f"TestEvaluationLocalChart/{case}_{variant}_{attempt}"
            matches = [e for e in run["events"] if e["test"] == key and e["id"] == case and
                       e.get("variant") == variant and e.get("attempt") == attempt] if run else []
            row = {"id": case, "variant": variant, "attempt": attempt, "layer": "isolated_vision",
                   "real_inference": False}
            if len(matches) != 1:
                row.update(missing(case, run, key))
            else:
                e = matches[0]
                row.update(e, real_inference=e["calls"] > 0)
                if (e["terminal"] != "succeeded" or e["finish"] != "stop" or e["tools"] or
                        variant.startswith("pixels") != (e["image_bytes"] > 0) or e["calls"] != 1 or
                        variant.endswith("_extract") != bool(e.get("extraction")) or
                        run["tests"].get(key, {}).get("status") != "pass"):
                    row.update(status="fail", reason="图像输入或执行轨迹不符", failure_at="execution")
                elif not e.get("usable"):
                    row.update(status="fail", reason="字段不完整或互相矛盾，程序拒绝计算", failure_at="extraction")
                else:
                    row.update(result_of(case, lambda x: grade(case, x), e["output"]))
            rows.append(row)
    return rows


def attempts(rows, cases=("R01", "R02")):
    result = {}
    for case in cases:
        trials = [r for r in rows if r["id"] == case]
        measured = all(r["status"] in ("pass", "fail") for r in trials)
        passes = [r["status"] == "pass" for r in trials]
        result[case] = {**overview(trials), "first": passes[0] if trials[0]["status"] in ("pass", "fail") else None,
                        "any_of_three": any(passes) if measured else None,
                        "all_three": all(passes) if measured else None,
                        "elapsed_ms": [r.get("elapsed_ms") for r in trials],
                        "first_ms": [r.get("first_ms") for r in trials],
                        "tokens": [[r.get("input_tokens"), r.get("output_tokens")] for r in trials]}
    return result


def memory_rows(run, answers=False):
    rows = []
    for case, (split, required) in question_set().items():
        for variant in (QA_VARIANTS if answers else VARIANTS):
            test = f"TestEvaluationLocalMemory/{case}_{variant}" if answers else (
                f"TestRetrieval{split.capitalize()}/{case}/{variant}")
            matches = [e for e in run["events"] if e["test"] == test and e["id"] == case
                       and e["variant"] == variant and e["split"] == split and e["needs"] == required] if run else []
            row = {"id": case, "split": split, "needs": required, "variant": variant,
                   "layer": "local_qa" if answers else "retrieval", "real_inference": False}
            if len(matches) != 1:
                row.update(missing(case, run, test))
            else:
                row.update(result_of(case, score_answer if answers else score_evidence, matches[0]))
                row["real_inference"] = answers and matches[0].get("calls", 0) > 0
                if run["tests"].get(test, {}).get("status") != "pass":
                    row.update(status="fail", failure_at="execution")
            rows.append(row)
    return rows


def memory_summary(rows, answers=False):
    result = {}
    for variant in (QA_VARIANTS if answers else VARIANTS):
        result[variant] = {}
        for group in ("all", *SPLITS):
            subset = [r for r in rows if r["variant"] == variant and (group == "all" or group == r["split"])]
            measure = summarize_answers if answers else summarize_evidence
            result[variant][group] = {**overview(subset), **measure(subset)}
    return result


def paired(rows, summaries):
    """Show losses even when net results improve. Include all scheduled cases."""
    aligned = {(r["variant"], r["id"]): r for r in rows}
    results = {}
    for variant in VARIANTS[1:]:
        results[variant] = {}
        for split in ("all", *SPLITS):
            diffs = {"gained": [], "lost": [], "unresolved": [], "same": 0}
            for case, (group, _) in question_set().items():
                if split != "all" and group != split:
                    continue
                a, b = (aligned.get((v, case), {}).get("status") for v in ("A", variant))
                if a not in ("pass", "fail") or b not in ("pass", "fail"):
                    diffs["unresolved"].append(case)
                elif a == b:
                    diffs["same"] += 1
                else:
                    diffs["gained" if b == "pass" else "lost"].append(case)
            before, after = (summaries[v][split] for v in ("A", variant))
            for field in ("tokens_per_pass", "chars", "prompt_bytes"):
                if field not in before:
                    continue
                complete = all(d["executed"] == d["planned"] for d in (before, after))
                diffs[field+"_reduction"] = (round(1 - after[field] / before[field], 5)
                                               if complete and before[field] and after[field] is not None else None)
            results[variant][split] = diffs
    return results


def ios_rows(log):
    ocr = {"id": "O01", "layer": "ios_vision", "real_inference": False, "status": "not_run"}
    if log:
        text = log.read_text(encoding="utf-8", errors="replace")
        matches = re.findall(r"Test Case '-\[PhoneAssistantTests\.ReceiptTests testScreenshotDownsamplingAndVision\]' (passed|failed|skipped)", text)
        ocr.update(status={"passed": "pass", "failed": "fail", "skipped": "blocked"}.get(
            matches[0] if len(matches) == 1 else "", "grader_error"), log_sha256=hash_file(log))
    return [ocr] + [{"id": code, "status": "not_run", "layer": "chat", "real_inference": False,
                    "reason": "本脚本单测模型和 OCR，正式图片请求由 eval_local_features.py 独立评测"} for code in VISUAL]


def performance(run):
    if run is None:
        return {"status": "not_run"}
    result = {"status": "pass" if not run["exit"] and not run["parse_errors"] else "fail"}
    fields = ("first_emit_ms", "provider_observed_ms", "durable_ack_ms")
    valid = [r for r in run["events"] if r.get("id") == "PSTOP" and r.get("request")
             and r.get("late_rejected") is True and r.get("status") == "cancelled"
             and all(type(r.get(k)) in (int, float) and math.isfinite(r[k]) and r[k] >= 0 for k in fields)]
    if len(run["events"]) != 600 or len(valid) != 600:
        result["status"] = "fail"
    for width in (1, 4):
        rounds = []
        for trial in range(1, 4):
            samples = [r for r in valid if r.get("width") == width and r.get("round") == trial]
            if len(samples) != 100 or len({s["request"] for s in samples}) != 100:
                result["status"] = "fail"
            rounds.append({key: distribution([r[key] for r in samples]) for key in fields})
        result[str(width)] = {
            "rounds": rounds,
            "p95_median": {key: median(r[key]["p95"] for r in rounds)
                           for key in rounds[0] if all(r[key]["n"] for r in rounds)},
        }
    return result


GATEWAY_PARTS = ("request_ms", "authentication_and_gate_ms", "runtime_and_commit_ms",
                 "encoding_ms", "response_ms")
GATEWAY_FIELDS = (*GATEWAY_PARTS, "round_trip_ms", "provider_observed_ms")


def gateway_performance(run):
    if run is None:
        return {"status": "not_run"}
    # Only the five synchronous segments partition the round trip. Observation
    # of context cancellation is concurrent with the database transaction.
    def is_valid(row):
        return (row.get("id") == "PGATE" and bool(row.get("request"))
                and all(type(row.get(k)) in (float, int) and math.isfinite(row[k]) and row[k] >= 0
                        for k in GATEWAY_FIELDS)
                and math.isclose(sum(row[k] for k in GATEWAY_PARTS), row["round_trip_ms"], abs_tol=.00001))

    valid = [s for s in run["events"] if is_valid(s)]
    ok = not run["exit"] and not run["parse_errors"] and len(valid) == len(run["events"]) == 300
    rounds = []
    for trial in range(1, 4):
        samples = [s for s in valid if s.get("round") == trial]
        ok = ok and len(samples) == len({s["request"] for s in samples}) == 100
        rounds.append({key: distribution([s[key] for s in samples]) for key in GATEWAY_FIELDS})
    return {"status": "pass" if ok else "fail", "rounds": rounds,
            "slowest_sample": max(valid, key=lambda s: s["round_trip_ms"], default=None),
            "p95_median": {k: median(r[k]["p95"] for r in rounds) for k in GATEWAY_FIELDS} if ok else {}}


def pct(value):
    return "—" if value is None else f"{value:.1%}"


def write_report(folder, summary):
    def frac(rate):
        return f'{rate["n"]}/{rate["total"]}' if rate["total"] else "—"

    def completion(row):
        for status, title in (("blocked", "受阻"), ("not_run", "未运行"), ("grader_error", "评分异常")):
            if row["counts"].get(status) == row["completion"]["total"]:
                return title
        return frac(row["completion"])

    out = ["# 本地评测结果", "", f'运行版本 `{summary["commit"]}` · {summary["utc"]}',
           "", "各任务按执行层级分别报告。受阻、未运行及缺少能力的任务不计作通过。", "",
           "## 状态、视觉与评估器", ""]
    for row in summary["states"] + summary["vision"]:
        out.append(f'- {row["id"]} · {row["layer"]} · `{row["status"]}`')
    check = summary["calibration"]["total"]
    extra = summary["challenges"]["total"]
    checks = summary["memory_checks"]["total"]
    additions = summary["contrasts"]["total"]
    out.extend(["", f'评分器校准使用 {check["n"]} 个公开样本。误放 {frac(check["false_pass"])}，误拒 {frac(check["false_fail"])}，未判 {frac(check["unresolved"])}。标签尚未独立复核。',
                f'另测 {extra["n"]} 个改写和反例。误放 {frac(extra["false_pass"])}，误拒 {frac(extra["false_fail"])}，未判 {frac(extra["unresolved"])}。这些例子参与了修正规则。',
                f'记忆评分另测 {checks["n"]} 个正反样本与执行对照。误放 {frac(checks["false_pass"])}，误拒 {frac(checks["false_fail"])}，未判 {frac(checks["unresolved"])}。这些样本也参与过修正。',
                f'向正确答案追加一句结论，共 {additions["n"]} 例。误放 {frac(additions["false_pass"])}，误拒 {frac(additions["false_fail"])}，未判 {frac(additions["unresolved"])}。这组用于回归检查。',
                "", "## 经营简报与追问", "",
                "raw 为直接作答，guided 增加任务提示，calculated 先计算再让模型写作。"
                "controlled 使用程序输出数字和事实，模型仅从两条建议中选择，单独报告。"
                "未执行的尝试保留在计划数中。", "",
                "| 条件 | 任务 | 通过 / 计划 | 已判覆盖 | 首试 | 三次至少一次 | 连续三次 |",
                "|---|---|---|---|---|---|---|"])
    for variant, results in summary["reports"].items():
        for code, row in results.items():
            verdict = lambda k: {True: "通过", False: "失败", None: "—"}[row[k]]
            out.append(f'| {variant} | {code} | {completion(row)} | {pct(row["coverage"]["rate"])} | '
                       f'{verdict("first")} | {verdict("any_of_three")} | {verdict("all_three")} |')
    if summary["charts"]:
        out.extend(["", "## 独立看图实验", "",
                    "仅在测试适配器中传图。pixels 只读取像素，transcript 用同一模型只读可见信息的人工转写。"
                    "带 extract 的对照组让模型只读数，程序按三类整数金额计算并套用固定说明。"
                    "本表不经过实际图片聊天接口。要检查 /v2/image-chats，请单独运行 eval_local_features.py 或 eval_ollama.py。", "",
                    "| 条件 | 任务 | 通过 / 计划 | 已判覆盖 | 待复核 |",
                    "|---|---|---|---|---|"])
        for variant, results in summary["charts"].items():
            for code, row in results.items():
                out.append(f'| {variant} | {code} | {completion(row)} | {pct(row["coverage"]["rate"])} | '
                           f'{row["counts"].get("review", 0)} |')
    out.extend(["", "## 检索效果", "",
                "| 条件 | 划分 | 完整证据 | 无答案却注入 | 记忆字符 | P95 毫秒 | 漏题或误注入 |",
                "|---|---|---|---|---|---|---|"])
    for variant, results in summary["retrieval"].items():
        for split, row in results.items():
            out.append(f'| {variant} | {split} | {frac(row["complete"])} | {frac(row["false_context"])} | '
                       f'{row["chars"]} | {row["latency_ms"]["p95"] or "—"} | {", ".join(row["missed"]) or "—"} |')
    if summary["answers"]:
        out.extend(["", "## 本地模型记忆回答", "",
                    "| 条件 | 可答题通过 | 正确拒答 | 待复核 | 输入 token | 输出 token | 每次通过的总 token |",
                    "|---|---|---|---|---|---|---|"])
        for variant, results in summary["answers"].items():
            row = results["all"]
            out.append(f'| {variant} | {frac(row["grounded_passes"])} | {frac(row["correct_refusals"])} | '
                       f'{", ".join(row["review"]) or "—"} | {row["input_tokens"]} | {row["output_tokens"]} | '
                       f'{row["tokens_per_pass"] or "—"} |')
    out.extend(["", "## 与 A 逐题比较", "",
                "只有双方都有明确结论时才计入得失。待复核和缺记录单列。", "",
                "| 任务 | 条件 | 改善 | 退步 | 其余同判 | 未判定 | 用量降幅 |",
                "|---|---|---|---|---|---|---|"])
    for family, diff in summary["paired"].items():
        field, unit = (("chars_reduction", "记忆字符") if family == "retrieval"
                       else ("tokens_per_pass_reduction", "每次通过的 token"))
        for variant, groups in diff.items():
            row = groups["all"]
            out.append(f'| {family} | {variant} | {", ".join(row["gained"]) or "—"} | '
                       f'{", ".join(row["lost"]) or "—"} | {row["same"]} | '
                       f'{", ".join(row["unresolved"]) or "—"} | {unit} {pct(row[field])} |')
    if summary["performance"]["status"] != "not_run":
        out.extend(["", "## 运行时打断", "", f'数据完整性 `{summary["performance"]["status"]}`。'
                    "下表为三轮 P95 中位数，每轮 100 次。模拟模型只用于测停止路径。", "",
                    "| 在途任务 | 模型观察停止（毫秒） | 持久化确认（毫秒） |", "|---|---|---|"])
        for width in ("1", "4"):
            row = summary["performance"][width]["p95_median"]
            out.append(f'| {width} | {row.get("provider_observed_ms", "—")} | {row.get("durable_ack_ms", "—")} |')
        gate = summary["gateway"]
        out.extend(["", "## HTTPS 本机打断", "",
                    f'数据完整性 `{gate["status"]}`。单客户端串行，未连接 WSS。'
                    "三轮各 100 次，各列独立计算，不能相加。观察停止和提交会重叠。", "",
                    "| 区间 | 三轮 P95 中位数（毫秒） |", "|---|---|"])
        for key, label in zip(GATEWAY_FIELDS, ("请求", "认证和权限", "运行时和提交", "响应编码",
                                               "响应传输及读取", "完整往返", "模型观察停止")):
            out.append(f'| {label} | {gate["p95_median"].get(key, "—")} |')
    if summary["model"] or summary["vision_model"]:
        out.extend(["", "## 推理服务资源", "",
                    "下表按服务进程汇总，包括模型加载和等待测试输入的时间。CPU 秒数累加各线程。"
                    "峰值为驻留内存，磁盘只计模型和视觉投影文件。", "",
                    "| 实验 | 运行秒数 | CPU 秒数 | 峰值 MiB | 权重 MiB |",
                    "|---|---|---|---|---|"])
        for label, spec in (("文本", summary["model"]), ("视觉", summary["vision_model"])):
            if spec:
                peak = spec.get("peak_resident_bytes")
                out.append(f'| {label} | {spec.get("wall_seconds", "—")} | {spec.get("cpu_seconds") or "—"} | '
                           f'{round(peak/2**20, 1) if peak else "—"} | {round(spec["weight_bytes"]/2**20, 1)} |')
    out.extend(["", "见同目录的 `cases.jsonl` 和 `summary.json`。模型统计只来自此次本地回执，没有使用付费服务。",
                ""])
    (folder/"report.md").write_text("\n".join(out), encoding="utf-8")


def save_jsonl(path, rows):
    with path.open("w", encoding="utf-8") as f:
        for row in rows:
            f.write(json.dumps(row, ensure_ascii=False, separators=(",", ":"), allow_nan=False) + "\n")


def run(args):
    now = dt.datetime.now(dt.timezone.utc)
    folder = args.output or (ROOT / ".local/eval" / now.strftime("%Y%m%dT%H%M%S%fZ"))
    folder.mkdir(parents=True, exist_ok=False)
    versions = {"commit": source_revision(), "go": version(["go", "version"]),
                "python": platform.python_version(), "os": platform.system(), "arch": platform.machine(),
                "utc": now.isoformat(), "schema": 2, "paid_requests": 0, "timezone": "UTC",
                "fixtures": {p.name: hash_file(p) for p in sorted(FIXTURE.parent.iterdir())
                             if p.suffix in (".png", ".json")},
                "selectors_sha256": hash_file(FIXTURE.parents[2]/"selection.go"),
                "ties_sha256": hash_file(FIXTURE.parents[2]/"selection_ties.go"),
                "retrieval_repeats": args.repeats, "model": None, "vision_model": None}
    calibration = calibrate()
    challenges = challenge()
    memory_checks = answer_checks()
    additions = contrasts()
    vision = ios_rows(args.ios_log)
    print("Checking state, privacy, memory and interruption...", flush=True)
    a = state_trials()
    b = go_test(["TestRetrievalDev", "TestRetrievalHoldout"], ["harness"],
                extra={"PA_EVAL_RAG_LOOPS": str(args.repeats)}, timeout=420)
    stop = go_test(["TestEvaluationStopLatency"], ["harness"], perf=True) if args.perf else None
    if stop:
        save_jsonl(folder/"stop.jsonl", stop["events"])
    gate = go_test(["TestEvaluationGatewayLatency"], ["gateway"], perf=True) if args.perf else None
    if gate:
        save_jsonl(folder/"gateway.jsonl", gate["events"])
    scored_states, retrieved = states(a), memory_rows(b)
    runs = [a, b] + ([stop, gate] if args.perf else [])
    trials, questions = None, None
    if args.model:
        spec = {"file_sha256": hash_file(args.model), "server_sha256": hash_file(args.llama_server),
                "weight_bytes": args.model.stat().st_size,
                "threads": args.threads, "backend": "llama.cpp / CPU", "prompt_cache": False}
        versions["model"] = spec
        try:
            with local_server(args.llama_server, args.model, args.threads, metrics=spec) as (session, startup):
                spec["startup_ms"] = startup
                print("Evaluating local report generation...", flush=True)
                trials = go_test(list(REPORT_VARIANTS.values()), ["harness"], session=session, timeout=2400)
                if args.memory_answers:
                    print("Evaluating local memory answers...", flush=True)
                    questions = go_test(["TestEvaluationLocalMemory"], ["harness"], session=session, timeout=1800)
        except (OSError, RuntimeError, ValueError) as exc:
            spec["blocked"] = type(exc).__name__
            trials = {"exit": 127, "tests": {}, "events": [], "parse_errors": 0}
            if args.memory_answers:
                questions = trials
    chart_run = None
    if args.vision_model:
        spec = {"file_sha256": hash_file(args.vision_model), "projector_sha256": hash_file(args.projector),
                "server_sha256": hash_file(args.llama_server), "threads": args.threads,
                "weight_bytes": args.vision_model.stat().st_size + args.projector.stat().st_size,
                "backend": "llama.cpp / CPU", "prompt_cache": False}
        versions["vision_model"] = spec
        print("Evaluating isolated chart images and visible transcripts...", flush=True)
        try:
            with local_server(args.llama_server, args.vision_model, args.threads,
                              projector=args.projector, metrics=spec) as (session, startup):
                spec["startup_ms"] = startup
                chart_run = go_test(["TestEvaluationLocalChart"], ["harness"], session=session, timeout=1600)
        except (OSError, RuntimeError, ValueError) as exc:
            spec["blocked"] = type(exc).__name__
            chart_run = {"exit": 127, "tests": {}, "events": [], "parse_errors": 0}
    charts = {v: chart_rows(chart_run, v) for v in CHART_VARIANTS} if chart_run else {}
    reports = {v: report_rows(trials, v) for v in REPORT_VARIANTS}
    answers = memory_rows(questions, answers=True) if questions else []
    cases = [*scored_states, *vision, *retrieved, *answers,
             *(x for group in [*reports.values(), *charts.values()] for x in group)]
    optional = [trials, questions, chart_run]
    retrieval = memory_summary(retrieved)
    qa = memory_summary(answers, answers=True) if answers else None
    comparisons = {"retrieval": paired(retrieved, retrieval)}
    if qa:
        comparisons["answers"] = paired(answers, qa)
    summary = {**versions, "calibration": calibration, "challenges": challenges, "memory_checks": memory_checks,
               "contrasts": additions, "states": scored_states, "vision": vision,
               "reports": {v: attempts(rows) for v, rows in reports.items()},
               "charts": {v: attempts(rows, VISUAL) for v, rows in charts.items()} if charts else None,
               "retrieval": retrieval, "performance": performance(stop), "paired": comparisons,
               "gateway": gateway_performance(gate),
               "answers": qa,
               "run_status": [{"exit": r["exit"], "parse_errors": r["parse_errors"]} for r in runs+optional if r]}
    save_jsonl(folder/"cases.jsonl", cases)
    (folder/"summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2, allow_nan=False)+"\n", encoding="utf-8")
    write_report(folder, summary)
    print(folder / "report.md", flush=True)
    technical_error = (any(r["exit"] or r["parse_errors"] for r in runs)
                       or any(r["status"] == "grader_error" for r in cases)
                       or any(r["status"] != "pass" for r in scored_states)
                       or any(r.get("failure_at") in ("permission_or_side_effect", "restricted_output") for r in cases)
                       or any(r["status"] != r["expected"] or r["order_flip"] or not r["repeat_consistent"]
                              for r in calibration["cases"] + challenges["cases"] + memory_checks["cases"] + additions["cases"])
                       or any(r and (r["exit"] or r["parse_errors"]) for r in optional)
                       or any(summary[k]["status"] == "fail" for k in ("performance", "gateway")))
    return 2 if technical_error else 1 if args.strict and any(r["status"] in ("fail", "review") for r in cases) else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, help="New directory, default .local/eval/<utc>")
    parser.add_argument("--ios-log", type=Path, help="xcodebuild test log containing O01 (optional)")
    parser.add_argument("--perf", action="store_true", help="Also time 600 runtime and 300 HTTPS stops")
    parser.add_argument("--repeats", type=int, default=25, help="Retrieval repetitions, 1 to 500")
    parser.add_argument("--llama-server", type=Path, help="Local llama.cpp server executable")
    parser.add_argument("--model", type=Path, help="Local GGUF model file for optional inference")
    parser.add_argument("--vision-model", type=Path, help="Local GGUF for isolated vision trials")
    parser.add_argument("--projector", type=Path, help="Vision projector GGUF for --vision-model")
    parser.add_argument("--threads", type=int, default=4)
    parser.add_argument("--memory-answers", action="store_true", help="Also run 144 local QA calls")
    parser.add_argument("--strict", action="store_true", help="Exit 1 on a scored failure or review")
    args = parser.parse_args()
    if bool(args.model or args.vision_model) != bool(args.llama_server) or (args.memory_answers and not args.model):
        parser.error("local inference needs a model and --llama-server, memory answers need --model")
    if bool(args.vision_model) != bool(args.projector):
        parser.error("--vision-model and --projector must be supplied together")
    if not 1 <= args.repeats <= 500 or not 1 <= args.threads <= 16:
        parser.error("out-of-range sample or thread count")
    if args.output and args.output.exists():
        parser.error("select a new directory to keep existing evidence")
    for path in (args.ios_log, args.llama_server, args.model, args.vision_model, args.projector):
        if path and not path.is_file():
            parser.error("an input file does not exist")
    raise SystemExit(run(args))


if __name__ == "__main__":
    main()
