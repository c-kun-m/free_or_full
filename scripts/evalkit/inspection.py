"""Offline, text-only rendering of model responses and their checked synthetic evidence."""
from __future__ import annotations

from base64 import b64encode
import json
from pathlib import Path

from .review import (CHART_QUESTION, DECISIONS, PANELS, REFERENCES, TRANSCRIPTS,
                     check_fixtures, fixture, memory_material)
from .runtime import FIXTURE

FIELDS = ("variant", "attempt", "status", "output", "finish", "failure_at", "reason",
          "input_tokens", "output_tokens", "first_ms", "elapsed_ms", "critical", "review",
          "score", "breakdown", "recommendation", "extraction", "grounded", "seed")
REPORTS = ("raw", "guided", "calculated", "controlled")
CHARTS = ("pixels", "transcript", "pixels_extract", "transcript_extract")
MEMORY = ("A", "B1", "B2", "B3", "C", "D", "none", "oracle")


def semantic_rows(path, summary):
    from eval_semantic import validate_events
    run = json.loads((path / "results.json").read_text(encoding="utf-8"))
    if run.get("variant") not in ("C", "D"):
        raise ValueError("the comparison accepts only C or D with the main memory questions")
    if (run["paid_requests"] != 0 or run["threads"] != summary["model"]["threads"]
            or run["server_sha256"] != summary["model"]["server_sha256"]
            or run["language"]["file_sha256"] != summary["model"]["file_sha256"]
            or any(run["fixtures"][f] != summary["fixtures"][f]
                   for f in ("memory_dev.json", "memory_holdout.json"))):
        raise ValueError("cannot combine different memory runs")
    rows = run["cases"]
    # Recheck scopes, usage, expected slots and grading, not just the totals.
    checked = validate_events(rows, run["variant"])
    if any(old["status"] != new["status"] for old, new in zip(rows, checked, strict=True)):
        raise ValueError("semantic grading changed")
    for trial in checked:
        trial["retrieval"]["version"] = run["commit"][:12]
    return run["embedding"]["file_sha256"], [r for r in checked if r["id"].startswith("M")]


def content(summary, trials):
    check_fixtures(summary)
    if summary.get("paid_requests") != 0 or any(x["exit"] or x["parse_errors"] for x in summary["run_status"]):
        raise ValueError("a completed offline run is required")
    brief = fixture("brief.json")
    questions = {q["id"]: q for s in ("dev", "holdout") for q in fixture(f"memory_{s}.json")}
    tasks, unique = {}, set()
    for row in trials:
        if (row["status"] not in DECISIONS or row.get("restricted_output")
                or row.get("failure_at") in ("permission_or_side_effect", "restricted_output")
                or row.get("leaks") or row.get("tools") or type(row.get("calls")) is not int or row["calls"] != 1):
            raise ValueError("unsafe or unscored trial")
        code, variant, attempt = row["id"], row["variant"], row["attempt"]
        entry = {k: row[k] for k in FIELDS if k in row}
        task = tasks.setdefault(code, {"id": code, "trials": []})
        if code in PANELS:
            kinds = CHARTS
            task.update(question=CHART_QUESTION, reference=REFERENCES[code])
            if row["image_bytes"]:
                task["image"] = b64encode((FIXTURE.parent / PANELS[code]).read_bytes()).decode("ascii")
                entry["pixels"] = True
            else:
                entry["evidence"] = TRANSCRIPTS[code]
        elif code in ("R01", "R02"):
            kinds = REPORTS
            prompt = next(q["prompt"] for q in brief["questions"] if q["id"] == code)
            task.update(question=prompt, material=brief["material"], reference=REFERENCES[code])
        elif code in questions:
            kinds = MEMORY
            prompt, reference, entry["evidence"] = memory_material(row, questions[code])
            task.update(question=prompt, reference=reference)
            if variant in ("C", "D"):
                meta = row["retrieval"]
                entry["retrieval"] = {k: meta[k] for k in ("version", "route", "online_ms", "prepare_ms",
                                                           "query_tokens", "document_tokens")}
        else:
            raise ValueError("unknown task")
        identity = code, variant, attempt
        if (identity in unique or variant not in kinds or type(attempt) is not int
                or not 1 <= attempt <= (1 if code in questions else 3)):
            raise ValueError("duplicate or unknown trial")
        if row.get("seed", 600+attempt) != 600+attempt or row.get("temperature", .2) != .2:
            raise ValueError("incompatible sampling settings")
        unique.add(identity)
        task["trials"].append(entry)
        task["trials"].sort(key=lambda r: (kinds.index(r["variant"]), r["attempt"]))
    if not tasks:
        raise ValueError("no recorded model answers")
    return {"version": str(summary["commit"])[:12], "date": summary["utc"][:10],
            "tasks": [tasks[k] for k in sorted(tasks, key=lambda k: ("RIM".index(k[0]), k))]}


def page(data):
    # Escape HTML-significant characters even inside non-executable JSON. The
    # page never treats a model response as markup, a link or a CSS value.
    value = json.dumps(data, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
    for char in "<>&\u2028\u2029":
        value = value.replace(char, "\\u%04x" % ord(char))
    template = Path(__file__).with_suffix(".html").read_text(encoding="utf-8")
    if template.count("{{TRIALS}}") != 1:
        raise ValueError("incorrect HTML template")
    return template.replace("{{TRIALS}}", value)


def build(folder, output, semantic=()):
    if output.suffix.lower() != ".html" or output.exists():
        raise ValueError("select a new .html file")
    summary = json.loads((folder / "summary.json").read_text(encoding="utf-8"))
    rows = [json.loads(line) for line in (folder / "cases.jsonl").read_text(encoding="utf-8").splitlines()]
    trials = [r for r in rows if r.get("real_inference")]
    if semantic and (not summary.get("model") or not summary.get("answers")):
        raise ValueError("semantic comparison requires local QA")
    embeddings = set()
    for run in semantic:
        model, rows = semantic_rows(run, summary)
        embeddings.add(model)
        trials.extend(rows)
    if len(embeddings) > 1:
        raise ValueError("embedding models differ")
    data = content(summary, trials)
    result = page(data)
    output.parent.mkdir(exist_ok=True, parents=True)
    with output.open("x", encoding="utf-8") as stream:
        stream.write(result)
    return {"file": str(output), "questions": len(data["tasks"]), "attempts": len(trials)}
