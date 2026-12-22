"""Install the optional CPU retrieval models outside the repository's sources."""

import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import venv

ROOT = Path(__file__).resolve().parents[1]
SPEC = ROOT / "backend/internal/localrag/manifest.json"
DEFAULT = ROOT / ".local/rag"
BLOCK = 1 << 20
ATTEMPTS = 4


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
    python = env / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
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
                              capture_output=True, timeout=30)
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
    args = parser.parse_args()
    if sys.version_info < (3, 11):
        parser.error("Use Python 3.11 or 3.12")
    base = args.dir.expanduser().resolve()
    if base.parent == base or args.dir.is_symlink() or base.as_posix().startswith("//"):
        parser.error("Choose a dedicated local directory")
    if not args.check:
        base.mkdir(parents=True, mode=0o700, exist_ok=True)
    spec = json.loads(SPEC.read_bytes())
    runtime(base, spec["packages"], args.check)
    for file in spec["files"]:
        install_model(base, file, args.check)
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
