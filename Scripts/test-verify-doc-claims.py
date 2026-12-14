#!/usr/bin/env python3
"""Fixture tests for Scripts/verify-doc-claims.py and its release-preflight integration."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VERIFY_SCRIPT = ROOT / "Scripts" / "verify-doc-claims.py"
PREFLIGHT_SCRIPT = ROOT / "Scripts" / "release-preflight.sh"

SAMPLE_SWIFT = """\
public enum AITransformKind {
    case removeMarkdown
    case toTable
    case proofread

    public var requiresModel: Bool {
        switch self {
        case .removeMarkdown:
            return false
        case .proofread, .toTable:
            return true
        }
    }
}
"""

SAMPLE_MANIFEST = {
    "schemaVersion": 1,
    "generatedAt": "2026-12-14T00:00:00Z",
    "commitSha": "0123456789abcdef",
    "releaseVersion": "v1.6.1",
    "macOSVersion": "15.0.0",
    "cpuArchitecture": "arm64",
    "buildConfiguration": "release",
    "metrics": [
        {
            "id": "p1.trigger_conflicts_2000",
            "label": "P1 triggerConflicts @ 2000",
            "suite": "AuditBenchmarkTests",
            "measuredMs": 0.88,
            "ceilingMs": 25.0,
            "runs": 5,
            "warmup": 1,
            "passed": True,
            "status": "measured",
        }
    ],
}


def make_fixture_repo(base: Path) -> Path:
    repo = base / "repo"
    (repo / "docs" / "benchmarks").mkdir(parents=True)
    (repo / "docs" / "releases").mkdir(parents=True)
    (repo / "Sources" / "ExpanderEngine" / "AI").mkdir(parents=True)

    (repo / "docs" / "benchmarks" / "latest.json").write_text(
        json.dumps(SAMPLE_MANIFEST, indent=2) + "\n", encoding="utf-8"
    )
    (repo / "Sources" / "ExpanderEngine" / "AI" / "AITransformKind.swift").write_text(
        SAMPLE_SWIFT, encoding="utf-8"
    )
    (repo / "README.md").write_text("# DevType\n", encoding="utf-8")
    (repo / "docs" / "USER_GUIDE.md").write_text("# User Guide\n", encoding="utf-8")
    (repo / "docs" / "ARCHITECTURE.md").write_text(
        "# Architecture\n\n`removeMarkdown` is an offline local transform without an AI model.\n",
        encoding="utf-8",
    )
    (repo / "docs" / "releases" / "v1.6.1.md").write_text("# DevType v1.6.1\n", encoding="utf-8")
    return repo


def run_verify(*args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(VERIFY_SCRIPT), *args],
        capture_output=True,
        text=True,
        check=False,
    )


def assert_ok(proc: subprocess.CompletedProcess[str], label: str) -> None:
    if proc.returncode != 0:
        raise AssertionError(f"{label}: expected exit 0, got {proc.returncode}\nstderr:\n{proc.stderr}")


def assert_fail(proc: subprocess.CompletedProcess[str], expected_substr: str, label: str) -> None:
    if proc.returncode == 0:
        raise AssertionError(f"{label}: expected failure, got exit 0")
    if expected_substr not in proc.stderr:
        raise AssertionError(
            f"{label}: expected {expected_substr!r} in stderr, got:\n{proc.stderr}"
        )


def test_real_repo_passes() -> None:
    proc = run_verify("--repo-root", str(ROOT))
    assert_ok(proc, "real repository must pass verify-doc-claims.py")


def test_retired_unmeasured_phrase_fails() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        repo = make_fixture_repo(Path(tmp))
        (repo / "docs" / "ARCHITECTURE.md").write_text(
            "# Architecture\n\nStrips Markdown formatting in microseconds without an AI model.\n",
            encoding="utf-8",
        )
        proc = run_verify("--repo-root", str(repo))
        assert_fail(proc, "retired unmeasured claim", "retired phrase in ARCHITECTURE.md")


def test_unreferenced_numeric_latency_fails() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        repo = make_fixture_repo(Path(tmp))
        (repo / "docs" / "ARCHITECTURE.md").write_text(
            "# Architecture\n\nConflict detection runs in 0.88 ms on 2,000 snippets.\n",
            encoding="utf-8",
        )
        proc = run_verify("--repo-root", str(repo))
        assert_fail(proc, "must reference a measured metric ID", "unlinked numeric latency")


def test_referenced_numeric_latency_passes() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        repo = make_fixture_repo(Path(tmp))
        (repo / "docs" / "ARCHITECTURE.md").write_text(
            "# Architecture\n\nConflict detection runs in 0.88 ms (`p1.trigger_conflicts_2000`).\n",
            encoding="utf-8",
        )
        proc = run_verify("--repo-root", str(repo))
        assert_ok(proc, "numeric latency citing valid manifest metric ID")


def test_requires_model_mismatch_fails() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        repo = make_fixture_repo(Path(tmp))
        (repo / "docs" / "releases" / "v1.7.0.md").write_text(
            "# DevType v1.7.0\n\n`toTable` is available to the local transform.\n",
            encoding="utf-8",
        )
        proc = run_verify("--repo-root", str(repo))
        assert_fail(proc, "requiresModel == true", "toTable documented as local transform")


def test_malformed_manifest_fails() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        repo = make_fixture_repo(Path(tmp))
        (repo / "docs" / "benchmarks" / "latest.json").write_text("{invalid json", encoding="utf-8")
        proc = run_verify("--repo-root", str(repo))
        assert_fail(proc, "invalid JSON", "malformed manifest")


def test_release_preflight_blocks_bad_notes() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        repo = make_fixture_repo(Path(tmp))
        notes = repo / "docs" / "releases" / "v1.7.0.md"
        notes.write_text(
            "# DevType v1.7.0\n\n`toTable` is available to the local transform and runs in microseconds.\n",
            encoding="utf-8",
        )
        subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.email", "test@example.com"], check=True)
        subprocess.run(["git", "-C", str(repo), "config", "user.name", "Test"], check=True)
        subprocess.run(["git", "-C", str(repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "test: fixture"], check=True)
        subprocess.run(["git", "-C", str(repo), "tag", "v1.7.0"], check=True)

        proc = subprocess.run(
            [str(PREFLIGHT_SCRIPT), "v1.7.0", str(repo)],
            capture_output=True,
            text=True,
            check=False,
        )
        assert_fail(proc, "requiresModel == true", "release-preflight rejects requiresModel mismatch")


def main() -> int:
    tests = (
        test_real_repo_passes,
        test_retired_unmeasured_phrase_fails,
        test_unreferenced_numeric_latency_fails,
        test_referenced_numeric_latency_passes,
        test_requires_model_mismatch_fails,
        test_malformed_manifest_fails,
        test_release_preflight_blocks_bad_notes,
    )
    for test in tests:
        test()
    print(f"test-verify-doc-claims: {len(tests)} passed, 0 failed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
