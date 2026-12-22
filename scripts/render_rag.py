"""Build or check the offline 0.11 retrieval review using only verified synthetic cases."""

import argparse
import json
from pathlib import Path

from eval_focus_transfer import SUITES
from eval_rag import COHORTS, FRESH, ORDERS, references
from evalkit.runtime import BACKEND, ROOT
from verify_rag import DEFAULT, load, require, verify

PAGE = ROOT / "docs" / "V011_REVIEW.html"
MARKER = '<script type="application/json" id="measurements">'
PLANS = ("baseline", "focused", "indexed", "ollama")


def questions(cohort):
    if cohort == "fresh":
        return {"fresh/" + q["id"]: q["query"] for q in load(FRESH)["questions"]}
    return {suite + "/" + q["id"]: q["query"] for suite in SUITES
            for q in load(BACKEND / f"internal/gateway/testdata/local-{suite}.json")}


def payload(folder=DEFAULT):
    report = verify(folder)
    sources = {}
    runs = {}
    for cohort in COHORTS:
        cases = references(cohort)
        prompts = questions(cohort)
        require(set(cases) == set(prompts), "missing question")
        raw = {}
        summary = {}
        for provider in ("local", "ollama"):
            name = provider + "-" + cohort
            result = report["results"][name]
            for key in ("indexed",) if provider == "ollama" else PLANS[:3]:
                target = "ollama" if provider == "ollama" else key
                score = result["totals"][key]
                summary[target] = {k: score[k] for k in (
                    "hit", "positive", "wrong", "negative", "strict", "total", "extra", "p95")}
            for row in load(folder / (name + ".json"))["run"]["events"]:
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
            orders = raw[name, "indexed"]["ranks"]
            rows.append(dict(id=name, group=ref.group, q=prompts[name], want=source_ids(ref.required),
                             methods=methods, ranks=[source_ids(orders[order][:4]) for order in ORDERS]))
        runs[cohort] = dict(rows=rows, stats=summary)
    profile = []
    for name, data in report["results"]["after"]["results"].items():
        base = report["results"]["before"]["results"][name]
        profile.append(dict(size=name, preview=data["preview"]["p95"], before=base["chat"]["p95"],
                            after=data["chat"]["p95"], build=data["index"]["build_ms"],
                            db=data["index"]["sqlite_growth"]))
    return dict(sources=list(sources), runs=runs, scale=profile,
                revision=report["results"]["local-fresh"]["revision"],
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
