"""Check the pinned CPU runtime boundary without installing native packages."""

import json
import runpy
import sys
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
            self.cpu = runpy.run_path(str(mem.WORKER / "worker.py"))["cpu_session"]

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
