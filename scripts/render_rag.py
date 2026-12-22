"""Build or check the offline 0.11 retrieval review using only verified synthetic cases."""

import argparse
import json
from pathlib import Path

from eval_focus_transfer import SUITES
from eval_rag import COHORTS, FRESH, ORDERS, expected_chars, finite, metric_refs, metrics, positions, references
from eval_rag_tokens import MODEL, TOKENIZERS
from evalkit.runtime import BACKEND, ROOT
from verify_rag import DEFAULT, load, require, verify
from verify_rag_release import decisions, fingerprint, opportunity

PAGE = ROOT / "docs" / "V011_REVIEW.html"
MARKER = '<script type="application/json" id="measurements">'
PLANS = ("baseline", "focused", "indexed", "ollama")


def questions(cohort):
    if cohort == "fresh":
        return {"fresh/" + q["id"]: q["query"] for q in load(FRESH)["questions"]}
    return {suite + "/" + q["id"]: q["query"] for suite in SUITES
            for q in load(BACKEND / f"internal/gateway/testdata/local-{suite}.json")}


def paired_evidence(cases, record, comparison):
    """The Windows decisions were replayed exactly. Only changed Mac rows include Mac logits."""
    actual = {r["id"]: r for r in record["run"]["events"] if r.get("variant") == "indexed"}
    diff = {item["question"]: item for item in comparison["changes"]}
    counts = comparison["counts"]
    require(len(diff) == len(comparison["changes"]) and diff.keys() <= cases.keys() == actual.keys(),
            "unmatched platform change")
    require(counts["queries"] == len(cases) and not counts["rawOrder"] and not counts["pairInputs"],
            "cannot reuse the Windows candidate order")
    observed, rows, order_only, empty = [], {}, 0, 0
    for key, ref in cases.items():
        base, change = actual[key], diff.get(key)
        selected, scores = base["refs"], None
        if change is not None:
            selected, scores = change["secondary"], change["secondaryScores"]
            positions(selected, ref.notes, 4)
            positions(change["primary"], ref.notes, 4)
            require(change["primary"] == base["refs"] and selected != base["refs"], "incorrect Windows origin")
            candidates = change["secondaryCandidates"]
            positions(candidates, ref.notes, 8)
            require(candidates == base["pair_refs"] and len(scores) == len(candidates) and
                    all(finite(s) for s in scores), "misaligned platform scores")
            rank = dict(zip(candidates, scores))
            require(set(selected) <= rank.keys() and
                    all(rank[a] >= rank[b] for a, b in zip(selected, selected[1:])), "invalid selected order")
            order_only += set(selected) == set(base["refs"])
            empty += bool(selected) != bool(base["refs"])
        length = expected_chars([ref.notes[i] for i in selected], "indexed")
        rows[key] = (selected, length, scores)
        observed.append(metric_refs(selected, ref))
    require(order_only == counts["orderOnly"] and len(diff) - order_only == counts["membership"] and
            empty == counts["empty"], "incorrect platform totals")
    primary = metrics([metric_refs(actual[key]["refs"], ref) for key, ref in cases.items()])
    primary["extra"] = sum(r["extra"] for r in actual.values())
    secondary = metrics(observed)
    secondary["extra"] = sum(row[1] for row in rows.values())
    for side, totals in (("primary", primary), ("secondary", secondary)):
        require(all(totals[k] == comparison[side][k] for k in
                    ("hit", "first", "strict", "wrong", "negative", "positive", "extra")),
                "incorrect source totals")
        require(all(finite(comparison[side][k]) for k in ("p50", "p95")) and
                0 <= comparison[side]["p50"] <= comparison[side]["p95"], "invalid paired clocks")
    return rows


def token_summary(tokens, name, report, size):
    require(tokens["tokenizerSha256"] == MODEL and tokens["tokenizers"] == TOKENIZERS and
            tokens["receiptSha256"][name] == report["recordSha256"][name], "unmatched token run")
    result = tokens["results"][name]
    require(result["questions"] == size, "incorrect token sample size")
    for row in result["totals"].values():
        require(row["added"] + result["questionOnly"] == row["currentUserText"] and
                row["shorter"] + row["longer"] + row["unchanged"] == size, "inconsistent token totals")
    return result["totals"]


def payload(folder=DEFAULT):
    report = verify(folder)
    platforms = load(folder.with_name("v011-platforms.json"))
    tokens = load(folder.with_name("v011-tokens.json"))
    scale_run = load(folder / "after.json")
    require(fingerprint(decisions(scale_run)) == platforms["matched"]["scale"], "different scale run")
    menus = {r["id"]: r["preview"]["refs"] for r in scale_run["run"]["events"]
             if r.get("name") == "84-0" and "preview" in r}
    sources = {}
    runs = {}
    for cohort in COHORTS:
        cases = references(cohort)
        prompts = questions(cohort)
        require(set(cases) == set(prompts), "missing question")
        if cohort == "fresh":
            require(menus.keys() == cases.keys(), "missing phone preview")
        raw = {}
        summary = {}
        paired = platforms["comparison"][cohort]
        for provider in ("local", "ollama"):
            name = provider + "-" + cohort
            result = report["results"][name]
            record = load(folder / (name + ".json"))
            token_counts = token_summary(tokens, name, report, len(cases))
            if provider == "local":
                require(fingerprint(decisions(record)) == platforms["matched"][cohort],
                        "different platform control")
                mac = paired_evidence(cases, record, paired)
            for key in ("indexed",) if provider == "ollama" else PLANS[:3]:
                target = "ollama" if provider == "ollama" else key
                score = result["totals"][key]
                summary[target] = {k: score[k] for k in (
                    "hit", "positive", "wrong", "negative", "strict", "total", "extra", "p95")}
                summary[target]["tokens"] = token_counts[key]
            for row in record["run"]["events"]:
                mode = row.get("variant")
                if mode and (provider == "local" or mode == "indexed"):
                    raw[row["id"], "ollama" if provider == "ollama" else mode] = row
        rows = []
        for name, ref in cases.items():
            def source_ids(indices):
                return [sources.setdefault(ref.notes[i], len(sources)) for i in indices]
            methods = {}
            for mode in PLANS:
                event = raw[name, mode]
                methods[mode] = dict(s=source_ids(event["refs"]), c=event["extra"], ms=round(event["ms"], 2))
            original = raw[name, "indexed"]
            orders = original["ranks"]
            selected, length, scores = mac[name]
            methods["apple"] = dict(s=source_ids(selected), c=length)
            pairs = dict(ids=source_ids(original["pair_refs"]), win=original["logits"], mac=scores)
            item = dict(id=name, group=ref.group, q=prompts[name], want=source_ids(ref.required),
                        methods=methods, pairs=pairs, ranks=[source_ids(orders[order][:4]) for order in ORDERS])
            if cohort == "fresh":
                item["menu"] = source_ids(menus[name])
            rows.append(item)
        runs[cohort] = dict(rows=rows, stats=summary, paired={k: paired[k] for k in ("primary", "secondary", "counts")})
    profile = []
    for name, data in report["results"]["after"]["results"].items():
        base = report["results"]["before"]["results"][name]
        observed = {r["id"]: r for r in scale_run["run"]["events"] if r.get("name") == name and "preview" in r}
        coverage = opportunity(observed, references("fresh"))
        require(coverage == platforms["comparison"]["scale"]["primary"][name]["coverage"],
                "incorrect menu coverage")
        profile.append(dict(size=name, preview=data["preview"]["p95"], before=base["chat"]["p95"],
                            after=data["chat"]["p95"], build=data["index"]["build_ms"],
                            db=data["index"]["sqlite_growth"], coverage=coverage))
    return dict(sources=list(sources), runs=runs, scale=profile,
                revision=report["results"]["local-fresh"]["revision"],
                platformRevision=platforms["revision"],
                changes=report["comparison"])


def encode(data):
    return (json.dumps(data, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
            .replace("<", "\\u003c").replace(">", "\\u003e").replace("&", "\\u0026")
            .replace("\u2028", "\\u2028").replace("\u2029", "\\u2029"))


def render(template, data):
    require(template.count(MARKER) == 1, "ambiguous template")
    before, block = template.split(MARKER)
    _, split, rest = block.partition("</script>")
    require(split, "missing data slot")
    return before + MARKER + "\n" + encode(data) + "\n" + split + rest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--output", type=Path, help="write a new, independent copy for offline inspection")
    group.add_argument("--refresh", action="store_true", help="replace the data block in the checked-in page")
    args = parser.parse_args()
    page = PAGE.read_text(encoding="utf-8")
    output = render(page, payload())
    if args.refresh:
        PAGE.write_text(output, encoding="utf-8", newline="\n")
    elif args.output:
        with args.output.open("x", encoding="utf-8", newline="\n") as handle:
            handle.write(output)
    elif output != page:
        parser.error("Stale retrieval review. Inspect the measurements before --refresh.")
    print("Verified retrieval review", len(output.encode("utf-8")), "bytes")


if __name__ == "__main__":
    main()
