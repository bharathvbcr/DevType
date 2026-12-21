#!/usr/bin/env python3
"""Unit tests for Scripts/promote-release.py and hard Cask CI/release gates."""

from __future__ import annotations

import importlib.util
import json
import os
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


PROMOTE = load_module("promote_release_test", "promote-release.py")

# Promotion clears nextVersion only when it names the promoted version, so follow the live
# manifest instead of pinning a number that every release would have to edit here.
VERSION = json.loads((ROOT / "docs/capabilities.json").read_text(encoding="utf-8")).get("nextVersion") or "99.0.0"
TAG = f"v{VERSION}"


class PromoteReleaseTests(unittest.TestCase):
    def test_dry_run_builds_atomic_three_file_plan(self):
        sha = "a" * 64
        with tempfile.TemporaryDirectory(prefix="devtype-promote-test-") as tmp:
            out_path = Path(tmp) / "promotion-plan.json"
            rc = PROMOTE.main(
                [
                    "--repo-root",
                    str(ROOT),
                    "--release-tag",
                    TAG,
                    "--dmg-sha256",
                    sha,
                    "--dry-run",
                    "--plan-out",
                    str(out_path),
                ]
            )
            self.assertEqual(rc, 0)
            plan = json.loads(out_path.read_text(encoding="utf-8"))
            self.assertEqual(plan["headBranch"], f"chore/promote-{TAG}")
            paths = [f["path"] for f in plan["files"]]
            self.assertEqual(
                paths,
                [
                    "Casks/devtype.rb",
                    "docs/capabilities.json",
                    "docs/benchmarks/devtype-claims.json",
                ],
            )
            cask_text = plan["files"][0]["content"]
            self.assertIn(f'version "{VERSION}"', cask_text)
            self.assertIn(f'sha256 "{sha}"', cask_text)

            caps = json.loads(plan["files"][1]["content"])
            self.assertEqual(caps["publishedVersion"], VERSION)
            self.assertIsNone(caps["nextVersion"])

            claims = json.loads(plan["files"][2]["content"])
            self.assertEqual(claims["publishedVersion"], VERSION)
            self.assertEqual(claims["tag"], TAG)
            self.assertIsNone(claims["nextVersion"])

    def test_missing_promotion_token_fails_hard(self):
        with mock.patch.dict(os.environ, {"RELEASE_PROMOTION_TOKEN": ""}, clear=False):
            rc = PROMOTE.main(
                [
                    "--release-tag",
                    TAG,
                    "--dmg-sha256",
                    "b" * 64,
                ]
            )
        self.assertEqual(rc, 1)

    def test_open_or_update_promotion_pr_creates_single_atomic_commit(self):
        plan = PROMOTE.build_promotion_plan(
            repo="bharathvbcr/DevType",
            base_branch="main",
            release_tag=TAG,
            dmg_sha256="c" * 64,
            cask_text=(ROOT / "Casks/devtype.rb").read_text(encoding="utf-8"),
            capabilities_text=(ROOT / "docs/capabilities.json").read_text(encoding="utf-8"),
            claims_text=(ROOT / "docs/benchmarks/devtype-claims.json").read_text(encoding="utf-8"),
        )
        calls: list[tuple[str, str]] = []
        blob_counter = 0

        def fake_request(method: str, path: str, token: str, body=None, api_base: str = ""):
            nonlocal blob_counter
            calls.append((method, path))
            if method == "GET" and path.endswith("/git/ref/heads/main"):
                return 200, {"object": {"sha": "1" * 40}}
            if method == "GET" and path.endswith(f"/git/commits/{'1' * 40}"):
                return 200, {"tree": {"sha": "2" * 40}}
            if method == "POST" and path.endswith("/git/blobs"):
                blob_counter += 1
                return 201, {"sha": f"{blob_counter:040x}"}
            if method == "POST" and path.endswith("/git/trees"):
                self.assertEqual(len(body["tree"]), 3)
                return 201, {"sha": "3" * 40}
            if method == "POST" and path.endswith("/git/commits"):
                self.assertEqual(body["parents"], ["1" * 40])
                return 201, {"sha": "4" * 40}
            if method == "GET" and path.endswith(f"/git/ref/heads/chore/promote-{TAG}"):
                return 404, {"message": "Not Found"}
            if method == "POST" and path.endswith("/git/refs"):
                self.assertEqual(body["sha"], "4" * 40)
                return 201, {"ref": body["ref"]}
            if method == "GET" and "/pulls?" in path:
                return 200, []
            if method == "POST" and path.endswith("/pulls"):
                return 201, {"html_url": "https://github.com/bharathvbcr/DevType/pull/400", "number": 400}
            raise AssertionError(f"Unexpected API call: {method} {path}")

        with mock.patch.object(PROMOTE, "github_request", side_effect=fake_request):
            result = PROMOTE.open_or_update_promotion_pr(plan, token="ghs_test")

        self.assertEqual(result["action"], "created")
        self.assertEqual(result["number"], 400)
        self.assertEqual(result["commitSha"], "4" * 40)
        self.assertEqual(sum(1 for m, p in calls if m == "POST" and p.endswith("/git/commits")), 1)
        self.assertEqual(sum(1 for m, p in calls if m == "POST" and p.endswith("/git/blobs")), 3)

    def test_ci_workflow_and_hygiene_enforce_unconditional_cask_parity(self):
        ci_yml = (ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        lint_job = ci_yml.split("\n  lint:\n", 1)[1].split("\n  benchmark-pr:\n", 1)[0]
        self.assertIn("fetch-depth: 0", lint_job)

        hygiene = (ROOT / "Scripts/ci-hygiene.sh").read_text(encoding="utf-8")
        self.assertIn("./Scripts/verify-release-docs.sh --check-cask-parity", hygiene)


if __name__ == "__main__":
    unittest.main()
