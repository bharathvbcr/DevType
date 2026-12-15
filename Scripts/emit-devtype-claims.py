#!/usr/bin/env python3
"""Assemble docs/benchmarks/devtype-claims.json from Swift source and the run-benchmarks.sh report."""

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
CAPABILITIES_REL = Path("docs/capabilities.json")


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


def load_manifest(repo_root: Path) -> dict | None:
    """Load docs/capabilities.json when present."""
    path = repo_root / CAPABILITIES_REL
    if not path.is_file():
        return None
    manifest = json.loads(path.read_text(encoding="utf-8"))
    return manifest if isinstance(manifest, dict) else None


def manifest_version(repo_root: Path) -> str | None:
    """The release version declared in docs/capabilities.json, when that manifest exists."""
    manifest = load_manifest(repo_root)
    if manifest is None:
        return None
    version = manifest.get("version")
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError(f"{CAPABILITIES_REL} has no strict SemVer 'version' (got {version!r})")
    return version


def resolve_tag_and_version(repo_root: Path, explicit_tag: str | None) -> tuple[str, str]:
    """Release tag for the claims document.

    docs/capabilities.json is the one declared release version: a release bumps it with the
    notes, regenerates these claims, commits, and only then tags. Deriving the tag from the
    manifest avoids the old `git describe --exact-match` lookup, which could only find the tag
    after tagging, when the committed claims could no longer change.
    """
    declared = manifest_version(repo_root)
    tag = explicit_tag
    if not tag and declared:
        tag = f"v{declared}"
    if not tag:
        exact = git_output(repo_root, "describe", "--tags", "--exact-match", "--match", "v[0-9]*.[0-9]*.[0-9]*")
        if exact:
            tag = exact
        else:
            latest = git_output(repo_root, "tag", "--list", "v[0-9]*.[0-9]*.[0-9]*", "--sort=-v:refname")
            tag = latest.splitlines()[0].strip() if latest else "v0.0.0"

    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        raise ValueError(f"Release tag '{tag}' is not strict SemVer vMAJOR.MINOR.PATCH")
    if declared and tag != f"v{declared}":
        raise ValueError(f"Release tag '{tag}' disagrees with {CAPABILITIES_REL} version '{declared}'")
    return tag, tag[1:]


def load_benchmark_report(report_path: Path) -> tuple[dict[str, dict], str | None, str | None]:
    """Read the JSON report written by Scripts/run-benchmarks.sh.

    Returns (metrics, git_sha, recorded_date). The report is the one benchmark recording
    format: run-benchmarks.sh builds it from BenchmarkGate.recordMetric lines and
    check-benchmark-baseline.py gates on the same file, so the published claims are the
    numbers the gate passed, not a second recording.
    """
    report = json.loads(report_path.read_text(encoding="utf-8"))
    if not isinstance(report, dict) or not isinstance(report.get("metrics"), dict):
        raise ValueError(f"Benchmark report has no 'metrics' object: {report_path}")
    if report.get("configuration") != "release":
        raise ValueError(f"Benchmark report is not a release-configuration run: {report_path}")
    metrics: dict[str, dict] = {}
    for metric_id, entry in report["metrics"].items():
        if not isinstance(metric_id, str) or not metric_id or not isinstance(entry, dict):
            raise ValueError(f"Benchmark report has an invalid metric entry: {metric_id!r}")
        measured = entry.get("measured_ms")
        if not isinstance(measured, (int, float)) or isinstance(measured, bool):
            raise ValueError(f"Benchmark metric '{metric_id}' has no numeric measured_ms")
        claim: dict = {
            "label": entry.get("label") or metric_id,
            "suite": entry.get("suite", "unknown"),
            "measuredMs": round(float(measured), 2),
            "unit": "ms",
        }
        for source, target in (("ceiling_ms", "ceilingMs"), ("comparison_ms", "comparisonMs"), ("speedup", "speedup")):
            value = entry.get(source)
            if isinstance(value, (int, float)) and not isinstance(value, bool):
                claim[target] = round(float(value), 2)
        metrics[metric_id] = claim
    if not metrics:
        raise ValueError(f"Benchmark report is empty: {report_path}")
    git_sha = report.get("git_sha") if isinstance(report.get("git_sha"), str) else None
    generated = report.get("generated_at")
    recorded_date = generated[:10] if isinstance(generated, str) and len(generated) >= 10 else None
    return metrics, git_sha, recorded_date


def build_claims_document(
    repo_root: Path,
    *,
    tag: str | None = None,
    commit: str | None = None,
    report_path: Path | None = None,
    existing_path: Path | None = None,
    recorded_date: str | None = None,
    generated_at: str | None = None,
) -> dict:
    swift_path = repo_root / REQUIRES_MODEL_REL
    if not swift_path.is_file():
        raise FileNotFoundError(f"Missing required source file: {swift_path}")

    local_transforms, model_transforms = parse_requires_model(swift_path.read_text(encoding="utf-8"))
    resolved_tag, resolved_version = resolve_tag_and_version(repo_root, tag)
    metrics: dict[str, dict] = {}
    resolved_recorded_date = recorded_date
    measured_commit: str | None = None
    live_gui_baseline: dict | None = None
    if existing_path and existing_path.is_file():
        existing = json.loads(existing_path.read_text(encoding="utf-8"))
        existing_benchmarks = existing.get("benchmarks", {})
        if isinstance(existing_benchmarks.get("liveGuiBaseline"), dict):
            live_gui_baseline = existing_benchmarks["liveGuiBaseline"]
    if report_path is not None:
        # A fresh run replaces every metric. Merging it over the previous file kept numbers
        # that no longer had a test behind them.
        recorded, measured_commit, report_date = load_benchmark_report(report_path)
        metrics.update(recorded)
        resolved_recorded_date = recorded_date or report_date
    elif existing_path and existing_path.is_file():
        existing = json.loads(existing_path.read_text(encoding="utf-8"))
        existing_benchmarks = existing.get("benchmarks", {})
        if isinstance(existing_benchmarks.get("metrics"), dict):
            metrics.update(existing_benchmarks["metrics"])
        if not resolved_recorded_date and isinstance(existing_benchmarks.get("recordedDate"), str):
            resolved_recorded_date = existing_benchmarks["recordedDate"]

    if not resolved_recorded_date:
        resolved_recorded_date = datetime.date.today().isoformat()
    if measured_commit == "unknown":
        measured_commit = None
    resolved_commit = commit or measured_commit or git_output(repo_root, "rev-parse", "HEAD") or ("0" * 40)

    now_iso = generated_at or datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    capabilities: dict = {
        "localTransforms": local_transforms,
        "modelTransforms": model_transforms,
        "totalTransforms": len(local_transforms) + len(model_transforms),
        "localTransformCount": len(local_transforms),
        "modelTransformCount": len(model_transforms),
        "requiresModelSource": str(REQUIRES_MODEL_REL),
    }
    manifest = load_manifest(repo_root)
    if manifest is not None:
        for section in ("updates", "releaseSigning"):
            if isinstance(manifest.get(section), dict):
                capabilities[section] = manifest[section]

    benchmarks_block: dict = {
        "configuration": "release",
        "recordedDate": resolved_recorded_date,
        "source": "Scripts/run-benchmarks.sh",
        "metrics": dict(sorted(metrics.items())),
    }
    if live_gui_baseline is not None:
        benchmarks_block["liveGuiBaseline"] = live_gui_baseline

    return {
        "schemaVersion": SCHEMA_VERSION,
        "version": resolved_version,
        "tag": resolved_tag,
        "commit": resolved_commit,
        "generatedAt": now_iso,
        "minMacOS": DEFAULT_MIN_MACOS,
        "aiModelMinMacOS": DEFAULT_AI_MIN_MACOS,
        "capabilities": capabilities,
        "benchmarks": benchmarks_block,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Emit docs/benchmarks/devtype-claims.json")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--report", type=Path, default=None, help="JSON report written by Scripts/run-benchmarks.sh")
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
        report_path=args.report,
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
