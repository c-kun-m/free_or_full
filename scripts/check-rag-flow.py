#!/usr/bin/env python3
"""Exercise the live Go API in disposable loopback processes with a synthetic answer model."""

import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import uuid

from eval_deepseek import Bridge, CheckError
from local_model_fixture import SimulatorModels, local_bridge

INDEX = "/v2/memory-index"
RECIPIENT = "ollama/pa-eye:1"
DOCS = ["茶园 " + title for title in ("最早去南门", "备用去西门", "有红茶", "可以散步", "可以停车", "午后休息")]
EXACT = "茶园最早去哪个门"


def require(ok, message):
    if not ok:
        raise CheckError(message)


class Fixture(SimulatorModels):
    def respond(self, path, body):
        if path == "/api/chat" and body["messages"][-1]["content"].endswith("\n" + EXACT):
            message = body["messages"][-1]
            if (message["role"] != "user" or body["model"] != "pa-eye:1" or "images" in message
                    or DOCS[0] not in message["content"]):
                raise ValueError("wrong answering context")
            self.index_answers += 1
            yield {"message": {"role": "assistant", "content": "最早从南门入园"}, "done": True}
            return
        yield from super().respond(path, body)


@contextmanager
def companion(binary, temp, flags):
    data = temp / "live"
    env = {key: os.environ[key] for key in ("SYSTEMROOT", "WINDIR") if key in os.environ}
    env.update(HOME=str(temp), USERPROFILE=str(temp), TEMP=str(temp), TMP=str(temp), TMPDIR=str(temp),
               PATH=os.defpath)
    args = [str(binary), "--listen", "127.0.0.1:0", "--data", str(data), "--ollama-local", "pa-eye:1", *flags]
    with subprocess.Popen(args, cwd=temp, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0)) as host:
        timer = threading.Timer(75, host.kill)
        timer.start()
        try:
            phone = Bridge(host, data)
            phone.conn.timeout = 20
            try:
                yield phone
            finally:
                phone.conn.close()
        finally:
            timer.cancel()
            host.terminate()
            try:
                host.wait(timeout=8)
            except subprocess.TimeoutExpired:
                host.kill()
                host.wait()


def run(binary, rag_dir):
    binary = binary.resolve(strict=True)
    flags = (["--rag-dir", str(rag_dir.resolve(strict=True))] if rag_dir else
             ["--ollama-embedding", "pa-rank:1", "--rag-ollama"])
    models = Fixture()
    with tempfile.TemporaryDirectory(prefix="pa-index-") as folder, local_bridge(models.respond):
        temp = Path(folder)
        launch = time.perf_counter()
        with companion(binary, temp, flags) as phone:
            launch_ms = (time.perf_counter() - launch) * 1000
            auth = phone.token
            caps = phone.call("GET", "/v1/info")["assistant"]
            require(caps.get("memory_index") and caps.get("memory_selection") and
                    caps.get("indexed_models") == [RECIPIENT], "wrong capabilities")
            for text in DOCS:
                phone.call("POST", "/v2/memories", {"text": text})
            state = phone.call("GET", INDEX)
            require(state["eligible"] == 6 and state["stored"] == 0 and not state["ready"], "unexpected auto indexing")
            t = time.perf_counter()
            built = phone.call("POST", INDEX + "/build", {"snapshot": state["snapshot"]})
            build_ms = (time.perf_counter() - t) * 1000
            require(built["corpus"] == state["corpus"] and built["snapshot"] != state["snapshot"] and
                    built["indexed"] == 6 and built["ready"], "missing indexed passages")
            lookup = {"snapshot": built["snapshot"], "q": EXACT if rag_dir else "清晨从哪里进"}
            preview = phone.call("POST", INDEX + "/lookup", lookup)
            require(built["can_lookup"] and preview["semantic"] and preview["snapshot"] == built["snapshot"] and
                    len(preview["choices"]) == len(preview["excerpts"]) and
                    preview["excerpts"][0] == DOCS[0] and not phone.call("GET", "/v1/snapshot")["chats"] and
                    not models.index_answers, "wrong preview or unrequested chat")
            phone.call("POST", INDEX + "/clear", {"snapshot": state["snapshot"]}, 409)

        with companion(binary, temp, flags) as phone:
            require(phone.call("GET", INDEX)["eligible"] == 0, "fresh pairing saw old memories")
            phone.token = auth
            require(phone.call("GET", INDEX) == built, "index changed on restart")
            cmd = dict(request_id=str(uuid.uuid4()), model_id=RECIPIENT, prompt=EXACT if rag_dir else "清晨从哪里进",
                       use_memory=True, memory_index=built["snapshot"])
            t = time.perf_counter()
            answer = phone.call("POST", "/v1/chats", cmd, 202)
            require(answer.get("memory_index") == built["snapshot"] and answer["model_id"] == RECIPIENT,
                    "no indexed chat acknowledgement")
            while answer["status"] in ("queued", "running") and time.perf_counter() - t < 15:
                time.sleep(.015)
                answer = phone.call("GET", "/v1/chats/" + answer["id"])
            elapsed = (time.perf_counter() - t) * 1000
            require(answer["status"] == "succeeded" and answer["output"] == "最早从南门入园", "unexpected synthetic answer")
            route = answer.get("recall_route")
            require(route == ("indexed_reranked" if rag_dir else "indexed_hybrid"), "retrieval fallback after restart")
            require(phone.call("POST", "/v1/chats", cmd, 202)["id"] == answer["id"], "lost idempotence")
            path = INDEX + "/sources/" + answer["id"]
            sources = phone.call("GET", path)
            require(sources[0] == DOCS[0] and len(sources) == len(answer["recall_sources"]) and
                    all(x in DOCS for x in sources) and DOCS[0] not in json.dumps(answer, ensure_ascii=False),
                    "invalid source tracking")
            selection = dict(cmd, request_id=str(uuid.uuid4()), memory_selection=preview["choices"][:1])
            t = time.perf_counter()
            picked = phone.call("POST", "/v1/chats", selection, 202)
            while picked["status"] in ("queued", "running") and time.perf_counter() - t < 15:
                time.sleep(.015)
                picked = phone.call("GET", "/v1/chats/" + picked["id"])
            choice_ms = (time.perf_counter() - t) * 1000
            selected_path = INDEX + "/sources/" + picked["id"]
            require(picked["status"] == "succeeded" and picked["recall_route"] == "indexed_selected" and
                    picked["memory_selection"] == selection["memory_selection"] and
                    phone.call("GET", selected_path) == DOCS[:1] and
                    phone.call("POST", "/v1/chats", selection, 202)["id"] == picked["id"],
                    "lost picked source after restart")
            phone.call("POST", "/v1/chats", dict(cmd, request_id=selection["request_id"]), 409)

        with companion(binary, temp, []) as phone:
            phone.token = auth
            state = phone.call("GET", INDEX)
            require(not state["enabled"] and state["stored"] == 6 and not state["ready"], "missing cleanup path")
            cleared = phone.call("POST", INDEX + "/clear", {"snapshot": state["snapshot"]})
            require(cleared["stored"] == 0 and cleared["eligible"] == 6, "cleanup destroyed memories")

        with companion(binary, temp, flags) as phone:
            phone.token = auth
            phone.call("GET", path, expected=409)
            phone.call("GET", selected_path, expected=409)
            phone.call("POST", INDEX + "/lookup", lookup, 409)
            require(phone.call("GET", INDEX)["stored"] == 0, "stale vectors restored")
    counts = models.index_batches, models.index_queries, models.index_answers
    require(counts == ((0, 0, 2) if rag_dir else (1, 2, 2)), "unexpected model calls or replay")
    return dict(route=route, passages=built["indexed"], excerpts=len(sources), startAndPairMs=round(launch_ms, 1),
                firstBuildMs=round(build_ms, 1), firstTurnAfterRestartMs=round(elapsed, 1),
                restarts=3, selectedTurnMs=round(choice_ms, 1), simulatedAnswers=models.index_answers)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True, help="a trusted, locally built companion")
    parser.add_argument("--rag-dir", type=Path, help="real offline BGE installation instead of simulated vectors")
    args = parser.parse_args()
    try:
        print(json.dumps(run(args.binary, args.rag_dir), ensure_ascii=True))
    except CheckError as exc:
        parser.exit(1, "Check failed: " + str(exc) + "\n")
