#!/usr/bin/env python3
"""Validate cloud AI eval cassettes, baselines, PII corpus, workflow isolation, and artifacts.

Ensures:
1. Committed SSE replay cassettes contain zero API keys, account IDs, auth headers,
   or non-synthetic PII.
2. Provider-specific cloud baselines cover all 24 transform kinds and placeholder integrity.
3. The PII placeholder-integrity corpus uses exclusively synthetic test values.
4. `.github/workflows/cloud-ai-eval.yml` never runs on `pull_request` / `pull_request_target`,
   uses read-only permissions, drops the checkout token, and enforces per-run request and
   token budgets that no uncounted latency benchmark can bypass.
5. Optional `--scan-artifact <path>` verifies generated scorecards and logs contain zero
   leaked API keys or bearer tokens before CI uploads them.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent

PROVIDERS: tuple[str, ...] = ("openai", "anthropic", "gemini", "openrouter")

EXPECTED_KINDS: frozenset[str] = frozenset(
    {
        "proofread",
        "rewrite",
        "paraphrase",
        "expand",
        "condense",
        "mergerewrite",
        "formal",
        "friendly",
        "bulletize",
        "promptenhance",
        "explaincode",
        "docstring",
        "fixcode",
        "tojson",
        "unittests",
        "gitcommit",
        "explainregex",
        "sqlquery",
        "tomarkdown",
        "totable",
        "translate",
        "totelugu",
        "tohindi",
        "custom",
    }
)

FORBIDDEN_CONTENT_RULES: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("OpenAI/Anthropic/OpenRouter credential prefix", re.compile(r"\bsk-(?:proj-|ant-|or-v1-)?[A-Za-z0-9_-]{12,}\b")),
    ("Google credential prefix", re.compile(r"\bAIza[0-9A-Za-z_-]{20,}\b")),
    ("Bearer authorization header", re.compile(r"(?i)\bBearer\s+[A-Za-z0-9._-]{12,}")),
    ("Anthropic auth header", re.compile(r"(?i)\bx-api-key\s*:")),
    ("Google auth header", re.compile(r"(?i)\bx-goog-api-key\s*:")),
    ("Private PEM header", re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")),
    ("OpenAI organization identifier", re.compile(r"\borg-[A-Za-z0-9]{16,}\b")),
)

FORBIDDEN_HEADER_KEYS: frozenset[str] = frozenset(
    {
        "authorization",
        "x-api-key",
        "x-goog-api-key",
        "cookie",
        "set-cookie",
        "openai-organization",
        "openai-project",
    }
)

EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
ALLOWED_SYNTHETIC_EMAIL_DOMAINS: frozenset[str] = frozenset(
    {"example.com", "example.org", "example.net"}
)


def find_forbidden_content_issues(text: str, source_label: str) -> list[str]:
    issues: list[str] = []
    for rule_name, pattern in FORBIDDEN_CONTENT_RULES:
        if pattern.search(text):
            issues.append(f"{source_label}: matched forbidden content rule ({rule_name})")
    return issues


def validate_cassette_file(path: pathlib.Path, expected_provider: str) -> list[str]:
    issues: list[str] = []
    if not path.is_file():
        return [f"missing cassette file: {path}"]
    raw = path.read_text(encoding="utf-8")
    issues.extend(find_forbidden_content_issues(raw, str(path)))

    try:
        doc = json.loads(raw)
    except json.JSONDecodeError as exc:
        return [f"{path}: invalid JSON: {exc}"]

    if doc.get("schemaVersion") != 1:
        issues.append(f"{path}: expected schemaVersion == 1")
    if doc.get("provider") != expected_provider:
        issues.append(f"{path}: expected provider '{expected_provider}', got '{doc.get('provider')}'")
    if doc.get("sanitized") is not True:
        issues.append(f"{path}: expected sanitized == true")
    entries = doc.get("entries")
    if not isinstance(entries, list) or not entries:
        issues.append(f"{path}: entries must be a non-empty list")
        return issues

    has_streaming = False
    for idx, entry in enumerate(entries):
        headers = entry.get("responseHeaders") or {}
        for key in headers:
            if key.lower() in FORBIDDEN_HEADER_KEYS:
                issues.append(f"{path}: entry[{idx}] has forbidden response header '{key}'")
        sse_chunks = entry.get("sseChunks")
        if isinstance(sse_chunks, list) and sse_chunks:
            has_streaming = True
        else:
            issues.append(f"{path}: entry[{idx}] has empty sseChunks")
        for email in EMAIL_RE.findall(json.dumps(entry)):
            domain = email.rsplit("@", 1)[-1].lower()
            if domain not in ALLOWED_SYNTHETIC_EMAIL_DOMAINS:
                issues.append(f"{path}: entry[{idx}] contains non-synthetic email domain '{domain}'")

    if not has_streaming:
        issues.append(f"{path}: must contain at least one streaming SSE entry")
    return issues


def validate_cloud_baseline_file(path: pathlib.Path) -> list[str]:
    issues: list[str] = []
    if not path.is_file():
        return [f"missing cloud baseline file: {path}"]
    raw = path.read_text(encoding="utf-8")
    issues.extend(find_forbidden_content_issues(raw, str(path)))
    try:
        doc = json.loads(raw)
    except json.JSONDecodeError as exc:
        return [f"{path}: invalid JSON: {exc}"]

    if doc.get("schemaVersion") != 2:
        issues.append(f"{path}: expected schemaVersion == 2")
    kinds = doc.get("kinds")
    if not isinstance(kinds, dict):
        issues.append(f"{path}: missing kinds object")
    else:
        missing = sorted(EXPECTED_KINDS - set(kinds.keys()))
        if missing:
            issues.append(f"{path}: missing transform kinds: {', '.join(missing)}")
    pii = doc.get("placeholderIntegrity")
    if not isinstance(pii, dict):
        issues.append(f"{path}: missing placeholderIntegrity baseline gate")
    else:
        if pii.get("minPassRate") != 1.0:
            issues.append(f"{path}: placeholderIntegrity.minPassRate must be 1.0")
        if pii.get("maxWarnings") != 0:
            issues.append(f"{path}: placeholderIntegrity.maxWarnings must be 0")
    return issues


def validate_pii_corpus_file(path: pathlib.Path) -> list[str]:
    issues: list[str] = []
    if not path.is_file():
        return [f"missing PII corpus file: {path}"]
    raw = path.read_text(encoding="utf-8")
    issues.extend(find_forbidden_content_issues(raw, str(path)))
    try:
        doc = json.loads(raw)
    except json.JSONDecodeError as exc:
        return [f"{path}: invalid JSON: {exc}"]

    cases = doc.get("cases")
    if not isinstance(cases, list) or len(cases) < 4:
        return [f"{path}: expected at least 4 PII placeholder-integrity cases"]

    for case in cases:
        case_id = case.get("id", "<unknown>")
        expected = case.get("expected") or {}
        if expected.get("requirePlaceholderIntegrity") is not True:
            issues.append(f"{path}: case '{case_id}' must set expected.requirePlaceholderIntegrity=true")
        tokens = expected.get("expectedRestoredTokens")
        if not isinstance(tokens, list) or not tokens:
            issues.append(f"{path}: case '{case_id}' must define expected.expectedRestoredTokens")
        for email in EMAIL_RE.findall(json.dumps(case)):
            domain = email.rsplit("@", 1)[-1].lower()
            if domain not in ALLOWED_SYNTHETIC_EMAIL_DOMAINS:
                issues.append(f"{path}: case '{case_id}' uses non-synthetic email domain '{domain}'")
    return issues


def validate_workflow_file(path: pathlib.Path) -> list[str]:
    issues: list[str] = []
    if not path.is_file():
        return [f"missing workflow file: {path}"]
    raw = path.read_text(encoding="utf-8")
    issues.extend(find_forbidden_content_issues(raw, str(path)))

    if re.search(r"^\s*pull_request(?:_target)?\s*:", raw, re.MULTILINE):
        issues.append(f"{path}: cloud eval workflow must NEVER trigger on pull_request or pull_request_target")
    if not re.search(r"^\s*schedule\s*:", raw, re.MULTILINE):
        issues.append(f"{path}: workflow must define a schedule trigger")
    if not re.search(r"^\s*workflow_dispatch\s*:", raw, re.MULTILINE):
        issues.append(f"{path}: workflow must define a workflow_dispatch trigger")
    if "contents: read" not in raw:
        issues.append(f"{path}: workflow must declare read-only permissions (contents: read)")
    if raw.count("persist-credentials: false") < len(re.findall(r"uses:\s*actions/checkout@", raw)):
        issues.append(f"{path}: every actions/checkout step must set persist-credentials: false")
    if "--skip-latency-benchmarks" not in raw:
        issues.append(f"{path}: workflow must pass --skip-latency-benchmarks (its calls are not budgeted)")
    if "--max-requests" not in raw:
        issues.append(f"{path}: workflow must enforce --max-requests budget cap")
    if "--max-tokens-budget" not in raw:
        issues.append(f"{path}: workflow must enforce --max-tokens-budget cap")
    for provider in PROVIDERS:
        if f"cloud-{provider}-baseline.json" not in raw:
            issues.append(f"{path}: workflow must reference Eval/cloud-{provider}-baseline.json")
    return issues


def validate_repo(root: pathlib.Path = ROOT) -> list[str]:
    issues: list[str] = []
    cassette_dir = root / "Sources" / "AIEvalCore" / "Resources" / "CloudCassettes"
    for provider in PROVIDERS:
        issues.extend(validate_cassette_file(cassette_dir / f"{provider}.cassette.json", provider))
        issues.extend(validate_cloud_baseline_file(root / "Eval" / f"cloud-{provider}-baseline.json"))
    issues.extend(validate_pii_corpus_file(root / "Sources" / "AIEvalCore" / "Resources" / "pii-placeholder-corpus.v1.json"))
    issues.extend(validate_workflow_file(root / ".github" / "workflows" / "cloud-ai-eval.yml"))
    return issues


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Validate cloud AI eval hygiene and artifacts.")
    parser.add_argument(
        "--scan-artifact",
        action="append",
        default=[],
        help="Additional generated scorecard/log file to scan for leaked secrets.",
    )
    parser.add_argument(
        "--skip-repo-checks",
        action="store_true",
        help="Only scan --scan-artifact paths without running full repository checks.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    issues: list[str] = []
    if not args.skip_repo_checks:
        issues.extend(validate_repo(ROOT))
    for artifact_str in args.scan_artifact:
        artifact = pathlib.Path(artifact_str)
        if not artifact.is_file():
            issues.append(f"artifact not found: {artifact}")
            continue
        issues.extend(
            find_forbidden_content_issues(artifact.read_text(encoding="utf-8", errors="replace"), str(artifact))
        )

    if issues:
        for issue in issues:
            print(f"error: {issue}", file=sys.stderr)
        return 1

    print("cloud AI eval hygiene check passed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
