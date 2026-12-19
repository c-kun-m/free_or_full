"""Isolated Go tests and optional local, loopback-only inference."""

from __future__ import annotations

import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import socket
import subprocess
import tempfile
import time
from .resources import child_usage

ROOT = Path(__file__).resolve().parents[2]
BACKEND = ROOT / "backend"
FIXTURE = BACKEND / "internal/harness/testdata/eval/brief.json"
STATE_CASES = {
    "S01": ["TestExpenseLostReplyCorrectionAndDeletion"],
    "S02": ["TestInterruptReachesProviderBeforeBlockedSQLiteButWaitsForDurableReceipt",
            "TestStopOtherOwnerIsNotQueuedBehindDurableWrite"],
    "S03": ["TestLastSlotIsAtomic", "TestUnknownRetainsSlotAndSettlesOnce",
            "TestGoalNeverReplaysUnknownOrRevokedPolicy", "TestGoalPaidStepCannotExceedSharedBudget",
            "TestPauseOrDeleteSuppressesLateGoalOutput"],
    "S04": ["TestEvaluationMemoryBoundaries"],
}


def hash_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(1024*1024):
            digest.update(chunk)
    return digest.hexdigest()


def source_revision(root: Path = ROOT) -> str:
    """Do not mistake an enclosing Git project for this extracted release."""
    try:
        if (root / ".git").exists():
            git = subprocess.run(["git", "rev-parse", "--verify", "HEAD"], cwd=root, capture_output=True,
                                 text=True, env=clean_env(), timeout=10)
            value = git.stdout.strip() if git.returncode == 0 else ""
        else:
            lines = (root / "REVISION.txt").read_text(encoding="utf-8").splitlines()
            if len(lines) != 2 or not re.fullmatch(r"Phone Assistant \d+\.\d+\.\d+", lines[0]):
                return "unknown"
            value = lines[1]
    except (OSError, UnicodeError, subprocess.TimeoutExpired):
        return "unknown"
    return value if re.fullmatch(r"(?:[a-f0-9]{40}|[a-f0-9]{64})", value) else "unknown"


def clean_env() -> dict[str, str]:
    keep = ("PATH", "PATHEXT", "SYSTEMROOT", "WINDIR", "TEMP", "TMP", "TMPDIR", "HOME",
            "USERPROFILE", "LOCALAPPDATA", "APPDATA", "COMSPEC", "LANG", "LC_ALL",
            "GOPATH", "GOCACHE", "GOMODCACHE", "GOROOT", "CC", "CGO_ENABLED")
    env = {k: os.environ[k] for k in keep if k in os.environ}
    env.update(GOTOOLCHAIN="local", GOENV="off", GOPROXY="off", GOWORK="off")
    return env


def go_test(names: list[str], packages: list[str], *, session=None, extra=None, timeout=180,
            perf=False, semantic=False):
    """Keep the case list even on package failure. Never write raw build logs."""
    env = clean_env()
    args = ["go", "test", "-count=1", "-json", "-timeout", f"{timeout}s"]
    if session:
        args.extend(["-tags", "evalmodel,evalsemantic" if semantic else "evalmodel"])
        env.update(session)
    elif perf:
        args.extend(["-tags", "evalperf"])
    if extra:
        env.update(extra)
    args.extend(["-run", "^(" + "|".join(re.escape(n) for n in names) + ")$"])
    args.extend("./internal/" + p for p in packages)
    try:
        proc = subprocess.run(args, cwd=BACKEND, capture_output=True, env=env, timeout=timeout+15)
        lines = proc.stdout
        code = proc.returncode
    except subprocess.TimeoutExpired as exc:
        lines, code = exc.stdout or b"", 124
    except OSError:
        return {"exit": 127, "tests": {}, "events": [], "parse_errors": 0}

    tests, events, chunks, errors = {}, [], {}, 0
    for raw in lines.splitlines():
        try:
            row = json.loads(raw)
        except ValueError:
            errors += 1
            continue
        key = row.get("Test", "")
        action = row.get("Action")
        if key and action in ("pass", "skip", "fail"):
            tests[key] = {"status": action, "ms": round(row.get("Elapsed", 0)*1000, 3)}
        if action != "output" or not key:
            continue
        # Go test2json can split a single long t.Log line across several events.
        chunk = chunks.get(key, "") + row["Output"]
        parts = chunk.split("\n")
        chunks[key] = parts.pop()
        for line in parts:
            if "PA_EVAL " not in line:
                continue
            try:
                obj = json.loads(line.split("PA_EVAL ", 1)[1])
                if not isinstance(obj, dict) or not isinstance(obj.get("id"), str):
                    raise ValueError("bad case")
                events.append(dict(obj, test=key))
            except (TypeError, ValueError):
                errors += 1
    errors += sum("PA_EVAL " in s for s in chunks.values())
    return {"exit": code, "tests": tests, "events": events, "parse_errors": errors}


def state_trials():
    return go_test([n for family in STATE_CASES.values() for n in family],
                   ["storage", "harness", "budget", "scheduler"])


@contextlib.contextmanager
def local_server(executable: Path, model: Path, threads: int, *, projector: Path | None = None,
                 metrics=None, embedding=False):
    """Launch only the explicitly selected local executable. No downloads."""
    executable, model = executable.resolve(strict=True), model.resolve(strict=True)
    if not executable.is_file() or not model.is_file() or not 1 <= threads <= 16:
        raise ValueError("invalid local inference settings")
    for file in (model, projector):
        if file is not None:
            with file.open("rb") as f:
                if f.read(4) != b"GGUF":
                    raise ValueError("model and projector must be GGUF files")
    with tempfile.TemporaryDirectory(prefix="assistant-eval-") as folder:
        token = secrets.token_hex(32)
        keyfile = Path(folder, "session")
        keyfile.write_text(token + "\n", encoding="ascii")
        keyfile.chmod(0o600)
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        args = [str(executable), "-m", str(model), "--offline", "--no-ui", "--no-webui-mcp-proxy",
                "--host", "127.0.0.1", "--port", str(port), "--api-key-file", str(keyfile),
                "--alias", "evaluation", "-c", "4096", "-np", "1", "-t", str(threads),
                "-tb", str(threads), "-ngl", "0", "--reasoning", "off", "--no-context-shift"]
        if embedding:
            args.extend(["--embedding", "--pooling", "last", "-ub", "4096"])
        if projector is not None:
            args.extend(["--mmproj", str(projector.resolve(strict=True)), "--no-mmproj-offload"])
        started = time.perf_counter()
        proc = subprocess.Popen(args, cwd=folder, env=clean_env(), stdin=subprocess.DEVNULL,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
        try:
            while time.perf_counter() - started < 90:
                if proc.poll() is not None:
                    raise RuntimeError(f"llama-server stopped during startup (exit {proc.returncode})")
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
                try:
                    conn.request("GET", "/health", headers={"Authorization": "Bearer " + token})
                    if conn.getresponse().status == 200:
                        break
                except (OSError, http.client.HTTPException):
                    pass
                finally:
                    conn.close()
                time.sleep(0.15)
            else:
                raise RuntimeError("local model loading timed out")
            yield ({"PA_EVAL_PORT": str(port), "PA_EVAL_SESSION": token},
                   round((time.perf_counter() - started)*1000, 2))
        finally:
            if metrics is not None:
                metrics.update(child_usage(proc))
                metrics["wall_seconds"] = round(time.perf_counter() - started, 3)
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=8)
