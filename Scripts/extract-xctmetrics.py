#!/usr/bin/env python3
"""Extract XCTMemoryMetric and XCTCPUMetric results from xcresulttool JSON.

Consumes JSON produced by `xcrun xcresulttool get test-results metrics --path <bundle.xcresult>`,
produces a machine-readable JSON trend artifact, and optionally enforces
regression baselines defined in Tests/ResourceMetricsBaselines.json.
"""

from __future__ import annotations

import argparse
import json
import os
import statistics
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
) -> tuple[list[dict[str, Any]], list[dict[str, Any]], list[dict[str, Any]]]:
    """Attach baseline budgets and return `(annotated_metrics, regressions, missing_baselines)`."""
    baselines = (baselines_doc or {}).get("baselines", {})
    annotated: list[dict[str, Any]] = []
    regressions: list[dict[str, Any]] = []
    missing_baselines: list[dict[str, Any]] = []
    observed_keys: set[tuple[str, str]] = set()

    for metric in metrics:
        entry = dict(metric)
        observed_keys.add((entry["testIdentifier"], entry["metricIdentifier"]))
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

    if isinstance(baselines, dict):
        for test_id, metric_budgets in baselines.items():
            if not isinstance(metric_budgets, dict):
                continue
            for metric_id, budget in metric_budgets.items():
                if not isinstance(budget, dict) or "maxAverage" not in budget:
                    continue
                if (test_id, metric_id) not in observed_keys:
                    missing_baselines.append(
                        {
                            "testIdentifier": test_id,
                            "metricIdentifier": metric_id,
                            "baselineMaxAverage": float(budget["maxAverage"]),
                            "units": str(budget.get("units") or ""),
                        }
                    )

    return annotated, regressions, missing_baselines


def build_trend_artifact(
    metrics: list[dict[str, Any]],
    baselines_doc: dict[str, Any] | None,
    *,
    commit: str,
    ref: str,
    runner: str,
    enforce_baselines: bool,
) -> dict[str, Any]:
    annotated, regressions, missing_baselines = evaluate_baselines(metrics, baselines_doc)
    return {
        "schemaVersion": 1,
        "generatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "commit": commit,
        "ref": ref,
        "runner": runner,
        "enforceBaselines": enforce_baselines,
        "metricCount": len(annotated),
        "regressionCount": len(regressions),
        "missingBaselineCount": len(missing_baselines),
        "regressions": regressions,
        "missingBaselines": missing_baselines,
        "metrics": annotated,
    }


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Extract XCTMetric trend JSON from xcresulttool JSON output."
    )
    parser.add_argument(
        "--input-json",
        required=True,
        help="Path to xcresulttool JSON output, or '-' to read from stdin.",
    )
    parser.add_argument("--output", type=Path, required=True, help="Destination path for trend JSON.")
    parser.add_argument("--baselines", type=Path, default=None, help="Path to ResourceMetricsBaselines.json.")
    parser.add_argument("--enforce-baselines", action="store_true", help="Exit non-zero if any baseline regresses.")
    parser.add_argument("--commit", default=os.environ.get("GITHUB_SHA", "local"), help="Commit SHA.")
    parser.add_argument("--ref", default=os.environ.get("GITHUB_REF", "local"), help="Git ref.")
    parser.add_argument("--runner", default=os.environ.get("RUNNER_OS", "macOS"), help="Runner label.")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv if argv is not None else sys.argv[1:])

    baselines_doc = None
    if args.baselines is not None:
        if not args.baselines.is_file():
            print(f"error: baselines file not found: {args.baselines}", file=sys.stderr)
            return 2
        baselines_doc = json.loads(args.baselines.read_text(encoding="utf-8"))
    elif args.enforce_baselines:
        print("error: --enforce-baselines requires a readable --baselines file", file=sys.stderr)
        return 2

    if args.input_json == "-":
        raw_payload = json.loads(sys.stdin.read())
    else:
        raw_payload = json.loads(Path(args.input_json).read_text(encoding="utf-8"))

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
        f"({artifact['regressionCount']} baseline regression(s), "
        f"{artifact['missingBaselineCount']} missing baseline(s)) -> {args.output}"
    )
    if args.enforce_baselines and (
        artifact["regressionCount"] > 0 or artifact["missingBaselineCount"] > 0
    ):
        for regression in artifact["regressions"]:
            print(
                f"REGRESSION: {regression['testIdentifier']} "
                f"{regression['metricIdentifier']}: "
                f"{regression['average']} {regression['units']} > "
                f"{regression['baselineMaxAverage']} {regression['units']}",
                file=sys.stderr,
            )
        for missing in artifact["missingBaselines"]:
            print(
                f"MISSING BASELINE METRIC: {missing['testIdentifier']} "
                f"{missing['metricIdentifier']} "
                f"(budget <= {missing['baselineMaxAverage']} {missing['units']})",
                file=sys.stderr,
            )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
