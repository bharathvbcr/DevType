#!/usr/bin/env python3
"""Unit tests for Scripts/sync-portfolio-contracts.py and release.yml sync job."""

from __future__ import annotations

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


class SyncPortfolioContractsTests(unittest.TestCase):
    def test_dry_run_dispatch_payload_from_live_repo(self):
        with tempfile.TemporaryDirectory(prefix="devtype-sync-test-") as tmp:
            out_path = Path(tmp) / "dispatch-payload.json"
            rc = SYNC.main(["--repo-root", str(ROOT), "--dry-run", "--payload-out", str(out_path)])
            self.assertEqual(rc, 0)
            payload = json.loads(out_path.read_text(encoding="utf-8"))
            self.assertEqual(payload["targetRepo"], "bharathvbcr/Portfolio-VBCR")
            self.assertEqual(payload["eventType"], "devtype-release-published")
            client = payload["clientPayload"]
            self.assertEqual(client["sourceRepo"], "bharathvbcr/DevType")
            self.assertTrue(client["releaseTag"].startswith("v"))
            self.assertEqual(client["releaseTag"], f"v{client['version']}")
            self.assertIn("devtype-claims.json", client["assets"])
            self.assertIn("devtype-capabilities.json", client["assets"])
            self.assertRegex(client["assets"]["devtype-claims.json"], r"^[0-9a-f]{64}$")
            self.assertRegex(client["assets"]["devtype-capabilities.json"], r"^[0-9a-f]{64}$")

    def test_mismatched_release_tag_is_rejected(self):
        with self.assertRaises(ValueError):
            SYNC.build_dispatch_payload(ROOT, release_tag="v9.9.9")

    def test_send_repository_dispatch_posts_to_dispatches_endpoint(self):
        payload = SYNC.build_dispatch_payload(ROOT)
        calls: list[tuple[str, str, dict | None]] = []

        def fake_request(method: str, path: str, token: str, body=None, api_base: str = ""):
            calls.append((method, path, body))
            if method == "POST" and path == "repos/bharathvbcr/Portfolio-VBCR/dispatches":
                return 204, {}
            raise AssertionError(f"Unexpected call: {method} {path}")

        with mock.patch.object(SYNC, "github_request", side_effect=fake_request):
            result = SYNC.send_repository_dispatch(payload, token="test-dispatch-token")

        self.assertEqual(result["action"], "dispatched")
        self.assertEqual(result["eventType"], "devtype-release-published")
        self.assertEqual(len(calls), 1)
        method, path, body = calls[0]
        self.assertEqual(method, "POST")
        self.assertEqual(path, "repos/bharathvbcr/Portfolio-VBCR/dispatches")
        assert body is not None
        self.assertEqual(body["event_type"], "devtype-release-published")
        self.assertEqual(body["client_payload"]["releaseTag"], payload["clientPayload"]["releaseTag"])

    def test_release_workflow_declares_fail_loud_repository_dispatch_job(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("\n  sync-portfolio-contracts:\n", workflow)
        sync_job = workflow.split("\n  sync-portfolio-contracts:\n", 1)[1]
        self.assertIn("needs: [release]", sync_job)
        self.assertIn("contents: read", sync_job)
        self.assertIn("PORTFOLIO_DISPATCH_TOKEN", sync_job)
        self.assertNotIn("PORTFOLIO_SYNC_TOKEN", workflow)
        self.assertNotIn("continue-on-error: true", sync_job)
        self.assertIn("Scripts/sync-portfolio-contracts.py", sync_job)
        self.assertIn("--dispatch", sync_job)
        self.assertNotIn("git push", sync_job)


if __name__ == "__main__":
    unittest.main()
