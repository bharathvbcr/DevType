#!/usr/bin/env python3
"""Calibrate DevType benchmark baselines from N clean pure-release benchmark samples.

Computes median `baseline_ms`, empirical per-metric `noise_floor_ms`, and structured
provenance metadata across all metrics, preserving `ceiling_ms` and custom
`max_regression_factor` overrides from an existing baseline file.
"""

from __future__ import annotations

import argparse
import datetime
import json
import pathlib
import statistics
import subprocess
import sys
import tempfile


def _round_ms(value: float) -> float:
    if value < 1.0:
        return round(value, 4)
    if value < 10.0:
        return round(value, 3)
    return round(value, 2)


def compute_empirical_noise_floor(values: list[float], median_ms: float) -> float:
    """Compute a tight empirical noise floor from sample spread.

    Uses max(3 * MAD, sample_range) bounded so sub-millisecond metrics still fail
    deterministically on 2x-3x slowdowns (and never inherit wide flat defaults).

    A metric read from a whole-millisecond clock moves in steps of 1 ms, so its floor is never
    less than one step: a tighter one fails on a reading its own calibration contained.
    """
    deviations = [abs(v - median_ms) for v in values]
    mad = statistics.median(deviations)
    sample_range = max(values) - min(values)
    raw_floor = max(3.0 * mad, sample_range)
    min_floor = 0.01 if median_ms < 0.1 else 0.02
    # Cap relative to median so sub-ms metrics stay tight (at most 1.5x above baseline).
    max_cap = max(median_ms * 1.5, 0.02)
    bounded = min(max(raw_floor, min_floor), max_cap)
    if all(value.is_integer() for value in values):
        bounded = max(bounded, 1.0)
    return _round_ms(bounded)


def calibrate_from_samples(
    samples: list[dict],
    *,
    existing_baseline: dict | None = None,
    environment: str,
    runner: str,
    git_sha: str,
    xcode_version: str = "unknown",
    macos_version: str = "unknown",
    workflow_run_url: str | None = None,
    measured_at: str | None = None,
    default_factor: float | None = None,
    default_noise_floor_ms: float | None = None,
) -> dict:
    if not samples:
        raise ValueError("at least one benchmark sample is required")

    for idx, sample in enumerate(samples):
        if sample.get("configuration") != "release":
            raise ValueError(
                f"sample[{idx}] has configuration={sample.get('configuration')!r}; expected 'release'"
            )
        if not isinstance(sample.get("metrics"), dict) or not sample["metrics"]:
            raise ValueError(f"sample[{idx}] missing non-empty 'metrics' object")

    metric_ids = sorted(samples[0]["metrics"].keys())
    for idx, sample in enumerate(samples[1:], start=1):
        sample_ids = sorted(sample["metrics"].keys())
        if sample_ids != metric_ids:
            missing = sorted(set(metric_ids) - set(sample_ids))
            extra = sorted(set(sample_ids) - set(metric_ids))
            raise ValueError(
                f"sample[{idx}] metric set mismatch (missing={missing}, extra={extra})"
            )

    existing_metrics = (
        existing_baseline.get("metrics", {})
        if isinstance(existing_baseline, dict)
        else {}
    )
    if existing_metrics:
        missing_expected = sorted(set(existing_metrics.keys()) - set(metric_ids))
        if missing_expected:
            raise ValueError(
                f"samples missing {len(missing_expected)} existing baseline metric(s): "
                f"{', '.join(missing_expected)}"
            )

    now_utc = (
        measured_at
        if measured_at is not None
        else datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    )
    updated_date = now_utc[:10]
    short_sha = git_sha[:12]

    resolved_factor = (
        default_factor
        if default_factor is not None
        else float(
            (existing_baseline or {}).get("default_max_regression_factor", 2.0)
        )
    )
    resolved_default_noise = (
        default_noise_floor_ms
        if default_noise_floor_ms is not None
        else float((existing_baseline or {}).get("default_noise_floor_ms", 0.5))
    )

    calibrated_metrics: dict[str, dict] = {}
    for metric_id in metric_ids:
        values = [float(sample["metrics"][metric_id]["measured_ms"]) for sample in samples]
        suite = str(samples[0]["metrics"][metric_id]["suite"])
        med = _round_ms(statistics.median(values))
        min_v = _round_ms(min(values))
        max_v = _round_ms(max(values))
        noise_floor = compute_empirical_noise_floor(values, med)

        prev = existing_metrics.get(metric_id, {}) if isinstance(existing_metrics, dict) else {}
        # A provisional row was never measured, so its ceiling is as much a guess as its baseline:
        # take the one the benchmark itself asserts. Measured rows keep theirs.
        ceiling_ms = None if prev.get("provisional") is True else prev.get("ceiling_ms")
        if ceiling_ms is None:
            ceiling_ms = samples[0]["metrics"][metric_id].get("ceiling_ms")
        if ceiling_ms is None:
            ceiling_ms = _round_ms(max(med * 5.0, 1.0))

        entry: dict[str, object] = {
            "suite": suite,
            "baseline_ms": med,
            "ceiling_ms": float(ceiling_ms),
            "noise_floor_ms": noise_floor,
            "provenance": (
                f"Measured {updated_date} on {runner} in pure release mode "
                f"(N={len(samples)} runs, median={med} ms, range={min_v}-{max_v} ms, "
                f"sha={short_sha})"
            ),
        }
        if isinstance(prev, dict) and "max_regression_factor" in prev:
            entry["max_regression_factor"] = float(prev["max_regression_factor"])
        calibrated_metrics[metric_id] = entry

    calibration_meta: dict[str, object] = {
        "method": "median_and_empirical_noise_floor",
        "pure_release": True,
        "sample_count": len(samples),
        "runner": runner,
        "git_sha": git_sha,
        "xcode_version": xcode_version,
        "macos_version": macos_version,
        "measured_at": now_utc,
    }
    if workflow_run_url:
        calibration_meta["workflow_run_url"] = workflow_run_url

    return {
        "schema_version": 1,
        "updated_at": updated_date,
        "environment": environment,
        "default_max_regression_factor": resolved_factor,
        "default_noise_floor_ms": resolved_default_noise,
        "calibration": calibration_meta,
        "metrics": calibrated_metrics,
    }


def _collect_runs(runner_script: pathlib.Path, runs: int) -> list[dict]:
    if runs < 1:
        raise ValueError("--runs must be >= 1")
    samples: list[dict] = []
    with tempfile.TemporaryDirectory(prefix="devtype-bench-calibrate-") as tmpdir:
        for idx in range(1, runs + 1):
            out_path = pathlib.Path(tmpdir) / f"sample-{idx}.json"
            print(f"==> Calibration sample {idx}/{runs}")
            result = subprocess.run(
                ["bash", str(runner_script), "--tier", "full", "--output", str(out_path)],
                check=False,
                text=True,
            )
            if result.returncode != 0:
                raise RuntimeError(
                    f"calibration sample {idx}/{runs} failed with exit code {result.returncode}"
                )
            samples.append(json.loads(out_path.read_text(encoding="utf-8")))
    return samples


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Calibrate benchmark baseline JSON from N clean pure-release samples."
    )
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument(
        "--samples",
        nargs="+",
        type=pathlib.Path,
        help="Paths to pre-collected benchmark report JSON files.",
    )
    source.add_argument(
        "--runs",
        type=int,
        help="Run Scripts/run-benchmarks.sh --tier full N times to collect samples.",
    )
    parser.add_argument(
        "--runner-script",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parent / "run-benchmarks.sh",
        help="Path to Scripts/run-benchmarks.sh (used with --runs).",
    )
    parser.add_argument(
        "--existing-baseline",
        type=pathlib.Path,
        default=None,
        help="Existing baseline JSON to preserve ceilings and custom regression factors.",
    )
    parser.add_argument(
        "--output",
        required=True,
        type=pathlib.Path,
        help="Destination path for calibrated baseline JSON.",
    )
    parser.add_argument(
        "--environment",
        default="GitHub-hosted xcode-27 ARM64 pure-release benchmark baseline",
        help="Environment description recorded in baseline JSON.",
    )
    parser.add_argument(
        "--runner",
        default="xcode-27",
        help="Runner identifier recorded in provenance.",
    )
    parser.add_argument(
        "--git-sha",
        default=None,
        help="Git commit SHA recorded in provenance (defaults to sample git_sha or HEAD).",
    )
    parser.add_argument("--xcode-version", default="unknown")
    parser.add_argument("--macos-version", default="unknown")
    parser.add_argument("--workflow-run-url", default=None)
    parser.add_argument("--default-max-regression-factor", type=float, default=None)
    parser.add_argument("--default-noise-floor-ms", type=float, default=None)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        if args.samples:
            samples = [
                json.loads(path.read_text(encoding="utf-8")) for path in args.samples
            ]
        else:
            samples = _collect_runs(args.runner_script, args.runs)

        existing = (
            json.loads(args.existing_baseline.read_text(encoding="utf-8"))
            if args.existing_baseline is not None and args.existing_baseline.is_file()
            else None
        )
        git_sha = args.git_sha or str(samples[0].get("git_sha") or "unknown")
        calibrated = calibrate_from_samples(
            samples,
            existing_baseline=existing,
            environment=args.environment,
            runner=args.runner,
            git_sha=git_sha,
            xcode_version=args.xcode_version,
            macos_version=args.macos_version,
            workflow_run_url=args.workflow_run_url,
            default_factor=args.default_max_regression_factor,
            default_noise_floor_ms=args.default_noise_floor_ms,
        )
    except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(
        json.dumps(calibrated, indent=2) + "\n",
        encoding="utf-8",
    )
    print(
        f"==> Calibrated {len(calibrated['metrics'])} metrics from {len(samples)} sample(s) "
        f"-> {args.output}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
