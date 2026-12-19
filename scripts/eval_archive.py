#!/usr/bin/env python3
"""Cost and quality on a mixed archive of 1,207 or 1,407 synthetic notes.

The test never reads a pre-existing database, sends account keys, starts a
daemon or persists embeddings. See docs/V07_SHARED_PLAN.md for the comparison.
"""
import argparse
from collections import Counter
import json
import math
from pathlib import Path
import statistics

from eval_local_features import ARCHIVE, SETS, cases_for, score_memory
from eval_ollama import duration, local_name, tokens
from evalkit.runtime import go_test, hash_file, source_revision

METHODS = ("default", "focus", "hybrid", "dense", "packed", "fusion", "selective")
SCOPED = ("default", "hybrid", "scoped_hybrid", "packed", "compact", "scoped_packed")
SCOPE_FILE = SETS["development"][0].with_name("local-scope.json")
SCOPE_SHA = "7d299b5d736fa106ab3f2b826afe283aea897ebee741291622b65fc4be502311"
AMBIGUOUS = {"H15", "H16", "T10"}
MISSED = {"H15", "T17", "T18", "U17", "U18"}
TEST = "TestSharedArchive"


def fixtures(scope=""):
    if scope not in ("", "original", "new"):
        raise ValueError("invalid comparison")
    cases = [c for key in SETS for c in cases_for(key)]
    texts = {n for case in cases for n in case["notes"]} | ARCHIVE
    if (
        len(texts),
        len(cases),
        len(set(x["id"] for x in cases)),
        sum(c["fact"] is not None for c in cases),
    ) != (1207, 88, 88, 67):
        raise ValueError("mixed fixture mismatch")
    if scope == "new":
        if hash_file(SCOPE_FILE) != SCOPE_SHA:
            raise ValueError("unexpected scope fixture")
        cases = json.loads(SCOPE_FILE.read_text(encoding="utf8"))
        texts.update(n for case in cases for n in case["notes"])
        if (
            len(texts) != 1407
            or [c["id"] for c in cases] != [f"S{i:02}" for i in range(1, 41)]
            or sum(c["fact"] is not None for c in cases) != 32
            or any(
                not c["answers"]
                or (c["fact"] is None) != (c["answers"] == ["不知道"])
                or c["fact"] is not None
                and c["fact"] not in c["notes"]
                for c in cases
            )
        ):
            raise ValueError("scope case mismatch")
    return cases, texts


def check_call(call, minimum, maximum):
    if (
        not isinstance(call, dict)
        or type(call.get("count")) is not int
        or not minimum <= call["count"] <= maximum
    ):
        raise ValueError("invalid request count")
    if not duration(call.get("elapsed_ms")):
        raise ValueError("missing request timing")
    for key in ("input_tokens", "output_tokens", "cached_input_tokens"):
        tokens(call.get(key))


def cost(calls, key="input_tokens"):
    values = [x.get(key) if x else None for x in calls]
    missing = sum(x is None for x in values)
    return dict(calls=len(values), tokens=None if missing else sum(values), missing=missing)


def times(samples):
    values = sorted(samples)
    if not values:
        return dict(n=0)
    return dict(
        n=len(values),
        median=round(statistics.median(values), 4),
        p95=round(values[math.ceil(len(values) * 0.95) - 1], 4),
        maximum=round(values[-1], 4),
    )


def index_summary(row, count=1207):
    sizes = [min(count - i, 16) for i in range(0, count, 16)]
    width = row.get("dimensions")
    if (
        row["id"] != "index"
        or type(row["count"]) is not int
        or row["count"] != count
        or type(width) is not int
        or not 2 <= width <= 4096
        or not duration(row["build_ms"])
        or not isinstance(row["batches"], list)
        or len(row["batches"]) != len(sizes)
    ):
        raise ValueError("invalid index")
    for call, size in zip(row["batches"], sizes, strict=True):
        check_call(call, size, size)
    return dict(
        records=row["count"],
        dimensions=width,
        float_bytes=count * width * 4,
        packed_bytes=count * (width + 4),
        build_ms=row["build_ms"],
        embedding=cost(row["batches"]),
    )


def validate_row(row, case, method, answers, texts):
    if row.get("id") != case["id"] or row.get("variant") != method or not duration(row.get("lookup_ms")):
        raise ValueError("case order, variant or latency mismatch")
    ev = row["evidence"]
    if (
        not isinstance(ev, list)
        or len(ev) > 4
        or any(not isinstance(x, str) or x not in texts for x in ev)
        or len(set(ev)) != len(ev)
    ):
        raise ValueError("invalid evidence at model boundary")
    if method in ("packed", "dense") and (
        not duration(row.get("scan_ms")) or row["scan_ms"] >= row["lookup_ms"]
    ):
        raise ValueError("missing scan time")
    rank = row["rank"]
    if method in ("packed", "dense", "fusion"):
        if len(ev) != 4:
            raise ValueError("truncated index result")
        check_call(rank, 1, 1)
    elif method in ("compact", "scoped_packed"):
        if len(ev) > 2:
            raise ValueError("unexpected scope window")
        check_call(rank, 1, 1)
    elif method in ("hybrid", "scoped_hybrid"):
        if (
            row["route"] not in ("lexical", "reranked", "fallback")
            or row["route"] == "reranked"
            and rank is None
            or row["route"] == "lexical"
            and rank is not None
        ):
            raise ValueError("inconsistent hybrid receipt")
        if rank is not None:
            check_call(rank, 2, 17)
    elif method != "selective" and rank is not None:
        raise ValueError("unexpected embedding call")
    fact = case["fact"]
    row.update(
        position=(ev.index(fact) + 1 if fact in ev else 0) if fact else None,
        other=sum(x not in case["notes"] and x not in ARCHIVE for x in ev),
        older=sum(x in ARCHIVE for x in ev),
    )
    if not answers:
        if set(row) & {"output", "first_ms", "finish", "terminal", "chat", "answer_ms"}:
            raise ValueError("unexpected generation")
        return
    if (
        row["terminal"] not in ("failed", "succeeded")
        or not duration(row["answer_ms"])
        or not (
            duration(row["first_ms"]) or type(row["first_ms"]) in (float, int) and row["first_ms"] == 0
        )
        or row["first_ms"] > row["answer_ms"]
        or not isinstance(row["finish"], str)
    ):
        raise ValueError("invalid answer telemetry")
    if row["chat"] is not None:
        check_call(row["chat"], 1, 1)
        if row["finish"] != row["chat"].get("finish", ""):
            raise ValueError("inconsistent completion receipt")
    elif row["terminal"] == "succeeded" or row["finish"]:
        raise ValueError("missing completion receipt")
    # Keep the same answer keys, support requirement and completion checks.
    # Only the set of permissible evidence is larger in this experiment.
    result = score_memory(dict(case, notes=texts), row)
    if result["status"] == "grader_error":
        raise ValueError("invalid generated answer")
    row["status"] = result["status"]
    if "failure_at" in result:
        row["failure_at"] = result["failure_at"]


def validate_group(group):
    if "scoped_hybrid" in group:
        for method, source in (
            ("scoped_hybrid", "hybrid"),
            ("compact", "packed"),
            ("scoped_packed", "packed"),
        ):
            actual, base = group[method], group[source]
            if (
                actual["rank"] != base["rank"]
                or actual["lookup_ms"] < base["lookup_ms"]
                or actual.get("route") != base.get("route")
            ):
                raise ValueError("scope cost mismatch")
            if source == "packed":
                ev = actual["evidence"]
                if ev != [text for text in base["evidence"] if text in ev]:
                    raise ValueError("unexpected scope source or order")
        return
    # Independent reference for the fusion order, per-method costs and bypass.
    packed, focused = group["packed"], group["focus"]
    scores = {}
    for ev in (packed["evidence"], focused["evidence"]):
        for rank, text in enumerate(ev, 1):
            scores[text] = scores.get(text, 0.0) + 1 / (60 + rank)
    fused = sorted(scores, key=scores.__getitem__, reverse=True)[:4]
    if group["fusion"]["evidence"] != fused:
        raise ValueError("fusion ranking mismatch")
    if group["dense"]["rank"] != packed["rank"] or group["fusion"]["rank"] != packed["rank"]:
        raise ValueError("query receipt mismatch")
    if group["fusion"]["lookup_ms"] < packed["lookup_ms"] + focused["lookup_ms"] - 1e-6:
        raise ValueError("fusion omitted component")
    direct = 0 < len(focused["evidence"]) < 4
    source = focused if direct else group["fusion"]
    choice = group["selective"]
    if (
        choice["evidence"] != (focused["evidence"] if direct else fused[:2])
        or choice["rank"] != source["rank"]
        or choice["lookup_ms"] != source["lookup_ms"]
    ):
        raise ValueError("selective route mismatch")


def summarize(rows, answers):
    positives = [r for r in rows if r["position"] is not None]
    unknown = [r for r in rows if r["position"] is None]
    pos = [r["position"] for r in positives]
    result = dict(
        n=len(rows),
        positive=len(pos),
        negative=len(unknown),
        first=pos.count(1),
        supported=sum(bool(p) for p in pos),
        mrr=round(sum(1 / p for p in pos if p) / len(pos), 5),
        misses=[r["id"] for r in positives if not r["position"]],
        recovered=[r["id"] for r in positives if r["id"] in MISSED and r["position"]],
        snippets=sum(len(r["evidence"]) for r in rows),
        other=sum(r["other"] for r in rows),
        older=sum(r["older"] for r in rows),
        lookup_ms=times(r["lookup_ms"] for r in rows),
        scan_ms=times(r["scan_ms"] for r in rows if "scan_ms" in r),
        embedding=cost([r["rank"] for r in rows if r["rank"] is not None]),
        routes=dict(Counter(r["route"] for r in rows if "route" in r)),
    )
    if answers:
        served = [r for r in rows if r["chat"] is not None]
        chat = [r["chat"] for r in served]
        result.update(
            strict=sum(r["status"] == "pass" for r in rows),
            grounded=sum(r["status"] == "pass" for r in positives),
            abstained=sum(r["status"] == "pass" for r in unknown),
            statuses=dict(Counter(r["status"] for r in rows)),
            execution_failed=sum(r.get("failure_at") == "execution" for r in rows),
            truncated=sum(r["finish"] == "length" for r in rows),
            not_dispatched=len(rows) - len(served),
            input=cost(chat),
            cached_input=cost(chat, "cached_input_tokens"),
            output=cost(chat, "output_tokens"),
            answer_ms=times(r["answer_ms"] for r in rows),
            first_ms=times(r["first_ms"] for r in served if r["first_ms"]),
            lookup_plus_first_ms=times(r["lookup_ms"] + r["first_ms"] for r in served if r["first_ms"]),
        )
    return result


def analyze(events, answers, scope="", separate=False, only=""):
    cases, texts = fixtures(scope)
    methods = SCOPED if scope else METHODS
    if only and (only not in methods or separate or not answers):
        raise ValueError("invalid generation method")

    def generate(method):
        return answers and (not only or only == method)

    if len(events) != 1 + len(cases) * len(methods):
        raise ValueError("incomplete trial set")
    info = index_summary(events[0], len(texts))
    rows = events[1:]
    if separate:
        if not answers:
            raise ValueError("cache control without generation")
        # Preserve the observed request order before grouping methods per case.
        for ordinal, row in enumerate(rows, 1):
            row["generation_number"] = ordinal
        rows = [rows[j * len(cases) + i] for i in range(len(cases)) for j in range(len(methods))]
    groups = []
    for i, case in enumerate(cases):
        start = i * len(methods)
        group = {}
        for j, row in enumerate(rows[start : start + len(methods)]):
            method = methods[(i + j) % len(methods)]
            validate_row(row, case, method, generate(method), texts)
            group[method] = row
        validate_group(group)
        groups.append(group)
    stats = {}
    sensitivity = {}
    for method in methods:
        subset = [g[method] for g in groups]
        stats[method] = summarize(subset, generate(method))
        sensitivity[method] = summarize(
            [x for x in subset if x["id"] not in AMBIGUOUS], generate(method)
        )
    comparisons = Counter()
    themes = {}
    if scope == "new":
        for theme in dict.fromkeys(c["theme"] for c in cases):
            theme_rows = [
                group for case, group in zip(cases, groups, strict=True) if case["theme"] == theme
            ]
            themes[theme] = {m: summarize([g[m] for g in theme_rows], generate(m)) for m in methods}
    for g in [] if scope else groups:
        left, right = g["dense"]["evidence"], g["packed"]["evidence"]
        comparisons["same_first"] += int(left[0] == right[0])
        comparisons["same_order"] += int(left == right)
        comparisons["same_set"] += int(set(left) == set(right))
    return dict(
        index=info,
        themes=themes,
        index_batches=events[0]["batches"],
        summary=stats,
        without_ambiguous=sensitivity,
        compression=dict(comparisons),
        rows=rows,
    )


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--model", type=local_name, required=True)
    p.add_argument("--embedding", type=local_name, required=True)
    p.add_argument(
        "--confirm-offline", action="store_true", help="Trusted offline-only Ollama on 127.0.0.1:11434"
    )
    p.add_argument(
        "--answers",
        action="store_true",
        help="Also run 616 model generations, 528 for scope original or 240 for scope new",
    )
    p.add_argument(
        "--scope",
        choices=("original", "new"),
        default="",
        help="Compare context filtering on 88 existing or 40 additional questions",
    )
    p.add_argument("--output", type=Path, required=True)
    p.add_argument(
        "--only",
        choices=sorted(set(METHODS) | set(SCOPED)),
        default="",
        help="Generate only for this method on a fresh daemon. Retrieval remains paired.",
    )
    p.add_argument(
        "--separate",
        action="store_true",
        help="Run different questions between repeated prompts, requires --answers",
    )
    a = p.parse_args()
    if not a.confirm_offline or a.output.exists() or a.output.suffix != ".json":
        p.error("Confirm offline mode and choose an unused JSON path")
    if a.separate and not a.answers:
        p.error("--separate requires --answers")
    if a.only and (not a.answers or a.separate or a.only not in (SCOPED if a.scope else METHODS)):
        p.error("--only requires --answers, a matching cohort, and no --separate")
    fixtures(a.scope)
    env = dict(
        PA_SHARED_TRIAL="offline-synthetic-only",
        PA_NATIVE_CHAT=a.model,
        PA_NATIVE_RANK=a.embedding,
        PA_SHARED_SCOPE=a.scope,
        PA_SHARED_SEPARATE="yes" if a.separate else "no",
        PA_SHARED_ANSWER_METHOD=a.only,
        PA_SHARED_ANSWERS="yes" if a.answers else "no",
    )
    revision = source_revision()
    result = go_test([TEST], ["providers"], session=env, timeout=2700 if a.answers else 480)
    if (
        result["exit"]
        or result["parse_errors"]
        or result["tests"].get(TEST, {}).get("status") != "pass"
        or any(row["test"] != TEST for row in result["events"])
    ):
        raise RuntimeError(f"Incomplete run, exit={result['exit']}, events={len(result['events'])}")
    report = analyze(result["events"], a.answers, a.scope, a.separate, a.only)
    report.update(
        schema=1,
        scope=a.scope,
        separate=a.separate,
        only=a.only,
        source=revision,
        answers=a.answers,
        model=a.model,
        embedding=a.embedding,
        transport="Go selection + direct local Ollama. Synthetic mixed corpus, no phone or gateway.",
    )
    a.output.parent.mkdir(parents=True, exist_ok=True)
    with a.output.open("x", encoding="utf8") as f:
        json.dump(report, f, indent=2, ensure_ascii=False, allow_nan=False)
        f.write("\n")
    for name, s in report["summary"].items():
        print(name, s["supported"], "/", s["positive"], "evidence, strict", s.get("strict", "not run"))


if __name__ == "__main__":
    main()
