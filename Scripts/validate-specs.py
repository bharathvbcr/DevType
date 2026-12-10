#!/usr/bin/env python3
"""Zero-dependency structural validator for DevType's 7-layer specifications."""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import sys

REQUIRED_MARKDOWN_FILES = (
    "spec.md",
    "plan.md",
    "tasks.md",
    "data-model.md",
    "research.md",
    "quickstart.md",
    "verification.md",
)
REQUIRED_CONTRACTS_DIR = "contracts"

HEADING_RE = re.compile(r"^(#{1,6})\s+(.+?)\s*$")
FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})")
SPEC_LINK_RE = re.compile(r"\[[^\]]+\]\(([^)\s]+)\)")


def _extract_index_entries(readme_path: Path) -> tuple[list[str], list[str]]:
    """Return (indexed_spec_dirs, errors) parsed from specs/README.md."""
    errors: list[str] = []
    if not readme_path.is_file():
        return [], [f"{readme_path}: missing specification index file"]

    try:
        text = readme_path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        return [], [f"{readme_path}: failed to read UTF-8 content ({exc})"]

    if not text.strip():
        return [], [f"{readme_path}: specification index file is empty"]

    entries: list[str] = []
    seen: set[str] = set()
    in_fence = False
    fence_char = ""

    for line_no, line in enumerate(text.splitlines(), start=1):
        fence_match = FENCE_RE.match(line)
        if fence_match:
            marker = fence_match.group(1)[0]
            if not in_fence:
                in_fence = True
                fence_char = marker
            elif marker == fence_char:
                in_fence = False
                fence_char = ""
            continue
        if in_fence:
            continue

        for match in SPEC_LINK_RE.finditer(line):
            raw_target = match.group(1)
            target = raw_target.split("#", 1)[0]
            if target.startswith("./"):
                target = target[2:]
            if not target.endswith("/spec.md"):
                continue
            spec_dir = target[: -len("/spec.md")]
            if not spec_dir or "/" in spec_dir:
                errors.append(
                    f"{readme_path}:{line_no}: invalid spec index target '{raw_target}'"
                )
                continue
            if spec_dir in seen:
                errors.append(
                    f"{readme_path}:{line_no}: duplicate spec index entry for '{spec_dir}'"
                )
                continue
            seen.add(spec_dir)
            entries.append(spec_dir)

    if not entries:
        errors.append(
            f"{readme_path}: no active specification entries pointing to '<spec-dir>/spec.md'"
        )

    return entries, errors


def _validate_markdown_file(path: Path) -> list[str]:
    """Validate that a markdown layer file is non-empty and has no empty sections."""
    errors: list[str] = []
    if not path.is_file():
        return [f"{path}: missing required layer file"]

    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        return [f"{path}: failed to read UTF-8 content ({exc})"]

    if not text.strip():
        return [f"{path}: markdown file is empty"]

    lines = text.splitlines()
    headings: list[tuple[int, int, str]] = []
    non_heading_body_lines = 0
    in_fence = False
    fence_char = ""

    for idx, line in enumerate(lines):
        fence_match = FENCE_RE.match(line)
        if fence_match:
            marker = fence_match.group(1)[0]
            if not in_fence:
                in_fence = True
                fence_char = marker
            elif marker == fence_char:
                in_fence = False
                fence_char = ""
            non_heading_body_lines += 1
            continue

        if in_fence:
            if line.strip():
                non_heading_body_lines += 1
            continue

        heading_match = HEADING_RE.match(line)
        if heading_match:
            headings.append((idx, len(heading_match.group(1)), heading_match.group(2)))
        elif line.strip():
            non_heading_body_lines += 1

    if not headings:
        errors.append(f"{path}: missing markdown heading")
    if non_heading_body_lines == 0:
        errors.append(f"{path}: contains headings only with no body content")

    for pos, (line_idx, level, title) in enumerate(headings):
        next_idx = headings[pos + 1][0] if pos + 1 < len(headings) else len(lines)
        next_level = headings[pos + 1][1] if pos + 1 < len(headings) else 0
        has_body = any(line.strip() for line in lines[line_idx + 1 : next_idx])
        # A parent heading immediately followed by a deeper subheading (e.g. H1 -> H2)
        # is valid; a heading followed by EOF or a peer/higher heading with no body is empty.
        if not has_body and (next_level == 0 or next_level <= level):
            errors.append(f"{path}:{line_idx + 1}: empty section '{title}'")

    return errors


def _validate_contracts_dir(contracts_dir: Path) -> list[str]:
    """Validate that contracts/ exists and contains at least one non-empty file."""
    if not contracts_dir.is_dir():
        return [f"{contracts_dir}: missing required '{REQUIRED_CONTRACTS_DIR}/' directory"]

    contract_files = [
        p
        for p in sorted(contracts_dir.rglob("*"))
        if p.is_file() and not p.name.startswith(".")
    ]
    if not contract_files:
        return [f"{contracts_dir}: directory contains no contract files"]

    errors: list[str] = []
    non_empty_count = 0
    for contract_file in contract_files:
        try:
            content = contract_file.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError) as exc:
            errors.append(f"{contract_file}: failed to read UTF-8 content ({exc})")
            continue
        if content.strip():
            non_empty_count += 1
        else:
            errors.append(f"{contract_file}: contract file is empty")

    if non_empty_count == 0 and not errors:
        errors.append(f"{contracts_dir}: directory contains no non-empty contract files")

    return errors


def validate_specs(specs_dir: Path) -> tuple[list[str], list[str]]:
    """Validate all specifications under specs_dir. Returns (spec_names, errors)."""
    if not specs_dir.is_dir():
        return [], [f"{specs_dir}: specifications directory does not exist"]

    spec_dirs = sorted(
        p
        for p in specs_dir.iterdir()
        if p.is_dir() and not p.name.startswith(".")
    )
    if not spec_dirs:
        return [], [f"{specs_dir}: no specification directories found"]

    errors: list[str] = []
    readme_path = specs_dir / "README.md"
    indexed_dirs, index_errors = _extract_index_entries(readme_path)
    errors.extend(index_errors)

    disk_names = [p.name for p in spec_dirs]
    disk_set = set(disk_names)
    indexed_set = set(indexed_dirs)

    for name in sorted(disk_set - indexed_set):
        errors.append(
            f"{readme_path}: specification directory '{name}' is missing from index"
        )
    for name in sorted(indexed_set - disk_set):
        errors.append(
            f"{readme_path}: index entry '{name}/spec.md' does not match any specification directory"
        )

    for spec_dir in spec_dirs:
        for filename in REQUIRED_MARKDOWN_FILES:
            errors.extend(_validate_markdown_file(spec_dir / filename))
        errors.extend(_validate_contracts_dir(spec_dir / REQUIRED_CONTRACTS_DIR))

    return disk_names, errors


def main(argv: list[str] | None = None) -> int:
    default_specs_dir = Path(__file__).resolve().parent.parent / "specs"
    parser = argparse.ArgumentParser(
        description="Validate DevType 7-layer specifications and specs/README.md index."
    )
    parser.add_argument(
        "--specs-dir",
        type=Path,
        default=default_specs_dir,
        help=f"Path to the specs directory (default: {default_specs_dir})",
    )
    args = parser.parse_args(argv)

    spec_names, errors = validate_specs(args.specs_dir)
    if errors:
        for error in errors:
            print(f"error: {error}", file=sys.stderr)
        print(
            f"Specification validation failed with {len(errors)} error(s).",
            file=sys.stderr,
        )
        return 1

    print(
        f"Validated {len(spec_names)} specification(s): {', '.join(spec_names)}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
