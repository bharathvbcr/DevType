#!/usr/bin/env python3
"""Unit tests for Scripts/emit-devtype-claims.py and Scripts/verify-doc-claims.py."""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def load_module(name: str, filename: str):
    path = ROOT / "Scripts" / filename
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


EMIT = load_module("emit_devtype_claims_test", "emit-devtype-claims.py")
VERIFY = load_module("verify_doc_claims_test", "verify-doc-claims.py")

MINIMAL_SWIFT = """
public enum AITransformKind {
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


class DocClaimsTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="devtype-doc-claims-")
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        swift_file = self.repo / "Sources/ExpanderEngine/AI/AITransformKind.swift"
        swift_file.parent.mkdir(parents=True)
        swift_file.write_text(MINIMAL_SWIFT, encoding="utf-8")
        (self.repo / "docs/releases").mkdir(parents=True)
        (self.repo / "docs/ARCHITECTURE.md").write_text("# Architecture\n\nClean copy.\n", encoding="utf-8")
        (self.repo / "docs/PERMISSIONS_GUIDE.md").write_text(
            "# Permissions\n\nWelcome → Input Monitoring → Accessibility + Post Events → Done.\n"
            "Click Status Menu → Troubleshooting → Diagnostics… or Permission Recovery….\n",
            encoding="utf-8",
        )

    def write_report(
        self,
        metrics: dict,
        git_sha: str = "c" * 40,
        dest: Path | None = None,
    ) -> Path:
        report = dest or (self.repo / "docs/benchmarks/benchmark-report.json")
        report.parent.mkdir(parents=True, exist_ok=True)
        report.write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "generated_at": "2026-10-14T00:00:00Z",
                    "git_sha": git_sha,
                    "configuration": "release",
                    "executed_tests": 1,
                    "suites": sorted({m["suite"] for m in metrics.values()}),
                    "metrics": metrics,
                }
            ),
            encoding="utf-8",
        )
        return report

    def emit_fixture(self, tag: str = "v1.2.0", git_sha: str = "c" * 40):
        report = self.write_report(
            {
                "audit.p3_matcher_20k": {
                    "suite": "AuditBenchmarkTests",
                    "label": "P3 matcher x20k keystrokes (longest 61)",
                    "measured_ms": 1.69,
                    "ceiling_ms": 40.0,
                }
            },
            git_sha=git_sha,
        )
        doc = EMIT.build_claims_document(
            self.repo,
            tag=tag,
            commit=git_sha,
            report_path=report,
            recorded_date="2026-10-14",
            generated_at="2026-10-14T00:00:00Z",
        )
        out = self.repo / "docs/benchmarks/devtype-claims.json"
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
        return doc

    def test_emitter_reads_the_run_benchmarks_report_and_replaces_stale_metrics(self):
        self.emit_fixture("v1.2.0")
        out = self.repo / "docs/benchmarks/devtype-claims.json"
        report = self.write_report(
            {
                "ai_markdown.precomputed_constructs_30x": {
                    "suite": "AIMarkdownStripperTests",
                    "label": "AIMarkdownStripper precomputed constructs x30 snapshots",
                    "measured_ms": 1.234,
                    "comparison_ms": 9.876,
                    "speedup": 8.0,
                }
            },
            git_sha="d" * 40,
        )
        doc = EMIT.build_claims_document(
            self.repo, tag="v1.2.0", report_path=report, existing_path=out,
            generated_at="2026-10-14T00:00:00Z",
        )
        metrics = doc["benchmarks"]["metrics"]
        self.assertEqual(list(metrics), ["ai_markdown.precomputed_constructs_30x"],
                         "a fresh run must not keep metrics from the previous file")
        entry = metrics["ai_markdown.precomputed_constructs_30x"]
        self.assertEqual(entry["measuredMs"], 1.23)
        self.assertEqual(entry["comparisonMs"], 9.88)
        self.assertEqual(entry["speedup"], 8.0)
        self.assertEqual(doc["commit"], "d" * 40, "commit must be the measured commit from the report")
        self.assertEqual(doc["benchmarks"]["recordedDate"], "2026-10-14")

    def test_emitter_rejects_a_debug_report(self):
        report = self.write_report({"a.b": {"suite": "S", "measured_ms": 1.0}})
        data = json.loads(report.read_text(encoding="utf-8"))
        data["configuration"] = "debug"
        report.write_text(json.dumps(data), encoding="utf-8")
        with self.assertRaises(ValueError):
            EMIT.build_claims_document(self.repo, tag="v1.2.0", report_path=report)

    def test_emitter_and_verifier_pass_on_matching_fixture(self):
        doc = self.emit_fixture("v1.2.0")
        self.assertEqual(doc["capabilities"]["localTransforms"], ["removeMarkdown"])
        self.assertEqual(doc["capabilities"]["modelTransforms"], ["proofread", "toTable"])
        self.assertEqual(VERIFY.verify_repo(self.repo, release_tag="v1.2.0"), [])

    def test_emitter_defaults_run_on_the_oldest_supported_python(self):
        # macOS /usr/bin/python3 is 3.9 and ruff targets py39: the default timestamp path
        # must not depend on datetime.UTC (3.11+) or PEP 604 annotations at runtime.
        doc = EMIT.build_claims_document(self.repo, tag="v1.2.0", commit="b" * 40)
        self.assertRegex(doc["generatedAt"], r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")

    def test_release_tag_mismatch_is_rejected(self):
        self.emit_fixture("v1.2.0")
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.3.0")
        self.assertTrue(any("does not match release tag" in e for e in errors), errors)

    def test_requires_model_drift_is_rejected(self):
        self.emit_fixture("v1.2.0")
        claims_path = self.repo / "docs/benchmarks/devtype-claims.json"
        claims = json.loads(claims_path.read_text(encoding="utf-8"))
        claims["capabilities"]["localTransforms"] = ["removeMarkdown", "toTable"]
        claims["capabilities"]["localTransformCount"] = 2
        claims["capabilities"]["modelTransforms"] = ["proofread"]
        claims["capabilities"]["modelTransformCount"] = 1
        claims_path.write_text(json.dumps(claims, indent=2) + "\n", encoding="utf-8")
        errors = VERIFY.verify_repo(self.repo)
        self.assertTrue(any("localTransforms drift" in e for e in errors), errors)

    def test_retired_claims_in_docs_are_rejected(self):
        self.emit_fixture("v1.2.0")
        (self.repo / "docs/ARCHITECTURE.md").write_text(
            "Strips Markdown in microseconds with zero dropped keystrokes.\n",
            encoding="utf-8",
        )
        (self.repo / "docs/releases/v1.3.0.md").write_text(
            "`toTable` is available to the local transform.\n",
            encoding="utf-8",
        )
        errors = VERIFY.verify_repo(self.repo)
        self.assertTrue(any("in microseconds" in e for e in errors), errors)
        self.assertTrue(any("zero dropped keystrokes" in e for e in errors), errors)
        self.assertTrue(any("toTable" in e for e in errors), errors)

    def test_retired_permissions_guide_claims_are_rejected(self):
        self.emit_fixture("v1.2.0")
        (self.repo / "docs/PERMISSIONS_GUIDE.md").write_text(
            "Wizard: Welcome → Input Monitoring → Accessibility + Post Events → Verify → Done.\n"
            "Click Status Menu → Permission Diagnostics for details.\n",
            encoding="utf-8",
        )
        errors = VERIFY.verify_repo(self.repo)
        self.assertTrue(any("Permission Diagnostics" in e for e in errors), errors)
        self.assertTrue(any("Verify" in e for e in errors), errors)

    def test_retired_updater_and_signing_claims_in_user_docs_are_rejected(self):
        self.emit_fixture("v1.2.0")
        (self.repo / "SECURITY.md").write_text(
            "DevType never downloads or installs an update.\n",
            encoding="utf-8",
        )
        (self.repo / "docs/index.html").write_text(
            "<p>The release workflow permits ad-hoc signed, unnotarized artifacts.</p>\n"
            "<p>Automatic update checks are off by default.</p>\n",
            encoding="utf-8",
        )
        (self.repo / "docs/USER_GUIDE.md").write_text(
            "General tab offers an opt-in update check.\n",
            encoding="utf-8",
        )
        errors = VERIFY.verify_repo(self.repo)
        self.assertTrue(any("SECURITY.md" in e and "never downloads or installs" in e for e in errors), errors)
        self.assertTrue(any("docs/index.html" in e and "unnotarized artifacts" in e for e in errors), errors)
        self.assertTrue(any("docs/index.html" in e and "off by default" in e for e in errors), errors)
        self.assertTrue(any("docs/USER_GUIDE.md" in e and "opt-in update check" in e for e in errors), errors)

    def test_retired_updater_claims_in_development_guide_are_rejected(self):
        self.emit_fixture("v1.2.0")
        (self.repo / "docs/DEVELOPMENT.md").write_text(
            "- **Automatic update checks are off by default.** Enable them in Preferences.\n",
            encoding="utf-8",
        )
        errors = VERIFY.verify_repo(self.repo)
        self.assertTrue(any("docs/DEVELOPMENT.md" in e and "off by default" in e for e in errors), errors)

    def write_manifest(
        self,
        published_version: str,
        next_version: str | None = None,
        extra: dict | None = None,
    ) -> None:
        payload: dict = {
            "publishedVersion": published_version,
            "nextVersion": next_version,
        }
        if extra:
            payload.update(extra)
        (self.repo / "docs/capabilities.json").write_text(json.dumps(payload), encoding="utf-8")

    def test_claims_must_agree_with_manifest_updates_and_signing(self):
        manifest_extra = {
            "updates": {"automaticCheckDefault": True, "automaticCheckOptOut": True},
            "releaseSigning": {"developerIdSigned": True, "appleNotarized": True},
        }
        self.write_manifest("1.2.0", extra=manifest_extra)
        self.emit_fixture("v1.2.0")
        self.assertEqual(VERIFY.verify_repo(self.repo, release_tag="v1.2.0"), [])

        claims_path = self.repo / "docs/benchmarks/devtype-claims.json"
        claims = json.loads(claims_path.read_text(encoding="utf-8"))
        claims["capabilities"]["updates"]["automaticCheckDefault"] = False
        claims_path.write_text(json.dumps(claims, indent=2) + "\n", encoding="utf-8")
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("capabilities.updates disagrees" in e for e in errors), errors)

    def test_claims_must_agree_with_the_capabilities_manifest(self):
        self.emit_fixture("v1.2.0")
        self.write_manifest("1.2.0", next_version="1.6.1")
        errors = VERIFY.verify_repo(self.repo)
        self.assertTrue(any("disagrees with docs/capabilities.json" in e for e in errors), errors)
        self.write_manifest("1.2.0")
        self.assertEqual(VERIFY.verify_repo(self.repo, release_tag="v1.2.0"), [])

    def test_emitter_takes_split_versions_from_the_capabilities_manifest(self):
        self.write_manifest("1.2.0", next_version="1.6.1")
        doc = EMIT.build_claims_document(self.repo, commit="e" * 40, generated_at="2026-10-14T00:00:00Z")
        self.assertEqual((doc["tag"], doc["publishedVersion"], doc["nextVersion"]), ("v1.2.0", "1.2.0", "1.6.1"))
        # In-flight release tag matching nextVersion is accepted; an unrelated tag is rejected.
        doc_next = EMIT.build_claims_document(
            self.repo, tag="v1.6.1", commit="e" * 40, generated_at="2026-10-14T00:00:00Z"
        )
        self.assertEqual((doc_next["tag"], doc_next["publishedVersion"], doc_next["nextVersion"]), ("v1.2.0", "1.2.0", "1.6.1"))
        with self.assertRaises(ValueError):
            EMIT.build_claims_document(self.repo, tag="v1.6.2", commit="e" * 40)

    def test_published_version_must_match_cask_and_latest_git_tag(self):
        import subprocess

        self.write_manifest("1.2.0", next_version="1.6.1")
        self.emit_fixture("v1.2.0")
        cask_dir = self.repo / "Casks"
        cask_dir.mkdir(parents=True, exist_ok=True)
        cask_path = cask_dir / "devtype.rb"
        cask_path.write_text('cask "devtype" do\n  version "1.2.0"\nend\n', encoding="utf-8")

        subprocess.run(["git", "init", "-q"], cwd=self.repo, check=True)
        subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=self.repo, check=True)
        subprocess.run(["git", "config", "user.name", "Test"], cwd=self.repo, check=True)
        subprocess.run(["git", "add", "."], cwd=self.repo, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=self.repo, check=True)
        subprocess.run(["git", "tag", "v1.2.0"], cwd=self.repo, check=True)

        self.assertEqual(VERIFY.verify_repo(self.repo), [])

        # Divergent Cask must fail unconditionally.
        cask_path.write_text('cask "devtype" do\n  version "1.1.0"\nend\n', encoding="utf-8")
        errors = VERIFY.verify_repo(self.repo)
        self.assertTrue(any("Casks/devtype.rb version '1.1.0'" in e for e in errors), errors)
        cask_path.write_text('cask "devtype" do\n  version "1.2.0"\nend\n', encoding="utf-8")

        # Divergent git tag must fail unconditionally unless it is the in-flight nextVersion release_tag.
        subprocess.run(["git", "tag", "v1.6.1"], cwd=self.repo, check=True)
        errors = VERIFY.verify_repo(self.repo)
        self.assertTrue(any("latest reachable release tag 'v1.6.1'" in e for e in errors), errors)
        # During release-preflight for the in-flight v1.6.1 tag, parity against prior v1.2.0 passes.
        # Release mode also requires the benchmark provenance to name a commit reachable from
        # HEAD (#435), so the claims are re-emitted against the fixture repository's commit.
        head_sha = subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=self.repo, check=True, capture_output=True, text=True
        ).stdout.strip()
        self.emit_fixture("v1.2.0", git_sha=head_sha)
        self.assertEqual(VERIFY.verify_repo(self.repo, release_tag="v1.6.1"), [])

    def test_schema_v2_requires_measurement_coverage_and_retired_patterns(self):
        doc = self.emit_fixture("v1.2.0")
        self.assertEqual(doc["schemaVersion"], 2)
        self.assertIn("measurementCoverage", doc)
        self.assertTrue(doc["measurementCoverage"]["microbenchmarks"]["measured"])
        for domain in ("endToEndExpansionLatency", "memoryRss", "aiLatencyQuality", "dictationLatency"):
            self.assertFalse(doc["measurementCoverage"][domain]["measured"])
        self.assertTrue(len(doc["retiredClaimPatterns"]) > 0)

        claims_path = self.repo / "docs/benchmarks/devtype-claims.json"
        broken = json.loads(claims_path.read_text(encoding="utf-8"))
        del broken["measurementCoverage"]["memoryRss"]
        broken["retiredClaimPatterns"] = []
        claims_path.write_text(json.dumps(broken, indent=2) + "\n", encoding="utf-8")
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("measurementCoverage.memoryRss" in e for e in errors), errors)
        self.assertTrue(any("retiredClaimPatterns must be a non-empty array" in e for e in errors), errors)

    def test_expanded_public_docs_are_scanned_with_shared_patterns(self):
        self.emit_fixture("v1.2.0")
        (self.repo / "README.md").write_text("Fast, native macOS text expander.\n", encoding="utf-8")
        (self.repo / "CHANGELOG.md").write_text("Wait on main thread (1.57 s measured).\n", encoding="utf-8")
        (self.repo / "docs/BENCHMARKS.md").write_text("Zero-latency expansion guaranteed.\n", encoding="utf-8")
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("README.md:1" in e for e in errors), errors)
        self.assertTrue(any("CHANGELOG.md:1" in e for e in errors), errors)
        self.assertTrue(any("docs/BENCHMARKS.md:1" in e for e in errors), errors)

    def test_emitter_records_provenance_and_blocks_stale_reuse_when_report_required(self):
        doc = self.emit_fixture("v1.2.0")
        provenance = doc["benchmarks"]["provenance"]
        self.assertEqual(provenance["gitSha"], "c" * 40)
        self.assertEqual(provenance["executedTests"], 1)
        self.assertEqual(provenance["suites"], ["AuditBenchmarkTests"])
        self.assertRegex(provenance["reportSha256"], r"^[0-9a-f]{64}$")
        self.assertEqual(provenance["recordedAt"], "2026-10-14T00:00:00Z")

        out = self.repo / "docs/benchmarks/devtype-claims.json"
        with self.assertRaises(ValueError):
            EMIT.build_claims_document(
                self.repo,
                tag="v1.2.0",
                commit="a" * 40,
                existing_path=out,
                require_report=True,
            )

    def test_ambient_release_tag_does_not_imply_require_report(self):
        self.emit_fixture("v1.2.0")
        out = self.repo / "docs/benchmarks/devtype-claims.json"
        with mock.patch.dict(os.environ, {"DEVTYPE_RELEASE_TAG": "v1.2.0"}):
            doc = EMIT.build_claims_document(
                self.repo,
                tag="v1.2.0",
                commit="a" * 40,
                existing_path=out,
            )
        self.assertIn("provenance", doc["benchmarks"])

    def test_missing_or_incomplete_provenance_is_rejected(self):
        self.emit_fixture("v1.2.0")
        claims_path = self.repo / "docs/benchmarks/devtype-claims.json"
        broken = json.loads(claims_path.read_text(encoding="utf-8"))
        del broken["benchmarks"]["provenance"]["reportSha256"]
        claims_path.write_text(json.dumps(broken, indent=2) + "\n", encoding="utf-8")
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("provenance.reportSha256" in e for e in errors), errors)

    def test_benchmark_suite_and_baseline_key_parity_are_enforced(self):
        self.emit_fixture("v1.2.0")
        scripts_dir = self.repo / "Scripts"
        scripts_dir.mkdir(parents=True, exist_ok=True)
        (scripts_dir / "run-benchmarks.sh").write_text(
            'expected_suites = {"AuditBenchmarkTests", "MissingSuiteTests"}\n',
            encoding="utf-8",
        )
        (self.repo / "docs/benchmarks/release-baseline.json").write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "metrics": {
                        "audit.p3_matcher_20k": {"suite": "AuditBenchmarkTests", "ceiling_ms": 40.0},
                        "missing.metric_key": {"suite": "MissingSuiteTests", "ceiling_ms": 10.0},
                    },
                }
            ),
            encoding="utf-8",
        )
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("MissingSuiteTests" in e for e in errors), errors)
        self.assertTrue(any("missing.metric_key" in e for e in errors), errors)

    def test_benchmark_suite_parity_reads_the_full_tier_of_a_tiered_runner(self):
        scripts_dir = self.repo / "Scripts"
        scripts_dir.mkdir(parents=True, exist_ok=True)
        runner = scripts_dir / "run-benchmarks.sh"
        runner.write_text(
            'pr_suites = {\n    "AuditBenchmarkTests",\n}\n'
            'full_suites = {\n    "AuditBenchmarkTests",\n    "FullOnlySuiteTests",\n}\n'
            'expected_suites = set(pr_suites if tier == "pr" else full_suites)\n',
            encoding="utf-8",
        )
        self.assertEqual(
            VERIFY.parse_expected_benchmark_suites(runner),
            {"AuditBenchmarkTests", "FullOnlySuiteTests"},
        )
        self.assertEqual(
            VERIFY.parse_expected_benchmark_suites(ROOT / "Scripts/run-benchmarks.sh"),
            {
                "AppRulePacingBenchmarkTests",
                "AuditBenchmarkTests",
                "BrowserAXURLBenchmarkTests",
                "DeadKeyTapBenchmarkTests",
                "ExpansionHotPathBenchmarkTests",
                "FillInMacroBenchmarkTests",
                "FollowThroughBenchmarkTests",
                "LibraryDirectoryBenchmarkTests",
                "LocalAITransformBenchmarkTests",
                "MarkdownCompilerBenchmarkTests",
                "MultiSegmentExpansionBenchmarkTests",
                "PaletteSearchBenchmarkTests",
                "PasteboardSnapshotBenchmarkTests",
                "PostPasteActionCoordinatorTests",
                "RTFDCompilerBenchmarkTests",
                "SelectionMonitorBenchmarkTests",
                "SnippetStoreAsyncMutationTests",
                "TriggerAliasScalingBenchmarkTests",
                "TriggerConflictTests",
                "VoiceDictationFinishBenchmarkTests",
                "VoiceStreamingBenchmarkTests",
                "VoiceSynthesisBenchmarkTests",
            },
        )

    def test_provisional_release_baseline_rows_are_not_required_in_published_claims(self):
        self.emit_fixture("v1.2.0")
        scripts_dir = self.repo / "Scripts"
        scripts_dir.mkdir(parents=True, exist_ok=True)
        (scripts_dir / "run-benchmarks.sh").write_text(
            'full_suites = {"AuditBenchmarkTests", "PendingSuiteTests"}\n',
            encoding="utf-8",
        )
        baseline_path = self.repo / "docs/benchmarks/release-baseline.json"

        def write_baseline(provisional: bool) -> None:
            pending = {"suite": "PendingSuiteTests", "baseline_ms": 5.0, "ceiling_ms": 50.0}
            if provisional:
                pending["provisional"] = True
            baseline_path.write_text(
                json.dumps(
                    {
                        "schema_version": 1,
                        "metrics": {
                            "audit.p3_matcher_20k": {"suite": "AuditBenchmarkTests", "ceiling_ms": 40.0},
                            "pending.metric_key": pending,
                        },
                    }
                ),
                encoding="utf-8",
            )

        write_baseline(provisional=False)
        errors = VERIFY.verify_repo(self.repo)
        self.assertTrue(any("PendingSuiteTests" in e for e in errors), errors)
        self.assertTrue(any("pending.metric_key" in e for e in errors), errors)

        write_baseline(provisional=True)
        # Non-release checks exempt provisional rows until release-prep runs.
        errors = VERIFY.verify_repo(self.repo)
        self.assertFalse(any("PendingSuiteTests" in e for e in errors), errors)
        self.assertFalse(any("pending.metric_key" in e for e in errors), errors)

        # Under --release-tag, provisional exemptions are removed so releases fail closed.
        release_errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("PendingSuiteTests" in e for e in release_errors), release_errors)
        self.assertTrue(any("pending.metric_key" in e for e in release_errors), release_errors)

    def test_release_tag_requires_benchmark_report_matching_sha256_and_commit_alignment(self):
        self.emit_fixture("v1.2.0")
        report_path = self.repo / "docs/benchmarks/benchmark-report.json"

        # Tampered report fails SHA-256 check under --release-tag.
        report_path.write_text('{"configuration":"release","git_sha":"' + "c" * 40 + '"}\n', encoding="utf-8")
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("reportSha256" in e for e in errors), errors)

        # Missing report fails closed under --release-tag.
        report_path.unlink()
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("missing required benchmark report" in e for e in errors), errors)

        # Mismatched commit vs provenance.gitSha fails closed under --release-tag.
        self.emit_fixture("v1.2.0")
        claims_path = self.repo / "docs/benchmarks/devtype-claims.json"
        claims = json.loads(claims_path.read_text(encoding="utf-8"))
        claims["commit"] = "b" * 40
        claims_path.write_text(json.dumps(claims, indent=2) + "\n", encoding="utf-8")
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("does not match benchmarks.provenance.gitSha" in e for e in errors), errors)

    def test_release_tag_blocks_code_changes_after_provenance_git_sha_but_allows_docs_only(self):
        def git(*args: str) -> str:
            return subprocess.run(
                ["git", *args],
                cwd=self.repo,
                check=True,
                capture_output=True,
                text=True,
            ).stdout.strip()

        (self.repo / "Package.swift").write_text("// swift-tools-version: 5.9\n", encoding="utf-8")
        (self.repo / "Tests").mkdir(parents=True, exist_ok=True)
        (self.repo / "Tests/PlaceholderTests.swift").write_text("final class PlaceholderTests {}\n", encoding="utf-8")
        git("init", "-q")
        git("config", "user.name", "Test")
        git("config", "user.email", "test@example.invalid")
        git("add", ".")
        git("commit", "-qm", "initial code")
        measured_sha = git("rev-parse", "HEAD")

        # Docs-only commit (like a merged release-prep PR) after measured_sha is allowed.
        self.emit_fixture("v1.2.0", git_sha=measured_sha)
        (self.repo / "docs/releases/v1.2.0.md").write_text("# v1.2.0\n", encoding="utf-8")
        git("add", "docs")
        git("commit", "-qm", "chore(release): refresh benchmarks and notes")
        self.assertEqual(VERIFY.verify_repo(self.repo, release_tag="v1.2.0"), [])

        # Editing Sources/, Tests/, or Package.swift after provenance.gitSha fails closed.
        for rel_path, content in (
            ("Sources/ExpanderEngine/AI/Extra.swift", "let x = 1\n"),
            ("Tests/PlaceholderTests.swift", "final class PlaceholderTests { let y = 2 }\n"),
            ("Package.swift", "// swift-tools-version: 5.9\n// edited\n"),
        ):
            with self.subTest(path=rel_path):
                target = self.repo / rel_path
                original = target.read_text(encoding="utf-8") if target.exists() else None
                target.write_text(content, encoding="utf-8")
                errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
                self.assertTrue(
                    any("code changed under Sources/, Tests/, or Package.swift" in e for e in errors),
                    errors,
                )
                if original is None:
                    target.unlink()
                else:
                    target.write_text(original, encoding="utf-8")

    def test_new_retired_claim_patterns_are_rejected(self):
        self.emit_fixture("v1.2.0")
        (self.repo / "README.md").write_text(
            "Only 1 lookup per keystroke and costs one failed lookup.\n"
            "Never stalls the system keyboard.\n"
            "Ad-hoc signed and not notarized.\n"
            "Applies thought revisions in real time.\n",
            encoding="utf-8",
        )
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("1 lookup" in e for e in errors), errors)
        self.assertTrue(any("costs one failed lookup" in e for e in errors), errors)
        self.assertTrue(any("never stalls the system keyboard" in e for e in errors), errors)
        self.assertTrue(any("ad-hoc signed and not notarized" in e for e in errors), errors)
        self.assertTrue(any("in real time" in e for e in errors), errors)

    def _write_benchmark_parity_fixture(
        self,
        *,
        continue_on_error: bool = False,
        full_continue_on_error: bool = False,
        label_gate_pr: bool = False,
        unmeasured_provenance: bool = False,
        advisory_readme: bool = False,
        missing_calibration_field: str | None = None,
        unknown_calibration_field: str | None = None,
        provisional_hosted: bool = False,
        provisional_release: bool = False,
        paired_pr_readme: bool = False,
        pr_uses_compare_base: bool = False,
        full_uses_compare_base: bool = False,
        full_calibration: bool = True,
        provisional_metric: bool = False,
    ) -> None:
        (self.repo / "docs/benchmarks").mkdir(parents=True, exist_ok=True)
        (self.repo / ".github/workflows").mkdir(parents=True, exist_ok=True)
        if advisory_readme:
            readme = "# Benchmarks\n\nThe hosted Tier 1 jobs are advisory until calibration lands.\n"
        elif paired_pr_readme:
            readme = (
                "# Benchmarks\n\n"
                "- **Fast PR gate (blocking, paired base-vs-head on every `pull_request`)**: "
                "uses `--compare-base-ref`.\n"
                "- **Full `main` & release gate (advisory until calibrated)**: static baseline.\n"
            )
        else:
            readme = "# Benchmarks\n\nTier 1 enforces a blocking headless gate on pull_request and push to main.\n"
        (self.repo / "docs/benchmarks/README.md").write_text(readme, encoding="utf-8")
        pr_if = (
            "(github.event_name == 'pull_request' && contains(github.event.pull_request.labels.*.name, 'run-benchmarks'))"
            if label_gate_pr
            else "github.event_name == 'pull_request'"
        )
        coe_line = "    continue-on-error: true\n" if continue_on_error else ""
        full_coe_line = "    continue-on-error: true\n" if full_continue_on_error else ""
        pr_compare = ' --compare-base-ref "${{ github.event.pull_request.base.sha }}"' if pr_uses_compare_base else ""
        full_compare = ' --compare-base-ref "${{ github.event.pull_request.base.sha }}"' if full_uses_compare_base else ""
        (self.repo / ".github/workflows/ci.yml").write_text(
            "name: CI\n"
            "jobs:\n"
            "  benchmark-pr:\n"
            "    runs-on: macos-26\n"
            f"{coe_line}"
            f"    if: {pr_if}\n"
            "    steps:\n"
            f"      - run: python3 ./Scripts/run-benchmark-gate.py --tier pr --baseline docs/benchmarks/hosted-ci-baseline.json{pr_compare}\n"
            "  benchmark:\n"
            "    runs-on: macos-26\n"
            f"{full_coe_line}"
            "    if: >-\n"
            "      github.event_name == 'workflow_call' ||\n"
            "      (github.event_name == 'push' && github.ref == 'refs/heads/main')\n"
            "    steps:\n"
            f"      - run: python3 ./Scripts/run-benchmark-gate.py --tier full --baseline docs/benchmarks/hosted-ci-baseline.json{full_compare}\n",
            encoding="utf-8",
        )
        provenance = (
            "Not measured on a GitHub-hosted runner. Carried from estimate."
            if unmeasured_provenance
            else "Measured 2026-12-15 on macos-26 in pure release mode"
        )
        calibration: dict[str, object] = {"pure_release": True, "sample_count": 5}
        if full_calibration:
            calibration.update(
                {
                    "git_sha": "a" * 40,
                    "xcode_version": "26.0",
                    "macos_version": "26.0",
                    "workflow_run_url": "https://github.com/bharathvbcr/DevType/actions/runs/123456",
                }
            )
        if missing_calibration_field is not None:
            calibration.pop(missing_calibration_field, None)
        if unknown_calibration_field is not None:
            calibration[unknown_calibration_field] = "unknown"
        metric_entry: dict[str, object] = {
            "suite": "AuditBenchmarkTests",
            "baseline_ms": 0.05,
            "ceiling_ms": 15.0,
            "noise_floor_ms": 0.05,
            "provenance": provenance,
        }
        if provisional_hosted or provisional_metric:
            metric_entry["provisional"] = True
        baseline = {
            "schema_version": 1,
            "environment": "GitHub-hosted macos-26 pure-release baseline",
            "calibration": calibration,
            "metrics": {"audit.b6_clip_window": metric_entry},
        }
        (self.repo / "docs/benchmarks/hosted-ci-baseline.json").write_text(
            json.dumps(baseline, indent=2) + "\n", encoding="utf-8"
        )
        if provisional_release:
            release_baseline = {
                "schema_version": 1,
                "environment": "Local Apple Silicon pure-release baseline",
                "calibration": {"pure_release": True, "sample_count": 5},
                "metrics": {
                    "audit.p3_matcher_20k": {
                        "suite": "AuditBenchmarkTests",
                        "baseline_ms": 1.69,
                        "ceiling_ms": 40.0,
                        "noise_floor_ms": 0.1,
                        "provenance": "Measured 2026-12-15 on Apple Silicon in pure release mode",
                        "provisional": True,
                    }
                },
            }
            (self.repo / "docs/benchmarks/release-baseline.json").write_text(
                json.dumps(release_baseline, indent=2) + "\n", encoding="utf-8"
            )

    def test_benchmark_ci_parity_passes_on_blocking_workflow_and_measured_baseline(self):
        self.emit_fixture("v1.2.0")
        self._write_benchmark_parity_fixture()
        self.assertEqual(VERIFY.verify_repo(self.repo, release_tag="v1.2.0"), [])

    def test_blocking_baseline_requires_full_calibration_provenance_and_zero_provisional_rows(self):
        self.emit_fixture("v1.2.0")
        for field in ("git_sha", "xcode_version", "macos_version", "workflow_run_url"):
            self._write_benchmark_parity_fixture(missing_calibration_field=field)
            errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
            self.assertTrue(
                any(f"missing non-empty '{field}'" in e for e in errors),
                f"expected missing {field} error, got {errors}",
            )

            self._write_benchmark_parity_fixture(unknown_calibration_field=field)
            errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
            self.assertTrue(
                any(f"missing non-empty '{field}'" in e for e in errors),
                f"expected unknown {field} error, got {errors}",
            )

        self._write_benchmark_parity_fixture(provisional_hosted=True)
        hosted_prov_errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(
            any("must not be marked provisional in blocking mode" in e for e in hosted_prov_errors),
            hosted_prov_errors,
        )

        self._write_benchmark_parity_fixture(provisional_release=True)
        release_prov_errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(
            any(
                "release-baseline.json" in e and "must not be marked provisional in blocking mode" in e
                for e in release_prov_errors
            ),
            release_prov_errors,
        )

    def test_paired_blocking_pr_with_advisory_full_benchmark_parity(self):
        self.emit_fixture("v1.2.0")

        self._write_benchmark_parity_fixture(
            paired_pr_readme=True,
            pr_uses_compare_base=True,
            full_continue_on_error=True,
            full_calibration=False,
            provisional_metric=True,
        )
        self.assertEqual(VERIFY.verify_repo(self.repo, release_tag="v1.2.0"), [])

        # Missing --compare-base-ref on benchmark-pr must fail.
        self._write_benchmark_parity_fixture(
            paired_pr_readme=True,
            pr_uses_compare_base=False,
            full_continue_on_error=True,
        )
        missing_paired = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("lacks --compare-base-ref" in e for e in missing_paired), missing_paired)

        # Passing --compare-base-ref on the full main/release job must fail.
        self._write_benchmark_parity_fixture(
            paired_pr_readme=True,
            pr_uses_compare_base=True,
            full_continue_on_error=True,
            full_uses_compare_base=True,
        )
        bad_full_paired = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(
            any("must not pass --compare-base-ref" in e for e in bad_full_paired),
            bad_full_paired,
        )

    def test_paired_blocking_pr_enforces_blocking_markdown_job_and_allows_history_job(self):
        self.emit_fixture("v1.2.0")
        markdown_job = (
            "  benchmark-markdown:\n"
            "    runs-on: macos-26\n"
            "{coe}"
            "    if: >-\n"
            "      github.event_name == 'pull_request' ||\n"
            "      github.event_name == 'workflow_call' ||\n"
            "      (github.event_name == 'push' && github.ref == 'refs/heads/main')\n"
            "    steps:\n"
            "      - run: >-\n"
            "          python3 ./Scripts/run-benchmark-gate.py\n"
            "          --tier markdown\n"
            "          --baseline docs/benchmarks/hosted-ci-baseline.json\n"
            '          --compare-base-ref "${{ github.event.pull_request.base.sha }}"\n'
            "          --forbid-provisional\n"
        )
        history_job = (
            "  benchmark-markdown-history:\n"
            "    needs: [benchmark-markdown]\n"
            "    if: github.ref == 'refs/heads/main' && (github.event_name == 'workflow_dispatch' || github.event_name == 'push')\n"
            "    runs-on: ubuntu-latest\n"
            "{hist_coe}"
            "    steps:\n"
            "      - run: python3 ./Scripts/publish-markdown-benchmark-history.py\n"
        )
        advisory_markdown_bullet = (
            "- **Markdown & Mermaid gate (advisory, every `pull_request`)**: "
            "`benchmark-markdown` keeps `continue-on-error: true`.\n"
        )

        def write(
            *,
            coe: bool,
            documented_advisory: bool = False,
            include_history: bool = True,
            history_coe: bool = False,
            provisional_markdown_metric: bool = False,
        ) -> list[str]:
            self._write_benchmark_parity_fixture(
                paired_pr_readme=True,
                pr_uses_compare_base=True,
                full_continue_on_error=True,
            )
            readme_path = self.repo / "docs/benchmarks/README.md"
            if documented_advisory:
                readme_path.write_text(
                    readme_path.read_text(encoding="utf-8") + advisory_markdown_bullet,
                    encoding="utf-8",
                )
            ci_path = self.repo / ".github/workflows/ci.yml"
            extra_jobs = markdown_job.format(coe="    continue-on-error: true\n" if coe else "")
            if include_history:
                extra_jobs += history_job.format(
                    hist_coe="    continue-on-error: true\n" if history_coe else ""
                )
            ci_path.write_text(
                ci_path.read_text(encoding="utf-8") + extra_jobs,
                encoding="utf-8",
            )
            if provisional_markdown_metric:
                baseline_path = self.repo / "docs/benchmarks/hosted-ci-baseline.json"
                doc = json.loads(baseline_path.read_text(encoding="utf-8"))
                doc["metrics"]["markdown.large_doc_preview_html"] = {
                    "suite": "MarkdownCompilerBenchmarkTests",
                    "baseline_ms": 35.0,
                    "ceiling_ms": 250.0,
                    "noise_floor_ms": 1.0,
                    "provenance": "Measured 2026-12-20 on macos-26 in pure release mode",
                    "provisional": True,
                }
                baseline_path.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
            return VERIFY.verify_repo(self.repo, release_tag="v1.2.0")

        # Blocking paired benchmark-markdown + visible history archiving (no continue-on-error) passes.
        self.assertEqual(write(coe=False), [])

        # Re-adding continue-on-error: true to benchmark-markdown must fail.
        readded_coe = write(coe=True)
        self.assertTrue(
            any("'benchmark-markdown' sets continue-on-error: true" in e for e in readded_coe),
            readded_coe,
        )

        # Documenting the Markdown gate as advisory must fail.
        advisory_doc = write(coe=False, documented_advisory=True)
        self.assertTrue(
            any("documents the Markdown & Mermaid gate as advisory" in e for e in advisory_doc),
            advisory_doc,
        )

        # Marking a Markdown metric provisional in the baseline referenced by benchmark-markdown must fail.
        prov_md = write(coe=False, provisional_markdown_metric=True)
        self.assertTrue(
            any("markdown.large_doc_preview_html" in e and "provisional" in e for e in prov_md),
            prov_md,
        )

        # Re-adding job-level continue-on-error: true to history archiving must fail.
        masked_hist = write(coe=False, history_coe=True)
        self.assertTrue(
            any("'benchmark-markdown-history' sets continue-on-error: true" in e for e in masked_hist),
            masked_hist,
        )

    def test_advisory_benchmark_docs_enforce_blocking_benchmark_markdown_job(self):
        self.emit_fixture("v1.2.0")
        self._write_benchmark_parity_fixture(advisory_readme=True, continue_on_error=True)
        ci_path = self.repo / ".github/workflows/ci.yml"
        base_ci = ci_path.read_text(encoding="utf-8").replace(
            "  benchmark:\n    runs-on: macos-26\n",
            "  benchmark:\n    runs-on: macos-26\n    continue-on-error: true\n",
        )
        blocking_md = (
            "  benchmark-markdown:\n"
            "    runs-on: macos-26\n"
            "    if: github.event_name == 'pull_request'\n"
            "    steps:\n"
            "      - run: python3 ./Scripts/run-benchmark-gate.py --tier markdown --baseline docs/benchmarks/hosted-ci-baseline.json\n"
        )
        ci_path.write_text(base_ci + blocking_md, encoding="utf-8")
        self.assertEqual(VERIFY.verify_repo(self.repo, release_tag="v1.2.0"), [])

        advisory_md = blocking_md.replace(
            "    runs-on: macos-26\n",
            "    runs-on: macos-26\n    continue-on-error: true\n",
        )
        ci_path.write_text(base_ci + advisory_md, encoding="utf-8")
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(
            any("'benchmark-markdown' sets continue-on-error: true" in e for e in errors),
            errors,
        )

    def test_full_blocking_benchmark_requires_full_calibration_provenance_and_zero_provisional_rows(self):
        self.emit_fixture("v1.2.0")

        self._write_benchmark_parity_fixture(full_calibration=False)
        missing_prov = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("calibration.git_sha" in e for e in missing_prov), missing_prov)
        self.assertTrue(any("calibration.xcode_version" in e for e in missing_prov), missing_prov)
        self.assertTrue(any("calibration.macos_version" in e for e in missing_prov), missing_prov)

        self._write_benchmark_parity_fixture(provisional_metric=True)
        prov_errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("provisional: true" in e for e in prov_errors), prov_errors)

    def test_advisory_benchmark_docs_require_continue_on_error_on_every_benchmark_job(self):
        self.emit_fixture("v1.2.0")

        self._write_benchmark_parity_fixture(advisory_readme=True, continue_on_error=True)
        ci_path = self.repo / ".github/workflows/ci.yml"
        ci_path.write_text(
            ci_path.read_text(encoding="utf-8").replace(
                "  benchmark:\n    runs-on: macos-26\n",
                "  benchmark:\n    runs-on: macos-26\n    continue-on-error: true\n",
            ),
            encoding="utf-8",
        )
        self.assertEqual(VERIFY.verify_repo(self.repo, release_tag="v1.2.0"), [])

        self._write_benchmark_parity_fixture(advisory_readme=True, continue_on_error=True)
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(
            any("'benchmark' lacks continue-on-error: true" in e for e in errors), errors
        )
        self.assertFalse(any("'benchmark-pr'" in e for e in errors), errors)

        self._write_benchmark_parity_fixture(
            advisory_readme=True, continue_on_error=True, unmeasured_provenance=True
        )
        errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("unmeasured/debug provenance" in e for e in errors), errors)

    def test_benchmark_ci_parity_rejects_continue_on_error_label_gate_and_unmeasured_baseline(self):
        self.emit_fixture("v1.2.0")

        self._write_benchmark_parity_fixture(continue_on_error=True)
        coe_errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("continue-on-error: true" in e for e in coe_errors), coe_errors)

        self._write_benchmark_parity_fixture(label_gate_pr=True)
        label_errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("opt-in label gate" in e for e in label_errors), label_errors)

        self._write_benchmark_parity_fixture(unmeasured_provenance=True)
        prov_errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("unmeasured/debug provenance" in e for e in prov_errors), prov_errors)

    def test_release_mode_enforces_commit_report_sha_and_removes_provisional_exemptions(self):
        expected_sha = "f" * 40
        report = self.write_report(
            {
                "audit.p3_matcher_20k": {
                    "suite": "AuditBenchmarkTests",
                    "label": "P3 matcher x20k keystrokes (longest 61)",
                    "measured_ms": 1.69,
                    "ceiling_ms": 40.0,
                }
            },
            git_sha=expected_sha,
        )
        doc = EMIT.build_claims_document(
            self.repo,
            tag="v1.2.0",
            commit=expected_sha,
            report_path=report,
            recorded_date="2026-10-14",
            generated_at="2026-10-14T00:00:00Z",
            require_report=True,
        )
        dist_claims = self.repo / "dist/devtype-claims.json"
        dist_claims.parent.mkdir(parents=True, exist_ok=True)
        dist_claims.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")

        # Matching commit and report pass even when committed docs/benchmarks/devtype-claims.json is absent.
        self.assertEqual(
            VERIFY.verify_repo(
                self.repo,
                release_tag="v1.2.0",
                claims_path=dist_claims,
                report_path=report,
                expected_commit=expected_sha,
            ),
            [],
        )

        # CLI flags work end-to-end.
        self.assertEqual(
            VERIFY.main(
                [
                    "--repo-root",
                    str(self.repo),
                    "--release-tag",
                    "v1.2.0",
                    "--claims-path",
                    str(dist_claims),
                    "--report-path",
                    str(report),
                    "--expected-commit",
                    expected_sha,
                ]
            ),
            0,
        )

        # Stale expected commit is rejected.
        stale_errors = VERIFY.verify_repo(
            self.repo,
            release_tag="v1.2.0",
            claims_path=dist_claims,
            report_path=report,
            expected_commit="9" * 40,
        )
        self.assertTrue(any("does not match expected commit" in e for e in stale_errors), stale_errors)

        # Mismatched provenance.gitSha vs claims commit is rejected.
        mismatched_sha = json.loads(dist_claims.read_text(encoding="utf-8"))
        mismatched_sha["benchmarks"]["provenance"]["gitSha"] = "8" * 40
        dist_claims.write_text(json.dumps(mismatched_sha, indent=2) + "\n", encoding="utf-8")
        git_sha_errors = VERIFY.verify_repo(
            self.repo,
            release_tag="v1.2.0",
            claims_path=dist_claims,
            report_path=report,
            expected_commit=expected_sha,
        )
        self.assertTrue(any("benchmarks.provenance.gitSha" in e for e in git_sha_errors), git_sha_errors)

        # Restore valid claims, then tamper with report bytes to trigger reportSha256 mismatch.
        dist_claims.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
        tampered_report = self.repo / "tampered-report.json"
        tampered_report.write_text(report.read_text(encoding="utf-8") + "\n", encoding="utf-8")
        sha_errors = VERIFY.verify_repo(
            self.repo,
            release_tag="v1.2.0",
            claims_path=dist_claims,
            report_path=tampered_report,
            expected_commit=expected_sha,
        )
        self.assertTrue(any("reportSha256" in e for e in sha_errors), sha_errors)

        # Provisional baseline rows are NOT exempted during release verification mode.
        scripts_dir = self.repo / "Scripts"
        scripts_dir.mkdir(parents=True, exist_ok=True)
        (scripts_dir / "run-benchmarks.sh").write_text(
            'full_suites = {"AuditBenchmarkTests", "PendingSuiteTests"}\n',
            encoding="utf-8",
        )
        (self.repo / "docs/benchmarks").mkdir(parents=True, exist_ok=True)
        (self.repo / "docs/benchmarks/release-baseline.json").write_text(
            json.dumps(
                {
                    "schema_version": 1,
                    "metrics": {
                        "audit.p3_matcher_20k": {"suite": "AuditBenchmarkTests", "ceiling_ms": 40.0},
                        "pending.metric_key": {
                            "suite": "PendingSuiteTests",
                            "baseline_ms": 5.0,
                            "ceiling_ms": 50.0,
                            "provisional": True,
                        },
                    },
                }
            ),
            encoding="utf-8",
        )
        prov_errors = VERIFY.verify_repo(
            self.repo,
            release_tag="v1.2.0",
            claims_path=dist_claims,
            report_path=report,
            expected_commit=expected_sha,
        )
        self.assertTrue(any("PendingSuiteTests" in e for e in prov_errors), prov_errors)
        self.assertTrue(any("pending.metric_key" in e for e in prov_errors), prov_errors)

    def test_dictation_latency_coverage_reflects_voice_finish_metrics(self):
        without_voice = EMIT.build_measurement_coverage(
            {"audit.p3_matcher_20k": {"measuredMs": 1.2}}
        )
        self.assertFalse(without_voice["dictationLatency"]["measured"])
        self.assertIsNone(without_voice["dictationLatency"]["source"])
        self.assertIn("live microphone capture", without_voice["dictationLatency"]["notes"].lower())
        self.assertIn("cloud asr network", without_voice["dictationLatency"]["notes"].lower())

        with_voice = EMIT.build_measurement_coverage(
            {
                "audit.p3_matcher_20k": {"measuredMs": 1.2},
                "voice_finish.stop_to_insert_pipeline": {"measuredMs": 4.5},
            }
        )
        self.assertTrue(with_voice["dictationLatency"]["measured"])
        self.assertEqual(with_voice["dictationLatency"]["source"], "Scripts/run-benchmarks.sh")
        self.assertIn("headless stop-to-insert", with_voice["dictationLatency"]["notes"].lower())
        self.assertIn("live microphone capture", with_voice["dictationLatency"]["notes"].lower())
        self.assertIn("cloud asr network", with_voice["dictationLatency"]["notes"].lower())

        retired_ids = {rule["id"] for rule in EMIT.CANONICAL_RETIRED_CLAIM_PATTERNS}
        self.assertIn("unmeasured-zero-latency", retired_ids)
        self.assertIn("unmeasured-realtime-dictation", retired_ids)

    def test_retired_inline_key_and_secret_backup_claims_are_rejected(self):
        self.emit_fixture("v1.2.0")
        (self.repo / "CHANGELOG.md").write_text(
            "- **Inline `%key:` macros are refused instead of pressed at the end.**\n",
            encoding="utf-8",
        )
        (self.repo / "docs/index.html").write_text(
            "<p>Secret keys are device-only; moving the library is not a portable secret backup.</p>\n",
            encoding="utf-8",
        )
        errors = VERIFY.verify_repo(self.repo)
        self.assertTrue(any("CHANGELOG.md" in e and "inline" in e.lower() for e in errors), errors)
        self.assertTrue(any("docs/index.html" in e and "secret" in e.lower() for e in errors), errors)

    def test_routed_extended_shard_and_count_parity_rejects_drift(self):
        self.emit_fixture("v1.2.0")
        self._write_benchmark_parity_fixture(
            paired_pr_readme=True,
            pr_uses_compare_base=True,
            full_continue_on_error=True,
            full_calibration=False,
            provisional_metric=True,
        )
        readme_path = self.repo / "docs/benchmarks/README.md"
        readme_path.write_text(
            "# Benchmarks\n\n"
            "- **Fast PR gate (blocking, paired base-vs-head on every `pull_request`)**: "
            "uses `--compare-base-ref` across the 1 deterministic hot-path suites.\n"
            "- **Path-routed extended PR shard (blocking, paired base-vs-head)**: "
            "`benchmark-pr-filter` routes the 1 extended suites to `benchmark-pr-extended` "
            "and `benchmark-pr-extended-gate`.\n"
            "- **Full `main` & release gate (advisory until calibrated)**: all 2 benchmark suites, "
            "2 metrics total, clearing 1 provisional rows.\n",
            encoding="utf-8",
        )
        (self.repo / "Scripts").mkdir(parents=True, exist_ok=True)
        (self.repo / "Scripts/run-benchmarks.sh").write_text(
            'pr_suites = {"AuditBenchmarkTests"}\n'
            'full_suites = {"AuditBenchmarkTests"}\n',
            encoding="utf-8",
        )
        (self.repo / "Scripts/route-benchmark-suites.py").write_text(
            'EXTENDED_SUITES = ("VoiceStreamingBenchmarkTests",)\n',
            encoding="utf-8",
        )
        hosted_path = self.repo / "docs/benchmarks/hosted-ci-baseline.json"
        hosted_doc = json.loads(hosted_path.read_text(encoding="utf-8"))
        hosted_doc["metrics"]["voice.streaming_partial"] = {
            "suite": "VoiceStreamingBenchmarkTests",
            "baseline_ms": 1.0,
            "ceiling_ms": 10.0,
            "noise_floor_ms": 0.1,
            "provenance": "Measured 2026-12-15 on macos-26 in pure release mode",
        }
        hosted_path.write_text(json.dumps(hosted_doc, indent=2) + "\n", encoding="utf-8")

        # Missing router/extended/gate jobs must fail.
        missing_jobs = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("benchmark-pr-filter" in e for e in missing_jobs), missing_jobs)
        self.assertTrue(any("benchmark-pr-extended" in e for e in missing_jobs), missing_jobs)
        self.assertTrue(any("benchmark-pr-extended-gate" in e for e in missing_jobs), missing_jobs)

        # Adding complete router + blocking paired extended shard + aggregator passes.
        ci_path = self.repo / ".github/workflows/ci.yml"
        ci_path.write_text(
            ci_path.read_text(encoding="utf-8")
            + "  benchmark-pr-filter:\n"
            + "    if: github.event_name == 'pull_request'\n"
            + "    runs-on: ubuntu-latest\n"
            + "    steps:\n"
            + "      - run: python3 ./Scripts/route-benchmark-suites.py\n"
            + "  benchmark-pr-extended:\n"
            + "    needs: [benchmark-pr-filter]\n"
            + "    runs-on: macos-26\n"
            + "    if: github.event_name == 'pull_request'\n"
            + "    steps:\n"
            + "      - run: python3 ./Scripts/run-benchmark-gate.py --tier full --suites \"${ROUTED}\" --baseline docs/benchmarks/hosted-ci-baseline.json --compare-base-ref base\n"
            + "  benchmark-pr-extended-gate:\n"
            + "    needs: [benchmark-pr-filter, benchmark-pr-extended]\n"
            + "    if: always() && github.event_name == 'pull_request'\n"
            + "    runs-on: ubuntu-latest\n"
            + "    steps:\n"
            + "      - run: echo ok\n",
            encoding="utf-8",
        )
        self.assertEqual(VERIFY.verify_repo(self.repo, release_tag="v1.2.0"), [])

        # Stale counts in README.md and ci.yml must fail.
        readme_path.write_text(
            readme_path.read_text(encoding="utf-8")
            .replace("all 2 benchmark suites", "all 9 benchmark suites")
            .replace("2 metrics total", "99 metrics total")
            .replace("1 provisional rows", "7 provisional rows"),
            encoding="utf-8",
        )
        ci_path.write_text(
            ci_path.read_text(encoding="utf-8") + "    # Full 11-suite release benchmark gate\n",
            encoding="utf-8",
        )
        drift_errors = VERIFY.verify_repo(self.repo, release_tag="v1.2.0")
        self.assertTrue(any("claims all 9 suites" in e for e in drift_errors), drift_errors)
        self.assertTrue(any("claims 99 metrics total" in e for e in drift_errors), drift_errors)
        self.assertTrue(any("claims 7 provisional rows" in e for e in drift_errors), drift_errors)
        self.assertTrue(any("Full 11-suite gate" in e for e in drift_errors), drift_errors)

    def test_live_repository_passes_verification(self):
        # A tag at HEAD that names nextVersion is the release being built, not a published
        # one, so verify it the way ci-hygiene.sh and release-preflight.sh do.
        manifest = json.loads((ROOT / "docs/capabilities.json").read_text(encoding="utf-8"))
        at_head = subprocess.run(
            ["git", "tag", "--points-at", "HEAD"], cwd=ROOT, capture_output=True, text=True, check=True
        ).stdout.split()
        in_flight = f"v{manifest.get('nextVersion')}"
        release_tag = in_flight if in_flight in at_head else None
        self.assertEqual(VERIFY.verify_repo(ROOT, release_tag=release_tag), [])


if __name__ == "__main__":
    unittest.main()
