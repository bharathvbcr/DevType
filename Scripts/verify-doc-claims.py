#!/usr/bin/env python3
"""Verify docs/benchmarks/devtype-claims.json parity and block retired unmeasured claims."""

from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import re
import subprocess
import sys
from pathlib import Path

CLAIMS_REL = Path("docs/benchmarks/devtype-claims.json")
BENCHMARK_REPORT_REL = Path("docs/benchmarks/benchmark-report.json")
REQUIRES_MODEL_REL = Path("Sources/ExpanderEngine/AI/AITransformKind.swift")
CAPABILITIES_REL = Path("docs/capabilities.json")
CASK_REL = Path("Casks/devtype.rb")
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
    (
        re.compile(
            r"Inline\s+`?%key:`?\s+macros\s+are\s+refused\s+instead\s+of\s+pressed\s+at\s+the\s+end"
            r"|Only\s+`?%key:`?\s+macros\s+at\s+the\s+very\s+end\s+of\s+a\s+snippet\s+are\s+pressed",
            re.IGNORECASE,
        ),
        "Contradicted by TextInjectionPipeline and MACRO_REFERENCE.md: typed expansions run inline %key: macros in order; only secrets and secure clipboard paste refuse inline keys",
    ),
    (
        re.compile(
            r"moving\s+the\s+library\s+is\s+not\s+a\s+portable\s+secret\s+backup"
            r"|Secret\s+keys\s+are\s+device-only;\s+moving\s+the\s+library",
            re.IGNORECASE,
        ),
        "Contradicted by SecretSyncVault.swift and SnippetStore+Relocation.swift: opt-in passphrase-encrypted secrets.syncvault sync is supported and preserved when moving a .devtype package",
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


def _semver_tuple(ver: str) -> tuple[int, int, int]:
    major, minor, patch = ver.split(".")
    return (int(major), int(minor), int(patch))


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

    published_version = claims.get("publishedVersion")
    next_version = claims.get("nextVersion")
    tag = claims.get("tag")
    valid_published = isinstance(published_version, str) and bool(
        re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", published_version)
    )
    if not valid_published:
        errors.append(f"publishedVersion must be strict SemVer MAJOR.MINOR.PATCH (got {published_version!r})")

    valid_next = False
    if next_version is not None:
        if not isinstance(next_version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", next_version):
            errors.append(f"nextVersion must be strict SemVer MAJOR.MINOR.PATCH or null (got {next_version!r})")
        else:
            valid_next = True
            if valid_published and _semver_tuple(next_version) <= _semver_tuple(published_version):
                errors.append(
                    f"nextVersion '{next_version}' must be greater than publishedVersion '{published_version}'"
                )

    if not isinstance(tag, str) or not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        errors.append(f"tag must be strict SemVer vMAJOR.MINOR.PATCH (got {tag!r})")
    elif valid_published and tag != f"v{published_version}":
        errors.append(f"tag '{tag}' does not match publishedVersion '{published_version}'")

    if release_tag is not None:
        allowed_tags: list[str] = []
        if valid_published:
            allowed_tags.append(f"v{published_version}")
        if valid_next:
            allowed_tags.append(f"v{next_version}")
        if allowed_tags and release_tag not in allowed_tags:
            errors.append(
                f"devtype-claims.json publishedVersion/nextVersion ({', '.join(allowed_tags)}) "
                f"does not match release tag '{release_tag}'"
            )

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
    """devtype-claims.json and docs/capabilities.json both track publishedVersion and
    nextVersion. Require them to agree on every run so a manifest bump without regenerated
    claims (or the reverse) fails before anyone tags."""
    manifest_path = repo_root / CAPABILITIES_REL
    if not manifest_path.is_file():
        return []
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return [f"invalid JSON in {CAPABILITIES_REL}: {exc}"]
    if not isinstance(manifest, dict):
        return [f"{CAPABILITIES_REL} top-level value must be a JSON object"]
    errors: list[str] = []
    for field in ("publishedVersion", "nextVersion"):
        if claims.get(field) != manifest.get(field):
            errors.append(
                f"{CLAIMS_REL} {field} {claims.get(field)!r} disagrees with "
                f"{CAPABILITIES_REL} {field} {manifest.get(field)!r}; regenerate the claims with "
                "DEVTYPE_BENCH=1 ./Scripts/ci-local.sh"
            )
    caps = claims.get("capabilities")
    caps_dict = caps if isinstance(caps, dict) else {}
    for section in ("updates", "releaseSigning"):
        if section in manifest and caps_dict.get(section) != manifest[section]:
            errors.append(
                f"{CLAIMS_REL} capabilities.{section} disagrees with {CAPABILITIES_REL} {section}"
            )
    return errors


def verify_published_version_parity(
    repo_root: Path,
    claims: dict,
    release_tag: str | None = None,
) -> list[str]:
    """Fail unconditionally when Casks/devtype.rb, the latest local published git tag,
    or publishedVersion diverge."""
    errors: list[str] = []
    published_version = claims.get("publishedVersion")
    next_version = claims.get("nextVersion")
    if not isinstance(published_version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", published_version):
        return errors

    latest_published_tag = ""
    if (repo_root / ".git").exists():
        result = subprocess.run(
            ["git", "tag", "--merged", "HEAD", "--sort=-v:refname", "v[0-9]*.[0-9]*.[0-9]*"],
            cwd=repo_root,
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode == 0:
            in_flight_tag = (
                release_tag
                if (release_tag is not None and isinstance(next_version, str) and release_tag == f"v{next_version}")
                else ""
            )
            tags = [
                line.strip()
                for line in result.stdout.splitlines()
                if re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", line.strip()) and line.strip() != in_flight_tag
            ]
            if tags:
                latest_published_tag = tags[0]

    if latest_published_tag and published_version != latest_published_tag[1:]:
        errors.append(
            f"{CLAIMS_REL} publishedVersion '{published_version}' does not match "
            f"latest reachable release tag '{latest_published_tag}'"
        )

    cask_path = repo_root / CASK_REL
    if cask_path.is_file():
        cask_text = cask_path.read_text(encoding="utf-8")
        cask_match = re.search(r'^\s*version\s+"(\d+\.\d+\.\d+)"\s*$', cask_text, re.MULTILINE)
        if not cask_match:
            errors.append(f"{CASK_REL}: missing or invalid SemVer version stanza")
        else:
            cask_version = cask_match.group(1)
            if cask_version != published_version:
                errors.append(
                    f"{CASK_REL} version '{cask_version}' does not match "
                    f"{CLAIMS_REL} publishedVersion '{published_version}'"
                )
            if latest_published_tag and cask_version != latest_published_tag[1:]:
                errors.append(
                    f"{CASK_REL} version '{cask_version}' does not match "
                    f"latest reachable release tag '{latest_published_tag}'"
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
    release_tag: str | None = None,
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

    # Release-baseline rows marked "provisional" are exempted only outside release verification:
    # under --release-tag (committed release-prep claims) or with an explicit report/expected
    # commit (claims generated by the release job), every baseline metric and suite must be
    # present in the published claims.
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
    if allow_provisional and release_tag is None and isinstance(baseline_rows, dict):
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

    current_release_docs: set[str] = set()
    if isinstance(claims, dict):
        if isinstance(claims.get("tag"), str):
            current_release_docs.add(f"docs/releases/{claims['tag']}.md")
        if isinstance(claims.get("nextVersion"), str):
            current_release_docs.add(f"docs/releases/v{claims['nextVersion']}.md")
    patterns = resolve_doc_patterns(claims)
    for path in doc_paths:
        rel = path.relative_to(repo_root)
        rel_str = rel.as_posix()
        is_historical_release = rel_str.startswith("docs/releases/") and rel_str not in current_release_docs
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


# Provenance every baseline must carry once the full main/release gate is blocking.
FULL_CALIBRATION_FIELDS = (
    "git_sha",
    "xcode_version",
    "macos_version",
)
# Hosted baselines referenced by a blocking CI job must also link the calibrating run.
REQUIRED_BLOCKING_HOSTED_CALIBRATION_FIELDS = FULL_CALIBRATION_FIELDS + ("workflow_run_url",)


def _verify_baseline_provenance(
    repo_root: Path,
    baseline_rel: str,
    *,
    required_calibration_fields: tuple[str, ...] = (),
    forbid_provisional: bool = False,
    forbid_provisional_suites: frozenset[str] = frozenset(),
) -> list[str]:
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
    else:
        for field in required_calibration_fields:
            value = calibration.get(field)
            if (
                not isinstance(value, str)
                or not value.strip()
                or value.strip().lower() == "unknown"
            ):
                errors.append(
                    f"{baseline_rel}: blocking calibration missing non-empty '{field}' "
                    f"(full calibration provenance field calibration.{field})"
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
        suite = entry.get("suite")
        if entry.get("provisional") is True and (
            forbid_provisional or (isinstance(suite, str) and suite in forbid_provisional_suites)
        ):
            errors.append(
                f"{baseline_rel}: metric '{metric_id}' must not be marked provisional in blocking "
                f"mode (still marked provisional: true)"
            )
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


def _extract_pr_suites_from_runner(run_benchmarks_path: Path) -> set[str]:
    text = run_benchmarks_path.read_text(encoding="utf-8")
    match = re.search(
        r"^pr_suites\s*=\s*\{(?P<body>[^}]*)\}", text, flags=re.DOTALL | re.MULTILINE
    )
    if not match:
        return set()
    return set(re.findall(r'"([^"]+)"', match.group("body")))


def _extract_routed_extended_suites(router_path: Path) -> set[str]:
    text = router_path.read_text(encoding="utf-8")
    match = re.search(
        r"^EXTENDED_SUITES\s*(?::[^=]+)?=\s*\((?P<body>[^)]*)\)",
        text,
        flags=re.DOTALL | re.MULTILINE,
    )
    if not match:
        return set()
    return set(re.findall(r'"([^"]+)"', match.group("body")))


def _verify_benchmark_doc_counts(
    repo_root: Path, readme_text: str, ci_text: str
) -> list[str]:
    """Validate suite, metric, and provisional counts in docs/benchmarks/README.md and ci.yml."""
    errors: list[str] = []
    hosted_path = repo_root / "docs/benchmarks/hosted-macos-26-baseline.json"
    if not hosted_path.is_file():
        return errors
    try:
        hosted_doc = json.loads(hosted_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError:
        return errors
    metrics = hosted_doc.get("metrics")
    if not isinstance(metrics, dict) or not metrics:
        return errors

    actual_total_metrics = len(metrics)
    actual_full_suites = {
        str(entry.get("suite"))
        for entry in metrics.values()
        if isinstance(entry, dict) and entry.get("suite")
    }
    actual_full_suite_count = len(actual_full_suites)
    actual_provisional_count = sum(
        1 for entry in metrics.values() if isinstance(entry, dict) and entry.get("provisional") is True
    )

    run_benchmarks_path = repo_root / RUN_BENCHMARKS_REL
    actual_pr_suites = (
        _extract_pr_suites_from_runner(run_benchmarks_path)
        if run_benchmarks_path.is_file()
        else set()
    )
    actual_extended_suites = actual_full_suites - actual_pr_suites if actual_pr_suites else set()

    if actual_pr_suites:
        for match in re.finditer(
            r"\b(\d+)\s+deterministic\s+hot-path\s+suites\b", readme_text, re.IGNORECASE
        ):
            claimed = int(match.group(1))
            if claimed != len(actual_pr_suites):
                errors.append(
                    f"{BENCHMARK_README_REL} claims {claimed} deterministic hot-path suites, "
                    f"but {RUN_BENCHMARKS_REL} defines {len(actual_pr_suites)} PR suites"
                )
        for match in re.finditer(
            r"\b(\d+)\s+extended\s+(?:path-routed\s+)?suites\b", readme_text, re.IGNORECASE
        ):
            claimed = int(match.group(1))
            if claimed != len(actual_extended_suites):
                errors.append(
                    f"{BENCHMARK_README_REL} claims {claimed} extended suites, "
                    f"but hosted-macos-26-baseline.json has {len(actual_extended_suites)} full-only suites"
                )

    for match in re.finditer(
        r"\ball\s+(\d+)\s+(?:benchmark\s+)?suites\b", readme_text, re.IGNORECASE
    ):
        claimed = int(match.group(1))
        if claimed != actual_full_suite_count:
            errors.append(
                f"{BENCHMARK_README_REL} claims all {claimed} suites, "
                f"but hosted-macos-26-baseline.json defines {actual_full_suite_count} suites"
            )

    for match in re.finditer(
        r"\b(\d+)\s+metrics\s+total\b|\((\d+)\s+today\s+across\s+(\d+)\s+suites\)",
        readme_text,
        re.IGNORECASE,
    ):
        if match.group(1) is not None:
            claimed_metrics = int(match.group(1))
            if claimed_metrics != actual_total_metrics:
                errors.append(
                    f"{BENCHMARK_README_REL} claims {claimed_metrics} metrics total, "
                    f"but hosted-macos-26-baseline.json defines {actual_total_metrics} metrics"
                )
        else:
            claimed_metrics = int(match.group(2))
            claimed_suites = int(match.group(3))
            if claimed_metrics != actual_total_metrics:
                errors.append(
                    f"{BENCHMARK_README_REL} claims {claimed_metrics} metrics, "
                    f"but hosted-macos-26-baseline.json defines {actual_total_metrics} metrics"
                )
            if claimed_suites != actual_full_suite_count:
                errors.append(
                    f"{BENCHMARK_README_REL} claims {claimed_suites} suites, "
                    f"but hosted-macos-26-baseline.json defines {actual_full_suite_count} suites"
                )

    for match in re.finditer(r"\b(\d+)\s+provisional\s+rows\b", readme_text, re.IGNORECASE):
        claimed_prov = int(match.group(1))
        if claimed_prov != actual_provisional_count:
            errors.append(
                f"{BENCHMARK_README_REL} claims {claimed_prov} provisional rows, "
                f"but hosted-macos-26-baseline.json has {actual_provisional_count} provisional rows"
            )

    for match in re.finditer(r"Full\s+(\d+)-suite\s+release\s+benchmark\s+gate", ci_text):
        claimed_ci_suites = int(match.group(1))
        if claimed_ci_suites != actual_full_suite_count:
            errors.append(
                f"{CI_WORKFLOW_REL} comment claims Full {claimed_ci_suites}-suite gate, "
                f"but hosted-macos-26-baseline.json defines {actual_full_suite_count} suites"
            )

    router_path = repo_root / "Scripts/route-benchmark-suites.py"
    if router_path.is_file() and actual_extended_suites:
        routed_suites = _extract_routed_extended_suites(router_path)
        if routed_suites != actual_extended_suites:
            missing = sorted(actual_extended_suites - routed_suites)
            extra = sorted(routed_suites - actual_extended_suites)
            errors.append(
                f"Scripts/route-benchmark-suites.py EXTENDED_SUITES drift vs full-only suites "
                f"(missing={missing}, extra={extra})"
            )

    return errors


def verify_benchmark_ci_parity(repo_root: Path) -> list[str]:
    """Ensure docs/benchmarks/README.md blocking, paired-PR, path-router, and count claims match
    .github/workflows/ci.yml and that referenced baselines carry measured pure-release
    provenance (plus full calibration provenance and zero provisional rows when blocking)."""
    readme_path = repo_root / BENCHMARK_README_REL
    ci_path = repo_root / CI_WORKFLOW_REL
    if not readme_path.is_file() or not ci_path.is_file():
        return []

    readme_text = readme_path.read_text(encoding="utf-8")
    claims_blocking = bool(re.search(r"\bblocking\b", readme_text, re.IGNORECASE))
    claims_advisory = bool(re.search(r"\badvisory\b", readme_text, re.IGNORECASE))
    if not claims_blocking and not claims_advisory:
        return []

    full_is_advisory = (not claims_blocking and claims_advisory) or bool(
        re.search(
            r"Full\s+`?main`?\s*&\s*release\s+gate\s*\([^)]*\badvisory\b",
            readme_text,
            re.IGNORECASE,
        )
    )
    pr_is_blocking = claims_blocking
    full_is_blocking = claims_blocking and not full_is_advisory
    markdown_is_advisory = bool(
        re.search(
            r"Markdown\s*(?:&|and)\s*Mermaid\s+gate\s*\(\s*advisory\b",
            readme_text,
            re.IGNORECASE,
        )
    )
    claims_paired_pr = bool(
        re.search(
            r"--compare-base-ref|\bpaired\s+base-(?:vs|versus)-head\b",
            readme_text,
            re.IGNORECASE,
        )
    )
    claims_routed_extended = bool(
        re.search(
            r"\bbenchmark-pr-extended\b|\bpath-routed\s+extended\s+PR\s+shard\b",
            readme_text,
            re.IGNORECASE,
        )
    )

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

    if not pr_is_blocking and full_is_advisory:
        referenced_advisory: set[str] = set()
        for job_name, info in sorted(benchmark_jobs.items()):
            if job_name.endswith("-history") or job_name in ("benchmark-pr-filter", "benchmark-pr-extended-gate"):
                continue
            has_continue_on_error = bool(
                re.search(r"^\s*continue-on-error:\s*true\b", info["header"], re.MULTILINE)
            )
            if job_name == "benchmark-markdown":
                if has_continue_on_error:
                    errors.append(
                        f"{CI_WORKFLOW_REL} job '{job_name}' sets continue-on-error: true, "
                        f"contradicting the enforced Markdown benchmark gate"
                    )
            elif not has_continue_on_error:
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
    has_paired_pr_job = False
    has_full_main_and_release_job = False
    has_extended_filter_job = False
    has_extended_shard_job = False
    has_extended_gate_job = False
    referenced_baselines: set[str] = set()
    markdown_referenced_baselines: set[str] = set()

    for job_name, info in sorted(benchmark_jobs.items()):
        header = info["header"]
        body = info["body"]
        has_coe = bool(re.search(r"^\s*continue-on-error:\s*true\b", body, re.MULTILINE))
        has_header_coe = bool(re.search(r"^\s*continue-on-error:\s*true\b", header, re.MULTILINE))
        if_cond = _extract_job_if_condition(header)
        is_pr_job = "pull_request" in if_cond
        gates_on_label = "labels" in if_cond or "run-benchmarks" in if_cond
        is_full_job = "refs/heads/main" in if_cond and "workflow_call" in if_cond
        uses_paired_base = "--compare-base-ref" in body
        uses_suites_flag = bool(re.search(r"--suites[\s=]+", body))
        is_markdown_job = bool(re.search(r"--tier[\s=]+markdown\b", body))
        is_history_job = job_name.endswith("-history")

        if is_history_job:
            # Trend archiving is bookkeeping on main and must remain continue-on-error: true.
            if not has_header_coe:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' lacks continue-on-error: true "
                    f"(history archiving must not block main)"
                )
            continue

        if job_name == "benchmark-pr-filter":
            has_extended_filter_job = True
            if "route-benchmark-suites.py" not in body:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' must invoke Scripts/route-benchmark-suites.py"
                )
            continue

        if job_name == "benchmark-pr-extended-gate":
            has_extended_gate_job = True
            if "always()" not in if_cond:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' must use always() so skipped shards do not block merges"
                )
            continue

        if job_name == "benchmark-pr-extended":
            has_extended_shard_job = True
            if has_coe:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' sets continue-on-error: true, "
                    f"contradicting blocking enforcement in {BENCHMARK_README_REL}"
                )
            if not uses_paired_base:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' lacks --compare-base-ref, "
                    f"contradicting paired PR shard enforcement in {BENCHMARK_README_REL}"
                )
            if not uses_suites_flag:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' lacks --suites, "
                    f"contradicting path-routed shard execution in {BENCHMARK_README_REL}"
                )
        elif is_markdown_job:
            # The Markdown benchmark gate is enforced (blocking) without continue-on-error: true.
            if uses_paired_base:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' must not pass --compare-base-ref "
                    f"on the Markdown benchmark tier"
                )
            if markdown_is_advisory:
                errors.append(
                    f"{BENCHMARK_README_REL} documents the Markdown & Mermaid gate as advisory, "
                    f"contradicting the enforced Markdown benchmark gate"
                )
            if has_coe:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' sets continue-on-error: true, "
                    f"contradicting the enforced Markdown benchmark gate"
                )
            for match in re.finditer(r"--baseline\s+([^\s'\"\\]+)", body):
                markdown_referenced_baselines.add(match.group(1))
        elif is_pr_job and not gates_on_label:
            has_unlabeled_pr_job = True
            if has_coe:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' sets continue-on-error: true, "
                    f"contradicting blocking enforcement in {BENCHMARK_README_REL}"
                )
            if uses_paired_base:
                has_paired_pr_job = True
        elif is_full_job:
            has_full_main_and_release_job = True
            if uses_paired_base:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' must not pass --compare-base-ref "
                    f"on main pushes or workflow_call releases"
                )
            if full_is_blocking and has_coe:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' sets continue-on-error: true, "
                    f"contradicting blocking enforcement in {BENCHMARK_README_REL}"
                )
            elif full_is_advisory and not has_header_coe:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' lacks continue-on-error: true, "
                    f"contradicting the advisory status documented in {BENCHMARK_README_REL}"
                )
        else:
            if full_is_blocking and has_coe:
                errors.append(
                    f"{CI_WORKFLOW_REL} job '{job_name}' sets continue-on-error: true, "
                    f"contradicting blocking enforcement in {BENCHMARK_README_REL}"
                )

        for match in re.finditer(r"--baseline\s+([^\s'\"\\]+)", body):
            referenced_baselines.add(match.group(1))

    if not has_unlabeled_pr_job:
        errors.append(
            f"{CI_WORKFLOW_REL} has no blocking pull_request benchmark job without an opt-in "
            f"label gate, contradicting {BENCHMARK_README_REL}"
        )
    if claims_paired_pr and not has_paired_pr_job:
        errors.append(
            f"{CI_WORKFLOW_REL} pull_request benchmark job lacks --compare-base-ref, "
            f"contradicting paired PR comparison documented in {BENCHMARK_README_REL}"
        )
    if claims_routed_extended:
        if not has_extended_filter_job:
            errors.append(
                f"{CI_WORKFLOW_REL} lacks benchmark-pr-filter job, contradicting {BENCHMARK_README_REL}"
            )
        if not has_extended_shard_job:
            errors.append(
                f"{CI_WORKFLOW_REL} lacks benchmark-pr-extended job, contradicting {BENCHMARK_README_REL}"
            )
        if not has_extended_gate_job:
            errors.append(
                f"{CI_WORKFLOW_REL} lacks benchmark-pr-extended-gate aggregator job, "
                f"contradicting {BENCHMARK_README_REL}"
            )
    if not has_full_main_and_release_job:
        errors.append(
            f"{CI_WORKFLOW_REL} has no full benchmark job covering main pushes and "
            f"workflow_call, contradicting {BENCHMARK_README_REL}"
        )

    errors.extend(_verify_benchmark_doc_counts(repo_root, readme_text, ci_text))

    for baseline_rel in sorted(referenced_baselines):
        forbid_suites = (
            frozenset({"MarkdownCompilerBenchmarkTests"})
            if baseline_rel in markdown_referenced_baselines
            else frozenset()
        )
        errors.extend(
            _verify_baseline_provenance(
                repo_root,
                baseline_rel,
                required_calibration_fields=(
                    REQUIRED_BLOCKING_HOSTED_CALIBRATION_FIELDS if full_is_blocking else ()
                ),
                forbid_provisional=full_is_blocking,
                forbid_provisional_suites=forbid_suites,
            )
        )

    release_baseline_rel = "docs/benchmarks/release-baseline.json"
    if (repo_root / release_baseline_rel).is_file():
        errors.extend(
            _verify_baseline_provenance(
                repo_root,
                release_baseline_rel,
                required_calibration_fields=FULL_CALIBRATION_FIELDS if full_is_blocking else (),
                forbid_provisional=full_is_blocking,
            )
        )

    return errors


def verify_release_benchmark_freshness(
    repo_root: Path,
    claims: dict,
    release_tag: str,
    *,
    report_path: Path | None = None,
) -> list[str]:
    """Fail-closed release checks for benchmark-report.json integrity and commit freshness.

    report_path is the report the claims were generated from (the release job's artifact);
    it defaults to the committed docs/benchmarks/benchmark-report.json."""
    errors: list[str] = []
    benchmarks = claims.get("benchmarks")
    provenance = benchmarks.get("provenance") if isinstance(benchmarks, dict) else None
    if not isinstance(provenance, dict):
        return errors

    commit = claims.get("commit")
    prov_sha = provenance.get("gitSha")
    report_sha = provenance.get("reportSha256")

    if isinstance(commit, str) and isinstance(prov_sha, str) and commit.lower() != prov_sha.lower():
        errors.append(
            f"{CLAIMS_REL} commit ({commit}) does not match benchmarks.provenance.gitSha ({prov_sha})"
        )

    report_label: str | Path = BENCHMARK_REPORT_REL if report_path is None else report_path
    if report_path is None:
        report_path = repo_root / BENCHMARK_REPORT_REL
    if not report_path.is_file():
        errors.append(f"missing required benchmark report for release {release_tag}: {report_label}")
    else:
        raw_bytes = report_path.read_bytes()
        if not raw_bytes:
            errors.append(f"benchmark report is empty: {report_label}")
        else:
            actual_sha = hashlib.sha256(raw_bytes).hexdigest()
            if isinstance(report_sha, str) and actual_sha != report_sha.lower():
                errors.append(
                    f"{CLAIMS_REL} benchmarks.provenance.reportSha256 ({report_sha}) does not match "
                    f"SHA-256 of {report_label} ({actual_sha})"
                )
            try:
                report_doc = json.loads(raw_bytes.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                errors.append(f"invalid JSON in {report_label}: {exc}")
            else:
                if not isinstance(report_doc, dict):
                    errors.append(f"{report_label} top-level value must be a JSON object")
                else:
                    if report_doc.get("configuration") != "release":
                        errors.append(
                            f"{report_label} must be a release-configuration run "
                            f"(got {report_doc.get('configuration')!r})"
                        )
                    report_git_sha = report_doc.get("git_sha")
                    if (
                        isinstance(report_git_sha, str)
                        and isinstance(prov_sha, str)
                        and report_git_sha.lower() != prov_sha.lower()
                    ):
                        errors.append(
                            f"{report_label} git_sha ({report_git_sha}) does not match "
                            f"benchmarks.provenance.gitSha ({prov_sha})"
                        )

    if isinstance(prov_sha, str) and re.fullmatch(r"[0-9a-f]{7,40}", prov_sha):
        git_check = subprocess.run(
            ["git", "rev-parse", "--git-dir"],
            cwd=repo_root,
            capture_output=True,
            text=True,
            check=False,
        )
        if git_check.returncode == 0:
            rev_check = subprocess.run(
                ["git", "rev-parse", "--verify", f"{prov_sha}^{{commit}}"],
                cwd=repo_root,
                capture_output=True,
                text=True,
                check=False,
            )
            if rev_check.returncode != 0:
                errors.append(
                    f"{CLAIMS_REL} benchmarks.provenance.gitSha ({prov_sha}) does not resolve to a commit in repository"
                )
            else:
                ancestor_check = subprocess.run(
                    ["git", "merge-base", "--is-ancestor", prov_sha, "HEAD"],
                    cwd=repo_root,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if ancestor_check.returncode != 0:
                    errors.append(
                        f"{CLAIMS_REL} benchmarks.provenance.gitSha ({prov_sha}) is not an ancestor of HEAD"
                    )
                else:
                    diff_check = subprocess.run(
                        ["git", "diff", "--name-only", prov_sha, "--", "Sources/", "Tests/", "Package.swift"],
                        cwd=repo_root,
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    if diff_check.returncode != 0:
                        errors.append(
                            f"failed to diff Sources/, Tests/, and Package.swift against {prov_sha}: "
                            f"{diff_check.stderr.strip()}"
                        )
                    else:
                        changed_files = [line.strip() for line in diff_check.stdout.splitlines() if line.strip()]
                        untracked_check = subprocess.run(
                            [
                                "git",
                                "ls-files",
                                "--others",
                                "--exclude-standard",
                                "--",
                                "Sources/",
                                "Tests/",
                                "Package.swift",
                            ],
                            cwd=repo_root,
                            capture_output=True,
                            text=True,
                            check=False,
                        )
                        if untracked_check.returncode == 0:
                            changed_files.extend(
                                line.strip() for line in untracked_check.stdout.splitlines() if line.strip()
                            )
                        if changed_files:
                            preview = ", ".join(changed_files[:5])
                            suffix = f" (+{len(changed_files) - 5} more)" if len(changed_files) > 5 else ""
                            errors.append(
                                f"code changed under Sources/, Tests/, or Package.swift after "
                                f"benchmarks.provenance.gitSha ({prov_sha[:12]}): {preview}{suffix}; "
                                f"run prepare-release.yml before tagging {release_tag}"
                            )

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
    errors.extend(verify_published_version_parity(repo_root, claims, release_tag=release_tag))
    errors.extend(
        verify_benchmark_parity(
            repo_root,
            claims,
            release_tag=release_tag,
            allow_provisional=not release_verification,
            claims_label=claims_label,
        )
    )
    if release_tag is not None:
        errors.extend(
            verify_release_benchmark_freshness(repo_root, claims, release_tag, report_path=resolved_report)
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
