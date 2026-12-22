#!/usr/bin/env python3
"""Check HTTPS stops before generation, delayed retries and the next turn on one paired conversation."""

import argparse
import json
from pathlib import Path
import runpy
import tempfile
import threading
import time
import uuid

from eval_deepseek import CheckError
from local_model_fixture import local_bridge

FLOW = runpy.run_path(str(Path(__file__).with_name("check-rag-flow.py")))
INDEX, EXACT, DOCS = (FLOW[key] for key in ("INDEX", "EXACT", "DOCS"))
require = FLOW["require"]
OLD = "河岸公园晨间活动集散路线是什么？"
KINDS = ("request", "record", "next_turn")


class PausingAnswerProbe(FLOW["Fixture"]):
    """Make cancellation during a dispatched vector request deterministic in the simulated route."""

    def __init__(self):
        super().__init__()
        self.waiting = threading.Event()
        self.release = threading.Event()
        self.finished = threading.Event()
        self.delayed = self.leaks = self.answers_seen = 0

    def respond(self, path, body):
        if (path == "/api/embed" and body.get("input") == [OLD] and body.get("truncate") is False
                and body.get("model") == "pa-rank:1"):
            self.delayed += 1
            self.waiting.set()
            try:
                if not self.release.wait(8):
                    raise TimeoutError("interruption probe was not released")
                yield {"model": "pa-rank:1", "embeddings": [[1.0, 0.0]]}
            finally:
                self.finished.set()
            return
        if (path == "/api/embed" and body.get("input") == [EXACT] and body.get("truncate") is False
                and body.get("model") == "pa-rank:1"):
            self.index_queries += 1
            yield {"model": "pa-rank:1", "embeddings": [[1.0, 0.0]]}
            return
        if path == "/api/chat":
            self.answers_seen += 1
            # Check the entire conversation, including previous messages.
            if OLD in json.dumps(body, ensure_ascii=False):
                self.leaks += 1
                raise ValueError("cancelled prompt reached the answering model")
        yield from super().respond(path, body)


def turn(snapshot, prompt, conversation=""):
    return dict(request_id=str(uuid.uuid4()), use_memory=True, memory_index=snapshot,
                conversation_id=conversation, prompt=prompt, model_id=FLOW["RECIPIENT"])


def check_cancelled(phone, item, old):
    require(item["request_id"] == old["request_id"] and item["status"] == "cancelled"
            and not item.get("recall_sources") and not item.get("output"), "old request was not safely cancelled")
    repeat = phone.call("POST", "/v1/chats", old, 202)
    require(repeat["id"] == item["id"] and repeat["status"] == "cancelled",
            "replaying a cancelled turn started it again")


def check_cycle(phone, probe, snapshot, real, kind):
    require(kind in KINDS, "unknown interruption")
    for marker in (probe.waiting, probe.release, probe.finished):
        marker.clear()
    old = turn(snapshot, OLD)
    pending = phone.call("POST", "/v1/chats", old, 202)
    chat = "/v1/chats/" + pending["id"]
    following = turn(snapshot, EXACT, pending["conversation_id"])
    if real:
        # Timing alone cannot locate the model's instruction pointer. The Go control
        # independently cancels after the worker's dispatch guard on the same model.
        time.sleep(.008)
    else:
        require(probe.waiting.wait(5), "no intercepted embedding request")
    try:
        require(phone.call("GET", chat)["status"] == "running", "first request was not in progress")
        start = time.perf_counter()
        if kind == "request":
            ack = phone.call("POST", "/v2/chat-stops", {"request_id": old["request_id"]})
            require(ack["accepted"] is True and ack["request_id"] == old["request_id"]
                    and ack["chat"]["id"] == pending["id"] and ack["chat"]["status"] == "cancelled",
                    "stop was not acknowledged")
        elif kind == "record":
            ack = phone.call("POST", chat + "/cancel")
            require(ack["id"] == pending["id"] and ack["status"] == "cancelled", "record was not cancelled")
        else:
            fresh = phone.call("POST", "/v1/chats", following, 202)
        acknowledged = time.perf_counter()
    finally:
        probe.release.set()
    if kind != "next_turn":
        fresh = phone.call("POST", "/v1/chats", following, 202)
    require(fresh["id"] != pending["id"] and fresh["conversation_id"] == pending["conversation_id"],
            "follow-up was not in the same conversation")
    # A delayed duplicate stop for the first request must not cancel the replacement.
    ack = phone.call("POST", "/v2/chat-stops", {"request_id": old["request_id"]})
    require(ack["chat"]["id"] == pending["id"] and ack["chat"]["status"] == "cancelled",
            "late stop lost its original request scope")
    while fresh["status"] in ("queued", "running") and time.perf_counter() < start+12:
        time.sleep(.01)
        fresh = phone.call("GET", "/v1/chats/" + fresh["id"])
    elapsed = time.perf_counter() - start
    route = "indexed_reranked" if real else "indexed_hybrid"
    require(fresh["status"] == "succeeded" and fresh["output"] == "最早从南门入园"
            and fresh["recall_route"] == route and phone.call("GET", INDEX+"/sources/"+fresh["id"])[0] == DOCS[0],
            "follow-up lost its own evidence or fell back")
    require(real or probe.finished.wait(2), "late vector reply did not finish")
    check_cancelled(phone, phone.call("GET", chat), old)
    return dict(method=kind, ackMs=round((acknowledged-start)*1000, 3), followUpMs=round(elapsed*1000, 3),
                route=route)


def run(binary, rag_dir, rounds=1):
    require(type(rounds) is int and 1 <= rounds <= 5, "use 1 to 5 rounds")
    real = rag_dir is not None
    flags = (["--rag-dir", str(rag_dir.resolve(strict=True))] if real else
             ["--ollama-embedding", "pa-rank:1", "--rag-ollama"])
    probe, observations = PausingAnswerProbe(), []
    with (tempfile.TemporaryDirectory(prefix="pa-stop-") as work, local_bridge(probe.respond),
          FLOW["companion"](binary.resolve(strict=True), Path(work), flags) as phone):
        docs = list(DOCS)
        if real:
            docs.extend(f"河岸公园第{i}组。" + "晨间活动可沿着河流步行，集合地点标有彩色旗帜。" * 9
                        for i in range(8))
        for text in docs:
            phone.call("POST", "/v2/memories", {"text": text})
        state = phone.call("GET", INDEX)
        built = phone.call("POST", INDEX+"/build", {"snapshot": state["snapshot"]})
        require(built["ready"] and built["indexed"] == len(docs), "incomplete synthetic index")
        early = turn(built["snapshot"], OLD)
        ack = phone.call("POST", "/v2/chat-stops", {"request_id": early["request_id"]})
        require(ack["accepted"] is True and ack["chat"] is None, "stop ahead of submit was not accepted")
        phone.call("POST", "/v1/chats", early, 409)
        for _ in range(rounds):
            for kind in KINDS:
                observations.append(check_cycle(phone, probe, built["snapshot"], real, kind))
        require(phone.call("GET", INDEX) == built, "index was modified")
    require(probe.leaks == 0 and probe.index_answers == probe.answers_seen == len(observations)
            and probe.delayed == probe.index_queries == (0 if real else len(observations))
            and probe.index_batches == (0 if real else 1), "unexpected answer or missing cancellation")
    return dict(realIndex=real, earlyStopRejectedLateSubmit=True, cancelled=len(observations),
                simulatedAnswers=probe.answers_seen, cancelledPromptsDelivered=probe.leaks, cases=observations)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--rag-dir", type=Path, help="verified BGE installation instead of held synthetic embeddings")
    parser.add_argument("--rounds", type=int, default=1)
    args = parser.parse_args()
    try:
        print(json.dumps(run(args.binary, args.rag_dir, args.rounds), indent=2))
    except CheckError as exc:
        parser.exit(1, "Check failed: " + str(exc) + "\n")
