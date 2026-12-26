#!/usr/bin/env python3
"""Assemble docs/benchmarks/devtype-claims.json from Swift source and the run-benchmarks.sh report."""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path

SCHEMA_VERSION = 2
DEFAULT_MIN_MACOS = "14.0"
DEFAULT_AI_MIN_MACOS = "26.0"
REQUIRES_MODEL_REL = Path("Sources/ExpanderEngine/AI/AITransformKind.swift")
DEFAULT_OUTPUT_REL = Path("docs/benchmarks/devtype-claims.json")
CAPABILITIES_REL = Path("docs/capabilities.json")

REQUIRED_MEASUREMENT_DOMAINS: tuple[str, ...] = (
    "microbenchmarks",
    "endToEndExpansionLatency",
    "memoryRss",
    "aiLatencyQuality",
    "dictationLatency",
)

# Canonical retired/unmeasured claim rules shared by DevType doc verification and
# Portfolio-VBCR copy tests. Every regex must stay compatible with both Python `re`
# and JavaScript `RegExp`.
CANONICAL_RETIRED_CLAIM_PATTERNS: list[dict[str, str]] = [
    {
        "id": "unmeasured-microseconds",
        "pattern": r"\bin microseconds\b",
        "flags": "i",
        "domain": "microbenchmarks",
        "reason": "Unmeasured latency claim; AIMarkdownStripper speedup is recorded in devtype-claims.json",
    },
    {
        "id": "zero-dropped-keystrokes",
        "pattern": r"\bzero dropped keystrokes\b",
        "flags": "i",
        "domain": "endToEndExpansionLatency",
        "reason": "Unmeasured absolute guarantee; describe bounded latency and buffering instead",
    },
    {
        "id": "zero-heap-allocations",
        "pattern": r"\bzero heap allocations\b",
        "flags": "i",
        "domain": "memoryRss",
        "reason": "Contradicted by AudioBufferPool.swift, which copies tap buffers into owned Data chunks",
    },
    {
        "id": "lock-free-ring-buffer-pool",
        "pattern": r"lock-free ring buffer pool\s*\(`AudioBufferPool`\)",
        "flags": "i",
        "domain": "capabilities",
        "reason": "Contradicted by AudioBufferPool.swift synchronization",
    },
    {
        "id": "instant-zero-clipboard-pollution",
        "pattern": r"Instant,\s*zero clipboard pollution",
        "flags": "i",
        "domain": "endToEndExpansionLatency",
        "reason": "Unmeasured 'Instant' claim; describe direct in-place AX replacement instead",
    },
    {
        "id": "totable-local-transform",
        "pattern": r"`toTable`\s+is available to the local transform",
        "flags": "i",
        "domain": "capabilities",
        "reason": "Contradicted by AITransformKind.requiresModel: toTable requires the on-device AI model",
    },
    {
        "id": "unqualified-1-57s-measured",
        "pattern": r"\(1\.57 s measured\)",
        "flags": "i",
        "domain": "microbenchmarks",
        "reason": "Unqualified synthetic test figure; specify the 1.5 s blocked-main test context",
    },
    {
        "id": "retired-permission-diagnostics-menu",
        "pattern": r"\bPermission Diagnostics\b",
        "flags": "i",
        "domain": "capabilities",
        "reason": "Retired menu item; use Status Menu -> Troubleshooting -> Diagnostics… or Permission Recovery…",
    },
    {
        "id": "retired-onboarding-verify-step",
        "pattern": r"(?:→|->)\s*Verify\s*(?:→|->)",
        "flags": "i",
        "domain": "capabilities",
        "reason": "Retired 5-step onboarding flow; PermissionOnboardingController.Step has 4 steps without Verify",
    },
    {
        "id": "retired-unnotarized-artifacts",
        "pattern": r"ad-hoc signed,\s*unnotarized artifacts",
        "flags": "i",
        "domain": "packaging",
        "reason": "Contradicted by .github/workflows/release.yml: official releases are Developer ID signed and Apple notarized",
    },
    {
        "id": "retired-no-update-install",
        "pattern": r"DevType never downloads or installs an update",
        "flags": "i",
        "domain": "capabilities",
        "reason": "Contradicted by UpdateFlow.swift: DevType supports user-confirmed, SHA-256 and notarization verified in-app updates",
    },
    {
        "id": "retired-auto-update-off-default",
        "pattern": r"Automatic update checks are off by default",
        "flags": "i",
        "domain": "capabilities",
        "reason": "Contradicted by UpdatePreferences.swift: automaticCheckEnabled defaults to true (opt-out)",
    },
    {
        "id": "retired-opt-in-update-check",
        "pattern": r"\bopt-in update check\b",
        "flags": "i",
        "domain": "capabilities",
        "reason": "Contradicted by UpdatePreferences.swift: automatic update checks are on by default (opt-out)",
    },
    {
        "id": "unmeasured-low-latency",
        "pattern": r"\b(?:ultra-)?low[- ]latency\b",
        "flags": "i",
        "domain": "endToEndExpansionLatency",
        "reason": "Unmeasured latency claim; end-to-end expansion and dictation latency are not yet measured in this contract",
    },
    {
        "id": "unmeasured-zero-latency",
        "pattern": r"\bzero[- ]latency\b",
        "flags": "i",
        "domain": "dictationLatency",
        "reason": "Unmeasured zero-latency claim; describe deterministic in-process execution instead",
    },
    {
        "id": "unmeasured-instant-claim",
        "pattern": r"\binstant (?:expand-on-match|expansion|offline availability|fuzzy search)\b",
        "flags": "i",
        "domain": "endToEndExpansionLatency",
        "reason": "Unmeasured 'instant' speed claim; describe the mechanism without unmeasured latency adjectives",
    },
    {
        "id": "unmeasured-fast-native",
        "pattern": r"\bfast,\s*(?:lightweight,\s*)?native\b",
        "flags": "i",
        "domain": "endToEndExpansionLatency",
        "reason": "Unmeasured speed/weight claim; describe DevType as a native macOS app without unmeasured speed adjectives",
    },
    {
        "id": "unsourced-60-120ms",
        "pattern": r"~?\s*60\s*[-–—]\s*120\s*ms",
        "flags": "i",
        "domain": "endToEndExpansionLatency",
        "reason": "Unsourced code comment figure (~60-120 ms), not a verified benchmark",
    },
    {
        "id": "unmeasured-120-wpm",
        "pattern": r"\b120\+\s*(?:wpm|words per minute)\b",
        "flags": "i",
        "domain": "endToEndExpansionLatency",
        "reason": "Unmeasured WPM throughput claim; DevType has no 120+ WPM throughput benchmark",
    },
    {
        "id": "contradicted-neural-engine-selection",
        "pattern": r"\bapple (?:silicon )?neural engine\b|\bon (?:the )?(?:apple )?neural engine\b",
        "flags": "i",
        "domain": "aiLatencyQuality",
        "reason": "macOS owns execution and hardware selection; DevType does not target or guarantee Apple Neural Engine execution",
    },
    {
        "id": "contradicted-o1-lookup",
        "pattern": r"\bO\(1\)\s+lookup\b",
        "flags": "i",
        "domain": "microbenchmarks",
        "reason": "Contradicted by AbbreviationMatcher.swift and CHANGELOG.md: parameterized (up to 128) and regex (up to 32) triggers scan after literal misses",
    },
    {
        "id": "unmeasured-sub-millisecond",
        "pattern": r"\bsub-millisecond\s+(?:expand|keyword|snippet)\b",
        "flags": "i",
        "domain": "endToEndExpansionLatency",
        "reason": "Unmeasured sub-millisecond expansion latency claim",
    },
    {
        "id": "contradicted-100-percent-offline",
        "pattern": r"\b100%\s+offline\b",
        "flags": "i",
        "domain": "capabilities",
        "reason": "Contradicted by README.md: optional Gemini dictation uploads audio after consent and update checks contact GitHub",
    },
    {
        "id": "contradicted-1-lookup",
        "pattern": r"\b1 lookup\b",
        "flags": "i",
        "domain": "microbenchmarks",
        "reason": "Contradicted by AbbreviationMatcher.swift: parameterized (up to 128) and regex (up to 32) triggers scan after literal misses",
    },
    {
        "id": "contradicted-costs-one-failed-lookup",
        "pattern": r"\bcosts one failed lookup\b",
        "flags": "i",
        "domain": "microbenchmarks",
        "reason": "Contradicted by AbbreviationMatcher.swift: non-matching keystrokes also evaluate compiled parameterized and regex triggers",
    },
    {
        "id": "unmeasured-never-stalls-keyboard",
        "pattern": r"\bnever stalls the system keyboard\b",
        "flags": "i",
        "domain": "endToEndExpansionLatency",
        "reason": "Unmeasured absolute guarantee; describe dedicated TapRunLoopThread isolation instead",
    },
    {
        "id": "retired-ad-hoc-not-notarized",
        "pattern": r"\bad-hoc signed and not notarized\b",
        "flags": "i",
        "domain": "packaging",
        "reason": "Contradicted by .github/workflows/release.yml: official releases are Developer ID signed and Apple notarized",
    },
    {
        "id": "unmeasured-realtime-dictation",
        "pattern": r"\b(?:thought revisions?|dictation|speech-to-text)\b[^.\n]*\bin real time\b|\bin real time\b[^.\n]*\b(?:dictation|speech-to-text|thought revisions?)\b",
        "flags": "i",
        "domain": "dictationLatency",
        "reason": "Unmeasured dictation latency claim; dictationLatency is not yet measured in this contract",
    },
    {
        "id": "retired-inline-key-refusal",
        "pattern": r"Inline\s+`?%key:`?\s+macros\s+are\s+refused\s+instead\s+of\s+pressed\s+at\s+the\s+end|Only\s+`?%key:`?\s+macros\s+at\s+the\s+very\s+end\s+of\s+a\s+snippet\s+are\s+pressed",
        "flags": "i",
        "domain": "capabilities",
        "reason": "Contradicted by TextInjectionPipeline and MACRO_REFERENCE.md: typed expansions run inline %key: macros in order; only secrets and secure clipboard paste refuse inline keys",
    },
    {
        "id": "retired-device-only-secret-backup",
        "pattern": r"moving\s+the\s+library\s+is\s+not\s+a\s+portable\s+secret\s+backup|Secret\s+keys\s+are\s+device-only;\s+moving\s+the\s+library",
        "flags": "i",
        "domain": "capabilities",
        "reason": "Contradicted by SecretSyncVault.swift and SnippetStore+Relocation.swift: opt-in passphrase-encrypted secrets.syncvault sync is supported and preserved when moving a .devtype package",
    },
]


def build_measurement_coverage(metrics: dict[str, dict]) -> dict[str, dict]:
    """Declare which measurement domains have verified metrics in this contract."""
    has_microbenchmarks = bool(metrics)
    has_dictation_finish_metrics = any(
        metric_id.startswith("voice_finish.") for metric_id in metrics
    )
    dictation_notes = (
        "Headless stop-to-insert voice finish pipeline and component benchmarks (voice_finish.*) "
        "are recorded in benchmarks.metrics; live microphone capture and external cloud ASR "
        "network latency remain excluded."
        if has_dictation_finish_metrics
        else "Headless stop-to-insert voice finish benchmarks (voice_finish.*) are not yet "
        "recorded in this contract; live microphone capture and external cloud ASR network "
        "latency remain excluded."
    )
    return {
        "microbenchmarks": {
            "measured": has_microbenchmarks,
            "source": "Scripts/run-benchmarks.sh" if has_microbenchmarks else None,
            "notes": "Release-mode XCTest microbenchmarks recorded in benchmarks.metrics.",
        },
        "endToEndExpansionLatency": {
            "measured": False,
            "source": None,
            "notes": "Live cross-app HID expansion latency awaits a verified self-hosted macOS GUI runner release artifact.",
        },
        "memoryRss": {
            "measured": False,
            "source": None,
            "notes": "No verified resident memory (RSS) measurement is recorded in this contract.",
        },
        "aiLatencyQuality": {
            "measured": False,
            "source": None,
            "notes": "Live Apple Foundation Models latency and quality evaluations are not recorded in this contract.",
        },
        "dictationLatency": {
            "measured": has_dictation_finish_metrics,
            "source": "Scripts/run-benchmarks.sh" if has_dictation_finish_metrics else None,
            "notes": dictation_notes,
        },
    }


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


def _semver_tuple(ver: str) -> tuple[int, int, int]:
    major, minor, patch = ver.split(".")
    return (int(major), int(minor), int(patch))


def manifest_versions(repo_root: Path) -> tuple[str, str | None] | None:
    """Return (publishedVersion, nextVersion) declared in docs/capabilities.json, when present."""
    manifest = load_manifest(repo_root)
    if manifest is None:
        return None
    published = manifest.get("publishedVersion")
    if not isinstance(published, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", published):
        raise ValueError(f"{CAPABILITIES_REL} has no strict SemVer 'publishedVersion' (got {published!r})")
    next_version = manifest.get("nextVersion")
    if next_version is not None:
        if not isinstance(next_version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", next_version):
            raise ValueError(f"{CAPABILITIES_REL} has invalid 'nextVersion' (got {next_version!r})")
        if _semver_tuple(next_version) <= _semver_tuple(published):
            raise ValueError(
                f"{CAPABILITIES_REL} nextVersion '{next_version}' must be greater than "
                f"publishedVersion '{published}'"
            )
    return published, next_version


def resolve_version_metadata(
    repo_root: Path,
    explicit_tag: str | None,
    explicit_next_version: str | None = None,
) -> tuple[str, str, str | None]:
    """Return (tag, published_version, next_version) for the claims document.

    docs/capabilities.json tracks publishedVersion (live GitHub Release + Homebrew Cask)
    separately from nextVersion (unreleased target on main, or null). The claims document's
    `tag` always tracks `v{publishedVersion}` so unreleased tags are never advertised as live.
    """
    declared = manifest_versions(repo_root)
    if declared is not None:
        published, next_version = declared
        if explicit_next_version is not None:
            if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", explicit_next_version):
                raise ValueError(f"Next version '{explicit_next_version}' is not strict SemVer MAJOR.MINOR.PATCH")
            if explicit_next_version != next_version:
                raise ValueError(
                    f"Next version '{explicit_next_version}' disagrees with {CAPABILITIES_REL} "
                    f"nextVersion '{next_version}'"
                )
        if explicit_tag is not None:
            if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", explicit_tag):
                raise ValueError(f"Release tag '{explicit_tag}' is not strict SemVer vMAJOR.MINOR.PATCH")
            allowed_tags = {f"v{published}"}
            if next_version is not None:
                allowed_tags.add(f"v{next_version}")
            if explicit_tag not in allowed_tags:
                raise ValueError(
                    f"Release tag '{explicit_tag}' disagrees with {CAPABILITIES_REL} "
                    f"publishedVersion '{published}' / nextVersion {next_version!r}"
                )
        return f"v{published}", published, next_version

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
    published = tag[1:]
    next_version = explicit_next_version
    if next_version is not None:
        if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", next_version):
            raise ValueError(f"Next version '{next_version}' is not strict SemVer MAJOR.MINOR.PATCH")
        if _semver_tuple(next_version) <= _semver_tuple(published):
            raise ValueError(
                f"Next version '{next_version}' must be greater than publishedVersion '{published}'"
            )
    return tag, published, next_version


def load_benchmark_report(report_path: Path) -> tuple[dict[str, dict], dict, str | None]:
    """Read the JSON report written by Scripts/run-benchmarks.sh.

    Returns (metrics, provenance, recorded_date). The report is the one benchmark recording
    format: run-benchmarks.sh builds it from BenchmarkGate.recordMetric lines and
    check-benchmark-baseline.py gates on the same file, so the published claims are the
    numbers the gate passed, not a second recording.
    """
    raw_bytes = report_path.read_bytes()
    report_sha256 = hashlib.sha256(raw_bytes).hexdigest()
    report = json.loads(raw_bytes.decode("utf-8"))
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

    git_sha = report.get("git_sha")
    if not isinstance(git_sha, str) or not re.fullmatch(r"[0-9a-f]{7,40}", git_sha):
        raise ValueError(f"Benchmark report has invalid or missing git_sha: {git_sha!r}")

    executed_tests = report.get("executed_tests")
    if not isinstance(executed_tests, int) or isinstance(executed_tests, bool) or executed_tests <= 0:
        raise ValueError(f"Benchmark report has invalid executed_tests: {executed_tests!r}")

    suites = report.get("suites")
    if not isinstance(suites, list) or not suites or not all(isinstance(s, str) and s.strip() for s in suites):
        raise ValueError(f"Benchmark report has invalid or empty suites list: {suites!r}")

    generated = report.get("generated_at")
    if not isinstance(generated, str) or not re.fullmatch(
        r"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?Z", generated
    ):
        raise ValueError(f"Benchmark report has invalid generated_at timestamp: {generated!r}")

    recorded_date = generated[:10]
    provenance = {
        "gitSha": git_sha,
        "executedTests": executed_tests,
        "suites": sorted(set(suites)),
        "reportSha256": report_sha256,
        "recordedAt": generated,
    }
    return metrics, provenance, recorded_date


def build_claims_document(
    repo_root: Path,
    *,
    tag: str | None = None,
    next_version: str | None = None,
    commit: str | None = None,
    report_path: Path | None = None,
    existing_path: Path | None = None,
    recorded_date: str | None = None,
    generated_at: str | None = None,
    require_report: bool = False,
) -> dict:
    swift_path = repo_root / REQUIRES_MODEL_REL
    if not swift_path.is_file():
        raise FileNotFoundError(f"Missing required source file: {swift_path}")

    # Release detection is explicit (--require-report) so tests and local runs never change
    # behavior with an ambient DEVTYPE_RELEASE_TAG.
    if require_report and report_path is None:
        raise ValueError(
            "Release builds must supply --report from Scripts/run-benchmarks.sh; "
            "stale metric reuse from an existing devtype-claims.json is not allowed"
        )

    local_transforms, model_transforms = parse_requires_model(swift_path.read_text(encoding="utf-8"))
    resolved_tag, published_version, resolved_next_version = resolve_version_metadata(
        repo_root,
        tag,
        explicit_next_version=next_version,
    )
    metrics: dict[str, dict] = {}
    provenance: dict | None = None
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
        recorded, provenance, report_date = load_benchmark_report(report_path)
        metrics.update(recorded)
        measured_commit = provenance["gitSha"]
        resolved_recorded_date = recorded_date or report_date
    elif existing_path and existing_path.is_file():
        existing = json.loads(existing_path.read_text(encoding="utf-8"))
        existing_benchmarks = existing.get("benchmarks", {})
        if isinstance(existing_benchmarks.get("metrics"), dict):
            metrics.update(existing_benchmarks["metrics"])
        if isinstance(existing_benchmarks.get("provenance"), dict):
            provenance = existing_benchmarks["provenance"]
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
    if provenance is not None:
        benchmarks_block["provenance"] = provenance
    if live_gui_baseline is not None:
        benchmarks_block["liveGuiBaseline"] = live_gui_baseline

    return {
        "schemaVersion": SCHEMA_VERSION,
        "publishedVersion": published_version,
        "nextVersion": resolved_next_version,
        "tag": resolved_tag,
        "commit": resolved_commit,
        "generatedAt": now_iso,
        "minMacOS": DEFAULT_MIN_MACOS,
        "aiModelMinMacOS": DEFAULT_AI_MIN_MACOS,
        "capabilities": capabilities,
        "measurementCoverage": build_measurement_coverage(metrics),
        "retiredClaimPatterns": [dict(entry) for entry in CANONICAL_RETIRED_CLAIM_PATTERNS],
        "benchmarks": benchmarks_block,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Emit docs/benchmarks/devtype-claims.json")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--report", type=Path, default=None, help="JSON report written by Scripts/run-benchmarks.sh")
    parser.add_argument("--output", type=Path, default=None, help="Destination JSON path")
    parser.add_argument("--tag", default=None, help="Explicit SemVer release tag (vMAJOR.MINOR.PATCH)")
    parser.add_argument("--next-version", default=None, help="Optional unreleased target version (MAJOR.MINOR.PATCH)")
    parser.add_argument("--commit", default=None, help="Explicit git commit SHA")
    parser.add_argument("--recorded-date", default=None, help="YYYY-MM-DD benchmark date")
    parser.add_argument("--generated-at", default=None, help="ISO-8601 UTC timestamp")
    parser.add_argument(
        "--require-report",
        action="store_true",
        help="Reject emission when --report is omitted (blocks stale metric reuse on release builds)",
    )
    args = parser.parse_args(argv)

    repo_root = args.repo_root.resolve()
    output_path = args.output or (repo_root / DEFAULT_OUTPUT_REL)

    doc = build_claims_document(
        repo_root,
        tag=args.tag,
        next_version=args.next_version,
        commit=args.commit,
        report_path=args.report,
        existing_path=output_path,
        recorded_date=args.recorded_date,
        generated_at=args.generated_at,
        require_report=args.require_report,
    )
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(json.dumps(doc, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"wrote {output_path} ({doc['tag']}, {len(doc['benchmarks']['metrics'])} metrics)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
