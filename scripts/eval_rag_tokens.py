"""Estimate incremental DeepSeek input tokens for the fixed synthetic prompts. Never calls a server."""

import argparse
import hashlib
import io
import json
from pathlib import Path
from zipfile import ZipFile

import eval_rag as audit
from evalkit.runtime import BACKEND
import verify_rag as review
from verify_rag import canonical, load, require

ARCHIVE = "e7310d1dafe0a86d8a5629fe78a7c763760f651db9b8682718a1781dcd6fe495"
MODEL = "89085f12ef79460ac5f66d1119325ddfc694b4ab209d80bbd81d35f081dc9614"
MEMBER = "deepseek_v4_tokenizer/tokenizer.json"
TOKENIZERS = "0.22.1"


def load_data(path):
    require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= 8 << 20,
            "Use the official offline token counter zip or its tokenizer.json")
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() == ARCHIVE:
        with ZipFile(io.BytesIO(data)) as archive:
            # No extraction, model code or imports from the downloaded archive.
            data = archive.read(MEMBER)
    require(hashlib.sha256(data).hexdigest() == MODEL, "Unrecognized tokenizer. Review the release before using it.")
    return data


def questions(cohort):
    if cohort == "fresh":
        rows = json.loads(audit.FRESH.read_bytes())["questions"]
        return {"fresh/" + row["id"]: row["query"] for row in rows}
    require(cohort in ("regression", "shared"), "unsupported question set")
    result = {}
    for suite in audit.SUITES:
        path = BACKEND / ("internal/gateway/testdata/local-" + suite + ".json")
        for row in json.loads(path.read_bytes()):
            result[suite + "/" + row["id"]] = row["query"]
    return result


def count(record, cohort, encode):
    labels = audit.references(cohort)
    prompts = questions(cohort)
    require(prompts.keys() == labels.keys(), "mismatched questions")
    raw = {key: encode(q) for key, q in prompts.items()}
    full = {mode: {} for mode in audit.MODES}
    for row in record["run"]["events"]:
        if "variant" not in row:
            continue
        key, mode = row["id"], row["variant"]
        require(key in raw and mode in full and key not in full[mode], "duplicate or unknown input")
        notes = labels[key].notes
        audit.positions(row["refs"], notes, 4)
        prefix = audit.prompt_prefix([notes[i] for i in row["refs"]], mode)
        require(type(row["extra"]) is int and len(prefix) == row["extra"], "prompt differs from the measured envelope")
        # Token boundaries can change across the join. Never sum independent chunks.
        full[mode][key] = encode(prefix + prompts[key])
    return input_deltas(raw, full)


def input_deltas(raw, full):
    require(raw and "baseline" in full and full["baseline"].keys() == raw.keys(), "incomplete baseline")
    totals = {}
    for mode, counts in full.items():
        require(counts.keys() == raw.keys(), "partial comparison")
        extra = [counts[key]-raw[key] for key in raw]
        diffs = [counts[key]-full["baseline"][key] for key in raw]
        totals[mode] = dict(currentUserText=sum(counts.values()), added=sum(extra),
                            p95Added=audit.percentile(extra, .95), shorter=sum(n < 0 for n in diffs),
                            longer=sum(n > 0 for n in diffs), unchanged=diffs.count(0))
    return dict(questions=len(raw), questionOnly=sum(raw.values()), totals=totals)


def counter(path):
    import tokenizers

    require(tokenizers.__version__ == TOKENIZERS, "Use the tokenizers version from the verified retrieval environment")
    tokenizer = tokenizers.Tokenizer.from_buffer(load_data(path))

    def size(text):
        return len(tokenizer.encode(text, add_special_tokens=False).ids)

    return size


def run(path):
    size = counter(path)
    frozen = review.verify(review.DEFAULT)
    results, pins = {}, {}
    for mode in review.MODES:
        for cohort in audit.COHORTS:
            name = mode + "-" + cohort
            record = load(review.DEFAULT / (name + ".json"))
            pins[name] = hashlib.sha256(canonical(record).encode()).hexdigest()
            require(pins[name] == frozen["recordSha256"][name], "changed evaluation receipts")
            results[name] = count(record, cohort, size)
    for cohort in audit.COHORTS:
        a, b = (results[m+"-"+cohort] for m in review.MODES)
        require(a["questionOnly"] == b["questionOnly"] and
                all(a["totals"][v] == b["totals"][v] for v in ("baseline", "focused")), "unmatched controls")
    return dict(schema=1, tokenizerSha256=MODEL, tokenizers=TOKENIZERS, receiptSha256=pins, results=results)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--tokenizer", type=Path, required=True)
    action = ap.add_mutually_exclusive_group()
    action.add_argument("--output", type=Path)
    action.add_argument("--check", type=Path)
    args = ap.parse_args()
    report = run(args.tokenizer)
    if args.output:
        with args.output.open("x", encoding="utf-8", newline="\n") as file:
            file.write(json.dumps(report, indent=2)+"\n")
    if args.check:
        require(canonical(report) == canonical(load(args.check)), "different token counts")
    for name, entry in report["results"].items():
        print(name, "added input tokens", {k: v["added"] for k, v in entry["totals"].items()})


if __name__ == "__main__":
    main()
