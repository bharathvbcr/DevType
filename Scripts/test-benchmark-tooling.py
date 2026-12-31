#!/usr/bin/env python3
"""Unit tests for Scripts/run-benchmarks.sh and Scripts/check-benchmark-baseline.py."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BASELINE_PATH = ROOT / "docs" / "benchmarks" / "release-baseline.json"
HOSTED_BASELINE_PATH = ROOT / "docs" / "benchmarks" / "hosted-macos-26-baseline.json"
LIVE_BASELINE_PATH = ROOT / "docs" / "benchmarks" / "live-expansion-baseline.json"
CHECK_SCRIPT = ROOT / "Scripts" / "check-benchmark-baseline.py"
RUN_SCRIPT = ROOT / "Scripts" / "run-benchmarks.sh"
GATE_SCRIPT = ROOT / "Scripts" / "run-benchmark-gate.py"
CALIBRATE_SCRIPT = ROOT / "Scripts" / "calibrate-benchmark-baseline.py"
ROUTE_SCRIPT = ROOT / "Scripts" / "route-benchmark-suites.py"
LIVE_BENCH_SCRIPT = ROOT / "Scripts" / "baseline-bench.sh"
LOCAL_AI_EVAL_SCRIPT = ROOT / "Scripts" / "run-local-ai-eval.sh"
LOCAL_AI_BASELINE_PATH = ROOT / "Eval" / "local-baseline.json"


class BenchmarkBaselineCheckerTests(unittest.TestCase):
    def _make_current_from_baseline(self, overrides: dict[str, float] | None = None) -> dict:
        baseline = json.loads(BASELINE_PATH.read_text(encoding="utf-8"))
        metrics = {}
        for metric_id, entry in baseline["metrics"].items():
            measured = entry["baseline_ms"]
            if overrides and metric_id in overrides:
                measured = overrides[metric_id]
            metrics[metric_id] = {
                "suite": entry["suite"],
                "measured_ms": measured,
                "ceiling_ms": entry["ceiling_ms"],
            }
        return {
            "schema_version": 1,
            "configuration": "release",
            "executed_tests": len(metrics),
            "suites": sorted({m["suite"] for m in metrics.values()}),
            "metrics": metrics,
        }

    def _run_checker(self, current_doc: dict, *extra_args: str) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory(prefix="devtype-bench-check-") as directory:
            current_path = Path(directory) / "current.json"
            current_path.write_text(json.dumps(current_doc), encoding="utf-8")
            return subprocess.run(
                [
                    "python3",
                    str(CHECK_SCRIPT),
                    "--baseline",
                    str(BASELINE_PATH),
                    "--current",
                    str(current_path),
                    *extra_args,
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=10,
            )

    def test_committed_baseline_passes_against_itself(self) -> None:
        result = self._run_checker(self._make_current_from_baseline())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Baseline check passed", result.stdout)

    def test_detects_simulated_2x_regression_against_committed_baseline(self) -> None:
        baseline = json.loads(BASELINE_PATH.read_text(encoding="utf-8"))
        base_b1 = baseline["metrics"]["audit.b1_save_to_snapshot_2000"]["baseline_ms"]
        # 2.1x baseline: well below the 3000 ms ceiling, so only baseline ratio catches it.
        regressed = self._make_current_from_baseline(
            {"audit.b1_save_to_snapshot_2000": base_b1 * 2.1}
        )
        result = self._run_checker(regressed)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("audit.b1_save_to_snapshot_2000", result.stdout)
        self.assertIn("FAIL", result.stdout)
        self.assertIn("regressed", result.stdout)

    def _assert_provisional_or_measured(self, metric_id: str, row: dict) -> None:
        """A row is an openly marked placeholder until a calibration records a measurement."""
        if row.get("provisional") is not True:
            self.assertNotIn("provisional", row, metric_id)
            self.assertRegex(row["provenance"], r"^Measured \d{4}-\d{2}-\d{2} on ", metric_id)

    def test_provisional_rows_regress_as_advisory_but_still_fail_their_ceiling(self) -> None:
        provisional_ids = (
            "app_rule_pacing.hid_backspace_zero_vs_paced_200",
            "app_rule_pacing.hid_unicode_zero_vs_paced_200",
            "app_rule_pacing.pipeline_policy_resolve_5k",
            "app_rule_pacing.rule_store_hit_miss_10k",
            "audit.repeated_phrase_lookup_2000",
            "audit.repetition_detector_eviction_500",
            "audit.tap_callback_repetition_1000",
            "audit.tap_callback_scoped_1000",
            "browser_ax_url.bfs_synthetic_80_nodes_100",
            "browser_ax_url.host_profile_lookup_10k",
            "browser_ax_url.normalize_candidate_10k",
            "browser_ax_url.resolve_blocking_tier2_100",
            "dead_key_tap.chained_and_delete_cancel_1000",
            "dead_key_tap.composed_sequence_1000",
            "dead_key_tap.timeout_reset_virtual_clock_1000",
            "expansion.s6_image_attachment",
            "fill_in_macro.contains_dynamic_default_10k",
            "fill_in_macro.render_nested_sections_mustache_500",
            "library_dir.read_full_2000",
            "library_dir.write_diff_1_of_20",
            "library_dir.write_full_2000",
            "multi_segment.key_sequence_8_segments",
            "multi_segment.tab_form_3_fields",
            "pasteboard.e2e_populated_near_cap_expansion",
            "pasteboard.e2e_populated_rich_text_expansion",
            "pasteboard.snapshot_over_cap_filtered",
            "pasteboard.snapshot_restore_near_cap_4mib",
            "pasteboard.snapshot_restore_rich_text",
            "post_paste.coordinator_dispatch_1000",
            "rtfd.compile_attachments_4",
            "rtfd.e2e_expansion",
            "trigger_alias.conflicts_500x16",
            "trigger_alias.matcher_20k_500x16",
            "trigger_alias.prefix_index_500x16",
            "trigger_alias.search_500x16",
        )
        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            calibration = baseline.get("calibration", {})
            has_recorded_calibration = isinstance(calibration, dict) and bool(
                str(calibration.get("git_sha") or "").strip()
                and str(calibration.get("git_sha")).strip().lower() != "unknown"
            )
            if has_recorded_calibration:
                continue
            for metric_id in provisional_ids:
                self.assertIs(
                    baseline["metrics"][metric_id].get("provisional"),
                    True,
                    f"{baseline_path.name}: {metric_id} awaits its first measurement",
                )

        synthetic_baseline = {
            "schema_version": 1,
            "default_max_regression_factor": 2.0,
            "default_noise_floor_ms": 0.5,
            "metrics": {
                "synthetic.provisional_metric": {
                    "suite": "PostPasteActionCoordinatorTests",
                    "baseline_ms": 5.0,
                    "ceiling_ms": 50.0,
                    "provenance": "Synthetic provisional fixture.",
                    "provisional": True,
                }
            },
        }
        with tempfile.TemporaryDirectory(prefix="devtype-bench-provisional-") as directory:
            baseline_path = Path(directory) / "baseline.json"
            current_path = Path(directory) / "current.json"
            baseline_path.write_text(json.dumps(synthetic_baseline), encoding="utf-8")

            def run_against_synthetic(measured_ms: float) -> subprocess.CompletedProcess[str]:
                current_doc = {
                    "schema_version": 1,
                    "configuration": "release",
                    "executed_tests": 1,
                    "suites": ["PostPasteActionCoordinatorTests"],
                    "metrics": {
                        "synthetic.provisional_metric": {
                            "suite": "PostPasteActionCoordinatorTests",
                            "measured_ms": measured_ms,
                            "ceiling_ms": 50.0,
                        }
                    },
                }
                current_path.write_text(json.dumps(current_doc), encoding="utf-8")
                return subprocess.run(
                    [
                        "python3",
                        str(CHECK_SCRIPT),
                        "--baseline",
                        str(baseline_path),
                        "--current",
                        str(current_path),
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                    timeout=10,
                )

            # Past the regression bound (5.0 * 2.0 + 0.5 = 10.5 ms) but under the 50 ms ceiling:
            # downgraded to ADVISORY with exit 0.
            advisory = run_against_synthetic(32.5)
            self.assertEqual(advisory.returncode, 0, advisory.stdout + advisory.stderr)
            self.assertIn("ADVISORY", advisory.stdout)
            self.assertIn("provisional baseline", advisory.stdout)

            # Above the absolute ceiling: still FAIL with exit 1.
            over_ceiling = run_against_synthetic(51.0)
            self.assertEqual(over_ceiling.returncode, 1, over_ceiling.stdout + over_ceiling.stderr)
            self.assertIn("exceeds ceiling", over_ceiling.stdout)

    def test_forbid_provisional_rejects_provisional_markdown_metrics(self) -> None:
        synthetic_baseline = {
            "schema_version": 1,
            "default_max_regression_factor": 2.5,
            "default_noise_floor_ms": 1.0,
            "metrics": {
                "markdown.large_doc_preview_html": {
                    "suite": "MarkdownCompilerBenchmarkTests",
                    "baseline_ms": 35.0,
                    "ceiling_ms": 250.0,
                    "noise_floor_ms": 1.0,
                    "provenance": "Synthetic provisional Markdown fixture.",
                    "provisional": True,
                },
                "library_dir.read_full_2000": {
                    "suite": "LibraryDirectoryBenchmarkTests",
                    "baseline_ms": 120.0,
                    "ceiling_ms": 400.0,
                    "provenance": "Synthetic provisional non-Markdown fixture.",
                    "provisional": True,
                },
            },
        }
        current_doc = {
            "schema_version": 1,
            "configuration": "release",
            "executed_tests": 2,
            "suites": ["LibraryDirectoryBenchmarkTests", "MarkdownCompilerBenchmarkTests"],
            "metrics": {
                "markdown.large_doc_preview_html": {
                    "suite": "MarkdownCompilerBenchmarkTests",
                    "measured_ms": 35.0,
                    "ceiling_ms": 250.0,
                },
                "library_dir.read_full_2000": {
                    "suite": "LibraryDirectoryBenchmarkTests",
                    "measured_ms": 120.0,
                    "ceiling_ms": 400.0,
                },
            },
        }
        with tempfile.TemporaryDirectory(prefix="devtype-bench-forbid-prov-") as directory:
            baseline_path = Path(directory) / "baseline.json"
            current_path = Path(directory) / "current.json"
            baseline_path.write_text(json.dumps(synthetic_baseline), encoding="utf-8")
            current_path.write_text(json.dumps(current_doc), encoding="utf-8")

            # Strict --forbid-provisional on markdown tier must fail non-zero.
            strict_md = subprocess.run(
                [
                    "python3",
                    str(CHECK_SCRIPT),
                    "--baseline",
                    str(baseline_path),
                    "--current",
                    str(current_path),
                    "--tier",
                    "markdown",
                    "--forbid-provisional",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=10,
            )
            self.assertEqual(strict_md.returncode, 1, strict_md.stdout + strict_md.stderr)
            self.assertIn("provisional baseline forbidden (--forbid-provisional)", strict_md.stdout)

            # --forbid-provisional-suites MarkdownCompilerBenchmarkTests fails on full tier
            # because Markdown metric is provisional, while not failing the unrelated suite.
            suite_strict = subprocess.run(
                [
                    "python3",
                    str(CHECK_SCRIPT),
                    "--baseline",
                    str(baseline_path),
                    "--current",
                    str(current_path),
                    "--tier",
                    "full",
                    "--forbid-provisional-suites",
                    "MarkdownCompilerBenchmarkTests",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=10,
            )
            self.assertEqual(suite_strict.returncode, 1, suite_strict.stdout + suite_strict.stderr)
            self.assertIn(
                "provisional baseline forbidden for suite 'MarkdownCompilerBenchmarkTests'",
                suite_strict.stdout,
            )
            self.assertNotIn(
                "provisional baseline forbidden for suite 'LibraryDirectoryBenchmarkTests'",
                suite_strict.stdout,
            )

            # Clearing provisional on the Markdown metric lets --forbid-provisional-suites pass
            # even when LibraryDirectoryBenchmarkTests stays provisional.
            synthetic_baseline["metrics"]["markdown.large_doc_preview_html"].pop("provisional")
            baseline_path.write_text(json.dumps(synthetic_baseline), encoding="utf-8")
            suite_pass = subprocess.run(
                [
                    "python3",
                    str(CHECK_SCRIPT),
                    "--baseline",
                    str(baseline_path),
                    "--current",
                    str(current_path),
                    "--tier",
                    "full",
                    "--forbid-provisional-suites",
                    "MarkdownCompilerBenchmarkTests",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=10,
            )
            self.assertEqual(suite_pass.returncode, 0, suite_pass.stdout + suite_pass.stderr)

    def test_detects_ceiling_violation(self) -> None:
        regressed = self._make_current_from_baseline({"snippet_store.async_dispatch_2000": 1.25})
        result = self._run_checker(regressed)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("exceeds ceiling", result.stdout)

    def test_sub_millisecond_calibrated_noise_floor_rejects_5x_slowdowns(self) -> None:
        # Small jitter within the calibrated noise floor passes (0.015 ms <= allowed 0.02 ms).
        noisy_ok = self._make_current_from_baseline({"audit.b6_clip_window": 0.015})
        ok_result = self._run_checker(noisy_ok)
        self.assertEqual(ok_result.returncode, 0, ok_result.stdout + ok_result.stderr)

        # Synthetic 5x slowdowns on sub-millisecond hot paths must fail on both baselines.
        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            for metric_id in (
                "audit.b6_clip_window",
                "selection_monitor.hop_ms",
                "audit.p2_prefix_index_1000",
            ):
                base_ms = baseline["metrics"][metric_id]["baseline_ms"]
                metrics = {
                    mid: {
                        "suite": entry["suite"],
                        "measured_ms": base_ms * 5.0 if mid == metric_id else entry["baseline_ms"],
                        "ceiling_ms": entry["ceiling_ms"],
                    }
                    for mid, entry in baseline["metrics"].items()
                }
                current_doc = {
                    "schema_version": 1,
                    "configuration": "release",
                    "executed_tests": len(metrics),
                    "suites": sorted({m["suite"] for m in metrics.values()}),
                    "metrics": metrics,
                }
                with tempfile.TemporaryDirectory(prefix="devtype-bench-subms-") as directory:
                    current_path = Path(directory) / "current.json"
                    current_path.write_text(json.dumps(current_doc), encoding="utf-8")
                    fail_result = subprocess.run(
                        [
                            "python3",
                            str(CHECK_SCRIPT),
                            "--baseline",
                            str(baseline_path),
                            "--current",
                            str(current_path),
                        ],
                        capture_output=True,
                        text=True,
                        check=False,
                        timeout=10,
                    )
                    self.assertEqual(
                        fail_result.returncode,
                        1,
                        f"{baseline_path.name} failed to reject 5x slowdown on {metric_id}: "
                        f"{fail_result.stdout}{fail_result.stderr}",
                    )
                    self.assertIn(metric_id, fail_result.stdout)
                    self.assertIn("FAIL", fail_result.stdout)

    def test_pr_tier_baseline_check_filters_to_pr_suites(self) -> None:
        baseline = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))
        pr_suites = {
            "AppRulePacingBenchmarkTests",
            "AuditBenchmarkTests",
            "BrowserAXURLBenchmarkTests",
            "CloudAITransformBenchmarkTests",
            "DeadKeyTapBenchmarkTests",
            "ExpansionHotPathBenchmarkTests",
            "FillInMacroBenchmarkTests",
            "LibraryDirectoryBenchmarkTests",
            "MarkdownCompilerBenchmarkTests",
            "MultiSegmentExpansionBenchmarkTests",
            "PasteboardSnapshotBenchmarkTests",
            "RTFDCompilerBenchmarkTests",
            "SelectionMonitorBenchmarkTests",
            "TriggerAliasScalingBenchmarkTests",
            "TriggerConflictTests",
        }
        pr_metrics = {
            mid: {
                "suite": entry["suite"],
                "measured_ms": entry["baseline_ms"],
                "ceiling_ms": entry["ceiling_ms"],
            }
            for mid, entry in baseline["metrics"].items()
            if entry["suite"] in pr_suites
        }
        current_doc = {
            "schema_version": 1,
            "configuration": "release",
            "tier": "pr",
            "executed_tests": len(pr_metrics),
            "suites": sorted(pr_suites),
            "metrics": pr_metrics,
        }
        with tempfile.TemporaryDirectory(prefix="devtype-bench-pr-") as directory:
            current_path = Path(directory) / "current.json"
            current_path.write_text(json.dumps(current_doc), encoding="utf-8")
            result = subprocess.run(
                [
                    "python3",
                    str(CHECK_SCRIPT),
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--current",
                    str(current_path),
                    "--tier",
                    "pr",
                    "--strict-new",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_missing_baseline_metric_fails(self) -> None:
        current = self._make_current_from_baseline()
        del current["metrics"]["voice_streaming.reconciler_500x3"]
        result = self._run_checker(current)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("missing from current report", result.stdout)

    def test_markdown_summary_output(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-bench-md-") as directory:
            current_path = Path(directory) / "current.json"
            summary_path = Path(directory) / "summary.md"
            current_path.write_text(json.dumps(self._make_current_from_baseline()), encoding="utf-8")
            result = subprocess.run(
                [
                    "python3",
                    str(CHECK_SCRIPT),
                    "--baseline",
                    str(BASELINE_PATH),
                    "--current",
                    str(current_path),
                    "--markdown-summary",
                    str(summary_path),
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            summary = summary_path.read_text(encoding="utf-8")
            self.assertIn("## Release Benchmark Baseline Comparison", summary)
            self.assertIn("`audit.b1_save_to_snapshot_2000`", summary)


    def test_committed_hosted_and_live_baselines_pass_strict_new_against_themselves(self) -> None:
        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH, LIVE_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            metrics = {
                metric_id: {
                    "suite": entry["suite"],
                    "measured_ms": entry["baseline_ms"],
                    "ceiling_ms": entry["ceiling_ms"],
                }
                for metric_id, entry in baseline["metrics"].items()
            }
            current_doc = {
                "schema_version": 1,
                "configuration": "release",
                "executed_tests": len(metrics),
                "suites": sorted({m["suite"] for m in metrics.values()}),
                "metrics": metrics,
            }
            with tempfile.TemporaryDirectory(prefix="devtype-bench-strict-") as directory:
                current_path = Path(directory) / "current.json"
                current_path.write_text(json.dumps(current_doc), encoding="utf-8")
                result = subprocess.run(
                    [
                        "python3",
                        str(CHECK_SCRIPT),
                        "--baseline",
                        str(baseline_path),
                        "--current",
                        str(current_path),
                        "--strict-new",
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                    timeout=10,
                )
                self.assertEqual(result.returncode, 0, f"{baseline_path.name}: {result.stdout}{result.stderr}")

                # Adding an unbaselined metric must fail closed under --strict-new.
                current_doc["metrics"]["unbaselined.extra_metric"] = {
                    "suite": "ExtraSuite",
                    "measured_ms": 1.0,
                    "ceiling_ms": 10.0,
                }
                current_path.write_text(json.dumps(current_doc), encoding="utf-8")
                strict_fail = subprocess.run(
                    [
                        "python3",
                        str(CHECK_SCRIPT),
                        "--baseline",
                        str(baseline_path),
                        "--current",
                        str(current_path),
                        "--strict-new",
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                    timeout=10,
                )
                self.assertEqual(strict_fail.returncode, 1, strict_fail.stdout + strict_fail.stderr)
                self.assertIn("--strict-new", strict_fail.stdout)

    def test_non_literal_and_pre_delivery_audit_metrics_are_baselined(self) -> None:
        expected_ids = (
            "audit.p2_viable_extension_500",
            "audit.p2_viable_extension_2000",
            "audit.p2_viable_extension_8000",
            "audit.pre_delivery_script_spawn_10",
            "audit.pre_delivery_url_cache_hit_10k",
            "audit.pre_delivery_url_resolve_stub_100",
            "audit.r1_regex_bound_1k",
            "audit.r2_param_bound_1k",
        )
        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            metrics = baseline["metrics"]
            for metric_id in expected_ids:
                self.assertIn(metric_id, metrics, f"{metric_id} missing from {baseline_path.name}")
                self.assertEqual(metrics[metric_id]["suite"], "AuditBenchmarkTests")
                self.assertGreater(metrics[metric_id]["baseline_ms"], 0)
                self.assertGreaterEqual(
                    metrics[metric_id]["ceiling_ms"],
                    metrics[metric_id]["baseline_ms"],
                )

    def test_tap_image_and_post_paste_metrics_are_baselined(self) -> None:
        expected = {
            "audit.repeated_phrase_lookup_2000": "AuditBenchmarkTests",
            "audit.repetition_detector_eviction_500": "AuditBenchmarkTests",
            "audit.tap_callback_repetition_1000": "AuditBenchmarkTests",
            "audit.tap_callback_scoped_1000": "AuditBenchmarkTests",
            "expansion.s6_image_attachment": "ExpansionHotPathBenchmarkTests",
            "pasteboard.e2e_populated_near_cap_expansion": "PasteboardSnapshotBenchmarkTests",
            "pasteboard.e2e_populated_rich_text_expansion": "PasteboardSnapshotBenchmarkTests",
            "pasteboard.snapshot_over_cap_filtered": "PasteboardSnapshotBenchmarkTests",
            "pasteboard.snapshot_restore_near_cap_4mib": "PasteboardSnapshotBenchmarkTests",
            "pasteboard.snapshot_restore_rich_text": "PasteboardSnapshotBenchmarkTests",
            "post_paste.coordinator_dispatch_1000": "PostPasteActionCoordinatorTests",
        }
        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            metrics = baseline["metrics"]
            for metric_id, suite in expected.items():
                self.assertIn(metric_id, metrics, f"{metric_id} missing from {baseline_path.name}")
                self.assertEqual(metrics[metric_id]["suite"], suite)
                self.assertGreater(metrics[metric_id]["baseline_ms"], 0)
                self.assertGreaterEqual(
                    metrics[metric_id]["ceiling_ms"],
                    metrics[metric_id]["baseline_ms"],
                )

    def test_multi_segment_rtfd_alias_and_directory_metrics_are_baselined(self) -> None:
        expected = {
            "audit.b1_directory_save_to_snapshot_2000": "AuditBenchmarkTests",
            "expansion.s7_multi_segment_key": "ExpansionHotPathBenchmarkTests",
            "expansion.s8_rtfd_with_image": "ExpansionHotPathBenchmarkTests",
            "expansion.s9_alias_dense_library_2000": "ExpansionHotPathBenchmarkTests",
            "palette.q7_alias_dense_search_2000": "PaletteSearchBenchmarkTests",
            "snippet_store.async_dispatch_directory_2000": "SnippetStoreAsyncMutationTests",
            "trigger_conflict.single_candidate_alias_dense_2000": "TriggerConflictTests",
        }
        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            metrics = baseline["metrics"]
            for metric_id, suite in expected.items():
                self.assertIn(metric_id, metrics, f"{metric_id} missing from {baseline_path.name}")
                self.assertEqual(metrics[metric_id]["suite"], suite)
                self._assert_provisional_or_measured(metric_id, metrics[metric_id])
                self.assertGreater(metrics[metric_id]["baseline_ms"], 0)
                self.assertGreaterEqual(
                    metrics[metric_id]["ceiling_ms"],
                    metrics[metric_id]["baseline_ms"],
                )

    def test_voice_finish_metrics_are_baselined(self) -> None:
        expected = (
            "voice_finish.deterministic_corrector_dict_100",
            "voice_finish.transcript_diff_500_tokens",
            "voice_finish.flac_encode_5s_48k",
            "voice_finish.stop_to_insert_pipeline",
        )
        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            metrics = baseline["metrics"]
            for metric_id in expected:
                self.assertIn(metric_id, metrics, f"{metric_id} missing from {baseline_path.name}")
                self.assertEqual(metrics[metric_id]["suite"], "VoiceDictationFinishBenchmarkTests")
                self.assertGreater(metrics[metric_id]["baseline_ms"], 0)
                self.assertGreaterEqual(
                    metrics[metric_id]["ceiling_ms"],
                    metrics[metric_id]["baseline_ms"],
                )

    def test_voice_synthesis_metrics_are_baselined(self) -> None:
        expected = (
            "voice_synthesis.wav_validate_decode_pcm16",
            "voice_synthesis.wav_validate_decode_float32",
            "voice_synthesis.time_to_first_audio",
            "voice_synthesis.dictation_preemption",
        )
        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            metrics = baseline["metrics"]
            for metric_id in expected:
                self.assertIn(metric_id, metrics, f"{metric_id} missing from {baseline_path.name}")
                self.assertEqual(metrics[metric_id]["suite"], "VoiceSynthesisBenchmarkTests")
                self._assert_provisional_or_measured(metric_id, metrics[metric_id])
                self.assertGreater(metrics[metric_id]["baseline_ms"], 0)
                self.assertGreaterEqual(
                    metrics[metric_id]["ceiling_ms"],
                    metrics[metric_id]["baseline_ms"],
                )

    def test_hot_path_ax_dead_key_pacing_and_fill_in_metrics_are_baselined(self) -> None:
        expected = {
            "app_rule_pacing.hid_backspace_zero_vs_paced_200": "AppRulePacingBenchmarkTests",
            "app_rule_pacing.hid_unicode_zero_vs_paced_200": "AppRulePacingBenchmarkTests",
            "app_rule_pacing.pipeline_policy_resolve_5k": "AppRulePacingBenchmarkTests",
            "app_rule_pacing.rule_store_hit_miss_10k": "AppRulePacingBenchmarkTests",
            "browser_ax_url.bfs_synthetic_80_nodes_100": "BrowserAXURLBenchmarkTests",
            "browser_ax_url.host_profile_lookup_10k": "BrowserAXURLBenchmarkTests",
            "browser_ax_url.normalize_candidate_10k": "BrowserAXURLBenchmarkTests",
            "browser_ax_url.resolve_blocking_tier2_100": "BrowserAXURLBenchmarkTests",
            "dead_key_tap.chained_and_delete_cancel_1000": "DeadKeyTapBenchmarkTests",
            "dead_key_tap.composed_sequence_1000": "DeadKeyTapBenchmarkTests",
            "dead_key_tap.timeout_reset_virtual_clock_1000": "DeadKeyTapBenchmarkTests",
            "fill_in_macro.contains_dynamic_default_10k": "FillInMacroBenchmarkTests",
            "fill_in_macro.render_nested_sections_mustache_500": "FillInMacroBenchmarkTests",
        }
        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            metrics = baseline["metrics"]
            for metric_id, suite in expected.items():
                self.assertIn(metric_id, metrics, f"{metric_id} missing from {baseline_path.name}")
                self.assertEqual(metrics[metric_id]["suite"], suite)
                self._assert_provisional_or_measured(metric_id, metrics[metric_id])
                self.assertGreater(metrics[metric_id]["baseline_ms"], 0)
                self.assertGreaterEqual(
                    metrics[metric_id]["ceiling_ms"],
                    metrics[metric_id]["baseline_ms"],
                )

    def test_ci_local_enforces_strict_new_against_release_baseline(self) -> None:
        ci_local = (ROOT / "Scripts" / "ci-local.sh").read_text(encoding="utf-8")
        self.assertIn("check-benchmark-baseline.py", ci_local)
        self.assertIn('--baseline "${ROOT}/docs/benchmarks/release-baseline.json"', ci_local)
        self.assertIn("--strict-new", ci_local)


class HostedBenchmarkJobTests(unittest.TestCase):
    def test_hosted_jobs_run_blocking_paired_pr_and_advisory_full_gate_until_calibrated(self) -> None:
        # benchmark-pr runs paired base-versus-head comparison on the same xcode-27 runner
        # without continue-on-error: true; the static-baseline full benchmark job stays advisory
        # until calibrate-benchmarks.yml lands recorded hosted measurements.
        ci = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")

        pr_body = ci.split("\n  benchmark-pr:\n", 1)[1].split("\n  benchmark:\n", 1)[0]
        pr_header = pr_body.split("\n    steps:\n", 1)[0]
        self.assertIn("runs-on: xcode-27", pr_header)
        self.assertIn("timeout-minutes: 45", pr_header)
        self.assertNotIn("continue-on-error: true", pr_header)
        self.assertIn("if: github.event_name == 'pull_request'", pr_header)
        self.assertNotIn("run-benchmarks", pr_header)
        self.assertIn("uses: ./.github/actions/swift-build-cache", pr_body)
        self.assertIn("--tier pr", pr_body)
        self.assertIn("--baseline docs/benchmarks/hosted-macos-26-baseline.json", pr_body)
        self.assertIn('--compare-base-ref "${{ github.event.pull_request.base.sha }}"', pr_body)
        self.assertIn("--strict-new", pr_body)
        self.assertIn("--max-retries 1", pr_body)

        full_body = ci.split("\n  benchmark:\n", 1)[1].split("\n  markdown-eval:\n", 1)[0]
        full_header = full_body.split("\n    steps:\n", 1)[0]
        self.assertIn("runs-on: xcode-27", full_header)
        self.assertIn("continue-on-error: true", full_header)
        self.assertIn("github.event_name == 'workflow_call'", full_header)
        self.assertIn("github.event_name == 'workflow_dispatch'", full_header)
        self.assertIn("(github.event_name == 'push' && github.ref == 'refs/heads/main')", full_header)
        self.assertIn(
            "(github.event_name == 'pull_request' && contains(github.event.pull_request.labels.*.name, 'run-benchmarks'))",
            full_header,
        )
        self.assertIn("--tier full", full_body)
        self.assertNotIn("--compare-base-ref", full_body)
        self.assertIn("--baseline docs/benchmarks/hosted-macos-26-baseline.json", full_body)
        self.assertIn("--strict-new", full_body)
        self.assertIn("--max-retries 1", full_body)

    def test_blocking_markdown_benchmark_job_and_history_archiving_in_ci(self) -> None:
        # The Markdown gate is blocking (no continue-on-error: true) and enforces
        # --forbid-provisional; benchmark-markdown-history archives main pushes with
        # continue-on-error: true bookkeeping.
        ci = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        md_body = ci.split("\n  benchmark-markdown:\n", 1)[1].split(
            "\n  benchmark-markdown-history:\n", 1
        )[0]
        md_header = md_body.split("\n    steps:\n", 1)[0]
        self.assertIn("runs-on: xcode-27", md_header)
        self.assertIn("timeout-minutes: 30", md_header)
        self.assertNotIn("continue-on-error: true", md_header)
        self.assertIn("github.event_name == 'pull_request'", md_header)
        self.assertIn("github.event_name == 'workflow_call'", md_header)
        self.assertIn("github.event_name == 'workflow_dispatch'", md_header)
        self.assertIn("(github.event_name == 'push' && github.ref == 'refs/heads/main')", md_header)
        self.assertIn("uses: ./.github/actions/swift-build-cache", md_body)
        self.assertIn("--tier markdown", md_body)
        self.assertIn("--baseline docs/benchmarks/hosted-macos-26-baseline.json", md_body)
        self.assertIn("--output .build/benchmark-report-markdown.json", md_body)
        self.assertIn("--strict-new", md_body)
        self.assertIn("--forbid-provisional", md_body)
        self.assertIn("--max-retries 1", md_body)

        hist_body = ci.split("\n  benchmark-markdown-history:\n", 1)[1].split(
            "\n  resource-metrics-filter:\n", 1
        )[0]
        hist_header = hist_body.split("\n    steps:\n", 1)[0]
        self.assertIn("needs: [benchmark-markdown]", hist_header)
        self.assertIn("if: github.event_name == 'push' && github.ref == 'refs/heads/main'", hist_header)
        self.assertIn("continue-on-error: true", hist_header)
        self.assertIn("contents: write", hist_header)
        self.assertIn("Scripts/publish-markdown-benchmark-history.py", hist_body)
        self.assertIn("benchmark-history", hist_body)

        release_yml = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("--forbid-provisional-suites MarkdownCompilerBenchmarkTests", release_yml)

    def test_hosted_baseline_contains_all_eight_non_provisional_markdown_metrics(self) -> None:
        baseline = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))
        metrics = baseline["metrics"]
        expected_ids = (
            "markdown.single_doc_compile",
            "markdown.large_doc_preview",
            "markdown.large_doc_preview_html",
            "markdown.rich_doc_preview_html",
            "markdown.docs_corpus_preview_41",
            "markdown.docs_corpus_preview_html_42",
            "markdown.webview_mermaid_preview_render",
            "markdown.webview_mermaid_multi_diagram_render",
        )
        markdown_entries = {
            mid: entry
            for mid, entry in metrics.items()
            if entry.get("suite") == "MarkdownCompilerBenchmarkTests"
        }
        self.assertEqual(set(markdown_entries.keys()), set(expected_ids))
        for metric_id in expected_ids:
            entry = markdown_entries[metric_id]
            self.assertNotIn("provisional", entry, f"{metric_id} must be non-provisional on hosted runners")
            self.assertGreater(entry["baseline_ms"], 0)
            self.assertGreaterEqual(entry["ceiling_ms"], entry["baseline_ms"])
            self.assertIn("noise_floor_ms", entry)
            self.assertRegex(entry["provenance"], r"macos-26|xcode-27")

    def test_markdown_tier_gate_runs_eight_metrics_and_blocks_regressions(self) -> None:
        baseline = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))
        md_metrics = {
            mid: {
                "suite": entry["suite"],
                "measured_ms": entry["baseline_ms"],
                "ceiling_ms": entry["ceiling_ms"],
            }
            for mid, entry in baseline["metrics"].items()
            if entry["suite"] == "MarkdownCompilerBenchmarkTests"
        }
        self.assertEqual(len(md_metrics), 8)

        with tempfile.TemporaryDirectory(prefix="devtype-bench-md-tier-") as tmp:
            tmp_dir = Path(tmp)
            pass_runner = tmp_dir / "pass-runner.sh"
            pass_payload = json.dumps(
                {
                    "schema_version": 1,
                    "configuration": "release",
                    "tier": "markdown",
                    "executed_tests": 8,
                    "suites": ["MarkdownCompilerBenchmarkTests"],
                    "metrics": md_metrics,
                }
            )
            pass_runner.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'OUT=""; TIER=""\n'
                'while [[ $# -gt 0 ]]; do\n'
                '  case "$1" in\n'
                '    --output) OUT="$2"; shift 2 ;;\n'
                '    --tier) TIER="$2"; shift 2 ;;\n'
                '    *) shift ;;\n'
                '  esac\n'
                'done\n'
                '[[ "${TIER}" == "markdown" ]] || exit 99\n'
                f"cat <<'JSON' > \"${{OUT}}\"\n{pass_payload}\nJSON\n",
                encoding="utf-8",
            )
            pass_runner.chmod(0o755)

            out_pass = tmp_dir / "benchmark-report-markdown.json"
            pass_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "markdown",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--output",
                    str(out_pass),
                    "--runner-script",
                    str(pass_runner),
                    "--strict-new",
                    "--forbid-provisional",
                    "--max-retries",
                    "1",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(pass_res.returncode, 0, pass_res.stdout + pass_res.stderr)
            self.assertIn("8 metrics verified", pass_res.stdout)

            # Simulate a regression in a measured (non-provisional) Markdown metric past its
            # allowed bound: the gate must fail non-zero after retry.
            regressed_metrics = {k: dict(v) for k, v in md_metrics.items()}
            regressed_metrics["markdown.large_doc_preview"]["measured_ms"] = 300.0
            fail_payload = json.dumps(
                {
                    "schema_version": 1,
                    "configuration": "release",
                    "tier": "markdown",
                    "executed_tests": 8,
                    "suites": ["MarkdownCompilerBenchmarkTests"],
                    "metrics": regressed_metrics,
                }
            )
            fail_runner = tmp_dir / "fail-runner.sh"
            fail_runner.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                'OUT=""\n'
                'while [[ $# -gt 0 ]]; do\n'
                '  case "$1" in\n'
                '    --output) OUT="$2"; shift 2 ;;\n'
                '    *) shift ;;\n'
                '  esac\n'
                'done\n'
                f"cat <<'JSON' > \"${{OUT}}\"\n{fail_payload}\nJSON\n",
                encoding="utf-8",
            )
            fail_runner.chmod(0o755)

            fail_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "markdown",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--output",
                    str(tmp_dir / "benchmark-report-markdown-fail.json"),
                    "--runner-script",
                    str(fail_runner),
                    "--strict-new",
                    "--forbid-provisional",
                    "--max-retries",
                    "1",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(fail_res.returncode, 1, fail_res.stdout + fail_res.stderr)
            self.assertIn("markdown.large_doc_preview ", fail_res.stdout)
            self.assertIn("after bounded single retry", fail_res.stderr)

    def test_calibration_workflow_opens_pr_and_never_auto_merges(self) -> None:
        workflow = (ROOT / ".github/workflows/calibrate-benchmarks.yml").read_text(encoding="utf-8")
        self.assertIn("workflow_dispatch:", workflow)
        self.assertIn("schedule:", workflow)
        self.assertIn("runs-on: xcode-27", workflow)
        self.assertIn("Scripts/calibrate-benchmark-baseline.py", workflow)
        self.assertIn("actions/create-github-app-token@", workflow)
        self.assertIn("BENCHMARK_CALIBRATION_APP_ID", workflow)
        self.assertIn("BENCHMARK_CALIBRATION_APP_PRIVATE_KEY", workflow)
        self.assertIn("secrets.GITHUB_TOKEN", workflow)
        self.assertIn("::warning::", workflow)
        self.assertIn("gh pr create", workflow)
        self.assertNotIn("gh pr merge", workflow)
        self.assertNotIn("--auto", workflow)

    def test_package_manifest_defines_release_clean_benchmark_target_with_shield(self) -> None:
        manifest = (ROOT / "Package.swift").read_text(encoding="utf-8")
        self.assertIn('name: "DevTypeBenchmarkTests"', manifest)
        self.assertIn('DEVTYPE_BENCH_ONLY', manifest)
        blocks = manifest.split(".testTarget(")[1:]
        self.assertTrue(blocks)
        for block in blocks:
            body = block.split("\n        )", 1)[0]
            self.assertIn('"TestWindowShield"', body)

    def test_live_baseline_workflow_enforces_live_expansion_baseline_and_isolation(self) -> None:
        workflow = (ROOT / ".github/workflows/baseline-benchmark.yml").read_text(encoding="utf-8")
        self.assertIn("runs-on: [self-hosted, macOS, ARM64, devtype-gui-bench]", workflow)
        self.assertIn("DEVTYPE_ISOLATED_BENCH_RUNNER", workflow)
        self.assertIn("--baseline docs/benchmarks/live-expansion-baseline.json", workflow)
        self.assertIn("--strict-new", workflow)
        self.assertIn('--markdown-summary "${GITHUB_STEP_SUMMARY}"', workflow)

    def test_live_compatibility_workflow_gates_five_surfaces_and_safari_harness(self) -> None:
        workflow = (ROOT / ".github/workflows/live-compatibility.yml").read_text(encoding="utf-8")
        self.assertIn("schedule:", workflow)
        self.assertIn("branches: [main]", workflow)
        self.assertIn("pull_request:", workflow)
        self.assertIn("run-live-compat", workflow)
        self.assertIn("vars.BASELINE_BENCH_RUNNER == 'true'", workflow)
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", workflow)
        self.assertIn("runs-on: [self-hosted, macOS, ARM64, devtype-gui-bench]", workflow)
        self.assertIn("DEVTYPE_ISOLATED_BENCH_RUNNER", workflow)
        self.assertIn("appkit,safari-webkit,chromium,terminal,ide-electron", workflow)
        self.assertIn("./Scripts/safari-harness.sh", workflow)
        self.assertIn("live-compatibility-baseline-bench", workflow)
        self.assertIn("live-compatibility-safari-harness", workflow)

    def test_live_compatibility_workflow_runs_safari_harness_on_automatic_triggers(self) -> None:
        workflow = (ROOT / ".github/workflows/live-compatibility.yml").read_text(encoding="utf-8")
        self.assertIn(
            "if: github.event_name != 'workflow_dispatch' || inputs.run_safari_harness\n", workflow
        )
        self.assertNotIn("inputs.run_safari_harness != false", workflow)

    def test_release_gate_names_its_surfaces_for_both_the_run_and_the_comparison(self) -> None:
        workflow = (ROOT / ".github/workflows/baseline-benchmark.yml").read_text(encoding="utf-8")
        self.assertIn("BENCH_SURFACES: appkit,safari-webkit,chromium\n", workflow)
        self.assertEqual(workflow.count('--surfaces "${BENCH_SURFACES}"'), 2)

    def _check_live(self, metrics: dict, *extra_args: str) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory(prefix="devtype-live-check-") as directory:
            current_path = Path(directory) / "current.json"
            current_path.write_text(json.dumps({"metrics": metrics}), encoding="utf-8")
            return subprocess.run(
                [
                    "python3",
                    str(CHECK_SCRIPT),
                    "--baseline",
                    str(LIVE_BASELINE_PATH),
                    "--current",
                    str(current_path),
                    "--strict-new",
                    *extra_args,
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=10,
            )

    def test_surfaces_filter_requires_only_the_surfaces_that_ran(self) -> None:
        baseline = json.loads(LIVE_BASELINE_PATH.read_text(encoding="utf-8"))["metrics"]
        ran = {
            metric_id: {"suite": entry["suite"], "measured_ms": entry["baseline_ms"]}
            for metric_id, entry in baseline.items()
            if metric_id.split(".")[1] in ("appkit", "safari-webkit", "chromium")
        }
        surfaces = ("--surfaces", "appkit,safari-webkit,chromium")

        unfiltered = self._check_live(ran)
        self.assertEqual(unfiltered.returncode, 1, unfiltered.stdout + unfiltered.stderr)
        self.assertIn("missing from current report", unfiltered.stdout)

        filtered = self._check_live(ran, *surfaces)
        self.assertEqual(filtered.returncode, 0, filtered.stdout + filtered.stderr)
        self.assertIn("51 metrics verified", filtered.stdout)

        # A row missing from a surface that did run still fails.
        incomplete = dict(ran)
        del incomplete["live.chromium.s1_plain_text.total_p50"]
        self.assertEqual(self._check_live(incomplete, *surfaces).returncode, 1)

        # A misspelled surface must not silently check nothing.
        self.assertEqual(self._check_live(ran, "--surfaces", "appkit,safari").returncode, 2)

    def test_live_expansion_baseline_covers_all_five_surfaces(self) -> None:
        data = json.loads(LIVE_BASELINE_PATH.read_text(encoding="utf-8"))
        metrics = data["metrics"]
        for surface in ("appkit", "safari-webkit", "chromium", "terminal", "ide-electron"):
            self.assertIn(f"live.{surface}.s1_plain_text.total_p50", metrics)
            self.assertIn(f"live.{surface}.stage.paste_hold_p90", metrics)
        self.assertEqual(len(metrics), 85)

    def test_baseline_bench_script_refuses_live_without_isolated_runner_env(self) -> None:
        env = {k: v for k, v in os.environ.items() if k != "DEVTYPE_ISOLATED_BENCH_RUNNER"}
        result = subprocess.run(
            ["bash", str(LIVE_BENCH_SCRIPT), "--live"],
            capture_output=True,
            text=True,
            env=env,
            check=False,
            timeout=10,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("DEVTYPE_ISOLATED_BENCH_RUNNER=1", result.stderr)


class BenchmarkTargetIsolationTests(unittest.TestCase):
    """DEVTYPE_BENCH_ONLY=1 drops ExpanderEngineTests from the package graph, so the release-clean
    DevTypeBenchmarkTests target must not use a type that only that test target defines."""

    @staticmethod
    def _top_level_types(directory: Path) -> set[str]:
        import re

        names: set[str] = set()
        pattern = re.compile(
            r"^(?:(?:public|internal|fileprivate|private|final|open)\s+)*(?:class|struct|enum|protocol|actor)\s+([A-Za-z_][A-Za-z0-9_]*)",
            re.MULTILINE,
        )
        for path in sorted(directory.rglob("*.swift")):
            names.update(pattern.findall(path.read_text(encoding="utf-8")))
        return names

    def test_benchmark_target_uses_no_type_defined_only_in_expander_engine_tests(self) -> None:
        import re

        engine_only = self._top_level_types(ROOT / "Tests" / "ExpanderEngineTests") - self._top_level_types(
            ROOT / "Tests" / "DevTypeBenchmarkTests"
        )
        offenders: list[str] = []
        for path in sorted((ROOT / "Tests" / "DevTypeBenchmarkTests").glob("*.swift")):
            # Code only: suite labels ("TriggerConflictTests") and doc comments name the
            # original suites without using their types.
            text = re.sub(r'"(?:\\.|[^"\\\n])*"', '""', path.read_text(encoding="utf-8"))
            text = re.sub(r"//[^\n]*", "", text)
            for name in sorted(engine_only):
                if re.search(rf"\b{re.escape(name)}\b", text):
                    offenders.append(f"{path.name}: {name}")
        self.assertEqual(offenders, [], "move shared test helpers into a test-support target")

    def test_injection_harness_lives_in_a_support_target_both_test_targets_depend_on(self) -> None:
        self.assertTrue((ROOT / "Tests" / "InjectionTestSupport" / "InjectionHarness.swift").is_file())
        manifest = (ROOT / "Package.swift").read_text(encoding="utf-8")
        self.assertIn('name: "InjectionTestSupport"', manifest)
        for target in ("ExpanderEngineTests", "DevTypeBenchmarkTests"):
            block = manifest.split(f'name: "{target}"', 1)[1].split("]", 1)[0]
            self.assertIn('"InjectionTestSupport"', block, target)


class BenchmarkRunnerTests(unittest.TestCase):
    REQUIRED_SUITES: tuple[str, ...] = (
        "AppRulePacingBenchmarkTests",
        "AuditBenchmarkTests",
        "BrowserAXURLBenchmarkTests",
        "CloudAITransformBenchmarkTests",
        "DeadKeyTapBenchmarkTests",
        "ExpansionHotPathBenchmarkTests",
        "FillInMacroBenchmarkTests",
        "FollowThroughBenchmarkTests",
        "LibraryDirectoryBenchmarkTests",
        "LocalAITransformBenchmarkTests",
        "MarkdownCompilerBenchmarkTests",
        "MultiSegmentExpansionBenchmarkTests",
        "PaletteSearchBenchmarkTests",
        "PasteboardSnapshotBenchmarkTests",
        "PostPasteActionCoordinatorTests",
        "RTFDCompilerBenchmarkTests",
        "SelectionMonitorBenchmarkTests",
        "SnippetStoreAsyncMutationTests",
        "TriggerAliasScalingBenchmarkTests",
        "TriggerConflictTests",
        "VoiceDictationFinishBenchmarkTests",
        "VoiceStreamingBenchmarkTests",
        "VoiceSynthesisBenchmarkTests",
    )

    def _metric_lines(self, suites: tuple[str, ...] | list[str] | None = None) -> str:
        chosen = self.REQUIRED_SUITES if suites is None else suites
        lines = []
        for idx, suite in enumerate(chosen):
            payload = {
                "id": f"metric.{idx}",
                "suite": suite,
                "measured_ms": 1.25 + idx,
                "ceiling_ms": 50.0,
            }
            lines.append(f"DEVTYPE_BENCH_RESULT {json.dumps(payload, sort_keys=True)}")
        return "\n".join(lines)

    @staticmethod
    def _summary(count: int = 7, skipped: int = 0) -> str:
        skip = f"{skipped} test skipped and " if skipped else ""
        return (
            "Test Suite 'Selected tests' passed at 2026-10-14 00:00:00.000.\n"
            f"\t Executed {count} tests, with {skip}0 failures (0 unexpected) in 0.123 seconds\n"
        )

    def _run_fixture(
        self,
        output: str,
        *,
        status: int = 0,
        extra_args: list[str] | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], dict | None]:
        with tempfile.TemporaryDirectory(prefix="devtype-bench-runner-") as directory:
            root = Path(directory)
            scripts = root / "Scripts"
            scripts.mkdir()
            shutil.copy2(RUN_SCRIPT, scripts / "run-benchmarks.sh")
            fake_swift = root / "fake-swift"
            fake_swift.write_text(
                "#!/usr/bin/env bash\n"
                "if [[ \"${DEVTYPE_BENCH:-}\" != \"1\" ]]; then\n"
                "  echo 'error: DEVTYPE_BENCH was not set to 1' >&2\n"
                "  exit 99\n"
                "fi\n"
                "if [[ \"${DEVTYPE_BENCH_ONLY:-}\" != \"1\" ]]; then\n"
                "  echo 'error: DEVTYPE_BENCH_ONLY was not set to 1' >&2\n"
                "  exit 98\n"
                "fi\n"
                "for arg in \"$@\"; do\n"
                "  if [[ \"$arg\" == \"-DDEBUG\" ]]; then\n"
                "    echo 'error: -DDEBUG must not be passed in pure release benchmark mode' >&2\n"
                "    exit 97\n"
                "  fi\n"
                "done\n"
                "printf '%s\\n' \"$FIXTURE_OUTPUT\"\n"
                "exit \"$FIXTURE_STATUS\"\n",
                encoding="utf-8",
            )
            fake_swift.chmod(0o755)
            report_path = root / "out" / "report.json"
            cmd = [str(scripts / "run-benchmarks.sh"), "--output", str(report_path)]
            if extra_args:
                cmd.extend(extra_args)
            result = subprocess.run(
                cmd,
                capture_output=True,
                text=True,
                env=dict(
                    os.environ,
                    DEVTYPE_SWIFT_BIN=str(fake_swift),
                    FIXTURE_OUTPUT=output,
                    FIXTURE_STATUS=str(status),
                ),
                timeout=10,
                check=False,
            )
            parsed = (
                json.loads(report_path.read_text(encoding="utf-8"))
                if report_path.exists()
                else None
            )
            return result, parsed

    def test_valid_full_suite_run_emits_json_report(self) -> None:
        count = len(self.REQUIRED_SUITES)
        output = f"{self._metric_lines()}\n{self._summary(count=count)}"
        result, report = self._run_fixture(output)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIsNotNone(report)
        assert report is not None
        self.assertEqual(report["executed_tests"], count)
        self.assertEqual(report["suites"], sorted(self.REQUIRED_SUITES))
        self.assertEqual(report["tier"], "full")
        self.assertEqual(len(report["metrics"]), count)

    def test_pr_tier_enforces_nine_hot_path_suites_without_ddebug(self) -> None:
        pr_suites = (
            "AppRulePacingBenchmarkTests",
            "AuditBenchmarkTests",
            "BrowserAXURLBenchmarkTests",
            "CloudAITransformBenchmarkTests",
            "DeadKeyTapBenchmarkTests",
            "ExpansionHotPathBenchmarkTests",
            "FillInMacroBenchmarkTests",
            "LibraryDirectoryBenchmarkTests",
            "MarkdownCompilerBenchmarkTests",
            "MultiSegmentExpansionBenchmarkTests",
            "PasteboardSnapshotBenchmarkTests",
            "RTFDCompilerBenchmarkTests",
            "SelectionMonitorBenchmarkTests",
            "TriggerAliasScalingBenchmarkTests",
            "TriggerConflictTests",
        )
        output = f"{self._metric_lines(pr_suites)}\n{self._summary(count=len(pr_suites))}"
        result, report = self._run_fixture(output, extra_args=["--tier", "pr"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        assert report is not None
        self.assertEqual(report["tier"], "pr")
        self.assertEqual(report["suites"], sorted(pr_suites))

        # Missing one PR-tier suite must fail closed.
        missing_out = f"{self._metric_lines(pr_suites[:-1])}\n{self._summary(count=len(pr_suites) - 1)}"
        missing_res, _ = self._run_fixture(missing_out, extra_args=["--tier", "pr"])
        self.assertNotEqual(missing_res.returncode, 0)
        self.assertIn("TriggerConflictTests", missing_res.stderr)

        # Invalid tier must exit 2.
        bad_tier, _ = self._run_fixture(output, extra_args=["--tier", "invalid"])
        self.assertEqual(bad_tier.returncode, 2)

    def test_report_keeps_claim_context_fields(self) -> None:
        labelled = {
            "id": "ai_markdown.precomputed_constructs_30x",
            "suite": "AIMarkdownStripperTests",
            "measured_ms": 1.5,
            "label": "AIMarkdownStripper precomputed constructs x30 snapshots",
            "comparison_ms": 9.0,
            "speedup": 6.0,
        }
        output = (
            f"{self._metric_lines()}\n"
            f"DEVTYPE_BENCH_RESULT {json.dumps(labelled, sort_keys=True)}\n"
            f"{self._summary(count=8)}"
        )
        result, report = self._run_fixture(output)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        assert report is not None
        entry = report["metrics"]["ai_markdown.precomputed_constructs_30x"]
        self.assertEqual(entry["label"], "AIMarkdownStripper precomputed constructs x30 snapshots")
        self.assertEqual(entry["comparison_ms"], 9.0)
        self.assertEqual(entry["speedup"], 6.0)

    def test_rejects_non_numeric_comparison(self) -> None:
        bad = {"id": "x.y", "suite": "AuditBenchmarkTests", "measured_ms": 1.0, "comparison_ms": "fast"}
        output = f"{self._metric_lines()}\nDEVTYPE_BENCH_RESULT {json.dumps(bad)}\n{self._summary(count=8)}"
        result, _ = self._run_fixture(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("comparison_ms", result.stderr)

    def test_rejects_skipped_tests_in_summary(self) -> None:
        output = f"{self._metric_lines()}\n{self._summary(count=7, skipped=1)}"
        result, _ = self._run_fixture(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("skipped", result.stderr)

    def test_rejects_skipped_test_case_line(self) -> None:
        output = (
            f"{self._metric_lines()}\n"
            "Test Case '-[AuditBenchmarkTests testP1ConflictDetection]' skipped (0.001 seconds).\n"
            f"{self._summary(count=7)}"
        )
        result, _ = self._run_fixture(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("skipped", result.stderr)

    def test_rejects_missing_required_suite(self) -> None:
        output = f"{self._metric_lines(self.REQUIRED_SUITES[:-1])}\n{self._summary(count=6)}"
        result, _ = self._run_fixture(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("VoiceSynthesisBenchmarkTests", result.stderr)

    def test_rejects_nonzero_swift_exit(self) -> None:
        output = f"{self._metric_lines()}\n{self._summary(count=7)}"
        result, _ = self._run_fixture(output, status=1)
        self.assertEqual(result.returncode, 1)

    def test_only_timing_ceiling_failures_still_write_a_report(self) -> None:
        def failure(message: str) -> str:
            return (
                "/w/Tests/DevTypeBenchmarkTests/AuditBenchmarkTests.swift:172: error: "
                f"-[DevTypeBenchmarkTests.AuditBenchmarkTests testSlow] : {message}"
            )

        def metric(measured_ms: float) -> str:
            payload = {
                "id": "metric.slow",
                "suite": "AuditBenchmarkTests",
                "measured_ms": measured_ms,
                "ceiling_ms": 90.0,
            }
            return f"DEVTYPE_BENCH_RESULT {json.dumps(payload)}"

        def summary(failures: int) -> str:
            return (
                "Test Suite 'Selected tests' failed at 2026-10-14 00:00:00.000.\n"
                f"\t Executed 7 tests, with {failures} failures (0 unexpected) in 0.123 seconds\n"
            )

        ceiling = failure("failed - slow x200: min-of-5 92.45 ms exceeds ceiling 90 ms")
        assertion = failure('XCTAssertEqual failed: ("1") is not equal to ("2")')
        crash = "error: Exited with unexpected signal code 6"
        base = self._metric_lines()
        over, under = metric(92.45), metric(80.0)
        cases = [
            ("ceiling only", [base, over, ceiling, summary(1)], 1, 75),
            ("ceiling and assertion", [base, over, ceiling, assertion, summary(2)], 1, 1),
            ("assertion only", [base, under, assertion, summary(1)], 1, 1),
            ("ceiling then crash", [base, over, ceiling, crash], 1, 1),
            ("another exit status", [base, over, ceiling, summary(1)], 2, 2),
            ("breach missing from metrics", [base, under, ceiling, summary(1)], 1, 1),
            ("uncounted XCTest failure", [base, over, ceiling, summary(2)], 1, 1),
            ("no summary", [base, over, ceiling], 1, 1),
        ]
        for name, lines, status, expected in cases:
            with self.subTest(name):
                result, report = self._run_fixture("\n".join(lines), status=status)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                if expected == 75:
                    assert report is not None
                    self.assertEqual(report["metrics"]["metric.slow"]["measured_ms"], 92.45)
                else:
                    self.assertIsNone(report)

    def test_rejects_malformed_metric_json(self) -> None:
        output = f"DEVTYPE_BENCH_RESULT {{not-valid-json}}\n{self._summary(count=7)}"
        result, _ = self._run_fixture(output)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("malformed", result.stderr)

    def test_include_ai_benchmarks_requires_and_records_ai_transform_suite(self) -> None:
        # Without AITransformBenchmarkTests metrics, --include-ai-benchmarks must fail.
        missing_output = f"{self._metric_lines()}\n{self._summary(count=7)}"
        missing_result, _ = self._run_fixture(missing_output, extra_args=["--include-ai-benchmarks"])
        self.assertNotEqual(missing_result.returncode, 0)
        self.assertIn("AITransformBenchmarkTests", missing_result.stderr)

        # With AITransformBenchmarkTests metric emitted, --include-ai-benchmarks passes.
        ai_metric = {
            "id": "ai_transform.single_shot_cold_ttft",
            "suite": "AITransformBenchmarkTests",
            "measured_ms": 950.0,
            "ceiling_ms": 1620.0,
            "label": "AI single-shot cold TTFT",
        }
        full_output = (
            f"{self._metric_lines()}\n"
            f"DEVTYPE_BENCH_RESULT {json.dumps(ai_metric, sort_keys=True)}\n"
            f"{self._summary(count=8)}"
        )
        ok_result, report = self._run_fixture(full_output, extra_args=["--include-ai-benchmarks"])
        self.assertEqual(ok_result.returncode, 0, ok_result.stdout + ok_result.stderr)
        assert report is not None
        self.assertIn("AITransformBenchmarkTests", report["suites"])
        self.assertIn("ai_transform.single_shot_cold_ttft", report["metrics"])

    def test_parses_non_literal_and_pre_delivery_audit_metric_lines(self) -> None:
        extra_payloads = [
            {
                "id": "audit.r1_regex_bound_1k",
                "suite": "AuditBenchmarkTests",
                "measured_ms": 95.4,
                "ceiling_ms": 1500.0,
                "label": "R1 matcher x1k keystrokes, 32 regex triggers, 64-char buffer",
            },
            {
                "id": "audit.r2_param_bound_1k",
                "suite": "AuditBenchmarkTests",
                "measured_ms": 3.8,
                "ceiling_ms": 50.0,
                "label": "R2 matcher x1k keystrokes, 128 param triggers, 64-char buffer",
            },
            {
                "id": "audit.p2_viable_extension_8000",
                "suite": "AuditBenchmarkTests",
                "measured_ms": 0.72,
                "ceiling_ms": 25.0,
                "label": "P2 hasViableExtension x2k @ 8000",
                "comparison_ms": 18.4,
            },
            {
                "id": "audit.pre_delivery_url_cache_hit_10k",
                "suite": "AuditBenchmarkTests",
                "measured_ms": 0.45,
                "ceiling_ms": 15.0,
                "label": "Pre-delivery URL cache hit x10k",
            },
            {
                "id": "audit.pre_delivery_url_resolve_stub_100",
                "suite": "AuditBenchmarkTests",
                "measured_ms": 2.1,
                "ceiling_ms": 50.0,
                "label": "Pre-delivery URL resolveBlocking stub x100",
            },
            {
                "id": "audit.pre_delivery_script_spawn_10",
                "suite": "AuditBenchmarkTests",
                "measured_ms": 38.2,
                "ceiling_ms": 500.0,
                "label": "Pre-delivery script spawn x10",
            },
        ]
        extra_lines = "\n".join(
            f"DEVTYPE_BENCH_RESULT {json.dumps(payload, sort_keys=True)}"
            for payload in extra_payloads
        )
        output = f"{self._metric_lines()}\n{extra_lines}\n{self._summary(count=14)}"
        result, report = self._run_fixture(output)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        assert report is not None
        for payload in extra_payloads:
            entry = report["metrics"][payload["id"]]
            self.assertEqual(entry["suite"], "AuditBenchmarkTests")
            self.assertEqual(entry["measured_ms"], payload["measured_ms"])
            self.assertEqual(entry["ceiling_ms"], payload["ceiling_ms"])
            self.assertEqual(entry["label"], payload["label"])
            if "comparison_ms" in payload:
                self.assertEqual(entry["comparison_ms"], payload["comparison_ms"])


class LocalAIEvalScriptTests(unittest.TestCase):
    def test_local_baseline_v2_covers_all_24_kinds_with_provisional_latency_ceilings(self) -> None:
        baseline = json.loads(LOCAL_AI_BASELINE_PATH.read_text(encoding="utf-8"))
        self.assertEqual(baseline["schemaVersion"], 2)
        self.assertEqual(baseline["corpusVersion"], "2.0.0")
        self.assertTrue(baseline["provenance"]["provisional"])
        kinds = baseline["kinds"]
        self.assertEqual(len(kinds), 24)
        self.assertIn("custom", kinds)
        for strict_kind in ("proofread", "tojson", "gitcommit", "totable"):
            self.assertEqual(kinds[strict_kind]["minPassRate"], 1.0)
        latency = baseline["latencyBenchmarks"]
        for metric_id in (
            "ai_transform.single_shot_cold_ttft",
            "ai_transform.single_shot_cold_total",
            "ai_transform.single_shot_prewarmed_ttft",
            "ai_transform.single_shot_prewarmed_total",
            "ai_transform.multiline_proofread_total",
            "ai_proactive.prewarmed_ttft",
            "ai_proactive.keystroke_cancel_ms",
        ):
            self.assertIn(metric_id, latency)
            self.assertGreater(latency[metric_id]["baselineMs"], 0)
            self.assertGreaterEqual(latency[metric_id]["ceilingMs"], latency[metric_id]["baselineMs"])

    def test_ai_eval_workflow_serializes_live_local_llm_job_with_fork_guardrail(self) -> None:
        workflow = (ROOT / ".github/workflows/ai-eval.yml").read_text(encoding="utf-8")
        self.assertIn("group: ai-eval-self-hosted", workflow)
        self.assertIn("\n  live-local-llm-eval:\n", workflow)
        local_job = workflow.split("\n  live-local-llm-eval:\n", 1)[1]
        self.assertIn("needs: [live-ai-eval]", local_job)
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", local_job)
        self.assertIn("http://127.0.0.1:11434/api/tags", local_job)
        self.assertIn("--backend local", local_job)
        self.assertIn("--backend router", local_job)
        self.assertIn("--baseline Eval/local-baseline.json", local_job)

    def test_live_local_llm_job_is_advisory_and_opt_in_outside_manual_dispatch(self) -> None:
        workflow = (ROOT / ".github/workflows/ai-eval.yml").read_text(encoding="utf-8")
        local_job = workflow.split("\n  live-local-llm-eval:\n", 1)[1].split("\n    steps:\n", 1)[0]
        self.assertIn("continue-on-error: true", local_job)
        self.assertIn("github.event_name == 'workflow_dispatch' ||", local_job)
        self.assertIn("vars.AI_EVAL_LOCAL_RUNNER == 'true'", local_job)

    def test_rejects_non_loopback_endpoint_before_network_call(self) -> None:
        result = subprocess.run(
            [
                "bash",
                str(LOCAL_AI_EVAL_SCRIPT),
                "--endpoint",
                "http://example.com:11434/api/chat",
            ],
            capture_output=True,
            text=True,
            check=False,
            timeout=10,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("LocalEndpointSecurity loopback policy", result.stderr)

    def test_runs_against_loopback_server_and_writes_latency_summary(self) -> None:
        import threading
        from http.server import BaseHTTPRequestHandler, HTTPServer

        class ReadinessHandler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:  # noqa: N802
                if self.path == "/api/tags":
                    body = b'{"models":[{"name":"llama3.2:3b"}]}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

            def log_message(self, format: str, *args: object) -> None:  # noqa: A002
                return

        server = HTTPServer(("127.0.0.1", 0), ReadinessHandler)
        port = server.server_address[1]
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory(prefix="devtype-local-ai-eval-") as directory:
                root = Path(directory)
                bin_dir = root / "bin"
                bin_dir.mkdir()
                fake_harness = bin_dir / "AIEvalHarness"
                fake_harness.write_text(
                    "#!/usr/bin/env python3\n"
                    "import json, pathlib, sys\n"
                    "args = sys.argv[1:]\n"
                    "json_out = args[args.index('--json-out') + 1]\n"
                    "md_out = args[args.index('--markdown-out') + 1]\n"
                    "scorecard = {\n"
                    "  'gate': {'passed': True, 'failures': []},\n"
                    "  'trials': [\n"
                    "    {'caseID': 'proofread.1', 'latencyMilliseconds': 120, 'passed': True},\n"
                    "    {'caseID': 'tojson.1', 'latencyMilliseconds': 240, 'passed': True}\n"
                    "  ]\n"
                    "}\n"
                    "pathlib.Path(json_out).write_text(json.dumps(scorecard), encoding='utf-8')\n"
                    "pathlib.Path(md_out).write_text('# Scorecard (PASS)\\n', encoding='utf-8')\n",
                    encoding="utf-8",
                )
                fake_harness.chmod(0o755)
                fake_swift = root / "fake-swift"
                fake_swift.write_text(
                    "#!/usr/bin/env bash\n"
                    "for arg in \"$@\"; do\n"
                    "  if [[ \"$arg\" == \"--show-bin-path\" ]]; then\n"
                    f"    printf '%s\\n' '{bin_dir}'\n"
                    "    exit 0\n"
                    "  fi\n"
                    "done\n"
                    "exit 0\n",
                    encoding="utf-8",
                )
                fake_swift.chmod(0o755)

                json_out = root / "out" / "scorecard.json"
                md_out = root / "out" / "scorecard.md"
                latency_out = root / "out" / "latency.json"
                result = subprocess.run(
                    [
                        "bash",
                        str(LOCAL_AI_EVAL_SCRIPT),
                        "--endpoint",
                        f"http://127.0.0.1:{port}/api/chat",
                        "--model",
                        "llama3.2:3b",
                        "--trials",
                        "1",
                        "--json-out",
                        str(json_out),
                        "--markdown-out",
                        str(md_out),
                        "--latency-out",
                        str(latency_out),
                    ],
                    capture_output=True,
                    text=True,
                    env=dict(os.environ, DEVTYPE_SWIFT_BIN=str(fake_swift)),
                    check=False,
                    timeout=15,
                )
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(json_out.exists())
                self.assertTrue(md_out.exists())
                latency = json.loads(latency_out.read_text(encoding="utf-8"))
                self.assertEqual(latency["backend"], "local")
                self.assertEqual(latency["model"], "llama3.2:3b")
                self.assertEqual(latency["trial_count"], 2)
                self.assertTrue(latency["gate_passed"])
                self.assertEqual(latency["latency_ms"]["p50"], 120.0)
                self.assertEqual(latency["latency_ms"]["max"], 240.0)
        finally:
            server.shutdown()
            server.server_close()


class BenchmarkGateRetryAndCalibrationTests(unittest.TestCase):
    def _make_fake_runner(
        self,
        directory: Path,
        payloads: list[dict],
        *,
        invocations_log: Path | None = None,
    ) -> Path:
        state_file = directory / "call-count.txt"
        state_file.write_text("0", encoding="utf-8")
        payloads_file = directory / "payloads.json"
        payloads_file.write_text(json.dumps(payloads), encoding="utf-8")
        log_path = str(invocations_log) if invocations_log is not None else ""
        runner = directory / "fake-runner.sh"
        runner.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            f"LOG_FILE=\"{log_path}\"\n"
            "if [[ -n \"${LOG_FILE}\" ]]; then\n"
            "  printf '%s\\n' \"$*\" >> \"${LOG_FILE}\"\n"
            "fi\n"
            "OUT=''\n"
            "while [[ $# -gt 0 ]]; do\n"
            "  case \"$1\" in\n"
            "    --output) OUT=\"$2\"; shift 2 ;;\n"
            "    --tier|--filter) shift 2 ;;\n"
            "    *) shift ;;\n"
            "  esac\n"
            "done\n"
            f"python3 - \"{state_file}\" \"{payloads_file}\" \"$OUT\" <<'PY'\n"
            "import json, pathlib, sys\n"
            "state = pathlib.Path(sys.argv[1])\n"
            "payloads = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding='utf-8'))\n"
            "idx = int(state.read_text(encoding='utf-8'))\n"
            "state.write_text(str(idx + 1), encoding='utf-8')\n"
            "chosen = payloads[min(idx, len(payloads) - 1)]\n"
            "out = pathlib.Path(sys.argv[3])\n"
            "out.parent.mkdir(parents=True, exist_ok=True)\n"
            "out.write_text(json.dumps(chosen), encoding='utf-8')\n"
            "PY\n",
            encoding="utf-8",
        )
        runner.chmod(0o755)
        return runner

    def _pr_report(self, overrides: dict[str, float] | None = None) -> dict:
        baseline = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))
        pr_suites = {
            "AppRulePacingBenchmarkTests",
            "AuditBenchmarkTests",
            "BrowserAXURLBenchmarkTests",
            "CloudAITransformBenchmarkTests",
            "DeadKeyTapBenchmarkTests",
            "ExpansionHotPathBenchmarkTests",
            "FillInMacroBenchmarkTests",
            "LibraryDirectoryBenchmarkTests",
            "MarkdownCompilerBenchmarkTests",
            "MultiSegmentExpansionBenchmarkTests",
            "PasteboardSnapshotBenchmarkTests",
            "RTFDCompilerBenchmarkTests",
            "SelectionMonitorBenchmarkTests",
            "TriggerAliasScalingBenchmarkTests",
            "TriggerConflictTests",
        }
        metrics = {}
        for mid, entry in baseline["metrics"].items():
            if entry["suite"] not in pr_suites:
                continue
            measured = entry["baseline_ms"]
            if overrides and mid in overrides:
                measured = overrides[mid]
            metrics[mid] = {
                "suite": entry["suite"],
                "measured_ms": measured,
                "ceiling_ms": entry["ceiling_ms"],
            }
        return {
            "schema_version": 1,
            "configuration": "release",
            "tier": "pr",
            "git_sha": "a" * 40,
            "executed_tests": len(metrics),
            "suites": sorted(pr_suites),
            "metrics": metrics,
        }

    def test_bounded_single_retry_recovers_transient_jitter_and_blocks_real_regression(self) -> None:
        hosted = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))["metrics"]
        normal_ms = hosted["audit.b6_clip_window"]["baseline_ms"]
        with tempfile.TemporaryDirectory(prefix="devtype-bench-gate-") as tmp:
            root = Path(tmp)
            # Case 1: transient 5x spike on run 1, normal on retry -> PASS.
            transient_runner = self._make_fake_runner(
                root,
                [
                    self._pr_report({"audit.b6_clip_window": normal_ms * 5}),
                    self._pr_report({"audit.b6_clip_window": normal_ms}),
                ],
            )
            out_path = root / "report-pass.json"
            md_path = root / "summary-pass.md"
            pass_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "pr",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--output",
                    str(out_path),
                    "--runner-script",
                    str(transient_runner),
                    "--strict-new",
                    "--max-retries",
                    "1",
                    "--markdown-summary",
                    str(md_path),
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(pass_res.returncode, 0, pass_res.stdout + pass_res.stderr)
            report = json.loads(out_path.read_text(encoding="utf-8"))
            self.assertEqual(report["retried_metrics"], ["audit.b6_clip_window"])
            self.assertIn("Retried once for runner jitter", md_path.read_text(encoding="utf-8"))

            # Case 2: real regression persists on retry -> FAIL deterministically.
            regressed_dir = root / "regressed"
            regressed_dir.mkdir()
            regressed_runner = self._make_fake_runner(
                regressed_dir,
                [
                    self._pr_report({"audit.b6_clip_window": normal_ms * 5}),
                    self._pr_report({"audit.b6_clip_window": normal_ms * 5.2}),
                ],
            )
            fail_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "pr",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--output",
                    str(regressed_dir / "report-fail.json"),
                    "--runner-script",
                    str(regressed_runner),
                    "--strict-new",
                    "--max-retries",
                    "1",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(fail_res.returncode, 1, fail_res.stdout + fail_res.stderr)
            self.assertIn("after bounded single retry", fail_res.stderr)

    def test_ceiling_breach_retries_only_failing_metrics_and_keeps_the_rest(self) -> None:
        unicode_id = "app_rule_pacing.hid_unicode_zero_vs_paced_200"
        other_id = "audit.b6_clip_window"
        hosted = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))["metrics"]
        slow_other = hosted[other_id]["baseline_ms"] * 5
        over_ceiling = hosted[unicode_id]["ceiling_ms"] * 1.03
        breach = self._pr_report({unicode_id: over_ceiling})
        # The retry result for a metric that already passed must not replace its first result.
        recovered = self._pr_report({unicode_id: 82.3, other_id: slow_other})
        both = self._pr_report({unicode_id: over_ceiling, other_id: slow_other})
        clean = self._pr_report({})
        cases = [
            ("breach recovers", [breach, recovered], "75 0", "1", 0, 2),
            ("breach and regression recover together", [both, clean], "75 0", "1", 0, 2),
            ("breach repeats", [breach, breach], "75 75", "1", 1, 2),
            ("retry disabled", [breach, clean], "75 0", "0", 1, 1),
            ("test failure", [clean, clean], "1 0", "1", 1, 1),
        ]
        for name, reports, statuses, retries, expected, expected_calls in cases:
            with self.subTest(name), tempfile.TemporaryDirectory(prefix="devtype-bench-gate-") as tmp:
                root = Path(tmp)
                calls = root / "calls"
                fake = self._make_fake_runner(root, reports, invocations_log=calls)
                runner = root / "runner.sh"
                runner.write_text(
                    "#!/usr/bin/env bash\n"
                    f'bash "{fake}" "$@"\n'
                    f"statuses=({statuses})\n"
                    f'exit "${{statuses[$(wc -l < "{calls}") - 1]}}"\n',
                    encoding="utf-8",
                )
                out = root / "out.json"
                result = subprocess.run(
                    [
                        "python3",
                        str(GATE_SCRIPT),
                        "--tier",
                        "pr",
                        "--baseline",
                        str(HOSTED_BASELINE_PATH),
                        "--output",
                        str(out),
                        "--runner-script",
                        str(runner),
                        "--strict-new",
                        "--max-retries",
                        retries,
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                    timeout=15,
                )
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                invocations = calls.read_text(encoding="utf-8").splitlines()
                self.assertEqual(len(invocations), expected_calls)
                if name == "breach recovers":
                    self.assertIn("--filter AppRulePacingBenchmarkTests", invocations[1])
                    report = json.loads(out.read_text(encoding="utf-8"))
                    self.assertEqual(report["retried_metrics"], [unicode_id])
                    self.assertLess(report["metrics"][other_id]["measured_ms"], slow_other)

    def test_suite_to_test_filter_covers_all_baseline_suites(self) -> None:
        import importlib.util
        import re
        import sys

        spec = importlib.util.spec_from_file_location("run_benchmark_gate_test", GATE_SCRIPT)
        assert spec is not None and spec.loader is not None
        gate_module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = gate_module
        spec.loader.exec_module(gate_module)

        suite_map = gate_module.SUITE_TO_TEST_FILTER
        bench_dir = ROOT / "Tests" / "DevTypeBenchmarkTests"
        class_pattern = re.compile(r"\bclass\s+([A-Za-z_][A-Za-z0-9_]*)\s*:\s*XCTestCase\b")
        defined_classes: set[str] = set()
        for swift_file in sorted(bench_dir.glob("*.swift")):
            defined_classes.update(class_pattern.findall(swift_file.read_text(encoding="utf-8")))

        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            # A calibration may add rows a new benchmark emits, never drop one.
            self.assertGreaterEqual(len(baseline["metrics"]), 103, baseline_path.name)
            emitted_suites = sorted({entry["suite"] for entry in baseline["metrics"].values()})
            self.assertEqual(len(emitted_suites), 24, baseline_path.name)
            for suite in emitted_suites:
                self.assertIn(
                    suite,
                    suite_map,
                    f"{baseline_path.name}: suite '{suite}' missing from SUITE_TO_TEST_FILTER",
                )
                target_class = suite_map[suite]
                self.assertIn(
                    target_class,
                    defined_classes,
                    f"SUITE_TO_TEST_FILTER[{suite!r}] -> {target_class!r} not found in Tests/DevTypeBenchmarkTests",
                )

    def test_post_paste_retry_invokes_coordinator_benchmark_class_and_fails_persistent_regression(
        self,
    ) -> None:
        baseline = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))
        full_metrics = {
            mid: {
                "suite": entry["suite"],
                "measured_ms": entry["baseline_ms"],
                "ceiling_ms": entry["ceiling_ms"],
            }
            for mid, entry in baseline["metrics"].items()
        }

        def make_full_report(post_paste_ms: float) -> dict:
            metrics = {mid: dict(entry) for mid, entry in full_metrics.items()}
            metrics["post_paste.coordinator_dispatch_1000"]["measured_ms"] = post_paste_ms
            return {
                "schema_version": 1,
                "configuration": "release",
                "tier": "full",
                "git_sha": "a" * 40,
                "executed_tests": len(metrics),
                "suites": sorted({m["suite"] for m in metrics.values()}),
                "metrics": metrics,
            }

        with tempfile.TemporaryDirectory(prefix="devtype-bench-post-paste-") as tmp:
            root = Path(tmp)
            invocations_log = root / "invocations.log"
            # Exceed the 50 ms ceiling on both initial run and retry so it fails deterministically.
            runner = self._make_fake_runner(
                root,
                [make_full_report(75.0), make_full_report(80.0)],
                invocations_log=invocations_log,
            )
            fail_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "full",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--output",
                    str(root / "report.json"),
                    "--runner-script",
                    str(runner),
                    "--strict-new",
                    "--max-retries",
                    "1",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(fail_res.returncode, 1, fail_res.stdout + fail_res.stderr)
            self.assertIn("after bounded single retry", fail_res.stderr)
            self.assertIn("PostPasteActionCoordinatorBenchmarkTests", fail_res.stderr)
            invocations = invocations_log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(invocations), 2, invocations)
            self.assertIn("--filter PostPasteActionCoordinatorBenchmarkTests", invocations[1])

    def test_local_and_hosted_baselines_track_the_same_metrics(self) -> None:
        # Release preparation measures every hosted metric, then verify-doc-claims.py rejects any
        # that release-baseline.json does not list.
        local = json.loads(BASELINE_PATH.read_text(encoding="utf-8"))["metrics"]
        hosted = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))["metrics"]
        self.assertEqual(sorted(local), sorted(hosted))

    def test_whole_millisecond_metric_gets_a_noise_floor_of_one_step(self) -> None:
        import importlib.util

        # A whole-millisecond clock can only answer 0 or 1 here; both were calibration readings.
        spec = importlib.util.spec_from_file_location("calibrate_baseline_test", CALIBRATE_SCRIPT)
        assert spec is not None and spec.loader is not None
        calibrate = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(calibrate)
        floor = calibrate.compute_empirical_noise_floor
        self.assertEqual(floor([0.0, 1.0, 0.0, 0.0, 1.0], 0.0), 1.0)
        self.assertEqual(floor([1.0, 1.0, 1.0, 1.0, 1.0], 1.0), 1.0)
        # A finer clock keeps the tight floor, and a wider spread keeps its own.
        self.assertEqual(floor([0.005, 0.006, 0.005, 0.007, 0.005], 0.005), 0.01)
        self.assertEqual(floor([9.0, 5.0, 10.0, 9.0, 2.0], 9.0), 8.0)

    def test_calibration_helper_generates_72_metrics_with_empirical_noise_floors_and_provenance(self) -> None:
        baseline = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))
        with tempfile.TemporaryDirectory(prefix="devtype-bench-cal-") as tmp:
            root = Path(tmp)
            sample_paths = []
            multipliers = (0.96, 0.99, 1.00, 1.02, 1.05)
            for idx, mult in enumerate(multipliers):
                metrics = {
                    mid: {
                        "suite": entry["suite"],
                        "measured_ms": round(entry["baseline_ms"] * mult, 5),
                        "ceiling_ms": entry["ceiling_ms"],
                    }
                    for mid, entry in baseline["metrics"].items()
                }
                sample_path = root / f"sample-{idx}.json"
                sample_path.write_text(
                    json.dumps(
                        {
                            "schema_version": 1,
                            "configuration": "release",
                            "git_sha": "b" * 40,
                            "executed_tests": len(metrics),
                            "suites": sorted({m["suite"] for m in metrics.values()}),
                            "metrics": metrics,
                        }
                    ),
                    encoding="utf-8",
                )
                sample_paths.append(str(sample_path))

            out_path = root / "calibrated.json"
            result = subprocess.run(
                [
                    "python3",
                    str(CALIBRATE_SCRIPT),
                    "--samples",
                    *sample_paths,
                    "--existing-baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--output",
                    str(out_path),
                    "--runner",
                    "macos-26",
                    "--xcode-version",
                    "26.0",
                    "--macos-version",
                    "26.0",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            calibrated = json.loads(out_path.read_text(encoding="utf-8"))
            self.assertEqual(len(calibrated["metrics"]), len(baseline["metrics"]))
            self.assertTrue(calibrated["calibration"]["pure_release"])
            self.assertEqual(calibrated["calibration"]["sample_count"], 5)
            for mid, entry in calibrated["metrics"].items():
                self.assertIn("noise_floor_ms", entry, mid)
                self.assertIn("provenance", entry, mid)
                self.assertIn("Measured", entry["provenance"], mid)
                self.assertNotIn("Not measured", entry["provenance"], mid)
                self.assertNotIn("provisional", entry, mid)

    def test_calibration_replaces_only_provisional_ceilings(self) -> None:
        def row(measured: float, ceiling: float) -> dict:
            return {"suite": "S", "measured_ms": measured, "ceiling_ms": ceiling}

        with tempfile.TemporaryDirectory(prefix="devtype-bench-ceil-") as tmp:
            root = Path(tmp)
            sample, existing, out = root / "s.json", root / "b.json", root / "o.json"
            sample.write_text(
                json.dumps(
                    {
                        "configuration": "release",
                        "git_sha": "b" * 40,
                        "metrics": {"guessed": row(2_001, 2_500), "measured": row(10, 99)},
                    }
                ),
                encoding="utf-8",
            )
            existing.write_text(
                json.dumps(
                    {
                        "metrics": {
                            "guessed": {"suite": "S", "baseline_ms": 850, "ceiling_ms": 1_500, "provisional": True},
                            "measured": {"suite": "S", "baseline_ms": 9, "ceiling_ms": 50},
                        }
                    }
                ),
                encoding="utf-8",
            )
            result = subprocess.run(
                [
                    "python3", str(CALIBRATE_SCRIPT), "--samples", str(sample),
                    "--existing-baseline", str(existing), "--output", str(out),
                ],
                capture_output=True, text=True, check=False, timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            metrics = json.loads(out.read_text(encoding="utf-8"))["metrics"]
        self.assertEqual(metrics["guessed"]["ceiling_ms"], 2_500)
        self.assertEqual(metrics["measured"]["ceiling_ms"], 50, "a measured ceiling must not drift")

    def _full_report(self, overrides: dict[str, float] | None = None) -> dict:
        baseline = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))
        metrics = {}
        for mid, entry in baseline["metrics"].items():
            measured = entry["baseline_ms"]
            if overrides and mid in overrides:
                measured = overrides[mid]
            metrics[mid] = {
                "suite": entry["suite"],
                "measured_ms": measured,
                "ceiling_ms": entry["ceiling_ms"],
            }
        return {
            "schema_version": 1,
            "configuration": "release",
            "tier": "full",
            "git_sha": "a" * 40,
            "executed_tests": len(metrics),
            "suites": sorted({m["suite"] for m in metrics.values()}),
            "metrics": metrics,
        }

    def _init_paired_git_repo(self, directory: Path) -> tuple[Path, str, str]:
        repo = directory / "repo"
        repo.mkdir()
        env = dict(
            os.environ,
            GIT_AUTHOR_NAME="DevType Test",
            GIT_AUTHOR_EMAIL="test@devtype.local",
            GIT_COMMITTER_NAME="DevType Test",
            GIT_COMMITTER_EMAIL="test@devtype.local",
        )
        subprocess.run(["git", "-C", str(repo), "init"], check=True, capture_output=True, env=env)
        (repo / "marker.txt").write_text("base\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(repo), "add", "marker.txt"], check=True, capture_output=True, env=env)
        subprocess.run(["git", "-C", str(repo), "commit", "-m", "base"], check=True, capture_output=True, env=env)
        base_sha = subprocess.run(
            ["git", "-C", str(repo), "rev-parse", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
            env=env,
        ).stdout.strip()
        (repo / "marker.txt").write_text("head\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(repo), "add", "marker.txt"], check=True, capture_output=True, env=env)
        subprocess.run(["git", "-C", str(repo), "commit", "-m", "head"], check=True, capture_output=True, env=env)
        head_sha = subprocess.run(
            ["git", "-C", str(repo), "rev-parse", "HEAD"],
            check=True,
            capture_output=True,
            text=True,
            env=env,
        ).stdout.strip()
        return repo, base_sha, head_sha

    def _make_paired_fake_runner(
        self,
        directory: Path,
        *,
        base_payloads: list[dict],
        head_payloads: list[dict],
    ) -> tuple[Path, Path]:
        log_file = directory / "invocations.jsonl"
        state_file = directory / "paired-state.json"
        state_file.write_text(json.dumps({"base": 0, "head": 0}), encoding="utf-8")
        payloads_file = directory / "paired-payloads.json"
        payloads_file.write_text(
            json.dumps({"base": base_payloads, "head": head_payloads}),
            encoding="utf-8",
        )
        runner = directory / "paired-fake-runner.sh"
        runner.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            "OUT=''\n"
            "TIER=''\n"
            "FILTER=''\n"
            "while [[ $# -gt 0 ]]; do\n"
            "  case \"$1\" in\n"
            "    --output) OUT=\"$2\"; shift 2 ;;\n"
            "    --tier) TIER=\"$2\"; shift 2 ;;\n"
            "    --filter) FILTER=\"$2\"; shift 2 ;;\n"
            "    *) shift ;;\n"
            "  esac\n"
            "done\n"
            f"python3 - \"{state_file}\" \"{payloads_file}\" \"{log_file}\" \"$OUT\" \"$TIER\" \"$FILTER\" <<'PY'\n"
            "import json, pathlib, sys\n"
            "state_path = pathlib.Path(sys.argv[1])\n"
            "payloads = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding='utf-8'))\n"
            "log_path = pathlib.Path(sys.argv[3])\n"
            "out_path = pathlib.Path(sys.argv[4])\n"
            "tier = sys.argv[5]\n"
            "filter_arg = sys.argv[6]\n"
            "role = pathlib.Path('marker.txt').read_text(encoding='utf-8').strip()\n"
            "state = json.loads(state_path.read_text(encoding='utf-8'))\n"
            "idx = state[role]\n"
            "state[role] = idx + 1\n"
            "state_path.write_text(json.dumps(state), encoding='utf-8')\n"
            "with log_path.open('a', encoding='utf-8') as handle:\n"
            "    handle.write(json.dumps({'role': role, 'tier': tier, 'filter': filter_arg}) + '\\n')\n"
            "series = payloads[role]\n"
            "chosen = series[min(idx, len(series) - 1)]\n"
            "out_path.parent.mkdir(parents=True, exist_ok=True)\n"
            "out_path.write_text(json.dumps(chosen), encoding='utf-8')\n"
            "PY\n",
            encoding="utf-8",
        )
        runner.chmod(0o755)
        return runner, log_file

    def test_suite_to_test_filter_covers_all_16_benchmark_suites_and_post_paste_retry(self) -> None:
        import importlib.util
        import sys

        spec = importlib.util.spec_from_file_location("run_benchmark_gate_test", GATE_SCRIPT)
        assert spec is not None and spec.loader is not None
        gate_module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = gate_module
        spec.loader.exec_module(gate_module)

        mapping: dict[str, str] = gate_module.SUITE_TO_TEST_FILTER
        # 12 suites before #434, plus its LibraryDirectory, MultiSegmentExpansion,
        # RTFDCompiler and TriggerAliasScaling benchmark suites, plus #488's
        # VoiceDictationFinish suite, plus #505's PasteboardSnapshot suite,
        # plus VoiceSynthesisBenchmarkTests and 4 dedicated hot-path suites
        # (AppRulePacing, BrowserAXURL, DeadKeyTap, FillInMacro).
        self.assertEqual(len(mapping), 24)
        self.assertEqual(
            mapping["PostPasteActionCoordinatorTests"],
            "PostPasteActionCoordinatorBenchmarkTests",
        )

        # Every suite in both committed baselines must be mapped.
        for baseline_path in (BASELINE_PATH, HOSTED_BASELINE_PATH):
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
            suites = {entry["suite"] for entry in baseline["metrics"].values()}
            self.assertEqual(suites - set(mapping.keys()), set(), baseline_path.name)

        # Every mapped SwiftPM test class must exist in Tests/DevTypeBenchmarkTests.
        bench_dir = ROOT / "Tests" / "DevTypeBenchmarkTests"
        all_swift = "\n".join(
            path.read_text(encoding="utf-8") for path in sorted(bench_dir.glob("*.swift"))
        )
        for suite, test_class in mapping.items():
            self.assertIn(
                f"class {test_class}:",
                all_swift,
                f"mapped class {test_class} for suite {suite} not found in DevTypeBenchmarkTests",
            )

        post_paste = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))["metrics"][
            "post_paste.coordinator_dispatch_1000"
        ]
        # End-to-end retry of post_paste.coordinator_dispatch_1000 must pass
        # PostPasteActionCoordinatorBenchmarkTests as --filter.
        with tempfile.TemporaryDirectory(prefix="devtype-bench-post-paste-") as tmp:
            root = Path(tmp)
            filter_log = root / "filters.txt"
            state_file = root / "count.txt"
            state_file.write_text("0", encoding="utf-8")
            payloads_file = root / "payloads.json"
            payloads_file.write_text(
                json.dumps(
                    [
                        self._full_report({"post_paste.coordinator_dispatch_1000": post_paste["ceiling_ms"] * 1.5}),
                        self._full_report({"post_paste.coordinator_dispatch_1000": post_paste["baseline_ms"]}),
                    ]
                ),
                encoding="utf-8",
            )
            runner = root / "runner.sh"
            runner.write_text(
                "#!/usr/bin/env bash\n"
                "set -euo pipefail\n"
                "OUT=''\n"
                "FILTER=''\n"
                "while [[ $# -gt 0 ]]; do\n"
                "  case \"$1\" in\n"
                "    --output) OUT=\"$2\"; shift 2 ;;\n"
                "    --filter) FILTER=\"$2\"; shift 2 ;;\n"
                "    --tier) shift 2 ;;\n"
                "    *) shift ;;\n"
                "  esac\n"
                "done\n"
                f"printf '%s\\n' \"$FILTER\" >> \"{filter_log}\"\n"
                f"python3 - \"{state_file}\" \"{payloads_file}\" \"$OUT\" <<'PY'\n"
                "import json, pathlib, sys\n"
                "state = pathlib.Path(sys.argv[1])\n"
                "payloads = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding='utf-8'))\n"
                "idx = int(state.read_text(encoding='utf-8'))\n"
                "state.write_text(str(idx + 1), encoding='utf-8')\n"
                "out = pathlib.Path(sys.argv[3])\n"
                "out.parent.mkdir(parents=True, exist_ok=True)\n"
                "out.write_text(json.dumps(payloads[min(idx, len(payloads) - 1)]), encoding='utf-8')\n"
                "PY\n",
                encoding="utf-8",
            )
            runner.chmod(0o755)
            out_path = root / "full-report.json"
            res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "full",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--output",
                    str(out_path),
                    "--runner-script",
                    str(runner),
                    "--strict-new",
                    "--max-retries",
                    "1",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            logged_filters = [
                line.strip()
                for line in filter_log.read_text(encoding="utf-8").splitlines()
                if line.strip()
            ]
            self.assertEqual(logged_filters, ["PostPasteActionCoordinatorBenchmarkTests"])

    def test_paired_mode_passes_with_drifted_static_baseline_and_cleans_worktree(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-bench-paired-pass-") as tmp:
            root = Path(tmp)
            repo, base_sha, head_sha = self._init_paired_git_repo(root)
            # Simulate a slower runner fleet where both base and head are 3x slower than static
            # baseline_ms on audit.b1_save_to_snapshot_2000 (135 ms vs 45 ms static, well under
            # 3000 ms ceiling): paired mode must PASS because head matches base.
            drifted = self._pr_report({"audit.b1_save_to_snapshot_2000": 135.0})
            runner, log_file = self._make_paired_fake_runner(
                root,
                base_payloads=[drifted],
                head_payloads=[drifted],
            )
            out_path = root / "paired-pass.json"
            md_path = root / "paired-summary.md"
            result = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "pr",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--compare-base-ref",
                    base_sha,
                    "--repo-root",
                    str(repo),
                    "--output",
                    str(out_path),
                    "--runner-script",
                    str(runner),
                    "--strict-new",
                    "--max-retries",
                    "1",
                    "--markdown-summary",
                    str(md_path),
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Paired benchmark check passed", result.stdout)
            report = json.loads(out_path.read_text(encoding="utf-8"))
            self.assertEqual(report["paired_comparison"]["base_sha"], base_sha)
            self.assertEqual(report["paired_comparison"]["head_sha"], head_sha)
            self.assertIn("audit.b1_save_to_snapshot_2000", report["paired_comparison"]["base_metrics"])

            summary = md_path.read_text(encoding="utf-8")
            self.assertIn("## Paired PR Release Benchmark Comparison (Base vs Head)", summary)
            self.assertIn("| Base (ms) | Head (ms) |", summary)
            self.assertIn(base_sha[:12], summary)
            self.assertIn(head_sha[:12], summary)

            invocations = [
                json.loads(line) for line in log_file.read_text(encoding="utf-8").splitlines()
            ]
            self.assertEqual([inv["role"] for inv in invocations], ["base", "head"])

            # Worktree must be removed and head repo must stay clean.
            wt_list = subprocess.run(
                ["git", "-C", str(repo), "worktree", "list", "--porcelain"],
                check=True,
                capture_output=True,
                text=True,
            ).stdout
            self.assertEqual(wt_list.count("worktree "), 1, wt_list)
            status = subprocess.run(
                ["git", "-C", str(repo), "status", "--porcelain"],
                check=True,
                capture_output=True,
                text=True,
            ).stdout
            self.assertEqual(status.strip(), "")

    def test_paired_mode_retries_failing_suites_in_pairs_and_recovers_transient_jitter(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-bench-paired-retry-") as tmp:
            root = Path(tmp)
            repo, base_sha, _ = self._init_paired_git_repo(root)
            runner, log_file = self._make_paired_fake_runner(
                root,
                base_payloads=[
                    self._pr_report({"audit.b6_clip_window": 0.05}),
                    self._pr_report({"audit.b6_clip_window": 0.05}),
                ],
                head_payloads=[
                    self._pr_report({"audit.b6_clip_window": 0.25}),
                    self._pr_report({"audit.b6_clip_window": 0.05}),
                ],
            )
            out_path = root / "paired-retry.json"
            md_path = root / "paired-retry.md"
            result = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "pr",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--compare-base-ref",
                    base_sha,
                    "--repo-root",
                    str(repo),
                    "--output",
                    str(out_path),
                    "--runner-script",
                    str(runner),
                    "--strict-new",
                    "--max-retries",
                    "1",
                    "--markdown-summary",
                    str(md_path),
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            report = json.loads(out_path.read_text(encoding="utf-8"))
            self.assertEqual(report["retried_metrics"], ["audit.b6_clip_window"])
            self.assertIn("Retried once in pairs (base + head)", md_path.read_text(encoding="utf-8"))

            invocations = [
                json.loads(line) for line in log_file.read_text(encoding="utf-8").splitlines()
            ]
            self.assertEqual(
                invocations,
                [
                    {"role": "base", "tier": "pr", "filter": ""},
                    {"role": "head", "tier": "pr", "filter": ""},
                    {"role": "base", "tier": "pr", "filter": "AuditBenchmarkTests"},
                    {"role": "head", "tier": "pr", "filter": "AuditBenchmarkTests"},
                ],
            )

    def test_paired_mode_blocks_real_regression_provisional_regression_and_ceiling_breach(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-bench-paired-fail-") as tmp:
            root = Path(tmp)
            repo, base_sha, _ = self._init_paired_git_repo(root)

            # Case 1: persistent relative regression on head vs base -> FAIL after paired retry.
            reg_dir = root / "reg"
            reg_dir.mkdir()
            reg_runner, _ = self._make_paired_fake_runner(
                reg_dir,
                base_payloads=[
                    self._pr_report({"audit.b6_clip_window": 0.05}),
                    self._pr_report({"audit.b6_clip_window": 0.05}),
                ],
                head_payloads=[
                    self._pr_report({"audit.b6_clip_window": 0.25}),
                    self._pr_report({"audit.b6_clip_window": 0.26}),
                ],
            )
            reg_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "pr",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--compare-base-ref",
                    base_sha,
                    "--repo-root",
                    str(repo),
                    "--output",
                    str(reg_dir / "report.json"),
                    "--runner-script",
                    str(reg_runner),
                    "--strict-new",
                    "--max-retries",
                    "1",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(reg_res.returncode, 1, reg_res.stdout + reg_res.stderr)
            self.assertIn("after bounded single paired retry", reg_res.stderr)

            # Case 2: even a statically provisional PR metric fails when head regresses vs live base.
            prov_dir = root / "prov"
            prov_dir.mkdir()
            prov_runner, _ = self._make_paired_fake_runner(
                prov_dir,
                base_payloads=[self._pr_report({"audit.tap_callback_scoped_1000": 10.0})],
                head_payloads=[self._pr_report({"audit.tap_callback_scoped_1000": 35.0})],
            )
            prov_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "pr",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--compare-base-ref",
                    base_sha,
                    "--repo-root",
                    str(repo),
                    "--output",
                    str(prov_dir / "report.json"),
                    "--runner-script",
                    str(prov_runner),
                    "--strict-new",
                    "--max-retries",
                    "0",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(prov_res.returncode, 1, prov_res.stdout + prov_res.stderr)
            self.assertIn("audit.tap_callback_scoped_1000", prov_res.stdout)
            self.assertIn("FAIL", prov_res.stdout)

            # Case 3: absolute ceiling breach still fails even when base and head are equally slow.
            ceil_dir = root / "ceil"
            ceil_dir.mkdir()
            over_ceiling = self._pr_report({"selection_monitor.hop_ms": 6.0})
            ceil_runner, _ = self._make_paired_fake_runner(
                ceil_dir,
                base_payloads=[over_ceiling],
                head_payloads=[over_ceiling],
            )
            ceil_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "pr",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--compare-base-ref",
                    base_sha,
                    "--repo-root",
                    str(repo),
                    "--output",
                    str(ceil_dir / "report.json"),
                    "--runner-script",
                    str(ceil_runner),
                    "--strict-new",
                    "--max-retries",
                    "0",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(ceil_res.returncode, 1, ceil_res.stdout + ceil_res.stderr)
            self.assertIn("exceeds ceiling", ceil_res.stdout)

    def _subset_report(
        self, suites: set[str], overrides: dict[str, float] | None = None
    ) -> dict:
        baseline = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))
        metrics = {}
        for mid, entry in baseline["metrics"].items():
            if entry["suite"] not in suites:
                continue
            measured = entry["baseline_ms"]
            if overrides and mid in overrides:
                measured = overrides[mid]
            metrics[mid] = {
                "suite": entry["suite"],
                "measured_ms": measured,
                "ceiling_ms": entry["ceiling_ms"],
            }
        return {
            "schema_version": 1,
            "configuration": "release",
            "tier": "custom",
            "git_sha": "a" * 40,
            "executed_tests": len(metrics),
            "suites": sorted({m["suite"] for m in metrics.values()}),
            "metrics": metrics,
        }

    def test_paired_mode_supports_explicit_suites_filter_and_blocks_provisional_extended_regression(
        self,
    ) -> None:
        selected = {"PostPasteActionCoordinatorTests", "VoiceDictationFinishBenchmarkTests"}
        suites_csv = "PostPasteActionCoordinatorTests,VoiceDictationFinishBenchmarkTests"
        with tempfile.TemporaryDirectory(prefix="devtype-bench-paired-suites-") as tmp:
            root = Path(tmp)
            repo, base_sha, _ = self._init_paired_git_repo(root)

            # Passing paired run with --suites must pass mapped SwiftPM --filter to runner.
            pass_dir = root / "pass"
            pass_dir.mkdir()
            pass_runner, pass_log = self._make_paired_fake_runner(
                pass_dir,
                base_payloads=[self._subset_report(selected)],
                head_payloads=[self._subset_report(selected)],
            )
            pass_out = pass_dir / "report.json"
            pass_md = pass_dir / "summary.md"
            pass_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "full",
                    "--suites",
                    suites_csv,
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--compare-base-ref",
                    base_sha,
                    "--repo-root",
                    str(repo),
                    "--output",
                    str(pass_out),
                    "--runner-script",
                    str(pass_runner),
                    "--strict-new",
                    "--max-retries",
                    "0",
                    "--markdown-summary",
                    str(pass_md),
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(pass_res.returncode, 0, pass_res.stdout + pass_res.stderr)
            invocations = [
                json.loads(line) for line in pass_log.read_text(encoding="utf-8").splitlines()
            ]
            expected_filter = (
                "PostPasteActionCoordinatorBenchmarkTests|VoiceDictationFinishBenchmarkTests"
            )
            self.assertEqual(
                invocations,
                [
                    {"role": "base", "tier": "full", "filter": expected_filter},
                    {"role": "head", "tier": "full", "filter": expected_filter},
                ],
            )
            report = json.loads(pass_out.read_text(encoding="utf-8"))
            self.assertEqual(report["paired_comparison"]["suites_filter"], sorted(selected))
            md_text = pass_md.read_text(encoding="utf-8")
            self.assertIn("`PostPasteActionCoordinatorTests`", md_text)
            self.assertIn("`VoiceDictationFinishBenchmarkTests`", md_text)

            # Regressing a statically provisional extended metric must FAIL in paired --suites mode.
            fail_dir = root / "fail"
            fail_dir.mkdir()
            fail_runner, _ = self._make_paired_fake_runner(
                fail_dir,
                base_payloads=[
                    self._subset_report(selected, {"post_paste.coordinator_dispatch_1000": 4.0})
                ],
                head_payloads=[
                    self._subset_report(selected, {"post_paste.coordinator_dispatch_1000": 15.0})
                ],
            )
            fail_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "full",
                    "--suites",
                    suites_csv,
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--compare-base-ref",
                    base_sha,
                    "--repo-root",
                    str(repo),
                    "--output",
                    str(fail_dir / "report.json"),
                    "--runner-script",
                    str(fail_runner),
                    "--strict-new",
                    "--max-retries",
                    "0",
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(fail_res.returncode, 1, fail_res.stdout + fail_res.stderr)
            self.assertIn("post_paste.coordinator_dispatch_1000", fail_res.stdout)
            self.assertIn("FAIL", fail_res.stdout)

            # Unknown suite name must exit 2.
            bad_res = subprocess.run(
                [
                    "python3",
                    str(GATE_SCRIPT),
                    "--tier",
                    "full",
                    "--suites",
                    "NonExistentBenchmarkTests",
                    "--baseline",
                    str(HOSTED_BASELINE_PATH),
                    "--compare-base-ref",
                    base_sha,
                    "--repo-root",
                    str(repo),
                    "--output",
                    str(fail_dir / "bad.json"),
                    "--runner-script",
                    str(fail_runner),
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=15,
            )
            self.assertEqual(bad_res.returncode, 2, bad_res.stdout + bad_res.stderr)
            self.assertIn("unknown benchmark suite", bad_res.stderr)

    def test_route_benchmark_suites_covers_domains_shared_core_and_skips_unrelated_prs(
        self,
    ) -> None:
        import importlib.util
        import sys

        spec = importlib.util.spec_from_file_location("route_benchmark_suites_test", ROUTE_SCRIPT)
        assert spec is not None and spec.loader is not None
        router = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = router
        spec.loader.exec_module(router)

        checker_spec = importlib.util.spec_from_file_location("check_baseline_for_route", CHECK_SCRIPT)
        assert checker_spec is not None and checker_spec.loader is not None
        checker = importlib.util.module_from_spec(checker_spec)
        sys.modules[checker_spec.name] = checker
        checker_spec.loader.exec_module(checker)

        baseline = json.loads(HOSTED_BASELINE_PATH.read_text(encoding="utf-8"))
        all_suites = {entry["suite"] for entry in baseline["metrics"].values()}
        full_only = all_suites - set(checker.PR_TIER_SUITES)
        self.assertEqual(set(router.EXTENDED_SUITES), full_only)
        self.assertEqual(len(router.EXTENDED_SUITES), 9)

        # Unrelated docs / UI panel changes skip extended shards.
        unrelated = router.route_paths(
            ["docs/DEVELOPMENT.md", "Sources/DevTypeAppCore/HomeViewController.swift"]
        )
        self.assertFalse(unrelated["should_run"])
        self.assertEqual(unrelated["suites"], [])
        self.assertEqual(unrelated["reason"], "no-extended-paths-changed")

        # Voice change routes only the two voice extended suites.
        voice = router.route_paths(["Sources/ExpanderEngine/Voice/VoiceSessionCoordinator.swift"])
        self.assertTrue(voice["should_run"])
        self.assertEqual(
            voice["suites"],
            ["VoiceDictationFinishBenchmarkTests", "VoiceStreamingBenchmarkTests", "VoiceSynthesisBenchmarkTests"],
        )

        # AI change routes both AI Markdown stripper and LocalAI suites.
        ai = router.route_paths(["Sources/ExpanderEngine/AI/AIMarkdownStripper.swift"])
        self.assertEqual(
            ai["suites"],
            ["AIMarkdownStripperTests", "LocalAITransformBenchmarkTests"],
        )

        # Shared core files route all 8 extended suites.
        for shared_path in (
            "Package.swift",
            "Scripts/run-benchmarks.sh",
            "Sources/ExpanderEngine/Models/SnippetModel.swift",
            "docs/benchmarks/hosted-macos-26-baseline.json",
            ".github/workflows/ci.yml",
        ):
            shared = router.route_paths([shared_path])
            self.assertTrue(shared["should_run"], shared_path)
            self.assertEqual(shared["suite_count"], 9, shared_path)
            self.assertEqual(shared["reason"], "shared-core-change", shared_path)

        # CLI --github-output contract.
        with tempfile.TemporaryDirectory(prefix="devtype-bench-route-") as tmp:
            gh_out = Path(tmp) / "gh-output.txt"
            res = subprocess.run(
                [
                    "python3",
                    str(ROUTE_SCRIPT),
                    "--paths",
                    "Sources/ExpanderEngine/Engine/PostPasteActionCoordinator.swift",
                    "--github-output",
                    str(gh_out),
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=10,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            out_text = gh_out.read_text(encoding="utf-8")
            self.assertIn("should_run=true\n", out_text)
            self.assertIn("suites=PostPasteActionCoordinatorTests\n", out_text)
            self.assertIn("suite_count=1\n", out_text)


if __name__ == "__main__":
    unittest.main()
