"""Compare a same-platform release run against all frozen 0.11 retrieval decisions."""

import argparse
import hashlib
import json
from pathlib import Path

from eval_rag import COHORTS, meets_plan, references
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


def fingerprint(decisions_in_order):
    return dict(turns=len(decisions_in_order), decisionSha256=hashlib.sha256(
        canonical(decisions_in_order).encode()).hexdigest())


def check(reference, current, name):
    a = decisions(reference)
    b = decisions(current)
    require(len(a) == len(b), f"missing queries in {name}")
    for before, after in zip(a, b):
        changed = sorted(key for key in before.keys() | after.keys()
                         if key not in before or key not in after or canonical(before[key]) != canonical(after[key]))
        require(not changed, f"different {name} decision at {before['id']} in {changed}")
    return fingerprint(b)


def cross_platform(left, right):
    """Distinguish changed neighbors, reranker inputs, membership and order."""
    require(left["revision"] == right["revision"], "different source revisions")
    a, b = parts.turns(left), parts.turns(right)
    require(a and a.keys() == b.keys(), "unpaired queries")
    counts = dict(queries=0, rawOrder=0, pairInputs=0, scores=0, route=0, empty=0, membership=0, orderOnly=0)
    changes = []
    for key, method in sorted(a):
        first, other = a[key, method], b[key, method]
        if method != "indexed":
            require(first["refs"] == other["refs"] and first["route"] == other["route"], "control changed")
            continue
        counts["queries"] += 1
        for field, name in (("ranks", "rawOrder"), ("pair_refs", "pairInputs"), ("logits", "scores"),
                            ("route", "route")):
            counts[name] += first[field] != other[field]
        x, y = first["refs"], other["refs"]
        if x != y:
            membership = set(x) != set(y)
            counts["membership" if membership else "orderOnly"] += 1
            counts["empty"] += bool(x) != bool(y)
            # Preserve the exact join between a candidate and its logit for
            # questions where delivery changed. Do not treat scores as probabilities.
            changes.append(dict(question=key, primary=x, secondary=y,
                                secondaryCandidates=other["pair_refs"], secondaryScores=other["logits"]))
    require(counts["queries"] > 0, "missing indexed trials")
    return dict(counts=counts, changes=changes)


def opportunity(rows, cases):
    """Coverage of the actual preview menu versus the downstream automatic decision."""
    require(rows.keys() == cases.keys(), "missing paired previews")
    counts = dict(answerable=0, previewAt=[0] * 4, automatic=0, previewOnly=0, automaticOnly=0, missedBoth=0,
                  multi=0, previewMulti=0, automaticMulti=0, noAnswer=0, noAnswerWithMenu=0, noAnswerSent=0)
    for key, case in cases.items():
        wanted = set(case.required)
        menu, sent = rows[key]["preview"]["refs"], rows[key]["refs"]
        if not wanted:
            counts["noAnswer"] += 1
            counts["noAnswerWithMenu"] += bool(menu)
            counts["noAnswerSent"] += bool(sent)
            continue
        counts["answerable"] += 1
        for j in range(4):
            counts["previewAt"][j] += wanted <= set(menu[:j+1])
        visible, automatic = wanted <= set(menu), wanted <= set(sent)
        counts["automatic"] += automatic
        counts["previewOnly"] += visible and not automatic
        counts["automaticOnly"] += automatic and not visible
        counts["missedBoth"] += not automatic and not visible
        if len(wanted) > 1:
            counts["multi"] += 1
            counts["previewMulti"] += visible
            counts["automaticMulti"] += automatic
    return counts


def profile(name, record):
    table = main_review.evaluate(name, record)
    if name == "after":
        cases = references("fresh")
        trials = record["run"]["events"]
        return {key: dict(buildMs=value["index"]["build_ms"], previewP95=value["preview"]["p95"],
                          chatP95=value["chat"]["p95"], chatMax=value["chat"]["maximum"],
                          coverage=opportunity({r["id"]: r for r in trials if "preview" in r and r["name"] == key},
                                               cases))
                for key, value in table["results"].items()}
    row = table["totals"]["indexed"]
    return {k: row[k] for k in ("positive", "negative", "hit", "first", "wrong", "strict", "extra", "p50", "p95")}


def same_host(prefix, scale, other_prefix, other_scale):
    """Require a decision-for-decision match across revisions on the same machine."""
    require(other_prefix is not None and bool(scale) == bool(other_scale), "supply a complete pair of runs")
    revisions, compared = (set(), set()), {}
    suites = parts.SETS + (("scale",) if scale else ())
    for suite in suites:
        name = "after" if suite == "scale" else "local-" + suite
        pair = []
        for seen, root, full in zip(revisions, (prefix, other_prefix), (scale, other_scale), strict=True):
            folder = full if suite == "scale" else root.with_name(root.name + "-" + suite)
            record = measured(name, folder)
            seen.add(record["revision"])
            pair.append(record)
        before, after = pair
        compared[suite] = dict(**check(before, after, suite), before=profile(name, before), after=profile(name, after))
    require(all(len(group) == 1 for group in revisions), "cannot mix commits within a single run")
    return dict(before=revisions[0].pop(), after=revisions[1].pop(), matched=compared)


def verify(prefix, scale=None, other_prefix=None, other_scale=None):
    main_review.verify(main_review.DEFAULT)
    parts.verify()
    results, comparison = {}, {}
    require(not other_scale or (scale and other_prefix), "secondary scale needs paired inputs")
    revisions = set()
    for suite in parts.SETS:
        source = load(parts.FOLDER / ("reference-" + suite + ".json"))
        if suite in COHORTS:
            frozen = load(main_review.DEFAULT / ("local-" + suite + ".json"))
            check(frozen, source, suite)
        live = measured("local-" + suite, prefix.with_name(prefix.name + "-" + suite))
        results[suite] = check(source, live, suite)
        revisions.add(live["revision"])
        if other_prefix:
            name = "local-" + suite
            second = measured(name, other_prefix.with_name(other_prefix.name + "-" + suite))
            comparison[suite] = dict(**cross_platform(live, second), primary=profile(name, live),
                                     secondary=profile(name, second))
            if suite == "regression":
                require(meets_plan(main_review.evaluate(name, second)), "secondary regression thresholds missed")
    if scale:
        live = measured("after", scale)
        results["scale"] = check(load(main_review.DEFAULT/"after.json"), live, "scale")
        revisions.add(live["revision"])
        if other_scale:
            second = measured("after", other_scale)
            revisions.add(second["revision"])
            comparison["scale"] = dict(**main_review.comparison(live, second), primary=profile("after", live),
                                       secondary=profile("after", second))
    require(len(revisions) == 1, "cannot combine different release commits")
    result = dict(revision=revisions.pop(), matched=results)
    if comparison:
        result["comparison"] = comparison
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--prefix", type=Path, required=True, help="output prefix before -<suite> for all five runs")
    parser.add_argument("--scale", type=Path, help="optional scale run made on the same revision")
    parser.add_argument("--compare-prefix", type=Path, help="same five runs on a second platform")
    parser.add_argument("--compare-scale", type=Path, help="second platform scale profile")
    parser.add_argument("--same-host", action="store_true",
                        help="require identical decisions across two runs on one machine, including different revisions")
    parser.add_argument("--check", type=Path, help="also require exact agreement with an archived comparison")
    args = parser.parse_args()
    report = (same_host if args.same_host else verify)(args.prefix, args.scale, args.compare_prefix, args.compare_scale)
    if args.check:
        require(canonical(load(args.check)) == canonical(report), "recorded comparison differs")
        print("Verified", report["after"] if args.same_host else report["revision"])
    else:
        print(json.dumps(report, indent=2))
