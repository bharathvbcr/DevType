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

echo "PASS: test-update-homebrew-cask"
