"""The release checker must catch changed files, missing events and unreported retrieval drift."""

import copy
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import verify_v011 as audit


class DeliveryChecks(unittest.TestCase):
    def test_published_release_matches_both_screen_sizes(self):
        data = audit.load(audit.DATA / "v011-delivery.json")
        basic = audit.verify_receipts(data)
        self.assertEqual(basic["archiveSha256"], data["archives"][audit.SIM]["sha256"])
        self.assertEqual(basic["stages"][-4:], ["restored", "cancelled", "terminal", "answered"])

    def test_only_step_for_step_restarts_and_real_fixture_counts_qualify(self):
        good = audit.load(audit.DATA / "v011-delivery.json")
        for alter in (
            lambda d: d["receipts"].pop("reboot2"),
            lambda d: d["receipts"]["reboot1"]["stages"].remove("cancelled"),
            lambda d: d["receipts"]["rebootse"].update(compact=False),
            lambda d: d["receipts"]["feature1"].update(executableSha256="0" * 64),
            lambda d: d["receipts"]["featurese"].update(verifiedOfflineIndex=True),
            lambda d: d["receipts"]["feature1"]["simulatedModels"].update(selectedAnswers=True),
            lambda d: d["archives"][audit.RECORDS].update(bytes=-1),
            lambda d: d.update(tests=d["release"]),
        ):
            altered = copy.deepcopy(good)
            alter(altered)
            with self.assertRaises(ValueError):
                audit.verify_receipts(altered)

    def test_same_size_change_and_incomplete_archive_are_rejected_before_zip_processing(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / audit.WIN
            value = b"demo"
            reference = dict(sha256=audit.sha(value), bytes=len(value))
            path.write_bytes(value)
            self.assertEqual(audit.pinned_file(path, reference), value)
            for bad in (b"Demo", b"dem", b"demo!"):
                path.write_bytes(bad)
                with self.assertRaises(ValueError):
                    audit.pinned_file(path, reference)

    def test_offline_adapter_checks_reject_missing_or_silent_changes(self):
        ref = [{"variant": "indexed", "id": f"fresh/Q{i:02d}", "refs": [3], "route": "indexed_reranked"}
               for i in range(1, 85)]
        models = ("deepseek/deepseek-flash", "deepseek/deepseek-v4-pro")
        events = [dict(id=r["id"], model=model, refs=[3], route=r["route"]) for r in ref for model in models]
        totals = dict(id="totals", attempted=172, automatic=168, selected=2, retry=168, rejected=2, sent=170, external=0)
        base = dict(schema=1, revision=audit.RELEASE, events=events, totals=totals, race=False,
                    concurrentSimulator=False, fallbacks=0, changed=0)
        busy = copy.deepcopy(base)
        busy.update(concurrentSimulator=True, fallbacks=1, changed=1)
        busy["events"][22].update(route="indexed_fallback_empty", refs=[])

        def run(stressed):
            replies = [dict(events=ref), base, stressed]
            with patch.object(audit.eval_rag_selection, "replay", return_value={"calls": 59, "multiSelected": 12}), \
                    patch.object(audit, "load", side_effect=replies):
                audit.replay_sources(Path("test"), "mac", "applesix")

        run(busy)
        for alter in (lambda d: d.update(changed=0),
                      lambda d: d["events"][22].update(refs=[3]),
                      lambda d: d["events"][23].update(model=models[0]),
                      lambda d: d["totals"].update(sent=171),
                      lambda d: d["events"].pop()):
            altered = copy.deepcopy(busy)
            alter(altered)
            with self.assertRaises(ValueError):
                run(altered)


if __name__ == "__main__":
    unittest.main()
