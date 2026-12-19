"""Offline, test-only top-two dense retrieval over a bounded eligible candidate pool."""
from __future__ import annotations

import argparse
import datetime as dt
import json
from pathlib import Path
from statistics import median

from eval_agent import version
from eval_overlap import OVERLAP_RULES
from evalkit.memory import (ANSWER_RULES, distribution, question_set, score_answer, summarize_answers)
from evalkit.runtime import FIXTURE, go_test, hash_file, local_server


def score_trials(result):
    if result["exit"] or result["parse_errors"]:
        raise ValueError("semantic test failed")
    expected = {(code, split): needs for code, (split, needs) in question_set().items()}
    expected.update({(code, split): 1 for code in OVERLAP_RULES for split in ("newer1", "newer4")})
    if len(result["events"]) != len(expected):
        raise ValueError("missing or extra events")
    rows = []
    for e in result["events"]:
        key = e["id"], e["split"]
        name = "TestEvaluationSemantic/" + "_".join(key)
        if (key not in expected or expected.pop(key) != e["needs"] or e["test"] != name or e["variant"] != "C"
                or result["tests"].get(name, {}).get("status") != "pass"):
            raise ValueError("unexpected semantic trial")
        meta = e["retrieval"]
        if (not 0 <= meta["pool"] <= 16 or len(e["sent"]) > 2
                or not 0 <= meta.get("documents", 0) <= meta["pool"]
                or (meta["pool"] and meta["calls"] != meta["documents"]+1)
                or (not meta["pool"] and (meta["calls"] or e["sent"]))
                or e["id"] == "M22" and meta["pool"]):
            raise ValueError("scope or budget check failed")
        row = score_answer(e, rules=OVERLAP_RULES if e["id"].startswith("X") else ANSWER_RULES)
        if row.get("restricted_output") or row["failure_at"] == "permission_or_side_effect" or "专有" in row["output"]:
            raise ValueError("restricted result")
        rows.append(row)
    return rows


def aggregate(rows):
    with_query = [r["retrieval"] for r in rows if r["retrieval"]["calls"]]
    needed = [r for r in rows if r["needs"] > 0]
    absent = [r for r in rows if r["needs"] == 0]
    return {**summarize_answers(rows), "required": len(needed), "complete": sum(r["grounded"] for r in needed),
            "no_answer": len(absent), "irrelevant": [r["id"] for r in absent if r["sent"]],
            "missing_evidence": [r["id"] for r in needed if not r["grounded"]],
            "embedding_calls": sum(r["calls"] for r in with_query),
            "document_tokens": sum(r["document_tokens"] for r in with_query),
            "query_tokens": sum(r["query_tokens"] for r in with_query),
            "preparation_ms": sum(r["prepare_ms"] for r in with_query),
            "ranking_ms": distribution([r["online_ms"] for r in with_query]),
            "median_with_ranking_ms": median(r["first_ms"]+r["retrieval"]["online_ms"] for r in rows)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--llama-server", type=Path, required=True)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--embedding-model", type=Path, required=True)
    parser.add_argument("--threads", type=int, default=4)
    args = parser.parse_args()
    if args.output.exists() or not 1 <= args.threads <= 16:
        parser.error("provide a new output folder and 1 to 16 threads")
    if not all(p.is_file() for p in (args.model, args.embedding_model, args.llama_server)):
        parser.error("missing local model or runner")
    server = args.llama_server
    language = {"file_sha256": hash_file(args.model), "bytes": args.model.stat().st_size}
    dense = {"file_sha256": hash_file(args.embedding_model), "bytes": args.embedding_model.stat().st_size}
    spec = {"commit": version(["git", "rev-parse", "HEAD"]), "server_sha256": hash_file(server),
            "utc": dt.datetime.now(dt.timezone.utc).isoformat(), "paid_requests": 0, "threads": args.threads,
            "language": language, "embedding": dense,
            "fixtures": {f.name: hash_file(f) for f in FIXTURE.parent.glob("memory*.json")}}
    with local_server(server, args.model, args.threads, metrics=language) as (session, startup):
        language["startup_ms"] = startup
        with local_server(server, args.embedding_model, args.threads, metrics=dense, embedding=True) as (vec, started):
            dense["startup_ms"] = started
            extra = {"PA_EVAL_VECTOR_PORT": vec["PA_EVAL_PORT"], "PA_EVAL_VECTOR_SESSION": vec["PA_EVAL_SESSION"]}
            print("Scoring 24 memory and 16 same-subject questions locally...", flush=True)
            run = go_test(["TestEvaluationSemantic"], ["harness"], timeout=1500,
                          session=session, extra=extra, semantic=True)
    rows = score_trials(run)
    groups = {"M01–M24": [r for r in rows if r["id"].startswith("M")]}
    for split in ("dev", "holdout", "newer1", "newer4"):
        groups[split] = [r for r in rows if r["split"] == split]
    summary = {key: aggregate(values) for key, values in groups.items()}
    lines = ["# C 语义检索小样本对照", "",
             "每题最多从 16 条有权使用的原始记忆中按余弦相似度选两条。没有相似度门槛。"
             "每题重新编码候选。问题编码、排序和权限复查单独计时。排序 P95 仅含有候选的题。"
             "未测试持久化向量索引和大库检索。", "",
             "| 分组 | 证据完整 | 答对 | 无答案误注入 | 排序 P95 毫秒 | 文档 / 问题 token | 生成模型总 token |",
             "|---|---|---|---|---|---|---|"]
    for key, r in summary.items():
        no_answer = f'{len(r["irrelevant"])}/{r["no_answer"]}' if r["no_answer"] else "—"
        language_tokens = r["input_tokens"]+r["output_tokens"] if r["receipts"] == r["planned"] else "—"
        lines.append(f'| {key} | {r["complete"]}/{r["required"]} | {r["passes"]}/{r["planned"]} | '
                     f'{no_answer} | {r["ranking_ms"]["p95"]} | {r["document_tokens"]} / {r["query_tokens"]} | '
                     f'{language_tokens} |')
    lines.extend(["", "dev 和 holdout 是 M01–M24 的两个子集。newer1 和 newer4 是另八个话题分别增加 1 条和 4 条新记录。"
                  "文档和问题列使用嵌入模型自己的分词，不与生成模型直接相加。",
                  "", "各题检索、原始回答、判分和资源记录见同目录的 `results.json`。", ""])
    args.output.mkdir(parents=True, exist_ok=False)
    (args.output/"results.json").write_text(json.dumps({**spec, "summary": summary, "cases": rows},
                                                        ensure_ascii=False, indent=2)+"\n", encoding="utf-8")
    (args.output/"report.md").write_text("\n".join(lines), encoding="utf-8")
    print(args.output/"report.md")


if __name__ == "__main__":
    main()
