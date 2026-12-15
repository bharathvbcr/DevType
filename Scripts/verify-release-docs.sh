#!/usr/bin/env bash
# Verify that Swift capability enums and public documentation stay aligned with
# docs/capabilities.json. Runs completely offline using POSIX tools + Python 3.
#
# Usage:
#   Scripts/verify-release-docs.sh [--tag vMAJOR.MINOR.PATCH] [--check-cask-parity] [repo-root]
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

usage() {
  echo "usage: $0 [--tag vMAJOR.MINOR.PATCH] [--check-cask-parity] [repo-root]" >&2
  exit 64
}

TAG=""
CHECK_CASK_PARITY="0"
ROOT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      [[ $# -ge 2 ]] || usage
      TAG="$2"
      shift 2
      ;;
    --check-cask-parity)
      CHECK_CASK_PARITY="1"
      shift
      ;;
    -h|--help)
      usage
      ;;
    -*)
      usage
      ;;
    *)
      [[ -z "${ROOT}" ]] || usage
      ROOT="$1"
      shift
      ;;
  esac
done

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
[[ -d "${ROOT}" ]] || die "repository root not found: ${ROOT}"

MANIFEST="${ROOT}/docs/capabilities.json"
[[ -f "${MANIFEST}" ]] || die "capabilities manifest not found: ${MANIFEST}"

LATEST_TAG=""
if git -C "${ROOT}" rev-parse --git-dir >/dev/null 2>&1; then
  LATEST_TAG="$(git -C "${ROOT}" tag --merged HEAD --sort=-v:refname 'v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null | sed -n '1p' || true)"
fi

python3 - "${ROOT}" "${TAG}" "${CHECK_CASK_PARITY}" "${LATEST_TAG}" <<'PY'
from __future__ import annotations

import json
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
tag = sys.argv[2]
check_cask_parity = sys.argv[3] == "1"
latest_tag = sys.argv[4]
errors: list[str] = []


def fail(msg: str) -> None:
    errors.append(msg)


def read_text(rel_path: str) -> str | None:
    path = root / rel_path
    if not path.is_file():
        fail(f"missing required file: {rel_path}")
        return None
    return path.read_text(encoding="utf-8")


def extract_enum_body(text: str, enum_name: str) -> str | None:
    match = re.search(rf"\benum\s+{re.escape(enum_name)}\b[^{{]*\{{", text)
    if not match:
        fail(f"could not locate 'enum {enum_name}'")
        return None
    start = match.end()
    depth = 1
    i = start
    while i < len(text) and depth > 0:
        ch = text[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        i += 1
    if depth != 0:
        fail(f"unterminated 'enum {enum_name}' block")
        return None
    return text[start : i - 1]


def top_level_lines(body: str) -> list[str]:
    """Return lines at brace depth 0 inside an enum body (ignoring switch/property bodies)."""
    out: list[str] = []
    depth = 0
    for raw_line in body.splitlines():
        line = re.sub(r"//.*$", "", raw_line)
        if depth == 0:
            out.append(line)
        depth += line.count("{") - line.count("}")
    return out


manifest_path = root / "docs/capabilities.json"
try:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
except Exception as exc:
    print(f"error: failed to parse docs/capabilities.json: {exc}", file=sys.stderr)
    sys.exit(1)

version = manifest.get("version")
if not isinstance(version, str) or not re.fullmatch(r"\d+\.\d+\.\d+", version):
    fail(f"docs/capabilities.json: invalid version {version!r} (expected MAJOR.MINOR.PATCH)")

if tag:
    expected_tag = f"v{version}"
    if tag != expected_tag:
        fail(f"release tag '{tag}' does not match docs/capabilities.json version '{expected_tag}'")

# 1. Validate manifest internal counts
tabs_cfg = manifest.get("preferencesTabs", {})
tab_cases = tabs_cfg.get("cases", [])
tab_count = tabs_cfg.get("count")
if tab_count != len(tab_cases):
    fail(f"docs/capabilities.json: preferencesTabs.count ({tab_count}) != len(cases) ({len(tab_cases)})")

hotkeys_cfg = manifest.get("globalHotkeys", {})
hotkey_items = hotkeys_cfg.get("items", [])
hotkey_count = hotkeys_cfg.get("count")
if hotkey_count != len(hotkey_items):
    fail(f"docs/capabilities.json: globalHotkeys.count ({hotkey_count}) != len(items) ({len(hotkey_items)})")

importers_cfg = manifest.get("importers", {})
importer_formats = importers_cfg.get("formats", [])
importer_count = importers_cfg.get("count")
if importer_count != len(importer_formats):
    fail(f"docs/capabilities.json: importers.count ({importer_count}) != len(formats) ({len(importer_formats)})")

# 2. Validate Swift source enums against manifest
prefs_src = read_text("Sources/DevTypeAppCore/PreferencesWindowController.swift")
if prefs_src is not None:
    body = extract_enum_body(prefs_src, "PreferencesTab")
    if body is not None:
        src_tabs: list[str] = []
        for line in top_level_lines(body):
            m = re.match(r"^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)\b", line)
            if m:
                src_tabs.append(m.group(1))
        manifest_tabs = [c["id"] for c in tab_cases]
        if src_tabs != manifest_tabs:
            fail(
                "PreferencesTab mismatch: Swift source has "
                f"{src_tabs} ({len(src_tabs)}), docs/capabilities.json has {manifest_tabs} ({len(manifest_tabs)})"
            )

shortcuts_src = read_text("Sources/DevTypeAppCore/ShortcutReferenceWindowController.swift")
if shortcuts_src is not None:
    src_global_count = len(re.findall(r'shortcuts\.section\.global', shortcuts_src))
    if src_global_count != hotkey_count:
        fail(
            "ShortcutReferenceWindowController global hotkey count mismatch: "
            f"Swift source has {src_global_count}, docs/capabilities.json has {hotkey_count}"
        )

recorder_path = root / "Sources/DevTypeAppCore/ShortcutRecorder.swift"
if recorder_path.is_file():
    recorder_src = recorder_path.read_text(encoding="utf-8")
    body = extract_enum_body(recorder_src, "BuiltInHotkey")
    if body is not None:
        src_hotkeys: list[str] = []
        for line in top_level_lines(body):
            m = re.match(r"^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)\b", line)
            if m:
                src_hotkeys.append(m.group(1))
        manifest_hotkeys = [h["id"] for h in hotkey_items]
        if src_hotkeys != manifest_hotkeys:
            fail(
                "BuiltInHotkey mismatch: Swift source has "
                f"{src_hotkeys} ({len(src_hotkeys)}), docs/capabilities.json has {manifest_hotkeys} ({len(manifest_hotkeys)})"
            )

importer_src = read_text("Sources/ExpanderEngine/Sync/SnippetImporter.swift")
if importer_src is not None:
    body = extract_enum_body(importer_src, "SourceKind")
    if body is not None:
        src_importers: list[tuple[str, str]] = []
        for line in top_level_lines(body):
            m = re.match(r'^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*"([^"]+)"', line)
            if m:
                src_importers.append((m.group(1), m.group(2)))
        manifest_importers = [(f["id"], f["name"]) for f in importer_formats]
        if src_importers != manifest_importers:
            fail(
                "SnippetImporter.SourceKind mismatch: Swift source has "
                f"{src_importers} ({len(src_importers)}), docs/capabilities.json has {manifest_importers} ({len(manifest_importers)})"
            )

# 3. Validate documentation files against manifest
importer_names = [f["name"] for f in importer_formats]
tab_titles = [c["title"] for c in tab_cases]
# A hotkey with no default binding (defaultShortcut null) has no key caps to document.
hotkey_shortcuts = [h["defaultShortcut"] for h in hotkey_items if h.get("defaultShortcut")]

readme = read_text("README.md")
if readme is not None:
    for name in importer_names:
        if name not in readme:
            fail(f"README.md omits declared importer '{name}'")
    for shortcut in hotkey_shortcuts:
        if shortcut not in readme:
            fail(f"README.md omits declared global hotkey '{shortcut}'")
    if "Preferences → Snippets" not in readme:
        fail("README.md omits 'Preferences → Snippets' import/export path")

user_guide = read_text("docs/USER_GUIDE.md")
if user_guide is not None:
    expected_tabs_phrase = f"{tab_count} dedicated tabs"
    if expected_tabs_phrase not in user_guide:
        fail(f"docs/USER_GUIDE.md must state '{expected_tabs_phrase}'")
    for title in tab_titles:
        if f"**{title}**" not in user_guide:
            fail(f"docs/USER_GUIDE.md omits Preferences tab '**{title}**'")
    for name in importer_names:
        if name not in user_guide:
            fail(f"docs/USER_GUIDE.md omits declared importer '{name}'")
    for shortcut in hotkey_shortcuts:
        if shortcut not in user_guide:
            fail(f"docs/USER_GUIDE.md omits declared global hotkey '{shortcut}'")
    if "Preferences → Snippets" not in user_guide:
        fail("docs/USER_GUIDE.md omits 'Preferences → Snippets' import/export path")

support = read_text("SUPPORT.md")
if support is not None:
    for name in importer_names:
        if name not in support:
            fail(f"SUPPORT.md omits declared importer '{name}'")
    if "Preferences → Snippets" not in support:
        fail("SUPPORT.md omits 'Preferences → Snippets' import/export path")

index_html = read_text("docs/index.html")
if index_html is not None:
    import_list_match = re.search(
        r'<ul[^>]*aria-label="Supported import sources"[^>]*>(.*?)</ul>',
        index_html,
        re.DOTALL,
    )
    if not import_list_match:
        fail("docs/index.html missing 'Supported import sources' list")
    else:
        list_html = import_list_match.group(1)
        for name in importer_names:
            if f"<li>{name}</li>" not in list_html:
                fail(f"docs/index.html Supported import sources omits '<li>{name}</li>'")
    if "Speak Selection" not in index_html:
        fail("docs/index.html omits 'Speak Selection'")
    if "Preferences → Snippets" not in index_html:
        fail("docs/index.html omits 'Preferences → Snippets'")

changelog_path = root / "CHANGELOG.md"
if changelog_path.is_file():
    changelog = changelog_path.read_text(encoding="utf-8")
    if f"## [{version}]" not in changelog:
        fail(f"CHANGELOG.md omits release heading '## [{version}]'")

# 4. Validate Homebrew Cask version parity
cask_path = root / "Casks/devtype.rb"
if check_cask_parity or (not tag and cask_path.is_file()):
    cask_text = read_text("Casks/devtype.rb")
    if cask_text is not None:
        cask_match = re.search(r'^\s*version\s+"(\d+\.\d+\.\d+)"\s*$', cask_text, re.MULTILINE)
        if not cask_match:
            fail("Casks/devtype.rb: missing or invalid SemVer version stanza")
        else:
            cask_version = cask_match.group(1)
            if check_cask_parity:
                if isinstance(version, str) and cask_version != version:
                    fail(
                        f"Casks/devtype.rb version '{cask_version}' does not match "
                        f"docs/capabilities.json version '{version}'"
                    )
            else:
                if latest_tag and re.fullmatch(r"v\d+\.\d+\.\d+", latest_tag):
                    latest_tag_version = latest_tag[1:]
                    if cask_version != latest_tag_version:
                        fail(
                            f"Casks/devtype.rb version '{cask_version}' does not match "
                            f"latest reachable release tag '{latest_tag}'"
                        )
                if isinstance(version, str) and cask_version != version:
                    cask_tuple = tuple(int(p) for p in cask_version.split("."))
                    manifest_tuple = tuple(int(p) for p in version.split("."))
                    if cask_tuple < manifest_tuple:
                        print(
                            f"warning: Casks/devtype.rb ({cask_version}) lags "
                            f"docs/capabilities.json ({version}); Homebrew Cask updates "
                            "after a tagged GitHub Release publishes",
                            file=sys.stderr,
                        )
                    else:
                        print(
                            f"warning: Casks/devtype.rb ({cask_version}) differs from "
                            f"docs/capabilities.json ({version})",
                            file=sys.stderr,
                        )

if errors:
    for err in errors:
        print(f"error: {err}", file=sys.stderr)
    sys.exit(1)

print(
    f"ok: release docs verified against docs/capabilities.json "
    f"(v{version}, {tab_count} tabs, {hotkey_count} global hotkeys, {importer_count} importers)"
)
PY
