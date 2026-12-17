#!/usr/bin/env python3
"""Verify docs/benchmarks/devtype-claims.json parity and block retired unmeasured claims."""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import re
import sys
from pathlib import Path

CLAIMS_REL = Path("docs/benchmarks/devtype-claims.json")
REQUIRES_MODEL_REL = Path("Sources/ExpanderEngine/AI/AITransformKind.swift")
CAPABILITIES_REL = Path("docs/capabilities.json")
RELEASE_BASELINE_REL = Path("docs/benchmarks/release-baseline.json")
RUN_BENCHMARKS_REL = Path("Scripts/run-benchmarks.sh")

BENCHMARK_README_REL = Path("docs/benchmarks/README.md")
CI_WORKFLOW_REL = Path(".github/workflows/ci.yml")

UNMEASURED_PROVENANCE_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"\bnot\s+measured\b", re.IGNORECASE),
    re.compile(r"\bunmeasured\b", re.IGNORECASE),
    re.compile(r"\bestimate[ds]?\b", re.IGNORECASE),
    re.compile(r"\bplaceholder\b", re.IGNORECASE),
    re.compile(r"-DDEBUG", re.IGNORECASE),
)

# (regex, reason) blocked in DevType architecture and release docs.
RETIRED_DOC_CLAIMS: list[tuple[re.Pattern[str], str]] = [
    (
        re.compile(r"\bin microseconds\b", re.IGNORECASE),
        "Unmeasured latency claim; AIMarkdownStripper speedup is recorded in devtype-claims.json",
    ),
    (
        re.compile(r"\bzero dropped keystrokes\b", re.IGNORECASE),
        "Unmeasured absolute guarantee; describe bounded latency and buffering instead",
    ),
    (
        re.compile(r"\bzero heap allocations\b", re.IGNORECASE),
        "Contradicted by AudioBufferPool.swift, which copies tap buffers into owned Data chunks",
    ),
    (
        re.compile(r"lock-free ring buffer pool\s*\(`AudioBufferPool`\)", re.IGNORECASE),
        "Contradicted by AudioBufferPool.swift synchronization",
    ),
    (
        re.compile(r"Instant,\s*zero clipboard pollution", re.IGNORECASE),
        "Unmeasured 'Instant' claim; describe direct in-place AX replacement instead",
    ),
    (
        re.compile(r"`toTable`\s+is available to the local transform", re.IGNORECASE),
        "Contradicted by AITransformKind.requiresModel: toTable requires the on-device AI model",
    ),
    (
        re.compile(r"\(1\.57 s measured\)", re.IGNORECASE),
        "Unqualified synthetic test figure; specify the 1.5 s blocked-main test context",
    ),
    (
        re.compile(r"\bPermission Diagnostics\b", re.IGNORECASE),
        "Retired menu item; use Status Menu -> Troubleshooting -> Diagnostics… or Permission Recovery…",
    ),
    (
        re.compile(r"(?:→|->)\s*Verify\s*(?:→|->)", re.IGNORECASE),
        "Retired 5-step onboarding flow; PermissionOnboardingController.Step has 4 steps without Verify",
    ),
    (
        re.compile(r"ad-hoc signed,\s*unnotarized artifacts", re.IGNORECASE),
        "Contradicted by .github/workflows/release.yml: official releases are Developer ID signed and Apple notarized",
    ),
    (
        re.compile(r"DevType never downloads or installs an update", re.IGNORECASE),
        "Contradicted by UpdateFlow.swift: DevType supports user-confirmed, SHA-256 and notarization verified in-app updates",
    ),
    (
        re.compile(r"Automatic update checks are off by default", re.IGNORECASE),
        "Contradicted by UpdatePreferences.swift: automaticCheckEnabled defaults to true (opt-out)",
    ),
    (
        re.compile(r"\bopt-in update check\b", re.IGNORECASE),
        "Contradicted by UpdatePreferences.swift: automatic update checks are on by default (opt-out)",
    ),
]


def load_emitter_module():
    emitter_path = Path(__file__).resolve().parent / "emit-devtype-claims.py"
    spec = importlib.util.spec_from_file_location("emit_devtype_claims", emitter_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Unable to load {emitter_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_parse_requires_model():
    return load_emitter_module().parse_requires_model


def compile_retired_patterns(entries: list[dict]) -> list[tuple[re.Pattern[str], str, str]]:
    compiled: list[tuple[re.Pattern[str], str, str]] = []
    for entry in entries:
        flags_str = entry.get("flags", "")
        re_flags = 0
        if "i" in flags_str:
            re_flags |= re.IGNORECASE
        if "m" in flags_str:
            re_flags |= re.MULTILINE
        compiled.append((re.compile(entry["pattern"], re_flags), entry["reason"], entry.get("domain", "")))
    return compiled


def validate_claims_schema(
    claims: dict,
    release_tag: str | None = None,
    *,
    expected_commit: str | None = None,
    report_path: Path | None = None,
) -> list[str]:
    emitter = load_emitter_module()
    expected_schema = emitter.SCHEMA_VERSION
    required_domains = emitter.REQUIRED_MEASUREMENT_DOMAINS

    errors: list[str] = []
    if claims.get("schemaVersion") != expected_schema:
        errors.append(f"schemaVersion must be {expected_schema} (got {claims.get('schemaVersion')!r})")

    version = claims.get("version")
    tag = claims.get("tag")
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        errors.append(f"version must be strict SemVer MAJOR.MINOR.PATCH (got {version!r})")
    if not isinstance(tag, str) or not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        errors.append(f"tag must be strict SemVer vMAJOR.MINOR.PATCH (got {tag!r})")
    if isinstance(version, str) and isinstance(tag, str) and tag != f"v{version}":
        errors.append(f"tag '{tag}' does not match version '{version}'")

    if release_tag is not None:
        if tag != release_tag:
            errors.append(f"devtype-claims.json tag '{tag}' does not match release tag '{release_tag}'")
        expected_version = release_tag.removeprefix("v")
        if version != expected_version:
            errors.append(f"devtype-claims.json version '{version}' does not match release '{expected_version}'")

    commit = claims.get("commit")
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{7,40}", commit):
        errors.append(f"commit must be a valid hex SHA (got {commit!r})")
    elif expected_commit is not None and commit != expected_commit:
        errors.append(f"commit '{commit}' does not match expected commit '{expected_commit}'")

    caps = claims.get("capabilities")
    if not isinstance(caps, dict):
        errors.append("capabilities must be an object")
    else:
        local_t = caps.get("localTransforms")
        model_t = caps.get("modelTransforms")
        if not isinstance(local_t, list) or not all(isinstance(x, str) for x in local_t):
            errors.append("capabilities.localTransforms must be a string array")
        if not isinstance(model_t, list) or not all(isinstance(x, str) for x in model_t):
            errors.append("capabilities.modelTransforms must be a string array")
        if isinstance(local_t, list) and isinstance(model_t, list):
            if caps.get("localTransformCount") != len(local_t):
                errors.append("capabilities.localTransformCount does not match localTransforms length")
            if caps.get("modelTransformCount") != len(model_t):
                errors.append("capabilities.modelTransformCount does not match modelTransforms length")
            if caps.get("totalTransforms") != len(local_t) + len(model_t):
                errors.append("capabilities.totalTransforms does not match sum of transform counts")

    coverage = claims.get("measurementCoverage")
    if not isinstance(coverage, dict):
        errors.append("measurementCoverage must be an object")
    else:
        for domain in required_domains:
            entry = coverage.get(domain)
            if not isinstance(entry, dict):
                errors.append(f"measurementCoverage.{domain} must be an object")
                continue
            if not isinstance(entry.get("measured"), bool):
                errors.append(f"measurementCoverage.{domain}.measured must be a boolean")
            source = entry.get("source")
            if source is not None and (not isinstance(source, str) or not source):
                errors.append(f"measurementCoverage.{domain}.source must be a non-empty string or null")
            if not isinstance(entry.get("notes"), str) or not entry["notes"].strip():
                errors.append(f"measurementCoverage.{domain}.notes must be a non-empty string")

    retired_patterns = claims.get("retiredClaimPatterns")
    if not isinstance(retired_patterns, list) or not retired_patterns:
        errors.append("retiredClaimPatterns must be a non-empty array")
    else:
        seen_ids: set[str] = set()
        for idx, entry in enumerate(retired_patterns):
            if not isinstance(entry, dict):
                errors.append(f"retiredClaimPatterns[{idx}] must be an object")
                continue
            pat_id = entry.get("id")
            pattern = entry.get("pattern")
            flags = entry.get("flags", "")
            reason = entry.get("reason")
            if not isinstance(pat_id, str) or not pat_id.strip():
                errors.append(f"retiredClaimPatterns[{idx}].id must be a non-empty string")
            elif pat_id in seen_ids:
                errors.append(f"retiredClaimPatterns contains duplicate id '{pat_id}'")
            else:
                seen_ids.add(pat_id)
            if not isinstance(pattern, str) or not pattern:
                errors.append(f"retiredClaimPatterns[{idx}].pattern must be a non-empty string")
            else:
                try:
                    re.compile(pattern)
                except re.error as exc:
                    errors.append(f"retiredClaimPatterns[{idx}] invalid regex {pattern!r}: {exc}")
            if not isinstance(flags, str) or any(ch not in "im" for ch in flags):
                errors.append(f"retiredClaimPatterns[{idx}].flags must only contain 'i' or 'm' (got {flags!r})")
            if not isinstance(reason, str) or not reason.strip():
                errors.append(f"retiredClaimPatterns[{idx}].reason must be a non-empty string")

    benchmarks = claims.get("benchmarks")
    if not isinstance(benchmarks, dict):
        errors.append("benchmarks must be an object")
    else:
        metrics = benchmarks.get("metrics")
        if not isinstance(metrics, dict) or not metrics:
            errors.append("benchmarks.metrics must be a non-empty object")
        else:
            for metric_id, entry in metrics.items():
                if not isinstance(entry, dict):
                    errors.append(f"benchmark metric '{metric_id}' must be an object")
                    continue
                if not isinstance(entry.get("label"), str) or not entry["label"]:
                    errors.append(f"benchmark metric '{metric_id}' missing non-empty label")
                has_numeric = any(
                    isinstance(entry.get(k), (int, float)) and not isinstance(entry.get(k), bool)
                    for k in ("measuredMs", "speedup", "minSpeedupFloor")
                )
                if not has_numeric:
                    errors.append(f"benchmark metric '{metric_id}' missing numeric measurement")

        provenance = benchmarks.get("provenance")
        if not isinstance(provenance, dict):
            errors.append("benchmarks.provenance must be an object")
        else:
            prov_sha = provenance.get("gitSha")
            if not isinstance(prov_sha, str) or not re.fullmatch(r"[0-9a-f]{7,40}", prov_sha):
                errors.append(f"benchmarks.provenance.gitSha must be a valid hex SHA (got {prov_sha!r})")
            else:
                if expected_commit is not None and prov_sha != expected_commit:
                    errors.append(
                        f"benchmarks.provenance.gitSha '{prov_sha}' does not match expected commit '{expected_commit}'"
                    )
                if (
                    (expected_commit is not None or report_path is not None)
                    and isinstance(commit, str)
                    and prov_sha != commit
                ):
                    errors.append(
                        f"benchmarks.provenance.gitSha '{prov_sha}' does not match claims commit '{commit}'"
                    )
            exec_tests = provenance.get("executedTests")
            if not isinstance(exec_tests, int) or isinstance(exec_tests, bool) or exec_tests <= 0:
                errors.append(
                    f"benchmarks.provenance.executedTests must be a positive integer (got {exec_tests!r})"
                )
            prov_suites = provenance.get("suites")
            if (
                not isinstance(prov_suites, list)
                or not prov_suites
                or not all(isinstance(s, str) and s.strip() for s in prov_suites)
            ):
                errors.append("benchmarks.provenance.suites must be a non-empty string array")
            report_sha = provenance.get("reportSha256")
            if not isinstance(report_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", report_sha):
                errors.append(
                    f"benchmarks.provenance.reportSha256 must be a 64-char hex SHA-256 (got {report_sha!r})"
                )
            recorded_at = provenance.get("recordedAt")
            if not isinstance(recorded_at, str) or not re.fullmatch(
                r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?Z", recorded_at
            ):
                errors.append(
                    f"benchmarks.provenance.recordedAt must be an ISO-8601 UTC timestamp (got {recorded_at!r})"
                )

            if report_path is not None:
                if not report_path.is_file():
                    errors.append(f"missing benchmark report: {report_path}")
                else:
                    report_bytes = report_path.read_bytes()
                    if not report_bytes:
                        errors.append(f"benchmark report is empty: {report_path}")
                    else:
                        actual_report_sha = hashlib.sha256(report_bytes).hexdigest()
                        if isinstance(report_sha, str) and report_sha != actual_report_sha:
                            errors.append(
                                f"benchmarks.provenance.reportSha256 '{report_sha}' does not match "
                                f"SHA-256 of {report_path} ('{actual_report_sha}')"
                            )
                        try:
                            report_doc = json.loads(report_bytes.decode("utf-8"))
                        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                            errors.append(f"invalid JSON in benchmark report {report_path}: {exc}")
                        else:
                            if not isinstance(report_doc, dict):
                                errors.append(f"benchmark report {report_path} must be a JSON object")
                            else:
                                if report_doc.get("configuration") != "release":
                                    errors.append(
                                        f"benchmark report {report_path} configuration must be 'release' "
                                        f"(got {report_doc.get('configuration')!r})"
                                    )
                                report_git_sha = report_doc.get("git_sha")
                                if not isinstance(report_git_sha, str) or not re.fullmatch(
                                    r"[0-9a-f]{7,40}", report_git_sha
                                ):
                                    errors.append(
                                        f"benchmark report {report_path} has invalid git_sha: {report_git_sha!r}"
                                    )
                                else:
                                    if isinstance(prov_sha, str) and report_git_sha != prov_sha:
                                        errors.append(
                                            f"benchmark report git_sha '{report_git_sha}' does not match "
                                            f"benchmarks.provenance.gitSha '{prov_sha}'"
                                        )
                                    if expected_commit is not None and report_git_sha != expected_commit:
                                        errors.append(
                                            f"benchmark report git_sha '{report_git_sha}' does not match "
                                            f"expected commit '{expected_commit}'"
                                        )
                                report_metrics = report_doc.get("metrics")
                                if not isinstance(report_metrics, dict) or not report_metrics:
                                    errors.append(
                                        f"benchmark report {report_path} must contain a non-empty 'metrics' object"
                                    )

    return errors


def verify_requires_model_parity(repo_root: Path, claims: dict) -> list[str]:
    swift_path = repo_root / REQUIRES_MODEL_REL
    if not swift_path.is_file():
        return [f"missing required Swift source: {REQUIRES_MODEL_REL}"]

    parse_requires_model = load_parse_requires_model()
    expected_local, expected_model = parse_requires_model(swift_path.read_text(encoding="utf-8"))
    caps = claims.get("capabilities", {})
    actual_local = caps.get("localTransforms")
    actual_model = caps.get("modelTransforms")

    errors: list[str] = []
    if actual_local != expected_local:
        errors.append(
            f"capabilities.localTransforms drift: json={actual_local!r} vs AITransformKind.swift={expected_local!r}"
        )
    if actual_model != expected_model:
        errors.append(
            f"capabilities.modelTransforms drift: json={actual_model!r} vs AITransformKind.swift={expected_model!r}"
        )
    return errors


def verify_capabilities_agreement(repo_root: Path, claims: dict) -> list[str]:
    """devtype-claims.json and docs/capabilities.json both name the release version, and
    release-preflight.sh checks each against the tag. Require them to agree on every run, so a
    manifest bump without regenerated claims (or the reverse) fails before anyone tags."""
    manifest_path = repo_root / CAPABILITIES_REL
    if not manifest_path.is_file():
        return []
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return [f"invalid JSON in {CAPABILITIES_REL}: {exc}"]
    manifest_version = manifest.get("version") if isinstance(manifest, dict) else None
    errors: list[str] = []
    if claims.get("version") != manifest_version:
        errors.append(
            f"{CLAIMS_REL} version {claims.get('version')!r} disagrees with "
            f"{CAPABILITIES_REL} version {manifest_version!r}; regenerate the claims with "
            "DEVTYPE_BENCH=1 ./Scripts/ci-local.sh"
        )
    if isinstance(manifest, dict):
        caps = claims.get("capabilities")
        caps_dict = caps if isinstance(caps, dict) else {}
        for section in ("updates", "releaseSigning"):
            if section in manifest and caps_dict.get(section) != manifest[section]:
                errors.append(
                    f"{CLAIMS_REL} capabilities.{section} disagrees with {CAPABILITIES_REL} {section}"
                )
    return errors


PUBLIC_DOC_PATHS: tuple[str, ...] = (
    "README.md",
    "CHANGELOG.md",
    "docs/USER_GUIDE.md",
    "docs/PERMISSIONS_GUIDE.md",
    "docs/index.html",
    "docs/BENCHMARKS.md",
    "docs/ARCHITECTURE.md",
    "docs/DEVELOPMENT.md",
    "SECURITY.md",
)


def parse_expected_benchmark_suites(run_benchmarks_path: Path) -> set[str]:
    """Parse the full-tier required suites from Scripts/run-benchmarks.sh.

    The tiered runner names them in `full_suites = {...}` (the published claims come from a
    full-tier run); a runner without tiers names them in `expected_suites = {...}`.
    """
    text = run_benchmarks_path.read_text(encoding="utf-8")
    match = re.search(r"^full_suites\s*=\s*\{(?P<body>[^}]*)\}", text, flags=re.DOTALL | re.MULTILINE)
    if match is None:
        match = re.search(r"expected_suites\s*=\s*\{(?P<body>[^}]*)\}", text, flags=re.DOTALL)
    if not match:
        raise ValueError(f"Could not locate full_suites or expected_suites in {run_benchmarks_path}")
    suites = set(re.findall(r'"([A-Za-z0-9_]+)"', match.group("body")))
    if not suites:
        raise ValueError(f"Parsed empty expected_suites from {run_benchmarks_path}")
    return suites


def verify_benchmark_parity(
    repo_root: Path,
    claims: dict,
    *,
    allow_provisional: bool = True,
    claims_label: str | Path = CLAIMS_REL,
) -> list[str]:
    """Enforce required-suite parity against Scripts/run-benchmarks.sh and exact metric-key parity
    against docs/benchmarks/release-baseline.json when those repository files are present."""
    errors: list[str] = []
    benchmarks = claims.get("benchmarks")
    if not isinstance(benchmarks, dict):
        return errors
    metrics = benchmarks.get("metrics")
    if not isinstance(metrics, dict):
        return errors

    # Release-baseline rows marked "provisional" are exempted only outside release verification
    # mode (e.g. hygiene checks on committed docs/benchmarks/devtype-claims.json). Release
    # verification requires every baseline metric and suite to be measured.
    baseline_doc: dict | None = None
    baseline_path = repo_root / RELEASE_BASELINE_REL
    if baseline_path.is_file():
        try:
            baseline_doc = json.loads(baseline_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError as exc:
            errors.append(f"invalid JSON in {RELEASE_BASELINE_REL}: {exc}")
            return errors
    provisional_keys: set[str] = set()
    provisional_only_suites: set[str] = set()
    baseline_rows = baseline_doc.get("metrics") if isinstance(baseline_doc, dict) else None
    if allow_provisional and isinstance(baseline_rows, dict):
        measured_suites: set[str] = set()
        provisional_suites: set[str] = set()
        for key, row in baseline_rows.items():
            if not isinstance(row, dict):
                continue
            suite = row.get("suite")
            if row.get("provisional") is True:
                provisional_keys.add(key)
                if isinstance(suite, str):
                    provisional_suites.add(suite)
            elif isinstance(suite, str):
                measured_suites.add(suite)
        provisional_only_suites = provisional_suites - measured_suites

    run_bench_path = repo_root / RUN_BENCHMARKS_REL
    if run_bench_path.is_file():
        expected_suites = parse_expected_benchmark_suites(run_bench_path) - provisional_only_suites
        metric_suites = {
            entry.get("suite")
            for entry in metrics.values()
            if isinstance(entry, dict) and isinstance(entry.get("suite"), str)
        }
        missing_metric_suites = sorted(expected_suites - metric_suites)
        if missing_metric_suites:
            errors.append(
                f"{claims_label} benchmarks.metrics is missing required suite(s) from {RUN_BENCHMARKS_REL}: "
                f"{', '.join(missing_metric_suites)}"
            )
        provenance = benchmarks.get("provenance")
        if isinstance(provenance, dict) and isinstance(provenance.get("suites"), list):
            prov_suites = {s for s in provenance["suites"] if isinstance(s, str)}
            missing_prov_suites = sorted(expected_suites - prov_suites)
            if missing_prov_suites:
                errors.append(
                    f"{claims_label} benchmarks.provenance.suites is missing required suite(s) from "
                    f"{RUN_BENCHMARKS_REL}: {', '.join(missing_prov_suites)}"
                )

    if baseline_doc is not None:
        baseline_metrics = baseline_doc.get("metrics") if isinstance(baseline_doc, dict) else None
        if not isinstance(baseline_metrics, dict) or not baseline_metrics:
            errors.append(f"{RELEASE_BASELINE_REL} has no metrics object")
        else:
            expected_keys = set(baseline_metrics.keys())
            actual_keys = set(metrics.keys())
            missing_keys = sorted(expected_keys - actual_keys - provisional_keys)
            extra_keys = sorted(actual_keys - expected_keys)
            if missing_keys:
                errors.append(
                    f"{claims_label} benchmarks.metrics is missing baseline key(s) from {RELEASE_BASELINE_REL}: "
                    f"{', '.join(missing_keys)}"
                )
            if extra_keys:
                errors.append(
                    f"{claims_label} benchmarks.metrics has unexpected key(s) absent from {RELEASE_BASELINE_REL}: "
                    f"{', '.join(extra_keys)}"
                )

    return errors


def resolve_doc_patterns(claims: dict | None = None) -> list[tuple[re.Pattern[str], str, str]]:
    if isinstance(claims, dict):
        raw_patterns = claims.get("retiredClaimPatterns")
        if isinstance(raw_patterns, list) and raw_patterns:
            try:
                return compile_retired_patterns(raw_patterns)
            except (KeyError, TypeError, re.error):
                pass
    emitter = load_emitter_module()
    return compile_retired_patterns(emitter.CANONICAL_RETIRED_CLAIM_PATTERNS)


def verify_docs(repo_root: Path, claims: dict | None = None) -> list[str]:
    errors: list[str] = []
    doc_paths: list[Path] = []
    for rel_doc in PUBLIC_DOC_PATHS:
        doc_path = repo_root / rel_doc
        if doc_path.is_file():
            doc_paths.append(doc_path)
    releases_dir = repo_root / "docs/releases"
    if releases_dir.is_dir():
        doc_paths.extend(sorted(releases_dir.glob("*.md")))

    current_release_doc = (
        f"docs/releases/{claims['tag']}.md"
        if isinstance(claims, dict) and isinstance(claims.get("tag"), str)
        else None
    )
    patterns = resolve_doc_patterns(claims)
    for path in doc_paths:
        rel = path.relative_to(repo_root)
        rel_str = rel.as_posix()
        is_historical_release = rel_str.startswith("docs/releases/") and rel_str != current_release_doc
        text = path.read_text(encoding="utf-8")
        for lineno, line in enumerate(text.splitlines(), start=1):
            for pattern, reason, domain in patterns:
                if is_historical_release and domain == "packaging":
                    continue
                if pattern.search(line):
                    errors.append(f"{rel}:{lineno}: retired claim matched {pattern.pattern!r} ({reason})")
    return errors


def _parse_workflow_jobs(workflow_text: str) -> dict[str, dict[str, str]]:
    """Lightweight stdlib parser for top-level `jobs:` blocks in GitHub Actions YAML."""
    jobs: dict[str, dict[str, str]] = {}
    in_jobs = False
    current_job: str | None = None
    current_lines: list[str] = []

    def _flush() -> None:
        nonlocal current_job, current_lines
        if current_job is None:
            return
        body = "\n".join(current_lines)
        header = body.split("\n    steps:", 1)[0]
        jobs[current_job] = {"header": header, "body": body}
        current_job = None
        current_lines = []

    for line in workflow_text.splitlines():
        if re.match(r"^jobs:\s*(#.*)?$", line):
            in_jobs = True
            continue
        if in_jobs and line and not line[0].isspace() and not line.startswith("#"):
            _flush()
            in_jobs = False
            continue
        if not in_jobs:
            continue
        job_match = re.match(r"^  ([A-Za-z0-9_-]+):\s*(#.*)?$", line)
        if job_match:
            _flush()
            current_job = job_match.group(1)
            current_lines = [line]
            continue
        if current_job is not None:
            current_lines.append(line)

    _flush()
    return jobs


def _extract_job_if_condition(job_header: str) -> str:
    lines = job_header.splitlines()
    for idx, line in enumerate(lines):
        match = re.match(r"^    if:\s*(.*)$", line)
        if not match:
            continue
        first = match.group(1).strip()
        if first in (">-", ">", "|-", "|"):
            parts: list[str] = []
            for cont in lines[idx + 1 :]:
                if re.match(r"^      \S", cont):
                    parts.append(cont.strip())
                elif cont.strip() == "":
                    continue
                else:
                    break
            return " ".join(parts)
        return first
    return ""


def _verify_baseline_provenance(repo_root: Path, baseline_rel: str) -> list[str]:
    baseline_path = repo_root / baseline_rel
    if not baseline_path.is_file():
        return [f"CI references missing benchmark baseline: {baseline_rel}"]
    try:
        doc = json.loads(baseline_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return [f"invalid JSON in benchmark baseline {baseline_rel}: {exc}"]
    if not isinstance(doc, dict) or not isinstance(doc.get("metrics"), dict):
        return [f"benchmark baseline {baseline_rel} missing 'metrics' object"]

    errors: list[str] = []
    calibration = doc.get("calibration")
    if not isinstance(calibration, dict) or calibration.get("pure_release") is not True:
        errors.append(
            f"{baseline_rel} missing calibration metadata with pure_release=true"
        )
    env_text = str(doc.get("environment", ""))
    for pat in UNMEASURED_PROVENANCE_PATTERNS:
        if pat.search(env_text):
            errors.append(
                f"{baseline_rel}: environment contains unmeasured/debug marker {pat.pattern!r}"
            )

    for metric_id, entry in sorted(doc["metrics"].items()):
        if not isinstance(entry, dict):
            errors.append(f"{baseline_rel}: metric '{metric_id}' must be a JSON object")
            continue
        provenance = entry.get("provenance")
        if not isinstance(provenance, str) or not provenance.strip():
            errors.append(f"{baseline_rel}: metric '{metric_id}' missing measured provenance")
            continue
        for pat in UNMEASURED_PROVENANCE_PATTERNS:
            if pat.search(provenance):
                errors.append(
                    f"{baseline_rel}: metric '{metric_id}' has unmeasured/debug provenance "
                    f"matching {pat.pattern!r}"
                )
    return errors


def verify_benchmark_ci_parity(repo_root: Path) -> list[str]:
    """Ensure docs/benchmarks/README.md blocking claims match .github/workflows/ci.yml
    and that referenced baselines carry measured pure-release provenance."""
    readme_path = repo_root / BENCHMARK_README_REL
    ci_path = repo_root / CI_WORKFLOW_REL
    if not readme_path.is_file() or not ci_path.is_file():
        return []

    readme_text = readme_path.read_text(encoding="utf-8")
    claims_blocking = bool(re.search(r"\bblocking\b", readme_text, re.IGNORECASE))
    # Until hosted calibration lands, the page documents the hosted jobs as advisory; CI must
    # then say the same thing (continue-on-error: true on every benchmark job).
    claims_advisory = not claims_blocking and bool(
        re.search(r"\badvisory\b", readme_text, re.IGNORECASE)
    )
    if not claims_blocking and not claims_advisory:
        return []

    ci_text = ci_path.read_text(encoding="utf-8")
    jobs = _parse_workflow_jobs(ci_text)
    benchmark_jobs = {
        name: info for name, info in jobs.items() if name.startswith("benchmark")
    }
    errors: list[str] = []
    if not benchmark_jobs:
        mode = "blocking" if claims_blocking else "advisory"
        errors.append(
            f"{BENCHMARK_README_REL} claims {mode} benchmark enforcement, "
            f"but {CI_WORKFLOW_REL} defines no benchmark job"
        )
        return errors

    if claims_advisory:
        referenced_advisory: set[str] = set()
        for job_name, info in sorted(benchmark_jobs.items()):
            if not re.search(r"^\s*continue-on-error:\s*true\b", info["header"], re.MULTILINE):
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' lacks continue-on-error: true, "
                    f"contradicting the advisory status documented in {BENCHMARK_README_REL}"
                )
            for match in re.finditer(r"--baseline\s+([^\s'\"\\]+)", info["body"]):
                referenced_advisory.add(match.group(1))
        for baseline_rel in sorted(referenced_advisory):
            errors.extend(_verify_baseline_provenance(repo_root, baseline_rel))
        release_baseline_rel = "docs/benchmarks/release-baseline.json"
        if (repo_root / release_baseline_rel).is_file():
            errors.extend(_verify_baseline_provenance(repo_root, release_baseline_rel))
        return errors

    has_unlabeled_pr_job = False
    has_full_main_and_release_job = False
    referenced_baselines: set[str] = set()

    for job_name, info in sorted(benchmark_jobs.items()):
        header = info["header"]
        body = info["body"]
        if re.search(r"^\s*continue-on-error:\s*true\b", body, re.MULTILINE):
            errors.append(
                f"{CI_WORKFLOW_REL} job '{job_name}' sets continue-on-error: true, "
                f"contradicting blocking enforcement in {BENCHMARK_README_REL}"
            )
        if_cond = _extract_job_if_condition(header)
        is_pr_job = "pull_request" in if_cond
        gates_on_label = "labels" in if_cond or "run-benchmarks" in if_cond
        if is_pr_job and not gates_on_label:
            has_unlabeled_pr_job = True
        if "refs/heads/main" in if_cond and "workflow_call" in if_cond:
            has_full_main_and_release_job = True
        for match in re.finditer(r"--baseline\s+([^\s'\"\\]+)", body):
            referenced_baselines.add(match.group(1))

    if not has_unlabeled_pr_job:
        errors.append(
            f"{CI_WORKFLOW_REL} has no blocking pull_request benchmark job without an opt-in "
            f"label gate, contradicting {BENCHMARK_README_REL}"
        )
    if not has_full_main_and_release_job:
        errors.append(
            f"{CI_WORKFLOW_REL} has no blocking full benchmark job covering main pushes and "
            f"workflow_call, contradicting {BENCHMARK_README_REL}"
        )

    for baseline_rel in sorted(referenced_baselines):
        errors.extend(_verify_baseline_provenance(repo_root, baseline_rel))

    release_baseline_rel = "docs/benchmarks/release-baseline.json"
    if (repo_root / release_baseline_rel).is_file():
        errors.extend(_verify_baseline_provenance(repo_root, release_baseline_rel))

    return errors


def verify_repo(
    repo_root: Path,
    release_tag: str | None = None,
    *,
    claims_path: Path | None = None,
    report_path: Path | None = None,
    expected_commit: str | None = None,
) -> list[str]:
    errors: list[str] = []
    if claims_path is not None:
        resolved_claims = claims_path if claims_path.is_absolute() else (repo_root / claims_path)
        claims_label: str | Path = claims_path
    else:
        resolved_claims = repo_root / CLAIMS_REL
        claims_label = CLAIMS_REL

    resolved_report: Path | None = None
    if report_path is not None:
        resolved_report = report_path if report_path.is_absolute() else (repo_root / report_path)

    if not resolved_claims.is_file():
        errors.append(f"missing claims contract: {claims_label}")
        return errors

    try:
        claims = json.loads(resolved_claims.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        errors.append(f"invalid JSON in {claims_label}: {exc}")
        return errors

    if not isinstance(claims, dict):
        errors.append(f"{claims_label} top-level value must be a JSON object")
        return errors

    release_verification = resolved_report is not None or expected_commit is not None
    errors.extend(
        validate_claims_schema(
            claims,
            release_tag=release_tag,
            expected_commit=expected_commit,
            report_path=resolved_report,
        )
    )
    errors.extend(
        verify_benchmark_parity(
            repo_root,
            claims,
            allow_provisional=not release_verification,
            claims_label=claims_label,
        )
    )
    errors.extend(verify_requires_model_parity(repo_root, claims))
    errors.extend(verify_capabilities_agreement(repo_root, claims))
    errors.extend(verify_docs(repo_root, claims=claims))
    errors.extend(verify_benchmark_ci_parity(repo_root))
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify DevType doc claims and devtype-claims.json")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--release-tag", default=None, help="Require devtype-claims.json to match this tag")
    parser.add_argument(
        "--claims-path",
        type=Path,
        default=None,
        help="Path to devtype-claims.json to verify (defaults to <repo-root>/docs/benchmarks/devtype-claims.json)",
    )
    parser.add_argument(
        "--report-path",
        type=Path,
        default=None,
        help="Path to benchmark-report.json to verify reportSha256, git_sha, and full release metric parity",
    )
    parser.add_argument(
        "--expected-commit",
        default=None,
        help="Require claims commit and benchmarks.provenance.gitSha to match this exact git SHA",
    )
    args = parser.parse_args(argv)

    claims_path = args.claims_path.resolve() if args.claims_path is not None else None
    report_path = args.report_path.resolve() if args.report_path is not None else None

    errors = verify_repo(
        args.repo_root.resolve(),
        release_tag=args.release_tag,
        claims_path=claims_path,
        report_path=report_path,
        expected_commit=args.expected_commit,
    )
    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    claims_display = args.claims_path if args.claims_path is not None else CLAIMS_REL
    suffix = f" for release {args.release_tag}" if args.release_tag else ""
    print(f"verified doc claims and {claims_display}{suffix}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
