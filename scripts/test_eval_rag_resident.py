"""Check the pinned CPU runtime boundary without installing native packages."""

import json
import os
import runpy
import subprocess
import sys
import threading
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import eval_rag_resident as mem


class Resident(unittest.TestCase):
    def setUp(self):
        self.ort = SimpleNamespace(__version__="1.23.2", InferenceSession=Mock())
        self.data = b"verified serialized graph"
        self.session = self.ort.InferenceSession.return_value
        self.session._model_bytes = self.data
        self.session.get_providers.return_value = ["CPUExecutionProvider"]
        with patch.dict(sys.modules, numpy=Mock(), onnxruntime=self.ort, tokenizers=Mock()):
            self.worker = runpy.run_path(str(mem.WORKER / "worker.py"))
            self.cpu = self.worker["cpu_session"]

    def test_thread_count_only_for_validated_enabled_cores(self):
        count = self.worker["inference_threads"]
        with patch.object(os, "uname", create=True) as host, patch.object(subprocess, "check_output") as read:
            for name in ("win32", "linux"):
                with patch.object(sys, "platform", name):
                    self.assertEqual(count(), 4)
            host.assert_not_called()
            with patch.object(sys, "platform", "darwin"):
                host.return_value.machine = "x86_64"
                self.assertEqual(count(), 4)
                read.assert_not_called()
                host.return_value.machine = "arm64"
                read.return_value = b"2\n6\n2\n"
                self.assertEqual(count(), 6)
                read.assert_called_once_with(
                    ["/usr/sbin/sysctl", "-n", "hw.nperflevels", "hw.perflevel0.physicalcpu",
                     "hw.perflevel1.physicalcpu"],
                    stdin=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1)
                for answer in (b"", b"2 4 4", b"1 6 2", b"2 6 4", b"2 8 2", b"2 6 2 1", b"2 X 2"):
                    read.return_value = answer
                    self.assertEqual(count(), 4)
                for exc in (OSError(), subprocess.TimeoutExpired("sysctl", 1),
                            subprocess.CalledProcessError(1, "sysctl")):
                    read.side_effect = exc
                    self.assertEqual(count(), 4)

    def test_worker_control_frame_does_not_cancel_the_following_job(self):
        started, cancelled = threading.Event(), threading.Event()
        sent = [threading.Event(), threading.Event()]
        replies, calls = [], []

        class Options:
            def __init__(self):
                self._stop = False

            @property
            def terminate(self):
                return self._stop

            @terminate.setter
            def terminate(self, value):
                self._stop = value
                cancelled.set()

        def infer(_, job, options):
            calls.append((job["number"], options))
            if job["number"] == 1:
                started.set()
                if not cancelled.wait(5):
                    raise TimeoutError
            return {"scores": [job["number"]]}

        def reply(result):
            replies.append(result)
            sent[len(replies)-1].set()

        def frames():
            yield b'{"number":1}\n'
            self.assertTrue(started.wait(5))
            yield b'{"cancel":true}\n'
            self.assertTrue(sent[0].wait(5))
            # The prior result was consumed, but a control could race the
            # completed job. Even a late second frame cannot affect job 2.
            yield b'{"cancel":true}\n'
            yield b'{"number":2}\n'
            self.assertTrue(sent[1].wait(5))
            yield b''

        self.ort.RunOptions = Options
        stream = Mock()
        stream.readline.side_effect = frames()
        serve = self.worker["serve"]
        with patch.dict(serve.__globals__, infer=infer, reply=reply):
            serve({}, stream)
        self.assertEqual(replies, [{"failed": True}, {"scores": [2]}])
        self.assertEqual([n for n, _ in calls], [1, 2])
        self.assertIsNot(calls[0][1], calls[1][1])

    def test_disabled_reconfiguration_releases_only_exact_verified_reference(self):
        self.assertIs(self.cpu(self.data, 123), self.session)
        self.ort.InferenceSession.assert_called_once_with(self.data, 123, providers=["CPUExecutionProvider"])
        self.session.disable_fallback.assert_called_once_with()
        self.assertIsNone(self.session._model_bytes)

    def test_other_versions_and_storage_are_untouched(self):
        other = bytes(bytearray(self.data))
        self.assertIsNot(other, self.data)
        self.session._model_bytes = other
        self.assertIs(self.cpu(self.data, None)._model_bytes, other)
        self.session._model_bytes = self.data
        self.ort.__version__ = "x.y.z"
        self.assertIs(self.cpu(self.data, None)._model_bytes, self.data)

    def test_unknown_provider_fails_before_discarding_bytes(self):
        self.session.get_providers.return_value.append("OtherExecutionProvider")
        with self.assertRaises(ValueError):
            self.cpu(self.data, None)
        self.assertIs(self.session._model_bytes, self.data)

    def test_comparison_requires_equivalent_outputs_and_control(self):
        files = json.loads((mem.WORKER / "manifest.json").read_bytes())["files"]
        expected = sum(f["size"] for f in files if f["path"].endswith(".onnx"))
        trial = dict(kept=0, repeats=2, sha256="f"*64, warm=dict(rss=100, peak=200), after=dict(rss=95, peak=210))
        control = dict(trial, kept=expected, after=dict(rss=114, peak=210))
        self.assertEqual(mem.compare(control, trial, 2)["rss_saved"], 19)
        for broken in (dict(kept=0), dict(repeats=1), dict(sha256="b"*64), dict(after=dict(rss=10, peak=9))):
            with self.subTest(broken=broken), self.assertRaises(ValueError):
                mem.compare(dict(control, **broken), trial, 2)
