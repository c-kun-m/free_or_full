"""Install the optional CPU retrieval models outside the repository's sources."""

import argparse
import hashlib
import http.client
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
import venv

ROOT = Path(__file__).resolve().parents[1]
SPEC = ROOT / "backend/internal/localrag/manifest.json"
DEFAULT = ROOT / ".local/rag"
BLOCK = 1 << 20
ATTEMPTS = 4


def interpreter(base):
    return base / "py" / ("Scripts/python.exe" if os.name == "nt" else "bin/python")


def offline_env(base):
    # Match the isolated Go worker, including on machines with configured API keys.
    env = dict(HOME=str(base), USERPROFILE=str(base), LANG="en_US.UTF-8", TOKENIZERS_PARALLELISM="false",
               OMP_NUM_THREADS="4", OPENBLAS_NUM_THREADS="1", HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1",
               PATH="/usr/bin:/bin")
    if os.name == "nt":
        env.update(SystemRoot=os.environ["SystemRoot"], PATH=str(Path(os.environ["SystemRoot"]) / "System32"))
    return env


def numbers(values, width):
    return (type(values) is list and len(values) == width and
            all(type(v) in (int, float) and abs(v) < 1e30 and math.isfinite(v) for v in values))


def check_vectors(vectors):
    if type(vectors) is not list or len(vectors) != 3 or not all(numbers(v, 512) for v in vectors):
        raise ValueError("Local vector test returned the wrong shape or a non-finite value.")
    units = []
    for v in vectors:
        norm = math.hypot(*v)
        if not norm:
            raise ValueError("Local vector test returned a zero vector.")
        units.append([a / norm for a in v])
    query, first, second = units
    if sum(x * (a - b) for x, a, b in zip(query, first, second)) <= 0:
        raise ValueError("The embedding model did not rank the relevant test passage first.")


def probe(base, manifest):
    """Run a bounded real CPU smoke test with fixed public inputs and the production pipe protocol."""
    command = [str(interpreter(base)), "-I", "-B", "-u", "-X", "utf8", str(SPEC.with_name("worker.py"))]
    question = "去哪里领门禁卡？"
    texts = ["门禁卡在大楼西门的值班室领取。", "晚饭后喝了一杯热牛奶。"]
    stages = []
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                          cwd=base, env=offline_env(base)) as worker:
        timer = threading.Timer(90, worker.kill)
        timer.start()

        def request(name, body):
            start = time.perf_counter()
            try:
                worker.stdin.write(json.dumps(body).encode("ascii") + b"\n")
                worker.stdin.flush()
                line = worker.stdout.readline(192 << 10)
                reply = json.loads(line) if line.endswith(b"\n") else None
            except (OSError, ValueError):
                reply = None
            if not isinstance(reply, dict) or reply.get("failed"):
                raise ValueError(f"Local CPU test failed during {name}. Check native libraries and available RAM.")
            stages.append(f"{name} {(time.perf_counter() - start)*1000:.1f} ms")
            return reply

        try:
            ready = request("load", manifest)
            if ready.get("ready") is not True or ready.get("interruptible") is not True:
                raise ValueError("Incompatible local worker.")
            inputs = ["为这个句子生成表示以用于检索相关文章：" + question, *texts]
            check_vectors(request("embed", dict(mode="embed", texts=inputs)).get("vectors"))
            scores = request("rerank", dict(mode="pairs", query=question, texts=texts)).get("scores")
            if not numbers(scores, 2) or scores[0] <= scores[1]:
                raise ValueError("The reranker did not rank the relevant test passage first.")
            worker.stdin.close()
            if worker.wait(timeout=8):
                raise ValueError("Local worker did not exit cleanly.")
        finally:
            timer.cancel()
            if worker.poll() is None:
                worker.kill()
    print("Verified offline CPU inference (one sample)", ", ".join(stages))


def intact(path, spec):
    if path.is_symlink() or not path.is_file() or path.stat().st_size != spec["size"]:
        return False
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest() == spec["sha256"]


def download(url, target, size):
    """Resume the same temporary file across bounded transient failures."""
    for attempt in range(ATTEMPTS):
        start = target.tell()
        headers = {"Accept-Encoding": "identity"}
        if start:
            headers["Range"] = f"bytes={start}-"
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=90) as response:
                if response.status == 206:
                    match = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", response.headers.get("Content-Range", ""))
                    if not match or tuple(map(int, match.groups())) != (start, size-1, size):
                        raise ValueError("Server sent an invalid model range")
                elif response.status == 200:
                    # A mirror may ignore Range. Never append a full response.
                    target.seek(0)
                    target.truncate()
                else:
                    raise ValueError("Unexpected download response")
                while block := response.read(BLOCK):
                    if target.tell() + len(block) > size:
                        raise ValueError("Oversized model")
                    target.write(block)
            if target.tell() == size:
                return
        except urllib.error.HTTPError as exc:
            exc.close()
            if exc.code not in (408, 429, 500, 502, 503, 504):
                raise
        except (urllib.error.URLError, TimeoutError, ConnectionError, http.client.IncompleteRead,
                http.client.RemoteDisconnected):
            if target.tell() == size:
                return  # install_model still verifies the pinned digest
        if attempt + 1 < ATTEMPTS:
            print("Interrupted download, retrying at byte", target.tell(), flush=True)
            time.sleep(2 ** attempt)
    raise ValueError("Download interrupted repeatedly. Run setup again to retry the missing file.")


def install_model(base, spec, check):
    path = base / spec["path"]
    if path.parent.is_symlink() or not path.resolve().is_relative_to(base):
        raise ValueError("Unsafe model directory")
    if not intact(path, spec):
        if check:
            raise ValueError("Missing or incorrect model " + spec["path"])
        if path.exists() or path.is_symlink():
            raise ValueError("Existing file differs. Choose a clean --dir before installation.")
        path.parent.mkdir(mode=0o700, exist_ok=True)
        url = f"https://huggingface.co/{spec['repo']}/resolve/{spec['commit']}/{spec['name']}"
        print("Downloading pinned", spec["path"], spec["size"], "bytes", flush=True)
        with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
            temp = Path(f.name)
        try:
            with temp.open("wb") as f:
                download(url, f, spec["size"])
            if not intact(temp, spec):
                raise ValueError("Model length or SHA-256 differs")
            if path.exists() or path.is_symlink():
                raise ValueError("Target changed")
            temp.replace(path)
        finally:
            temp.unlink(missing_ok=True)
    print("Verified", spec["path"])


def runtime(base, packages, check):
    env = base / "py"
    python = interpreter(base)
    if env.is_symlink():
        raise ValueError("Refusing a linked environment")
    if not env.exists() and not check:
        venv.EnvBuilder(with_pip=True).create(env)
    if not python.is_file() or not (env / "pyvenv.cfg").is_file():
        raise ValueError("Missing dedicated Python environment")
    versions = ("import importlib.metadata as m,json,sys;"
                "print(json.dumps({k:m.version(k) for k in sys.argv[1:]}))")

    def valid():
        proc = subprocess.run([str(python), "-I", "-B", "-c", versions, *packages],
                              capture_output=True, timeout=30, env=offline_env(base))
        return proc.returncode == 0 and json.loads(proc.stdout) == packages

    if not valid() and not check:
        subprocess.run([str(python), "-I", "-m", "pip", "--isolated", "install",
                        "--disable-pip-version-check", "--only-binary=:all:",
                        "--index-url", "https://pypi.org/simple",
                        *(f"{k}=={v}" for k, v in packages.items())], check=True)
    if not valid():
        raise ValueError("Runtime package versions do not match")
    print("Verified runtime packages")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dir", type=Path, default=DEFAULT, help="a dedicated, trusted installation directory")
    parser.add_argument("--check", action="store_true", help="verify existing files without installing or downloading")
    parser.add_argument("--probe", action="store_true", help="also load both local CPU models and test one example. "
                                                            "Implies --check. No installation or chat request.")
    args = parser.parse_args()
    if sys.version_info < (3, 11):
        parser.error("Use a supported 64-bit Python 3.11 or later")
    check = args.check or args.probe
    base = args.dir.expanduser().resolve()
    if base.parent == base or args.dir.is_symlink() or base.as_posix().startswith("//"):
        parser.error("Choose a dedicated local directory")
    if not check:
        base.mkdir(parents=True, mode=0o700, exist_ok=True)
    spec = json.loads(SPEC.read_bytes())
    runtime(base, spec["packages"], check)
    for file in spec["files"]:
        install_model(base, file, check)
    if args.probe:
        probe(base, spec)
    print("Ready for --rag-dir", base)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError, urllib.error.URLError) as exc:
        # Do not print signed download URLs or the environment.
        print(str(exc) if isinstance(exc, ValueError) else
              f"Setup failed ({type(exc).__name__}). Verify your connection, disk and Python version.",
              file=sys.stderr)
        sys.exit(1)
