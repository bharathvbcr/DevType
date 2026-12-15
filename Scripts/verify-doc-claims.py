#!/usr/bin/env python3
"""Verify docs/benchmarks/devtype-claims.json parity and block retired unmeasured claims."""

from __future__ import annotations

import argparse
import importlib.util
import json
import re
import sys
from pathlib import Path

CLAIMS_REL = Path("docs/benchmarks/devtype-claims.json")
REQUIRES_MODEL_REL = Path("Sources/ExpanderEngine/AI/AITransformKind.swift")
CAPABILITIES_REL = Path("docs/capabilities.json")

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


def load_parse_requires_model():
    emitter_path = Path(__file__).resolve().parent / "emit-devtype-claims.py"
    spec = importlib.util.spec_from_file_location("emit_devtype_claims", emitter_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Unable to load {emitter_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module.parse_requires_model


def validate_claims_schema(claims: dict, release_tag: str | None = None) -> list[str]:
    errors: list[str] = []
    if claims.get("schemaVersion") != 1:
        errors.append(f"schemaVersion must be 1 (got {claims.get('schemaVersion')!r})")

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


def verify_docs(repo_root: Path) -> list[str]:
    errors: list[str] = []
    doc_paths: list[Path] = []
    for rel_doc in (
        "docs/ARCHITECTURE.md",
        "docs/DEVELOPMENT.md",
        "SECURITY.md",
        "docs/index.html",
        "docs/USER_GUIDE.md",
    ):
        doc_path = repo_root / rel_doc
        if doc_path.is_file():
            doc_paths.append(doc_path)
    permissions = repo_root / "docs/PERMISSIONS_GUIDE.md"
    if permissions.is_file():
        doc_paths.append(permissions)
    releases_dir = repo_root / "docs/releases"
    if releases_dir.is_dir():
        doc_paths.extend(sorted(releases_dir.glob("*.md")))

    for path in doc_paths:
        rel = path.relative_to(repo_root)
        text = path.read_text(encoding="utf-8")
        for lineno, line in enumerate(text.splitlines(), start=1):
            for pattern, reason in RETIRED_DOC_CLAIMS:
                if pattern.search(line):
                    errors.append(f"{rel}:{lineno}: retired claim matched {pattern.pattern!r} ({reason})")
    return errors


def verify_repo(repo_root: Path, release_tag: str | None = None) -> list[str]:
    errors: list[str] = []
    claims_path = repo_root / CLAIMS_REL
    if not claims_path.is_file():
        errors.append(f"missing claims contract: {CLAIMS_REL}")
        return errors

    try:
        claims = json.loads(claims_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        errors.append(f"invalid JSON in {CLAIMS_REL}: {exc}")
        return errors

    if not isinstance(claims, dict):
        errors.append(f"{CLAIMS_REL} top-level value must be a JSON object")
        return errors

    errors.extend(validate_claims_schema(claims, release_tag=release_tag))
    errors.extend(verify_requires_model_parity(repo_root, claims))
    errors.extend(verify_capabilities_agreement(repo_root, claims))
    errors.extend(verify_docs(repo_root))
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify DevType doc claims and devtype-claims.json")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--release-tag", default=None, help="Require devtype-claims.json to match this tag")
    args = parser.parse_args(argv)

    errors = verify_repo(args.repo_root.resolve(), release_tag=args.release_tag)
    if errors:
        for err in errors:
            print(f"error: {err}", file=sys.stderr)
        return 1

    suffix = f" for release {args.release_tag}" if args.release_tag else ""
    print(f"verified doc claims and {CLAIMS_REL}{suffix}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
