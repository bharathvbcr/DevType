#!/usr/bin/env python3
"""Fixture tests for Scripts/generate-appcast.py."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
GENERATOR = ROOT / "Scripts/generate-appcast.py"
SPARKLE_NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"


class GenerateAppcastTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="devtype-appcast-")
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.dmg = self.base / "DevType-1.7.0.dmg"
        self.dmg.write_bytes(b"fixture notarized dmg bytes" * 10)
        self.notes = self.base / "v1.7.0.md"
        self.notes.write_text(
            "# DevType 1.7.0\n\n"
            "Signed updates are live.\n\n"
            "## Highlights\n"
            "- **Sparkle 2** with `EdDSA` verification.\n"
            "- See [docs](https://github.com/bharathvbcr/DevType).\n",
            encoding="utf-8",
        )
        self.out = self.base / "appcast.xml"

    def run_generator(self, *extra_args):
        cmd = [
            sys.executable,
            str(GENERATOR),
            "--version",
            "1.7.0",
            "--build-version",
            "123",
            "--min-system-version",
            "14.0",
            "--dmg",
            str(self.dmg),
            "--signature",
            "ABC123EDDSASIG==",
            "--notes",
            str(self.notes),
            "--output",
            str(self.out),
            *extra_args,
        ]
        return subprocess.run(cmd, capture_output=True, text=True, check=False)

    def test_generates_valid_sparkle_appcast_xml(self):
        result = self.run_generator()
        self.assertEqual(result.returncode, 0, result.stderr)
        root = ET.parse(self.out).getroot()
        self.assertEqual(root.tag, "rss")
        channel = root.find("channel")
        self.assertIsNotNone(channel)
        self.assertEqual(
            channel.findtext("link"),
            "https://github.com/bharathvbcr/DevType/releases/latest/download/appcast.xml",
        )
        item = channel.find("item")
        self.assertIsNotNone(item)
        self.assertEqual(item.findtext(f"{SPARKLE_NS}version"), "123")
        self.assertEqual(item.findtext(f"{SPARKLE_NS}shortVersionString"), "1.7.0")
        self.assertEqual(item.findtext(f"{SPARKLE_NS}minimumSystemVersion"), "14.0")
        desc = item.findtext("description") or ""
        self.assertIn("<h1>DevType 1.7.0</h1>", desc)
        self.assertIn("<strong>Sparkle 2</strong>", desc)
        self.assertIn("<code>EdDSA</code>", desc)
        enclosure = item.find("enclosure")
        self.assertIsNotNone(enclosure)
        self.assertEqual(
            enclosure.attrib["url"],
            "https://github.com/bharathvbcr/DevType/releases/download/v1.7.0/DevType-1.7.0.dmg",
        )
        self.assertEqual(enclosure.attrib[f"{SPARKLE_NS}edSignature"], "ABC123EDDSASIG==")
        self.assertEqual(enclosure.attrib["length"], str(self.dmg.stat().st_size))
        self.assertEqual(enclosure.attrib["type"], "application/octet-stream")

    def test_rejects_non_https_feed_or_download_url(self):
        result = self.run_generator("--feed-url", "http://example.com/appcast.xml")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must use https://", result.stderr)

        result = self.run_generator("--download-url", "http://example.com/DevType.dmg")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must use https://", result.stderr)

    def test_rejects_prerelease_version_or_empty_signature(self):
        bad_ver = subprocess.run(
            [
                sys.executable,
                str(GENERATOR),
                "--version",
                "1.7.0-beta.1",
                "--build-version",
                "123",
                "--dmg",
                str(self.dmg),
                "--signature",
                "SIG==",
                "--notes",
                str(self.notes),
                "--output",
                str(self.out),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(bad_ver.returncode, 0)

        bad_sig = subprocess.run(
            [
                sys.executable,
                str(GENERATOR),
                "--version",
                "1.7.0",
                "--build-version",
                "123",
                "--dmg",
                str(self.dmg),
                "--signature",
                "   ",
                "--notes",
                str(self.notes),
                "--output",
                str(self.out),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(bad_sig.returncode, 0)


if __name__ == "__main__":
    unittest.main()
