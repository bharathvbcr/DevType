#!/usr/bin/env bash
# §7.5 — Build, sign, notarize, staple, and package DevType for distribution.
#
# This is the ONLY path that produces an artifact other people can run. What
# package-app.sh signs with locally (see Scripts/signing-identity.sh) is good enough
# for TCC and the keychain but not for anyone else's machine: a self-signed
# certificate is trusted nowhere, and an Apple Development certificate cannot be
# notarized. Distribution requires Developer ID.
#
# Prerequisites (one time):
#   1. Apple Developer Program membership (the paid one — a free Apple ID yields an
#      Apple Development certificate, which is fine for local builds but not this).
#   2. A "Developer ID Application" certificate in your login keychain.
#      Verify:  security find-identity -p codesigning -v | grep "Developer ID"
#   3. A notarytool keychain profile holding an app-specific password:
#        xcrun notarytool store-credentials DevTypeNotary \
#          --apple-id you@example.com --team-id TEAMID --password <app-specific-pw>
#
# Usage:
#   ./Scripts/release.sh                       # build + sign + notarize + staple + dmg
#   DEVTYPE_SKIP_NOTARIZE=1 ./Scripts/release.sh   # dry run: sign + dmg only
#   DEVTYPE_RELEASE_TAG=v0.1.3 DEVTYPE_SKIP_NOTARIZE=1 \
#     DEVTYPE_ALLOW_UNTRUSTED_RELEASE=1 ./Scripts/release.sh   # explicit untrusted publication
#
# Env:
#   DEVTYPE_SIGN_IDENTITY        Developer ID Application: Name (TEAMID) [required unless skipping]
#   DEVTYPE_NOTARY_PROFILE       notarytool keychain profile name        [default DevTypeNotary]
#   DEVTYPE_SPARKLE_PRIVATE_KEY  base64 Sparkle EdDSA private key        [required unless skipping]
#   DEVTYPE_SPARKLE_PRIVATE_KEY_FILE path to Sparkle EdDSA private key   [alternative to inline key]
#   DEVTYPE_SPARKLE_SIGN_UPDATE  path to Sparkle sign_update binary      [auto-detected in .build]
#   DEVTYPE_SKIP_NOTARIZE        1 to skip notarize/staple/appcast
#   DEVTYPE_RELEASE_TAG          exact vMAJOR.MINOR.PATCH tag being published
#   DEVTYPE_ALLOW_UNTRUSTED_RELEASE 1 to explicitly publish a tagged unnotarized build
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="${ROOT}/dist"
APP_BUNDLE="${ROOT}/.build/DevType.app"
NOTARY_PROFILE="${DEVTYPE_NOTARY_PROFILE:-DevTypeNotary}"
SKIP_NOTARIZE="${DEVTYPE_SKIP_NOTARIZE:-0}"
RELEASE_TAG="${DEVTYPE_RELEASE_TAG:-}"
ALLOW_UNTRUSTED_RELEASE="${DEVTYPE_ALLOW_UNTRUSTED_RELEASE:-0}"
STAGE=""
ZIP=""

die() { echo "error: $*" >&2; exit 1; }

case "${SKIP_NOTARIZE}" in
  0|1) ;;
  *) die "DEVTYPE_SKIP_NOTARIZE must be 0 or 1 (got '${SKIP_NOTARIZE}')" ;;
esac

case "${ALLOW_UNTRUSTED_RELEASE}" in
  0|1) ;;
  *) die "DEVTYPE_ALLOW_UNTRUSTED_RELEASE must be 0 or 1 (got '${ALLOW_UNTRUSTED_RELEASE}')" ;;
esac

if [[ "${ALLOW_UNTRUSTED_RELEASE}" == "1" && "${SKIP_NOTARIZE}" != "1" ]]; then
  die "DEVTYPE_ALLOW_UNTRUSTED_RELEASE=1 requires DEVTYPE_SKIP_NOTARIZE=1"
fi
if [[ -n "${RELEASE_TAG}" && "${SKIP_NOTARIZE}" == "1" && "${ALLOW_UNTRUSTED_RELEASE}" != "1" ]]; then
  die "tagged release ${RELEASE_TAG} is unnotarized; set DEVTYPE_ALLOW_UNTRUSTED_RELEASE=1 only for an explicitly untrusted publication"
fi

cleanup_release_artifacts() {
  # Keep retries deterministic without deleting anything outside the exact
  # staging paths this invocation created.
  if [[ -n "${STAGE}" && -d "${STAGE}" ]]; then
    rm -rf "${STAGE}"
  fi
  if [[ -n "${ZIP}" && -f "${ZIP}" ]]; then
    rm -f "${ZIP}"
  fi
}
trap cleanup_release_artifacts EXIT

# CI supplies the tag explicitly so git-describe cannot quietly build a version
# other than the ref being published. Local dry-runs may omit it intentionally.
if [[ -n "${RELEASE_TAG}" ]]; then
  "${ROOT}/Scripts/release-preflight.sh" "${RELEASE_TAG}"
fi

# --- 1. Identity check ------------------------------------------------------
if [[ "${SKIP_NOTARIZE}" != "1" ]]; then
  # Fail closed. A missing distribution identity must never quietly turn a requested
  # notarized release into an artifact Gatekeeper blocks on every other machine.
  DEVTYPE_SIGN_IDENTITY="$("${ROOT}/Scripts/release-signing-preflight.sh")"
  export DEVTYPE_SIGN_IDENTITY
  xcrun notarytool history --keychain-profile "${NOTARY_PROFILE}" >/dev/null 2>&1 \
    || die "notarytool profile '${NOTARY_PROFILE}' not found. Run: xcrun notarytool store-credentials ${NOTARY_PROFILE} --apple-id <id> --team-id <team> --password <app-specific-pw>"
fi

# --- 2. Build release + package with hardened runtime -----------------------
echo "==> building release bundle"
DEVTYPE_HARDENED_RUNTIME=1 "${ROOT}/Scripts/package-app.sh" release
[[ -d "${APP_BUNDLE}" ]] || die "expected bundle at ${APP_BUNDLE}"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_BUNDLE}/Contents/Info.plist")"
echo "==> version ${VERSION}"
if [[ -n "${RELEASE_TAG}" ]]; then
  "${ROOT}/Scripts/verify-release-version.sh" "${RELEASE_TAG}" "${VERSION}"
  DEVTYPE_REQUIRE_FOUNDATION_MODELS=1 "${ROOT}/Scripts/verify-release-capabilities.sh" "${APP_BUNDLE}"
else
  "${ROOT}/Scripts/verify-release-capabilities.sh" "${APP_BUNDLE}"
fi

# Verify the hardened runtime flag actually landed. Notarization fails without it,
# and the failure message from Apple is much less obvious than this one.
if ! codesign -d --verbose=2 "${APP_BUNDLE}" 2>&1 | grep "flags=.*runtime" >/dev/null; then
  die "bundle is not signed with the Hardened Runtime; notarization would be rejected"
fi
codesign --verify --strict --deep --verbose=2 "${APP_BUNDLE}" \
  || die "codesign verification failed"

mkdir -p "${DIST}"
rm -f "${DIST}"/DevType-*.dmg "${DIST}"/DevType-*.dmg.sha256 "${DIST}"/DevType-*.zip "${DIST}/appcast.xml"
STAGE="${DIST}/DevType-${VERSION}"
rm -rf "${STAGE}" && mkdir -p "${STAGE}"
cp -R "${APP_BUNDLE}" "${STAGE}/DevType.app"
ln -sf /Applications "${STAGE}/Applications"

# --- 3. Notarize ------------------------------------------------------------
if [[ "${SKIP_NOTARIZE}" == "1" ]]; then
  echo "==> skipping notarization (DEVTYPE_SKIP_NOTARIZE=1)"
else
  ZIP="${DIST}/DevType-${VERSION}.zip"
  echo "==> submitting for notarization (this can take several minutes)"
  # ditto preserves the signature and extended attributes; `zip` does not.
  ditto -c -k --keepParent "${STAGE}/DevType.app" "${ZIP}"
  xcrun notarytool submit "${ZIP}" \
    --keychain-profile "${NOTARY_PROFILE}" \
    --wait \
    || die "notarization failed. Inspect with: xcrun notarytool log <submission-id> --keychain-profile ${NOTARY_PROFILE}"

  echo "==> stapling ticket"
  xcrun stapler staple "${STAGE}/DevType.app" || die "stapler failed"
  xcrun stapler validate "${STAGE}/DevType.app" || die "staple validation failed"
  rm -f "${ZIP}"
fi

# --- 4. DMG -----------------------------------------------------------------
DMG="${DIST}/DevType-${VERSION}.dmg"
echo "==> building ${DMG}"
rm -f "${DMG}"
hdiutil create -volname "DevType ${VERSION}" \
  -srcfolder "${STAGE}" \
  -ov -format ULFO \
  "${DMG}" >/dev/null

if [[ "${SKIP_NOTARIZE}" != "1" ]]; then
  # The DMG itself is a separate artifact and needs its own signature + ticket,
  # otherwise Gatekeeper quarantines the container even though the app inside is fine.
  codesign --force --sign "${DEVTYPE_SIGN_IDENTITY}" --timestamp "${DMG}"
  xcrun notarytool submit "${DMG}" --keychain-profile "${NOTARY_PROFILE}" --wait \
    || die "DMG notarization failed"
  xcrun stapler staple "${DMG}" || die "DMG stapler failed"
  xcrun stapler validate "${DMG}" || die "DMG staple validation failed"
fi

# --- 5. Sparkle EdDSA signature & appcast.xml ------------------------------
APPCAST="${DIST}/appcast.xml"
resolve_sign_update() {
  if [[ -n "${DEVTYPE_SPARKLE_SIGN_UPDATE:-}" ]]; then
    [[ -x "${DEVTYPE_SPARKLE_SIGN_UPDATE}" ]] || die "DEVTYPE_SPARKLE_SIGN_UPDATE is not executable: ${DEVTYPE_SPARKLE_SIGN_UPDATE}"
    printf '%s\n' "${DEVTYPE_SPARKLE_SIGN_UPDATE}"
    return 0
  fi
  local candidate
  candidate="$(find "${ROOT}/.build/artifacts" -path '*Sparkle*/bin/sign_update' -type f -perm +111 2>/dev/null | sort | tail -n 1 || true)"
  if [[ -n "${candidate}" && -x "${candidate}" ]]; then
    printf '%s\n' "${candidate}"
    return 0
  fi
  if command -v sign_update >/dev/null 2>&1; then
    command -v sign_update
    return 0
  fi
  return 1
}

if [[ "${SKIP_NOTARIZE}" != "1" ]]; then
  echo "==> signing release archive with Sparkle EdDSA key and generating appcast.xml"
  SIGN_UPDATE_BIN="$(resolve_sign_update)" \
    || die "Sparkle sign_update tool not found; build with SwiftPM Sparkle dependency or set DEVTYPE_SPARKLE_SIGN_UPDATE"

  SIGN_OUTPUT=""
  if [[ -n "${DEVTYPE_SPARKLE_PRIVATE_KEY_FILE:-}" ]]; then
    [[ -f "${DEVTYPE_SPARKLE_PRIVATE_KEY_FILE}" ]] \
      || die "DEVTYPE_SPARKLE_PRIVATE_KEY_FILE not found: ${DEVTYPE_SPARKLE_PRIVATE_KEY_FILE}"
    SIGN_OUTPUT="$("${SIGN_UPDATE_BIN}" --ed-key-file "${DEVTYPE_SPARKLE_PRIVATE_KEY_FILE}" "${DMG}")" \
      || die "Sparkle EdDSA signing failed"
  elif [[ -n "${DEVTYPE_SPARKLE_PRIVATE_KEY:-}" ]]; then
    SIGN_OUTPUT="$(printf '%s' "${DEVTYPE_SPARKLE_PRIVATE_KEY}" | "${SIGN_UPDATE_BIN}" --ed-key-file - "${DMG}")" \
      || die "Sparkle EdDSA signing failed"
  else
    die "notarized release requires DEVTYPE_SPARKLE_PRIVATE_KEY or DEVTYPE_SPARKLE_PRIVATE_KEY_FILE for EdDSA appcast signing"
  fi

  ED_SIGNATURE="$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<<"${SIGN_OUTPUT}")"
  [[ -n "${ED_SIGNATURE}" ]] || die "could not parse sparkle:edSignature from sign_update output"

  BUILD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${APP_BUNDLE}/Contents/Info.plist")"
  MIN_SYSTEM_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || echo 14.0)"
  FEED_URL="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || true)"
  RELEASE_NOTES="${ROOT}/docs/releases/v${VERSION}.md"
  [[ -s "${RELEASE_NOTES}" ]] || die "missing or empty release notes: ${RELEASE_NOTES}"

  APPCAST_ARGS=(
    --version "${VERSION}"
    --build-version "${BUILD_VERSION}"
    --min-system-version "${MIN_SYSTEM_VERSION}"
    --dmg "${DMG}"
    --signature "${ED_SIGNATURE}"
    --notes "${RELEASE_NOTES}"
    --repo "${GH_REPO:-bharathvbcr/DevType}"
    --output "${APPCAST}"
  )
  if [[ -n "${FEED_URL}" ]]; then
    APPCAST_ARGS+=(--feed-url "${FEED_URL}")
  fi
  python3 "${ROOT}/Scripts/generate-appcast.py" "${APPCAST_ARGS[@]}" \
    || die "appcast.xml generation failed"
  [[ -s "${APPCAST}" ]] || die "generated appcast.xml is missing or empty: ${APPCAST}"
fi

# --- 6. Verify like an end user --------------------------------------------
echo "==> final verification"
[[ -s "${DMG}" ]] || die "DMG is missing or empty: ${DMG}"
hdiutil imageinfo "${DMG}" >/dev/null || die "DMG image verification failed: ${DMG}"
if spctl --assess --type open --context context:primary-signature --verbose=2 "${DMG}"; then
  echo "Gatekeeper assessment: passed"
elif [[ "${SKIP_NOTARIZE}" == "1" ]]; then
  echo "warning: Gatekeeper assessment rejected the intentionally unnotarized dry-run artifact"
else
  die "Gatekeeper assessment failed for notarized artifact"
fi
CHECKSUM="${DMG}.sha256"
(
  cd "${DIST}"
  shasum -a 256 "$(basename "${DMG}")" > "$(basename "${CHECKSUM}")"
  shasum -a 256 -c "$(basename "${CHECKSUM}")" >/dev/null
) || die "SHA-256 checksum generation or verification failed: ${CHECKSUM}"
[[ -s "${CHECKSUM}" ]] || die "checksum file is missing or empty: ${CHECKSUM}"
cat "${CHECKSUM}"
echo
echo "Done: ${DMG}"
echo "Checksum: ${CHECKSUM}"
if [[ -s "${APPCAST}" ]]; then
  echo "Appcast: ${APPCAST}"
fi
if [[ "${SKIP_NOTARIZE}" == "1" ]]; then
  echo "NOTE: unnotarized. Gatekeeper will block this on other machines."
fi
