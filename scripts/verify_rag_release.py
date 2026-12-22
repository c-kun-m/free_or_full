"""Compare a same-platform release run against all frozen 0.11 retrieval decisions."""

import argparse
import hashlib
import json
from pathlib import Path

from eval_rag import COHORTS
import verify_rag as main_review
from verify_rag import canonical, load, measured, require
import verify_rag_parts as parts


def decisions(record):
    """Exclude clocks and process details. Compare each request and its actual ordered evidence."""
    rows = {}
    for event in record["run"]["events"]:
        if "variant" in event:
            keys = ("id", "variant")
        elif "preview" in event:
            keys = ("name", "id")
        else:
            continue
        identity = tuple(event[key] for key in keys)
        require(identity not in rows, "duplicate query")
        values = {key: val for key, val in event.items() if key not in ("ms", "query_ms", "pair_ms", "preview")}
        if "preview" in event:
            values["preview"] = event["preview"]["refs"]
        rows[identity] = values
    require(rows, "empty query set")
    return [rows[key] for key in sorted(rows)]


def check(reference, current, name):
    a = decisions(reference)
    b = decisions(current)
    require(len(a) == len(b), f"missing queries in {name}")
    for before, after in zip(a, b):
        changed = sorted(key for key in before.keys() | after.keys()
                         if key not in before or key not in after or canonical(before[key]) != canonical(after[key]))
        require(not changed, f"different {name} decision at {before['id']} in {changed}")
    return dict(turns=len(a), decisionSha256=hashlib.sha256(canonical(b).encode()).hexdigest())


def verify(prefix, scale=None):
    main_review.verify(main_review.DEFAULT)
    parts.verify()
    results = {}
    revisions = set()
    for suite in parts.SETS:
        source = load(parts.FOLDER / ("reference-" + suite + ".json"))
        if suite in COHORTS:
            frozen = load(main_review.DEFAULT / ("local-" + suite + ".json"))
            check(frozen, source, suite)
        live = measured("local-" + suite, prefix.with_name(prefix.name + "-" + suite))
        results[suite] = check(source, live, suite)
        revisions.add(live["revision"])
    if scale:
        live = measured("after", scale)
        results["scale"] = check(load(main_review.DEFAULT/"after.json"), live, "scale")
        revisions.add(live["revision"])
    require(len(revisions) == 1, "cannot combine different release commits")
    return dict(revision=revisions.pop(), matched=results)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", type=Path, required=True, help="output prefix before -<suite> for all five runs")
    parser.add_argument("--scale", type=Path, help="optional scale run made on the same revision")
    args = parser.parse_args()
    print(json.dumps(verify(args.prefix, args.scale), indent=2))
