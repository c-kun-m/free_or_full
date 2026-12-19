"""Send three fixed synthetic prompts through a packaged Go host and a temporary local model."""
import argparse
import json
import math
from pathlib import Path
from statistics import median
import subprocess

from evalkit.runtime import ROOT, clean_env, hash_file, local_server, source_revision

TIMES = ("upstream_ms", "delivery_ms", "first_ms", "complete_ms")
IDS = ("L01", "L02", "L03")


def check_batch(rows):
    if [r["id"] for r in rows] != list(IDS):
        raise ValueError("missing or duplicate model trial")
    for row in rows:
        for name in TIMES:
            x = row[name]
            if type(x) not in (int, float) or not math.isfinite(x) or x <= 0:
                raise ValueError(f"invalid {name}")
        for name in ("versions", "reads", "input_tokens", "output_tokens"):
            if type(row[name]) is not int or row[name] < 1:
                raise ValueError(f"invalid {name}")
        if (not row["answer"].strip() or row["output_tokens"] > 128 or row["reads"] >= row["versions"]
                or row["first_ms"] > row["complete_ms"]
                or not math.isclose(row["upstream_ms"]+row["delivery_ms"], row["first_ms"], abs_tol=1e-5)):
            raise ValueError("inconsistent model delivery sample")


def serve(exe, session):
    env = clean_env()
    env["PA_DEMO_EXE"] = str(exe)
    data = json.dumps({"port": int(session["PA_EVAL_PORT"]), "key": session["PA_EVAL_SESSION"]})
    run = subprocess.run(["node", "scripts/check-v1.mjs", "--bench-local-stream"], env=env, cwd=ROOT,
                         input=data, stdout=subprocess.PIPE, encoding="utf-8", timeout=180, check=True)
    rows = json.loads(run.stdout)
    check_batch(rows)
    return rows


def summarize(rows, hosts):
    summary = {}
    for host in hosts:
        group = [r for r in rows if r["host"] == host]
        for n in range(1, 5):
            check_batch([r for r in group if r["round"] == n])
        values = {name: round(median(r[name] for r in group), 3) for name in TIMES}
        values.update({name: sum(r[name] for r in group) for name in ("reads", "versions", "input_tokens", "output_tokens")})
        summary[host] = values
    if len(rows) != 12 * len(hosts):
        raise ValueError("unexpected extra trial")
    for i in IDS:
        if len({r["prompt"] for r in rows if r["id"] == i}) != 1:
            raise ValueError("prompt changed during trial")
    return summary


def report(stats, rows):
    lines = ["# 本机模型到 HTTPS 客户端的文字延迟", "",
             "同一个常驻本地模型服务。每组每轮重新启动 Go 服务并建立一条 WSS。"
             "每轮按固定顺序发出短答、提醒改写、野餐建议三题。四轮，每组共 12 次，全部计入。"
             "表内时间为中位数，单位毫秒。首段指按事件版本拉取聊天记录，读出非空文字。"
             "上游时间计到本机协议适配器收到第一段有效正文。没有模拟器、移动网络、屏幕渲染和语音。", "",
             "| 组别 | 提交到上游首段 | 上游到读取 | 提交到读取 | 提交到完成 | 读取 / 写入 | 输入 / 输出 token |",
             "|---|---:|---:|---:|---:|---:|---:|"]
    for host, values in stats.items():
        elapsed = " | ".join(f"{values[k]:.3f}" for k in TIMES)
        lines.append(f'| {host} | {elapsed} | {values["reads"]} / {values["versions"]} | '
                     f'{values["input_tokens"]} / {values["output_tokens"]} |')
    lines.append("")
    if len(stats) == 2:
        answers = {(r["round"], r["id"], r["host"]): r["answer"] for r in rows}
        same = sum(answers[n, i, "before"] == answers[n, i, "current"] for n in range(1, 5) for i in IDS)
        lines.append(f"每轮交替两组顺序。同轮同题中 {same}/12 对回答逐字相同。")
    lines.extend(["仅测时延与传输完整性。相同输出不代表正确。小样本不估计尾延迟，原始题目、回答与时间见 results.json。", ""])
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--llama-server", type=Path, required=True)
    parser.add_argument("--threads", type=int, default=4)
    parser.add_argument("--assistant", type=Path, required=True)
    parser.add_argument("--before", type=Path, help="optional second Go host for alternating comparisons")
    args = parser.parse_args()
    if args.output.exists():
        parser.error("use a new output directory")
    hosts = {"current": args.assistant.resolve(strict=True)}
    if args.before:
        hosts = {"before": args.before.resolve(strict=True), **hosts}
    versions = {}
    for host, exe in hosts.items():
        version = subprocess.check_output([str(exe), "--version"], env=clean_env(), timeout=15, text=True).strip()
        if not version.startswith("Phone Assistant "):
            parser.error("unexpected assistant version")
        versions[host] = {"version": version, "sha256": hash_file(exe)}
    model = {"sha256": hash_file(args.model), "threads": args.threads, "server_sha256": hash_file(args.llama_server)}
    rows = []
    with local_server(args.llama_server, args.model, args.threads, metrics=model) as (session, startup):
        model["startup_ms"] = startup
        for n in range(1, 5):
            for host in (hosts if n % 2 else reversed(hosts)):
                print(f"Round {n}/4 {host}", flush=True)
                rows.extend({**r, "round": n, "host": host} for r in serve(hosts[host], session))
    stats = summarize(rows, hosts)
    text = report(stats, rows)
    data = dict(revision=source_revision(), model=model, hosts=versions, paid_requests=0, summary=stats, rows=rows)
    args.output.mkdir(parents=True)
    (args.output / "results.json").write_text(json.dumps(data, ensure_ascii=False, indent=2)+"\n", encoding="utf-8")
    (args.output / "report.md").write_text(text, encoding="utf-8")
    print(text)


if __name__ == "__main__":
    main()
