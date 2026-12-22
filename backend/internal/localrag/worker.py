"""Private stdio worker, embedded in the Go executable. No downloads or sockets."""

import hashlib
import json
import sys
from pathlib import Path

import numpy as np
import onnxruntime as ort
import tokenizers

MAX_LINE = 192 << 10


def reply(result):
    data = json.dumps(result, allow_nan=False, separators=(",", ":")).encode("ascii")
    sys.stdout.buffer.write(data + b"\n")
    sys.stdout.buffer.flush()


def load_models(manifest):
    if manifest["packages"] != {
        "numpy": np.__version__,
        "onnxruntime": ort.__version__,
        "tokenizers": tokenizers.__version__,
    }:
        raise ValueError("incompatible runtime")
    models = {}
    options = ort.SessionOptions()
    options.intra_op_num_threads = 4
    options.inter_op_num_threads = 1
    options.log_severity_level = 4
    options.add_session_config_entry("session.intra_op.allow_spinning", "0")
    for spec in manifest["files"]:
        path = Path(spec["path"])
        if path.is_symlink() or path.stat().st_size != spec["size"]:
            raise ValueError("unexpected file")
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != spec["sha256"]:
            raise ValueError("wrong release")
        # Use exactly the verified bytes. No third-party Python model code.
        if path.suffix == ".onnx":
            models[path.parent.name] = ort.InferenceSession(
                data, options, providers=["CPUExecutionProvider"]
            )
        else:
            tok = tokenizers.Tokenizer.from_buffer(data)
            tok.no_truncation()
            tok.enable_padding(pad_id=int(path.parent.name == "rerank"),
                               pad_token="<pad>" if path.parent.name == "rerank" else "[PAD]")
            models[path.parent.name + "_tok"] = tok
        del data
    return models


def infer(models, job):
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
        result = models[key].run(None, inputs)[0][:, 0, :]
        if result.shape != (len(texts), 512):
            raise ValueError("invalid model output")
        return {"vectors": result.tolist()}
    return {"scores": models[key].run(None, inputs)[0].reshape(-1).tolist()}


def main():
    models = load_models(json.loads(sys.stdin.buffer.readline(MAX_LINE)))
    reply({"ready": True})
    while line := sys.stdin.buffer.readline(MAX_LINE):
        if not line.endswith(b"\n"):
            break
        try:
            reply(infer(models, json.loads(line)))
        except Exception:
            # Never include prompts, source paths or model errors on the wire.
            reply({"failed": True})


if __name__ == "__main__":
    main()
