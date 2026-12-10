#!/usr/bin/env python3
"""Unit tests for Scripts/validate-specs.py."""
from __future__ import annotations

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT_PATH = Path(__file__).with_name("validate-specs.py")
REPO_ROOT = SCRIPT_PATH.parent.parent

REQUIRED_MARKDOWN_FILES = (
    "spec.md",
    "plan.md",
    "tasks.md",
    "data-model.md",
    "research.md",
    "quickstart.md",
    "verification.md",
)


def create_valid_specs_tree(root: Path, spec_names: tuple[str, ...] = ("001-sample-spec",)) -> Path:
    specs_dir = root / "specs"
    specs_dir.mkdir(parents=True, exist_ok=True)
    rows = []
    for index, name in enumerate(spec_names, start=1):
        spec_dir = specs_dir / name
        spec_dir.mkdir()
        for filename in REQUIRED_MARKDOWN_FILES:
            (spec_dir / filename).write_text(
                f"# {filename}\n\n## Overview\n\nContent for {name}/{filename}.\n",
                encoding="utf-8",
            )
        contracts_dir = spec_dir / "contracts"
        contracts_dir.mkdir()
        (contracts_dir / "service.yaml").write_text(
            "# Contract fixture\nservice: sample\n",
            encoding="utf-8",
        )
        rows.append(
            f"| `{index:03d}` | Sample {index} | Scope | Shipped | [`{name}/spec.md`]({name}/spec.md) |"
        )

    readme = (
        "# Specifications\n\n"
        "## Active Specifications\n\n"
        "| ID | Title | Scope | State | Entry |\n"
        "| :--- | :--- | :--- | :--- | :--- |\n"
        + "\n".join(rows)
        + "\n"
    )
    (specs_dir / "README.md").write_text(readme, encoding="utf-8")
    return specs_dir


class ValidateSpecsTests(unittest.TestCase):
    def run_validator(self, specs_dir: Path | None = None) -> subprocess.CompletedProcess[str]:
        cmd = [sys.executable, str(SCRIPT_PATH)]
        if specs_dir is not None:
            cmd.extend(["--specs-dir", str(specs_dir)])
        return subprocess.run(
            cmd,
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )

    def test_repository_specs_pass(self) -> None:
        result = self.run_validator()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("001-snippet-expansion-and-secrets", result.stdout)
        self.assertIn("002-voice-dictation-and-ai-actions", result.stdout)

    def test_synthetic_valid_tree_passes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-valid-") as tmp:
            specs_dir = create_valid_specs_tree(Path(tmp))
            result = self.run_validator(specs_dir)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Validated 1 specification(s)", result.stdout)

    def test_missing_each_required_markdown_file_fails(self) -> None:
        for missing_file in REQUIRED_MARKDOWN_FILES:
            with self.subTest(missing_file=missing_file):
                with tempfile.TemporaryDirectory(prefix="devtype-specs-missing-") as tmp:
                    specs_dir = create_valid_specs_tree(Path(tmp))
                    (specs_dir / "001-sample-spec" / missing_file).unlink()
                    result = self.run_validator(specs_dir)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(missing_file, result.stderr)

    def test_missing_contracts_directory_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-nocontracts-") as tmp:
            specs_dir = create_valid_specs_tree(Path(tmp))
            contracts = specs_dir / "001-sample-spec" / "contracts"
            for child in contracts.iterdir():
                child.unlink()
            contracts.rmdir()
            result = self.run_validator(specs_dir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("contracts", result.stderr)

    def test_empty_contracts_directory_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-emptycontracts-") as tmp:
            specs_dir = create_valid_specs_tree(Path(tmp))
            for child in (specs_dir / "001-sample-spec" / "contracts").iterdir():
                child.unlink()
            result = self.run_validator(specs_dir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("no contract files", result.stderr)

    def test_empty_markdown_file_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-emptyfile-") as tmp:
            specs_dir = create_valid_specs_tree(Path(tmp))
            (specs_dir / "001-sample-spec" / "plan.md").write_text("   \n\n", encoding="utf-8")
            result = self.run_validator(specs_dir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("plan.md: markdown file is empty", result.stderr)

    def test_empty_section_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-emptysec-") as tmp:
            specs_dir = create_valid_specs_tree(Path(tmp))
            (specs_dir / "001-sample-spec" / "research.md").write_text(
                "# Research\n\n## Section One\n\n## Section Two\n\nBody text.\n",
                encoding="utf-8",
            )
            result = self.run_validator(specs_dir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("empty section 'Section One'", result.stderr)

    def test_trailing_empty_section_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-trailing-") as tmp:
            specs_dir = create_valid_specs_tree(Path(tmp))
            (specs_dir / "001-sample-spec" / "tasks.md").write_text(
                "# Tasks\n\n## Phase 1\n\nDone.\n\n## Phase 2\n",
                encoding="utf-8",
            )
            result = self.run_validator(specs_dir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("empty section 'Phase 2'", result.stderr)

    def test_parent_heading_before_child_subheading_passes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-subhead-") as tmp:
            specs_dir = create_valid_specs_tree(Path(tmp))
            (specs_dir / "001-sample-spec" / "spec.md").write_text(
                "# Feature\n## 1. Stories\n### Story A\n\nDetails here.\n",
                encoding="utf-8",
            )
            result = self.run_validator(specs_dir)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_missing_readme_index_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-noreadme-") as tmp:
            specs_dir = create_valid_specs_tree(Path(tmp))
            (specs_dir / "README.md").unlink()
            result = self.run_validator(specs_dir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("missing specification index file", result.stderr)

    def test_unindexed_spec_directory_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-unindexed-") as tmp:
            specs_dir = create_valid_specs_tree(Path(tmp), ("001-sample-spec", "002-extra-spec"))
            readme = specs_dir / "README.md"
            lines = [
                line for line in readme.read_text(encoding="utf-8").splitlines()
                if "002-extra-spec" not in line
            ]
            readme.write_text("\n".join(lines) + "\n", encoding="utf-8")
            result = self.run_validator(specs_dir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("002-extra-spec", result.stderr)
            self.assertIn("missing from index", result.stderr)

    def test_broken_readme_index_entry_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-brokenidx-") as tmp:
            specs_dir = create_valid_specs_tree(Path(tmp))
            readme = specs_dir / "README.md"
            readme.write_text(
                readme.read_text(encoding="utf-8")
                + "| `999` | Ghost | None | Draft | [`999-ghost/spec.md`](999-ghost/spec.md) |\n",
                encoding="utf-8",
            )
            result = self.run_validator(specs_dir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("999-ghost/spec.md", result.stderr)

    def test_empty_specs_directory_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="devtype-specs-none-") as tmp:
            specs_dir = Path(tmp) / "specs"
            specs_dir.mkdir()
            (specs_dir / "README.md").write_text("# Specifications\n", encoding="utf-8")
            result = self.run_validator(specs_dir)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("no specification directories found", result.stderr)


if __name__ == "__main__":
    unittest.main()
