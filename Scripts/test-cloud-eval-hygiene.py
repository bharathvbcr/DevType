#!/usr/bin/env python3
"""Unit tests for Scripts/check-cloud-eval-hygiene.py."""

from __future__ import annotations

import importlib.util
import json
import pathlib
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT_PATH = ROOT / "Scripts" / "check-cloud-eval-hygiene.py"


def _load_module():
    spec = importlib.util.spec_from_file_location("check_cloud_eval_hygiene", SCRIPT_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


HYGIENE = _load_module()


class CloudEvalHygieneTests(unittest.TestCase):
    def test_live_repository_passes_hygiene_checks(self) -> None:
        issues = HYGIENE.validate_repo(ROOT)
        self.assertEqual(issues, [])

    def test_secret_scanner_catches_api_keys_and_headers(self) -> None:
        samples = [
            "Authorization: Bearer sk-proj-1234567890abcdef123456",
            "x-api-key: synthetic-value",
            "x-goog-api-key: synthetic-value",
            "key=AIzaSyAbCdEfGhIjKlMnOpQrStUvWxYz123456",
            "-----BEGIN PRIVATE KEY-----",
            "org-1234567890abcdef1234",
        ]
        for sample in samples:
            issues = HYGIENE.find_forbidden_content_issues(sample, "test-artifact")
            self.assertTrue(issues, f"expected forbidden content scanner to flag: {sample}")

    def test_cassette_validator_rejects_forbidden_headers_and_real_domains(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-cassette-test-") as tmp:
            bad = pathlib.Path(tmp) / "openai.cassette.json"
            bad.write_text(
                json.dumps(
                    {
                        "schemaVersion": 1,
                        "provider": "openai",
                        "model": "gpt-4o-mini",
                        "sanitized": True,
                        "entries": [
                            {
                                "id": "bad",
                                "kind": "proofread",
                                "matchSubstring": "hello",
                                "statusCode": 200,
                                "contentType": "text/event-stream",
                                "responseHeaders": {"Authorization": "Bearer red"},
                                "sseChunks": ["data: realuser@acme-corp.invalid\n\n"],
                                "nonStreamingBody": "{}",
                            }
                        ],
                    }
                ),
                encoding="utf-8",
            )
            issues = HYGIENE.validate_cassette_file(bad, "openai")
            self.assertTrue(any("forbidden response header" in item for item in issues), issues)
            self.assertTrue(any("non-synthetic email domain" in item for item in issues), issues)

    def test_workflow_validator_rejects_pull_request_trigger(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-wf-test-") as tmp:
            wf = pathlib.Path(tmp) / "cloud-ai-eval.yml"
            wf.write_text(
                "name: Bad\non:\n  pull_request:\n  schedule:\n    - cron: '0 6 * * *'\n",
                encoding="utf-8",
            )
            issues = HYGIENE.validate_workflow_file(wf)
            self.assertTrue(any("NEVER trigger on pull_request" in item for item in issues), issues)

    def test_artifact_scan_cli_fails_closed_on_leaked_key(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-artifact-test-") as tmp:
            clean = pathlib.Path(tmp) / "clean.md"
            clean.write_text("# Scorecard\nPASS\n", encoding="utf-8")
            self.assertEqual(
                HYGIENE.main(["--skip-repo-checks", "--scan-artifact", str(clean)]),
                0,
            )

            dirty = pathlib.Path(tmp) / "dirty.json"
            dirty.write_text('{"note": "sk-ant-api03-1234567890abcdef123456"}', encoding="utf-8")
            self.assertEqual(
                HYGIENE.main(["--skip-repo-checks", "--scan-artifact", str(dirty)]),
                1,
            )


if __name__ == "__main__":
    unittest.main()
