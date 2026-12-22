"""Private stdio worker, embedded in the Go executable. No downloads or sockets."""

import hashlib
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import numpy as np
import onnxruntime as ort
import tokenizers

MAX_LINE = 192 << 10


def reply(result):
    data = json.dumps(result, allow_nan=False, separators=(",", ":")).encode("ascii")
    sys.stdout.buffer.write(data + b"\n")
    sys.stdout.buffer.flush()


def cpu_session(data, options):
    session = ort.InferenceSession(data, options, providers=["CPUExecutionProvider"])
    if session.get_providers() != ["CPUExecutionProvider"]:
        raise ValueError("unexpected provider")
    session.disable_fallback()
    # ORT 1.23.2 keeps the serialized bytes for provider reconfiguration.
    # These pinned ONNX (not ORT-format) graphs are parsed synchronously.
    # We never change providers. Drop only that exact, redundant reference
    # and keep a conservative default when updating the runtime.
    if ort.__version__ == "1.23.2" and getattr(session, "_model_bytes", None) is data:
        session._model_bytes = None
    return session


def inference_threads():
    # Keep the measured four-thread default outside the validated Apple
    # Silicon topology. Read only enabled core counts, once at startup.
    if sys.platform == "darwin" and os.uname().machine == "arm64":
        try:
            topology = subprocess.check_output(
                ["/usr/sbin/sysctl", "-n", "hw.nperflevels", "hw.perflevel0.physicalcpu",
                 "hw.perflevel1.physicalcpu"],
                stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1,
            )
            if topology.split() == [b"2", b"6", b"2"]:
                return 6
        except (OSError, subprocess.SubprocessError):
            pass
    return 4


def load_models(manifest):
    if manifest["packages"] != {
        "numpy": np.__version__,
        "onnxruntime": ort.__version__,
        "tokenizers": tokenizers.__version__,
    }:
        raise ValueError("incompatible runtime")
    models = {}
    options = ort.SessionOptions()
    options.intra_op_num_threads = inference_threads()
    options.inter_op_num_threads = 1
    options.log_severity_level = 4
    options.add_session_config_entry("session.intra_op.allow_spinning", "0")
    # Load the largest graph before the other models consume resident memory.
    for spec in sorted(manifest["files"], key=lambda f: -f["size"]):
        path = Path(spec["path"])
        if path.is_symlink() or path.stat().st_size != spec["size"]:
            raise ValueError("unexpected file")
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != spec["sha256"]:
            raise ValueError("wrong release")
        # Use exactly the verified bytes. No third-party Python model code.
        if path.suffix == ".onnx":
            models[path.parent.name] = cpu_session(data, options)
        else:
            tok = tokenizers.Tokenizer.from_buffer(data)
            tok.no_truncation()
            tok.enable_padding(pad_id=int(path.parent.name == "rerank"),
                               pad_token="<pad>" if path.parent.name == "rerank" else "[PAD]")
            models[path.parent.name + "_tok"] = tok
        del data
    return models


def score_pairs(model, inputs, options=None):
    """Avoid padding every short pair to one long outlier.

    Split at most once. Keep small and uniform batches untouched, and
    restore the exact original candidate order after evaluating both parts.
    This is one local job under the caller's existing cancellation budget.
    """
    mask = inputs["attention_mask"]
    rows, width = mask.shape
    groups = None
    if rows > 1 and width >= 96:
        sizes = mask.sum(axis=1)
        order = np.argsort(sizes, kind="stable")
        # Saving whole tokens is a conservative proxy for the transformer
        # work avoided. Require a material reduction to offset a second run.
        saved, cut = max(((width-int(sizes[order[i-1]]))*i, i) for i in range(1, rows))
        if saved >= max(128, rows*width//3):
            groups = (order[:cut], order[cut:])
    if groups is None:
        return model.run(None, inputs, options)[0].reshape(-1).tolist()
    scores = [None] * rows
    for ids in groups:
        if options is not None and options.terminate:
            raise InterruptedError
        end = int(sizes[ids[-1]])
        subset = {key: value[ids, :end] for key, value in inputs.items()}
        result = model.run(None, subset, options)[0].reshape(-1).tolist()
        if len(result) != len(ids):
            raise ValueError("invalid score count")
        for i, value in zip(ids, result):
            scores[int(i)] = value
    return scores


def infer(models, job, options=None):
    texts, mode = job["texts"], job["mode"]
    if mode == "embed" and 1 <= len(texts) <= 16:
        key, batch = "small", texts
    elif mode == "pairs" and 1 <= len(texts) <= 8 and job.get("query"):
        key, batch = "rerank", [(job["query"], text) for text in texts]
    else:
        raise ValueError("invalid request")
    tokens = models[key + "_tok"].encode_batch(batch)
    if max(len(row.ids) for row in tokens) > 512:
        raise ValueError("overlong input")
    inputs = {
        "input_ids": np.array([r.ids for r in tokens], np.int64),
        "attention_mask": np.array([r.attention_mask for r in tokens], np.int64),
    }
    if mode == "embed":
        inputs["token_type_ids"] = np.array([r.type_ids for r in tokens], np.int64)
        # BGE-small uses the first token. The Go boundary normalizes to unit length.
        result = models[key].run(None, inputs, options)[0][:, 0, :]
        if result.shape != (len(texts), 512):
            raise ValueError("invalid model output")
        return {"vectors": result.tolist()}
    return {"scores": score_pairs(models[key], inputs, options)}


def execute(models, job, options):
    try:
        if options.terminate:
            raise InterruptedError
        result = infer(models, job, options)
        if options.terminate:
            raise InterruptedError
        reply(result)
    except Exception:
        # Never include prompts, source paths or model errors on the wire.
        reply({"failed": True})


def serve(models, stream):
    # Only Go owns the pipe. The gate admits one job until its one reply
    # is consumed. Keep reading controls while the inference thread runs.
    # A cancel frame has no reply and can affect only the preceding job.
    current = None
    with ThreadPoolExecutor(max_workers=1) as pool:
        while line := stream.readline(MAX_LINE):
            if not line.endswith(b"\n"):
                break
            request = json.loads(line)
            if request == {"cancel": True}:
                if current is not None:
                    current.terminate = True
            else:
                current = ort.RunOptions()
                pool.submit(execute, models, request, current)
            del line, request
        if current is not None:
            current.terminate = True


def main():
    models = load_models(json.loads(sys.stdin.buffer.readline(MAX_LINE)))
    reply({"ready": True, "interruptible": True})
    serve(models, sys.stdin.buffer)


if __name__ == "__main__":
    main()
