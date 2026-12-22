"""Replay the predeclared two-property trial, including negative results and controls."""

import argparse
import hashlib
from pathlib import Path

import eval_rag as audit
from verify_rag import DEFAULT, canonical, evaluate, load, measured, require, write_bundle

FOLDER = DEFAULT.with_name("v011-parts")
SETS = tuple(audit.PARTS) + audit.COHORTS
ROLES = ("reference", "trial")
NAMES = tuple(f"{role}-{s}" for role in ROLES for s in SETS)


def turns(record):
    return {(row["id"], row["variant"]): row for row in record["run"]["events"] if "variant" in row}


def paired(first, second):
    """The intervention occurs after reranking. Compare all other decisions, including each score."""
    a, b = turns(first), turns(second)
    require(a.keys() == b.keys(), "unpaired questions")
    changed = []
    for key, variant in sorted(a):
        left, right = a[key, variant], b[key, variant]
        fields = ("refs",) if variant != "indexed" else ("ranks", "queries", "pairs", "pair_refs", "logits")
        require(all(left[name] == right[name] for name in fields), "changed control or inference")
        if left["refs"] != right["refs"]:
            changed.append(dict(question=key, before=left["refs"], after=right["refs"]))
    return changed


def gates(before, after, changes, regression):
    a, b = before["groups"], after["groups"]
    old = before["totals"]["indexed"]
    new = after["totals"]["indexed"]
    cases = audit.references("parts_check")
    return dict(
        moreComplete=a["both"]["indexed"]["hit"] < b["both"]["indexed"]["hit"],
        strict=new["strict"] >= old["strict"],
        noAnswer=new["wrong"] <= old["wrong"],
        partial=b["partial"]["indexed"]["extra_sources"] <= a["partial"]["indexed"]["extra_sources"],
        single=all(cases[row["question"]].group != "single" for row in changes),
        characters=new["extra"]*10 <= old["extra"]*11,
        regression=audit.meets_plan(regression),
    )


def reproduce(records):
    require(set(records) == set(NAMES), "missing cohort")
    stats, revisions, changed, summary = {}, {}, {}, {}
    for role in ROLES:
        outputs = {s: evaluate("local-"+s, records[role+"-"+s]) for s in SETS}
        rev = {v["revision"] for v in outputs.values()}
        require(len(rev) == 1, "mixed source revisions")
        revisions[role] = rev.pop()
        stats[role] = outputs
        summary[role] = {s: dict(totals=out["totals"]["indexed"],
                                 groups={g: r["indexed"] for g, r in out["groups"].items()})
                         for s, out in outputs.items()}
    require(len(set(revisions.values())) == 2, "missing trial revision")
    for s in SETS:
        changed[s] = paired(records["reference-"+s], records["trial-"+s])
    checks = gates(stats["reference"]["parts_check"], stats["trial"]["parts_check"],
                   changed["parts_check"], stats["trial"]["regression"])
    return dict(schema=1, revisions=revisions, gates=checks, eligible=all(checks.values()), changes=changed,
                dataSha256={s: pin for s, (_, pin) in audit.PARTS.items()}, results=summary,
                receiptSha256={s: hashlib.sha256(canonical(v).encode()).hexdigest() for s, v in records.items()})


def verify(folder=FOLDER):
    require(not folder.is_symlink() and {f.name for f in folder.iterdir()} ==
            {key+".json" for key in (*NAMES, "summary")}, "invalid file set")
    info = reproduce({key: load(folder / (key+".json")) for key in NAMES})
    require(canonical(info) == canonical(load(folder / "summary.json")), "trial summary mismatch")
    return info


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--folder", type=Path, default=FOLDER)
    ap.add_argument("--publish", nargs=2, type=Path, metavar=("REFERENCE_PREFIX", "TRIAL_PREFIX"),
                    help="Create a new bundle from two directory prefixes, each suffixed with -<cohort>")
    ap.add_argument("--require-gates", action="store_true", help="Also fail if any adoption condition was missed")
    args = ap.parse_args()
    if args.publish:
        if args.folder.exists():
            ap.error("Use an unused output directory")
        rows = {role+"-"+s: measured("local-"+s, prefix.with_name(prefix.name+"-"+s))
                for role, prefix in zip(ROLES, args.publish) for s in SETS}
        write_bundle(args.folder, rows, reproduce(rows))
    result = verify(args.folder)
    for role in ROLES:
        data = result["results"][role]["parts_check"]
        print(role, "both", data["groups"]["both"]["hit"], "/48", "partial extras",
              data["groups"]["partial"]["extra_sources"], "exact", data["totals"]["strict"], "/96")
    print("Controls and scores matched. Eligible for adoption", result["eligible"])
    print("Missed conditions", [field for field, met in result["gates"].items() if not met])
    return int(args.require_gates and not result["eligible"])


if __name__ == "__main__":
    raise SystemExit(main())
