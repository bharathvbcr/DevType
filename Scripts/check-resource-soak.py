#!/usr/bin/env python3
"""Validate a release-mode resource soak report against docs/benchmarks/resource-baseline.json.

Exits:
  0  all active soak checks passed
  1  one or more resource ceilings, leak-slope limits, whisper-server RSS/eviction checks,
     or privacy invariants failed
  2  invalid CLI usage, unreadable file, or malformed JSON schema
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys
from dataclasses import dataclass

FORBIDDEN_PATH_RE = re.compile(r"(/Users/|/Volumes/|/private/var/|/home/|~/)")


@dataclass(frozen=True)
class CheckResult:
    check_id: str
    measured: str
    limit: str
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
    return data


def _require_dict(parent: dict, key: str, label: str) -> dict:
    value = parent.get(key)
    if not isinstance(value, dict):
        raise TypeError(f"{label} missing object '{key}'")
    return value


def _require_number(parent: dict, key: str, label: str) -> float:
    value = parent.get(key)
    if not isinstance(value, (int, float)) or isinstance(value, bool):
        raise TypeError(f"{label} field '{key}' must be numeric")
    return float(value)


def _format_mib(num_bytes: float) -> str:
    return f"{num_bytes / 1_048_576.0:.2f} MiB"


def _format_kib_per_min(bytes_per_min: float) -> str:
    return f"{bytes_per_min / 1_024.0:.1f} KiB/min"


def _check_privacy(report: dict) -> CheckResult:
    serialized = json.dumps(report, sort_keys=True)
    match = FORBIDDEN_PATH_RE.search(serialized)
    if match:
        return CheckResult(
            check_id="privacy.no_filesystem_paths",
            measured="path-detected",
            limit="none",
            status="FAIL",
            reason=f"report contains disallowed path prefix '{match.group(1)}'",
        )
    return CheckResult(
        check_id="privacy.no_filesystem_paths",
        measured="clean",
        limit="none",
        status="PASS",
        reason="numeric metrics and finite state labels only",
    )


def evaluate_soak_report(
    baseline: dict,
    report: dict,
    *,
    require_whisper: bool = False,
) -> list[CheckResult]:
    results: list[CheckResult] = [_check_privacy(report)]

    base_idle = _require_dict(baseline, "idle", "baseline")
    base_burst = _require_dict(baseline, "expansion_burst", "baseline")
    base_whisper = _require_dict(baseline, "whisper_server", "baseline")

    rep_idle = _require_dict(report, "idle", "report")
    rep_burst = _require_dict(report, "expansion_burst", "report")
    rep_whisper = _require_dict(report, "whisper_server", "report")

    # 1. Idle steady-state CPU %
    idle_cpu = _require_number(rep_idle, "steady_state_cpu_percent", "report.idle")
    max_idle_cpu = _require_number(base_idle, "max_steady_state_cpu_percent", "baseline.idle")
    results.append(
        CheckResult(
            check_id="idle.steady_state_cpu_percent",
            measured=f"{idle_cpu:.2f}%",
            limit=f"<= {max_idle_cpu:.2f}%",
            status="PASS" if idle_cpu <= max_idle_cpu else "FAIL",
            reason="within ceiling"
            if idle_cpu <= max_idle_cpu
            else f"exceeds ceiling ({idle_cpu:.2f}% > {max_idle_cpu:.2f}%)",
        )
    )

    # 2. Idle peak phys_footprint
    idle_peak = _require_number(rep_idle, "peak_phys_footprint_bytes", "report.idle")
    max_idle_peak = _require_number(base_idle, "max_peak_phys_footprint_bytes", "baseline.idle")
    results.append(
        CheckResult(
            check_id="idle.peak_phys_footprint",
            measured=_format_mib(idle_peak),
            limit=f"<= {_format_mib(max_idle_peak)}",
            status="PASS" if idle_peak <= max_idle_peak else "FAIL",
            reason="within ceiling"
            if idle_peak <= max_idle_peak
            else f"exceeds ceiling ({_format_mib(idle_peak)} > {_format_mib(max_idle_peak)})",
        )
    )

    # 3. Idle linear memory growth slope (bytes/min)
    slope = _require_number(rep_idle, "memory_growth_slope_bytes_per_min", "report.idle")
    max_slope = _require_number(base_idle, "max_memory_growth_slope_bytes_per_min", "baseline.idle")
    results.append(
        CheckResult(
            check_id="idle.memory_growth_slope",
            measured=_format_kib_per_min(slope),
            limit=f"<= {_format_kib_per_min(max_slope)}",
            status="PASS" if slope <= max_slope else "FAIL",
            reason="no sustained leak slope"
            if slope <= max_slope
            else f"leak slope exceeds limit ({_format_kib_per_min(slope)} > {_format_kib_per_min(max_slope)})",
        )
    )

    # 4. Expansion burst match ratio, peak footprint, and post-burst retained delta
    burst_iterations = _require_number(rep_burst, "iterations", "report.expansion_burst")
    burst_matched = _require_number(rep_burst, "matched_count", "report.expansion_burst")
    min_ratio = _require_number(base_burst, "min_matched_ratio", "baseline.expansion_burst")
    ratio = (burst_matched / burst_iterations) if burst_iterations > 0 else 0.0
    results.append(
        CheckResult(
            check_id="expansion_burst.matched_ratio",
            measured=f"{ratio * 100.0:.2f}%",
            limit=f">= {min_ratio * 100.0:.2f}%",
            status="PASS" if ratio >= min_ratio else "FAIL",
            reason="expansions matched"
            if ratio >= min_ratio
            else f"matched ratio below minimum ({ratio:.4f} < {min_ratio:.4f})",
        )
    )

    burst_peak = _require_number(rep_burst, "peak_phys_footprint_bytes", "report.expansion_burst")
    max_burst_peak = _require_number(
        base_burst, "max_peak_phys_footprint_bytes", "baseline.expansion_burst"
    )
    results.append(
        CheckResult(
            check_id="expansion_burst.peak_phys_footprint",
            measured=_format_mib(burst_peak),
            limit=f"<= {_format_mib(max_burst_peak)}",
            status="PASS" if burst_peak <= max_burst_peak else "FAIL",
            reason="within ceiling"
            if burst_peak <= max_burst_peak
            else f"exceeds ceiling ({_format_mib(burst_peak)} > {_format_mib(max_burst_peak)})",
        )
    )

    burst_delta = _require_number(
        rep_burst, "post_burst_retained_delta_bytes", "report.expansion_burst"
    )
    max_burst_delta = _require_number(
        base_burst, "max_post_burst_retained_delta_bytes", "baseline.expansion_burst"
    )
    results.append(
        CheckResult(
            check_id="expansion_burst.post_burst_retained_delta",
            measured=_format_mib(burst_delta),
            limit=f"<= {_format_mib(max_burst_delta)}",
            status="PASS" if burst_delta <= max_burst_delta else "FAIL",
            reason="memory returned after burst"
            if burst_delta <= max_burst_delta
            else f"retained delta exceeds limit ({_format_mib(burst_delta)} > {_format_mib(max_burst_delta)})",
        )
    )

    # 5. Whisper-server stage
    whisper_status = str(rep_whisper.get("status", ""))
    model_id = str(rep_whisper.get("model_id", ""))
    if whisper_status == "skipped":
        skip_reason = str(rep_whisper.get("skip_reason") or "unspecified")
        results.append(
            CheckResult(
                check_id="whisper_server.stage",
                measured=f"skipped ({skip_reason})",
                limit="required" if require_whisper else "optional",
                status="FAIL" if require_whisper else "SKIP",
                reason="whisper-server stage required by --require-whisper"
                if require_whisper
                else f"skipped cleanly ({skip_reason})",
            )
        )
    elif whisper_status == "failed":
        failure_reason = str(rep_whisper.get("failure_reason") or "unknown")
        results.append(
            CheckResult(
                check_id="whisper_server.stage",
                measured=f"failed ({failure_reason})",
                limit="measured",
                status="FAIL",
                reason=f"whisper-server stage failed ({failure_reason})",
            )
        )
    elif whisper_status == "measured":
        models = _require_dict(base_whisper, "models", "baseline.whisper_server")
        if model_id not in models or not isinstance(models[model_id], dict):
            raise ValueError(f"whisper_server model '{model_id}' is not present in baseline")
        model_limits = models[model_id]

        cold_start_s = _require_number(rep_whisper, "cold_start_seconds", "report.whisper_server")
        max_cold_start_s = _require_number(
            model_limits, "max_cold_start_seconds", f"baseline.whisper_server.models.{model_id}"
        )
        results.append(
            CheckResult(
                check_id=f"whisper_server.{model_id}.cold_start_seconds",
                measured=f"{cold_start_s:.2f}s",
                limit=f"<= {max_cold_start_s:.2f}s",
                status="PASS" if cold_start_s <= max_cold_start_s else "FAIL",
                reason="within ceiling"
                if cold_start_s <= max_cold_start_s
                else f"exceeds ceiling ({cold_start_s:.2f}s > {max_cold_start_s:.2f}s)",
            )
        )

        cold_rss = _require_number(
            rep_whisper, "cold_start_child_rss_bytes", "report.whisper_server"
        )
        max_cold_rss = _require_number(
            model_limits, "max_cold_start_rss_bytes", f"baseline.whisper_server.models.{model_id}"
        )
        results.append(
            CheckResult(
                check_id=f"whisper_server.{model_id}.cold_start_rss",
                measured=_format_mib(cold_rss),
                limit=f"<= {_format_mib(max_cold_rss)}",
                status="PASS" if cold_rss <= max_cold_rss else "FAIL",
                reason="within ceiling"
                if cold_rss <= max_cold_rss
                else f"exceeds ceiling ({_format_mib(cold_rss)} > {_format_mib(max_cold_rss)})",
            )
        )

        idle_rss = _require_number(rep_whisper, "idle_peak_child_rss_bytes", "report.whisper_server")
        max_idle_rss = _require_number(
            model_limits, "max_idle_rss_bytes", f"baseline.whisper_server.models.{model_id}"
        )
        results.append(
            CheckResult(
                check_id=f"whisper_server.{model_id}.idle_peak_rss",
                measured=_format_mib(idle_rss),
                limit=f"<= {_format_mib(max_idle_rss)}",
                status="PASS" if idle_rss <= max_idle_rss else "FAIL",
                reason="within ceiling"
                if idle_rss <= max_idle_rss
                else f"exceeds ceiling ({_format_mib(idle_rss)} > {_format_mib(max_idle_rss)})",
            )
        )

        require_eviction = bool(base_whisper.get("require_eviction_reclaimed", True))
        eviction_reclaimed = bool(rep_whisper.get("eviction_reclaimed", False))
        post_active = bool(rep_whisper.get("post_eviction_child_active", True))
        eviction_ok = (not require_eviction) or (eviction_reclaimed and not post_active)
        results.append(
            CheckResult(
                check_id=f"whisper_server.{model_id}.eviction_reclaimed",
                measured="reclaimed" if (eviction_reclaimed and not post_active) else "retained",
                limit="reclaimed" if require_eviction else "optional",
                status="PASS" if eviction_ok else "FAIL",
                reason="ResourceGovernor evicted idle child and reclaimed RSS"
                if eviction_ok
                else "ResourceGovernor failed to evict whisper-server child or reclaim RSS",
            )
        )
    else:
        raise ValueError(f"unsupported whisper_server.status '{whisper_status}'")

    return results


def format_text_table(results: list[CheckResult]) -> str:
    lines = [
        f"{'Check':<46} {'Measured':>18} {'Limit':>18}  Status",
        "-" * 98,
    ]
    for item in results:
        detail = f"{item.status} ({item.reason})" if item.status != "PASS" else item.status
        lines.append(f"{item.check_id:<46} {item.measured:>18} {item.limit:>18}  {detail}")
    return "\n".join(lines)


def format_markdown_table(results: list[CheckResult]) -> str:
    failures = [item for item in results if item.status == "FAIL"]
    lines = [
        "## Resource Soak Baseline Verification",
        "",
        f"- Checks evaluated: **{len(results)}**",
        f"- Failures: **{len(failures)}**",
        "",
        "| Check | Measured | Limit | Status |",
        "| --- | ---: | ---: | --- |",
    ]
    for item in results:
        status_str = f"**{item.status}** ({item.reason})" if item.status == "FAIL" else item.status
        lines.append(f"| `{item.check_id}` | {item.measured} | {item.limit} | {status_str} |")
    lines.append("")
    return "\n".join(lines)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Validate a release-mode resource soak JSON report against committed baselines."
    )
    parser.add_argument(
        "--baseline",
        required=True,
        type=pathlib.Path,
        help="Path to docs/benchmarks/resource-baseline.json.",
    )
    parser.add_argument(
        "--report",
        required=True,
        type=pathlib.Path,
        help="Path to resource soak report JSON produced by Scripts/run-resource-soak.sh.",
    )
    parser.add_argument(
        "--require-whisper",
        action="store_true",
        help="Fail if the live whisper-server profiling stage was skipped.",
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
    try:
        baseline = _load_json(args.baseline, "baseline")
        report = _load_json(args.report, "report")
        results = evaluate_soak_report(
            baseline,
            report,
            require_whisper=args.require_whisper,
        )
    except (TypeError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    print(format_text_table(results))

    if args.markdown_summary is not None:
        markdown = format_markdown_table(results)
        args.markdown_summary.parent.mkdir(parents=True, exist_ok=True)
        with args.markdown_summary.open("a", encoding="utf-8") as handle:
            handle.write(markdown)

    failures = [item for item in results if item.status == "FAIL"]
    if failures:
        print(
            f"\nerror: {len(failures)} resource soak check(s) failed baseline verification",
            file=sys.stderr,
        )
        return 1

    print(f"\n==> Resource soak baseline check passed ({len(results)} checks verified)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
