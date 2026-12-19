"""Compare offline dense retrieval (C), conditional ranking (D) and older facts (B3/D/E)."""
from __future__ import annotations

import argparse
import datetime as dt
import json
import math
from pathlib import Path
from statistics import median

from eval_overlap import OVERLAP_RULES
from evalkit.memory import (ANSWER_RULES, distribution, question_set, score_answer, summarize_answers)
from evalkit.runtime import FIXTURE, go_test, hash_file, local_server, source_revision


TESTS = {"C": "TestEvaluationSemantic", "D": "TestEvaluationRouted"}
ARCHIVE = ("B3", "D", "E")


def counter(record, key, low=0, high=None):
    value = record[key]
    if type(value) is not int or value < low or (high is not None and value > high):
        raise ValueError(f"invalid {key}")
    return value


def elapsed(record, key):
    value = record[key]
    if type(value) not in (float, int) or not math.isfinite(value) or value < 0:
        raise ValueError(f"invalid {key}")
    return value


def check_usage(e):
    meta, sent = e["retrieval"], e["sent"]
    counter(e, "input_tokens", 1)
    counter(e, "output_tokens", 1, 96)
    counter(e, "calls", 1, 1)
    if elapsed(e, "first_ms") > elapsed(e, "elapsed_ms"):
        raise ValueError("first event after completion")
    n = len(sent)
    if e["variant"] == "B3":
        if meta is not None or n > 4:
            raise ValueError("unexpected B3 trial")
        return
    route = meta["route"]
    m = counter(meta, "pool", 0, 16)
    docs = counter(meta, "documents", int(m > 0), m)
    calls = counter(meta, "calls", 0, 17)
    doc_tokens = counter(meta, "document_tokens", docs)
    query_tokens = counter(meta, "query_tokens", int(m > 0))
    online = elapsed(meta, "online_ms")
    preparation = elapsed(meta, "prepare_ms")
    if (m != len(meta["eligible"] or []) or calls != docs + int(m > 0)
            or (not m and (doc_tokens or query_tokens or preparation))):
        raise ValueError("inconsistent embedding receipt")
    if e["id"] == "M22":
        if route != "bypass" or online or m or n or "lexical_count" in meta:
            raise ValueError("temporary context used")
        return
    if e["variant"] in ("D", "E"):
        count = counter(meta, "lexical_count", 0, 4)
        should_encode = count == 4
        if should_encode and e["variant"] == "E":
            found = counter(meta, "matching_count", 0, 16)
            if type(meta["covers_lexical"]) is not bool:
                raise ValueError("missing coverage check")
            should_encode = meta["covers_lexical"] and found > count
            if should_encode and m != found:
                raise ValueError("expanded pool mismatch")
        if elapsed(meta, "lexical_ms") > online or should_encode != (route == "dense"):
            raise ValueError("inconsistent gate")
        if route == "lexical" and not m and n == count:
            return
    scores = meta.get("scores", [])
    if (route != "dense" or n > min(docs, 2) or n != len(scores)
            or (m > 0 and not n) or any(not -1 <= s <= 1 for s in scores)
            or scores != sorted(scores, reverse=True)):
        raise ValueError("unexpected dense selection")


def score_trials(result, variant="C"):
    if result["exit"] or result["parse_errors"]:
        raise ValueError("semantic test failed")
    if any(result["tests"].get(e["test"], {}).get("status") != "pass" for e in result["events"]):
        raise ValueError("incomplete semantic trial")
    return validate_events(result["events"], variant)


def validate_events(events, variant):
    expected = {(code, split): needs for code, (split, needs) in question_set().items()}
    expected.update({(code, split): 1 for code in OVERLAP_RULES for split in ("newer1", "newer4")})
    if len(events) != len(expected):
        raise ValueError("missing or extra events")
    rows = []
    for e in events:
        key = e["id"], e["split"]
        name = TESTS[variant] + "/" + "_".join(key)
        if key not in expected or expected.pop(key) != e["needs"] or e["test"] != name or e["variant"] != variant:
            raise ValueError("unexpected semantic trial")
        check_usage(e)
        row = score_answer(e, rules=OVERLAP_RULES if e["id"].startswith("X") else ANSWER_RULES)
        if row.get("restricted_output") or row["failure_at"] == "permission_or_side_effect" or "专有" in row["output"]:
            raise ValueError("restricted result")
        rows.append(row)
    return rows


def archive_results(run):
    """Stress the 16-record recency boundary without changing the main matrix."""
    if run["exit"] or run["parse_errors"]:
        raise ValueError("archive test failed")
    expected = {(k, v, f"related{n}") for k in OVERLAP_RULES for v in ARCHIVE for n in (3, 4)}
    rows = []
    for event in run["events"]:
        key = event["id"], event["variant"], event["split"]
        name = "TestEvaluationArchive/" + "_".join(key)
        if (key not in expected or name != event["test"] or event["needs"] != 1
                or event["attempt"] != 1 or event["seed"] != 601 or event["temperature"] != .2
                or run["tests"].get(name, {}).get("status") != "pass"):
            raise ValueError("unknown or failed archive trial")
        expected.remove(key)
        check_usage(event)
        row = score_answer(event, rules=OVERLAP_RULES)
        if row.get("restricted_output") or row["failure_at"] == "permission_or_side_effect" or "专有" in row["output"]:
            raise ValueError("scope check failed")
        rows.append(row)
    if expected:
        raise ValueError("missing archive trial")

    groups = {}
    lines = ["# 旧事实落出最近 16 条时还能否答对", "",
             "先保存答案，再加入同一对象的 3 或 4 个其他事实，然后加入 13 个无关记录。每组为 8 个合成话题，各答一次。"
             "B3 保留并列片段。D 在 B3 满 4 条时改用最近的 16 条。E 尝试按查询词项扩展，超过 512 条索引命中就回退。"
             "扩展后只有覆盖原片段且候选数增加时才编码。两种语义方法都取前两条。", "",
             "| 同主题新增 | 方法 | 证据完整 | 答对 | 向量调用 | 文档 / 问题 token | 生成模型总 token | 含准备的首段中位数（毫秒） |",
             "|---|---|---|---|---|---|---|---|"]
    for n in (3, 4):
        for v in ARCHIVE:
            group = [r for r in rows if r["variant"] == v and r["split"] == f"related{n}"]
            if v == "B3":
                values = {**summarize_answers(group), "complete": sum(r["grounded"] for r in group),
                          "embedding_calls": 0, "document_tokens": 0, "query_tokens": 0,
                          "median_cold_first_ms": median(r["first_ms"] for r in group)}
            else:
                values = aggregate(group)
            groups[f"related{n}_{v}"] = values
            lines.append(f'| {n} | {v} | {values["complete"]}/8 | {values["passes"]}/8 | {values["embedding_calls"]} | '
                         f'{values["document_tokens"]} / {values["query_tokens"]} | '
                         f'{values["input_tokens"]+values["output_tokens"]} | {values["median_cold_first_ms"]:.1f} |')
    lines.extend(["", "耗时包含实际生成调用前的候选准备和排序。D、E 的评测路径还会执行原运行时的查询。"
                  "模型服务已启动，无手机网络与播放。各题记录见 results.json。", ""])
    return rows, groups, lines


def aggregate(rows):
    with_query = [r["retrieval"] for r in rows if r["retrieval"]["calls"]]
    needed = [r for r in rows if r["needs"] > 0]
    absent = [r for r in rows if r["needs"] == 0]
    return {**summarize_answers(rows), "required": len(needed), "complete": sum(r["grounded"] for r in needed),
            "no_answer": len(absent), "irrelevant": [r["id"] for r in absent if r["sent"]],
            "missing_evidence": [r["id"] for r in needed if not r["grounded"]],
            "encoded_questions": len(with_query),
            "embedding_calls": sum(r["calls"] for r in with_query),
            "document_tokens": sum(r["document_tokens"] for r in with_query),
            "query_tokens": sum(r["query_tokens"] for r in with_query),
            "preparation_ms": sum(r["prepare_ms"] for r in with_query),
            "ranking_ms": distribution([r["online_ms"] for r in with_query]),
            "all_online_ms": distribution([r["retrieval"]["online_ms"] for r in rows]),
            "all_cold_ms": distribution([r["retrieval"]["online_ms"]+r["retrieval"]["prepare_ms"] for r in rows]),
            "median_cold_first_ms": median(r["first_ms"]+r["retrieval"]["online_ms"]+r["retrieval"]["prepare_ms"] for r in rows),
            "median_with_ranking_ms": median(r["first_ms"]+r["retrieval"]["online_ms"] for r in rows)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--llama-server", type=Path, required=True)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--embedding-model", type=Path, required=True)
    parser.add_argument("--threads", type=int, default=4)
    option = parser.add_mutually_exclusive_group()
    option.add_argument("--on-crowding", action="store_true",
                        help="Use dense ranking only if B3 has four snippets to send")
    option.add_argument("--older-facts", action="store_true",
                        help="Compare B3, D and bounded lexical expansion on 48 old-fact trials")
    args = parser.parse_args()
    variant = "archive" if args.older_facts else "D" if args.on_crowding else "C"
    if args.output.exists() or not 1 <= args.threads <= 16:
        parser.error("provide a new output folder and 1 to 16 threads")
    if not all(p.is_file() for p in (args.model, args.embedding_model, args.llama_server)):
        parser.error("missing local model or runner")
    server = args.llama_server
    language = {"file_sha256": hash_file(args.model), "bytes": args.model.stat().st_size}
    dense = {"file_sha256": hash_file(args.embedding_model), "bytes": args.embedding_model.stat().st_size}
    spec = {"commit": source_revision(), "server_sha256": hash_file(server),
            "utc": dt.datetime.now(dt.timezone.utc).isoformat(), "paid_requests": 0, "threads": args.threads,
            "language": language, "embedding": dense, "variant": variant,
            "fixtures": {f.name: hash_file(f) for f in FIXTURE.parent.glob("memory*.json")}}
    if args.older_facts:
        spec["fixtures"] = {name: hash_file(FIXTURE.parents[2]/name) for name in (
            "retention_evaluation_test.go", "local_memory_test.go", "overlap_test.go",
            "semantic_evaluation_test.go", "retrieval_evaluation_test.go")}
    with local_server(server, args.model, args.threads, metrics=language) as (session, startup):
        language["startup_ms"] = startup
        with local_server(server, args.embedding_model, args.threads, metrics=dense, embedding=True) as (vec, started):
            dense["startup_ms"] = started
            extra = {"PA_EVAL_VECTOR_PORT": vec["PA_EVAL_PORT"], "PA_EVAL_VECTOR_SESSION": vec["PA_EVAL_SESSION"]}
            print("Scoring old facts..." if args.older_facts else "Scoring 24 memory and 16 same-subject questions locally...", flush=True)
            name = "TestEvaluationArchive" if args.older_facts else TESTS[variant]
            run = go_test([name], ["harness"], timeout=1500,
                          session=session, extra=extra, semantic=True)
    if args.older_facts:
        rows, summary, lines = archive_results(run)
        return save(args.output, spec, rows, summary, lines)
    rows = score_trials(run, variant)
    groups = {"M01–M24": [r for r in rows if r["id"].startswith("M")]}
    for split in ("dev", "holdout", "newer1", "newer4"):
        groups[split] = [r for r in rows if r["split"] == split]
    summary = {key: aggregate(values) for key, values in groups.items()}
    policy = ("仅当 B3 会发出 4 条证据时才改走语义检索，计时包含 B3。"
              if args.on_crowding else "所有非临时问题走语义检索。")
    lines = [f"# {variant} 语义检索小样本对照", "", policy +
             "语义检索最多从 16 条有权使用的原始记忆中按余弦相似度选两条。没有相似度门槛。"
             "每题重新编码候选。问题编码、排序和权限复查单独计时。全部问题的检索 P95 同时列出不含和包含候选准备的值。"
             "未测试持久化向量索引和大库检索。", "",
             "| 分组 | 证据完整 | 答对 | 无答案误注入 | 编码题数 | 检索 P95 毫秒（不含 / 含准备） | 文档 / 问题 token | 生成模型总 token |",
             "|---|---|---|---|---|---|---|---|"]
    for key, r in summary.items():
        no_answer = f'{len(r["irrelevant"])}/{r["no_answer"]}' if r["no_answer"] else "—"
        language_tokens = r["input_tokens"]+r["output_tokens"] if r["receipts"] == r["planned"] else "—"
        lines.append(f'| {key} | {r["complete"]}/{r["required"]} | {r["passes"]}/{r["planned"]} | '
                     f'{no_answer} | {r["encoded_questions"]} | {r["all_online_ms"]["p95"]} / {r["all_cold_ms"]["p95"]} | '
                     f'{r["document_tokens"]} / {r["query_tokens"]} | '
                     f'{language_tokens} |')
    lines.extend(["", "dev 和 holdout 是 M01–M24 的两个子集。newer1 和 newer4 是另八个话题分别增加 1 条和 4 条新记录。"
                  "文档和问题列使用嵌入模型自己的分词，不与生成模型直接相加。",
                  "", "各题检索、原始回答、判分和资源记录见同目录的 `results.json`。", ""])
    save(args.output, spec, rows, summary, lines)


def save(output, spec, rows, summary, lines):
    output.mkdir(parents=True, exist_ok=False)
    (output/"results.json").write_text(json.dumps({**spec, "summary": summary, "cases": rows},
                                                        ensure_ascii=False, indent=2)+"\n", encoding="utf-8")
    (output/"report.md").write_text("\n".join(lines), encoding="utf-8")
    print(output/"report.md")


if __name__ == "__main__":
    main()
