#!/usr/bin/env bash
# Fixture tests for Scripts/update-homebrew-cask.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${ROOT}/Scripts/update-homebrew-cask.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/devtype-cask-test.XXXXXX")"
trap 'rm -rf "${TMP}"' EXIT

die() { echo "FAIL: $*" >&2; exit 1; }

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print tolower($1)}'
  else
    sha256sum "$1" | awk '{print tolower($1)}'
  fi
}

DIST="${TMP}/dist"
mkdir -p "${DIST}"
printf 'fake-dmg-payload-v1.3.0\n' > "${DIST}/DevType-1.3.0.dmg"
GOOD_SHA="$(sha256_of "${DIST}/DevType-1.3.0.dmg")"
printf '%s  %s\n' "${GOOD_SHA}" "DevType-1.3.0.dmg" > "${DIST}/DevType-1.3.0.dmg.sha256"

# 0. The shipped cask pins a real digest. `sha256 :no_check` makes `brew install` accept
#    whatever bytes the URL serves, which is the one thing a cask's checksum exists to stop.
SHIPPED="${ROOT}/Casks/devtype.rb"
if grep -q 'sha256 :no_check' "${SHIPPED}"; then
  die "Casks/devtype.rb ships 'sha256 :no_check'; pin the published DMG's SHA-256"
fi
grep -Eq '^  sha256 "[0-9a-f]{64}"$' "${SHIPPED}" || die "Casks/devtype.rb has no 64-hex sha256 stanza"
grep -Eq '^  version "[0-9]+\.[0-9]+\.[0-9]+"$' "${SHIPPED}" || die "Casks/devtype.rb has no SemVer version stanza"

SHIPPED_VERSION="$(sed -nE 's/^  version "([0-9]+\.[0-9]+\.[0-9]+)"$/\1/p' "${SHIPPED}")"
if git -C "${ROOT}" rev-parse --git-dir >/dev/null 2>&1; then
  LATEST_TAG="$(git -C "${ROOT}" tag --merged HEAD --sort=-v:refname 'v[0-9]*.[0-9]*.[0-9]*' 2>/dev/null | sed -n '1p' || true)"
  if [[ -n "${LATEST_TAG}" && "${SHIPPED_VERSION}" != "${LATEST_TAG#v}" ]]; then
    # Advisory: the cask moves only after a tag's release DMG publishes
    # (Scripts/verify-release-docs.sh --check-cask-parity is the fatal gate).
    echo "warning: Casks/devtype.rb version (${SHIPPED_VERSION}) does not match latest reachable tag (${LATEST_TAG})" >&2
  fi
fi

CASK="${TMP}/devtype.rb"
# Start case 1 from :no_check so the first-publication path stays covered.
sed -E 's/^  sha256 .*/  sha256 :no_check/' "${SHIPPED}" > "${CASK}"

# 1. Valid update from :no_check
"${SCRIPT}" "v1.3.0" "${DIST}" "${CASK}" >/dev/null
grep -q 'version "1.3.0"' "${CASK}" || die "version was not updated to 1.3.0"
grep -q "sha256 \"${GOOD_SHA}\"" "${CASK}" || die "sha256 was not updated to ${GOOD_SHA}"

# 2. Subsequent update from an existing hex sha256
DIST2="${TMP}/dist2"
mkdir -p "${DIST2}"
printf 'fake-dmg-payload-v1.4.0\n' > "${DIST2}/DevType-1.4.0.dmg"
GOOD_SHA2="$(sha256_of "${DIST2}/DevType-1.4.0.dmg")"
printf '%s  %s\n' "${GOOD_SHA2}" "DevType-1.4.0.dmg" > "${DIST2}/DevType-1.4.0.dmg.sha256"

"${SCRIPT}" "v1.4.0" "${DIST2}" "${CASK}" >/dev/null
grep -q 'version "1.4.0"' "${CASK}" || die "version was not updated to 1.4.0"
grep -q "sha256 \"${GOOD_SHA2}\"" "${CASK}" || die "sha256 was not updated to ${GOOD_SHA2}"

# 3. Tampered checksum is rejected without mutating the cask
DIST_BAD="${TMP}/dist-bad"
mkdir -p "${DIST_BAD}"
printf 'tampered-payload\n' > "${DIST_BAD}/DevType-1.5.0.dmg"
printf '%s  %s\n' "${GOOD_SHA2}" "DevType-1.5.0.dmg" > "${DIST_BAD}/DevType-1.5.0.dmg.sha256"
if "${SCRIPT}" "v1.5.0" "${DIST_BAD}" "${CASK}" >/dev/null 2>&1; then
  die "mismatched SHA-256 should have failed"
fi
grep -q 'version "1.4.0"' "${CASK}" || die "failed run mutated cask version"

# 4. Non-SemVer tag is rejected
if "${SCRIPT}" "1.4.0" "${DIST2}" "${CASK}" >/dev/null 2>&1; then
  die "tag without leading v should have failed"
fi

# 5. Cask parity verification via Scripts/verify-release-docs.sh
PARITY_REPO="${TMP}/parity-repo"
mkdir -p "${PARITY_REPO}/Casks" \
         "${PARITY_REPO}/Sources/DevTypeAppCore" \
         "${PARITY_REPO}/Sources/ExpanderEngine/Sync" \
         "${PARITY_REPO}/Sources/ExpanderEngine/Matching" \
         "${PARITY_REPO}/Sources/ExpanderEngine/Updates" \
         "${PARITY_REPO}/.github/workflows" \
         "${PARITY_REPO}/docs"
cp "${ROOT}/Casks/devtype.rb" "${PARITY_REPO}/Casks/devtype.rb"
cp "${ROOT}/docs/capabilities.json" "${PARITY_REPO}/docs/capabilities.json"
cp "${ROOT}/Sources/DevTypeAppCore/PreferencesWindowController.swift" \
   "${PARITY_REPO}/Sources/DevTypeAppCore/PreferencesWindowController.swift"
cp "${ROOT}/Sources/DevTypeAppCore/ShortcutReferenceWindowController.swift" \
   "${PARITY_REPO}/Sources/DevTypeAppCore/ShortcutReferenceWindowController.swift"
cp "${ROOT}/Sources/DevTypeAppCore/ShortcutRecorder.swift" \
   "${PARITY_REPO}/Sources/DevTypeAppCore/ShortcutRecorder.swift"
cp "${ROOT}/Sources/DevTypeAppCore/PermissionOnboardingController.swift" \
   "${PARITY_REPO}/Sources/DevTypeAppCore/PermissionOnboardingController.swift"
cp "${ROOT}/Sources/DevTypeAppCore/LibraryExporter.swift" \
   "${PARITY_REPO}/Sources/DevTypeAppCore/LibraryExporter.swift"
cp "${ROOT}/Sources/ExpanderEngine/Sync/SnippetImporter.swift" \
   "${PARITY_REPO}/Sources/ExpanderEngine/Sync/SnippetImporter.swift"
cp "${ROOT}/Sources/ExpanderEngine/Matching/ParameterizedTrigger.swift" \
   "${PARITY_REPO}/Sources/ExpanderEngine/Matching/ParameterizedTrigger.swift"
cp "${ROOT}/Sources/ExpanderEngine/Updates/UpdatePreferences.swift" \
   "${PARITY_REPO}/Sources/ExpanderEngine/Updates/UpdatePreferences.swift"
cp "${ROOT}/.github/workflows/release.yml" "${PARITY_REPO}/.github/workflows/release.yml"
cp "${ROOT}/README.md" "${PARITY_REPO}/README.md"
cp "${ROOT}/SECURITY.md" "${PARITY_REPO}/SECURITY.md"
cp "${ROOT}/SUPPORT.md" "${PARITY_REPO}/SUPPORT.md"
cp "${ROOT}/CHANGELOG.md" "${PARITY_REPO}/CHANGELOG.md"
cp "${ROOT}/docs/README.md" "${PARITY_REPO}/docs/README.md"
cp "${ROOT}/docs/USER_GUIDE.md" "${PARITY_REPO}/docs/USER_GUIDE.md"
cp "${ROOT}/docs/PERMISSIONS_GUIDE.md" "${PARITY_REPO}/docs/PERMISSIONS_GUIDE.md"
cp "${ROOT}/docs/MACRO_REFERENCE.md" "${PARITY_REPO}/docs/MACRO_REFERENCE.md"
cp "${ROOT}/docs/index.html" "${PARITY_REPO}/docs/index.html"

PUBLISHED_VERSION="$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["publishedVersion"])' "${PARITY_REPO}/docs/capabilities.json")"
NEXT_VERSION="$(python3 -c 'import json, sys; v = json.load(open(sys.argv[1], encoding="utf-8")).get("nextVersion"); print(v or "")' "${PARITY_REPO}/docs/capabilities.json")"
git -C "${PARITY_REPO}" init -q
git -C "${PARITY_REPO}" config user.email test@example.com
git -C "${PARITY_REPO}" config user.name "DevType Cask Parity Test"
git -C "${PARITY_REPO}" add .
git -C "${PARITY_REPO}" commit -q -m "fixture: initial commit"
git -C "${PARITY_REPO}" tag "v${SHIPPED_VERSION}"

# Default and --check-cask-parity runs pass when cask, publishedVersion, and latest tag all match.
"${ROOT}/Scripts/verify-release-docs.sh" "${PARITY_REPO}" >/dev/null \
  || die "verify-release-docs.sh default run should pass when cask, publishedVersion, and latest tag match"
"${ROOT}/Scripts/verify-release-docs.sh" --check-cask-parity "${PARITY_REPO}" >/dev/null \
  || die "verify-release-docs.sh --check-cask-parity should pass when cask, publishedVersion, and latest tag match"

if [[ -n "${NEXT_VERSION}" ]]; then
  # --tag (preflight) stays unblocked for the upcoming nextVersion release while cask matches publishedVersion.
  "${ROOT}/Scripts/verify-release-docs.sh" --tag "v${NEXT_VERSION}" --check-cask-parity "${PARITY_REPO}" >/dev/null \
    || die "verify-release-docs.sh --tag v${NEXT_VERSION} --check-cask-parity should pass before promotion"
fi

# A newer reachable tag that diverges from Casks/devtype.rb and publishedVersion fails unconditionally.
git -C "${PARITY_REPO}" tag "v9.9.9"
if "${ROOT}/Scripts/verify-release-docs.sh" "${PARITY_REPO}" >/dev/null 2>&1; then
  die "verify-release-docs.sh should fail unconditionally when Casks/devtype.rb lags the latest reachable tag"
fi
if "${ROOT}/Scripts/verify-release-docs.sh" --check-cask-parity "${PARITY_REPO}" >/dev/null 2>&1; then
  die "verify-release-docs.sh --check-cask-parity should fail when Casks/devtype.rb lags the latest reachable tag"
fi
git -C "${PARITY_REPO}" tag -d "v9.9.9" >/dev/null

# Diverging Casks/devtype.rb from publishedVersion fails unconditionally.
DIST_DRIFT="${TMP}/dist-drift"
mkdir -p "${DIST_DRIFT}"
printf 'fake-dmg-payload-v9.8.7\n' > "${DIST_DRIFT}/DevType-9.8.7.dmg"
DRIFT_SHA="$(sha256_of "${DIST_DRIFT}/DevType-9.8.7.dmg")"
printf '%s  %s\n' "${DRIFT_SHA}" "DevType-9.8.7.dmg" > "${DIST_DRIFT}/DevType-9.8.7.dmg.sha256"
"${SCRIPT}" "v9.8.7" "${DIST_DRIFT}" "${PARITY_REPO}/Casks/devtype.rb" >/dev/null
if "${ROOT}/Scripts/verify-release-docs.sh" --check-cask-parity "${PARITY_REPO}" >/dev/null 2>&1; then
  die "verify-release-docs.sh --check-cask-parity should fail when cask diverges from publishedVersion (${PUBLISHED_VERSION})"
fi

# Restoring Casks/devtype.rb to publishedVersion makes --check-cask-parity pass again.
cp "${ROOT}/Casks/devtype.rb" "${PARITY_REPO}/Casks/devtype.rb"
"${ROOT}/Scripts/verify-release-docs.sh" --check-cask-parity "${PARITY_REPO}" >/dev/null \
  || die "verify-release-docs.sh --check-cask-parity should pass once cask matches publishedVersion"

echo "PASS: test-update-homebrew-cask"
