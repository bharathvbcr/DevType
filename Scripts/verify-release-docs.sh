#!/usr/bin/env bash
# Verify that Swift capability enums and public documentation stay aligned with
# docs/capabilities.json. Runs completely offline using POSIX tools + Python 3.
#
# Usage:
#   Scripts/verify-release-docs.sh [--tag vMAJOR.MINOR.PATCH] [repo-root]
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

usage() {
  echo "usage: $0 [--tag vMAJOR.MINOR.PATCH] [repo-root]" >&2
  exit 64
}

TAG=""
ROOT=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag)
      [[ $# -ge 2 ]] || usage
      TAG="$2"
      shift 2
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

python3 - "${ROOT}" "${TAG}" <<'PY'
from __future__ import annotations

import json
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
tag = sys.argv[2]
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

onboarding_cfg = manifest.get("onboardingSteps", {})
onboarding_steps = onboarding_cfg.get("steps", [])
onboarding_count = onboarding_cfg.get("count")
if onboarding_count != len(onboarding_steps):
    fail(
        f"docs/capabilities.json: onboardingSteps.count ({onboarding_count}) != "
        f"len(steps) ({len(onboarding_steps)})"
    )

param_cfg = manifest.get("parameterizedTriggers", {})
param_max_compiled = param_cfg.get("maxCompiled")
param_max_slots = param_cfg.get("maxSlots")
param_min_prefix = param_cfg.get("minPrefixLength")
param_slot_kinds = param_cfg.get("slotKinds", [])
if not isinstance(param_max_compiled, int) or isinstance(param_max_compiled, bool) or param_max_compiled <= 0:
    fail(f"docs/capabilities.json: invalid parameterizedTriggers.maxCompiled ({param_max_compiled!r})")
if not isinstance(param_max_slots, int) or isinstance(param_max_slots, bool) or param_max_slots <= 0:
    fail(f"docs/capabilities.json: invalid parameterizedTriggers.maxSlots ({param_max_slots!r})")
if not isinstance(param_min_prefix, int) or isinstance(param_min_prefix, bool) or param_min_prefix <= 0:
    fail(f"docs/capabilities.json: invalid parameterizedTriggers.minPrefixLength ({param_min_prefix!r})")
if not isinstance(param_slot_kinds, list) or not param_slot_kinds or not all(isinstance(k, str) for k in param_slot_kinds):
    fail(f"docs/capabilities.json: invalid parameterizedTriggers.slotKinds ({param_slot_kinds!r})")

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

onboarding_src = read_text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
if onboarding_src is not None:
    body = extract_enum_body(onboarding_src, "Step")
    if body is not None:
        src_steps: list[str] = []
        for line in top_level_lines(body):
            m = re.match(r"^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)\b", line)
            if m:
                src_steps.append(m.group(1))
        manifest_steps = [s["id"] for s in onboarding_steps]
        if src_steps != manifest_steps:
            fail(
                "PermissionOnboardingController.Step mismatch: Swift source has "
                f"{src_steps} ({len(src_steps)}), docs/capabilities.json has {manifest_steps} ({len(manifest_steps)})"
            )

param_src = read_text("Sources/ExpanderEngine/Matching/ParameterizedTrigger.swift")
if param_src is not None:
    max_compiled_match = re.search(r"\bstatic\s+let\s+maxCompiledParameterizedTriggers\s*=\s*(\d+)", param_src)
    if not max_compiled_match:
        fail("could not locate 'static let maxCompiledParameterizedTriggers' in ParameterizedTrigger.swift")
    else:
        src_max_compiled = int(max_compiled_match.group(1))
        if src_max_compiled != param_max_compiled:
            fail(
                "ParameterizedTriggerMatcher.maxCompiledParameterizedTriggers mismatch: "
                f"Swift source has {src_max_compiled}, docs/capabilities.json has {param_max_compiled}"
            )

    max_slots_match = re.search(r"\bstatic\s+let\s+maximumSlotCount\s*=\s*(\d+)", param_src)
    if not max_slots_match:
        fail("could not locate 'static let maximumSlotCount' in ParameterizedTrigger.swift")
    else:
        src_max_slots = int(max_slots_match.group(1))
        if src_max_slots != param_max_slots:
            fail(
                "ParameterizedTriggerTemplate.maximumSlotCount mismatch: "
                f"Swift source has {src_max_slots}, docs/capabilities.json has {param_max_slots}"
            )

    min_prefix_match = re.search(r"\bstatic\s+let\s+minimumPrefixLength\s*=\s*(\d+)", param_src)
    if not min_prefix_match:
        fail("could not locate 'static let minimumPrefixLength' in ParameterizedTrigger.swift")
    else:
        src_min_prefix = int(min_prefix_match.group(1))
        if src_min_prefix != param_min_prefix:
            fail(
                "ParameterizedTriggerTemplate.minimumPrefixLength mismatch: "
                f"Swift source has {src_min_prefix}, docs/capabilities.json has {param_min_prefix}"
            )

    slot_body = extract_enum_body(param_src, "ParameterizedSlotKind")
    if slot_body is not None:
        src_slot_kinds: list[str] = []
        for line in top_level_lines(slot_body):
            m = re.match(r"^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)\b", line)
            if m:
                src_slot_kinds.append(m.group(1))
        if src_slot_kinds != param_slot_kinds:
            fail(
                "ParameterizedSlotKind mismatch: Swift source has "
                f"{src_slot_kinds} ({len(src_slot_kinds)}), docs/capabilities.json has {param_slot_kinds} ({len(param_slot_kinds)})"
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
    if "parameterized trigger" not in user_guide.lower():
        fail("docs/USER_GUIDE.md omits parameterized trigger guidance")
    if isinstance(param_max_compiled, int) and not re.search(rf"\b{param_max_compiled}\b", user_guide):
        fail(f"docs/USER_GUIDE.md omits parameterized trigger cap '{param_max_compiled}'")
    if "%key:" not in user_guide or "trailing" not in user_guide.lower():
        fail("docs/USER_GUIDE.md omits trailing-only '%key:' macro guidance")

permissions_guide = read_text("docs/PERMISSIONS_GUIDE.md")
if permissions_guide is not None:
    expected_flow = " → ".join(s["title"] for s in onboarding_steps)
    if expected_flow and expected_flow not in permissions_guide:
        fail(f"docs/PERMISSIONS_GUIDE.md omits onboarding step flow '{expected_flow}'")
    for menu_label in ("Troubleshooting", "Diagnostics…", "Permission Recovery…"):
        if menu_label not in permissions_guide:
            fail(f"docs/PERMISSIONS_GUIDE.md omits menu item '{menu_label}'")

macro_ref = read_text("docs/MACRO_REFERENCE.md")
if macro_ref is not None:
    if isinstance(param_max_compiled, int) and not re.search(rf"\b{param_max_compiled}\b", macro_ref):
        fail(f"docs/MACRO_REFERENCE.md omits parameterized trigger cap '{param_max_compiled}'")
    if isinstance(param_max_slots, int) and not re.search(
        rf"\b{param_max_slots}(?:-slot|\s+slots?)\b", macro_ref, re.IGNORECASE
    ):
        fail(f"docs/MACRO_REFERENCE.md omits parameterized trigger slot limit '{param_max_slots}'")
    if isinstance(param_min_prefix, int) and not re.search(
        rf"\b{param_min_prefix}(?:-character|\s+characters?)\b", macro_ref, re.IGNORECASE
    ):
        fail(f"docs/MACRO_REFERENCE.md omits parameterized trigger minimum prefix '{param_min_prefix}'")
    for kind in param_slot_kinds:
        if f"`{kind}`" not in macro_ref:
            fail(f"docs/MACRO_REFERENCE.md omits parameterized slot kind '`{kind}`'")
    if "silentNoExpandDiagnostics" not in macro_ref:
        fail("docs/MACRO_REFERENCE.md omits 'silentNoExpandDiagnostics' over-budget reporting")
    if (
        "%key:" not in macro_ref
        or "trailing" not in macro_ref.lower()
        or "inject.refused.inlineKey" not in macro_ref
    ):
        fail("docs/MACRO_REFERENCE.md must document trailing-only '%key:' refusal ('inject.refused.inlineKey')")

docs_readme = read_text("docs/README.md")
if docs_readme is not None and isinstance(version, str):
    expected_release_link = f"releases/v{version}.md"
    if expected_release_link not in docs_readme:
        fail(f"docs/README.md omits release notes link '{expected_release_link}'")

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

if errors:
    for err in errors:
        print(f"error: {err}", file=sys.stderr)
    sys.exit(1)

print(
    f"ok: release docs verified against docs/capabilities.json "
    f"(v{version}, {tab_count} tabs, {hotkey_count} global hotkeys, {importer_count} importers, "
    f"{onboarding_count} onboarding steps, {param_max_compiled} max parameterized triggers)"
)
PY
