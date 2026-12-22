#!/usr/bin/env python3
"""Publish and replay synthetic retrieval measurements without Go, models, credentials or a network."""

import argparse
import hashlib
import json
from pathlib import Path
import re

import eval_rag as audit
import eval_rag_scale as scale
from evalkit.runtime import ROOT

DEFAULT = ROOT / "docs" / "evaluations" / "v011"
MODES = ("local", "ollama")
NAMES = tuple(f"{model}-{cohort}" for model in MODES for cohort in audit.COHORTS) + ("before", "after")
TURN = "calls chars checks id ms pair_count pair_ms pairs queries query_ms refs route test"


def require(value, reason):
    if not value:
        raise ValueError(reason)


def unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, "duplicate JSON key")
        result[key] = value
    return result


def load(path):
    require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size < 1 << 20,
            f"invalid file {path.name}")
    return json.loads(path.read_bytes(), object_pairs_hook=unique, parse_constant=invalid)


def invalid(_):
    raise ValueError("unbounded number")


def canonical(data):
    return json.dumps(data, sort_keys=True, allow_nan=False, separators=(",", ":"), ensure_ascii=False)


def plain_fields(obj, fields):
    require(isinstance(obj, dict) and set(obj) == set(fields.split()), "unexpected or missing fields")


def public_record(run, profile):
    """Allow only the fixed numeric/index-only test receipts. Do not export arbitrary log text."""
    plain_fields(run, "exit tests events parse_errors")
    for test in run["tests"].values():
        plain_fields(test, "status ms")
        require(audit.finite(test["ms"]) and test["ms"] >= 0, "invalid test clock")
    for row in run["events"]:
        case = row["id"]
        if profile:
            if case == "setup":
                plain_fields(row, "id load_ms revision test")
            elif case == "build":
                plain_fields(row, "batches build_ms bytes db_delta documents id name refresh_ms times test")
            elif case == "edit":
                plain_fields(row, "changed clear_ms id name update_ms test")
            else:
                plain_fields(row, TURN + " name preview")
                plain_fields(row["preview"], "ms refs vector_ms")
        elif case == "models":
            plain_fields(row, "id load_ms models revision suite test")
        elif case.startswith("build/"):
            plain_fields(row, "batches build_ms builds bytes documents id refresh_ms test")
        else:
            extra = " logits pair_refs ranks" if row["variant"] == "indexed" else ""
            plain_fields(row, TURN + " extra variant" + extra)


def evaluate(name, record):
    plain_fields(record, "revision run")
    rev = record["revision"]
    require(isinstance(rev, str) and re.fullmatch("[a-f0-9]{40}", rev), "missing Git revision")
    run = record["run"]
    profile = name in ("before", "after")
    public_record(run, profile)
    if profile:
        result = scale.summarize(run)
    else:
        mode, cohort = name.split("-")
        result = audit.summarize(run, cohort, mode)
    return dict(**result, revision=rev)


def comparison(before, after):
    # Repeat the same query on each corpus. Compare positions, not just totals.
    def queries(record):
        return {(r["name"], r["id"]): r for r in record["run"]["events"] if r["id"].startswith("fresh/")}
    a, b = queries(before), queries(after)
    require(a.keys() == b.keys(), "unpaired scale runs")
    result = {}
    for mode in ("chat", "preview"):
        def order(row):
            return row["refs"] if mode == "chat" else row["preview"]["refs"]
        result[mode] = [
            dict(corpus=k[0], question=k[1], before=order(a[k]), after=order(b[k]))
            for k in sorted(a) if order(a[k]) != order(b[k])
        ]
    return dict(queries=len(a), changed=result)


def reproduce(records):
    require(set(records) == set(NAMES), "missing or extra profile")
    results = {name: evaluate(name, records[name]) for name in NAMES}
    revisions = {results[f"{m}-{s}"]["revision"] for m in MODES for s in audit.COHORTS}
    require(len(revisions) == 1, "model comparison must use a single source revision")
    gates = {}
    for mode in MODES:
        all_models = {results[f"{mode}-{c}"]["model"]["revision"] for c in audit.COHORTS}
        require(len(all_models) == 1, "model changed between cohorts")
        gates[mode] = audit.meets_plan(results[f"{mode}-regression"])
    # The ordinary and focused controls must be identical by question and
    # order, even when an optional model performs worse than the reference.
    def control(name):
        return {(r["id"], r["variant"]): r["refs"] for r in records[name]["run"]["events"]
                if r.get("variant") in ("baseline", "focused")}
    for cohort in audit.COHORTS:
        require(control(f"local-{cohort}") == control(f"ollama-{cohort}"), "mismatched control")
    digests = {key: hashlib.sha256(canonical(o).encode()).hexdigest() for key, o in records.items()}
    return dict(schema=1, reviewSha256=audit.FRESH_SHA, gates=gates, recordSha256=digests,
                comparison=comparison(records["before"], records["after"]), results=results)


def measured(name, folder):
    summary, run = (load(folder / (file + ".json")) for file in ("summary", "receipts"))
    record = dict(revision=summary["revision"], run=run)
    require(canonical(summary) == canonical(evaluate(name, record)), f"stale summary for {name}")
    return record


def publish(dirs, output):
    require(not output.exists(), "choose a new empty destination")
    records = {name: measured(name, folder) for name, folder in dirs.items()}
    write_bundle(output, records, reproduce(records))


def write_bundle(output, records, info):
    output.mkdir(parents=True)
    for name, record in records.items():
        # One line per event keeps individual cases inspectable in a diff.
        row = dict(record["run"])
        events = row.pop("events")
        body = canonical(dict(revision=record["revision"], run=row))[:-2]
        body += ',"events":[\n' + ",\n".join(canonical(event) for event in events) + "\n]}}\n"
        (output / (name + ".json")).write_text(body, encoding="utf-8", newline="\n")
    (output / "summary.json").write_text(json.dumps(info, indent=2, allow_nan=False) + "\n",
                                        encoding="utf-8", newline="\n")


def verify(folder):
    names = {name + ".json" for name in (*NAMES, "summary")}
    require(not folder.is_symlink() and {p.name for p in folder.iterdir()} == names, "unexpected file set")
    reports = {name: load(folder / (name + ".json")) for name in NAMES}
    actual = reproduce(reports)
    require(canonical(actual) == canonical(load(folder / "summary.json")), "summary or inputs changed")
    return actual


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--folder", type=Path, default=DEFAULT)
    parser.add_argument("--publish", nargs=8, type=Path, metavar="DIR",
                        help="create a new folder from eight measurement directories in order " + ", ".join(NAMES))
    args = parser.parse_args()
    try:
        if args.publish:
            publish(dict(zip(NAMES, args.publish)), args.folder)
        data = verify(args.folder)
    except (OSError, TypeError, ValueError, KeyError, IndexError, OverflowError, AttributeError) as exc:
        parser.error(f"Invalid evaluation bundle ({type(exc).__name__})")
    for name, report in data["results"].items():
        if "totals" in report:
            result = report["totals"]["indexed"]
            print(name, "all sources", result["hit"], "/", result["positive"],
                  "unanswerable with evidence", result["wrong"], "/", result["negative"],
                  "exact", result["strict"], "/", result["total"])
    print("Regression thresholds met", data["gates"])
    compare = data["comparison"]
    print(compare["queries"], "paired questions, ordered source changes",
          {key: len(values) for key, values in compare["changed"].items()})
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
