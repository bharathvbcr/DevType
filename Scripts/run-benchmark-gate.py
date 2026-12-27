#!/usr/bin/env python3
"""Hosted benchmark gate wrapper with bounded single retry and paired PR comparison.

Runs `Scripts/run-benchmarks.sh` for the requested tier (`pr`, `markdown`, or `full`), evaluates the
resulting JSON report via `Scripts/check-benchmark-baseline.py`, and — if any metrics fail
due to timing regression or ceiling breach — retries only the failing suites once to filter
transient hosted-runner CPU throttling while still failing deterministically on real regressions.

When `--compare-base-ref <SHA>` is supplied (pull requests), runs the requested tier on both
a temporary detached git worktree of the base commit and the head checkout on the same runner,
evaluating head timings against base timings plus `ceiling_ms`, `noise_floor_ms`, and
`max_regression_factor` from the committed baseline. Failing suites are retried in pairs on
both base and head when `--max-retries 1` is active.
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
    "AppRulePacingBenchmarkTests": "AppRulePacingBenchmarkTests",
    "AuditBenchmarkTests": "AuditBenchmarkTests",
    "BrowserAXURLBenchmarkTests": "BrowserAXURLBenchmarkTests",
    "DeadKeyTapBenchmarkTests": "DeadKeyTapBenchmarkTests",
    "ExpansionHotPathBenchmarkTests": "ExpansionHotPathBenchmarkTests",
    "FillInMacroBenchmarkTests": "FillInMacroBenchmarkTests",
    "FollowThroughBenchmarkTests": "FollowThroughBenchmarkTests",
    "LibraryDirectoryBenchmarkTests": "LibraryDirectoryBenchmarkTests",
    "LocalAITransformBenchmarkTests": "LocalAITransformBenchmarkTests",
    "MarkdownCompilerBenchmarkTests": "MarkdownCompilerBenchmarkTests",
    "MultiSegmentExpansionBenchmarkTests": "MultiSegmentExpansionBenchmarkTests",
    "PaletteSearchBenchmarkTests": "PaletteSearchBenchmarkTests",
    "PasteboardSnapshotBenchmarkTests": "PasteboardSnapshotBenchmarkTests",
    "PostPasteActionCoordinatorTests": "PostPasteActionCoordinatorBenchmarkTests",
    "RTFDCompilerBenchmarkTests": "RTFDCompilerBenchmarkTests",
    "SelectionMonitorBenchmarkTests": "SelectionMonitorBenchmarkTests",
    "SnippetStoreAsyncMutationTests": "SnippetStoreAsyncMutationBenchmarkTests",
    "TriggerAliasScalingBenchmarkTests": "TriggerAliasScalingBenchmarkTests",
    "TriggerConflictTests": "TriggerConflictBenchmarkTests",
    "VoiceDictationFinishBenchmarkTests": "VoiceDictationFinishBenchmarkTests",
    "VoiceStreamingBenchmarkTests": "VoiceStreamingBenchmarkTests",
    "VoiceSynthesisBenchmarkTests": "VoiceSynthesisBenchmarkTests",
}


# `run-benchmarks.sh` exits with this when every XCTest failure was a timing ceiling.
CEILING_BREACH_STATUS = 75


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
    # Missing, unbaselined, or forbidden-provisional metrics are structural contract failures,
    # never transient jitter.
    if (
        "missing from current report" in reason
        or "--strict-new" in reason
        or "provisional baseline forbidden" in reason
    ):
        return False
    return True


def _run_benchmarks_script(
    runner_script: pathlib.Path,
    *,
    output_path: pathlib.Path,
    tier: str | None = None,
    filter_regex: str | None = None,
    cwd: pathlib.Path | None = None,
) -> subprocess.CompletedProcess[str]:
    cwd_str = str(cwd) if cwd is not None else None
    if tier is not None and filter_regex is not None:
        return subprocess.run(
            [
                "bash",
                str(runner_script),
                "--output",
                str(output_path),
                "--tier",
                tier,
                "--filter",
                filter_regex,
            ],
            cwd=cwd_str,
            check=False,
            text=True,
        )
    if tier is not None:
        return subprocess.run(
            ["bash", str(runner_script), "--output", str(output_path), "--tier", tier],
            cwd=cwd_str,
            check=False,
            text=True,
        )
    if filter_regex is not None:
        return subprocess.run(
            ["bash", str(runner_script), "--output", str(output_path), "--filter", filter_regex],
            cwd=cwd_str,
            check=False,
            text=True,
        )
    return subprocess.run(
        ["bash", str(runner_script), "--output", str(output_path)],
        cwd=cwd_str,
        check=False,
        text=True,
    )


def _run_with_ceiling_retry(
    runner_script: pathlib.Path,
    *,
    retries_left: int,
    output_path: pathlib.Path,
    tier: str | None,
    filter_regex: str | None,
    cwd: pathlib.Path | None = None,
) -> tuple[int, int]:
    """Run the tier, repeating it once if only timing ceilings failed.

    A ceiling breach fails the XCTest run, so there is no report to pick failing metrics from and
    the whole tier runs again (the build is already done). Returns the exit status and the retries
    left; a breach that repeats fails.
    """
    while True:
        run = _run_benchmarks_script(
            runner_script,
            output_path=output_path,
            tier=tier,
            filter_regex=filter_regex,
            cwd=cwd,
        )
        if run.returncode != CEILING_BREACH_STATUS:
            return run.returncode, retries_left
        if retries_left < 1:
            return 1, retries_left
        retries_left -= 1
        print(
            "==> Only timing ceilings failed; running the tier once more to filter runner jitter",
            file=sys.stderr,
        )


def _resolve_git_commit(repo_root: pathlib.Path, ref: str) -> str:
    result = subprocess.run(
        ["git", "-C", str(repo_root), "rev-parse", "--verify", f"{ref}^{{commit}}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise ValueError(f"failed to resolve base ref '{ref}' in {repo_root}: {detail}")
    return result.stdout.strip()


def _resolve_worktree_runner(
    runner_script: pathlib.Path,
    repo_root: pathlib.Path,
    worktree_path: pathlib.Path,
) -> pathlib.Path:
    resolved_runner = runner_script.resolve()
    resolved_repo = repo_root.resolve()
    try:
        rel_runner = resolved_runner.relative_to(resolved_repo)
    except ValueError:
        return resolved_runner
    candidate = worktree_path / rel_runner
    return candidate if candidate.is_file() else resolved_runner


def build_paired_baseline(
    static_baseline_doc: dict,
    base_doc: dict,
    *,
    suites_filter: frozenset[str] | None = None,
) -> dict:
    """Build an evaluation baseline from freshly measured base timings plus static ceilings/floors."""
    base_metrics = base_doc.get("metrics", {})
    paired_metrics: dict[str, dict] = {}
    for metric_id, raw_entry in static_baseline_doc.get("metrics", {}).items():
        if not isinstance(raw_entry, dict):
            continue
        suite = str(raw_entry.get("suite", "unknown"))
        if suites_filter is not None and suite not in suites_filter:
            continue
        entry = dict(raw_entry)
        base_metric = base_metrics.get(metric_id)
        if isinstance(base_metric, dict) and "measured_ms" in base_metric:
            entry["baseline_ms"] = float(base_metric["measured_ms"])
            # Paired comparison uses a live measurement from the base commit on this runner,
            # so provisional static placeholders no longer downgrade regressions to ADVISORY.
            entry.pop("provisional", None)
        paired_metrics[metric_id] = entry

    paired_doc = dict(static_baseline_doc)
    paired_doc["metrics"] = paired_metrics
    return paired_doc


def _build_suites_filter_regex(suites_filter: frozenset[str] | None) -> str | None:
    if suites_filter is None:
        return None
    unknown = sorted(suites_filter - set(SUITE_TO_TEST_FILTER))
    if unknown:
        raise ValueError(
            f"unknown benchmark suite(s) in --suites: {', '.join(unknown)}"
        )
    targets = [SUITE_TO_TEST_FILTER[suite] for suite in sorted(suites_filter)]
    return "|".join(targets)


def format_paired_markdown_table(
    evaluations: list[object],
    *,
    base_sha: str,
    head_sha: str,
    retried_metric_ids: list[str],
    suites_filter: frozenset[str] | None = None,
) -> str:
    failures = [item for item in evaluations if getattr(item, "status", "") == "FAIL"]
    lines = [
        "## Paired PR Release Benchmark Comparison (Base vs Head)",
        "",
        f"- Base commit: `{base_sha[:12]}`",
        f"- Head commit: `{head_sha[:12]}`",
        f"- Metrics evaluated: **{len(evaluations)}**",
        f"- Failures: **{len(failures)}**",
    ]
    if suites_filter is not None:
        lines.append(
            f"- Suites: {', '.join(f'`{suite}`' for suite in sorted(suites_filter))}"
        )
    lines.extend(
        [
            "",
            "| Metric | Suite | Base (ms) | Head (ms) | Allowed (ms) | Ceiling (ms) | Ratio | Status |",
            "| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |",
        ]
    )
    for item in evaluations:
        baseline_ms = getattr(item, "baseline_ms", None)
        measured_ms = getattr(item, "measured_ms", None)
        allowed_ms = getattr(item, "allowed_ms", None)
        ceiling_ms = getattr(item, "ceiling_ms", None)
        ratio = getattr(item, "ratio", None)
        status = getattr(item, "status", "")
        reason = getattr(item, "reason", "")
        base_str = f"{baseline_ms:.2f}" if baseline_ms is not None else "—"
        head_str = f"{measured_ms:.2f}" if measured_ms is not None else "missing"
        allow_str = f"{allowed_ms:.2f}" if allowed_ms is not None else "—"
        ceil_str = f"{ceiling_ms:.2f}" if ceiling_ms is not None else "—"
        ratio_str = f"{ratio:.2f}x" if ratio is not None else "—"
        status_str = f"**{status}** ({reason})" if status in ("FAIL", "ADVISORY") else status
        lines.append(
            f"| `{item.metric_id}` | `{item.suite}` | {base_str} | {head_str} "
            f"| {allow_str} | {ceil_str} | {ratio_str} | {status_str} |"
        )
    lines.append("")
    if retried_metric_ids:
        lines.append(
            f"- Retried once in pairs (base + head) for runner jitter: "
            f"{', '.join(f'`{m}`' for m in sorted(retried_metric_ids))}"
        )
        lines.append("")
    return "\n".join(lines)


def _merge_retry_metrics(target_doc: dict, retry_doc: dict, metric_ids: list[str]) -> list[str]:
    retry_metrics = retry_doc.get("metrics", {})
    updated_ids: list[str] = []
    for metric_id in metric_ids:
        if metric_id not in retry_metrics:
            continue
        previous = target_doc["metrics"].get(metric_id, {})
        updated = dict(retry_metrics[metric_id])
        if "measured_ms" in previous:
            updated["initial_measured_ms"] = previous["measured_ms"]
        updated["retried"] = True
        target_doc["metrics"][metric_id] = updated
        updated_ids.append(metric_id)
    return updated_ids


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Run hosted release benchmarks with bounded single retry on transient failures."
    )
    parser.add_argument(
        "--tier",
        choices=("pr", "markdown", "full"),
        default="full",
        help="Benchmark tier to execute (default: full).",
    )
    parser.add_argument(
        "--suites",
        default=None,
        help=(
            "Optional comma-separated list of baseline suite names to execute and evaluate "
            "(overrides --tier suite selection for both paired and static runs)."
        ),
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
        "--compare-base-ref",
        default=None,
        help=(
            "Optional base git ref/SHA for paired base-versus-head PR benchmarking "
            "using a temporary git worktree on the same runner."
        ),
    )
    parser.add_argument(
        "--repo-root",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parent.parent,
        help="Git repository root for paired worktree execution (defaults to repo root).",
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
        "--forbid-provisional",
        action="store_true",
        help="Fail if any evaluated baseline metric is marked provisional: true.",
    )
    parser.add_argument(
        "--forbid-provisional-suites",
        default=None,
        help="Optional comma-separated list of suites whose baseline metrics must not be marked provisional: true.",
    )
    parser.add_argument(
        "--markdown-summary",
        type=pathlib.Path,
        default=None,
        help="Optional path (e.g. $GITHUB_STEP_SUMMARY) to append a Markdown summary table.",
    )
    return parser.parse_args(argv)


def _run_paired_mode(args: argparse.Namespace, checker: object) -> int:
    base_ref = (args.compare_base_ref or "").strip()
    if not base_ref:
        print("error: --compare-base-ref must be a non-empty git ref or SHA", file=sys.stderr)
        return 2

    repo_root = args.repo_root.resolve()
    baseline_path = args.baseline.resolve()
    output_path = args.output.resolve()
    runner_script = args.runner_script.resolve()
    markdown_summary = args.markdown_summary.resolve() if args.markdown_summary is not None else None

    try:
        base_sha = _resolve_git_commit(repo_root, base_ref)
        head_sha = _resolve_git_commit(repo_root, "HEAD")
        static_baseline_doc = checker._load_json(baseline_path, "baseline")
        suites_filter = checker.resolve_suites_filter(args.tier, args.suites)
        custom_filter_regex = (
            _build_suites_filter_regex(suites_filter) if args.suites is not None else None
        )
        forbid_provisional_suites = checker.resolve_forbid_provisional_suites(
            args.forbid_provisional_suites
        )
    except (TypeError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    with tempfile.TemporaryDirectory(prefix="devtype-bench-paired-") as tmpdir:
        tmp_root = pathlib.Path(tmpdir)
        worktree_path = tmp_root / "base-worktree"
        base_report_path = tmp_root / "base-report.json"

        add_wt = subprocess.run(
            [
                "git",
                "-C",
                str(repo_root),
                "worktree",
                "add",
                "--detach",
                str(worktree_path),
                base_sha,
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        if add_wt.returncode != 0:
            detail = (add_wt.stderr or add_wt.stdout).strip()
            print(
                f"error: failed to create base git worktree for {base_sha}: {detail}",
                file=sys.stderr,
            )
            return 2

        try:
            base_runner = _resolve_worktree_runner(runner_script, repo_root, worktree_path)
            scope_desc = (
                f"suites={','.join(sorted(suites_filter))}"
                if args.suites is not None and suites_filter is not None
                else f"tier={args.tier}"
            )
            print(
                f"==> Paired benchmark: running base commit {base_sha[:12]} ({scope_desc})",
                file=sys.stderr,
            )
            base_status, retries_left = _run_with_ceiling_retry(
                base_runner,
                retries_left=args.max_retries,
                output_path=base_report_path,
                tier=args.tier,
                filter_regex=custom_filter_regex,
                cwd=worktree_path,
            )
            if base_status != 0:
                return base_status

            print(
                f"==> Paired benchmark: running head commit {head_sha[:12]} ({scope_desc})",
                file=sys.stderr,
            )
            head_status, retries_left = _run_with_ceiling_retry(
                runner_script,
                retries_left=retries_left,
                output_path=output_path,
                tier=args.tier,
                filter_regex=custom_filter_regex,
                cwd=repo_root,
            )
            if head_status != 0:
                return head_status

            try:
                base_doc = checker._load_json(base_report_path, "base")
                head_doc = checker._load_json(output_path, "head")
                paired_baseline_doc = build_paired_baseline(
                    static_baseline_doc,
                    base_doc,
                    suites_filter=suites_filter,
                )
                evaluations = checker.evaluate_report(
                    paired_baseline_doc,
                    head_doc,
                    strict_new=args.strict_new,
                    suites_filter=suites_filter,
                    forbid_provisional=args.forbid_provisional,
                    forbid_provisional_suites=forbid_provisional_suites,
                )
            except (TypeError, ValueError) as exc:
                print(f"error: {exc}", file=sys.stderr)
                return 2

            retryable_failures = [ev for ev in evaluations if _is_retryable_failure(ev)]
            retried_metric_ids: list[str] = []

            if retryable_failures and retries_left == 1:
                failing_suites = sorted({ev.suite for ev in retryable_failures})
                filter_targets = [SUITE_TO_TEST_FILTER.get(suite, suite) for suite in failing_suites]
                retry_filter = "|".join(filter_targets)
                failing_ids = [ev.metric_id for ev in retryable_failures]
                print(
                    f"==> Retrying {len(failing_ids)} failing metric(s) once in pairs (base + head) "
                    f"across {len(failing_suites)} suite(s) ({retry_filter}) to filter runner jitter",
                    file=sys.stderr,
                )

                retry_base_output = tmp_root / "retry-base-report.json"
                retry_head_output = tmp_root / "retry-head-report.json"
                retry_base_run = _run_benchmarks_script(
                    base_runner,
                    output_path=retry_base_output,
                    tier=args.tier,
                    filter_regex=retry_filter,
                    cwd=worktree_path,
                )
                retry_head_run = _run_benchmarks_script(
                    runner_script,
                    output_path=retry_head_output,
                    tier=args.tier,
                    filter_regex=retry_filter,
                    cwd=repo_root,
                )
                if (
                    retry_base_run.returncode == 0
                    and retry_head_run.returncode == 0
                    and retry_base_output.is_file()
                    and retry_head_output.is_file()
                ):
                    retry_base_doc = checker._load_json(retry_base_output, "retry-base")
                    retry_head_doc = checker._load_json(retry_head_output, "retry-head")
                    retry_base_metrics = retry_base_doc.get("metrics", {})
                    retry_head_metrics = retry_head_doc.get("metrics", {})
                    paired_retry_ids = [
                        mid
                        for mid in failing_ids
                        if mid in retry_base_metrics and mid in retry_head_metrics
                    ]
                    _merge_retry_metrics(base_doc, retry_base_doc, paired_retry_ids)
                    retried_metric_ids = _merge_retry_metrics(
                        head_doc, retry_head_doc, paired_retry_ids
                    )
                    paired_baseline_doc = build_paired_baseline(
                        static_baseline_doc,
                        base_doc,
                        suites_filter=suites_filter,
                    )
                    evaluations = checker.evaluate_report(
                        paired_baseline_doc,
                        head_doc,
                        strict_new=args.strict_new,
                        suites_filter=suites_filter,
                        forbid_provisional=args.forbid_provisional,
                        forbid_provisional_suites=forbid_provisional_suites,
                    )

            paired_comparison: dict[str, object] = {
                "base_ref": base_ref,
                "base_sha": base_sha,
                "head_sha": head_sha,
                "base_metrics": base_doc.get("metrics", {}),
            }
            if args.suites is not None and suites_filter is not None:
                paired_comparison["suites_filter"] = sorted(suites_filter)
            head_doc["paired_comparison"] = paired_comparison
            if retried_metric_ids:
                head_doc["retried_metrics"] = sorted(retried_metric_ids)
            output_path.parent.mkdir(parents=True, exist_ok=True)
            output_path.write_text(
                json.dumps(head_doc, indent=2, sort_keys=True) + "\n",
                encoding="utf-8",
            )
        finally:
            subprocess.run(
                [
                    "git",
                    "-C",
                    str(repo_root),
                    "worktree",
                    "remove",
                    "--force",
                    str(worktree_path),
                ],
                capture_output=True,
                text=True,
                check=False,
            )

    print(checker.format_text_table(evaluations))

    if markdown_summary is not None:
        markdown = format_paired_markdown_table(
            evaluations,
            base_sha=base_sha,
            head_sha=head_sha,
            retried_metric_ids=retried_metric_ids,
            suites_filter=suites_filter if args.suites is not None else None,
        )
        markdown_summary.parent.mkdir(parents=True, exist_ok=True)
        with markdown_summary.open("a", encoding="utf-8") as handle:
            handle.write(markdown)

    failures = [ev for ev in evaluations if ev.status == "FAIL"]
    if failures:
        print(
            f"\nerror: {len(failures)} benchmark metric(s) failed paired base-vs-head verification"
            + (" (after bounded single paired retry)" if retried_metric_ids else ""),
            file=sys.stderr,
        )
        return 1

    retry_note = f" ({len(retried_metric_ids)} retried once in pairs)" if retried_metric_ids else ""
    print(f"\n==> Paired benchmark check passed ({len(evaluations)} metrics verified{retry_note})")
    return 0


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.max_retries < 0 or args.max_retries > 1:
        print("error: --max-retries must be bounded to 0 or 1", file=sys.stderr)
        return 2

    checker = _load_checker_module()

    if args.compare_base_ref is not None:
        return _run_paired_mode(args, checker)

    try:
        suites_filter = checker.resolve_suites_filter(args.tier, args.suites)
        custom_filter_regex = (
            _build_suites_filter_regex(suites_filter) if args.suites is not None else None
        )
    except (TypeError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    initial_status, retries_left = _run_with_ceiling_retry(
        args.runner_script,
        retries_left=args.max_retries,
        output_path=args.output,
        tier=args.tier,
        filter_regex=custom_filter_regex,
    )
    if initial_status != 0:
        return initial_status

    try:
        baseline_doc = checker._load_json(args.baseline, "baseline")
        current_doc = checker._load_json(args.output, "current")
        forbid_provisional_suites = checker.resolve_forbid_provisional_suites(
            args.forbid_provisional_suites
        )
        evaluations = checker.evaluate_report(
            baseline_doc,
            current_doc,
            strict_new=args.strict_new,
            suites_filter=suites_filter,
            forbid_provisional=args.forbid_provisional,
            forbid_provisional_suites=forbid_provisional_suites,
        )
    except (TypeError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    retryable_failures = [ev for ev in evaluations if _is_retryable_failure(ev)]
    retried_metric_ids: list[str] = []

    if retryable_failures and retries_left == 1:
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
                retried_metric_ids = _merge_retry_metrics(current_doc, retry_doc, failing_ids)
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
                    forbid_provisional=args.forbid_provisional,
                    forbid_provisional_suites=forbid_provisional_suites,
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
