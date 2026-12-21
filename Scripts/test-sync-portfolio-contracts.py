#!/usr/bin/env python3
"""Unit tests for Scripts/sync-portfolio-contracts.py and release.yml sync job."""

from __future__ import annotations

import hashlib
import importlib.util
import json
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


SYNC = load_module("sync_portfolio_contracts_test", "sync-portfolio-contracts.py")


def write_sync_fixture(
    repo_root: Path,
    *,
    tag: str = "v1.6.1",
    commit: str = "a" * 40,
    prov_sha: str | None = None,
    include_report: bool = True,
    tamper_report: bool = False,
    next_version: str | None = None,
) -> None:
    prov_sha = prov_sha or commit
    version = tag[1:]
    (repo_root / "docs/benchmarks").mkdir(parents=True, exist_ok=True)
    report_bytes = (
        json.dumps(
            {
                "schema_version": 1,
                "generated_at": "2026-12-16T00:00:00Z",
                "git_sha": prov_sha,
                "configuration": "release",
                "executed_tests": 51,
                "suites": ["AuditBenchmarkTests"],
                "metrics": {"audit.p3_matcher_20k": {"suite": "AuditBenchmarkTests", "measured_ms": 1.69}},
            },
            indent=2,
        )
        + "\n"
    ).encode("utf-8")
    report_sha = hashlib.sha256(report_bytes).hexdigest()
    if include_report:
        (repo_root / "docs/benchmarks/benchmark-report.json").write_bytes(
            b'{"configuration":"release","tampered":true}\n' if tamper_report else report_bytes
        )
    claims = {
        "schemaVersion": 2,
        # Split published/next versions (#402); `version` stays the legacy alias.
        "publishedVersion": version,
        "nextVersion": next_version,
        "version": version,
        "tag": tag,
        "commit": commit,
        "capabilities": {"totalTransforms": 25, "localTransformCount": 1, "modelTransformCount": 24},
        "retiredClaimPatterns": [],
        "benchmarks": {
            "provenance": {
                "gitSha": prov_sha,
                "executedTests": 51,
                "suites": ["AuditBenchmarkTests"],
                "reportSha256": report_sha,
                "recordedAt": "2026-12-16T00:00:00Z",
            }
        },
    }
    (repo_root / "docs/benchmarks/devtype-claims.json").write_text(json.dumps(claims, indent=2) + "\n", encoding="utf-8")
    (repo_root / "docs/capabilities.json").write_text(
        json.dumps({"publishedVersion": version, "nextVersion": next_version, "version": version}, indent=2) + "\n",
        encoding="utf-8",
    )


class SyncPortfolioContractsTests(unittest.TestCase):
    def test_dry_run_payload_from_live_repo(self):
        with tempfile.TemporaryDirectory(prefix="devtype-sync-test-") as tmp:
            out_path = Path(tmp) / "sync-payload.json"
            rc = SYNC.main(["--repo-root", str(ROOT), "--dry-run", "--payload-out", str(out_path)])
            self.assertEqual(rc, 0)
            payload = json.loads(out_path.read_text(encoding="utf-8"))
            self.assertEqual(payload["targetRepo"], "bharathvbcr/Portfolio-VBCR")
            self.assertEqual(payload["baseBranch"], "main")
            self.assertFalse(payload["autoMerge"])
            targets = [f["target"] for f in payload["files"]]
            self.assertEqual(targets, ["src/data/devtypeClaims.json", "src/data/devtypeCapabilities.json"])
            claims = json.loads(payload["files"][0]["content"])
            caps = json.loads(payload["files"][1]["content"])
            self.assertEqual(claims["schemaVersion"], 2)
            self.assertEqual(claims["publishedVersion"], caps["publishedVersion"])
            self.assertEqual(claims["version"], claims["publishedVersion"])
            self.assertEqual(caps["version"], caps["publishedVersion"])
            self.assertEqual(claims["tag"], f"v{claims['publishedVersion']}")

    def test_release_tag_matching_next_version_emits_promoted_downstream_contract(self):
        # A release-tag sync requires the verified benchmark report (#435), which the live
        # repository does not commit, so the promotion runs against a fixture whose
        # published/next versions mirror the live contract's.
        caps = json.loads((ROOT / "docs/capabilities.json").read_text(encoding="utf-8"))
        next_version = caps.get("nextVersion")
        if next_version is None:
            self.skipTest("live repo has no nextVersion queued")
        tmp = tempfile.TemporaryDirectory(prefix="devtype-sync-next-version-")
        self.addCleanup(tmp.cleanup)
        repo = Path(tmp.name)
        write_sync_fixture(repo, tag=f"v{caps['publishedVersion']}", next_version=next_version)
        payload = SYNC.build_sync_payload(repo, release_tag=f"v{next_version}")
        self.assertEqual(payload["releaseTag"], f"v{next_version}")
        self.assertEqual(payload["publishedVersion"], next_version)
        self.assertEqual(payload["version"], next_version)
        synced_claims = json.loads(payload["files"][0]["content"])
        synced_caps = json.loads(payload["files"][1]["content"])
        self.assertEqual(synced_claims["publishedVersion"], next_version)
        self.assertEqual(synced_claims["version"], next_version)
        self.assertEqual(synced_claims["tag"], f"v{next_version}")
        self.assertIsNone(synced_claims["nextVersion"])
        self.assertEqual(synced_caps["publishedVersion"], next_version)
        self.assertEqual(synced_caps["version"], next_version)
        self.assertIsNone(synced_caps["nextVersion"])

    def test_mismatched_release_tag_is_rejected(self):
        with self.assertRaises(ValueError):
            SYNC.build_sync_payload(ROOT, release_tag="v9.9.9")

    def test_verifies_report_sha256_and_commit_alignment_before_sync(self):
        with tempfile.TemporaryDirectory(prefix="devtype-sync-fixture-") as tmp:
            repo = Path(tmp)
            write_sync_fixture(repo, tag="v1.6.2", commit="a" * 40)
            payload = SYNC.build_sync_payload(repo, release_tag="v1.6.2", require_benchmark_report=True)
            self.assertEqual(payload["releaseTag"], "v1.6.2")
            self.assertEqual(payload["commit"], "a" * 40)

        with tempfile.TemporaryDirectory(prefix="devtype-sync-missing-") as tmp:
            repo = Path(tmp)
            write_sync_fixture(repo, tag="v1.6.2", include_report=False)
            with self.assertRaises(FileNotFoundError):
                SYNC.build_sync_payload(repo, release_tag="v1.6.2", require_benchmark_report=True)

        with tempfile.TemporaryDirectory(prefix="devtype-sync-tampered-") as tmp:
            repo = Path(tmp)
            write_sync_fixture(repo, tag="v1.6.2", tamper_report=True)
            with self.assertRaisesRegex(ValueError, "SHA-256"):
                SYNC.build_sync_payload(repo, release_tag="v1.6.2", require_benchmark_report=True)

        with tempfile.TemporaryDirectory(prefix="devtype-sync-commit-mismatch-") as tmp:
            repo = Path(tmp)
            write_sync_fixture(repo, tag="v1.6.2", commit="a" * 40, prov_sha="b" * 40)
            with self.assertRaisesRegex(ValueError, "disagrees with benchmarks.provenance.gitSha"):
                SYNC.build_sync_payload(repo, release_tag="v1.6.2", require_benchmark_report=True)

    def test_open_or_update_sync_pr_uses_rest_api_without_auto_merge(self):
        payload = SYNC.build_sync_payload(ROOT)
        calls: list[tuple[str, str]] = []

        def fake_request(method: str, path: str, token: str, body=None, api_base: str = ""):
            calls.append((method, path))
            if method == "GET" and path.endswith("/git/ref/heads/main"):
                return 200, {"object": {"sha": "a" * 40}}
            if method == "GET" and "/git/ref/heads/chore/sync-devtype-contracts-" in path:
                return 404, {"message": "Not Found"}
            if method == "POST" and path.endswith("/git/refs"):
                return 201, {"ref": body["ref"]}
            if method == "GET" and "/contents/" in path:
                return 200, {"sha": "b" * 40}
            if method == "PUT" and "/contents/" in path:
                return 200, {"commit": {"sha": "c" * 40}}
            if method == "GET" and "/pulls?" in path:
                return 200, []
            if method == "POST" and path.endswith("/pulls"):
                return 201, {"html_url": "https://github.com/bharathvbcr/Portfolio-VBCR/pull/999", "number": 999}
            raise AssertionError(f"Unexpected call: {method} {path}")

        with mock.patch.object(SYNC, "github_request", side_effect=fake_request):
            result = SYNC.open_or_update_sync_pr(payload, token="test-token")

        self.assertEqual(result["action"], "created")
        self.assertEqual(result["number"], 999)
        put_paths = [p for m, p in calls if m == "PUT"]
        self.assertEqual(len(put_paths), 2)
        self.assertTrue(any("src/data/devtypeClaims.json" in p for p in put_paths))
        self.assertTrue(any("src/data/devtypeCapabilities.json" in p for p in put_paths))

    def test_release_generated_claims_and_report_validation(self):
        with tempfile.TemporaryDirectory(prefix="devtype-sync-release-") as tmp:
            tmp_dir = Path(tmp)
            live_claims = json.loads((ROOT / "docs/benchmarks/devtype-claims.json").read_text(encoding="utf-8"))
            new_sha = "e" * 40
            report_bytes = (
                json.dumps(
                    {
                        "schema_version": 1,
                        "generated_at": "2026-12-16T00:00:00Z",
                        "git_sha": new_sha,
                        "configuration": "release",
                        "executed_tests": 48,
                        "suites": ["AuditBenchmarkTests"],
                        "metrics": {"audit.p3_matcher_20k": {"suite": "AuditBenchmarkTests", "measured_ms": 1.5}},
                    },
                    indent=2,
                )
                + "\n"
            ).encode("utf-8")
            report_path = tmp_dir / "benchmark-report.json"
            report_path.write_bytes(report_bytes)
            report_sha = hashlib.sha256(report_bytes).hexdigest()

            live_claims["commit"] = new_sha
            live_claims["benchmarks"]["provenance"]["gitSha"] = new_sha
            live_claims["benchmarks"]["provenance"]["reportSha256"] = report_sha
            claims_path = tmp_dir / "devtype-claims.json"
            claims_path.write_text(json.dumps(live_claims, indent=2) + "\n", encoding="utf-8")

            payload = SYNC.build_sync_payload(
                ROOT,
                release_tag=live_claims["tag"],
                claims_path=claims_path,
                report_path=report_path,
                expected_commit=new_sha,
            )
            self.assertEqual(payload["commit"], new_sha)
            synced_claims = json.loads(payload["files"][0]["content"])
            self.assertEqual(synced_claims["commit"], new_sha)
            self.assertEqual(synced_claims["benchmarks"]["provenance"]["reportSha256"], report_sha)

            # Wrong expected_commit is rejected.
            with self.assertRaisesRegex(ValueError, "expected commit"):
                SYNC.build_sync_payload(
                    ROOT,
                    release_tag=live_claims["tag"],
                    claims_path=claims_path,
                    report_path=report_path,
                    expected_commit="f" * 40,
                )

            # Tampered benchmark-report.json is rejected.
            report_path.write_bytes(report_bytes + b"\n")
            with self.assertRaisesRegex(ValueError, "reportSha256"):
                SYNC.build_sync_payload(
                    ROOT,
                    release_tag=live_claims["tag"],
                    claims_path=claims_path,
                    report_path=report_path,
                    expected_commit=new_sha,
                )

    def test_release_workflow_declares_post_release_sync_job(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("\n  sync-portfolio-contracts:\n", workflow)
        release_job = workflow.split("\n  release:\n", 1)[1].split("\n  sync-portfolio-contracts:\n", 1)[0]
        self.assertIn("name: release-contracts", release_job)
        self.assertIn("dist/devtype-claims.json", release_job)
        self.assertIn("dist/benchmark-report.json", release_job)
        sync_job = workflow.split("\n  sync-portfolio-contracts:\n", 1)[1]
        self.assertIn("needs: [release]", sync_job)
        self.assertIn("contents: read", sync_job)
        self.assertIn("PORTFOLIO_SYNC_TOKEN", sync_job)
        self.assertIn("name: release-contracts", sync_job)
        self.assertIn("Scripts/sync-portfolio-contracts.py", sync_job)
        self.assertIn("--claims-path release-contracts/devtype-claims.json", sync_job)
        self.assertIn("--report-path release-contracts/benchmark-report.json", sync_job)
        self.assertIn('--expected-commit "${GITHUB_SHA}"', sync_job)
        self.assertIn("--dry-run", sync_job)
        self.assertNotIn("git push", sync_job)


if __name__ == "__main__":
    unittest.main()
