#!/usr/bin/env bash
# Identity, version stamp, ATS, toolchain keys, and codesign for a packaged
# DevType.app. Foundation Models linkage runs only when
# DEVTYPE_REQUIRE_FOUNDATION_MODELS=1; otherwise the capability script
# announces the skip and exits 0.
#
# Usage: verify-packaged-bundle.sh <App.app>
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=package-signing-contract.sh
source "${ROOT}/Scripts/package-signing-contract.sh"

if [[ "$#" -ne 1 ]]; then
  echo "usage: $0 <App.app>" >&2
  exit 2
fi

APP="$1"
if [[ ! -d "${APP}" ]]; then
  echo "error: no bundle produced at ${APP}" >&2
  exit 1
fi

PLIST="${APP}/Contents/Info.plist"
if [[ ! -f "${PLIST}" ]]; then
  echo "error: ${APP} has no Contents/Info.plist" >&2
  exit 1
fi

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${PLIST}")"
VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${PLIST}")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${PLIST}")"
LOCAL_NETWORKING="$(/usr/libexec/PlistBuddy -c \
  'Print :NSAppTransportSecurity:NSAllowsLocalNetworking' "${PLIST}")"

echo "  Bundle Identifier: ${BUNDLE_ID}"
echo "  Stamped Version:   ${VER} (build ${BUILD})"

PLACEHOLDER_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${ROOT}/Resources/Info.plist")"
PLACEHOLDER_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${ROOT}/Resources/Info.plist")"
"${ROOT}/Scripts/verify-stamped-version.sh" "${VER}" "${BUILD}" "${PLACEHOLDER_VER}" "${PLACEHOLDER_BUILD}"

if [[ "${LOCAL_NETWORKING}" != "true" ]]; then
  echo "error: packaged Info.plist does not allow narrowly scoped local networking" >&2
  exit 1
fi
for ATS_KEY in NSAllowsArbitraryLoads NSAllowsArbitraryLoadsForMedia NSAllowsArbitraryLoadsInWebContent; do
  if /usr/libexec/PlistBuddy -c "Print :NSAppTransportSecurity:${ATS_KEY}" \
    "${PLIST}" >/dev/null 2>&1; then
    echo "error: packaged Info.plist contains broad ATS exception ${ATS_KEY}" >&2
    exit 1
  fi
done

for TOOLCHAIN_KEY in DTXcode DTXcodeBuild DTSDKName DTPlatformVersion; do
  if ! /usr/libexec/PlistBuddy -c "Print :${TOOLCHAIN_KEY}" "${PLIST}" >/dev/null 2>&1; then
    echo "error: packaged Info.plist missing toolchain key ${TOOLCHAIN_KEY}" >&2
    exit 1
  fi
done

# Unset by default so a developer on an older Xcode is not blocked. The
# macos-26 packaging job and every tagged release set the gate.
"${ROOT}/Scripts/verify-release-capabilities.sh" "${APP}"

codesign --verify --strict --verbose=2 "${APP}"

# Embedded whisper.framework and llama.framework: required when the executable links them,
# signed individually, and at the same Hardened Runtime state as the bundle.
EXECUTABLE_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${PLIST}")"
REQUIRE_WHISPER_FW=0
if devtype_binary_links_whisper_framework "${APP}/Contents/MacOS/${EXECUTABLE_NAME}"; then
  REQUIRE_WHISPER_FW=1
fi
REQUIRE_LLAMA_FW=0
if devtype_binary_links_llama_framework "${APP}/Contents/MacOS/${EXECUTABLE_NAME}"; then
  REQUIRE_LLAMA_FW=1
fi
BUNDLE_HARDENED=0
if devtype_bundle_hardened_runtime_matches "${APP}" 1; then
  BUNDLE_HARDENED=1
fi
devtype_verify_whisper_framework "${APP}" "${REQUIRE_WHISPER_FW}" "${BUNDLE_HARDENED}"

REQUIRE_XPC_SERVICE="${DEVTYPE_REQUIRE_XPC_SERVICE:-0}"
if [[ "${BUNDLE_ID}" == "com.devtype.app" ]]; then
  REQUIRE_XPC_SERVICE=1
fi
devtype_verify_xpc_service "${APP}" "${REQUIRE_XPC_SERVICE}" "${BUNDLE_HARDENED}"
devtype_verify_llama_framework "${APP}" "${REQUIRE_LLAMA_FW}" "${BUNDLE_HARDENED}"
echo "ok: ${APP} passed bundle verification"
