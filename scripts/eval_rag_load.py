"""Replay or run a four-device CPU retrieval endurance check with synthetic data only."""

import argparse
import json
import math
from pathlib import Path
import re

from eval_rag import finite, pinned_model
from eval_rag_scale import require, samples
from evalkit.runtime import go_test, source_revision
from verify_rag import canonical, invalid, unique

TEST = "TestRAGConcurrentLoad"
MODES = ["auto", "auto", "empty", "chosen", "auto", "chosen", "auto", "empty"]
ROUTES = dict(auto="indexed_reranked", empty="indexed_hybrid_empty", chosen="indexed_selected")


def valid(rounds, interval):
    return (type(rounds) is int and 8 <= rounds <= 3600 and rounds % 8 == 0
            and type(interval) is int and 0 <= interval <= 5000)


def integer(actual, expected):
    return type(actual) is int and actual == expected


def summarize(run, rounds, interval):
    require(valid(rounds, interval), "Invalid workload")
    require(integer(run["exit"], 0) and integer(run["parse_errors"], 0) and
            set(run["tests"]) == {TEST} and run["tests"][TEST]["status"] == "pass",
            "Failed or incomplete workload")
    start, *observations, end = run["events"]
    require(len(observations) == rounds and start["id"] == "setup" and end["id"] == "finish" and
            all(e["test"] == TEST for e in run["events"]) and start["revision"] == pinned_model() and
            all(integer(start[k], v) for k, v in dict(phones=4, passages=128, rounds=rounds,
                                                      interval=interval).items()), "Unmatched run")
    totals = dict(calls=rounds*4, records=rounds*4, guards=rounds*3, pairs=rounds*2, texts=512+rounds*4+rounds//8)
    require(end["integrity"] == "ok" and all(integer(end[k], v) for k, v in totals.items()),
            "Unexpected cost, guard, record count or integrity error")
    memory = ["go_heap", "goroutines", "sqlite"]
    require(all(type(item[key]) is int and item[key] > 0 for key in memory for item in (start, end))
            and end["sqlite"] >= start["sqlite"], "Invalid memory samples")
    clocks = {key: [] for key in (*ROUTES, "preview", "chosen_with_preview")}
    elapsed = 0
    for n, row in enumerate(observations):
        mode = MODES[n % 8]
        expected_owner = n//8 % 4 if n % 8 == 6 else -1
        require(row["id"] == "round" and integer(row["n"], n) and integer(row["edited"], expected_owner)
                and finite(row["elapsed"]) and row["elapsed"] > elapsed and row["elapsed"] + .01 >= n * interval
                and len(row["turns"]) == 4, "Missing, reordered or incomplete round")
        elapsed = row["elapsed"]
        for phone, turn in enumerate(row["turns"]):
            require(integer(turn["phone"], phone) and turn["mode"] == mode and turn["route"] == ROUTES[mode]
                    and turn["replayed"] is True, "Cross-device, fallback or duplicate request")
            ms, preview = turn["ms"], turn["preview"]
            require(finite(ms) and 0 < ms <= elapsed and finite(preview) and
                    (0 < preview <= elapsed - ms + .001 if mode == "chosen" else preview == 0),
                    "Missing or unexpected timing")
            clocks[mode].append(ms)
            if mode == "chosen":
                clocks["preview"].append(preview)
                clocks["chosen_with_preview"].append(ms + preview)
    return dict(rounds=rounds, interval=interval, duration_ms=round(elapsed, 3), **totals,
                edits=rounds//8, replays=rounds*4, timings={k: samples(v) for k, v in clocks.items()},
                resources={key: [start[key], end[key]] for key in memory},
                model=start["revision"], integrity=end["integrity"])


def replay(folder):
    def load(file):
        path = folder/file
        require(not path.is_symlink() and 0 < path.stat().st_size < 5 << 20, "invalid receipt")
        return json.loads(path.read_bytes(), object_pairs_hook=unique, parse_constant=invalid)
    report = load("summary.json")
    log = load("receipts.json")
    require(re.fullmatch(r"[a-f0-9]{40}", log["revision"]), "missing revision")
    result = summarize(log["run"], report["rounds"], report["interval"])
    result["revision"] = log["revision"]
    require(canonical(report) == canonical(result), "summary differs from the recorded workload")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--rag-dir", type=Path)
    source.add_argument("--replay", type=Path)
    parser.add_argument("--rounds", type=int, default=16, help="8 to 3600 rounds, in multiples of 8")
    parser.add_argument("--interval-ms", type=int, default=0, help="target spacing between round starts")
    parser.add_argument("--output", type=Path, help="new folder required for a live check")
    args = parser.parse_args()
    if args.replay:
        if args.output:
            parser.error("replay is read-only")
        return replay(args.replay)
    if not valid(args.rounds, args.interval_ms) or not args.output or args.output.exists():
        parser.error("select a supported workload and new output folder")
    session = dict(PA_RAG_DIR=str(args.rag_dir.resolve(strict=True)), PA_RAG_MODE="local",
                   PA_RAG_ROUNDS=str(args.rounds), PA_RAG_INTERVAL=str(args.interval_ms))
    revision = source_revision()
    timeout = 180 + math.ceil(max(1200, args.interval_ms) * args.rounds / 1000)
    run = go_test([TEST], ["providers"], session=session, timeout=timeout)
    result = summarize(run, args.rounds, args.interval_ms)
    result["revision"] = revision
    args.output.mkdir(parents=True)
    (args.output/"receipts.json").write_text(canonical(dict(revision=revision, run=run))+"\n", encoding="utf-8")
    (args.output/"summary.json").write_text(json.dumps(result, indent=2)+"\n", encoding="utf-8")
    return replay(args.output)


if __name__ == "__main__":
    print(json.dumps(main(), indent=2))
