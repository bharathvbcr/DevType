#!/usr/bin/env python3
"""Hosted benchmark gate wrapper with bounded single retry for transient runner jitter.

Runs `Scripts/run-benchmarks.sh` for the requested tier (`pr` or `full`), evaluates the
resulting JSON report via `Scripts/check-benchmark-baseline.py`, and — if any metrics fail
due to timing regression or ceiling breach — retries only the failing suites once to filter
transient `macos-26` CPU throttling while still failing deterministically on real regressions.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import pathlib
import subprocess
import sys
import tempfile

# Maps emitted suite names in DEVTYPE_BENCH_RESULT to SwiftPM test class names in
# DevTypeBenchmarkTests for targeted single-metric/suite retries.
SUITE_TO_TEST_FILTER: dict[str, str] = {
    "AIMarkdownStripperTests": "AIMarkdownStripperBenchmarkTests",
    "AuditBenchmarkTests": "AuditBenchmarkTests",
    "ExpansionHotPathBenchmarkTests": "ExpansionHotPathBenchmarkTests",
    "FollowThroughBenchmarkTests": "FollowThroughBenchmarkTests",
    "LibraryDirectoryBenchmarkTests": "LibraryDirectoryBenchmarkTests",
    "LocalAITransformBenchmarkTests": "LocalAITransformBenchmarkTests",
    "MarkdownCompilerBenchmarkTests": "MarkdownCompilerBenchmarkTests",
    "MultiSegmentExpansionBenchmarkTests": "MultiSegmentExpansionBenchmarkTests",
    "PaletteSearchBenchmarkTests": "PaletteSearchBenchmarkTests",
    "PostPasteActionCoordinatorTests": "PostPasteActionCoordinatorBenchmarkTests",
    "RTFDCompilerBenchmarkTests": "RTFDCompilerBenchmarkTests",
    "SelectionMonitorBenchmarkTests": "SelectionMonitorBenchmarkTests",
    "SnippetStoreAsyncMutationTests": "SnippetStoreAsyncMutationBenchmarkTests",
    "TriggerAliasScalingBenchmarkTests": "TriggerAliasScalingBenchmarkTests",
    "TriggerConflictTests": "TriggerConflictBenchmarkTests",
    "VoiceStreamingBenchmarkTests": "VoiceStreamingBenchmarkTests",
}


def _load_checker_module():
    checker_path = pathlib.Path(__file__).resolve().parent / "check-benchmark-baseline.py"
    spec = importlib.util.spec_from_file_location("check_benchmark_baseline", checker_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"unable to load {checker_path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def _is_retryable_failure(evaluation: object) -> bool:
    status = getattr(evaluation, "status", "")
    reason = getattr(evaluation, "reason", "")
    if status != "FAIL":
        return False
    # Missing or unbaselined metrics are structural contract failures, never transient jitter.
    if "missing from current report" in reason or "--strict-new" in reason:
        return False
    return True


def _run_benchmarks_script(
    runner_script: pathlib.Path,
    *,
    output_path: pathlib.Path,
    tier: str | None = None,
    filter_regex: str | None = None,
) -> subprocess.CompletedProcess[str]:
    cmd = ["bash", str(runner_script), "--output", str(output_path)]
    if tier is not None:
        cmd.extend(["--tier", tier])
    if filter_regex is not None:
        cmd.extend(["--filter", filter_regex])
    return subprocess.run(cmd, check=False, text=True)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run hosted release benchmarks with bounded single retry on transient failures."
    )
    parser.add_argument(
        "--tier",
        choices=("pr", "full"),
        default="full",
        help="Benchmark tier to execute (default: full).",
    )
    parser.add_argument(
        "--baseline",
        required=True,
        type=pathlib.Path,
        help="Path to committed baseline JSON.",
    )
    parser.add_argument(
        "--output",
        required=True,
        type=pathlib.Path,
        help="Destination path for the final benchmark report JSON.",
    )
    parser.add_argument(
        "--runner-script",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parent / "run-benchmarks.sh",
        help="Path to Scripts/run-benchmarks.sh (overridable in tests).",
    )
    parser.add_argument(
        "--max-retries",
        type=int,
        default=1,
        help="Maximum bounded retries for individual failing metrics (0 or 1; default: 1).",
    )
    parser.add_argument(
        "--strict-new",
        action="store_true",
        help="Fail if current report contains metrics not present in the baseline.",
    )
    parser.add_argument(
        "--markdown-summary",
        type=pathlib.Path,
        default=None,
        help="Optional path (e.g. $GITHUB_STEP_SUMMARY) to append a Markdown summary table.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.max_retries < 0 or args.max_retries > 1:
        print("error: --max-retries must be bounded to 0 or 1", file=sys.stderr)
        return 2

    checker = _load_checker_module()

    initial_run = _run_benchmarks_script(
        args.runner_script,
        output_path=args.output,
        tier=args.tier,
    )
    if initial_run.returncode != 0:
        return initial_run.returncode

    try:
        baseline_doc = checker._load_json(args.baseline, "baseline")
        current_doc = checker._load_json(args.output, "current")
        suites_filter = checker.resolve_suites_filter(args.tier, None)
        evaluations = checker.evaluate_report(
            baseline_doc,
            current_doc,
            strict_new=args.strict_new,
            suites_filter=suites_filter,
        )
    except (TypeError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    retryable_failures = [ev for ev in evaluations if _is_retryable_failure(ev)]
    retried_metric_ids: list[str] = []

    if retryable_failures and args.max_retries == 1:
        failing_suites = sorted({ev.suite for ev in retryable_failures})
        filter_targets = [SUITE_TO_TEST_FILTER.get(suite, suite) for suite in failing_suites]
        retry_filter = "|".join(filter_targets)
        failing_ids = [ev.metric_id for ev in retryable_failures]
        print(
            f"==> Retrying {len(failing_ids)} failing metric(s) once across "
            f"{len(failing_suites)} suite(s) ({retry_filter}) to filter runner jitter",
            file=sys.stderr,
        )

        with tempfile.TemporaryDirectory(prefix="devtype-bench-retry-") as tmpdir:
            retry_output = pathlib.Path(tmpdir) / "retry-report.json"
            retry_run = _run_benchmarks_script(
                args.runner_script,
                output_path=retry_output,
                tier=args.tier,
                filter_regex=retry_filter,
            )
            if retry_run.returncode == 0 and retry_output.is_file():
                retry_doc = checker._load_json(retry_output, "retry")
                retry_metrics = retry_doc.get("metrics", {})
                for metric_id in failing_ids:
                    if metric_id in retry_metrics:
                        previous = current_doc["metrics"].get(metric_id, {})
                        updated = dict(retry_metrics[metric_id])
                        if "measured_ms" in previous:
                            updated["initial_measured_ms"] = previous["measured_ms"]
                        updated["retried"] = True
                        current_doc["metrics"][metric_id] = updated
                        retried_metric_ids.append(metric_id)
                current_doc["retried_metrics"] = sorted(retried_metric_ids)
                args.output.write_text(
                    json.dumps(current_doc, indent=2, sort_keys=True) + "\n",
                    encoding="utf-8",
                )
                evaluations = checker.evaluate_report(
                    baseline_doc,
                    current_doc,
                    strict_new=args.strict_new,
                    suites_filter=suites_filter,
                )

    print(checker.format_text_table(evaluations))

    if args.markdown_summary is not None:
        markdown = checker.format_markdown_table(evaluations)
        if retried_metric_ids:
            markdown += (
                f"- Retried once for runner jitter: "
                f"{', '.join(f'`{m}`' for m in sorted(retried_metric_ids))}\n\n"
            )
        args.markdown_summary.parent.mkdir(parents=True, exist_ok=True)
        with args.markdown_summary.open("a", encoding="utf-8") as handle:
            handle.write(markdown)

    failures = [ev for ev in evaluations if ev.status == "FAIL"]
    if failures:
        print(
            f"\nerror: {len(failures)} benchmark metric(s) failed baseline verification"
            + (" (after bounded single retry)" if retried_metric_ids else ""),
            file=sys.stderr,
        )
        return 1

    retry_note = f" ({len(retried_metric_ids)} retried once)" if retried_metric_ids else ""
    print(f"\n==> Baseline check passed ({len(evaluations)} metrics verified{retry_note})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
