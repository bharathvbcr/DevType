#!/usr/bin/env python3
"""Unit tests for Scripts/sync-docs-from-capabilities.py."""

from __future__ import annotations

import importlib.util
import json
import re
import shutil
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def load_sync_module():
    path = ROOT / "Scripts" / "sync-docs-from-capabilities.py"
    spec = importlib.util.spec_from_file_location("sync_docs_from_capabilities", path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


SYNC = load_sync_module()


class SyncDocsFromCapabilitiesTests(unittest.TestCase):
    def seed_fixture(self) -> Path:
        tmp = tempfile.TemporaryDirectory(prefix="devtype-sync-docs-")
        self.addCleanup(tmp.cleanup)
        dest = Path(tmp.name)
        (dest / "docs").mkdir(parents=True)
        for rel in ("docs/capabilities.json", "docs/index.html", "README.md", "docs/USER_GUIDE.md"):
            shutil.copy2(ROOT / rel, dest / rel)
        return dest

    def test_live_repository_passes_check(self):
        code, messages = SYNC.sync_repo(ROOT, check=True)
        self.assertEqual(code, 0, messages)

    def test_sync_is_idempotent_on_clean_fixture(self):
        fixture = self.seed_fixture()
        before = {
            rel: (fixture / rel).read_text(encoding="utf-8")
            for rel in ("docs/index.html", "README.md", "docs/USER_GUIDE.md")
        }
        code, _ = SYNC.sync_repo(fixture, check=False)
        self.assertEqual(code, 0)
        for rel, content in before.items():
            self.assertEqual((fixture / rel).read_text(encoding="utf-8"), content)

    def test_html_jsonld_is_valid_json(self):
        html_text = (ROOT / "docs/index.html").read_text(encoding="utf-8")
        match = re.search(
            r'<script\s+type="application/ld\+json"\s*>(.*?)</script>',
            html_text,
            re.DOTALL,
        )
        self.assertIsNotNone(match)
        assert match is not None
        payload = json.loads(match.group(1).strip())
        self.assertEqual(payload["@type"], "SoftwareApplication")
        self.assertIn("Typinator", payload["description"])
        self.assertIn("macOS Text Replacements", payload["description"])
        joined_features = " ".join(payload["featureList"])
        self.assertIn("Typinator", joined_features)
        self.assertIn("macOS Text Replacements", joined_features)
        self.assertIn("secrets.syncvault", joined_features)
        self.assertIn("Allowlist", joined_features)

    def test_removing_importer_from_html_jsonld_fails_check(self):
        fixture = self.seed_fixture()
        index_path = fixture / "docs/index.html"
        original = index_path.read_text(encoding="utf-8")
        mutated = original.replace("Typinator, ", "", 1)
        self.assertNotEqual(original, mutated)
        index_path.write_text(mutated, encoding="utf-8")

        code, messages = SYNC.sync_repo(fixture, check=True)
        self.assertNotEqual(code, 0)
        self.assertTrue(any("docs/index.html" in m for m in messages), messages)

    def test_removing_importer_from_html_faq_fails_check(self):
        fixture = self.seed_fixture()
        index_path = fixture / "docs/index.html"
        original = index_path.read_text(encoding="utf-8")
        mutated = original.replace(
            "<!-- CAPABILITIES:START:html-faq-library --><p>Import TextExpander, Espanso, Typinator,",
            "<!-- CAPABILITIES:START:html-faq-library --><p>Import TextExpander, Espanso,",
        )
        self.assertNotEqual(original, mutated)
        index_path.write_text(mutated, encoding="utf-8")

        code, messages = SYNC.sync_repo(fixture, check=True)
        self.assertNotEqual(code, 0)
        self.assertTrue(any("docs/index.html" in m for m in messages), messages)

    def test_new_importer_in_manifest_propagates_and_preserves_prose(self):
        fixture = self.seed_fixture()
        readme_path = fixture / "README.md"
        sentinel = "\n<!-- sentinel narrative prose outside markers -->\n"
        readme_path.write_text(readme_path.read_text(encoding="utf-8") + sentinel, encoding="utf-8")

        caps_path = fixture / "docs/capabilities.json"
        caps = json.loads(caps_path.read_text(encoding="utf-8"))
        caps["importers"]["formats"].insert(0, {"id": "phraseExpress", "name": "PhraseExpress"})
        caps["importers"]["count"] = len(caps["importers"]["formats"])
        caps_path.write_text(json.dumps(caps, indent=2) + "\n", encoding="utf-8")

        code_before, _ = SYNC.sync_repo(fixture, check=True)
        self.assertNotEqual(code_before, 0)

        code_sync, _ = SYNC.sync_repo(fixture, check=False)
        self.assertEqual(code_sync, 0)

        code_after, messages = SYNC.sync_repo(fixture, check=True)
        self.assertEqual(code_after, 0, messages)

        for rel in ("docs/index.html", "README.md", "docs/USER_GUIDE.md"):
            self.assertIn("PhraseExpress", (fixture / rel).read_text(encoding="utf-8"))
        self.assertTrue(readme_path.read_text(encoding="utf-8").endswith(sentinel))


if __name__ == "__main__":
    unittest.main()
