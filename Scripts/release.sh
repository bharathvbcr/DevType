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
#   3. Either a notarytool keychain profile:
#        xcrun notarytool store-credentials DevTypeNotary \
#          --apple-id you@example.com --team-id TEAMID --password <app-specific-pw>
#      or an App Store Connect API key (stored in a keychain profile via
#      `--key/--key-id/--issuer`, or passed directly via DEVTYPE_NOTARY_KEY_*).
#
# Usage:
#   ./Scripts/release.sh                       # build + sign + notarize + staple + dmg
#   DEVTYPE_SKIP_NOTARIZE=1 ./Scripts/release.sh   # dry run: sign + dmg only
#   DEVTYPE_RELEASE_TAG=v0.1.3 DEVTYPE_SKIP_NOTARIZE=1 \
#     DEVTYPE_ALLOW_UNTRUSTED_RELEASE=1 ./Scripts/release.sh   # explicit untrusted publication
#
# Env:
#   DEVTYPE_SIGN_IDENTITY  Developer ID Application: Name (TEAMID)   [required unless skipping]
#   DEVTYPE_NOTARY_PROFILE notarytool keychain profile name          [default DevTypeNotary]
#   DEVTYPE_NOTARY_KEYCHAIN optional keychain path holding DEVTYPE_NOTARY_PROFILE
#   DEVTYPE_NOTARY_KEY_PATH path to App Store Connect API .p8 key    [optional; requires KEY_ID + ISSUER_ID]
#   DEVTYPE_NOTARY_KEY_ID  App Store Connect API key ID              [optional; requires KEY_PATH + ISSUER_ID]
#   DEVTYPE_NOTARY_ISSUER_ID App Store Connect API issuer UUID       [optional; requires KEY_PATH + KEY_ID]
#   DEVTYPE_SKIP_NOTARIZE  1 to skip notarize/staple
#   DEVTYPE_RELEASE_TAG    exact vMAJOR.MINOR.PATCH tag being published
#   DEVTYPE_ALLOW_UNTRUSTED_RELEASE 1 to explicitly publish a tagged unnotarized build
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="${ROOT}/dist"
APP_BUNDLE="${ROOT}/.build/DevType.app"
NOTARY_PROFILE="${DEVTYPE_NOTARY_PROFILE:-DevTypeNotary}"
NOTARY_KEYCHAIN="${DEVTYPE_NOTARY_KEYCHAIN:-}"
NOTARY_KEY_PATH="${DEVTYPE_NOTARY_KEY_PATH:-}"
NOTARY_KEY_ID="${DEVTYPE_NOTARY_KEY_ID:-}"
NOTARY_ISSUER_ID="${DEVTYPE_NOTARY_ISSUER_ID:-}"
SKIP_NOTARIZE="${DEVTYPE_SKIP_NOTARIZE:-0}"
RELEASE_TAG="${DEVTYPE_RELEASE_TAG:-}"
ALLOW_UNTRUSTED_RELEASE="${DEVTYPE_ALLOW_UNTRUSTED_RELEASE:-0}"
NOTARY_AUTH_ARGS=()
NOTARY_LOG_HINT=""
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

# --- 1. Identity & notarization credential check ----------------------------
if [[ "${SKIP_NOTARIZE}" != "1" ]]; then
  if [[ -n "${NOTARY_KEY_PATH}" || -n "${NOTARY_KEY_ID}" || -n "${NOTARY_ISSUER_ID}" ]]; then
    if [[ -z "${NOTARY_KEY_PATH}" || -z "${NOTARY_KEY_ID}" || -z "${NOTARY_ISSUER_ID}" ]]; then
      die "App Store Connect API key auth requires all of DEVTYPE_NOTARY_KEY_PATH, DEVTYPE_NOTARY_KEY_ID, and DEVTYPE_NOTARY_ISSUER_ID"
    fi
    [[ -f "${NOTARY_KEY_PATH}" && -r "${NOTARY_KEY_PATH}" && -s "${NOTARY_KEY_PATH}" ]] \
      || die "DEVTYPE_NOTARY_KEY_PATH is missing, unreadable, or empty: ${NOTARY_KEY_PATH}"
    NOTARY_AUTH_ARGS=(--key "${NOTARY_KEY_PATH}" --key-id "${NOTARY_KEY_ID}" --issuer "${NOTARY_ISSUER_ID}")
    NOTARY_LOG_HINT="--key <path-to-.p8> --key-id <key-id> --issuer <issuer-id>"
  else
    NOTARY_AUTH_ARGS=(--keychain-profile "${NOTARY_PROFILE}")
    NOTARY_LOG_HINT="--keychain-profile ${NOTARY_PROFILE}"
    if [[ -n "${NOTARY_KEYCHAIN}" ]]; then
      NOTARY_AUTH_ARGS+=(--keychain "${NOTARY_KEYCHAIN}")
      NOTARY_LOG_HINT="${NOTARY_LOG_HINT} --keychain ${NOTARY_KEYCHAIN}"
    fi
  fi

  # Fail closed. A missing distribution identity must never quietly turn a requested
  # notarized release into an artifact Gatekeeper blocks on every other machine.
  DEVTYPE_SIGN_IDENTITY="$("${ROOT}/Scripts/release-signing-preflight.sh")"
  export DEVTYPE_SIGN_IDENTITY
  if [[ -n "${NOTARY_KEY_PATH}" ]]; then
    xcrun notarytool history "${NOTARY_AUTH_ARGS[@]}" >/dev/null 2>&1 \
      || die "notarytool App Store Connect API key authentication failed (check DEVTYPE_NOTARY_KEY_PATH, DEVTYPE_NOTARY_KEY_ID, DEVTYPE_NOTARY_ISSUER_ID)"
  else
    xcrun notarytool history "${NOTARY_AUTH_ARGS[@]}" >/dev/null 2>&1 \
      || die "notarytool profile '${NOTARY_PROFILE}' not found. Run: xcrun notarytool store-credentials ${NOTARY_PROFILE} --apple-id <id> --team-id <team> --password <app-specific-pw>"
  fi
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
rm -f "${DIST}"/DevType-*.dmg "${DIST}"/DevType-*.dmg.sha256 "${DIST}"/DevType-*.zip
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
    "${NOTARY_AUTH_ARGS[@]}" \
    --wait \
    || die "notarization failed. Inspect with: xcrun notarytool log <submission-id> ${NOTARY_LOG_HINT}"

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
  xcrun notarytool submit "${DMG}" "${NOTARY_AUTH_ARGS[@]}" --wait \
    || die "DMG notarization failed"
  xcrun stapler staple "${DMG}" || die "DMG stapler failed"
  xcrun stapler validate "${DMG}" || die "DMG staple validation failed"
fi

# --- 5. Verify like an end user --------------------------------------------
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
if [[ "${SKIP_NOTARIZE}" == "1" ]]; then
  echo "NOTE: unnotarized. Gatekeeper will block this on other machines."
fi
