#!/usr/bin/env python3
"""Verify DevType documentation and release notes against committed benchmarks and source code.

Checks:
1. Benchmark manifest (`docs/benchmarks/latest.json`) schema and metric invariants.
2. Retired unmeasured or contradicted phrases across active docs and release notes.
3. Numeric performance latency/throughput claims in active docs (and new release notes
   from v1.7.0 onward) reference a measured metric ID from `docs/benchmarks/latest.json`.
4. Capability parity with `Sources/ExpanderEngine/AI/AITransformKind.swift`: only
   transforms where `requiresModel == false` may be documented as offline local transforms
   without an AI model.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

REQUIRED_MANIFEST_KEYS = (
    "schemaVersion",
    "generatedAt",
    "commitSha",
    "releaseVersion",
    "macOSVersion",
    "cpuArchitecture",
    "buildConfiguration",
    "metrics",
)

# Phrases that were previously published without reproducible evidence or contradicted by code.
RETIRED_PHRASES: tuple[tuple[re.Pattern[str], str], ...] = (
    (
        re.compile(r"\bin microseconds\b", re.IGNORECASE),
        "unmeasured microsecond claim; cite a measured metric from docs/benchmarks/latest.json or remove",
    ),
    (
        re.compile(r"\bzero dropped keystrokes\b", re.IGNORECASE),
        "unbounded guarantee; state TypeAheadBuffer bounds (24 chars / 4,096 UTF-16 units / 0.35 s)",
    ),
    (
        re.compile(r"\bzero heap allocations\b", re.IGNORECASE),
        "unverified allocation claim; qualify or add an errata note",
    ),
    (
        re.compile(r"\b1\.57\s*s\s+measured\b", re.IGNORECASE),
        "unreproduced single-run timing; add errata or cite a committed benchmark manifest entry",
    ),
    (
        re.compile(r"\binstant expand-on-match\b", re.IGNORECASE),
        "unmeasured instant expansion claim; describe the mechanism without claiming zero latency",
    ),
    (
        re.compile(r"\b120\+\s*(?:wpm|words per minute)\b", re.IGNORECASE),
        "unmeasured WPM throughput claim",
    ),
    (
        re.compile(r"~?\s*60\s*[-–—]\s*120\s*ms\b", re.IGNORECASE),
        "unsourced paste latency estimate from code comment",
    ),
    (
        re.compile(
            r"\bapple neural engine\s*/\s*gpu\b|\bon (?:the )?(?:apple )?neural engine\b",
            re.IGNORECASE,
        ),
        "contradicts ARCHITECTURE.md: OS owns execution and hardware selection for Foundation Models",
    ),
    (
        re.compile(r"\*\*Advantage\*\*:\s*Instant\b", re.IGNORECASE),
        "unqualified Instant AX replacement claim; qualify as host-dependent and unmeasured",
    ),
)

# Performance latency/throughput claims that require a benchmark manifest metric ID in active docs.
PERF_CLAIM_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(
        r"(?:takes?|runs?\s+in|completes?\s+in|executes?\s+in|strips?\s+[^.\n]{0,40}\s+in|"
        r"latency(?:\s+of)?|overhead(?:\s+of)?|measured(?:\s+at)?)\s*"
        r"(?:under\s+|below\s+|less than\s+|<|<=|~|≈)?\s*"
        r"\d+(?:\.\d+)?\s*(?:ns|µs|us|ms|milliseconds?|microseconds?)\b",
        re.IGNORECASE,
    ),
    re.compile(
        r"\b\d+(?:\.\d+)?\s*(?:ns|µs|us|ms)\s+(?:latency|overhead|median|mean|p95|p99|min-of-\d+|measured)\b",
        re.IGNORECASE,
    ),
    re.compile(
        r"\b\d+(?:\.\d+)?\s*(?:tok/s|tokens?/s|ops/s|keystrokes?/s|wpm|words per minute)\b",
        re.IGNORECASE,
    ),
)

OFFLINE_LOCAL_CONTEXT = re.compile(
    r"\b(?:local transform|offline local|offline transform|without an ai model|without a model|"
    r"requiresModel\s*==\s*false)\b",
    re.IGNORECASE,
)

MODEL_REQUIRED_NEGATION = re.compile(
    r"\b(?:requires the on-device|requiresModel\s*==\s*true|requires the model|"
    r"not an offline local|errata:)\b",
    re.IGNORECASE,
)

SEMVER_RELEASE_RE = re.compile(r"^v(\d+)\.(\d+)\.(\d+)\.md$")
STRICT_MANIFEST_MIN_RELEASE = (1, 7, 0)


def parse_requires_model(swift_path: Path) -> tuple[set[str], set[str]]:
    """Parse `public var requiresModel: Bool` from AITransformKind.swift.

    Returns (offline_kinds, model_required_kinds).
    """
    text = swift_path.read_text(encoding="utf-8")
    anchor = re.search(r"public\s+var\s+requiresModel\s*:\s*Bool\s*\{", text)
    if not anchor:
        raise ValueError(f"Could not locate `public var requiresModel: Bool` in {swift_path}")

    # Extract balanced braces for the computed property body.
    start = anchor.end()
    depth = 1
    idx = start
    while idx < len(text) and depth > 0:
        ch = text[idx]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        idx += 1
    if depth != 0:
        raise ValueError(f"Unbalanced braces in `requiresModel` in {swift_path}")

    body = text[start : idx - 1]
    offline_kinds: set[str] = set()
    model_required_kinds: set[str] = set()

    case_block_re = re.compile(
        r"case\s+(?P<cases>[^:]+):\s*return\s+(?P<val>true|false)\b",
        re.DOTALL,
    )
    for match in case_block_re.finditer(body):
        cases = re.findall(r"\.([A-Za-z_][A-Za-z0-9_]*)", match.group("cases"))
        if match.group("val") == "false":
            offline_kinds.update(cases)
        else:
            model_required_kinds.update(cases)

    if not offline_kinds and not model_required_kinds:
        raise ValueError(f"No `case` branches parsed from `requiresModel` in {swift_path}")

    return offline_kinds, model_required_kinds


def validate_manifest(manifest_path: Path) -> tuple[list[str], set[str]]:
    """Validate docs/benchmarks/latest.json and return (errors, measured_metric_ids)."""
    errors: list[str] = []
    measured_ids: set[str] = set()

    if not manifest_path.is_file():
        return [f"{manifest_path}: benchmark manifest file not found"], measured_ids

    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return [f"{manifest_path}: invalid JSON: {exc}"], measured_ids

    if not isinstance(data, dict):
        return [f"{manifest_path}: root must be a JSON object"], measured_ids

    for key in REQUIRED_MANIFEST_KEYS:
        if key not in data:
            errors.append(f"{manifest_path}: missing required key '{key}'")

    if data.get("schemaVersion") != 1:
        errors.append(f"{manifest_path}: schemaVersion must be 1")

    for str_key in (
        "generatedAt",
        "commitSha",
        "releaseVersion",
        "macOSVersion",
        "cpuArchitecture",
        "buildConfiguration",
    ):
        val = data.get(str_key)
        if not isinstance(val, str) or not val.strip():
            errors.append(f"{manifest_path}: '{str_key}' must be a non-empty string")

    metrics = data.get("metrics")
    if not isinstance(metrics, list) or not metrics:
        errors.append(f"{manifest_path}: 'metrics' must be a non-empty array")
        return errors, measured_ids

    seen_ids: set[str] = set()
    for i, entry in enumerate(metrics):
        prefix = f"{manifest_path}: metrics[{i}]"
        if not isinstance(entry, dict):
            errors.append(f"{prefix} must be an object")
            continue

        metric_id = entry.get("id")
        if not isinstance(metric_id, str) or not metric_id.strip():
            errors.append(f"{prefix}: 'id' must be a non-empty string")
            continue
        if metric_id in seen_ids:
            errors.append(f"{prefix}: duplicate metric id '{metric_id}'")
        seen_ids.add(metric_id)

        for req_str in ("label", "suite"):
            if not isinstance(entry.get(req_str), str) or not entry[req_str].strip():
                errors.append(f"{prefix} ({metric_id}): '{req_str}' must be a non-empty string")

        ceiling = entry.get("ceilingMs")
        if not isinstance(ceiling, (int, float)) or isinstance(ceiling, bool) or ceiling <= 0:
            errors.append(f"{prefix} ({metric_id}): 'ceilingMs' must be a positive number")

        runs = entry.get("runs")
        if not isinstance(runs, int) or isinstance(runs, bool) or runs <= 0:
            errors.append(f"{prefix} ({metric_id}): 'runs' must be a positive integer")

        warmup = entry.get("warmup")
        if not isinstance(warmup, int) or isinstance(warmup, bool) or warmup < 0:
            errors.append(f"{prefix} ({metric_id}): 'warmup' must be a non-negative integer")

        passed = entry.get("passed")
        if not isinstance(passed, bool):
            errors.append(f"{prefix} ({metric_id}): 'passed' must be a boolean")

        measured = entry.get("measuredMs")
        status = entry.get("status")
        if measured is None:
            if status != "pending_macos_run":
                errors.append(
                    f"{prefix} ({metric_id}): 'measuredMs' may only be null when status == 'pending_macos_run'"
                )
        elif not isinstance(measured, (int, float)) or isinstance(measured, bool) or measured < 0:
            errors.append(f"{prefix} ({metric_id}): 'measuredMs' must be a non-negative number")
        else:
            measured_ids.add(metric_id)
            if (
                isinstance(ceiling, (int, float))
                and not isinstance(ceiling, bool)
                and passed
                and measured > ceiling
            ):
                errors.append(
                    f"{prefix} ({metric_id}): passed=true contradicts measuredMs ({measured}) > ceilingMs ({ceiling})"
                )

    return errors, measured_ids


def is_strict_release_notes(path: Path) -> bool:
    """Return True if a release notes filename is >= v1.7.0 (requires manifest metric links)."""
    match = SEMVER_RELEASE_RE.match(path.name)
    if not match:
        return False
    version = (int(match.group(1)), int(match.group(2)), int(match.group(3)))
    return version >= STRICT_MANIFEST_MIN_RELEASE


def check_document(
    path: Path,
    *,
    repo_root: Path,
    measured_metric_ids: set[str],
    model_required_kinds: set[str],
    enforce_metric_links: bool,
) -> list[str]:
    """Scan a single Markdown file for retired claims, unlinked metrics, and capability parity."""
    errors: list[str] = []
    rel = path.relative_to(repo_root) if path.is_relative_to(repo_root) else path
    lines = path.read_text(encoding="utf-8").splitlines()

    in_fenced_code = False
    for lineno, line in enumerate(lines, start=1):
        stripped = line.strip()
        if stripped.startswith("```"):
            in_fenced_code = not in_fenced_code
            continue
        if in_fenced_code:
            continue

        # 1. Retired unmeasured phrases
        for pattern, reason in RETIRED_PHRASES:
            if pattern.search(line):
                errors.append(f"{rel}:{lineno}: retired unmeasured claim ({reason})")

        # 2. Numeric latency/throughput claims in active docs and new release notes
        if enforce_metric_links:
            for pattern in PERF_CLAIM_PATTERNS:
                if pattern.search(line):
                    if not any(metric_id in line for metric_id in measured_metric_ids):
                        errors.append(
                            f"{rel}:{lineno}: numeric performance claim must reference a measured "
                            f"metric ID from docs/benchmarks/latest.json"
                        )
                    break

        # 3. Capability parity against AITransformKind.requiresModel (checked per sentence)
        if model_required_kinds:
            for sentence in re.split(r"(?<=[.!?])\s+", line):
                if OFFLINE_LOCAL_CONTEXT.search(sentence) and not MODEL_REQUIRED_NEGATION.search(sentence):
                    for kind in sorted(model_required_kinds):
                        kind_re = re.compile(rf"(?:`|\.)?{re.escape(kind)}\b")
                        if kind_re.search(sentence):
                            errors.append(
                                f"{rel}:{lineno}: transform '{kind}' has requiresModel == true in "
                                f"AITransformKind.swift and must not be documented as an offline local transform"
                            )

    return errors


def run_checks(
    repo_root: Path,
    manifest_path: Path | None = None,
    release_notes_path: Path | None = None,
) -> list[str]:
    """Run all documentation and benchmark claim checks and return a list of error strings."""
    errors: list[str] = []
    manifest_file = manifest_path or (repo_root / "docs" / "benchmarks" / "latest.json")
    swift_kind_file = repo_root / "Sources" / "ExpanderEngine" / "AI" / "AITransformKind.swift"

    measured_ids: set[str] = set()
    if release_notes_path is None:
        # Full repository mode (ci-hygiene): manifest and AITransformKind.swift are required.
        manifest_errors, measured_ids = validate_manifest(manifest_file)
        errors.extend(manifest_errors)
    elif manifest_file.is_file():
        manifest_errors, measured_ids = validate_manifest(manifest_file)
        errors.extend(manifest_errors)

    model_required_kinds: set[str] = set()
    if swift_kind_file.is_file():
        try:
            _offline, model_required_kinds = parse_requires_model(swift_kind_file)
        except ValueError as exc:
            errors.append(str(exc))
    elif release_notes_path is None:
        errors.append(f"{swift_kind_file}: source file not found for requiresModel parity check")

    if release_notes_path is not None:
        if not release_notes_path.is_file():
            errors.append(f"{release_notes_path}: release notes file not found")
            return errors
        errors.extend(
            check_document(
                release_notes_path,
                repo_root=repo_root,
                measured_metric_ids=measured_ids,
                model_required_kinds=model_required_kinds,
                enforce_metric_links=is_strict_release_notes(release_notes_path),
            )
        )
        return errors

    active_docs = [
        repo_root / "docs" / "ARCHITECTURE.md",
        repo_root / "docs" / "USER_GUIDE.md",
        repo_root / "README.md",
    ]
    for doc in active_docs:
        if not doc.is_file():
            errors.append(f"{doc}: expected active documentation file not found")
            continue
        errors.extend(
            check_document(
                doc,
                repo_root=repo_root,
                measured_metric_ids=measured_ids,
                model_required_kinds=model_required_kinds,
                enforce_metric_links=True,
            )
        )

    releases_dir = repo_root / "docs" / "releases"
    if releases_dir.is_dir():
        for release_doc in sorted(releases_dir.glob("*.md")):
            errors.extend(
                check_document(
                    release_doc,
                    repo_root=repo_root,
                    measured_metric_ids=measured_ids,
                    model_required_kinds=model_required_kinds,
                    enforce_metric_links=is_strict_release_notes(release_doc),
                )
            )
    else:
        errors.append(f"{releases_dir}: release notes directory not found")

    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify DevType docs and release notes against benchmark manifest and AITransformKind.swift."
    )
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Path to the DevType repository root.",
    )
    parser.add_argument(
        "--manifest",
        type=Path,
        default=None,
        help="Optional override path to docs/benchmarks/latest.json.",
    )
    parser.add_argument(
        "--release-notes",
        type=Path,
        default=None,
        help="Validate a specific release notes file (used by Scripts/release-preflight.sh).",
    )
    args = parser.parse_args(argv)

    errors = run_checks(
        repo_root=args.repo_root.resolve(),
        manifest_path=args.manifest.resolve() if args.manifest else None,
        release_notes_path=args.release_notes.resolve() if args.release_notes else None,
    )
    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    print("verify-doc-claims: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
