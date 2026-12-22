"""Small deterministic installer checks. No model, network or private data required."""

import contextlib
import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch
import urllib.error

import setup_rag as setup


class Body(io.BytesIO):
    def __init__(self, data, raw=None, fail=False):
        super().__init__(data)
        self.headers = {"Content-Range": raw} if raw else {}
        self.status = 206 if raw else 200
        self.fail = fail

    def read(self, count):
        block = super().read(count)
        if self.fail and not block:
            raise TimeoutError
        return block


class Setup(unittest.TestCase):
    def setUp(self):
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        self.open = self.stack.enter_context(patch.object(setup.urllib.request, "urlopen"))
        self.stack.enter_context(patch.object(setup.time, "sleep"))
        self.stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.dir = Path(self.stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        self.spec = dict(path="test/model", commit="example", name="model", repo="test/test",
                         size=5, sha256=hashlib.sha256(b"abcde").hexdigest())
        self.file = self.dir / self.spec["path"]

    def test_resumes_short_response_and_timeout_then_check_never_downloads(self):
        self.open.side_effect = [Body(b"a"), Body(b"bc", "bytes 1-4/5", True), Body(b"de", "bytes 3-4/5")]
        setup.install_model(self.dir, self.spec, False)
        self.assertEqual(self.file.read_bytes(), b"abcde")
        setup.install_model(self.dir, self.spec, True)
        setup.install_model(self.dir, self.spec, False)
        self.assertEqual([item.args[0].get_header("Range") for item in self.open.call_args_list],
                         [None, "bytes=1-", "bytes=3-"])

    def test_full_response_after_retry_replaces_only_temporary_data(self):
        self.open.side_effect = [Body(b"ax", fail=True), Body(b"abcde")]
        setup.install_model(self.dir, self.spec, False)
        self.assertEqual(self.file.read_bytes(), b"abcde")
        self.file.write_bytes(b"local")
        for check in (True, False):
            with self.assertRaises(ValueError):
                setup.install_model(self.dir, self.spec, check)
        self.assertEqual(self.file.read_bytes(), b"local")
        self.assertEqual(self.open.call_count, 2)

    def test_corrupt_range_hash_or_size_is_never_installed(self):
        for replies in ([Body(b"a"), Body(b"bcde", "bytes 0-4/5")],
                        [Body(b"a"), Body(b"bcde", "bytes 1-4/6")],
                        [Body(b"wrong")], [Body(b"abcdef")]):
            self.open.side_effect = replies
            with self.assertRaises(ValueError):
                setup.install_model(self.dir, self.spec, False)
            self.assertEqual(list(self.file.parent.iterdir()), [])

    def test_bounded_timeout_and_no_retry_for_permanent_errors(self):
        self.open.side_effect = TimeoutError
        with self.assertRaises(ValueError):
            setup.install_model(self.dir, self.spec, False)
        self.assertEqual(self.open.call_count, setup.ATTEMPTS)
        self.open.reset_mock()
        self.open.side_effect = urllib.error.HTTPError("https://example.invalid", 404, "", {}, None)
        with self.assertRaises(urllib.error.HTTPError):
            setup.install_model(self.dir, self.spec, False)
        self.assertEqual(self.open.call_count, 1)
        self.assertEqual(list(self.file.parent.iterdir()), [])

    def test_probe_implies_check_and_missing_files_stay_missing(self):
        dest = self.dir / "missing"
        with patch.object(setup.sys, "argv", ["setup_rag", "--probe", "--dir", str(dest)]), \
                patch.object(setup.venv, "EnvBuilder") as create, patch.object(setup, "probe") as run:
            with self.assertRaisesRegex(ValueError, "dedicated"):
                setup.main()
            self.open.assert_not_called()
            run.assert_not_called()
            create.assert_not_called()
            self.assertFalse(dest.exists())

    def test_probe_rejects_bad_shape_norm_values_and_cosine_order(self):
        a, b = [1] + [0] * 511, [0, 10] + [0] * 510
        setup.check_vectors([a, a, b])
        for bad in (None, [], [a, b], [a, b, a], [a, a, a], [a, a, [0] * 512], [a, a, a[:511]],
                    [a, a, [float("nan")] + a[1:]], [a, a, [True] + a[1:]], [a, a, [10 ** 999] + a[1:]]):
            with self.assertRaises(ValueError):
                setup.check_vectors(bad)

    def test_probe_protocol_failure_cleanup_and_environment(self):
        a, b = [1] + [0] * 511, [0, 1] + [0] * 510
        ready = dict(ready=True, interruptible=True)
        embed = dict(vectors=[a, a, b])
        ok = [ready, embed, dict(scores=[4., -2.])]
        for replies in ([], [{"failed": True}], [dict(ready=True)], [ready, {}],
                        [ready, embed, {"scores": [1, 1]}], [ready, embed, {"scores": [1, 3]}], ok):
            with self.subTest(frames=len(replies)), patch.object(setup.subprocess, "Popen") as start, \
                    patch.dict(setup.os.environ, {"DEEPSEEK_API_KEY": "test", "ds-apikey": "test"}):
                worker = start.return_value.__enter__.return_value
                worker.stdin = MagicMock()
                worker.stdout = io.BytesIO(b"".join(json.dumps(r).encode() + b"\n" for r in replies))
                worker.wait.return_value = 0
                worker.poll.return_value = 0 if replies == ok else None
                if replies != ok:
                    with self.assertRaises(ValueError):
                        setup.probe(self.dir, self.spec)
                    worker.kill.assert_called_once()
                else:
                    setup.probe(self.dir, self.spec)
                    worker.kill.assert_not_called()
                    sent = [json.loads(call.args[0]) for call in worker.stdin.write.call_args_list]
                    self.assertEqual(sent[0], self.spec)
                    self.assertEqual([m["mode"] for m in sent[1:]], ["embed", "pairs"])
                    self.assertEqual(sent[1]["texts"][1:], sent[2]["texts"])
                    self.assertIn("-I", start.call_args.args[0])
                env = start.call_args.kwargs["env"]
                self.assertEqual(env["HF_HUB_OFFLINE"], "1")
                self.assertNotIn("DEEPSEEK_API_KEY", env)
                self.assertNotIn("ds-apikey", env)
                self.open.assert_not_called()


if __name__ == "__main__":
    unittest.main()
