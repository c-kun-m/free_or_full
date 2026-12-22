"""Small deterministic installer checks. No model, network or private data required."""

import contextlib
import hashlib
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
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


if __name__ == "__main__":
    unittest.main()
