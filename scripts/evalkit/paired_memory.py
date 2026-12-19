"""Validate local memory trials and pair them without pooling repeated questions."""

import hashlib
import json
import math
from pathlib import Path
import re

from eval_local_features import ARCHIVE, SETS, cases_for, execution_failed, memory_report, paired_summary
from evalkit.calibration import rate

VARIANTS = ("default", "hybrid")
RATINGS = ("correct", "incorrect", "uncertain")
MAX_BYTES = 16 * 1024 * 1024


def _object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate JSON key")
    return result


def _invalid_number(value):
    raise ValueError("not a finite number")


def load_file(path):
    with path.open("rb") as src:
        raw = src.read(MAX_BYTES + 1)
    if len(raw) > MAX_BYTES:
        raise ValueError("oversized input")
    return (
        json.loads(raw.decode("utf-8"), object_pairs_hook=_object, parse_constant=_invalid_number),
        hashlib.sha256(raw).hexdigest(),
    )


def identity(data):
    native = type(data.get("schema")) is int and data["schema"] == 1
    source, transport = data["source"], data["transport"]
    if not re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}|unknown", source):
        raise ValueError("invalid source revision")
    if native:
        if (
            transport != "Go httptest with authentication, local Ollama, production generation settings"
            or not all(
                isinstance(data.get(k), str) and 0 < len(data[k]) <= 100 for k in ("model", "embedding")
            )
        ):
            raise ValueError("invalid native profile")
        models = dict(model=data["model"], embedding=data["embedding"])
    else:
        if (
            type(data.get("schema")) is not int
            or data["schema"] != 2
            or transport != "Go HTTP handlers via httptest, local Ollama adapter to llama.cpp CPU"
            or type(data["threads"]) is not int
            or data["threads"] < 1
            or any(
                not re.fullmatch(r"[a-f0-9]{64}", data["hashes"][k])
                for k in ("model", "embedding_model", "llama_server")
            )
        ):
            raise ValueError("invalid local profile")
        keys = data["hashes"]
        models = dict(
            model=keys["model"],
            embedding=keys["embedding_model"],
            runtime=keys["llama_server"],
            threads=data["threads"],
        )
    notes = data["memory"].get("archive_notes", 0)
    if type(notes) is not int or notes not in (0, len(ARCHIVE)):
        raise ValueError("invalid archive size")
    return dict(source=source, transport=transport, native=native, archive_notes=notes, **models)


def _duration(n):
    return type(n) in (int, float) and math.isfinite(n) and n > 0


def checked_memory(data, profile):
    m = data["memory"]
    group, rows, batches = m["group"], m["rows"], m["batches"]
    if group not in SETS or m["fixture_sha256"] != SETS[group][-1]:
        raise ValueError("unrecognized case set")
    if not isinstance(rows, list) or not isinstance(batches, list) or len(rows) != 2 * SETS[group][2]:
        raise ValueError("incomplete cases")
    for r in rows:
        if (
            type(r.get("attempt")) is not int
            or r["attempt"] != 1
            or r["test"] != SETS[group][1] + "/" + r["id"] + "_" + r["variant"]
            or type(r["jpeg_bytes"]) is not int
            or r["jpeg_bytes"] != 0
            or r["terminal"] not in ("succeeded", "failed")
            or not isinstance(r["output"], str)
            or len(r["output"]) > 20000
            or not isinstance(r["finish"], str)
            or not _duration(r["complete_ms"])
            or type(r["first_ms"]) not in (int, float)
            or not 0 <= r["first_ms"] <= r["complete_ms"]
        ):
            raise ValueError("invalid trial record")
        for field in ("input_tokens", "output_tokens"):
            n = r[field]
            if n is not None and (type(n) is not int or n < 0):
                raise ValueError("invalid token receipt")
        if r.get("not_dispatched", False) and (
            r["terminal"] != "failed"
            or r["output"]
            or r["evidence"]
            or r["first_ms"]
            or r["input_tokens"] is not None
            or r["output_tokens"] is not None
        ):
            raise ValueError("missing dispatch inconsistent with observed answer")
    # Recalculate every decision from the frozen key and the observed evidence.
    # Leave the originals intact and refuse to merge edited scores.
    checked = memory_report(
        group,
        [dict(r) for r in rows],
        batches,
        None,
        None,
        native=profile["native"],
        archive=bool(profile["archive_notes"]),
    )
    for raw, scored in zip(rows, checked["rows"], strict=True):
        for field in ("status", "supported", "snippets", "archive_snippets"):
            if type(raw.get(field)) is not type(scored.get(field)) or raw.get(field) != scored.get(
                field
            ):
                raise ValueError("decision mismatch")
        if (raw.get("failure_at") == "execution") != execution_failed(raw):
            raise ValueError("inconsistent terminal state")
    if m["summary"] != checked["summary"]:
        raise ValueError("summary does not match rescoring")
    return checked


def measures(rows, batches):
    result = paired_summary(rows, batches)
    for name in VARIANTS:
        part = [r for r in rows if r["variant"] == name]
        item = result[name]
        item["unsupported"] = sum(r["supported"] is False for r in part)
        item["available_missed"] = sum(r["supported"] is True and r["status"] != "pass" for r in part)
        item["archive_snippets"] = sum(r.get("archive_snippets", 0) for r in part)
        item["unanswered_with_snippets"] = sum(
            r["supported"] is None and bool(r["evidence"]) for r in part
        )
        tokens = (item["input_tokens"], item["output_tokens"])
        n = item["strict"]["n"]
        item["generation_tokens_per_pass"] = (
            round(sum(tokens) / n, 2) if n and None not in tokens else None
        )
        item["batches"] = len(batches) if name == "hybrid" else 0
        item["embedding_tokens"] = result["embedding_tokens"] if name == "hybrid" else 0
    return result


def _panel(row, batch):
    keys = (
        "status",
        "output",
        "evidence",
        "supported",
        "terminal",
        "finish",
        "route",
        "first_ms",
        "complete_ms",
        "input_tokens",
        "output_tokens",
        "archive_snippets",
    )
    return {**{k: row.get(k) for k in keys}, "failed": execution_failed(row), "embedding": batch}


def _stable(rounds, ids):
    out = {}
    for name in VARIANTS:
        by_case = [[rnd[key][name] for rnd in rounds] for key in ids]
        counts = [sum(p["status"] == "pass" for p in parts) for parts in by_case]
        out[name] = dict(
            every=rate(counts.count(len(rounds)), len(ids)),
            any=rate(sum(c > 0 for c in counts), len(ids)),
            variable=sum(0 < c < len(rounds) for c in counts),
            always_unsupported=[
                key
                for key, parts in zip(ids, by_case, strict=True)
                if all(p["supported"] is False for p in parts)
            ],
        )
    return out


def compare(groups_by_round):
    if not 1 <= len(groups_by_round) <= 20:
        raise ValueError("supply one to twenty rounds")
    profile, groups = None, None
    checksums, seen, rounds, metrics = [], set(), [], []
    for files in groups_by_round:
        if not files or len(files) > len(SETS):
            raise ValueError("supply one file per cohort")
        inputs = {}
        for src in files:
            document, digest = load_file(src)
            current = identity(document)
            if profile is None:
                profile = current
            if profile != current:
                raise ValueError("mixed revisions, models, transport or archive")
            block = checked_memory(document, profile)
            key = block["group"]
            # Different whitespace, an unrelated vision trial or a copied
            # report with another file name do not make a second trial.
            signature = hashlib.sha256(
                json.dumps(block["rows"], sort_keys=True, allow_nan=False).encode()
            ).digest()
            if key in inputs or signature in seen:
                raise ValueError("duplicated cohort or reused report")
            inputs[key] = (digest, block)
            seen.add(signature)
        order = [group for group in SETS if group in inputs]
        if groups is None:
            groups = order
        if order != groups:
            raise ValueError("all rounds must have the same cohorts")
        checksums.append({k: inputs[k][0] for k in order})
        rows, batches, pairs = [], [], {}
        for key in order:
            block = inputs[key][1]
            costs = {r["before_answer"]: r for r in block["batches"]}
            for i, r in enumerate(block["rows"]):
                pairs.setdefault(r["id"], {})[r["variant"]] = _panel(r, costs.get(i))
            rows.extend(block["rows"])
            batches.extend(block["batches"])
        metrics.append(measures(rows, batches))
        rounds.append(pairs)
    receipt = hashlib.sha256(json.dumps(checksums, sort_keys=True).encode("ascii")).hexdigest()
    # Balance the two display positions. Never let the scores or expected
    # answers influence which result is on the left.
    tasks = {case["id"]: dict(group=g, **case) for g in groups for case in cases_for(g)}
    items = []
    for index, rnd in enumerate(rounds, 1):
        keys = sorted(tasks, key=lambda k: hashlib.sha256(f"{receipt}/{index}/{k}".encode()).digest())
        first = set(keys[: len(keys) // 2])
        for key in tasks:
            items.append(
                dict(id=key, trial=index, left="default" if key in first else "hybrid", **rnd[key])
            )
    return dict(
        schema=1,
        receipt=receipt,
        inputs=checksums,
        profile=profile,
        groups=groups,
        tasks=tasks,
        items=items,
        rounds=metrics,
        stability=_stable(rounds, tasks),
    )


def assessment(report, ratings):
    if (
        not isinstance(ratings, dict)
        or set(ratings) - {"seen"} != {"schema", "receipt", "decisions"}
        or type(ratings["schema"]) is not int
        or ratings["schema"] != 1
        or ratings["receipt"] != report["receipt"]
        or not isinstance(ratings["decisions"], list)
    ):
        raise ValueError("ratings belong to another report")
    results = {}
    for row in report["items"]:
        for name in VARIANTS:
            results[(row["trial"], row["id"], name)] = row[name]
    seen = ratings.get("seen", [])
    keys = {str(item["trial"]) + "-" + item["id"] for item in report["items"]}
    if (
        not isinstance(seen, list)
        or any(not isinstance(k, str) or k not in keys for k in seen)
        or len(set(seen)) != len(seen)
    ):
        raise ValueError("invalid exposure history")
    template = dict(
        total=0,
        correct=0,
        incorrect=0,
        uncertain=0,
        review=0,
        review_correct=0,
        review_incorrect=0,
        true_pass=0,
        true_fail=0,
        false_pass=0,
        false_fail=0,
        unsupported_or_failed=0,
    )
    statistics = {
        group: {name: template.copy() for name in (*VARIANTS, "overall")}
        for group in ("before", "after")
    }
    for entry in ratings["decisions"]:
        if (
            not isinstance(entry, dict)
            or set(entry) != {"id", "trial", "variant", "rating", "revealed"}
            or type(entry["trial"]) is not int
            or type(entry["revealed"]) is not bool
            or entry["rating"] not in RATINGS
            or entry["variant"] not in VARIANTS
            or not isinstance(entry["id"], str)
        ):
            raise ValueError("invalid rating")
        key = (entry["trial"], entry["id"], entry["variant"])
        if key not in results:
            raise ValueError("duplicate or unknown answer")
        row = results.pop(key)
        group = statistics["after" if entry["revealed"] else "before"]
        for tally in (group[entry["variant"]], group["overall"]):
            tally["total"] += 1
            tally[entry["rating"]] += 1
            if entry["rating"] == "uncertain":
                continue
            if row["supported"] is False or row["failed"]:
                # Textual review cannot waive missing evidence or execution failure.
                tally["unsupported_or_failed"] += 1
            elif row["status"] in ("review", "grader_error"):
                tally["review"] += 1
                tally["review_" + entry["rating"]] += 1
            else:
                predicted = row["status"] == "pass"
                correct = entry["rating"] == "correct"
                tally[
                    ("true_" if predicted == correct else "false_") + ("pass" if predicted else "fail")
                ] += 1
    for group in statistics.values():
        for tally in group.values():
            hits = tally["true_pass"] + tally["true_fail"]
            total = hits + tally["false_pass"] + tally["false_fail"]
            tally.update(compared=total, agreement=hits / total if total else None)
    return dict(**statistics, unrated=len(results))


def page(data):
    template = Path(__file__).with_suffix(".html").read_text(encoding="utf-8")
    # No data-derived markup. JSON is inert and the renderer uses textContent.
    if template.count("__PAIRED_DATA__") != 1:
        raise ValueError("template mismatch")
    raw = json.dumps(data, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
    return template.replace(
        "__PAIRED_DATA__", raw.replace("&", r"\u0026").replace("<", r"\u003c").replace(">", r"\u003e")
    )
