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

    def test_detects_ceiling_violation(self) -> None:
        regressed = self._make_current_from_baseline({"snippet_store.async_dispatch_2000": 1.25})
        result = self._run_checker(regressed)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("exceeds ceiling", result.stdout)

    def test_sub_millisecond_noise_floor_avoids_false_positives(self) -> None:
        # audit.b6_clip_window baseline is 0.01 ms; 0.05 ms is 5x but within the 1.0 ms noise floor.
        noisy_ok = self._make_current_from_baseline({"audit.b6_clip_window": 0.05})
        ok_result = self._run_checker(noisy_ok)
        self.assertEqual(ok_result.returncode, 0, ok_result.stdout + ok_result.stderr)

        # 2.0 ms exceeds baseline + noise_floor (1.01 ms) and must fail.
        too_slow = self._make_current_from_baseline({"audit.b6_clip_window": 2.0})
        fail_result = self._run_checker(too_slow)
        self.assertEqual(fail_result.returncode, 1, fail_result.stdout + fail_result.stderr)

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
            "audit.tap_callback_scoped_1000": "AuditBenchmarkTests",
            "expansion.s6_image_attachment": "ExpansionHotPathBenchmarkTests",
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

    def test_ci_local_enforces_strict_new_against_release_baseline(self) -> None:
        ci_local = (ROOT / "Scripts" / "ci-local.sh").read_text(encoding="utf-8")
        self.assertIn("check-benchmark-baseline.py", ci_local)
        self.assertIn('--baseline "${ROOT}/docs/benchmarks/release-baseline.json"', ci_local)
        self.assertIn("--strict-new", ci_local)


class HostedBenchmarkJobTests(unittest.TestCase):
    def test_hosted_job_is_advisory_against_hosted_baseline_with_strict_new(self) -> None:
        """The hosted macos-26 job compares against docs/benchmarks/hosted-macos-26-baseline.json
        with --strict-new, but stays advisory (and label-gated on pull requests) until that
        baseline holds recorded hosted runs: release.yml calls ci.yml, so a blocking job would
        hold releases on unmeasured ceilings."""
        ci = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        job_body = ci.split("\n  benchmark:\n", 1)[1]
        job_header = job_body.split("\n    steps:\n", 1)[0]
        self.assertIn("runs-on: macos-26", job_header)
        self.assertIn("continue-on-error: true", job_header)
        self.assertIn(
            "(github.event_name == 'pull_request' && contains(github.event.pull_request.labels.*.name, 'run-benchmarks'))",
            job_header,
        )
        self.assertIn("--baseline docs/benchmarks/hosted-macos-26-baseline.json", job_body)
        self.assertIn("--strict-new", job_body)

    def test_live_baseline_workflow_enforces_live_expansion_baseline_and_isolation(self) -> None:
        workflow = (ROOT / ".github/workflows/baseline-benchmark.yml").read_text(encoding="utf-8")
        self.assertIn("runs-on: [self-hosted, macOS, ARM64, devtype-gui-bench]", workflow)
        self.assertIn("DEVTYPE_ISOLATED_BENCH_RUNNER", workflow)
        self.assertIn("--baseline docs/benchmarks/live-expansion-baseline.json", workflow)
        self.assertIn("--strict-new", workflow)
        self.assertIn('--markdown-summary "${GITHUB_STEP_SUMMARY}"', workflow)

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


class BenchmarkRunnerTests(unittest.TestCase):
    REQUIRED_SUITES: tuple[str, ...] = (
        "AuditBenchmarkTests",
        "ExpansionHotPathBenchmarkTests",
        "FollowThroughBenchmarkTests",
        "LocalAITransformBenchmarkTests",
        "MarkdownCompilerBenchmarkTests",
        "PaletteSearchBenchmarkTests",
        "PostPasteActionCoordinatorTests",
        "SelectionMonitorBenchmarkTests",
        "SnippetStoreAsyncMutationTests",
        "TriggerConflictTests",
        "VoiceStreamingBenchmarkTests",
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
        self.assertEqual(len(report["metrics"]), count)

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
        self.assertIn("VoiceStreamingBenchmarkTests", result.stderr)

    def test_rejects_nonzero_swift_exit(self) -> None:
        output = f"{self._metric_lines()}\n{self._summary(count=7)}"
        result, _ = self._run_fixture(output, status=1)
        self.assertEqual(result.returncode, 1)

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


if __name__ == "__main__":
    unittest.main()
