"""Measure retrieval of the annotated source spans from a public Chinese reading corpus.

Uses only the pinned CMRC 2018 development file (Cui et al., 2019, CC BY-SA 4.0).
See docs/V011_TRANSFER.md for attribution, selection rules and limitations. No answer model or API key.
"""

import argparse
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path
import re
import tempfile
import threading
import time
import uuid

from eval_deepseek import CheckError
from eval_rag import finite, percentile, prompt_prefix
from eval_rag_selection import Envelope, FLOW, INDEX, MODEL, RESULT, require
from local_model_fixture import local_bridge

CORPUS = "e9ff74231f05c230c6fa88b84441ee334d97234cbb610991cd94b82db00c7f1f"
SAMPLE = "2f524b9fe6fb1e704f2766e88a618830882aaa97740d4a148cba1556bc22b065"
MODES = ("baseline", "preview", "indexed")
ROUTES = {"indexed_reranked", "indexed_hybrid", "indexed_fallback"}
N = 200


@dataclass(frozen=True)
class Question:
    query: str
    origin: int
    spans: tuple


def spans(text, answers):
    return tuple(sorted({(a["answer_start"], a["answer_start"] + len(a["text"])) for a in answers
                         if a["text"].strip() and type(a["answer_start"]) is int and a["answer_start"] >= 0
                         and text.startswith(a["text"], a["answer_start"])}))


def dataset(path):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size == 3299139, "wrong dataset")
    raw = path.read_bytes()
    require(hashlib.sha256(raw).hexdigest() == CORPUS, "unexpected dataset digest")
    items = [p for article in json.loads(raw)["data"] for p in article["paragraphs"]]
    texts = [p["context"] for p in items]
    questions = {}
    for i, paragraph in enumerate(items):
        for q in paragraph["qas"]:
            offsets = spans(texts[i], q["answers"])
            if offsets:
                questions[q["id"]] = Question(q["question"], i, offsets)
    require(len(texts) == len(set(texts)) == 848 and len(questions) == 3216, "unexpected data structure")
    ids, used = [], set()
    for key in sorted(questions, key=lambda k: hashlib.sha256(("pa-v011-long/" + k).encode()).digest()):
        item = questions[key]
        if item.origin not in used:
            ids.append(key)
            used.add(item.origin)
            if len(ids) == N:
                break
    require(len(ids) == N and hashlib.sha256("\n".join(ids).encode()).hexdigest() == SAMPLE,
            "changed evaluation questions")
    return texts, [questions[k] for k in ids]


def coordinates(texts, excerpt):
    require(isinstance(excerpt, str) and 0 < len(excerpt) <= 300, "invalid excerpt")
    found = []
    for i, doc in enumerate(texts):
        start = doc.find(excerpt)
        while start >= 0:
            found.append([i, start, start + len(excerpt)])
            start = doc.find(excerpt, start + 1)
    require(found, "missing source")
    return found


def read_prompt(body, mode, question):
    messages = body["messages"]
    require(body["model"] == "pa-eye:1" and body["stream"] is True and len(messages) in (1, 2) and
            (len(messages) == 1 or messages[0]["role"] == "system") and messages[-1]["role"] == "user" and
            not any(m.get("images") for m in messages), "unexpected answering context")
    actual = messages[-1]["content"]
    if actual == prompt_prefix([], mode) + question:
        return []
    _, separator, payload = actual.partition("\n")
    require(separator and payload.startswith("["), "missing evidence")
    snippets, _ = json.JSONDecoder().raw_decode(payload)
    require(isinstance(snippets, list) and 0 < len(snippets) <= 4 and
            all(isinstance(t, str) and t for t in snippets) and actual == prompt_prefix(snippets, mode) + question,
            "unexpected prompt format")
    return snippets


class Pace:
    """Spread work over ordinary production quotas, even after the machine wakes."""

    def __init__(self, seconds):
        self.period = seconds
        self.next = 0

    def wait(self):
        time.sleep(max(0, self.next - time.monotonic()))
        self.next = time.monotonic() + self.period


class DeliveryProbe(Envelope):
    """Signal receipt instead of repeatedly polling the gateway throughout CPU inference."""

    def __init__(self):
        super().__init__()
        self.arrived = threading.Event()

    def respond(self, path, body):
        for reply in super().respond(path, body):
            if path == "/api/chat":
                self.arrived.set()
            yield reply


def completion(phone, probe, answer):
    if answer["status"] in ("queued", "running"):
        probe.arrived.wait(8)
    # At most 12 status reads per chat, including unexpected slow commits.
    for pause in (.012, .03, .06, .12, *([.25] * 8)):
        if answer["status"] not in ("queued", "running"):
            break
        time.sleep(pause)
        answer = phone.call("GET", "/v1/chats/" + answer["id"])
    return answer


def build(phone, texts):
    writes = Pace(.30)
    for i, text in enumerate(texts, 1):
        writes.wait()
        note = phone.call("POST", "/v2/memories", {"text": text})
        require(note["text"] == text, "changed source")
        if i % 100 == 0:
            print("Loaded", i, flush=True)
    state = phone.call("GET", INDEX)
    require(state["eligible"] == len(texts) and not state["overflow"] and state["stored"] == 0,
            "incomplete initial corpus")
    builds = Pace(5.15)
    while not state["ready"]:
        builds.wait()
        previous = state
        state = phone.call("POST", INDEX + "/build", {"snapshot": previous["snapshot"]})
        require(state["corpus"] == previous["corpus"] and
                state["indexed"] == min(previous["indexed"] + 64, state["passages"]), "incomplete batch")
        if state["indexed"] % 320 == 0 or state["ready"]:
            print("Indexed", state["indexed"], "of", state["passages"], flush=True)
    return state


def turn(phone, probe, texts, snapshot, question, mode):
    before = probe.count()
    token = str(uuid.uuid4())
    start = time.perf_counter()
    if mode == "preview":
        answer = phone.call("POST", INDEX + "/lookup", dict(q=question, snapshot=snapshot))
        duration = time.perf_counter() - start
        require(answer["snapshot"] == snapshot and before == probe.count(), "preview caused generation")
        route = "semantic" if answer["semantic"] else "fallback"
        excerpts = answer["excerpts"]
    else:
        cmd = dict(request_id=token, model_id=MODEL, prompt=question, use_memory=True)
        if mode == "indexed":
            cmd["memory_index"] = snapshot
        probe.arrived.clear()
        answer = completion(phone, probe, phone.call("POST", "/v1/chats", cmd, 202))
        duration = time.perf_counter() - start
        require(answer["status"] == "succeeded" and answer["output"] == RESULT and probe.count() == before + 1,
                "failed or unexpected generation")
        excerpts = read_prompt(probe.received[before], mode, question)
        route = answer.get("recall_route", "")
        if mode == "indexed" and excerpts:
            require(phone.call("GET", INDEX + "/sources/" + answer["id"]) == excerpts, "changed source readback")
    return dict(spans=[coordinates(texts, t) for t in excerpts], route=route,
                calls=probe.count() - before, ms=round(duration * 1000, 3))


def collect(binary, directory, texts, questions):
    probe = DeliveryProbe()
    rows = []
    binary = binary.resolve(strict=True)
    flags = ["--rag-dir", str(directory.resolve(strict=True))]
    digest = hashlib.sha256(binary.read_bytes()).hexdigest()
    with tempfile.TemporaryDirectory(prefix="pa-long-") as work, local_bridge(probe.respond):
        with FLOW["companion"](binary, Path(work), flags, timeout=2100) as phone:
            state = build(phone, texts)
            pace = Pace(2.15)
            for i, question in enumerate(questions):
                pace.wait()
                # Alternate the two chat modes; preview always happens first
                # so consecutive preview requests stay below the lookup quota.
                modes = ("baseline", "indexed") if i % 2 == 0 else ("indexed", "baseline")
                rows.append({k: turn(phone, probe, texts, state["snapshot"], question, k)
                             for k in ("preview", *modes)})
                if (i + 1) % 20 == 0:
                    print("Checked", i + 1, flush=True)
            require(phone.call("GET", INDEX) == state, "changed evaluation corpus")
        require(probe.count() == 2 * len(questions) and
                not (probe.index_queries or probe.index_batches or probe.rankings), "wrong model counts")
    return dict(schema=1, dataset=CORPUS, sample=SAMPLE, binarySha256=digest, passages=state["passages"], rows=rows)



def decode_piece(texts, positions, limit):
    require(type(positions) is list and positions, "missing coordinates")
    first = positions[0]
    require(type(first) is list and len(first) == 3 and all(type(i) is int for i in first),
            "invalid coordinates")
    i, start, end = first
    require(0 <= i < len(texts) and 0 <= start < end <= len(texts[i]) and end - start <= limit,
            "invalid passage bounds")
    text = texts[i][start:end]
    require(all(type(p) is list and len(p) == 3 and all(type(j) is int for j in p) for p in positions) and
            positions == coordinates(texts, text), "missing or incorrect alternative coordinates")
    return text


def grade(texts, q, item, mode):
    """An ambiguous string must support the result at every possible position."""
    require(set(item) == {"spans", "route", "calls", "ms"} and type(item["spans"]) is list and
            len(item["spans"]) <= 4 and finite(item["ms"]) and item["ms"] > 0 and
            type(item["calls"]) is int and item["calls"] == int(mode != "preview"), "unexpected receipt")
    snippets = item["spans"]
    route = item["route"]
    if mode == "baseline":
        require(route == "", "unexpected ordinary route")
    elif mode == "preview":
        require(route in ("semantic", "fallback"), "unexpected lookup route")
    else:
        require(mode == "indexed" and route in {r + ("" if snippets else "_empty") for r in ROUTES},
                "unexpected indexed route")
    texts_sent = [decode_piece(texts, group, 300 if mode == "baseline" else 240) for group in snippets]
    require(len(texts_sent) == len(set(texts_sent)), "repeated excerpt")
    doc, match = [], []
    for options in snippets:
        correct = all(origin == q.origin for origin, _, _ in options)
        doc.append(correct)
        match.append(correct and all(any(start <= a and b <= end for a, b in q.spans)
                                     for _, start, end in options))
    require(sum(doc) <= 1, "same article repeated")
    return dict(article=int(any(doc)), first=int(bool(match) and match[0]), span=int(any(match)),
                extra=len(doc) - sum(doc), empty=int(not snippets), ambiguous=sum(len(s) > 1 for s in snippets),
                fallback=int("fallback" in route), fragments=len(doc),
                characters=0 if mode == "preview" else len(prompt_prefix(texts_sent, mode)))


def summarize(record, texts, questions):
    require(set(record) == {"schema", "dataset", "sample", "binarySha256", "passages", "rows"} and
            type(record["schema"]) is int and record["schema"] == 1 and record["dataset"] == CORPUS and
            record["sample"] == SAMPLE and re.fullmatch("[0-9a-f]{64}", record["binarySha256"]) and
            type(record["passages"]) is int and len(texts) < record["passages"] <= 4096 and
            type(record["rows"]) is list and len(record["rows"]) == len(questions) == N and
            all(set(row) == set(MODES) for row in record["rows"]), "missing or unpaired trials")
    rows = record["rows"]
    results, correct = {}, {}
    tail = {i for i, q in enumerate(questions) if all(a >= 300 for a, _ in q.spans)}
    for mode in MODES:
        scores = [grade(texts, question, row[mode], mode)
                  for question, row in zip(questions, rows, strict=True)]
        totals = {k: sum(s[k] for s in scores) for k in scores[0]}
        times = [r[mode]["ms"] for r in rows]
        results[mode] = dict(**totals, p50=percentile(times, .5), p95=percentile(times, .95),
                             calls=sum(r[mode]["calls"] for r in rows))
        correct[mode] = {i for i, score in enumerate(scores) if score["span"]}
        results[mode]["lateSpan"] = len(tail & correct[mode])
    paired = {mode: dict(gained=sorted(correct[mode] - correct["baseline"]),
                         lost=sorted(correct["baseline"] - correct[mode])) for mode in ("preview", "indexed")}
    return dict(articles=len(texts), questions=N, late=len(tail), passages=record["passages"],
                binarySha256=record["binarySha256"], modes=results, paired=paired)


def count_tokens(rows, texts, questions, encode):
    from eval_rag_tokens import input_deltas

    raw = {i: encode(q.query) for i, q in enumerate(questions)}
    full = {"baseline": {}, "indexed": {}}
    for i, (row, question) in enumerate(zip(rows, questions, strict=True)):
        for mode in full:
            limit = 300 if mode == "baseline" else 240
            evidence = [decode_piece(texts, group, limit) for group in row[mode]["spans"]]
            full[mode][i] = encode(prompt_prefix(evidence, mode) + question.query)
    return input_deltas(raw, full)


def validated(path, texts, questions):
    from verify_rag import canonical, load

    saved = load(path)
    require(set(saved) == {"record", "summary"}, "unexpected bundle")
    stats = summarize(saved["record"], texts, questions)
    require(canonical(saved["summary"]) == canonical(stats), "summary differs from observed positions")
    return saved["record"], stats


def compare(previous, current):
    """Compare ordered excerpts, keeping every timeout visible in the overall counts."""
    before, after = previous["rows"], current["rows"]
    require(previous["passages"] == current["passages"], "inconsistent corpus segmentation")
    result = {}
    for mode in MODES:
        changed, stable_changes, recovered, regressed = [], [], [], []
        comparable = 0
        for i, (a, b) in enumerate(zip(before, after, strict=True)):
            left, right = a[mode], b[mode]
            was = "fallback" in left["route"]
            now = "fallback" in right["route"]
            if was and not now:
                recovered.append(i)
            if now and not was:
                regressed.append(i)
            if not was and not now:
                comparable += 1
            if left["spans"] != right["spans"]:
                changed.append(i)
                if not was and not now:
                    stable_changes.append(i)
        result[mode] = dict(changed=changed, bothNormal=comparable, changedBothNormal=stable_changes,
                            recovered=recovered, newFallback=regressed)
    return result


def replay(path, texts, questions, binary=None, tokenizer=None, previous=None):
    record, stats = validated(path, texts, questions)
    if binary is not None:
        require(hashlib.sha256(binary.read_bytes()).hexdigest() == stats["binarySha256"], "different companion binary")
    if tokenizer:
        from eval_rag_tokens import counter
        stats["tokens"] = count_tokens(record["rows"], texts, questions, counter(tokenizer))
    if previous:
        old, _ = validated(previous, texts, questions)
        stats["comparison"] = compare(old, record)
    return stats


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dataset", type=Path, required=True, help="pinned public cmrc2018_dev.json file")
    parser.add_argument("--binary", type=Path, help="trusted desktop program to run, or verify by digest on replay")
    parser.add_argument("--rag-dir", type=Path, help="installed BGE files for live measurement only")
    parser.add_argument("--tokenizer", type=Path, help="also estimate token totals on replay using the pinned tokenizer")
    parser.add_argument("--previous", type=Path, help="compare ordered excerpts against a prior validated replay")
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--output", type=Path, help="new JSON file for a live benchmark (roughly 15 minutes)")
    action.add_argument("--replay", type=Path, help="recompute from saved passage coordinates only")
    args = parser.parse_args()
    if args.output and (not args.binary or not args.rag_dir or args.output.exists() or not args.output.parent.is_dir()):
        parser.error("live run needs --binary, --rag-dir and an unused output filename")
    if (args.tokenizer or args.previous) and not args.replay:
        parser.error("use --tokenizer and --previous only with --replay")
    if args.replay and args.rag_dir:
        parser.error("replay does not load models")
    try:
        texts, questions = dataset(args.dataset)
        if args.replay:
            stats = replay(args.replay, texts, questions, args.binary, args.tokenizer, args.previous)
        else:
            data = collect(args.binary, args.rag_dir, texts, [q.query for q in questions])
            stats = summarize(data, texts, questions)
            with args.output.open("x", encoding="utf-8", newline="\n") as out:
                json.dump(dict(record=data, summary=stats), out, allow_nan=False, separators=(",", ":"))
                out.write("\n")
    except (CheckError, ValueError, KeyError, TypeError, OSError) as exc:
        parser.exit(1, "Transfer check failed (" + type(exc).__name__ + ")\n")
    print("Public CMRC development subset, retrieval only", stats["questions"], "questions")
    for mode in MODES:
        print(mode, stats["modes"][mode])
    if "tokens" in stats:
        print("Offline token estimate", stats["tokens"])
    if "comparison" in stats:
        print("Ordered passage changes (zero-based)", stats["comparison"])


if __name__ == "__main__":
    main()
