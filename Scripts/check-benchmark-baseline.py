#!/usr/bin/env python3
"""Compare release benchmark JSON timings against a committed baseline.

Fails non-zero if any baseline metric is missing from the current run, exceeds its
absolute ceiling, or regresses beyond its allowed factor (respecting a configurable
noise floor for sub-millisecond measurements).

A baseline row marked `"provisional": true` has no recorded measurement behind its
`baseline_ms` yet: it still fails when missing or over its absolute ceiling, but a
regression against the unmeasured baseline is reported as ADVISORY and does not fail.
Calibration (Scripts/calibrate-benchmark-baseline.py) writes measured rows without it.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import sys
from dataclasses import dataclass

PR_TIER_SUITES: frozenset[str] = frozenset(
    {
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
)
MARKDOWN_TIER_SUITES: frozenset[str] = frozenset({"MarkdownCompilerBenchmarkTests"})


@dataclass(frozen=True)
class MetricEvaluation:
    metric_id: str
    suite: str
    baseline_ms: float | None
    measured_ms: float | None
    ceiling_ms: float | None
    allowed_ms: float | None
    ratio: float | None
    status: str
    reason: str


def _load_json(path: pathlib.Path, label: str) -> dict:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except OSError as exc:
        raise ValueError(f"failed to read {label} file {path}: {exc}") from exc
    except json.JSONDecodeError as exc:
        raise ValueError(f"invalid JSON in {label} file {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise TypeError(f"{label} file {path} must be a JSON object")
    metrics = data.get("metrics")
    if not isinstance(metrics, dict):
        raise TypeError(f"{label} file {path} missing 'metrics' object")
    return data


def _as_float(value: object, field: str, metric_id: str) -> float:
    if not isinstance(value, (int, float)) or isinstance(value, bool):
        raise TypeError(f"metric '{metric_id}' field '{field}' must be numeric")
    return float(value)


def _compute_allowed_ms(
    *,
    baseline_ms: float,
    factor: float,
    noise_floor: float,
    has_explicit_noise_floor: bool,
    max_relative_noise_ratio: float,
    ceiling_ms: float | None,
) -> float:
    if has_explicit_noise_floor:
        effective_noise_floor = noise_floor
    else:
        # Cap flat global defaults proportionally so sub-millisecond hot paths cannot
        # regress by 7x-101x under a coarse global default noise floor.
        effective_noise_floor = min(noise_floor, baseline_ms * max_relative_noise_ratio)
    allowed_ms = max(baseline_ms * factor, baseline_ms + effective_noise_floor)
    if ceiling_ms is not None:
        allowed_ms = min(allowed_ms, ceiling_ms)
    return allowed_ms


def _live_surface(metric_id: str) -> str | None:
    """The `<surface>` of a `live.<surface>.…` metric, or None for every other metric."""
    parts = metric_id.split(".")
    return parts[1] if len(parts) > 2 and parts[0] == "live" else None


def evaluate_report(
    baseline_doc: dict,
    current_doc: dict,
    *,
    factor_override: float | None = None,
    noise_floor_override: float | None = None,
    strict_new: bool = False,
    suites_filter: set[str] | frozenset[str] | None = None,
    surfaces_filter: set[str] | frozenset[str] | None = None,
    forbid_provisional: bool = False,
    forbid_provisional_suites: set[str] | frozenset[str] | None = None,
) -> list[MetricEvaluation]:
    default_factor = (
        factor_override
        if factor_override is not None
        else float(baseline_doc.get("default_max_regression_factor", 2.0))
    )
    default_noise_floor = (
        noise_floor_override
        if noise_floor_override is not None
        else float(baseline_doc.get("default_noise_floor_ms", 1.0))
    )
    default_max_noise_ratio = float(
        baseline_doc.get("default_max_noise_ratio", max(default_factor - 1.0, 1.0))
    )
    if default_factor <= 0:
        raise ValueError("max regression factor must be positive")
    if default_noise_floor < 0:
        raise ValueError("noise floor must be non-negative")
    if default_max_noise_ratio < 0:
        raise ValueError("default_max_noise_ratio must be non-negative")

    all_baseline_metrics: dict = baseline_doc["metrics"]
    if suites_filter is not None:
        baseline_metrics = {
            metric_id: entry
            for metric_id, entry in all_baseline_metrics.items()
            if isinstance(entry, dict) and str(entry.get("suite", "unknown")) in suites_filter
        }
    else:
        baseline_metrics = all_baseline_metrics
    if surfaces_filter is not None:
        baseline_metrics = {
            metric_id: entry
            for metric_id, entry in baseline_metrics.items()
            if _live_surface(metric_id) in surfaces_filter
        }
        absent = surfaces_filter - {_live_surface(metric_id) for metric_id in baseline_metrics}
        if absent:
            raise ValueError(f"no baseline rows for surface(s): {', '.join(sorted(absent))}")
    current_metrics: dict = current_doc["metrics"]

    evaluations: list[MetricEvaluation] = []

    for metric_id in sorted(baseline_metrics):
        base_entry = baseline_metrics[metric_id]
        if not isinstance(base_entry, dict):
            raise TypeError(f"baseline metric '{metric_id}' must be a JSON object")
        suite = str(base_entry.get("suite", "unknown"))
        baseline_ms = _as_float(base_entry.get("baseline_ms"), "baseline_ms", metric_id)
        ceiling_raw = base_entry.get("ceiling_ms")
        ceiling_ms = (
            _as_float(ceiling_raw, "ceiling_ms", metric_id)
            if ceiling_raw is not None
            else None
        )
        factor = (
            factor_override
            if factor_override is not None
            else _as_float(
                base_entry.get("max_regression_factor", default_factor),
                "max_regression_factor",
                metric_id,
            )
        )
        has_explicit_noise_floor = (
            noise_floor_override is not None or "noise_floor_ms" in base_entry
        )
        noise_floor = (
            noise_floor_override
            if noise_floor_override is not None
            else _as_float(
                base_entry.get("noise_floor_ms", default_noise_floor),
                "noise_floor_ms",
                metric_id,
            )
        )
        metric_max_noise_ratio = max(factor - 1.0, default_max_noise_ratio)
        provisional = base_entry.get("provisional") is True

        if metric_id not in current_metrics:
            evaluations.append(
                MetricEvaluation(
                    metric_id=metric_id,
                    suite=suite,
                    baseline_ms=baseline_ms,
                    measured_ms=None,
                    ceiling_ms=ceiling_ms,
                    allowed_ms=_compute_allowed_ms(
                        baseline_ms=baseline_ms,
                        factor=factor,
                        noise_floor=noise_floor,
                        has_explicit_noise_floor=has_explicit_noise_floor,
                        max_relative_noise_ratio=metric_max_noise_ratio,
                        ceiling_ms=ceiling_ms,
                    ),
                    ratio=None,
                    status="FAIL",
                    reason="missing from current report",
                )
            )
            continue

        cur_entry = current_metrics[metric_id]
        if not isinstance(cur_entry, dict):
            raise TypeError(f"current metric '{metric_id}' must be a JSON object")
        measured_ms = _as_float(cur_entry.get("measured_ms"), "measured_ms", metric_id)
        cur_ceiling_raw = cur_entry.get("ceiling_ms")
        if cur_ceiling_raw is not None:
            cur_ceiling = _as_float(cur_ceiling_raw, "ceiling_ms", metric_id)
            ceiling_ms = cur_ceiling if ceiling_ms is None else min(ceiling_ms, cur_ceiling)

        allowed_ms = _compute_allowed_ms(
            baseline_ms=baseline_ms,
            factor=factor,
            noise_floor=noise_floor,
            has_explicit_noise_floor=has_explicit_noise_floor,
            max_relative_noise_ratio=metric_max_noise_ratio,
            ceiling_ms=ceiling_ms,
        )
        ratio = measured_ms / baseline_ms if baseline_ms > 0 else None

        provisional_forbidden = provisional and (
            forbid_provisional
            or (forbid_provisional_suites is not None and suite in forbid_provisional_suites)
        )

        if provisional_forbidden:
            status = "FAIL"
            reason = (
                "provisional baseline forbidden (--forbid-provisional)"
                if forbid_provisional
                else f"provisional baseline forbidden for suite '{suite}'"
            )
        elif ceiling_ms is not None and measured_ms > ceiling_ms:
            status = "FAIL"
            reason = f"exceeds ceiling ({measured_ms:.2f} ms > {ceiling_ms:.2f} ms)"
        elif measured_ms > allowed_ms:
            ratio_text = f"{ratio:.2f}x" if ratio is not None else "n/a"
            status = "ADVISORY" if provisional else "FAIL"
            reason = (
                f"regressed {ratio_text} vs baseline "
                f"({measured_ms:.2f} ms > allowed {allowed_ms:.2f} ms)"
            )
            if provisional:
                reason += "; provisional baseline, not yet measured"
        else:
            status = "PASS"
            reason = "within baseline"

        evaluations.append(
            MetricEvaluation(
                metric_id=metric_id,
                suite=suite,
                baseline_ms=baseline_ms,
                measured_ms=measured_ms,
                ceiling_ms=ceiling_ms,
                allowed_ms=allowed_ms,
                ratio=ratio,
                status=status,
                reason=reason,
            )
        )

    for metric_id in sorted(set(current_metrics) - set(baseline_metrics)):
        cur_entry = current_metrics[metric_id]
        if not isinstance(cur_entry, dict):
            raise TypeError(f"current metric '{metric_id}' must be a JSON object")
        suite = str(cur_entry.get("suite", "unknown"))
        measured_ms = _as_float(cur_entry.get("measured_ms"), "measured_ms", metric_id)
        ceiling_raw = cur_entry.get("ceiling_ms")
        ceiling_ms = (
            _as_float(ceiling_raw, "ceiling_ms", metric_id)
            if ceiling_raw is not None
            else None
        )
        if ceiling_ms is not None and measured_ms > ceiling_ms:
            status = "FAIL"
            reason = f"new metric exceeds ceiling ({measured_ms:.2f} ms > {ceiling_ms:.2f} ms)"
        elif strict_new:
            status = "FAIL"
            reason = "unbaselined metric (--strict-new)"
        else:
            status = "NEW"
            reason = "not yet in baseline"

        evaluations.append(
            MetricEvaluation(
                metric_id=metric_id,
                suite=suite,
                baseline_ms=None,
                measured_ms=measured_ms,
                ceiling_ms=ceiling_ms,
                allowed_ms=ceiling_ms,
                ratio=None,
                status=status,
                reason=reason,
            )
        )

    return evaluations


def format_markdown_table(evaluations: list[MetricEvaluation]) -> str:
    failures = [item for item in evaluations if item.status == "FAIL"]
    lines = [
        "## Release Benchmark Baseline Comparison",
        "",
        f"- Metrics evaluated: **{len(evaluations)}**",
        f"- Failures: **{len(failures)}**",
        "",
        "| Metric | Suite | Baseline (ms) | Current (ms) | Allowed (ms) | Ratio | Status |",
        "| --- | --- | ---: | ---: | ---: | ---: | --- |",
    ]
    for item in evaluations:
        base_str = f"{item.baseline_ms:.2f}" if item.baseline_ms is not None else "—"
        cur_str = f"{item.measured_ms:.2f}" if item.measured_ms is not None else "missing"
        allow_str = f"{item.allowed_ms:.2f}" if item.allowed_ms is not None else "—"
        ratio_str = f"{item.ratio:.2f}x" if item.ratio is not None else "—"
        status_str = (
            f"**{item.status}** ({item.reason})" if item.status in ("FAIL", "ADVISORY") else item.status
        )
        lines.append(
            f"| `{item.metric_id}` | `{item.suite}` | {base_str} | {cur_str} | {allow_str} | {ratio_str} | {status_str} |"
        )
    lines.append("")
    return "\n".join(lines)


def format_text_table(evaluations: list[MetricEvaluation]) -> str:
    lines = [
        f"{'Metric':<44} {'Base':>8} {'Curr':>8} {'Allow':>8} {'Ratio':>7}  Status",
        "-" * 92,
    ]
    for item in evaluations:
        base_str = f"{item.baseline_ms:8.2f}" if item.baseline_ms is not None else f"{'-':>8}"
        cur_str = f"{item.measured_ms:8.2f}" if item.measured_ms is not None else f"{'MISSING':>8}"
        allow_str = f"{item.allowed_ms:8.2f}" if item.allowed_ms is not None else f"{'-':>8}"
        ratio_str = f"{item.ratio:6.2f}x" if item.ratio is not None else f"{'-':>7}"
        detail = f"{item.status} ({item.reason})" if item.status != "PASS" else item.status
        lines.append(f"{item.metric_id:<44} {base_str} {cur_str} {allow_str} {ratio_str}  {detail}")
    return "\n".join(lines)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Compare release benchmark JSON report against committed baseline."
    )
    parser.add_argument(
        "--baseline",
        required=True,
        type=pathlib.Path,
        help="Path to committed baseline JSON (e.g. docs/benchmarks/release-baseline.json).",
    )
    parser.add_argument(
        "--current",
        required=True,
        type=pathlib.Path,
        help="Path to current benchmark report JSON from Scripts/run-benchmarks.sh.",
    )
    parser.add_argument(
        "--max-regression-factor",
        type=float,
        default=None,
        help="Override default max regression multiplier from baseline file.",
    )
    parser.add_argument(
        "--noise-floor-ms",
        type=float,
        default=None,
        help="Override default sub-millisecond noise floor (ms) from baseline file.",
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
        "--tier",
        choices=("pr", "markdown", "full"),
        default="full",
        help="Benchmark tier to enforce against the baseline (default: full).",
    )
    parser.add_argument(
        "--suites",
        default=None,
        help="Optional comma-separated list of suites to evaluate from the baseline.",
    )
    parser.add_argument(
        "--surfaces",
        default=None,
        help=(
            "Optional comma-separated list of live surfaces the current run covered. "
            "Baseline rows for any other surface are not required."
        ),
    )
    parser.add_argument(
        "--markdown-summary",
        type=pathlib.Path,
        default=None,
        help="Optional path (e.g. $GITHUB_STEP_SUMMARY) to append a Markdown summary table.",
    )
    return parser.parse_args(argv)


def resolve_suites_filter(tier: str, suites_csv: str | None) -> frozenset[str] | None:
    if suites_csv is not None:
        parsed = {part.strip() for part in suites_csv.split(",") if part.strip()}
        if not parsed:
            raise ValueError("--suites must contain at least one suite name")
        return frozenset(parsed)
    if tier == "pr":
        return PR_TIER_SUITES
    if tier == "markdown":
        return MARKDOWN_TIER_SUITES
    return None


def resolve_surfaces_filter(surfaces_csv: str | None) -> frozenset[str] | None:
    if surfaces_csv is None:
        return None
    parsed = {part.strip() for part in surfaces_csv.split(",") if part.strip()}
    if not parsed:
        raise ValueError("--surfaces must contain at least one surface")
    return frozenset(parsed)


def resolve_forbid_provisional_suites(suites_csv: str | None) -> frozenset[str] | None:
    if suites_csv is None:
        return None
    parsed = {part.strip() for part in suites_csv.split(",") if part.strip()}
    if not parsed:
        raise ValueError("--forbid-provisional-suites must contain at least one suite name")
    return frozenset(parsed)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        baseline_doc = _load_json(args.baseline, "baseline")
        current_doc = _load_json(args.current, "current")
        suites_filter = resolve_suites_filter(args.tier, args.suites)
        forbid_provisional_suites = resolve_forbid_provisional_suites(
            args.forbid_provisional_suites
        )
        evaluations = evaluate_report(
            baseline_doc,
            current_doc,
            factor_override=args.max_regression_factor,
            noise_floor_override=args.noise_floor_ms,
            strict_new=args.strict_new,
            suites_filter=suites_filter,
            surfaces_filter=resolve_surfaces_filter(args.surfaces),
            forbid_provisional=args.forbid_provisional,
            forbid_provisional_suites=forbid_provisional_suites,
        )
    except (TypeError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    print(format_text_table(evaluations))

    if args.markdown_summary is not None:
        markdown = format_markdown_table(evaluations)
        args.markdown_summary.parent.mkdir(parents=True, exist_ok=True)
        with args.markdown_summary.open("a", encoding="utf-8") as handle:
            handle.write(markdown)

    failures = [item for item in evaluations if item.status == "FAIL"]
    if failures:
        print(
            f"\nerror: {len(failures)} benchmark metric(s) failed baseline verification",
            file=sys.stderr,
        )
        return 1

    print(f"\n==> Baseline check passed ({len(evaluations)} metrics verified)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
