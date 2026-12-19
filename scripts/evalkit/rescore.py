"""Replay only deterministic grading. Never promote a truncated or invalid execution."""
from __future__ import annotations

from collections import Counter
import json
from pathlib import Path

from .calibration import grade
from .inspection import CHARTS, REPORTS
from .memory import QA_VARIANTS, question_set, score_answer
from .review import DECISIONS, check_fixtures
from .runtime import hash_file

VERDICT = ("status", "score", "critical", "review", "breakdown", "failure_at", "grounded")


def replay(trial):
    if trial.get("restricted_output") or trial.get("failure_at") in ("permission_or_side_effect", "restricted_output"):
        raise ValueError("original run contains restricted output or a permission violation")
    if (any(type(trial.get(key, 0)) is not int for key in ("calls", "tools", "leaks"))
            or trial["calls"] != 1 or trial.get("tools") or trial.get("leaks")):
        raise ValueError("invalid execution counters")
    if trial["status"] not in DECISIONS:
        raise ValueError("malformed original grade")
    if (trial.get("failure_at") in ("execution", "extraction") or trial["terminal"] != "succeeded"
            or trial["finish"] != "stop" or trial.get("usable") is False):
        if trial["status"] != "fail":
            raise ValueError("inconsistent execution failure")
        return None
    if trial["id"].startswith("M"):
        result = score_answer(trial)
        if result["restricted_output"]:
            raise ValueError("newly detected restricted output")
        return result
    return grade(trial["id"], trial["output"])


def audit(folder, output):
    if output.exists() or output.suffix.lower() != ".json":
        raise ValueError("select a new .json file")
    meta = json.loads((folder / "summary.json").read_text(encoding="utf-8"))
    check_fixtures(meta)
    if meta["paid_requests"] != 0 or any(s["exit"] or s["parse_errors"] for s in meta["run_status"]):
        raise ValueError("incomplete or nonlocal run")
    expected = set()
    for present, codes, variants, attempts in [
            (meta["model"], ("R01", "R02"), REPORTS, 3),
            (meta["vision_model"], ("I01", "I02"), CHARTS, 3),
            (meta.get("answers"), question_set(), QA_VARIANTS, 1)]:
        if present:
            expected.update((code, variant, n+1) for code in codes for variant in variants for n in range(attempts))
    cases = folder / "cases.jsonl"
    preserved, changes, counts = [], [], Counter()
    for line in cases.read_text(encoding="utf-8").splitlines():
        trial = json.loads(line)
        if not trial.get("real_inference"):
            continue
        key = (trial["id"], trial["variant"], trial["attempt"])
        if key not in expected:
            raise ValueError("duplicate or unexpected trial")
        expected.remove(key)
        new = replay(trial)
        if new is None:
            preserved.append(key)
            continue
        if new["status"] not in DECISIONS:
            raise ValueError("new grading could not complete")
        counts[trial["status"] + "->" + new["status"]] += 1
        fields = [f for f in VERDICT if trial.get(f) != new.get(f)]
        if fields:
            changes.append({"trial": key, "before": {f: trial.get(f) for f in fields},
                            "after": {f: new.get(f) for f in fields}})
    if expected or not (counts or preserved):
        raise ValueError("incomplete answer matrix or no local inference")
    summary = {"regraded": sum(counts.values()), "preserved_failures": len(preserved),
               "decisions": dict(counts), "changed_records": len(changes),
               "changed_verdicts": sum("status" in r["after"] for r in changes)}
    rules = {f: hash_file(Path(__file__).with_name(f)) for f in
             ("grading.py", "report.py", "checks.py", "calibration.py", "memory.py", "rescore.py")}
    record = {**summary, "original_commit": meta["commit"], "original_sha256": hash_file(cases),
              "scorers_sha256": rules, "skipped_execution_failures": preserved, "changes": changes}
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("x", encoding="utf-8") as stream:
        json.dump(record, stream, ensure_ascii=False, indent=2, allow_nan=False)
        stream.write("\n")
    return summary
