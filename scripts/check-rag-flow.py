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
def companion(binary, temp, flags, *, preview_only=False, timeout=75):
    data = temp / "live"
    env = {key: os.environ[key] for key in ("SYSTEMROOT", "WINDIR") if key in os.environ}
    env.update(HOME=str(temp), USERPROFILE=str(temp), TEMP=str(temp), TMP=str(temp), TMPDIR=str(temp),
               PATH=os.defpath)
    if preview_only:
        env["ds-apikey"] = "synthetic-offline-preview-do-not-use"
    models = [] if preview_only else ["--ollama-local", "pa-eye:1"]
    args = [str(binary), "--listen", "127.0.0.1:0", "--data", str(data), *models, *flags]
    with subprocess.Popen(args, cwd=temp, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0)) as host:
        timer = threading.Timer(timeout, host.kill)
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


def preview_only(binary, rag_dir):
    """Default DeepSeek capabilities with a dummy key. No chat or generation request."""
    binary = binary.resolve(strict=True)
    defaults = ["deepseek/deepseek-flash", "deepseek/deepseek-v4-pro"]
    secret_profile = dict(kind="fact", importance=1, certainty="explicit", private=True, tags=[])
    old, updated = "青谷茶园清晨从南门入园。", "青谷茶园清晨改从西门入园。"
    question = "青谷茶园清晨从哪里进？"
    with tempfile.TemporaryDirectory(prefix="pa-preview-") as work:
        temp = Path(work)
        library = temp/"public"
        library.mkdir()
        (library/"museum.md").write_text("# 展馆\n只有展馆售卖雨衣。", encoding="utf-8")
        flags = ["--rag-dir", str(rag_dir.resolve(strict=True)), "--research-dir", str(library), "--research-index"]
        with companion(binary, temp, flags, preview_only=True) as phone:
            info = phone.call("GET", "/v1/info")["assistant"]
            require(info.get("chat_models") == defaults and info.get("indexed_models") == defaults and
                    info.get("memory_selection") and info.get("library_index"), "missing DeepSeek capabilities")
            for number in range(64):
                phone.call("POST", "/v2/memories", {"text": f"晚间散步路线从第{number+1}号楼出发。"})
            entry = phone.call("POST", "/v2/memories", {"text": old})
            hidden = "青谷茶园清晨从北门入园。"
            phone.call("POST", "/v2/memories", {"text": hidden, "profile": secret_profile})
            phone.call("POST", "/v2/memories", {"text": "青谷茶园可能从东门进。",
                       "profile": dict(secret_profile, private=False, certainty="tentative")})
            state = phone.call("GET", INDEX)
            require(state["eligible"] == state["passages"] == 65 and state["stored"] == 0,
                    "wrong eligible set or automatic build")

            def update(s):
                return phone.call("POST", INDEX+"/build", {"snapshot": s["snapshot"]})

            def query(s, status=200):
                return phone.call("POST", INDEX+"/lookup", dict(snapshot=s["snapshot"], q=question), status)

            one = update(state)
            require(one["indexed"] == 64 and not one["ready"] and one["corpus"] == state["corpus"],
                    "partial index reported as complete")
            query(one, 409)
            built = update(one)
            require(built["indexed"] == 65 and built["ready"] and built["corpus"] == state["corpus"],
                    "second batch did not complete")
            match = query(built)
            require(match["semantic"] and match["excerpts"][0] == old and hidden not in match["excerpts"],
                    "wrong local preview")
            path = "/v2/memories/" + entry["id"]
            changed = phone.call("PUT", path, {"version": entry["version"], "text": updated})
            query(built, 409)
            edited = phone.call("GET", INDEX)
            require(edited["indexed"] == edited["stored"] == 64 and not edited["ready"]
                    and edited["corpus"] != built["corpus"], "edit failed to invalidate exactly one passage")
            new = update(edited)
            match = query(new)
            require(match["semantic"] and match["excerpts"][0] == updated and old not in match["excerpts"],
                    "stale content in refreshed results")
            phone.call("PUT", path, {"version": changed["version"], "text": updated, "profile": secret_profile})
            query(new, 409)
            private = phone.call("GET", INDEX)
            require(private["ready"] and private["eligible"] == private["stored"] == private["indexed"] == 64,
                    "new private record retained its vector")
            remaining = query(private)
            require(remaining["semantic"] and all("茶园" not in s and "展馆" not in s for s in remaining["excerpts"]),
                    "private, tentative or library content crossed the preview boundary")
            require(not phone.call("GET", "/v1/snapshot")["chats"], "local previews created chat history")
            last = phone.call("POST", INDEX+"/clear", {"snapshot": private["snapshot"]})
            require(last["eligible"] == 64 and last["stored"] == 0, "clear damaged originals")
    return dict(configured=defaults, localPreview=True, libraryIsolated=True, batches=[64, 1], edits=1,
                staleOrPartialRejected=3, privateAfterEdit=True, remainingVectors=0, chats=0)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True, help="a trusted, locally built companion")
    parser.add_argument("--rag-dir", type=Path, help="real offline BGE installation instead of simulated vectors")
    parser.add_argument("--preview-only", action="store_true", help="test DeepSeek configuration with a dummy key and no chat")
    args = parser.parse_args()
    if args.preview_only and not args.rag_dir:
        parser.error("--preview-only requires --rag-dir")
    try:
        execute = preview_only if args.preview_only else run
        print(json.dumps(execute(args.binary, args.rag_dir), ensure_ascii=True))
    except CheckError as exc:
        parser.exit(1, "Check failed: " + str(exc) + "\n")
