#!/usr/bin/env bash
# Regression tests for Scripts/verify-release-docs.sh and its release-preflight.sh gate.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-release-docs.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# shellcheck source=Scripts/lib-shell-test-harness.sh
source "${ROOT}/Scripts/lib-shell-test-harness.sh"
harness_subject "${ROOT}/Scripts/verify-release-docs.sh" "${TMP_ROOT}"

# 1. Live repository must pass. A commit tagged for the release in flight is verified the way the
# tag build verifies it: its manifest still names the previous published version until promotion.
LIVE_NEXT="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8")).get("nextVersion") or "")' "${ROOT}/docs/capabilities.json")"
if [[ -n "${LIVE_NEXT}" ]] && grep -Fxq "v${LIVE_NEXT}" < <(git -C "${ROOT}" tag --points-at HEAD 2>/dev/null); then
  expect_ok "live repository passes release doc verification" --tag "v${LIVE_NEXT}" "${ROOT}"
else
  expect_ok "live repository passes release doc verification" "${ROOT}"
fi

# The fixtures track their own upcoming version, so bumping nextVersion for a release, or
# promotion clearing it and moving publishedVersion, cannot invalidate these cases.
PUBLISHED="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["publishedVersion"])' "${ROOT}/docs/capabilities.json")"
NEXT="99.0.0"
UNTRACKED="99.0.1"

# shellcheck source=Scripts/lib-release-docs-fixture.sh
source "${ROOT}/Scripts/lib-release-docs-fixture.sh"

# Helper to seed a clean passing fixture repository
seed_fixture() {
  local dest="$1"
  seed_release_docs_fixture "${ROOT}" "${dest}"
  python3 - "${dest}" "${NEXT}" <<'PY'
import json, pathlib, sys
root, version = pathlib.Path(sys.argv[1]), sys.argv[2]
for rel in ("docs/capabilities.json", "docs/benchmarks/devtype-claims.json"):
    path = root / rel
    doc = json.loads(path.read_text(encoding="utf-8"))
    doc["nextVersion"] = version
    path.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
with (root / "CHANGELOG.md").open("a", encoding="utf-8") as handle:
    handle.write(f"\n## [{version}]\n")
with (root / "docs/README.md").open("a", encoding="utf-8") as handle:
    handle.write(f"\n- [{version} notes](releases/v{version}.md)\n")
PY
}

FIXTURE="${TMP_ROOT}/fixture"
seed_fixture "${FIXTURE}"
expect_ok "clean fixture passes" "${FIXTURE}"
expect_ok "matching published --tag passes" --tag "v${PUBLISHED}" "${FIXTURE}"
expect_ok "matching next --tag passes" --tag "v${NEXT}" "${FIXTURE}"
expect_fail "mismatched --tag rejected" --tag "v${UNTRACKED}" "${FIXTURE}"

# 1b. Split version validation and hard Cask/tag parity
seed_fixture "${FIXTURE}"
mkdir -p "${FIXTURE}/Casks"
cp "${ROOT}/Casks/devtype.rb" "${FIXTURE}/Casks/devtype.rb"
expect_ok "fixture with matching Casks/devtype.rb passes --check-cask-parity" --check-cask-parity "${FIXTURE}"

python3 - "${FIXTURE}/Casks/devtype.rb" "${PUBLISHED}" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(
    p.read_text(encoding="utf-8").replace(f'version "{sys.argv[2]}"', 'version "0.0.1"'),
    encoding="utf-8",
)
PY
expect_fail "divergent Casks/devtype.rb fails even without --check-cask-parity" "${FIXTURE}"
expect_fail "divergent Casks/devtype.rb fails with --check-cask-parity" --check-cask-parity "${FIXTURE}"

seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/capabilities.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
doc = json.loads(p.read_text(encoding="utf-8"))
doc["nextVersion"] = doc["publishedVersion"]
p.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
PY
expect_fail "nextVersion equal to publishedVersion rejected" "${FIXTURE}"

# 2. Drift: new SnippetImporter.SourceKind case missing from manifest
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/ExpanderEngine/Sync/SnippetImporter.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
p.write_text(
    text.replace('case alfred = "Alfred"', 'case alfred = "Alfred"\n        case customXML = "Custom XML"'),
    encoding="utf-8",
)
PY
expect_fail "undeclared SnippetImporter.SourceKind case rejected" "${FIXTURE}"

# 3. Drift: new PreferencesTab case missing from manifest
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/DevTypeAppCore/PreferencesWindowController.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
p.write_text(
    text.replace("case advanced\n", "case advanced\n    case plugins\n"),
    encoding="utf-8",
)
PY
expect_fail "undeclared PreferencesTab case rejected" "${FIXTURE}"

# 4. Drift: global hotkey count mismatch in ShortcutReferenceWindowController.swift
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/DevTypeAppCore/ShortcutReferenceWindowController.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
p.write_text(text.replace('home.hotkeys.speakSelection', 'home.hotkeys.removed').replace('shortcuts.section.global', 'shortcuts.section.other', 1), encoding="utf-8")
PY
expect_fail "global hotkey count drift rejected" "${FIXTURE}"

# 5. Drift: importer omitted from README.md
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/README.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("Alfred", "OtherTool"), encoding="utf-8")
PY
expect_fail "README.md omitting importer rejected" "${FIXTURE}"

# 6. Drift: stale Preferences tab count in docs/USER_GUIDE.md
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/USER_GUIDE.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("10 dedicated tabs", "9 dedicated tabs"), encoding="utf-8")
PY
expect_fail "stale tab count in docs/USER_GUIDE.md rejected" "${FIXTURE}"

# 7. Drift: importer omitted from docs/index.html Supported import sources list
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/index.html" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("<li>Raycast JSON</li>", ""), encoding="utf-8")
PY
expect_fail "docs/index.html omitting importer rejected" "${FIXTURE}"

# 7b. Drift: new PermissionOnboardingController.Step case missing from manifest
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/DevTypeAppCore/PermissionOnboardingController.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(
    p.read_text(encoding="utf-8").replace("case done\n", "case verify\n        case done\n"),
    encoding="utf-8",
)
PY
expect_fail "undeclared PermissionOnboardingController.Step case rejected" "${FIXTURE}"

# 7c. Drift: ParameterizedTriggerMatcher.maxCompiledParameterizedTriggers changed in Swift source
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/ExpanderEngine/Matching/ParameterizedTrigger.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(
    p.read_text(encoding="utf-8").replace(
        "maxCompiledParameterizedTriggers = 128",
        "maxCompiledParameterizedTriggers = 256",
    ),
    encoding="utf-8",
)
PY
expect_fail "maxCompiledParameterizedTriggers drift rejected" "${FIXTURE}"

# 7d. Drift: ParameterizedTriggerTemplate.maximumSlotCount changed in Swift source
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/ExpanderEngine/Matching/ParameterizedTrigger.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(
    p.read_text(encoding="utf-8").replace(
        "maximumSlotCount = 2",
        "maximumSlotCount = 3",
    ),
    encoding="utf-8",
)
PY
expect_fail "maximumSlotCount drift rejected" "${FIXTURE}"

# 7e. Drift: docs/PERMISSIONS_GUIDE.md onboarding step flow mismatch
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/PERMISSIONS_GUIDE.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(
    p.read_text(encoding="utf-8").replace(
        "Accessibility + Post Events → Done",
        "Accessibility + Post Events → Verify → Done",
    ),
    encoding="utf-8",
)
PY
expect_fail "docs/PERMISSIONS_GUIDE.md onboarding step drift rejected" "${FIXTURE}"

# 7f. Drift: docs/MACRO_REFERENCE.md omits 128-trigger cap
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/MACRO_REFERENCE.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("128", "64"), encoding="utf-8")
PY
expect_fail "docs/MACRO_REFERENCE.md parameterized trigger cap drift rejected" "${FIXTURE}"

# 7g. Drift: docs/MACRO_REFERENCE.md omits trailing-only %key: refusal
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/MACRO_REFERENCE.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(
    p.read_text(encoding="utf-8").replace("inject.refused.inlineKey", "removed"),
    encoding="utf-8",
)
PY
expect_fail "docs/MACRO_REFERENCE.md missing inline key refusal rejected" "${FIXTURE}"

# 7h. Drift: docs/USER_GUIDE.md omits 128-trigger cap
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/USER_GUIDE.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("128", "64"), encoding="utf-8")
PY
expect_fail "docs/USER_GUIDE.md parameterized trigger cap drift rejected" "${FIXTURE}"

# 7i. Drift: docs/README.md omits manifest release notes link
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/README.md" "${NEXT}" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(
    p.read_text(encoding="utf-8").replace(f"releases/v{sys.argv[2]}.md", "releases/removed.md"),
    encoding="utf-8",
)
PY
expect_fail "docs/README.md omitting current release notes link rejected" "${FIXTURE}"

# 7j. Drift: unbound global hotkey omitted from docs/index.html
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/index.html" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("Pause or Resume Speech", "Other Action"), encoding="utf-8")
PY
expect_fail "docs/index.html omitting unbound global hotkey rejected" "${FIXTURE}"

# 7k. Drift: SECURITY.md Update check row reverted to Off
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/SECURITY.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("| **Update check** | On (opt-out) |", "| **Update check** | Off |"), encoding="utf-8")
PY
expect_fail "SECURITY.md Update check default Off drift rejected" "${FIXTURE}"

# 7l. Drift: SECURITY.md omitting in-app SHA-256 verification
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/SECURITY.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("SHA-256", "checksum"), encoding="utf-8")
PY
expect_fail "SECURITY.md omitting SHA-256 verification rejected" "${FIXTURE}"

# 7m. Drift: UpdatePreferences.swift automaticCheckEnabled default flipped to false
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/ExpanderEngine/Updates/UpdatePreferences.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("else { return true }", "else { return false }", 1), encoding="utf-8")
PY
expect_fail "UpdatePreferences.swift automaticCheckEnabled default drift rejected" "${FIXTURE}"

# 7n. Drift: release.yml missing provenance attestation
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/.github/workflows/release.yml" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("actions/attest-build-provenance@", "actions/removed@"), encoding="utf-8")
PY
expect_fail "release.yml missing provenance attestation rejected" "${FIXTURE}"

# 7o. Drift: release.yml missing required notary secret
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/.github/workflows/release.yml" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("APPLE_NOTARY_KEY_ID", "REMOVED_SECRET"), encoding="utf-8")
PY
expect_fail "release.yml missing required notary secret rejected" "${FIXTURE}"

# 7p. Drift: docs/index.html omitting Developer ID signing claim
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/index.html" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("Developer ID Application", "ad-hoc"), encoding="utf-8")
PY
expect_fail "docs/index.html signing claim regression rejected" "${FIXTURE}"

# 7q. Drift: docs/USER_GUIDE.md updater opt-out regression
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/USER_GUIDE.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("opt-out in Preferences → General", "opt-in in Preferences → General"), encoding="utf-8")
PY
expect_fail "docs/USER_GUIDE.md updater opt-out regression rejected" "${FIXTURE}"

# 7r. Drift: new LibraryExporter.Choice case missing from manifest
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/DevTypeAppCore/LibraryExporter.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
p.write_text(
    text.replace("        case csv\n", "        case csv\n        case markdown\n"),
    encoding="utf-8",
)
PY
expect_fail "undeclared LibraryExporter.Choice case rejected" "${FIXTURE}"

# 7s. Drift: exporter omitted from README.md
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/README.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("DevType Package Archive", "Other Export"), encoding="utf-8")
PY
expect_fail "README.md omitting exporter rejected" "${FIXTURE}"

# 7t. Drift: exporter omitted from SUPPORT.md
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/SUPPORT.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("Espanso Folder", "Other Folder"), encoding="utf-8")
PY
expect_fail "SUPPORT.md omitting exporter rejected" "${FIXTURE}"

# 7u. Drift: exporter omitted from docs/USER_GUIDE.md
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/USER_GUIDE.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("DevType Package Archive", "Other Export"), encoding="utf-8")
PY
expect_fail "docs/USER_GUIDE.md omitting exporter rejected" "${FIXTURE}"

# 7v. Drift: exporter omitted from docs/index.html Supported export formats list
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/docs/index.html" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("<li>Espanso Folder</li>", ""), encoding="utf-8")
PY
expect_fail "docs/index.html omitting exporter rejected" "${FIXTURE}"

# 7w. Drift: new AppMuteFilterMode case missing from manifest
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/ExpanderEngine/Models/AppMuteStore.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(
    p.read_text(encoding="utf-8").replace("    case allowlist\n", "    case allowlist\n    case custom\n"),
    encoding="utf-8",
)
PY
expect_fail "undeclared AppMuteFilterMode case rejected" "${FIXTURE}"

# 7x. Drift: new SnippetModel.InvocationMode case missing from manifest
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/ExpanderEngine/Models/SnippetModel.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(
    p.read_text(encoding="utf-8").replace("        case searchOnly\n", "        case searchOnly\n        case hotkeyOnly\n"),
    encoding="utf-8",
)
PY
expect_fail "undeclared SnippetModel.InvocationMode case rejected" "${FIXTURE}"

# 7y. Drift: SecretSyncVault.containerFormat changed in Swift source
seed_fixture "${FIXTURE}"
python3 - "${FIXTURE}/Sources/ExpanderEngine/Models/SecretSyncVault.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(
    p.read_text(encoding="utf-8").replace("devtype-secret-sync-vault", "devtype-secret-sync-v2"),
    encoding="utf-8",
)
PY
expect_fail "SecretSyncVault.containerFormat drift rejected" "${FIXTURE}"

# 8. End-to-end release-preflight.sh integration check
harness_subject "${ROOT}/Scripts/release-preflight.sh" "${TMP_ROOT}"
GIT_FIXTURE="${TMP_ROOT}/git-fixture"
seed_fixture "${GIT_FIXTURE}"
mkdir -p "${GIT_FIXTURE}/Casks"
cp "${ROOT}/Casks/devtype.rb" "${GIT_FIXTURE}/Casks/devtype.rb"
git -C "${GIT_FIXTURE}" init -q
git -C "${GIT_FIXTURE}" config user.email test@example.com
git -C "${GIT_FIXTURE}" config user.name "DevType Release Test"
git -C "${GIT_FIXTURE}" add .
git -C "${GIT_FIXTURE}" commit -q -m 'test: published base'
# Release preflight requires a committed release benchmark report whose provenance names a
# commit reachable from the tag with no later code edits (#435). Record one for the base
# commit and keep the adapted claims for the drift checks below to restore.
FIXTURE_CLAIMS="${TMP_ROOT}/fixture-devtype-claims.json"
python3 - "${GIT_FIXTURE}" "$(git -C "${GIT_FIXTURE}" rev-parse HEAD)" "${FIXTURE_CLAIMS}" <<'PY'
import hashlib, json, pathlib, sys
root, sha, saved = pathlib.Path(sys.argv[1]), sys.argv[2], pathlib.Path(sys.argv[3])
report_bytes = (
    json.dumps(
        {
            "schema_version": 1,
            "generated_at": "2026-10-14T00:00:00Z",
            "git_sha": sha,
            "configuration": "release",
            "executed_tests": 1,
            "suites": ["AuditBenchmarkTests"],
            "metrics": {
                "audit.p3_matcher_20k": {
                    "suite": "AuditBenchmarkTests",
                    "label": "P3 matcher x20k keystrokes (longest 61)",
                    "measured_ms": 1.69,
                    "ceiling_ms": 40,
                }
            },
        },
        indent=2,
    )
    + "\n"
).encode("utf-8")
(root / "docs/benchmarks/benchmark-report.json").write_bytes(report_bytes)
claims_path = root / "docs/benchmarks/devtype-claims.json"
doc = json.loads(claims_path.read_text(encoding="utf-8"))
doc["commit"] = sha
doc["benchmarks"]["provenance"]["gitSha"] = sha
doc["benchmarks"]["provenance"]["reportSha256"] = hashlib.sha256(report_bytes).hexdigest()
text = json.dumps(doc, indent=2) + "\n"
claims_path.write_text(text, encoding="utf-8")
saved.write_text(text, encoding="utf-8")
PY
git -C "${GIT_FIXTURE}" add docs/benchmarks
git -C "${GIT_FIXTURE}" commit -q -m 'test: record release benchmark report for the base commit'
git -C "${GIT_FIXTURE}" tag "v${PUBLISHED}"
printf '# DevType v%s\n' "${NEXT}" > "${GIT_FIXTURE}/docs/releases/v${NEXT}.md"
git -C "${GIT_FIXTURE}" add "docs/releases/v${NEXT}.md"
git -C "${GIT_FIXTURE}" commit -q -m 'test: passing preflight fixture'
git -C "${GIT_FIXTURE}" tag "v${NEXT}"
expect_ok "release-preflight.sh passes with synced docs, cask, and enums" "v${NEXT}" "${GIT_FIXTURE}"

# Both version manifests are checked against each other and the tag; one drifting must fail the release.
python3 - "${GIT_FIXTURE}/docs/benchmarks/devtype-claims.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
doc = json.loads(p.read_text(encoding="utf-8"))
doc["publishedVersion"], doc["tag"] = "0.0.1", "v0.0.1"
p.write_text(json.dumps(doc, indent=2) + "\n", encoding="utf-8")
PY
git -C "${GIT_FIXTURE}" add docs/benchmarks/devtype-claims.json
git -C "${GIT_FIXTURE}" commit -q --amend --no-edit
git -C "${GIT_FIXTURE}" tag -f "v${NEXT}" >/dev/null 2>&1
expect_fail "release-preflight.sh rejects claims that disagree with docs/capabilities.json" "v${NEXT}" "${GIT_FIXTURE}"
cp "${FIXTURE_CLAIMS}" "${GIT_FIXTURE}/docs/benchmarks/devtype-claims.json"
git -C "${GIT_FIXTURE}" add docs/benchmarks/devtype-claims.json
git -C "${GIT_FIXTURE}" commit -q --amend --no-edit
git -C "${GIT_FIXTURE}" tag -f "v${NEXT}" >/dev/null 2>&1

python3 - "${GIT_FIXTURE}/Sources/ExpanderEngine/Sync/SnippetImporter.swift" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
text = p.read_text(encoding="utf-8")
p.write_text(
    text.replace('case alfred = "Alfred"', 'case alfred = "Alfred"\n        case notion = "Notion"'),
    encoding="utf-8",
)
PY
git -C "${GIT_FIXTURE}" add Sources/ExpanderEngine/Sync/SnippetImporter.swift
git -C "${GIT_FIXTURE}" commit -q --amend --no-edit
git -C "${GIT_FIXTURE}" tag -f "v${NEXT}" >/dev/null 2>&1
expect_fail "release-preflight.sh rejects undeclared SnippetImporter.SourceKind case" "v${NEXT}" "${GIT_FIXTURE}"

harness_summary "verify release docs"
