#!/usr/bin/env python3
"""Extract XCTMemoryMetric and XCTCPUMetric results from an .xcresult bundle.

Produces a machine-readable JSON trend artifact and optionally enforces
regression baselines defined in Tests/ResourceMetricsBaselines.json.
"""

from __future__ import annotations

import argparse
import json
import os
import statistics
import subprocess
import sys
import time
from pathlib import Path
from typing import Any


def normalize_test_key(raw_identifier: str) -> str:
    """Normalize XCTest identifiers to `ClassName/testMethodName`."""
    cleaned = raw_identifier.strip().rstrip("()")
    parts = [part for part in cleaned.split("/") if part]
    if len(parts) >= 2:
        return f"{parts[-2]}/{parts[-1]}"
    return cleaned


def run_xcresulttool_metrics(xcresult_path: Path) -> Any:
    """Invoke `xcrun xcresulttool get test-results metrics` and parse JSON."""
    cmd = [
        "xcrun",
        "xcresulttool",
        "get",
        "test-results",
        "metrics",
        "--path",
        str(xcresult_path),
    ]
    completed = subprocess.run(cmd, check=True, capture_output=True, text=True)
    return json.loads(completed.stdout)


def extract_metrics_from_payload(payload: Any) -> list[dict[str, Any]]:
    """Extract normalized metric records from xcresulttool JSON output.

    Supports Xcode 16+ `xcresulttool get test-results metrics` list/object
    payloads where each test entry contains `testIdentifier` and `testRuns`
    with `metrics` entries.
    """
    records: list[dict[str, Any]] = []
    items = payload if isinstance(payload, list) else payload.get("testResults", [payload])

    for item in items:
        if not isinstance(item, dict):
            continue
        raw_test_id = str(item.get("testIdentifier") or item.get("testName") or "")
        test_key = normalize_test_key(raw_test_id) if raw_test_id else "unknown"
        test_runs = item.get("testRuns")
        if not isinstance(test_runs, list):
            test_runs = [item]

        for run in test_runs:
            if not isinstance(run, dict):
                continue
            metrics_list = run.get("metrics")
            if not isinstance(metrics_list, list):
                continue
            for metric in metrics_list:
                if not isinstance(metric, dict):
                    continue
                samples_raw = metric.get("measurements") or metric.get("samples") or []
                samples = [float(value) for value in samples_raw if isinstance(value, (int, float))]
                average = metric.get("average")
                if average is None:
                    average = statistics.fmean(samples) if samples else 0.0
                else:
                    average = float(average)

                rsd = metric.get("relativeStandardDeviation")
                if rsd is None and len(samples) >= 2 and average != 0.0:
                    rsd = (statistics.stdev(samples) / abs(average)) * 100.0
                elif rsd is not None:
                    rsd = float(rsd)
                else:
                    rsd = 0.0

                records.append(
                    {
                        "testIdentifier": test_key,
                        "metricIdentifier": str(metric.get("identifier") or metric.get("metricIdentifier") or "unknown"),
                        "displayName": str(metric.get("displayName") or metric.get("name") or "unknown"),
                        "units": str(metric.get("units") or ""),
                        "average": round(average, 6),
                        "relativeStandardDeviation": round(rsd, 4),
                        "samples": samples,
                    }
                )
    return records


def evaluate_baselines(
    metrics: list[dict[str, Any]],
    baselines_doc: dict[str, Any] | None,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Attach baseline budgets and return `(annotated_metrics, regressions)`."""
    baselines = (baselines_doc or {}).get("baselines", {})
    annotated: list[dict[str, Any]] = []
    regressions: list[dict[str, Any]] = []

    for metric in metrics:
        entry = dict(metric)
        test_baselines = baselines.get(entry["testIdentifier"], {})
        budget = test_baselines.get(entry["metricIdentifier"])
        if isinstance(budget, dict) and "maxAverage" in budget:
            max_avg = float(budget["maxAverage"])
            passed = float(entry["average"]) <= max_avg
            entry["baselineMaxAverage"] = max_avg
            entry["baselineStatus"] = "pass" if passed else "regression"
            if not passed:
                regressions.append(
                    {
                        "testIdentifier": entry["testIdentifier"],
                        "metricIdentifier": entry["metricIdentifier"],
                        "displayName": entry["displayName"],
                        "average": entry["average"],
                        "baselineMaxAverage": max_avg,
                        "units": entry["units"],
                    }
                )
        else:
            entry["baselineMaxAverage"] = None
            entry["baselineStatus"] = "unconfigured"
        annotated.append(entry)

    return annotated, regressions


def build_trend_artifact(
    metrics: list[dict[str, Any]],
    baselines_doc: dict[str, Any] | None,
    *,
    commit: str,
    ref: str,
    runner: str,
    enforce_baselines: bool,
) -> dict[str, Any]:
    annotated, regressions = evaluate_baselines(metrics, baselines_doc)
    return {
        "schemaVersion": 1,
        "generatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "commit": commit,
        "ref": ref,
        "runner": runner,
        "enforceBaselines": enforce_baselines,
        "metricCount": len(annotated),
        "regressionCount": len(regressions),
        "regressions": regressions,
        "metrics": annotated,
    }


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Extract XCTMetric trend JSON from an .xcresult bundle.")
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--xcresult", type=Path, help="Path to the .xcresult bundle.")
    source.add_argument("--input-json", type=Path, help="Pre-extracted xcresulttool JSON (for testing).")
    parser.add_argument("--output", type=Path, required=True, help="Destination path for trend JSON.")
    parser.add_argument("--baselines", type=Path, default=None, help="Path to ResourceMetricsBaselines.json.")
    parser.add_argument("--enforce-baselines", action="store_true", help="Exit non-zero if any baseline regresses.")
    parser.add_argument("--commit", default=os.environ.get("GITHUB_SHA", "local"), help="Commit SHA.")
    parser.add_argument("--ref", default=os.environ.get("GITHUB_REF", "local"), help="Git ref.")
    parser.add_argument("--runner", default=os.environ.get("RUNNER_OS", "macOS"), help="Runner label.")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])

    if args.input_json is not None:
        raw_payload = json.loads(args.input_json.read_text(encoding="utf-8"))
    else:
        raw_payload = run_xcresulttool_metrics(args.xcresult)

    baselines_doc = None
    if args.baselines is not None and args.baselines.is_file():
        baselines_doc = json.loads(args.baselines.read_text(encoding="utf-8"))

    metrics = extract_metrics_from_payload(raw_payload)
    artifact = build_trend_artifact(
        metrics,
        baselines_doc,
        commit=args.commit,
        ref=args.ref,
        runner=args.runner,
        enforce_baselines=args.enforce_baselines,
    )

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(json.dumps(artifact, indent=2) + "\n", encoding="utf-8")

    print(
        f"Extracted {artifact['metricCount']} XCTMetric series "
        f"({artifact['regressionCount']} baseline regression(s)) -> {args.output}"
    )
    if args.enforce_baselines and artifact["regressionCount"] > 0:
        for regression in artifact["regressions"]:
            print(
                f"REGRESSION: {regression['testIdentifier']} "
                f"{regression['metricIdentifier']}: "
                f"{regression['average']} {regression['units']} > "
                f"{regression['baselineMaxAverage']} {regression['units']}",
                file=sys.stderr,
            )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
