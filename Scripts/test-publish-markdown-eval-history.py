#!/usr/bin/env python3
"""Unit tests for Scripts/publish-markdown-eval-history.py."""

from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "publish-markdown-eval-history.py"


def _load_module():
    spec = importlib.util.spec_from_file_location("publish_markdown_eval_history", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


MOD = _load_module()


def _sample_scorecard(sha: str, ts: str, policy_rate: float, overall_rate: float) -> dict:
    return {
        "schemaVersion": 2,
        "corpusVersion": "1.0.0",
        "commonMarkSpecVersion": "0.31.2",
        "metadata": {
            "generatedAtISO8601": ts,
            "osVersion": "Version 14.7",
            "gitSHA": sha,
            "gitRef": "main",
        },
        "gate": {"passed": True, "failures": []},
        "overall": {
            "totalCases": 673,
            "passedCases": int(round(673 * overall_rate)),
            "failedCases": 673 - int(round(673 * overall_rate)),
            "passRate": overall_rate,
            "elapsedMs": 42.0,
        },
        "commonMark": {
            "rawTotalCases": 652,
            "rawPassedCases": 400,
            "rawPassRate": 400 / 652,
            "excludedCases": 190,
            "policyAdjustedTotalCases": 462,
            "policyAdjustedPassedCases": int(round(462 * policy_rate)),
            "policyAdjustedPassRate": policy_rate,
            "appliedExclusions": [],
        },
        "mermaidWebView": {
            "totalCases": 8,
            "passedCases": 8,
            "validDiagramCases": 6,
            "validDiagramPassed": 6,
            "malformedFallbackCases": 2,
            "malformedFallbackPassed": 2,
            "domPurifyPassedCases": 8,
            "passRate": 1.0,
            "totalElapsedMs": 120.5,
            "diagrams": [],
        },
        "docsCorpus": {
            "totalFiles": 12,
            "passedFiles": 12,
            "totalLines": 1000,
            "totalElapsedMs": 15.0,
            "passRate": 1.0,
            "files": [],
        },
        "categories": [],
    }


class PublishMarkdownEvalHistoryTests(unittest.TestCase):
    def test_appends_snapshots_and_renders_trend_deltas(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            history_dir = root / "eval-history"
            summary_md = root / "summary.md"

            sc1 = root / "sc1.json"
            sc1.write_text(
                json.dumps(_sample_scorecard("1111111aaaa", "2026-10-01T10:00:00Z", 0.80, 0.60)),
                encoding="utf-8",
            )
            snap1, entries1 = MOD.publish_history(sc1, history_dir)
            self.assertTrue(snap1.is_file())
            self.assertEqual(len(entries1), 1)

            sc2 = root / "sc2.json"
            sc2.write_text(
                json.dumps(_sample_scorecard("2222222bbbb", "2026-10-02T10:00:00Z", 0.85, 0.64)),
                encoding="utf-8",
            )
            snap2, entries2 = MOD.publish_history(sc2, history_dir, summary_out=summary_md)
            self.assertTrue(snap2.is_file())
            self.assertEqual(len(entries2), 2)

            history_doc = json.loads((history_dir / "history.json").read_text(encoding="utf-8"))
            self.assertEqual(history_doc["schemaVersion"], 1)
            self.assertEqual(len(history_doc["entries"]), 2)

            rendered = summary_md.read_text(encoding="utf-8")
            self.assertIn("Markdown Conformance History Trend", rendered)
            self.assertIn("`1111111`", rendered)
            self.assertIn("`2222222`", rendered)
            self.assertIn("+5.0pp", rendered)
            self.assertIn("8/8 (100.0%)", rendered)

    def test_require_mermaid_webview_rejects_null_and_accepts_populated(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            history_dir = root / "eval-history"

            missing_wv = _sample_scorecard("3333333cccc", "2026-10-03T10:00:00Z", 0.85, 0.64)
            missing_wv["mermaidWebView"] = None
            sc_missing = root / "missing.json"
            sc_missing.write_text(json.dumps(missing_wv), encoding="utf-8")

            rc_missing = MOD.main([
                "--scorecard",
                str(sc_missing),
                "--history-dir",
                str(history_dir),
                "--require-mermaid-webview",
            ])
            self.assertEqual(rc_missing, 1)
            self.assertFalse((history_dir / "history.json").exists())

            sc_ok = root / "ok.json"
            sc_ok.write_text(
                json.dumps(_sample_scorecard("4444444dddd", "2026-10-04T10:00:00Z", 0.86, 0.65)),
                encoding="utf-8",
            )
            rc_ok = MOD.main([
                "--scorecard",
                str(sc_ok),
                "--history-dir",
                str(history_dir),
                "--require-mermaid-webview",
            ])
            self.assertEqual(rc_ok, 0)
            self.assertTrue((history_dir / "history.json").is_file())


if __name__ == "__main__":
    unittest.main()
