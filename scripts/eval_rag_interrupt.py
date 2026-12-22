"""Run or replay matched hard-stop and in-process cancellation trials with the CPU models."""

import argparse
import hashlib
import json
from pathlib import Path
import re

from eval_rag import finite, pinned_model
from eval_rag_scale import require, samples
from evalkit.runtime import go_test, source_revision
from verify_rag import canonical, invalid, unique

TEST = "TestInstalledCancellationAndRecovery"
CLOCKS = ("dispatch_ms", "release_ms", "resume_ms")
FIELDS = {"id", "n", "work", "replaced", "calls", "equal", "revision", *CLOCKS}


def valid(rounds):
    return type(rounds) is int and 1 <= rounds <= 16


def measured(run, rounds):
    """Only successful, complete live tests can be exported."""
    require(type(run["exit"]) is int and run["exit"] == 0 and type(run["parse_errors"]) is int
            and run["parse_errors"] == 0 and set(run["tests"]) == {TEST}
            and run["tests"][TEST]["status"] == "pass", "Incomplete Go test")
    require(all(row["test"] == TEST for row in run["events"]), "Mismatched Go test")
    rows = [{k: v for k, v in row.items() if k != "test"} for row in run["events"]]
    require(valid(rounds) and len(rows) == 6 * rounds, "Partial result")
    return rows


def summarize(rows, rounds, revision):
    require(valid(rounds) and type(rows) is list and len(rows) == rounds*6, "Incomplete control groups")
    require(isinstance(revision, str) and re.fullmatch("[a-f0-9]{40}(?:[a-f0-9]{24})?", revision),
            "Provide the full source revision that produced the events")
    model = pinned_model()
    groups = {k: [] for k in ("restart_rerank", "warm_rerank", "warm_embed", "warm_all")}
    for i, row in enumerate(rows):
        kind = "embed" if i % 6 in (2, 4) else "rerank"
        hard = i % 6 == 0
        require(type(row) is dict and set(row) == FIELDS and row["id"] == "interruption"
                and type(row["n"]) is int and row["n"] == i and row["work"] == kind
                and row["replaced"] is hard and row["revision"] == model, "Wrong model, order or control")
        require(row["equal"] is True and type(row["calls"]) is int and row["calls"] == 2,
                "Stale results or unexpected calls")
        require(all(finite(row[key]) for key in CLOCKS) and row["dispatch_ms"] > 0
                and 0 <= row["release_ms"] <= 750 and row["resume_ms"] > 0, "Bad measurement or slow stop")
        if hard:
            groups["restart_rerank"].append(row)
        else:
            groups["warm_" + kind].append(row)
            groups["warm_all"].append(row)
    profiles = {name: {k: samples([row[k] for row in group]) for k in CLOCKS}
                for name, group in groups.items()}
    return dict(revision=revision, model=model, rounds=rounds, cancelled=len(rows), matched_followups=len(rows),
                digest=hashlib.sha256(canonical(rows).encode()).hexdigest(), profiles=profiles)


def load(path):
    require(not path.is_symlink() and 0 < path.stat().st_size <= 128*1024, "Invalid receipt")
    return json.loads(path.read_bytes(), object_pairs_hook=unique, parse_constant=invalid)


def replay(folder):
    rows = load(folder/"events.json")
    report = load(folder/"summary.json")
    computed = summarize(rows, report["rounds"], report["revision"])
    require(canonical(report) == canonical(computed), "Report does not match raw events")
    return computed


def save(folder, rows, rounds, revision):
    report = summarize(rows, rounds, revision)
    folder.mkdir(parents=True)
    (folder/"events.json").write_text(json.dumps(rows, indent=2, allow_nan=False)+"\n", encoding="utf-8")
    (folder/"summary.json").write_text(json.dumps(report, indent=2, allow_nan=False)+"\n", encoding="utf-8")
    return replay(folder)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--rag-dir", type=Path)
    source.add_argument("--events", type=Path, help="PA_EVAL event array from the same cross-compiled test")
    source.add_argument("--replay", type=Path)
    parser.add_argument("--revision", help="full commit of an imported cross-compiled test")
    parser.add_argument("--rounds", type=int, help="1 to 16 groups of six trials, default 10")
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.replay:
        if args.output or args.revision or args.rounds is not None:
            parser.error("replay is read-only and uses the archived parameters")
        return replay(args.replay)
    rounds = 10 if args.rounds is None else args.rounds
    if not valid(rounds) or not args.output or args.output.exists():
        parser.error("select 1 to 16 rounds and a new output folder")
    if args.events:
        return save(args.output, load(args.events), rounds, args.revision)
    if args.revision:
        parser.error("a live run always uses the current source revision")
    session = dict(PA_RAG_DIR=str(args.rag_dir.resolve(strict=True)), PA_RAG_CANCEL_ROUNDS=str(rounds))
    revision = source_revision()
    run = go_test([TEST], ["localrag"], session=session, timeout=300)
    return save(args.output, measured(run, rounds), rounds, revision)


if __name__ == "__main__":
    print(json.dumps(main(), indent=2))
