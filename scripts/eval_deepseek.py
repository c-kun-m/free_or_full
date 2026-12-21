#!/usr/bin/env python3
"""Bounded foreground checks against the actual companion. Never scheduled or retried."""
import argparse
import base64
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from contextlib import contextmanager, nullcontext

from evalkit.calibration import grade
from evalkit.chart_audit import audit_chart

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "backend/internal/harness/testdata/eval"
FLASH = "deepseek/deepseek-flash"
PRO = "deepseek/deepseek-v4-pro"
DIGEST = {
    "panel-a.jpg": "0f02f096f826196fb4b4f3e7fded500b919a8671bf926bf4a5a954b32e3ebbd6",
    "panel-b.jpg": "8f611ff76a5eae6d868b94dcaaed524a3df19f4c228a5db7250220e51c1ecbe8",
    "brief.json": "ec6c0ada859a5e0c8fc63b32de83d0b99972bad95ea22738cbc4abe209476278",
}
CHART = ("请根据材料用中文回答。支出最高的是哪一类，金额是多少？它比交通多多少？"
         "列出依据，保留单位。能知道买了什么具体商品吗？如果某个数字不可读，"
         "请说明能比较到什么程度，不要猜测精确值。")


class CheckError(Exception):
    """Only local, non-sensitive diagnostics are allowed here."""


def fixture(name):
    raw = (FIXTURES / name).read_bytes()
    if name == "brief.json":
        raw = raw.replace(b"\r\n", b"\n")
    if hashlib.sha256(raw).hexdigest() != DIGEST[name]:
        raise CheckError("fixture digest changed; no request sent")
    return raw


def environment():
    names = ("DEEPSEEK_API_KEY", "ds-apikey")
    # Read the same user/machine fallback as the Windows launcher, without
    # mutating the parent or printing a value / putting it in argv.
    pair = next(((k, os.environ[k].strip()) for k in names if os.environ.get(k, "").strip()), None)
    if pair is None and sys.platform == "win32":
        import winreg
        for hive, path in ((winreg.HKEY_CURRENT_USER, r"Environment"),
                           (winreg.HKEY_LOCAL_MACHINE, r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment")):
            for name in names:
                try:
                    with winreg.OpenKey(hive, path) as key:
                        value, _ = winreg.QueryValueEx(key, name)
                    if isinstance(value, str) and value.strip():
                        pair = (name, value.strip())
                        break
                except OSError:
                    continue
            if pair:
                break
    if pair is None:
        raise CheckError("set DEEPSEEK_API_KEY or ds-apikey on the desktop")
    env = {k: v for k, v in os.environ.items() if k.upper() in {
        "SYSTEMROOT", "WINDIR", "TEMP", "TMP", "TMPDIR", "USERPROFILE", "HOME", "LOCALAPPDATA", "APPDATA"}}
    env[pair[0]] = pair[1]
    return env


def failure(row):
    # Map only known local faults; do not print provider or server text.
    codes = {"已达到模型输出": "length limit", "模型未完整": "incomplete response",
             "模型响应超时": "timeout", "模型服务余额": "insufficient funds", "模型服务限流": "rate limit",
             "模型授权失败": "authorization", "模型连接或响应异常": "invalid response or network"}
    message = row.get("error")
    reason = next((v for k, v in codes.items() if isinstance(message, str) and message.startswith(k)), "unfinished")
    counts = [row.get(k) for k in ("input_tokens", "output_tokens")]
    usage = "/".join(str(n) for n in counts) if all(type(n) is int and n > 0 for n in counts) else "unknown"
    return CheckError(f"turn failed ({reason}); usage {usage}; no retry")


class Bridge:
    def __init__(self, process, directory):
        banner = {}
        for _ in range(24):
            line = process.stdout.readline(1024).decode("utf-8").strip()
            if not line:
                break
            name, _, value = line.partition(": ")
            if name.startswith("Pairing code (one use"):
                banner["code"] = value
            elif name == "TLS certificate SHA-256":
                banner["pin"] = value
            elif name == "Address":
                match = re.fullmatch(r"https://127\.0\.0\.1:(\d+)", value)
                if match:
                    banner["port"] = int(match[1])
                break
        if set(banner) != {"code", "pin", "port"}:
            raise CheckError("companion did not start on an isolated loopback port")
        pem = (Path(directory) / "live-identity.pem").read_text("ascii")
        cert = re.search(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", pem, re.S)
        if not cert or hashlib.sha256(ssl.PEM_cert_to_DER_cert(cert[0])).hexdigest() != banner["pin"]:
            raise CheckError("loopback certificate fingerprint mismatch")
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.load_verify_locations(cadata=cert[0] + "\n")
        self.conn = http.client.HTTPSConnection("127.0.0.1", banner["port"], context=ctx, timeout=8)
        self.token = ""
        self.token = self.call("POST", "/v1/pairings/claim", {"name": "Synthetic eval", "code": banner["code"]}, 201)["token"]

    def call(self, method, route, data=None, expected=200):
        headers = {"Content-Type": "application/json"}
        if self.token:
            headers["Authorization"] = "Bearer " + self.token
        self.conn.request(method, route, json.dumps(data, ensure_ascii=False).encode() if data else None, headers)
        response = self.conn.getresponse()
        body = response.read(1 << 20)
        if response.status != expected:
            raise CheckError(f"loopback {method} {route.split('/')[2]} returned {response.status}")
        return json.loads(body)

    def check(self, vision):
        info = self.call("GET", "/v1/info")["assistant"]
        if (info.get("demo") is not False or info.get("recommended_model") != FLASH or
                sorted(info.get("chat_models", [])) != sorted([FLASH, PRO]) or
                info.get("vision_models", []) != ([FLASH] if vision else []) or info.get("embedding_model")):
            raise CheckError("unexpected desktop capabilities")

    def run(self, model, prompt, *, image=None, conversation="", memory=False):
        body = {"request_id": uuid.uuid4().hex, "prompt": prompt, "model_id": model}
        route = "/v1/chats"
        if image:
            route = "/v2/image-chats"
            body.update(jpeg=base64.b64encode(image).decode("ascii"), cloud_consent=True)
        if memory:
            body.update(use_memory=True)
        if conversation:
            body.update(conversation_id=conversation)
        start = time.monotonic()
        row = self.call("POST", route, body, 202)
        first = None
        while True:
            now = time.monotonic()
            if row.get("output", "").strip() and first is None:
                first = round((now-start)*1000)
            if row["status"] == "succeeded":
                break
            if row["status"] not in ("queued", "running"):
                raise failure(row)
            if now-start > 90:
                self.call("POST", "/v1/chats/" + row["id"] + "/cancel", {})
                raise CheckError("turn deadline reached; no retry")
            time.sleep(.075)
            row = self.call("GET", "/v1/chats/" + row["id"])
        if first is None or row.get("model_id") != model or row.get("request_id") != body["request_id"]:
            raise CheckError("empty answer or mismatched turn")
        result = {"first_visible_ms": first, "complete_ms": round((now-start)*1000), "model": model}
        for name in ("input_tokens", "output_tokens"):
            value = row.get(name)
            if type(value) is not int or value <= 0:
                raise CheckError("missing verified usage (unknown, not zero); no retry")
            result[name] = value
        return result, row["output"], row["conversation_id"]


@contextmanager
def companion(exe, vision):
    with tempfile.TemporaryDirectory(prefix="deepseek-eval-") as temp:
        args = [str(exe.resolve(strict=True)), "--listen", "127.0.0.1:0", "--data", temp]
        if vision:
            args.append("--deepseek-vision")
        with subprocess.Popen(args, env=environment(), cwd=temp, stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as child:
            watchdog = threading.Timer(15, child.kill)
            watchdog.start()
            try:
                bridge = Bridge(child, temp)
                watchdog.cancel()
                try:
                    bridge.check(vision)
                    yield bridge
                finally:
                    bridge.conn.close()
            finally:
                watchdog.cancel()
                if child.poll() is None:
                    child.terminate()
                child.wait(timeout=10)


CASES = ("T01", "R01", "R02", "M01", "I01", "I02", "P01")


def plan(cases, maximum):
    if not cases or len(set(cases)) != len(cases) or not set(cases) <= set(CASES):
        raise CheckError("choose unique supported case IDs")
    if maximum < len(cases) or maximum > len(CASES):
        raise CheckError("call limit must cover the plan and be at most seven")
    if "R02" in cases and ("R01" not in cases or cases.index("R02") < cases.index("R01")):
        raise CheckError("R02 is a follow-up and must come after R01")
    brief = json.loads(fixture("brief.json"))
    prompts = {item["id"]: item["prompt"] for item in brief["questions"]}
    report = "\n".join([brief["guide"], brief["material"], prompts["R01"]])
    prompts.update(T01="Reply only with the digits 317.", R01=report, P01=report,
                   M01="蓝桥书会本周读什么书？只回答书名，不要解释。", I01=CHART, I02=CHART)
    charts = {"I01": "panel-a.jpg", "I02": "panel-b.jpg"}
    return [(case, PRO if case == "P01" else FLASH, prompts[case],
             fixture(charts[case]) if case in charts else None) for case in cases]


def evaluate(case, answer):
    if case in ("M01", "T01"):
        text = answer.strip()
        ok = text == "317" if case == "T01" else text.rstrip("。") in ("晴港", "《晴港》")
        return {"status": "pass" if ok else "fail", "score": 100 if ok else 0}
    primary = grade("R01" if case == "P01" else case, answer)
    if case in ("I01", "I02"):
        second = audit_chart(case, answer)
        status = max([primary["status"], second["status"]], key=("pass", "review", "fail", "grader_error").index)
        return {"status": status, "registered": primary, "second_read": second}
    return primary


def measure(bridge, jobs, maximum, include_answers, rows=None):
    if rows is None:
        rows = []
    thread = ""
    for case, model, prompt, image in jobs:
        if len(rows) >= maximum:
            raise CheckError("call limit reached")
        if case == "M01":
            bridge.call("POST", "/v2/memories", {"text": "蓝桥书会本周读的书名是《晴港》。"})
            bridge.call("POST", "/v2/memories", {"text": "蓝桥书会本周读的书名是《雾桥》。",
                        "profile": {"kind": "fact", "certainty": "explicit", "private": True}})
        item, answer, conversation = bridge.run(model, prompt, image=image, memory=case == "M01",
                                                 conversation=thread if case == "R02" else "")
        if case == "R01":
            thread = conversation
        if case == "R02" and (not thread or thread != conversation):
            raise CheckError("follow-up did not use the first conversation")
        item.update(case=case, assessment=evaluate(case, answer))
        if include_answers:
            # Explicit opt-in to inspect synthetic answers only, never raw API/bridge records.
            item["answer"] = answer
        rows.append(item)
        print(f'{case}: {item["assessment"]["status"]}, first {item["first_visible_ms"]} ms, '
              f'total {item["complete_ms"]} ms, usage {item["input_tokens"]}/{item["output_tokens"]}',
              flush=True)
    return rows


def main():
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--live", action="store_true", help="send the selected synthetic prompts to DeepSeek (paid)")
    parser.add_argument("--executable", type=Path, help="trusted local assistant executable, required with --live")
    parser.add_argument("--cases", nargs="+", choices=CASES, default=["T01"],
                        help="I01/I02 enable cloud pictures for this temporary host. P01 enables one Pro call.")
    parser.add_argument("--max-calls", type=int, default=1)
    parser.add_argument("--out", type=Path, help="write a new local JSON report, never overwrite")
    parser.add_argument("--include-answers", action="store_true", help="include synthetic answers in --out for manual review")
    args = parser.parse_args()
    jobs = plan(args.cases, args.max_calls)
    print("Plan:", ", ".join(f"{c} ({m})" for c, m, _, _ in jobs), flush=True)
    if not args.live:
        print("Dry run only. No model or key accessed.")
        return 0
    if not args.executable or (args.include_answers and not args.out):
        raise CheckError("--live needs --executable; --include-answers needs --out")
    if args.out and (args.out.exists() or not args.out.parent.is_dir()):
        raise CheckError("choose a new report path in an existing directory")
    # Open exclusively before any billed work. Preserve the preceding complete
    # receipts if a later turn fails. Never silently retry a partial experiment.
    rows = []
    with (args.out.open("x", encoding="utf-8") if args.out else nullcontext()) as report:
        try:
            with companion(args.executable, any(job[3] for job in jobs)) as bridge:
                measure(bridge, jobs, args.max_calls, args.include_answers, rows)
        finally:
            if report:
                json.dump({"format": "deepseek-foreground-1", "poll_ms": 75, "cases": args.cases,
                           "complete": len(rows) == len(jobs), "rows": rows}, report, ensure_ascii=False, indent=2)
    return 0 if all(r["assessment"]["status"] == "pass" for r in rows) else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except CheckError as exc:
        sys.exit(str(exc))
    except (OSError, ValueError, KeyError, TypeError, http.client.HTTPException, subprocess.SubprocessError) as exc:
        sys.exit(f"evaluation stopped ({type(exc).__name__}); no retry")
