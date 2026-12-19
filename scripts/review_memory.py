#!/usr/bin/env python3
"""Compare paired local retrieval trials. Supply --round once per repetition,
with exactly one eval_ollama.py or eval_local_features.py report per cohort.
This command does not query a model or contact a service.
"""
import argparse
import json
from pathlib import Path

from evalkit.paired_memory import assessment, compare, load_file, page


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--round", dest="rounds", nargs="+", action="append", required=True, type=Path)
    p.add_argument(
        "--decisions", type=Path, help="Evaluate a judgment file exported by this exact report"
    )
    p.add_argument(
        "--output", type=Path, required=True, help="New directory for index.html and summary.json"
    )
    args = p.parse_args()
    if args.output.exists():
        p.error("Choose an unused output directory")
    try:
        report = compare(args.rounds)
        summary = {k: v for k, v in report.items() if k not in ("items", "tasks")}
        summary["questions"] = len(report["tasks"])
        if args.decisions:
            ratings, digest = load_file(args.decisions)
            summary["assessment"] = assessment(report, ratings)
            summary["decisions_sha256"] = digest
        html = page(report)
        raw = json.dumps(summary, ensure_ascii=False, indent=2, allow_nan=False)
    except (
        TypeError,
        KeyError,
        IndexError,
        ValueError,
        OSError,
        OverflowError,
        RecursionError,
        AttributeError,
    ) as exc:
        p.error(
            "Invalid or incomplete inputs. Check cohort, version, receipts, judgments and repetitions. "
            + type(exc).__name__
        )
    args.output.mkdir(parents=True, exist_ok=False)
    (args.output / "index.html").write_text(html, encoding="utf8")
    (args.output / "summary.json").write_text(raw + "\n", encoding="utf8")
    print("unique questions", summary["questions"], "rounds", len(report["rounds"]))
    for i, row in enumerate(report["rounds"], 1):
        print(
            i,
            "strict pass counts",
            row["default"]["strict"]["n"],
            row["hybrid"]["strict"]["n"],
            "batches",
            row["embedding_calls"],
        )
    if "assessment" in summary:
        print("judged comparisons before reveal", summary["assessment"]["before"]["overall"]["compared"])


if __name__ == "__main__":
    main()
