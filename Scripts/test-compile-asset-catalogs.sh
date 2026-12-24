#!/usr/bin/env bash
# Tests for compile-asset-catalogs.sh, on a throwaway bundle. Needs Xcode's actool.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/devtype-asset-catalogs.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

bundle="${WORK}/bin/Sample_Kit.bundle"
mkdir -p "${bundle}"
cp -R "${ROOT}/Sources/DevTypeAppCore/Resources/Colors.xcassets" "${bundle}/"
plist="${bundle}/Info.plist"

swiftpm_plist() {
  rm -f "${plist}"
  /usr/libexec/PlistBuddy -c 'Add :CFBundleDevelopmentRegion string en' "${plist}" >/dev/null
}

expect_prepared() {
  "${ROOT}/Scripts/compile-asset-catalogs.sh" "${WORK}/bin" >"${WORK}/log" 2>&1 || {
    cat "${WORK}/log" >&2
    fail "$1: the script failed"
  }
  [[ -s "${bundle}/Assets.car" ]] || fail "$1: no Assets.car"
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${plist}")" == "Sample.Kit.resources" ]] \
    || fail "$1: no CFBundleIdentifier"
}

swiftpm_plist
expect_prepared "fresh build"

# A restored .build: SwiftPM has put its own Info.plist back beside last run's Assets.car.
swiftpm_plist
printf 'stale' >"${bundle}/Assets.car"
expect_prepared "restored build"
[[ "$(head -c 5 "${bundle}/Assets.car")" != "stale" ]] || fail "restored build: kept the old Assets.car"

mkdir -p "${WORK}/empty"
if "${ROOT}/Scripts/compile-asset-catalogs.sh" "${WORK}/empty" >/dev/null 2>&1; then
  fail "a build with no catalog at all was accepted"
fi

echo "ok: compile-asset-catalogs"
