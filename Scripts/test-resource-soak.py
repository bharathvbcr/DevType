#!/usr/bin/env python3
"""Unit and workflow-contract tests for the release-mode resource soak harness."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BASELINE_PATH = ROOT / "docs" / "benchmarks" / "resource-baseline.json"
CHECK_SCRIPT = ROOT / "Scripts" / "check-resource-soak.py"
RUN_SCRIPT = ROOT / "Scripts" / "run-resource-soak.sh"


def _make_sample_report(
    *,
    idle_cpu: float = 0.42,
    idle_peak_bytes: int = 48 * 1_048_576,
    idle_slope_bytes_per_min: float = 8_192.0,
    burst_iterations: int = 2_000,
    burst_matched: int = 2_000,
    burst_peak_bytes: int = 64 * 1_048_576,
    burst_retained_delta_bytes: int = 2 * 1_048_576,
    whisper_status: str = "measured",
    whisper_model: str = "tiny.en",
    whisper_cold_start_seconds: float = 1.85,
    whisper_cold_start_rss: int = 128 * 1_048_576,
    whisper_idle_rss: int = 132 * 1_048_576,
    whisper_eviction_reclaimed: bool = True,
    whisper_post_active: bool = False,
    whisper_skip_reason: str | None = None,
    whisper_failure_reason: str | None = None,
) -> dict:
    whisper_section: dict = {
        "status": whisper_status,
        "model_id": whisper_model,
        "catalog_model_bytes": 77_704_715 if whisper_model == "tiny.en" else 147_964_211,
        "eviction_triggered": whisper_status == "measured",
        "eviction_reclaimed": whisper_eviction_reclaimed if whisper_status == "measured" else False,
        "post_eviction_child_active": whisper_post_active if whisper_status == "measured" else False,
    }
    if whisper_status == "measured":
        whisper_section.update(
            {
                "cold_start_seconds": whisper_cold_start_seconds,
                "cold_start_child_rss_bytes": whisper_cold_start_rss,
                "cold_start_child_phys_footprint_bytes": whisper_cold_start_rss,
                "idle_peak_child_rss_bytes": whisper_idle_rss,
                "idle_peak_child_phys_footprint_bytes": whisper_idle_rss,
                "post_eviction_child_rss_bytes": 0 if not whisper_post_active else whisper_idle_rss,
            }
        )
    elif whisper_status == "skipped":
        whisper_section["skip_reason"] = whisper_skip_reason or "whisper_binary_not_installed"
    elif whisper_status == "failed":
        whisper_section["failure_reason"] = whisper_failure_reason or "never_became_ready"

    return {
        "schema_version": 1,
        "generated_at": "2026-12-15T00:00:00Z",
        "build_configuration": "release",
        "release_tag": "v1.6.2",
        "environment": {
            "macos_version": "Version 15.0",
            "hardware_model": "Mac15,6",
            "chip": "Apple M3 Pro",
            "physical_memory_bytes": 18 * 1_073_741_824,
            "processor_count": 11,
        },
        "configuration": {
            "duration_seconds": 180.0,
            "sample_interval_seconds": 5.0,
            "burst_iterations": burst_iterations,
            "burst_settle_seconds": 10.0,
            "whisper_model_id": whisper_model,
            "whisper_idle_seconds": 15.0,
            "timer_cadences": [
                "SecureInputMonitor=350ms",
                "EventTapHealth=2s",
                "PermissionObserver=2s/30s",
                "DevLogMirror=60s",
                "ResourceGovernor=event-driven",
            ],
        },
        "idle": {
            "sample_count": 37,
            "duration_seconds": 180.0,
            "steady_state_cpu_percent": idle_cpu,
            "mean_instant_cpu_percent": idle_cpu,
            "initial_phys_footprint_bytes": 46 * 1_048_576,
            "final_phys_footprint_bytes": 47 * 1_048_576,
            "peak_phys_footprint_bytes": idle_peak_bytes,
            "mean_phys_footprint_bytes": 46_500_000,
            "memory_growth_slope_bytes_per_min": idle_slope_bytes_per_min,
        },
        "expansion_burst": {
            "iterations": burst_iterations,
            "matched_count": burst_matched,
            "duration_seconds": 1.4,
            "pre_burst_phys_footprint_bytes": 47 * 1_048_576,
            "peak_phys_footprint_bytes": burst_peak_bytes,
            "post_settle_phys_footprint_bytes": 47 * 1_048_576 + burst_retained_delta_bytes,
            "post_burst_retained_delta_bytes": burst_retained_delta_bytes,
        },
        "whisper_server": whisper_section,
        "samples": [
            {
                "elapsed_seconds": 0.0,
                "stage": "idle",
                "host_phys_footprint_bytes": 46 * 1_048_576,
                "host_resident_bytes": 46 * 1_048_576,
                "host_peak_resident_bytes": 48 * 1_048_576,
                "host_compressed_bytes": 0,
                "host_cpu_user_seconds": 0.1,
                "host_cpu_system_seconds": 0.05,
                "host_cpu_usage_percent": 0.3,
                "host_thread_count": 7,
                "child_active": False,
                "governor_evictions": 0,
            }
        ],
    }


class ResourceSoakValidatorTests(unittest.TestCase):
    def _run_validator(
        self, report: dict, *extra_args: str
    ) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory(prefix="devtype-soak-check-") as directory:
            report_path = Path(directory) / "soak-report.json"
            report_path.write_text(json.dumps(report), encoding="utf-8")
            return subprocess.run(
                [
                    "python3",
                    str(CHECK_SCRIPT),
                    "--baseline",
                    str(BASELINE_PATH),
                    "--report",
                    str(report_path),
                    *extra_args,
                ],
                capture_output=True,
                text=True,
                check=False,
                timeout=10,
            )

    def test_healthy_report_passes_baseline(self) -> None:
        result = self._run_validator(_make_sample_report())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Resource soak baseline check passed", result.stdout)

    def test_healthy_base_en_report_passes_baseline(self) -> None:
        report = _make_sample_report(
            whisper_model="base.en",
            whisper_cold_start_rss=220 * 1_048_576,
            whisper_idle_rss=230 * 1_048_576,
        )
        result = self._run_validator(report, "--require-whisper")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_idle_cpu_regression_fails(self) -> None:
        result = self._run_validator(_make_sample_report(idle_cpu=3.75))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("idle.steady_state_cpu_percent", result.stdout)
        self.assertIn("FAIL", result.stdout)

    def test_idle_peak_footprint_regression_fails(self) -> None:
        result = self._run_validator(_make_sample_report(idle_peak_bytes=200 * 1_048_576))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("idle.peak_phys_footprint", result.stdout)

    def test_memory_leak_slope_regression_fails(self) -> None:
        # 1 MiB/min exceeds the 256 KiB/min baseline ceiling.
        result = self._run_validator(_make_sample_report(idle_slope_bytes_per_min=1_048_576.0))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("idle.memory_growth_slope", result.stdout)

    def test_expansion_burst_retained_memory_regression_fails(self) -> None:
        result = self._run_validator(
            _make_sample_report(burst_retained_delta_bytes=32 * 1_048_576)
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("expansion_burst.post_burst_retained_delta", result.stdout)

    def test_whisper_child_rss_regression_fails(self) -> None:
        result = self._run_validator(_make_sample_report(whisper_idle_rss=320 * 1_048_576))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("whisper_server.tiny.en.idle_peak_rss", result.stdout)

    def test_whisper_eviction_failure_fails(self) -> None:
        result = self._run_validator(
            _make_sample_report(whisper_eviction_reclaimed=False, whisper_post_active=True)
        )
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("whisper_server.tiny.en.eviction_reclaimed", result.stdout)

    def test_whisper_skipped_passes_by_default_and_fails_when_required(self) -> None:
        skipped = _make_sample_report(
            whisper_status="skipped",
            whisper_skip_reason="whisper_binary_not_installed",
        )
        ok_result = self._run_validator(skipped)
        self.assertEqual(ok_result.returncode, 0, ok_result.stdout + ok_result.stderr)
        self.assertIn("SKIP", ok_result.stdout)

        fail_result = self._run_validator(skipped, "--require-whisper")
        self.assertEqual(fail_result.returncode, 1, fail_result.stdout + fail_result.stderr)
        self.assertIn("whisper_server.stage", fail_result.stdout)

    def test_privacy_guard_rejects_filesystem_paths(self) -> None:
        leaky = _make_sample_report()
        leaky["environment"]["chip"] = "/Users/dev/secret-model"
        result = self._run_validator(leaky)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("privacy.no_filesystem_paths", result.stdout)

    def test_markdown_summary_output(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-soak-md-") as directory:
            report_path = Path(directory) / "soak-report.json"
            summary_path = Path(directory) / "summary.md"
            report_path.write_text(json.dumps(_make_sample_report()), encoding="utf-8")
            result = subprocess.run(
                [
                    "python3",
                    str(CHECK_SCRIPT),
                    "--baseline",
                    str(BASELINE_PATH),
                    "--report",
                    str(report_path),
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
            self.assertIn("## Resource Soak Baseline Verification", summary)
            self.assertIn("`idle.memory_growth_slope`", summary)


class ResourceSoakWorkflowContractTests(unittest.TestCase):
    def test_resource_soak_workflow_uses_self_hosted_arm64_and_workflow_call(self) -> None:
        soak_yml = (ROOT / ".github/workflows/resource-soak.yml").read_text(encoding="utf-8")
        on_block = soak_yml.split("\non:\n", 1)[1].split("\nconcurrency:", 1)[0]
        self.assertIn("workflow_call:", on_block)
        self.assertNotIn("push:", on_block)
        workflow_call_block = on_block.split("workflow_call:", 1)[1]
        require_whisper_block = workflow_call_block.split("require_whisper:", 1)[1]
        self.assertIn("default: true", require_whisper_block)
        self.assertIn("runs-on: [self-hosted, macOS, ARM64, devtype-gui-bench]", soak_yml)
        self.assertIn("./Scripts/run-resource-soak.sh", soak_yml)
        self.assertIn("--enforce-baselines", soak_yml)
        self.assertRegex(soak_yml, r"actions/upload-artifact@[0-9a-f]{40} # v7\.")

    def test_release_workflow_blocks_on_a_failed_soak_but_lets_an_unregistered_runner_skip(self) -> None:
        release_yml = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("vars.RESOURCE_SOAK_RUNNER == 'true'", release_yml)
        soak_caller = release_yml.split("\n  resource-soak:\n", 1)[1].split("\n  ai-eval:\n", 1)[0]
        self.assertIn("uses: ./.github/workflows/resource-soak.yml", soak_caller)
        self.assertIn("require_whisper: true", soak_caller)
        release_job = release_yml.split("\n  release:\n", 1)[1]
        self.assertIn("needs: [ci, baseline-benchmark, resource-soak, ai-eval]", release_job)
        # The soak job is gated on vars.RESOURCE_SOAK_RUNNER, so requiring 'success' alone
        # would block every tag release while no soak runner is registered.
        self.assertIn(
            "(needs.resource-soak.result == 'success' || needs.resource-soak.result == 'skipped')",
            release_job,
        )
        self.assertIn("dist/resource-soak-report.json", release_job)

    def test_resource_metrics_enforces_baselines_and_supports_workflow_call(self) -> None:
        metrics_yml = (ROOT / ".github/workflows/resource-metrics.yml").read_text(encoding="utf-8")
        on_block = metrics_yml.split("\non:\n", 1)[1].split("\nconcurrency:", 1)[0]
        self.assertIn("cron: '0 6 * * 1'", on_block)
        self.assertIn("workflow_call:", on_block)
        self.assertIn("default: true", metrics_yml)
        self.assertIn("github.event_name == 'schedule' || inputs.enforce_baselines", metrics_yml)
        self.assertIn("--enforce-baselines", metrics_yml)

    def test_ci_workflow_gates_path_filtered_prs_with_resource_metrics_without_soak(self) -> None:
        ci_yml = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        self.assertNotIn("run-resource-soak.sh", ci_yml)
        self.assertNotIn("resource-soak.yml", ci_yml)
        self.assertIn("resource-metrics-filter:", ci_yml)
        self.assertIn("uses: ./.github/workflows/resource-metrics.yml", ci_yml)
        # Advisory from CI until hosted trend artifacts back the tightened ceilings.
        resource_metrics_caller = ci_yml.split("\n  resource-metrics:\n", 1)[1]
        self.assertIn("enforce_baselines: false", resource_metrics_caller)
        self.assertNotIn("enforce_baselines: true", resource_metrics_caller)
        self.assertIn("Sources/*|Tests/*|ResourceMetrics.xctestplan|Scripts/run-resource-metrics.sh|Scripts/extract-xctmetrics.py", ci_yml)

    def test_baseline_includes_calibration_metadata(self) -> None:
        baseline = json.loads(BASELINE_PATH.read_text(encoding="utf-8"))
        self.assertIn("calibration", baseline)
        self.assertIn("devtype-gui-bench", baseline["calibration"]["runner_labels"])

    def test_run_resource_soak_script_is_executable(self) -> None:
        self.assertTrue(RUN_SCRIPT.is_file())
        self.assertNotEqual(RUN_SCRIPT.stat().st_mode & 0o111, 0)


if __name__ == "__main__":
    unittest.main()
