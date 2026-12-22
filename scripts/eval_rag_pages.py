"""Measure explicitly browsable context on the fixed CMRC subset. No chat or answer generation.

The evaluator plays a reader who already knows which note and direction to pick.
This is an upper bound on access, separate from retrieval quality. See docs/V011_TRANSFER.md.
"""

import argparse
import hashlib
import json
from pathlib import Path
import re
import tempfile
import time

import eval_rag_transfer as long
from eval_rag_selection import require
from verify_rag import canonical, load

BASE = Path(__file__).resolve().parents[1] / "docs/evaluations/v011-long-windows.json"


def direction(q, groups):
    """Pick the nearest annotated position in an already visible, unambiguous source."""
    for i, group in enumerate(groups):
        if len(group) != 1 or group[0][0] != q.origin:
            continue
        _, start, end = group[0]
        if any(start <= a and b <= end for a, b in q.spans):
            return None
        a, b = min(q.spans, key=lambda ab: (max(start - ab[0], ab[1] - end), ab))
        return i, -1 if a < start else 1
    return None


def one_page(texts, q, group, response, delta, part, count):
    require(set(response) == {"positions", "ms"} and long.finite(response["ms"]) and response["ms"] > 0,
            "invalid page receipt")
    positions = response["positions"]
    long.decode_piece(texts, positions, 240)
    require(len(positions) == 1 and positions[0][0] == q.origin == group[0][0], "wrong or ambiguous source")
    old, current = group[0], positions[0]
    require(0 <= part + delta < count and all((current[k] - old[k]) * delta > 0 for k in (1, 2)),
            "page moved outside the note or in the wrong direction")
    left, right = (old, current) if delta == 1 else (current, old)
    # CMRC has no whitespace-only passages. An exact overlap or a trimmed
    # subset is expected when visiting immediately adjacent 240-rune slices.
    require(0 <= left[2] - right[1] <= 32, "invalid adjacent passage overlap")
    return any(current[1] <= a and b <= current[2] for a, b in q.spans)


def position(pos):
    require(set(pos) == {"part", "count"} and type(pos["part"]) is int and type(pos["count"]) is int and
            0 <= pos["part"] < pos["count"] <= 4096, "invalid page bounds")
    return pos["part"], pos["count"]


def visit(phone, pace, texts, q, snapshot, preview):
    payload = dict(q=q.query, snapshot=snapshot)
    menu = phone.call("POST", long.INDEX + "/lookup", payload)
    groups = [long.coordinates(texts, t) for t in menu["excerpts"]]
    choices, places = menu["choices"], menu["positions"]
    require(menu["snapshot"] == snapshot and menu["semantic"] and groups == preview["spans"] and
            len(places) == len(groups) == len(choices) == len(set(choices)) and
            all(re.fullmatch("[0-9a-f]{64}", c) for c in choices), "changed initial preview")
    for pos in places:
        position(pos)
    pick = direction(q, groups)
    if pick is None:
        return []
    i, delta = pick
    group, token = groups[i], choices[i]
    part, count = position(places[i])
    trace = [places[i]]
    seen = set(choices)
    while 0 <= part + delta < count:
        pace.wait()
        start = time.perf_counter()
        new = phone.call("POST", long.INDEX + "/neighbor", dict(payload, **{"from": token}, step=delta))
        ms = round((time.perf_counter() - start) * 1000, 3)
        require(set(new) == {"from", "snapshot", "choice", "position", "excerpt"} and
                new["from"] == token and new["snapshot"] == snapshot and
                position(new["position"]) == (part + delta, count) and new["choice"] not in seen and
                re.fullmatch("[0-9a-f]{64}", new["choice"]), "stale or invalid neighbor")
        receipt = dict(positions=long.coordinates(texts, new["excerpt"]), ms=ms)
        trace.append(receipt)
        if one_page(texts, q, group, receipt, delta, part, count):
            break
        part += delta
        token, group = new["choice"], receipt["positions"]
        seen.add(token)
    return trace


def collect(binary, rag_dir, texts, questions, previous):
    probe = long.DeliveryProbe()
    rows = []
    flags = ["--rag-dir", str(rag_dir.resolve(strict=True))]
    binary = binary.resolve(strict=True)
    sha = hashlib.sha256(binary.read_bytes()).hexdigest()
    with tempfile.TemporaryDirectory(prefix="pa-pages-") as work, long.local_bridge(probe.respond):
        with long.FLOW["companion"](binary, Path(work), flags, timeout=2400) as phone:
            state = long.build(phone, texts)
            require(state["passages"] == previous["passages"], "changed chunking")
            pace, pages = long.Pace(2.15), long.Pace(2.15)
            for i, q in enumerate(questions):
                pace.wait()
                rows.append(visit(phone, pages, texts, q, state["snapshot"], previous["rows"][i]["preview"]))
                if (i + 1) % 20 == 0:
                    print("Checked", i + 1, flush=True)
            require(phone.call("GET", long.INDEX) == state and not phone.call("GET", "/v1/snapshot")["chats"],
                    "changed index or unexpected chat")
        require(not (probe.count() or probe.index_queries or probe.index_batches or probe.rankings),
                "unexpected model request")
    return dict(schema=1, sample=long.SAMPLE, binarySha256=sha, calls=probe.count(), rows=rows)


def summarize(observed, texts, questions, previous):
    require(set(observed) == {"schema", "sample", "binarySha256", "calls", "rows"} and
            type(observed["schema"]) is int and observed["schema"] == 1 and observed["sample"] == long.SAMPLE and
            re.fullmatch("[0-9a-f]{64}", observed["binarySha256"]) and
            type(observed["calls"]) is int and observed["calls"] == 0 and
            type(observed["rows"]) is list and len(observed["rows"]) == len(questions), "bad browsing record")
    gained, times, touched = [], [], 0
    initial = 0
    for i, (trace, q, before) in enumerate(zip(observed["rows"], questions, previous["rows"], strict=True)):
        preview = before["preview"]
        initial += long.grade(texts, q, preview, "preview")["span"]
        groups = preview["spans"]
        pick = direction(q, groups)
        require(type(trace) is list and bool(trace) == (pick is not None), "incorrect choice to turn a page")
        if pick is None:
            continue
        touched += 1
        slot, delta = pick
        group = groups[slot]
        part, count = position(trace[0])
        # The first and last pages must also agree with their source offsets.
        def check_bounds():
            _, a, b = group[0]
            source = texts[q.origin]
            require((part == 0) == (not source[:a].strip()) and
                    (part == count - 1) == (not source[b:].strip()), "inconsistent source boundary")

        check_bounds()
        found = False
        for page in trace[1:]:
            require(not found, "unexpected extra read")
            found = one_page(texts, q, group, page, delta, part, count)
            group = page["positions"]
            times.append(page["ms"])
            part += delta
            check_bounds()
        require(found or not 0 <= part + delta < count, "stopped early without a complete span")
        if found:
            gained.append(i)
    return dict(initial=initial, reached=initial+len(gained), notes=touched, gained=gained, turns=len(times),
                p50=long.percentile(times, .5) if times else None, p95=long.percentile(times, .95) if times else None,
                answerCalls=observed["calls"])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--dataset", required=True, type=Path)
    p.add_argument("--binary", type=Path)
    p.add_argument("--rag-dir", type=Path)
    action = p.add_mutually_exclusive_group(required=True)
    action.add_argument("--output", type=Path)
    action.add_argument("--replay", type=Path)
    args = p.parse_args()
    if args.output and (not args.binary or not args.rag_dir or args.output.exists() or not args.output.parent.is_dir()):
        p.error("live check requires --binary, --rag-dir and an unused output file")
    if args.replay and args.rag_dir:
        p.error("replay does not require BGE")
    texts, questions = long.dataset(args.dataset)
    previous, _ = long.validated(BASE, texts, questions)
    if args.output:
        record = collect(args.binary, args.rag_dir, texts, questions, previous)
        stats = summarize(record, texts, questions, previous)
        with args.output.open("x", encoding="utf-8", newline="\n") as out:
            out.write(canonical(dict(record=record, summary=stats)) + "\n")
    else:
        saved = load(args.replay)
        require(set(saved) == {"record", "summary"}, "unknown sections")
        stats = summarize(saved["record"], texts, questions, previous)
        require(canonical(saved["summary"]) == canonical(stats), "summary mismatch")
        if args.binary:
            require(hashlib.sha256(args.binary.read_bytes()).hexdigest() == saved["record"]["binarySha256"],
                    "different companion binary")
    print("Manual reading upper bound", stats)


if __name__ == "__main__":
    main()
