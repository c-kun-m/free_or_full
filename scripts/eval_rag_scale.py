"""Profile the real local index and read-only previews with deterministic distractors."""

import argparse
import hashlib
import json
import math
from pathlib import Path

from eval_rag import finite, metric_refs, metrics, percentile, positions, references
from evalkit.runtime import ROOT, go_test, source_revision

TEST = "TestRAGScale"
SIZES = ("84-0", "1407-24", "4096-24", "4096-224")


def pinned_model():
    spec = json.loads((ROOT / "backend/internal/localrag/manifest.json").read_bytes())
    return hashlib.sha256(json.dumps(spec, separators=(",", ":")).encode()).hexdigest()


def require(ok, error):
    if not ok:
        raise ValueError(error)


def timings(record, keys):
    return all(finite(record[k]) and record[k] >= 0 for k in keys)


def samples(values):
    return dict(n=len(values), p50=percentile(values, .5), p95=percentile(values, .95), maximum=round(max(values), 3))


def verify_build(row, edit, count):
    require(all(type(row[k]) is int for k in ("documents", "bytes", "db_delta", "batches")) and
            row["documents"] == count and row["bytes"] == 2048 * count and row["db_delta"] > 0 and
            row["batches"] == math.ceil(count/16) and type(edit["changed"]) is int and edit["changed"] == 1,
            "Wrong index size, incomplete build or excessive re-embedding")
    times = row["times"]
    require(timings(row, ("build_ms", "refresh_ms")) and timings(edit, ("clear_ms", "update_ms")) and
            len(times) == math.ceil(count/64) and all(finite(t) and t >= 0 for t in times) and
            sum(times) <= row["build_ms"] + .01, "Wrong build times or work units")
    return dict(payload=row["bytes"], sqlite_growth=row["db_delta"], build=samples(times),
                build_ms=round(row["build_ms"], 3), refresh_ms=round(row["refresh_ms"], 3),
                update_ms=round(edit["update_ms"], 3), clear_ms=round(edit["clear_ms"], 3))


def check_question(row, case, count, width):
    chosen, preview = row["refs"], row["preview"]
    positions(chosen, range(count), 4)
    positions(preview["refs"], range(count), 4)
    require(timings(row, ("ms", "query_ms", "pair_ms")) and timings(preview, ("ms", "vector_ms")) and
            row["ms"] + .001 >= row["query_ms"] + row["pair_ms"] and preview["ms"] + .001 >= preview["vector_ms"],
            "Wrong lookup times")
    route = "indexed_reranked" if row["pairs"] else "indexed_hybrid"
    require(all(type(row[k]) is int for k in ("queries", "pairs", "pair_count", "calls", "checks", "chars")) and
            row["queries"] == row["calls"] == 1 and row["pairs"] == int(bool(row["pair_count"])) and
            0 <= row["pair_count"] <= 8 and row["checks"] == int(bool(chosen)) and
            (row["pairs"] or not chosen and not row["pair_ms"]) and
            row["route"] == route + ("" if chosen else "_empty") and
            row["chars"] == sum(len(case.notes[i]) if i < len(case.notes) else width for i in chosen),
            "Unexpected model, permission or route")


def summarize(run):
    cases = references("fresh")
    require(type(run["exit"]) is int and type(run["parse_errors"]) is int and
            run["exit"] == run["parse_errors"] == 0 and
            set(run["tests"]) == {TEST} | {TEST + "/" + name for name in SIZES} and
            all(t["status"] == "pass" for t in run["tests"].values()), "Missing, extra or failed scale test")
    setup = None
    groups = {k: {} for k in SIZES}
    for event in run["events"]:
        key = event["id"]
        if key == "setup":
            require(setup is None and event["test"] == TEST and event["revision"] == pinned_model() and
                    timings(event, ("load_ms",)), "Unpinned or ambiguous model")
            setup = event
            continue
        size = event["name"]
        require(size in SIZES and key not in groups[size] and event["test"] == TEST + "/" + size,
                "Wrong profile, duplicate receipt or incorrect test")
        groups[size][key] = event
    require(setup is not None, "Missing setup")
    totals = {}
    for size, rows in groups.items():
        require(set(rows) == set(cases) | {"build", "edit"}, "Wrong cases for size")
        count, width = map(int, size.split("-"))
        index = verify_build(rows.pop("build"), rows.pop("edit"), count)
        for name, row in rows.items():
            check_question(row, cases[name], count, width)
        totals[size] = dict(index=index)
        for method in ("chat", "preview"):
            subset = {key: value if method == "chat" else value["preview"] for key, value in rows.items()}
            scores = [metric_refs(item["refs"], cases[key]) for key, item in subset.items()]
            totals[size][method] = dict(**metrics(scores), **samples([item["ms"] for item in subset.values()]))
        totals[size]["paired"] = samples([r["pair_ms"] for r in rows.values() if r["pairs"]])
        totals[size]["query"] = samples([r["query_ms"] for r in rows.values()])
    return dict(model=setup["revision"], load_ms=round(setup["load_ms"], 3), results=totals)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rag-dir", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True, help="A new directory")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("Choose a new directory")
    references("fresh")
    session = dict(PA_RAG_DIR=str(args.rag_dir.resolve(strict=True)), PA_RAG_SCALE="yes", PA_RAG_MODE="local")
    run = go_test([TEST], ["providers"], session=session, timeout=900)
    summary = summarize(run)
    summary["revision"] = source_revision()
    args.output.mkdir(parents=True)
    for name, obj in (("summary", summary), ("receipts", run)):
        (args.output / (name + ".json")).write_text(json.dumps(obj, indent=2) + "\n", encoding="utf8")
    for size, row in summary["results"].items():
        print(size, "build ms", row["index"]["build_ms"], "chat / preview P95 ms", row["chat"]["p95"],
              row["preview"]["p95"], "evidence coverage / 60", row["chat"]["hit"], row["preview"]["hit"])


if __name__ == "__main__":
    main()
