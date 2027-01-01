#!/usr/bin/env python3
"""Unit tests for Scripts/extract-xctmetrics.py."""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parent / "extract-xctmetrics.py"
SPEC = importlib.util.spec_from_file_location("extract_xctmetrics", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


SAMPLE_PAYLOAD = [
    {
        "testIdentifier": "ExpanderEngineTests/ResourceMetricBenchmarks/testSnippetSearchResourceMetrics()",
        "testRuns": [
            {
                "metrics": [
                    {
                        "identifier": "com.apple.dt.XCTMetric_Memory.physical",
                        "displayName": "Memory Physical",
                        "units": "kB",
                        "measurements": [12000.0, 12500.0, 12200.0],
                    },
                    {
                        "identifier": "com.apple.dt.XCTMetric_CPU.time",
                        "displayName": "CPU Time",
                        "units": "s",
                        "measurements": [0.42, 0.45, 0.44],
                    },
                ]
            }
        ],
    }
]


class ExtractXCTMetricsTests(unittest.TestCase):
    def test_extract_and_pass_within_baseline(self) -> None:
        baselines = {
            "baselines": {
                "ResourceMetricBenchmarks/testSnippetSearchResourceMetrics": {
                    "com.apple.dt.XCTMetric_Memory.physical": {"maxAverage": 65536, "units": "kB"},
                    "com.apple.dt.XCTMetric_CPU.time": {"maxAverage": 5.0, "units": "s"},
                }
            }
        }
        metrics = MODULE.extract_metrics_from_payload(SAMPLE_PAYLOAD)
        self.assertEqual(len(metrics), 2)
        artifact = MODULE.build_trend_artifact(
            metrics,
            baselines,
            commit="abc123",
            ref="refs/heads/main",
            runner="xcode-27",
            enforce_baselines=True,
        )
        self.assertEqual(artifact["metricCount"], 2)
        self.assertEqual(artifact["regressionCount"], 0)
        self.assertEqual(artifact["metrics"][0]["baselineStatus"], "pass")

    def test_cli_fails_when_baseline_regresses_and_enforced(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            input_json = tmp_path / "metrics.json"
            baselines_json = tmp_path / "baselines.json"
            output_json = tmp_path / "trend.json"

            input_json.write_text(json.dumps(SAMPLE_PAYLOAD), encoding="utf-8")
            baselines_json.write_text(
                json.dumps(
                    {
                        "baselines": {
                            "ResourceMetricBenchmarks/testSnippetSearchResourceMetrics": {
                                "com.apple.dt.XCTMetric_Memory.physical": {"maxAverage": 1000, "units": "kB"},
                            }
                        }
                    }
                ),
                encoding="utf-8",
            )

            exit_code = MODULE.main(
                [
                    "--input-json",
                    str(input_json),
                    "--baselines",
                    str(baselines_json),
                    "--output",
                    str(output_json),
                    "--enforce-baselines",
                ]
            )
            self.assertEqual(exit_code, 1)
            written = json.loads(output_json.read_text(encoding="utf-8"))
            self.assertEqual(written["regressionCount"], 1)
            self.assertEqual(written["missingBaselineCount"], 0)
            self.assertEqual(written["regressions"][0]["metricIdentifier"], "com.apple.dt.XCTMetric_Memory.physical")

    def test_cli_fails_when_enforce_baselines_missing_file_or_flag(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            input_json = tmp_path / "metrics.json"
            output_json = tmp_path / "trend.json"
            input_json.write_text(json.dumps(SAMPLE_PAYLOAD), encoding="utf-8")

            exit_no_baselines = MODULE.main(
                [
                    "--input-json",
                    str(input_json),
                    "--output",
                    str(output_json),
                    "--enforce-baselines",
                ]
            )
            self.assertEqual(exit_no_baselines, 2)

            exit_missing_file = MODULE.main(
                [
                    "--input-json",
                    str(input_json),
                    "--baselines",
                    str(tmp_path / "does-not-exist.json"),
                    "--output",
                    str(output_json),
                    "--enforce-baselines",
                ]
            )
            self.assertEqual(exit_missing_file, 2)

    def test_cli_fails_when_configured_baseline_metric_is_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            input_json = tmp_path / "metrics.json"
            baselines_json = tmp_path / "baselines.json"
            output_json = tmp_path / "trend.json"

            input_json.write_text(json.dumps(SAMPLE_PAYLOAD), encoding="utf-8")
            baselines_json.write_text(
                json.dumps(
                    {
                        "baselines": {
                            "ResourceMetricBenchmarks/testSnippetSearchResourceMetrics": {
                                "com.apple.dt.XCTMetric_Memory.physical": {"maxAverage": 65536, "units": "kB"},
                            },
                            "ResourceMetricBenchmarks/testMissingBenchmark": {
                                "com.apple.dt.XCTMetric_CPU.time": {"maxAverage": 2.0, "units": "s"},
                            },
                        }
                    }
                ),
                encoding="utf-8",
            )

            exit_code = MODULE.main(
                [
                    "--input-json",
                    str(input_json),
                    "--baselines",
                    str(baselines_json),
                    "--output",
                    str(output_json),
                    "--enforce-baselines",
                ]
            )
            self.assertEqual(exit_code, 1)
            written = json.loads(output_json.read_text(encoding="utf-8"))
            self.assertEqual(written["regressionCount"], 0)
            self.assertEqual(written["missingBaselineCount"], 1)
            self.assertEqual(
                written["missingBaselines"][0]["testIdentifier"],
                "ResourceMetricBenchmarks/testMissingBenchmark",
            )

    def test_script_does_not_use_subprocess(self) -> None:
        source = SCRIPT_PATH.read_text(encoding="utf-8")
        self.assertNotIn("import subprocess", source)
        self.assertNotIn("subprocess.", source)

    def test_runner_passes_the_plan_without_needing_a_shared_scheme(self) -> None:
        """A package's generated scheme has no custom plan, so `-testPlan` fails in a fresh clone."""
        root = SCRIPT_PATH.parent.parent
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "xcodebuild"
            fake.write_text(
                '#!/bin/bash\necho "metric=$TEST_RUNNER_DEVTYPE_XCTMETRIC"\nprintf "%s\\n" "$@"\nexit 7\n',
                encoding="utf-8",
            )
            fake.chmod(0o755)
            result = subprocess.run(
                [
                    "/bin/bash", str(root / "Scripts/run-resource-metrics.sh"),
                    "--result-bundle", f"{tmp}/none.xcresult", "--output", f"{tmp}/none.json",
                ],
                env={**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}"},
                capture_output=True, text=True, check=False, timeout=60,
            )
        lines = result.stdout.splitlines()
        self.assertEqual(result.returncode, 7, result.stderr)
        self.assertNotIn("-testPlan", lines)
        self.assertIn("metric=1", lines)
        plan = json.loads((root / "ResourceMetrics.xctestplan").read_text(encoding="utf-8"))
        expected = [
            f"-only-testing:{target['target']['name']}/{name}"
            for target in plan["testTargets"] for name in target["selectedTests"]
        ]
        self.assertEqual([line for line in lines if line.startswith("-only-testing:")], expected)

    def test_committed_baselines_and_test_plan_cover_all_eight_benchmarks(self) -> None:
        root = SCRIPT_PATH.parent.parent
        baselines_path = root / "Tests" / "ResourceMetricsBaselines.json"
        test_plan_path = root / "ResourceMetrics.xctestplan"

        baselines_doc = json.loads(baselines_path.read_text(encoding="utf-8"))
        test_plan = json.loads(test_plan_path.read_text(encoding="utf-8"))

        expected_tests = {
            "ResourceMetricBenchmarks/testSnippetSearchResourceMetrics",
            "ResourceMetricBenchmarks/testKeystrokeRingBufferMatchingResourceMetrics",
            "ResourceMetricBenchmarks/testWhisperAudioPayloadWAVConversionResourceMetrics",
            "ResourceMetricBenchmarks/testMarkdownRichTextCompilerResourceMetrics",
            "ResourceMetricBenchmarks/testSnippetStoreResourceMetrics",
            "ResourceMetricBenchmarks/testMacroRendererResourceMetrics",
            "ResourceMetricBenchmarks/testNeuralTTSWAVValidationAndDecodeResourceMetrics",
            "ResourceMetricBenchmarks/testNeuralTTSSynthesisAndCancellationCycleResourceMetrics",
            "ResourceMetricBenchmarks/testCloudSSEReplayAndPrivacyGuardResourceMetrics",
            "ResourceMetricBenchmarks/testRecentSecretFingerprintLedgerResourceMetrics",
            "VoiceStreamingResourceMetricBenchmarks/testVoiceStreamingResourceMetrics",
            "ThumbnailResourceMetricBenchmarks/testThumbnailDecodingResourceMetrics",
        }
        baselines = baselines_doc.get("baselines", {})
        self.assertEqual(set(baselines.keys()), expected_tests)
        self.assertIn("calibration", baselines_doc)

        selected_classes: set[str] = set()
        for target in test_plan.get("testTargets", []):
            selected_classes.update(target.get("selectedTests", []))
        self.assertEqual(
            selected_classes,
            {
                "ResourceMetricBenchmarks",
                "VoiceStreamingResourceMetricBenchmarks",
                "ThumbnailResourceMetricBenchmarks",
            },
        )

        # Build a synthetic payload containing all 8 tests and verify --enforce-baselines passes.
        full_payload = [
            {
                "testIdentifier": f"Target/{test_id}()",
                "testRuns": [
                    {
                        "metrics": [
                            {
                                "identifier": "com.apple.dt.XCTMetric_Memory.physical",
                                "displayName": "Memory Physical",
                                "units": "kB",
                                "measurements": [2048.0, 2100.0],
                            },
                            {
                                "identifier": "com.apple.dt.XCTMetric_Memory.physical_peak",
                                "displayName": "Memory Physical Peak",
                                "units": "kB",
                                "measurements": [32000.0, 32500.0],
                            },
                            {
                                "identifier": "com.apple.dt.XCTMetric_CPU.time",
                                "displayName": "CPU Time",
                                "units": "s",
                                "measurements": [0.25, 0.27],
                            },
                        ]
                    }
                ],
            }
            for test_id in sorted(expected_tests)
        ]
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            input_json = tmp_path / "full-metrics.json"
            output_json = tmp_path / "trend.json"
            input_json.write_text(json.dumps(full_payload), encoding="utf-8")

            exit_code = MODULE.main(
                [
                    "--input-json",
                    str(input_json),
                    "--baselines",
                    str(baselines_path),
                    "--output",
                    str(output_json),
                    "--enforce-baselines",
                ]
            )
            self.assertEqual(exit_code, 0)
            written = json.loads(output_json.read_text(encoding="utf-8"))
            self.assertEqual(written["metricCount"], 36)
            self.assertEqual(written["regressionCount"], 0)
            self.assertEqual(written["missingBaselineCount"], 0)


if __name__ == "__main__":
    unittest.main()
