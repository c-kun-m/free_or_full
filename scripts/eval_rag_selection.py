"""Measure what an ideal reader could select through the phone API. No cloud calls or real chat model."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import runpy
import tempfile
import threading
import time
import uuid

from eval_deepseek import CheckError
from eval_rag import FRESH, FRESH_SHA, positions, prompt_prefix, references
from local_model_fixture import SimulatorModels, local_bridge

FLOW = runpy.run_path(str(Path(__file__).with_name("check-rag-flow.py")))
INDEX, MODEL, require = (FLOW[key] for key in ("INDEX", "RECIPIENT", "require"))
RESULT = "已核对所选原文。"


class Envelope(SimulatorModels):
    """Only the final envelope is inspected. The service receives no reference labels."""

    def __init__(self):
        super().__init__()
        self.received = []
        self.lock = threading.Lock()

    def respond(self, path, body):
        if path != "/api/chat":
            yield from super().respond(path, body)
            return
        with self.lock:
            self.received.append(body)
        yield {"message": {"role": "assistant", "content": RESULT}, "done": True}

    def count(self):
        with self.lock:
            return len(self.received)

    def check(self, index, query, chosen, notes):
        with self.lock:
            require(len(self.received) == index + 1, "unexpected number of answer requests")
            body = self.received[index]
        messages = body["messages"]
        require(body["model"] == "pa-eye:1" and body["stream"] is True and
                len(messages) in (1, 2) and (len(messages) == 1 or messages[0]["role"] == "system") and
                not any(m.get("images") for m in messages), "unexpected conversation or tool input")
        expected = prompt_prefix(chosen, "indexed") + query
        require(messages[-1]["role"] == "user" and messages[-1]["content"] == expected,
                "wrong question, extra source, or changed selection order")
        rest = dict(body, messages=messages[:-1] + [dict(messages[-1], content="")])
        other_text = json.dumps(rest, ensure_ascii=False)
        require(not any(text in other_text for text in notes), "unexpected source outside the selected prompt")


def choose(refs, case):
    # Model a reader who recognizes all the required passages, and skips
    # sending if even one of them is unavailable. Preserve the displayed order.
    positions(refs, case.notes, 4)
    if not case.required or not set(case.required) <= set(refs):
        return []
    return [i for i in refs if i in case.required]


def select_and_send(phone, probe, snapshot, question, case, sent):
    result = phone.call("POST", INDEX + "/lookup", dict(q=question, snapshot=snapshot))
    texts, keys = result["excerpts"], result.get("choices", [])
    require(result["semantic"] and result["snapshot"] == snapshot and len(keys) == len(texts) == len(set(keys)) and
            all(re.fullmatch("[0-9a-f]{64}", k) for k in keys), "invalid lookup response")
    require(probe.count() == sent and all(t in case.notes for t in texts), "unexpected chat or unknown source")
    refs = [case.notes.index(t) for t in texts]
    chosen = choose(refs, case)
    if not chosen:
        return dict(menu=refs, sent=[], calls=0)
    picks = [keys[refs.index(i)] for i in chosen]
    cmd = dict(request_id=str(uuid.uuid4()), model_id=MODEL, prompt=question, use_memory=True,
               memory_index=snapshot, memory_selection=picks)
    answer = phone.call("POST", "/v1/chats", cmd, 202)
    deadline = time.monotonic() + 10
    while answer["status"] in ("queued", "running") and time.monotonic() < deadline:
        time.sleep(.015)
        answer = phone.call("GET", "/v1/chats/" + answer["id"])
    require(answer["status"] == "succeeded" and answer["output"] == RESULT and
            answer["recall_route"] == "indexed_selected" and answer["memory_index"] == snapshot and
            answer["memory_selection"] == picks and len(answer["recall_sources"]) == len(picks),
            "selection not honored")
    actual = phone.call("GET", INDEX + "/sources/" + answer["id"])
    require(actual == [case.notes[i] for i in chosen], "source readback differed from the selection")
    require(phone.call("POST", "/v1/chats", cmd, 202)["id"] == answer["id"], "retry created another answer")
    probe.check(sent, question, actual, case.notes)
    return dict(menu=refs, sent=[case.notes.index(t) for t in actual], calls=1)


def summarize(receipts):
    cases = references("fresh")
    require(set(receipts) == set(cases), "expected every question exactly once")
    counts = dict(questions=len(cases), answerable=0, multi=0, noAnswerWithMenu=0, selected=0,
                  multiSelected=0, sources=0, calls=0)
    for key, case in cases.items():
        row = receipts[key]
        require(set(row) == {"menu", "sent", "calls"}, "unexpected measurement fields")
        positions(row["sent"], case.notes, 4)
        chosen = choose(row["menu"], case)
        require(row["sent"] == chosen and type(row["calls"]) is int and row["calls"] == int(bool(chosen)),
                "incorrect source, missing delivery, or repeated call")
        counts["answerable"] += bool(case.required)
        counts["multi"] += len(case.required) == 2
        counts["noAnswerWithMenu"] += bool(row["menu"]) and not case.required
        counts["selected"] += bool(chosen)
        counts["multiSelected"] += len(chosen) == 2
        counts["sources"] += len(chosen)
        counts["calls"] += row["calls"]
    return counts


def replay(path, binary=None, *, check_frozen=False):
    from verify_rag import DEFAULT, canonical, load, verify

    record = load(path)
    require(set(record) == {"schema", "binarySha256", "questionsSha256", "results", "receipts"} and
            type(record["schema"]) is int and record["schema"] == 1 and record["questionsSha256"] == FRESH_SHA and
            re.fullmatch("[0-9a-f]{64}", record["binarySha256"]), "unexpected selection record")
    if binary:
        require(record["binarySha256"] == hashlib.sha256(binary.read_bytes()).hexdigest(),
                "different companion binary")
    rows = record["receipts"]
    result = summarize(rows)
    require(canonical(result) == canonical(record["results"]), "selection totals changed")
    if check_frozen:
        verify(DEFAULT)
        scale = load(DEFAULT / "after.json")
        menus = {r["id"]: r["preview"]["refs"] for r in scale["run"]["events"]
                 if r.get("name") == "84-0" and "preview" in r}
        require(menus == {k: row["menu"] for k, row in rows.items()},
                "API preview differs from the frozen lookup, check the model and source order")
    return result


def run(binary, directory):
    cases = references("fresh")
    data = json.loads(FRESH.read_bytes())
    probe = Envelope()
    rows, sent = {}, 0
    flags = ["--rag-dir", str(directory.resolve(strict=True))]
    binary = binary.resolve(strict=True)
    digest = hashlib.sha256(binary.read_bytes()).hexdigest()
    with tempfile.TemporaryDirectory(prefix="pa-picks-") as work, local_bridge(probe.respond):
        with FLOW["companion"](binary, Path(work), flags, timeout=300) as phone:
            for note in data["notes"]:
                phone.call("POST", "/v2/memories", {"text": note})
            state = phone.call("GET", INDEX)
            require(state["eligible"] == 84 and not state["ready"], "unexpected initial corpus")
            for size in (64, 84):
                state = phone.call("POST", INDEX + "/build", dict(snapshot=state["snapshot"]))
                require(state["indexed"] == size and state["ready"] == (size == 84), "wrong index size")
            next_lookup = 0
            for q in data["questions"]:
                # The production API permits 30 previews/minute. Use a single
                # paired process with ordinary limits, including during retries.
                time.sleep(max(0, next_lookup - time.monotonic()))
                next_lookup = time.monotonic() + 2.1
                key = "fresh/" + q["id"]
                row = select_and_send(phone, probe, state["snapshot"], q["query"], cases[key], sent)
                sent += row["calls"]
                rows[key] = row
            require(phone.call("GET", INDEX) == state, "preview changed the eligible corpus")
        require(probe.count() == sent and not (probe.index_queries or probe.index_batches or probe.rankings),
                "unexpected inference request")
    return dict(schema=1, binarySha256=digest, questionsSha256=FRESH_SHA, results=summarize(rows), receipts=rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, help="trusted executable to run, or check by digest during replay")
    parser.add_argument("--rag-dir", type=Path)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--output", type=Path, help="new JSON file with synthetic source indices only")
    group.add_argument("--replay", type=Path, help="validate a completed run without contacting any service")
    parser.add_argument("--check-frozen", action="store_true", help="also match all 84 ordered menus during replay")
    args = parser.parse_args()
    if args.replay and args.rag_dir:
        parser.error("replay does not need a model")
    if args.output and (not args.binary or not args.rag_dir or args.check_frozen):
        parser.error("live measurement needs --binary and --rag-dir, use --check-frozen with --replay")
    if args.output and (args.output.exists() or not args.output.parent.is_dir()):
        parser.error("choose a new file in an existing directory")
    try:
        if args.replay:
            print("Verified selection", replay(args.replay, args.binary, check_frozen=args.check_frozen))
            return
        result = run(args.binary, args.rag_dir)
    except (ValueError, CheckError) as exc:
        parser.exit(1, "Selection check failed: " + str(exc) + "\n")
    with args.output.open("x", encoding="utf8", newline="\n") as f:
        f.write(json.dumps(result, indent=2) + "\n")
    print("Ideal selection, synthetic answers only", result["results"])


if __name__ == "__main__":
    main()
