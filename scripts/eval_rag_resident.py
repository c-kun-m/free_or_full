"""Measure resident memory of two isolated, identical CPU workers on synthetic inputs."""

import argparse
import gc
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import time


ROOT = Path(__file__).resolve().parents[1]
WORKER = ROOT / "backend" / "internal" / "localrag"


def memory():
    """Resident and peak process memory, in bytes. No unrelated process samples."""
    if os.name != "nt":
        import resource
        current = subprocess.check_output(["ps", "-o", "rss=", "-p", str(os.getpid())])
        peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        return {"rss": int(current)*1024, "peak": peak*(1 if sys.platform == "darwin" else 1024)}

    import ctypes as c
    from ctypes import wintypes as w

    class Counters(c.Structure):
        _fields_ = [("size", w.DWORD), ("faults", w.DWORD), ("peak", c.c_size_t), ("rss", c.c_size_t),
                    ("other", c.c_size_t * 6)]

    current = c.WinDLL("kernel32", use_last_error=True).GetCurrentProcess
    current.restype = w.HANDLE
    info = c.WinDLL("psapi", use_last_error=True).GetProcessMemoryInfo
    info.argtypes = [w.HANDLE, c.POINTER(Counters), w.DWORD]
    stats = Counters()
    stats.size = c.sizeof(stats)
    if not info(current(), c.byref(stats), stats.size):
        raise c.WinError(c.get_last_error())
    return {"rss": stats.rss, "peak": stats.peak}


def workload():
    examples = ["西门门岗可领取门禁卡", "南门处可领取备用钥匙", "下班后会点一杯柠檬茶", "编号 Q3719 在 B207 自取",
                "东门施工暂停开放", "The service desk opens at nine", "哥哥喜欢喝茶，妹妹喜欢咖啡。", "青山的日出时间是五点半"]
    mixed = examples[:1] + ["秋季城市展览开放，游客请排队进入。" * 12] + examples[2:]
    return [dict(mode="embed", texts=examples), dict(mode="pairs", query="补办门卡去哪儿？", texts=examples),
            dict(mode="pairs", query="哪里领门卡？", texts=mixed)]


def measure(control, repeats):
    runtime = runpy.run_path(str(WORKER / "worker.py"))
    manifest = json.loads((WORKER / "manifest.json").read_bytes())
    retained = []
    if control:
        # Vary only the lifetime of the already verified model buffers.
        # No second file read. Graph order and all provider settings stay fixed.
        cpu = runtime["cpu_session"]

        def preserve(data, options):
            retained.append(data)
            return cpu(data, options)

        runtime["load_models"].__globals__["cpu_session"] = preserve
    start = time.monotonic()
    models = runtime["load_models"](manifest)
    load = round(1000*(time.monotonic()-start), 3)
    jobs = workload()

    def output():
        values = [runtime["infer"](models, job) for job in jobs]
        if len(values[0]["vectors"]) != 8 or any(len(row) != 512 for row in values[0]["vectors"]) or any(
                len(result["scores"]) != 8 for result in values[1:]):
            raise ValueError("unexpected output shape")
        return hashlib.sha256(json.dumps(values, sort_keys=True, allow_nan=False).encode()).hexdigest()

    digest = output()
    gc.collect()
    warm = memory()
    for _ in range(repeats):
        if output() != digest:
            raise ValueError("repeat differs from warm-up")
    gc.collect()
    return dict(kept=sum(map(len, retained)), load_ms=load, warm=warm, after=memory(),
                repeats=repeats, sha256=digest)


def compare(before, after, repeats):
    manifest = json.loads((WORKER / "manifest.json").read_bytes())
    expected = sum(f["size"] for f in manifest["files"] if f["path"].endswith(".onnx"))
    if (expected <= 0 or before["kept"] != expected or after["kept"] != 0
            or before["repeats"] != repeats or after["repeats"] != repeats
            or before["sha256"] != after["sha256"]):
        raise ValueError("missing control buffers or different outputs")
    for trial in (before, after):
        for phase in ("warm", "after"):
            if not 0 < trial[phase]["rss"] <= trial[phase]["peak"]:
                raise ValueError("invalid memory sample")
    return dict(control=before, optimized=after, rss_saved=before["after"]["rss"]-after["after"]["rss"])


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--rag-dir", type=Path, default=ROOT / ".local/rag")
    ap.add_argument("--repeats", type=int, default=20)
    ap.add_argument("--worker", choices=("control", "optimized"), help=argparse.SUPPRESS)
    args = ap.parse_args()
    if not 1 <= args.repeats <= 100:
        ap.error("use 1 to 100 repeats")
    if args.worker:
        return measure(args.worker == "control", args.repeats)
    home = args.rag_dir.resolve(strict=True)
    python = home / "py" / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
    env = dict(HOME=str(home), USERPROFILE=str(home), LANG="en_US.UTF-8", TOKENIZERS_PARALLELISM="false",
               OMP_NUM_THREADS="4", OPENBLAS_NUM_THREADS="1", HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1",
               PATH="/usr/bin:/bin")
    if os.name == "nt":
        env.update(SystemRoot=os.environ["SystemRoot"], PATH=str(Path(os.environ["SystemRoot"]) / "System32"))

    def run(name):
        command = [str(python), "-I", "-B", "-X", "utf8", str(Path(__file__).resolve()),
                   "--worker", name, "--repeats", str(args.repeats)]
        return json.loads(subprocess.check_output(command, env=env, cwd=home, timeout=240))

    return compare(run("control"), run("optimized"), args.repeats)


if __name__ == "__main__":
    print(json.dumps(main(), indent=2))
