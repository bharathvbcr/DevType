#!/usr/bin/env python3
"""Assemble docs/benchmarks/devtype-claims.json from Swift source and benchmark NDJSON."""

from __future__ import annotations

import argparse
import datetime
import json
import re
import subprocess
import sys
from pathlib import Path

SCHEMA_VERSION = 1
DEFAULT_MIN_MACOS = "14.0"
DEFAULT_AI_MIN_MACOS = "26.0"
REQUIRES_MODEL_REL = Path("Sources/ExpanderEngine/AI/AITransformKind.swift")
DEFAULT_OUTPUT_REL = Path("docs/benchmarks/devtype-claims.json")


def parse_requires_model(swift_source: str) -> tuple[list[str], list[str]]:
    """Extract (local_transforms, model_transforms) from AITransformKind.requiresModel."""
    match = re.search(
        r"public\s+var\s+requiresModel\s*:\s*Bool\s*\{(?P<body>.*?)^\s{4}\}",
        swift_source,
        flags=re.MULTILINE | re.DOTALL,
    )
    if not match:
        raise ValueError("Could not locate `public var requiresModel: Bool` in AITransformKind.swift")

    body = match.group("body")
    local_transforms: list[str] = []
    model_transforms: list[str] = []

    case_blocks = re.finditer(
        r"case\s+(?P<cases>[^:]+):\s*return\s+(?P<val>true|false)",
        body,
        flags=re.DOTALL,
    )
    for block in case_blocks:
        cases = re.findall(r"\.([A-Za-z_][A-Za-z0-9_]*)", block.group("cases"))
        if block.group("val") == "false":
            local_transforms.extend(cases)
        else:
            model_transforms.extend(cases)

    if not local_transforms and not model_transforms:
        raise ValueError("No transform cases parsed from `requiresModel` switch")

    overlap = set(local_transforms) & set(model_transforms)
    if overlap:
        raise ValueError(f"Transform(s) listed in both true and false branches: {sorted(overlap)}")

    return sorted(set(local_transforms)), sorted(set(model_transforms))


def git_output(repo_root: Path, *args: str) -> str:
    result = subprocess.run(
        ["git", *args],
        cwd=repo_root,
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        return ""
    return result.stdout.strip()


def resolve_tag_and_version(repo_root: Path, explicit_tag: str | None) -> tuple[str, str]:
    tag = explicit_tag
    if not tag:
        exact = git_output(repo_root, "describe", "--tags", "--exact-match", "--match", "v[0-9]*.[0-9]*.[0-9]*")
        if exact:
            tag = exact
        else:
            latest = git_output(repo_root, "tag", "--list", "v[0-9]*.[0-9]*.[0-9]*", "--sort=-v:refname")
            tag = latest.splitlines()[0].strip() if latest else "v0.0.0"

    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError(f"Release tag '{tag}' is not strict SemVer vMAJOR.MINOR.PATCH")
    return tag, tag[1:]


def load_ndjson_metrics(results_path: Path) -> dict[str, dict]:
    metrics: dict[str, dict] = {}
    for raw_line in results_path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        entry = json.loads(line)
        metric_id = entry.pop("id", None)
        if not isinstance(metric_id, str) or not metric_id:
            raise ValueError(f"Benchmark record missing valid 'id': {line}")
        # Drop null optional fields for compact deterministic JSON.
        metrics[metric_id] = {k: v for k, v in entry.items() if v is not None}
    return metrics


def build_claims_document(
    repo_root: Path,
    *,
    tag: str | None = None,
    commit: str | None = None,
    results_path: Path | None = None,
    existing_path: Path | None = None,
    recorded_date: str | None = None,
    generated_at: str | None = None,
) -> dict:
    swift_path = repo_root / REQUIRES_MODEL_REL
    if not swift_path.is_file():
        raise FileNotFoundError(f"Missing required source file: {swift_path}")

    local_transforms, model_transforms = parse_requires_model(swift_path.read_text(encoding="utf-8"))
    resolved_tag, resolved_version = resolve_tag_and_version(repo_root, tag)
    resolved_commit = commit or git_output(repo_root, "rev-parse", "HEAD") or ("0" * 40)

    metrics: dict[str, dict] = {}
    resolved_recorded_date = recorded_date
    if existing_path and existing_path.is_file():
        existing = json.loads(existing_path.read_text(encoding="utf-8"))
        existing_benchmarks = existing.get("benchmarks", {})
        if isinstance(existing_benchmarks.get("metrics"), dict):
            metrics.update(existing_benchmarks["metrics"])
        if not resolved_recorded_date and isinstance(existing_benchmarks.get("recordedDate"), str):
            resolved_recorded_date = existing_benchmarks["recordedDate"]

    if results_path and results_path.is_file():
        recorded = load_ndjson_metrics(results_path)
        if not recorded:
            raise ValueError(f"Benchmark results file is empty: {results_path}")
        metrics.update(recorded)
        if not recorded_date:
            resolved_recorded_date = datetime.date.today().isoformat()

    if not resolved_recorded_date:
        resolved_recorded_date = datetime.date.today().isoformat()

    now_iso = generated_at or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    return {
        "schemaVersion": SCHEMA_VERSION,
        "version": resolved_version,
        "tag": resolved_tag,
        "commit": resolved_commit,
        "generatedAt": now_iso,
        "minMacOS": DEFAULT_MIN_MACOS,
        "aiModelMinMacOS": DEFAULT_AI_MIN_MACOS,
        "capabilities": {
            "localTransforms": local_transforms,
            "modelTransforms": model_transforms,
            "totalTransforms": len(local_transforms) + len(model_transforms),
            "localTransformCount": len(local_transforms),
            "modelTransformCount": len(model_transforms),
            "requiresModelSource": str(REQUIRES_MODEL_REL),
        },
        "benchmarks": {
            "configuration": "release",
            "recordedDate": resolved_recorded_date,
            "source": "Tests/ExpanderEngineTests/AuditBenchmarkTests.swift",
            "metrics": dict(sorted(metrics.items())),
        },
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Emit docs/benchmarks/devtype-claims.json")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--results", type=Path, default=None, help="NDJSON benchmark results written by BenchmarkGate")
    parser.add_argument("--output", type=Path, default=None, help="Destination JSON path")
    parser.add_argument("--tag", default=None, help="Explicit SemVer release tag (vMAJOR.MINOR.PATCH)")
    parser.add_argument("--commit", default=None, help="Explicit git commit SHA")
    parser.add_argument("--recorded-date", default=None, help="YYYY-MM-DD benchmark date")
    parser.add_argument("--generated-at", default=None, help="ISO-8601 UTC timestamp")
    args = parser.parse_args(argv)

    repo_root = args.repo_root.resolve()
    output_path = args.output or (repo_root / DEFAULT_OUTPUT_REL)

    doc = build_claims_document(
        repo_root,
        tag=args.tag,
        commit=args.commit,
        results_path=args.results,
        existing_path=output_path,
        recorded_date=args.recorded_date,
        generated_at=args.generated_at,
    )
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
    print(f"wrote {output_path} ({doc['tag']}, {len(doc['benchmarks']['metrics'])} metrics)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
