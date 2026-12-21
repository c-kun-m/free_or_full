"""Synthetic checks only. These tests never use a desktop secret or a model."""
import contextlib
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import eval_deepseek as ds
from evalkit.calibration import OBSCURED, REFERENCE, VISIBLE


class DesktopChecks(unittest.TestCase):
    def test_default_cli_is_an_offline_plan(self):
        with patch.object(sys, "argv", ["eval_deepseek.py"]), patch.object(ds, "environment") as secret, \
                patch.object(ds, "companion") as launch, contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ds.main(), 0)
            secret.assert_not_called()
            launch.assert_not_called()

    def test_cap_and_followup_are_validated_before_any_launch(self):
        for cases, count in [([], 1), (["T01"], 0), (["T01"], 8), (["R02"], 1), (["R02","R01"], 2),
                             (["P01", "P01"], 2), (["R01", "R02"], 1), (["file"], 1)]:
            with self.subTest(cases=cases), self.assertRaises(ds.CheckError):
                ds.plan(cases, count)
        with patch.object(sys, "argv", ["eval_deepseek.py", "--liv"]), contextlib.redirect_stderr(io.StringIO()), \
                self.assertRaises(SystemExit):
            ds.main()

    def test_immutable_material_and_fixed_recipients(self):
        jobs = ds.plan(ds.CASES, 7)
        self.assertEqual(jobs[1][2], jobs[-1][2])
        self.assertEqual([case for case, m, _, _ in jobs if m == ds.PRO], ["P01"])
        self.assertEqual([case for case, _, _, jpeg in jobs if jpeg], ["I01", "I02"])
        self.assertTrue(all(jpeg.startswith(b"\xff\xd8") for _, _, _, jpeg in jobs if jpeg))
        with tempfile.TemporaryDirectory() as folder, patch.object(ds, "FIXTURES", Path(folder)):
            (Path(folder) / "brief.json").write_text("{}", encoding="utf-8")
            with self.assertRaises(ds.CheckError):
                ds.plan(["R01"], 1)

    def test_child_is_not_given_unrelated_credentials_or_proxy(self):
        with patch.dict(os.environ, {"ds-apikey": " example ", "OPENAI_API_KEY": "other",
                                    "HTTP_PROXY": "no", "CODEX_HOME": "no"}, clear=True):
            self.assertEqual({k.lower(): v for k, v in ds.environment().items()}, {"ds-apikey": "example"})
            os.environ["DEEPSEEK_API_KEY"] = "primary"
            self.assertEqual(ds.environment(), {"DEEPSEEK_API_KEY": "primary"})

    def test_failed_turn_only_reports_known_categories_and_verified_counts(self):
        row = dict(error="unexpected upstream data", input_tokens=11, output_tokens=4)
        reason = str(ds.failure(row))
        self.assertIn("11/4", reason)
        self.assertNotIn(row["error"], reason)
        row.update(error="已达到模型输出上限", output_tokens=True)
        self.assertIn("length limit", str(ds.failure(row)))
        self.assertIn("unknown", str(ds.failure(row)))

    def test_only_one_followup_reuses_context_and_no_answers_by_default(self):
        client = Mock()
        def reply(model, prompt, **kwargs):
            answer = REFERENCE if "D1" in prompt else "《晴港》" if kwargs["memory"] else "317"
            return dict(first_visible_ms=1, complete_ms=2, input_tokens=3, output_tokens=4), answer, "thread"
        client.run.side_effect = reply
        jobs = ds.plan(["T01", "R01", "R02", "M01", "P01"], 5)
        with contextlib.redirect_stdout(io.StringIO()):
            rows = ds.measure(client, jobs, 5, False)
        self.assertEqual([c.kwargs["conversation"] for c in client.run.call_args_list], ["", "", "thread", "", ""])
        self.assertEqual([c.kwargs["memory"] for c in client.run.call_args_list], [False, False, False, True, False])
        self.assertEqual(client.call.call_count, 2)
        self.assertTrue(client.call.call_args_list[-1].args[2]["profile"]["private"])
        self.assertNotIn("answer", json.dumps(rows))
        client.reset_mock()
        client.run.side_effect = ds.CheckError("stop")
        with self.assertRaises(ds.CheckError):
            ds.measure(client, jobs, 5, False)
        self.assertEqual(client.run.call_count, 1)

    def test_reject_changed_caps_and_unverified_usage(self):
        bridge = ds.Bridge.__new__(ds.Bridge)
        info = dict(demo=False, recommended_model=ds.FLASH, chat_models=[ds.FLASH,ds.PRO])
        bridge.call = Mock(return_value={"assistant":info})
        bridge.check(False)
        info["chat_models"].append("ollama/chat")
        with self.assertRaises(ds.CheckError):
            bridge.check(False)
        def reply(method, path, data, expected):
            return dict(status="succeeded", output="317", model_id=ds.FLASH, request_id=data["request_id"],
                        input_tokens=5, output_tokens=None)
        bridge.call.side_effect = reply
        with self.assertRaisesRegex(ds.CheckError, "unknown"):
            bridge.run(ds.FLASH, "ask")

    def test_partial_evidence_survives_interruption_and_cannot_be_overwritten(self):
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()):
            path = Path(folder) / "new.json"
            command = ["eval_deepseek.py", "--live", "--executable", "fixture", "--out", str(path),
                       "--cases", "T01", "P01", "--max-calls", "2"]
            bridge = Mock()
            bridge.run.side_effect = [(dict(first_visible_ms=1, complete_ms=2, input_tokens=3, output_tokens=4),
                                       "317", "synthetic-id"), ds.CheckError("no retry")]
            with patch.object(sys, "argv", command), patch.object(ds, "companion",
                    return_value=contextlib.nullcontext(bridge)) as launch:
                with self.assertRaisesRegex(ds.CheckError, "no retry"):
                    ds.main()
                report = json.loads(path.read_text(encoding="utf-8"))
                self.assertFalse(report["complete"])
                self.assertEqual([r["case"] for r in report["rows"]], ["T01"])
                self.assertNotIn("synthetic-id", path.read_text(encoding="utf-8"))
                with self.assertRaisesRegex(ds.CheckError, "new report path"):
                    ds.main()
                self.assertEqual(launch.call_count, 1)

    def test_chart_range_and_secondary_opinion(self):
        self.assertEqual(ds.evaluate("M01", "《晴港》")["status"], "pass")
        self.assertEqual(ds.evaluate("M01", "《晴港》和《雾桥》")["status"], "fail")
        self.assertEqual(ds.evaluate("P01", REFERENCE)["status"], "pass")
        self.assertEqual(ds.evaluate("I01", VISIBLE)["status"], "pass")
        self.assertEqual(ds.evaluate("I02", OBSCURED)["status"], "pass")
        for bad in ["交通支出在30至42元之间。", "交通介于42元和30元之间。", "交通约30—42元。"]:
            with self.subTest(bad=bad):
                result = ds.evaluate("I02", OBSCURED + bad)
                self.assertEqual(result["second_read"]["status"], "fail")
                self.assertEqual(result["status"], "fail")
        result = ds.evaluate("I02", OBSCURED + "餐饮高于交通柱体，且其高度与日用（30元）柱体对比界于30至42元之间。")
        self.assertEqual(result["registered"]["status"], "pass")
        self.assertEqual(result["status"], "review")
        self.assertEqual(ds.evaluate("I02", OBSCURED + "日用与餐饮的金额在30至42元之间。")["status"], "pass")


if __name__ == "__main__":
    unittest.main()
