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

REACHABLE_TAGS=""
if git -C "${ROOT}" rev-parse --git-dir >/dev/null 2>&1; then
  REACHABLE_TAGS="$(git -C "${ROOT}" tag --merged HEAD --sort=-v:refname 'v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null || true)"
fi

python3 - "${ROOT}" "${TAG}" "${CHECK_CASK_PARITY}" "${REACHABLE_TAGS}" <<'PY'
from __future__ import annotations

import json
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
tag = sys.argv[2]
check_cask_parity = sys.argv[3] == "1"
reachable_tags = [line.strip() for line in sys.argv[4].splitlines() if re.fullmatch(r"v\d+\.\d+\.\d+", line.strip())]
errors: list[str] = []


def fail(msg: str) -> None:
    errors.append(msg)


def read_text(rel_path: str) -> str | None:
    path = root / rel_path
    if not path.is_file():
        fail(f"missing required file: {rel_path}")
        return None
    return path.read_text(encoding="utf-8")


def extract_block(text: str, pattern: str, label: str) -> str | None:
    match = re.search(pattern, text)
    if not match:
        fail(f"could not locate {label}")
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
        fail(f"unterminated {label} block")
        return None
    return text[start : i - 1]


def extract_enum_body(text: str, enum_name: str) -> str | None:
    return extract_block(
        text,
        rf"\benum\s+{re.escape(enum_name)}\b[^{{]*\{{",
        f"'enum {enum_name}'",
    )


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

def semver_tuple(ver: str) -> tuple[int, int, int]:
    major, minor, patch = ver.split(".")
    return (int(major), int(minor), int(patch))


published_version = manifest.get("publishedVersion")
if not isinstance(published_version, str) or not re.fullmatch(r"\d+\.\d+\.\d+", published_version):
    fail(f"docs/capabilities.json: invalid publishedVersion {published_version!r} (expected MAJOR.MINOR.PATCH)")
    published_version = None

next_version = manifest.get("nextVersion")
if next_version is not None:
    if not isinstance(next_version, str) or not re.fullmatch(r"\d+\.\d+\.\d+", next_version):
        fail(f"docs/capabilities.json: invalid nextVersion {next_version!r} (expected MAJOR.MINOR.PATCH or null)")
        next_version = None
    elif published_version is not None and semver_tuple(next_version) <= semver_tuple(published_version):
        fail(
            f"docs/capabilities.json: nextVersion '{next_version}' must be greater than "
            f"publishedVersion '{published_version}'"
        )

if tag:
    allowed_tags: list[str] = []
    if published_version is not None:
        allowed_tags.append(f"v{published_version}")
    if next_version is not None:
        allowed_tags.append(f"v{next_version}")
    if allowed_tags and tag not in allowed_tags:
        fail(
            f"release tag '{tag}' does not match docs/capabilities.json "
            f"publishedVersion/nextVersion ({', '.join(allowed_tags)})"
        )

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

exporters_cfg = manifest.get("exporters", {})
exporter_formats = exporters_cfg.get("formats", [])
exporter_count = exporters_cfg.get("count")
if exporter_count != len(exporter_formats):
    fail(f"docs/capabilities.json: exporters.count ({exporter_count}) != len(formats) ({len(exporter_formats)})")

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

app_filter_cfg = manifest.get("appFilterModes", {})
app_filter_modes = app_filter_cfg.get("modes", [])
app_filter_count = app_filter_cfg.get("count")
if app_filter_count != len(app_filter_modes) or not app_filter_modes:
    fail(
        f"docs/capabilities.json: appFilterModes.count ({app_filter_count}) != "
        f"len(modes) ({len(app_filter_modes)})"
    )

per_app_rules_cfg = manifest.get("perAppRules")
if not isinstance(per_app_rules_cfg, dict):
    fail("docs/capabilities.json: missing 'perAppRules' object")
    per_app_rules_cfg = {}
else:
    if not isinstance(per_app_rules_cfg.get("fileName"), str) or not per_app_rules_cfg["fileName"].strip():
        fail("docs/capabilities.json: perAppRules.fileName must be a non-empty string")
    rules_schema = per_app_rules_cfg.get("schemaVersion")
    if not isinstance(rules_schema, int) or isinstance(rules_schema, bool) or rules_schema <= 0:
        fail(f"docs/capabilities.json: invalid perAppRules.schemaVersion ({rules_schema!r})")
    for key in ("supportsEnablement", "supportsTriggerOverrides", "supportsDeliveryOverrides"):
        if not isinstance(per_app_rules_cfg.get(key), bool):
            fail(f"docs/capabilities.json: perAppRules.{key} must be a boolean")

invocation_cfg = manifest.get("invocationModes", {})
invocation_modes = invocation_cfg.get("modes", [])
invocation_count = invocation_cfg.get("count")
if invocation_count != len(invocation_modes) or not invocation_modes:
    fail(
        f"docs/capabilities.json: invocationModes.count ({invocation_count}) != "
        f"len(modes) ({len(invocation_modes)})"
    )

secret_sync_cfg = manifest.get("secretSync")
if not isinstance(secret_sync_cfg, dict):
    fail("docs/capabilities.json: missing 'secretSync' object")
    secret_sync_cfg = {}
else:
    for key in ("fileName", "containerFormat"):
        if not isinstance(secret_sync_cfg.get(key), str) or not secret_sync_cfg[key].strip():
            fail(f"docs/capabilities.json: secretSync.{key} must be a non-empty string")
    for key in ("optIn", "preservedOnRelocation", "includedInFullPackageExportByDefault"):
        if not isinstance(secret_sync_cfg.get(key), bool):
            fail(f"docs/capabilities.json: secretSync.{key} must be a boolean")

updates_cfg = manifest.get("updates")
if not isinstance(updates_cfg, dict):
    fail("docs/capabilities.json: missing 'updates' object")
    updates_cfg = {}
else:
    for key in (
        "automaticCheckDefault",
        "automaticCheckOptOut",
        "telemetry",
        "inAppInstall",
        "requiresUserConfirmation",
        "sha256Verified",
        "notarizationVerified",
        "rollbackSupported",
    ):
        if not isinstance(updates_cfg.get(key), bool):
            fail(f"docs/capabilities.json: updates.{key} must be a boolean")
    interval_hours = updates_cfg.get("checkIntervalHours")
    if not isinstance(interval_hours, int) or isinstance(interval_hours, bool) or interval_hours <= 0:
        fail("docs/capabilities.json: updates.checkIntervalHours must be a positive integer")

signing_cfg = manifest.get("releaseSigning")
if not isinstance(signing_cfg, dict):
    fail("docs/capabilities.json: missing 'releaseSigning' object")
    signing_cfg = {}
else:
    for key in ("developerIdSigned", "appleNotarized", "stapled", "slsaProvenanceAttested"):
        if not isinstance(signing_cfg.get(key), bool):
            fail(f"docs/capabilities.json: releaseSigning.{key} must be a boolean")
    req_secrets = signing_cfg.get("requiredSecrets")
    if not isinstance(req_secrets, list) or not req_secrets or not all(isinstance(s, str) and s for s in req_secrets):
        fail("docs/capabilities.json: releaseSigning.requiredSecrets must be a non-empty string array")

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

exporter_src = read_text("Sources/DevTypeAppCore/LibraryExporter.swift")
if exporter_src is not None:
    body = extract_enum_body(exporter_src, "Choice")
    if body is not None:
        src_exporters: list[str] = []
        for line in top_level_lines(body):
            m = re.match(r"^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)\b", line)
            if m:
                src_exporters.append(m.group(1))
        manifest_exporters = [f["id"] for f in exporter_formats]
        if src_exporters != manifest_exporters:
            fail(
                "LibraryExporter.Choice mismatch: Swift source has "
                f"{src_exporters} ({len(src_exporters)}), docs/capabilities.json has {manifest_exporters} ({len(manifest_exporters)})"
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

app_mute_src = read_text("Sources/ExpanderEngine/Models/AppMuteStore.swift")
if app_mute_src is not None:
    body = extract_enum_body(app_mute_src, "AppMuteFilterMode")
    if body is not None:
        src_filter_modes: list[str] = []
        for line in top_level_lines(body):
            m = re.match(r"^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)\b", line)
            if m:
                src_filter_modes.append(m.group(1))
        manifest_filter_modes = [m["id"] for m in app_filter_modes]
        if src_filter_modes != manifest_filter_modes:
            fail(
                "AppMuteFilterMode mismatch: Swift source has "
                f"{src_filter_modes} ({len(src_filter_modes)}), docs/capabilities.json has {manifest_filter_modes} ({len(manifest_filter_modes)})"
            )

app_rule_src = read_text("Sources/ExpanderEngine/Models/AppRuleStore.swift")
if app_rule_src is not None:
    body = extract_enum_body(app_rule_src, "AppFilterMode")
    if body is not None:
        src_rule_modes: list[str] = []
        for line in top_level_lines(body):
            m = re.match(r"^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)\b", line)
            if m:
                src_rule_modes.append(m.group(1))
        manifest_rule_modes = [m["ruleStoreId"] for m in app_filter_modes]
        if src_rule_modes != manifest_rule_modes:
            fail(
                "AppFilterMode mismatch: Swift source has "
                f"{src_rule_modes} ({len(src_rule_modes)}), docs/capabilities.json has {manifest_rule_modes} ({len(manifest_rule_modes)})"
            )
    schema_match = re.search(r"\bstatic\s+let\s+persistenceSchemaVersion\s*=\s*(\d+)", app_rule_src)
    if not schema_match:
        fail("could not locate 'static let persistenceSchemaVersion' in AppRuleStore.swift")
    elif per_app_rules_cfg.get("schemaVersion") != int(schema_match.group(1)):
        fail(
            "AppRuleStore.persistenceSchemaVersion mismatch: Swift source has "
            f"{schema_match.group(1)}, docs/capabilities.json has {per_app_rules_cfg.get('schemaVersion')}"
        )

snippet_model_src = read_text("Sources/ExpanderEngine/Models/SnippetModel.swift")
if snippet_model_src is not None:
    body = extract_enum_body(snippet_model_src, "InvocationMode")
    if body is not None:
        src_invocations: list[str] = []
        for line in top_level_lines(body):
            m = re.match(r"^\s*case\s+([A-Za-z_][A-Za-z0-9_]*)\b", line)
            if m:
                src_invocations.append(m.group(1))
        manifest_invocations = [m["id"] for m in invocation_modes]
        if src_invocations != manifest_invocations:
            fail(
                "SnippetModel.InvocationMode mismatch: Swift source has "
                f"{src_invocations} ({len(src_invocations)}), docs/capabilities.json has {manifest_invocations} ({len(manifest_invocations)})"
            )

secret_sync_src = read_text("Sources/ExpanderEngine/Models/SecretSyncVault.swift")
if secret_sync_src is not None and secret_sync_cfg:
    fmt_match = re.search(r'\bstatic\s+let\s+containerFormat\s*=\s*"([^"]+)"', secret_sync_src)
    if not fmt_match:
        fail("could not locate 'static let containerFormat' in SecretSyncVault.swift")
    elif fmt_match.group(1) != secret_sync_cfg.get("containerFormat"):
        fail(
            "SecretSyncVault.containerFormat mismatch: Swift source has "
            f"{fmt_match.group(1)!r}, docs/capabilities.json has {secret_sync_cfg.get('containerFormat')!r}"
        )

relocation_src = read_text("Sources/ExpanderEngine/Models/SnippetStore+Relocation.swift")
if relocation_src is not None and secret_sync_cfg.get("preservedOnRelocation"):
    vault_name = secret_sync_cfg.get("fileName", "secrets.syncvault")
    if vault_name not in relocation_src:
        fail(
            f"SnippetStore+Relocation.swift omits '{vault_name}' declared in docs/capabilities.json secretSync"
        )

update_prefs_src = read_text("Sources/ExpanderEngine/Updates/UpdatePreferences.swift")
if update_prefs_src is not None and isinstance(updates_cfg.get("automaticCheckDefault"), bool):
    prop_body = extract_block(
        update_prefs_src,
        r"\bpublic\s+static\s+var\s+automaticCheckEnabled\s*:\s*Bool\s*\{",
        "'UpdatePreferences.automaticCheckEnabled'",
    )
    if prop_body is not None:
        guard_match = re.search(
            r"guard\s+defaults\.object\(forKey:\s*automaticCheckEnabledKey\)\s*!=\s*nil\s+else\s*\{\s*return\s+(true|false)\s*\}",
            prop_body,
        )
        if guard_match:
            src_auto_default = guard_match.group(1) == "true"
        elif re.search(r"defaults\.bool\(forKey:\s*automaticCheckEnabledKey\)", prop_body):
            src_auto_default = False
        else:
            src_auto_default = None
            fail("UpdatePreferences.swift: could not determine automaticCheckEnabled default")
        if src_auto_default is not None and src_auto_default != updates_cfg["automaticCheckDefault"]:
            fail(
                "UpdatePreferences.automaticCheckEnabled default mismatch: "
                f"Swift source defaults to {src_auto_default}, docs/capabilities.json has {updates_cfg['automaticCheckDefault']}"
            )

release_yml = read_text(".github/workflows/release.yml")
if release_yml is not None and signing_cfg:
    req_secrets = signing_cfg.get("requiredSecrets", [])
    if signing_cfg.get("developerIdSigned") or signing_cfg.get("appleNotarized"):
        if "./Scripts/release.sh" not in release_yml:
            fail(".github/workflows/release.yml omits './Scripts/release.sh'")
        if "missing required release environment secret" not in release_yml:
            fail(".github/workflows/release.yml omits required release environment secret guard")
        for secret in req_secrets:
            if f"secrets.{secret}" not in release_yml:
                fail(f".github/workflows/release.yml omits secret reference 'secrets.{secret}'")
            if not re.search(rf"for\s+var\s+in\b[^;]*\b{re.escape(secret)}\b", release_yml, re.DOTALL):
                fail(f".github/workflows/release.yml does not require secret '{secret}' in signing preflight loop")
    if signing_cfg.get("appleNotarized") and "notarytool store-credentials" not in release_yml:
        fail(".github/workflows/release.yml omits 'notarytool store-credentials' notarization setup")
    if signing_cfg.get("slsaProvenanceAttested") and "actions/attest-build-provenance@" not in release_yml:
        fail(".github/workflows/release.yml omits 'actions/attest-build-provenance@' provenance attestation")

# 3. Validate documentation files against manifest
importer_names = [f["name"] for f in importer_formats]
exporter_names = [f["name"] for f in exporter_formats]
tab_titles = [c["title"] for c in tab_cases]
hotkey_titles = [h["title"] for h in hotkey_items]
# A hotkey with no default binding (defaultShortcut null) has no key caps to document,
# but its title must still appear in user-facing docs.
hotkey_shortcuts = [h["defaultShortcut"] for h in hotkey_items if h.get("defaultShortcut")]

readme = read_text("README.md")
if readme is not None:
    readme_lower = readme.lower()
    for name in importer_names:
        if name not in readme:
            fail(f"README.md omits declared importer '{name}'")
    for name in exporter_names:
        if name not in readme:
            fail(f"README.md omits declared exporter '{name}'")
    for shortcut in hotkey_shortcuts:
        if shortcut not in readme:
            fail(f"README.md omits declared global hotkey '{shortcut}'")
    for title in hotkey_titles:
        if title.lower() not in readme_lower:
            fail(f"README.md omits declared global hotkey title '{title}'")
    if "Preferences → Snippets" not in readme:
        fail("README.md omits 'Preferences → Snippets' import/export path")

user_guide = read_text("docs/USER_GUIDE.md")
if user_guide is not None:
    user_guide_lower = user_guide.lower()
    expected_tabs_phrase = f"{tab_count} dedicated tabs"
    if expected_tabs_phrase not in user_guide:
        fail(f"docs/USER_GUIDE.md must state '{expected_tabs_phrase}'")
    for title in tab_titles:
        if f"**{title}**" not in user_guide:
            fail(f"docs/USER_GUIDE.md omits Preferences tab '**{title}**'")
    for name in importer_names:
        if name not in user_guide:
            fail(f"docs/USER_GUIDE.md omits declared importer '{name}'")
    for name in exporter_names:
        if name not in user_guide:
            fail(f"docs/USER_GUIDE.md omits declared exporter '{name}'")
    for shortcut in hotkey_shortcuts:
        if shortcut not in user_guide:
            fail(f"docs/USER_GUIDE.md omits declared global hotkey '{shortcut}'")
    for title in hotkey_titles:
        if title.lower() not in user_guide_lower:
            fail(f"docs/USER_GUIDE.md omits declared global hotkey title '{title}'")
    if "Preferences → Snippets" not in user_guide:
        fail("docs/USER_GUIDE.md omits 'Preferences → Snippets' import/export path")
    if "parameterized trigger" not in user_guide.lower():
        fail("docs/USER_GUIDE.md omits parameterized trigger guidance")
    if isinstance(param_max_compiled, int) and not re.search(rf"\b{param_max_compiled}\b", user_guide):
        fail(f"docs/USER_GUIDE.md omits parameterized trigger cap '{param_max_compiled}'")
    if "%key:" not in user_guide or "trailing" not in user_guide.lower():
        fail("docs/USER_GUIDE.md omits trailing-only '%key:' macro guidance")

    if updates_cfg.get("automaticCheckDefault") and updates_cfg.get("automaticCheckOptOut"):
        if "opt-out" not in user_guide_lower:
            fail("docs/USER_GUIDE.md must document automatic update checks as opt-out")
    if updates_cfg.get("requiresUserConfirmation"):
        if "confirmation" not in user_guide_lower:
            fail("docs/USER_GUIDE.md must state that update installation requires user confirmation")
    if signing_cfg.get("developerIdSigned") and "developer id" not in user_guide_lower:
        fail("docs/USER_GUIDE.md omits Developer ID signing")
    if signing_cfg.get("appleNotarized") and "notarized" not in user_guide_lower:
        fail("docs/USER_GUIDE.md omits Apple notarization")
    if signing_cfg.get("slsaProvenanceAttested") and "provenance" not in user_guide_lower:
        fail("docs/USER_GUIDE.md omits build provenance")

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
if docs_readme is not None:
    for tracked_version in [v for v in (published_version, next_version) if isinstance(v, str)]:
        expected_release_link = f"releases/v{tracked_version}.md"
        if expected_release_link not in docs_readme:
            fail(f"docs/README.md omits release notes link '{expected_release_link}'")

support = read_text("SUPPORT.md")
if support is not None:
    for name in importer_names:
        if name not in support:
            fail(f"SUPPORT.md omits declared importer '{name}'")
    for name in exporter_names:
        if name not in support:
            fail(f"SUPPORT.md omits declared exporter '{name}'")
    if "Preferences → Snippets" not in support:
        fail("SUPPORT.md omits 'Preferences → Snippets' import/export path")

security_md = read_text("SECURITY.md")
if security_md is not None:
    security_lower = security_md.lower()
    update_row_match = re.search(
        r"^\|\s*\*\*Update check\*\*\s*\|([^|]*)\|([^|]*)\|",
        security_md,
        re.IGNORECASE | re.MULTILINE,
    )
    if not update_row_match:
        fail("SECURITY.md missing '**Update check**' table row")
    else:
        default_col = update_row_match.group(1).strip().lower()
        detail_col = update_row_match.group(2).strip().lower()
        if updates_cfg.get("automaticCheckDefault"):
            if not re.search(r"\bon\b", default_col) or re.search(r"\boff\b", default_col):
                fail(f"SECURITY.md Update check default must be On (got {update_row_match.group(1).strip()!r})")
        if updates_cfg.get("automaticCheckOptOut") and "opt-out" not in default_col:
            fail(f"SECURITY.md Update check default must state opt-out (got {update_row_match.group(1).strip()!r})")
        if updates_cfg.get("telemetry") is False and "zero telemetry" not in detail_col and "no telemetry" not in detail_col:
            fail("SECURITY.md Update check row must state zero/no telemetry")
        if updates_cfg.get("requiresUserConfirmation") and "confirmation" not in detail_col:
            fail("SECURITY.md Update check row must state that installation requires user confirmation")
        if updates_cfg.get("inAppInstall"):
            if updates_cfg.get("sha256Verified") and "sha-256" not in detail_col:
                fail("SECURITY.md Update check row must document SHA-256 verification")
            if updates_cfg.get("notarizationVerified") and "notariz" not in detail_col:
                fail("SECURITY.md Update check row must document notarization checks")
            if updates_cfg.get("rollbackSupported") and "rollback" not in detail_col:
                fail("SECURITY.md Update check row must document rollback support")
    if signing_cfg.get("developerIdSigned") and "developer id application" not in security_lower:
        fail("SECURITY.md omits 'Developer ID Application' release signing")
    if signing_cfg.get("appleNotarized") and "notarized" not in security_lower:
        fail("SECURITY.md omits Apple notarization")
    if signing_cfg.get("slsaProvenanceAttested") and "provenance" not in security_lower:
        fail("SECURITY.md omits SLSA build provenance")

index_html = read_text("docs/index.html")
if index_html is not None:
    index_lower = index_html.lower()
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
    export_list_match = re.search(
        r'<ul[^>]*aria-label="Supported export formats"[^>]*>(.*?)</ul>',
        index_html,
        re.DOTALL,
    )
    if not export_list_match:
        fail("docs/index.html missing 'Supported export formats' list")
    else:
        export_list_html = export_list_match.group(1)
        for name in exporter_names:
            if f"<li>{name}</li>" not in export_list_html:
                fail(f"docs/index.html Supported export formats omits '<li>{name}</li>'")
    for title in hotkey_titles:
        if title.lower() not in index_lower:
            fail(f"docs/index.html omits declared global hotkey title '{title}'")
    if "Preferences → Snippets" not in index_html:
        fail("docs/index.html omits 'Preferences → Snippets'")
    if updates_cfg.get("automaticCheckDefault") and updates_cfg.get("automaticCheckOptOut"):
        if "opt-out" not in index_lower:
            fail("docs/index.html must document automatic update checks as opt-out")
    if updates_cfg.get("requiresUserConfirmation"):
        if "confirmation" not in index_lower:
            fail("docs/index.html must state that update installation requires user confirmation")
    if signing_cfg.get("developerIdSigned") and "developer id" not in index_lower:
        fail("docs/index.html omits Developer ID signing")
    if signing_cfg.get("appleNotarized") and "notarized" not in index_lower:
        fail("docs/index.html omits Apple notarization")
    if signing_cfg.get("slsaProvenanceAttested") and "provenance" not in index_lower:
        fail("docs/index.html omits SLSA build provenance")

changelog_path = root / "CHANGELOG.md"
if changelog_path.is_file():
    changelog = changelog_path.read_text(encoding="utf-8")
    for tracked_version in [v for v in (published_version, next_version) if isinstance(v, str)]:
        if f"## [{tracked_version}]" not in changelog:
            fail(f"CHANGELOG.md omits release heading '## [{tracked_version}]'")

# 4. Validate Homebrew Cask, latest published git tag, and publishedVersion parity (hard gate)
in_flight_release_tag = tag if (tag and next_version is not None and tag == f"v{next_version}") else ""
published_tags = [t for t in reachable_tags if t != in_flight_release_tag]
latest_published_tag = published_tags[0] if published_tags else ""

if latest_published_tag and isinstance(published_version, str):
    latest_tag_version = latest_published_tag[1:]
    if published_version != latest_tag_version:
        fail(
            f"docs/capabilities.json publishedVersion '{published_version}' does not match "
            f"latest reachable release tag '{latest_published_tag}'"
        )

cask_path = root / "Casks/devtype.rb"
if check_cask_parity or cask_path.is_file():
    cask_text = read_text("Casks/devtype.rb")
    if cask_text is not None:
        cask_match = re.search(r'^\s*version\s+"(\d+\.\d+\.\d+)"\s*$', cask_text, re.MULTILINE)
        if not cask_match:
            fail("Casks/devtype.rb: missing or invalid SemVer version stanza")
        else:
            cask_version = cask_match.group(1)
            if isinstance(published_version, str) and cask_version != published_version:
                fail(
                    f"Casks/devtype.rb version '{cask_version}' does not match "
                    f"docs/capabilities.json publishedVersion '{published_version}'"
                )
            if latest_published_tag:
                latest_tag_version = latest_published_tag[1:]
                if cask_version != latest_tag_version:
                    fail(
                        f"Casks/devtype.rb version '{cask_version}' does not match "
                        f"latest reachable release tag '{latest_published_tag}'"
                    )

if errors:
    for err in errors:
        print(f"error: {err}", file=sys.stderr)
    sys.exit(1)

next_summary = f", next v{next_version}" if isinstance(next_version, str) else ""
print(
    f"ok: release docs verified against docs/capabilities.json "
    f"(published v{published_version}{next_summary}, {tab_count} tabs, {hotkey_count} global hotkeys, "
    f"{importer_count} importers, {exporter_count} exporters, {onboarding_count} onboarding steps, {param_max_compiled} max parameterized triggers)"
)
PY
