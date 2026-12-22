#!/usr/bin/env python3
"""Unit tests for Scripts/publish-markdown-benchmark-history.py."""

from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "publish-markdown-benchmark-history.py"


def _load_module():
    spec = importlib.util.spec_from_file_location("publish_markdown_benchmark_history", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


MOD = _load_module()


def _sample_report(sha: str, ts: str, scale: float = 1.0) -> dict:
    return {
        "schema_version": 1,
        "generated_at": ts,
        "git_sha": sha,
        "configuration": "release",
        "tier": "markdown",
        "executed_tests": 8,
        "suites": ["MarkdownCompilerBenchmarkTests"],
        "metrics": {
            "markdown.single_doc_compile": {
                "suite": "MarkdownCompilerBenchmarkTests",
                "measured_ms": round(3.0 * scale, 2),
                "ceiling_ms": 25.0,
            },
            "markdown.large_doc_preview": {
                "suite": "MarkdownCompilerBenchmarkTests",
                "measured_ms": round(40.0 * scale, 2),
                "ceiling_ms": 250.0,
            },
            "markdown.large_doc_preview_html": {
                "suite": "MarkdownCompilerBenchmarkTests",
                "measured_ms": round(30.0 * scale, 2),
                "ceiling_ms": 250.0,
            },
            "markdown.rich_doc_preview_html": {
                "suite": "MarkdownCompilerBenchmarkTests",
                "measured_ms": round(70.0 * scale, 2),
                "ceiling_ms": 400.0,
            },
            "markdown.docs_corpus_preview_41": {
                "suite": "MarkdownCompilerBenchmarkTests",
                "measured_ms": round(280.0 * scale, 2),
                "ceiling_ms": 2000.0,
            },
            "markdown.docs_corpus_preview_html_42": {
                "suite": "MarkdownCompilerBenchmarkTests",
                "measured_ms": round(220.0 * scale, 2),
                "ceiling_ms": 2000.0,
            },
            "markdown.webview_mermaid_preview_render": {
                "suite": "MarkdownCompilerBenchmarkTests",
                "measured_ms": round(400.0 * scale, 2),
                "ceiling_ms": 2000.0,
            },
            "markdown.webview_mermaid_multi_diagram_render": {
                "suite": "MarkdownCompilerBenchmarkTests",
                "measured_ms": round(800.0 * scale, 2),
                "ceiling_ms": 4000.0,
            },
        },
    }


class PublishMarkdownBenchmarkHistoryTests(unittest.TestCase):
    def test_appends_snapshots_and_renders_latency_trend_deltas(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            history_dir = root / "benchmark-history"
            summary_md = root / "summary.md"

            r1 = root / "r1.json"
            r1.write_text(
                json.dumps(_sample_report("1111111aaaa", "2026-12-18T10:00:00Z", scale=1.0)),
                encoding="utf-8",
            )
            snap1, entries1 = MOD.publish_history(r1, history_dir)
            self.assertTrue(snap1.is_file())
            self.assertEqual(len(entries1), 1)

            r2 = root / "r2.json"
            r2.write_text(
                json.dumps(_sample_report("2222222bbbb", "2026-12-19T10:00:00Z", scale=1.1)),
                encoding="utf-8",
            )
            snap2, entries2 = MOD.publish_history(r2, history_dir, summary_out=summary_md)
            self.assertTrue(snap2.is_file())
            self.assertEqual(len(entries2), 2)

            # Re-publishing the exact same (gitSHA, timestamp) deduplicates cleanly.
            _, entries_dedup = MOD.publish_history(r2, history_dir)
            self.assertEqual(len(entries_dedup), 2)

            history_doc = json.loads((history_dir / "history.json").read_text(encoding="utf-8"))
            self.assertEqual(history_doc["schemaVersion"], 1)
            self.assertEqual(len(history_doc["entries"]), 2)

            rendered = summary_md.read_text(encoding="utf-8")
            self.assertIn("## Markdown Benchmark Latency Trend", rendered)
            self.assertIn("`1111111`", rendered)
            self.assertIn("`2222222`", rendered)
            self.assertIn("77.00 (+10.0%)", rendered)
            self.assertIn("880.00 (+10.0%)", rendered)

    def test_cli_returns_nonzero_when_report_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            rc = MOD.main(
                [
                    "--report",
                    str(root / "missing.json"),
                    "--history-dir",
                    str(root / "history"),
                ]
            )
            self.assertEqual(rc, 1)


if __name__ == "__main__":
    unittest.main()
