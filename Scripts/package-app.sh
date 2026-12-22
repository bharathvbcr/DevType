#!/usr/bin/env bash
# Build DevType and assemble a stable .app bundle for TCC identity.
# Output: .build/DevType.app  (bundle ID: com.devtype.app)
#
# Stability: TCC keys off the designated requirement. Ad-hoc signing pins it to the
# CDHash, so any binary change resets Accessibility / Input Monitoring / Post Events.
# Signing with the stable certificate from Scripts/make-signing-cert.sh pins it to the
# certificate instead, and grants survive rebuilds. When the SPM binary is unchanged
# this script still skips wipe + resign so the CDHash stays put either way.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

CONFIGURATION="${1:-debug}"
# Prefer SPM triple subdirectory when present (deterministic); fall back to flat path.
TRIPLE=""
if command -v python3 >/dev/null 2>&1; then
  TRIPLE="$(swift -print-target-info 2>/dev/null | python3 -c 'import sys,json; print(json.load(sys.stdin)["target"]["triple"])' 2>/dev/null || true)"
fi
if [[ -n "${TRIPLE}" && -d ".build/${TRIPLE}/${CONFIGURATION}" ]]; then
  PRODUCT_DIR=".build/${TRIPLE}/${CONFIGURATION}"
else
  PRODUCT_DIR=".build/${CONFIGURATION}"
fi
APP_BUNDLE=".build/DevType.app"
CONTENTS="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS}/MacOS"
RESOURCES_DIR="${CONTENTS}/Resources"
BUNDLE_ID="com.devtype.app"
PLIST_SRC="${ROOT}/Resources/Info.plist"
XPC_PLIST_SRC="${ROOT}/Resources/XPC/DevTypeLLMWorker-Info.plist"
XPC_ENTITLEMENTS="${ROOT}/Resources/XPC/DevTypeLLMWorker.entitlements"
XPC_SERVICE_DST="${CONTENTS}/XPCServices/com.devtype.llm-worker.xpc"
XPC_WORKER_HASH_STAMP="${APP_BUNDLE}.xpc-worker-sha256"
# Sidecar: sha256 of the SPM binary last successfully packaged (not the signed Mach-O inside the .app).
SOURCE_HASH_STAMP="${APP_BUNDLE}.source-sha256"
# Sidecar: canonical semantic hash of the entitlement plist last successfully embedded. It is
# deliberately independent from the binary stamp because entitlement-only edits must re-sign.
ENTITLEMENTS_HASH_STAMP="${APP_BUNDLE}.entitlements-sha256"
STALE_APP="${ROOT}/build/DevType.app"
STALE_SUFFIX="${ROOT}/build/DevType.app.stale"

# shellcheck source=package-signing-contract.sh
source "${ROOT}/Scripts/package-signing-contract.sh"

# Signing identity. Scripts/signing-identity.sh is the single owner of the choice
# (an Apple-issued certificate when one exists, else the stable self-signed one,
# else ad-hoc) so packaging, release, and the tests cannot drift apart on what
# "the identity" means. It never creates keychain state; minting the self-signed
# fallback stays here, where DEVTYPE_SKIP_AUTO_CERT can suppress it.
SIGN_KIND=""
SIGN_ARG=""
resolve_signing_identity() {
  local line
  line="$("${ROOT}/Scripts/signing-identity.sh")" || return 1
  SIGN_KIND="${line%%$'\t'*}"
  SIGN_ARG="${line#*$'\t'}"
  [[ -n "${SIGN_KIND}" && -n "${SIGN_ARG}" ]]
}

if ! resolve_signing_identity; then
  echo "error: could not resolve a signing identity" >&2
  exit 1
fi

if [[ "${SIGN_KIND}" == "none" ]]; then
  if [[ "${DEVTYPE_SKIP_AUTO_CERT:-0}" == "1" ]]; then
    SIGN_KIND="ad-hoc"
    SIGN_ARG="-"
  else
    echo "==> no usable signing identity — running Scripts/make-signing-cert.sh"
    if ! "${ROOT}/Scripts/make-signing-cert.sh" \
       || ! resolve_signing_identity \
       || [[ "${SIGN_KIND}" == "none" ]]; then
      echo "warning: could not create signing identity; falling back to ad-hoc" >&2
      SIGN_KIND="ad-hoc"
      SIGN_ARG="-"
    fi
  fi
fi

if [[ "${SIGN_KIND}" == "ad-hoc" ]]; then
  SIGN_MODE="ad-hoc"
else
  SIGN_MODE="certificate"
fi
# Authority line to match when deciding whether an existing bundle can keep its
# signature (see bundle_signing_mode_matches).
SIGN_IDENTITY="${SIGN_ARG}"
HARDENED_REQUEST="${DEVTYPE_HARDENED_RUNTIME:-auto}"
if ! HARDENED="$(devtype_effective_hardened_runtime "${HARDENED_REQUEST}" "${SIGN_KIND}")"; then
  echo "error: DEVTYPE_HARDENED_RUNTIME must be one of: auto, 0, 1" >&2
  exit 1
fi

sha256_file() {
  shasum -a 256 "$1" | awk '{print $1}'
}

# --- §7.6: version stamping -------------------------------------------------
# Resources/Info.plist carries placeholders; the real version is derived from git
# so a DiagnosticReport from the field maps back to an exact commit. Falls back to
# the source plist values in a tarball / no-git checkout.
#
# CFBundleShortVersionString: nearest tag, e.g. "0.2.1" (or "0.2.1-4-gabc1234" when
#   ahead of the tag, "+dirty" appended for an unclean tree).
# CFBundleVersion: monotonic commit count, which is what macOS compares between bundles.
compute_version() {
  local tag desc count dirty
  if ! git -C "${ROOT}" rev-parse --git-dir >/dev/null 2>&1; then
    return 1
  fi
  if ! git -C "${ROOT}" rev-parse HEAD >/dev/null 2>&1; then
    return 1   # repo exists but has no commits yet
  fi
  count="$(git -C "${ROOT}" rev-list --count HEAD 2>/dev/null || echo 0)"
  dirty=""
  git -C "${ROOT}" diff --quiet HEAD -- 2>/dev/null || dirty="+dirty"
  if desc="$(git -C "${ROOT}" describe --tags --always --dirty=+dirty 2>/dev/null)"; then
    tag="${desc#v}"
  else
    tag="0.0.0-$(git -C "${ROOT}" rev-parse --short HEAD 2>/dev/null || echo unknown)${dirty}"
  fi
  VERSION_SHORT="${tag}"
  VERSION_BUILD="${count}"
  return 0
}

VERSION_SHORT=""
VERSION_BUILD=""
if compute_version; then
  echo "==> version ${VERSION_SHORT} (build ${VERSION_BUILD})"
else
  VERSION_SHORT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${PLIST_SRC}" 2>/dev/null || echo 0.0.0)"
  VERSION_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "${PLIST_SRC}" 2>/dev/null || echo 1)"
  echo "==> version ${VERSION_SHORT} (build ${VERSION_BUILD}) — no git metadata, using Info.plist values"
fi

# Staged plist = source plist + stamped version. Everything downstream compares and
# copies THIS, not PLIST_SRC, so the existing CDHash-preservation caching still works:
# identical version + identical source plist => byte-identical staged plist => no resign.
PLIST_STAGED="$(mktemp -t devtype-info-plist)"
XPC_PLIST_STAGED="$(mktemp -t devtype-xpc-info-plist)"
trap 'rm -f "${PLIST_STAGED}" "${XPC_PLIST_STAGED}"' EXIT
cp "${PLIST_SRC}" "${PLIST_STAGED}"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION_SHORT}" "${PLIST_STAGED}" >/dev/null
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${VERSION_BUILD}" "${PLIST_STAGED}" >/dev/null
cp "${XPC_PLIST_SRC}" "${XPC_PLIST_STAGED}"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION_SHORT}" "${XPC_PLIST_STAGED}" >/dev/null
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${VERSION_BUILD}" "${XPC_PLIST_STAGED}" >/dev/null

# Toolchain stamping: DTXcode, DTXcodeBuild, DTSDKName, DTPlatformVersion
XCODE_INFO="$(xcodebuild -version 2>/dev/null || true)"
XCODE_VER_RAW="$(echo "${XCODE_INFO}" | awk '/^Xcode / { print $2 }')"
XCODE_BUILD_RAW="$(echo "${XCODE_INFO}" | awk '/^Build version / { print $3 }')"
SDK_VER_RAW="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
PLATFORM_VER_RAW="$(xcrun --sdk macosx --show-sdk-platform-version 2>/dev/null || true)"

DT_XCODE="${XCODE_VER_RAW:-unknown}"
if [[ "${XCODE_VER_RAW}" =~ ^([0-9]+)\.([0-9]+) ]]; then
  DT_XCODE="$(printf "%02d%d0" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}")"
fi
DT_XCODE_BUILD="${XCODE_BUILD_RAW:-unknown}"
DT_SDK_NAME="macosx${SDK_VER_RAW:-unknown}"
DT_PLATFORM_VER="${PLATFORM_VER_RAW:-${SDK_VER_RAW:-unknown}}"

# A missing xcodebuild or xcrun used to stamp the literal "unknown" and the
# package gate only checked that the keys existed. Refuse that placeholder
# before it is written. The published path and local packaging both run here.
DT_XCODE="$("${ROOT}/Scripts/toolchain-stamp.sh" DTXcode "${DT_XCODE}")" || exit 1
DT_XCODE_BUILD="$("${ROOT}/Scripts/toolchain-stamp.sh" DTXcodeBuild "${DT_XCODE_BUILD}")" || exit 1
DT_SDK_NAME="$("${ROOT}/Scripts/toolchain-stamp.sh" DTSDKName "${DT_SDK_NAME}")" || exit 1
DT_PLATFORM_VER="$("${ROOT}/Scripts/toolchain-stamp.sh" DTPlatformVersion "${DT_PLATFORM_VER}")" || exit 1

set_staged_plist_entry() {
  local key="$1" val="$2"
  /usr/libexec/PlistBuddy -c "Set :${key} ${val}" "${PLIST_STAGED}" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :${key} string ${val}" "${PLIST_STAGED}" >/dev/null
  /usr/libexec/PlistBuddy -c "Set :${key} ${val}" "${XPC_PLIST_STAGED}" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :${key} string ${val}" "${XPC_PLIST_STAGED}" >/dev/null
}

set_staged_plist_entry "DTXcode" "${DT_XCODE}"
set_staged_plist_entry "DTXcodeBuild" "${DT_XCODE_BUILD}"
set_staged_plist_entry "DTSDKName" "${DT_SDK_NAME}"
set_staged_plist_entry "DTPlatformVersion" "${DT_PLATFORM_VER}"

# §7.5: signing assets and XPC service templates live in Resources/ for discoverability
# but must not be copied verbatim into Contents/Resources.
RESOURCE_EXCLUDES=("Info.plist" "DevType.entitlements" "DevType.release.entitlements" "XPC")
is_excluded_resource() {
  local name="$1" ex
  for ex in "${RESOURCE_EXCLUDES[@]}"; do
    [[ "${name}" == "${ex}" ]] && return 0
  done
  return 1
}
PROVISIONING_PROFILE="${DEVTYPE_PROVISIONING_PROFILE:-}"
ENTITLEMENTS="$(devtype_select_entitlements "${SIGN_KIND}" "${ROOT}" "${PROVISIONING_PROFILE}")"
USES_RELEASE_ENTITLEMENTS=0
if [[ "${ENTITLEMENTS}" == "${ROOT}/Resources/DevType.release.entitlements" ]]; then
  # The release profile is a template; sign the copy rendered against this profile's team.
  USES_RELEASE_ENTITLEMENTS=1
  PROFILE_DECODED="$(mktemp -t devtype-profile)"
  ENTITLEMENTS_RENDERED="$(mktemp -t devtype-release-entitlements)"
  trap 'rm -f "${PLIST_STAGED}" "${XPC_PLIST_STAGED}" "${PROFILE_DECODED}" "${ENTITLEMENTS_RENDERED}"' EXIT
  if ! security cms -D -i "${PROVISIONING_PROFILE}" > "${PROFILE_DECODED}" 2>/dev/null; then
    echo "error: could not decode provisioning profile ${PROVISIONING_PROFILE}" >&2
    exit 1
  fi
  devtype_render_release_entitlements \
    "${ROOT}/Resources/DevType.release.entitlements" "${PROFILE_DECODED}" "${ENTITLEMENTS_RENDERED}"
  ENTITLEMENTS="${ENTITLEMENTS_RENDERED}"
fi

# codesign prints several lines; piping it into a consumer that exits early (awk exit,
# head) SIGPIPEs codesign, and under `set -o pipefail` that non-zero status propagates
# out of the assignment and `set -e` kills the script. Capture once, parse from a
# here-string so the producer is never a live process.
codesign_info() {
  codesign -dvvv "$1" 2>&1 || true
}

file_size() {
  stat -f%z "$1" 2>/dev/null || stat -c%s "$1" 2>/dev/null
}

# Local Whisper/Ollama-compatible endpoints use loopback HTTP. Keep the ATS
# exception scoped to local networking and reject the global/media/web escape
# hatches that would also weaken unrelated remote URLSession traffic.
verify_narrow_local_network_ats() {
  local plist="$1"
  local allows_local
  allows_local="$(/usr/libexec/PlistBuddy \
    -c 'Print :NSAppTransportSecurity:NSAllowsLocalNetworking' "${plist}" 2>/dev/null || true)"
  if [[ "${allows_local}" != "true" ]]; then
    echo "error: ${plist} must set NSAppTransportSecurity:NSAllowsLocalNetworking=true" >&2
    return 1
  fi

  local broad_key
  for broad_key in \
    NSAllowsArbitraryLoads \
    NSAllowsArbitraryLoadsForMedia \
    NSAllowsArbitraryLoadsInWebContent; do
    if /usr/libexec/PlistBuddy \
      -c "Print :NSAppTransportSecurity:${broad_key}" "${plist}" >/dev/null 2>&1; then
      echo "error: ${plist} must not contain NSAppTransportSecurity:${broad_key}" >&2
      return 1
    fi
  done
}

verify_narrow_local_network_ats "${PLIST_SRC}"

bundle_codesign_ok() {
  local app="$1"
  [[ -d "${app}" ]] || return 1
  codesign --verify --strict "${app}" >/dev/null 2>&1 || return 1
  local signed_id
  signed_id="$(awk -F= '/^Identifier=/{print $2; exit}' <<<"$(codesign_info "${app}")")"
  [[ "${signed_id}" == "${BUNDLE_ID}" ]] || return 1
  local packaged_id
  packaged_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${app}/Contents/Info.plist" 2>/dev/null || true)"
  [[ "${packaged_id}" == "${BUNDLE_ID}" ]] || return 1
  bundle_signing_mode_matches "${app}" || return 1
  return 0
}

# A bundle signed in the other mode must be resigned even when the binary is unchanged,
# otherwise the designated requirement stays CDHash-pinned (or cert-pinned) by accident.
bundle_signing_mode_matches() {
  local app="$1"
  local info
  info="$(codesign_info "${app}")"
  if [[ "${SIGN_MODE}" == "certificate" ]]; then
    grep -qx "Authority=${SIGN_IDENTITY}" <<<"${info}"
  else
    grep -q 'flags=.*adhoc' <<<"${info}"
  fi
}

# When skipping resign, ensure packaged MacOS/DevType still looks like the SPM product.
# Ad-hoc codesign rewrites the Mach-O signature in place — size may grow or shrink slightly
# versus the SPM artifact, so compare within a band (not sha256 of the signed binary).
packaged_binary_aligns_with_spm() {
  local spm="$1"
  local packaged="$2"
  [[ -x "${spm}" && -x "${packaged}" ]] || return 1
  local spm_size pkg_size delta
  spm_size="$(file_size "${spm}")"
  pkg_size="$(file_size "${packaged}")"
  [[ -n "${spm_size}" && -n "${pkg_size}" ]] || return 1
  delta=$((pkg_size - spm_size))
  if [[ "${delta}" -lt 0 ]]; then
    delta=$((-delta))
  fi
  # Reject only wildly different binaries (wrong copy / truncate); 256 KiB band.
  [[ "${delta}" -le 262144 ]]
}

echo "==> swift build -c ${CONFIGURATION}"
swift build -c "${CONFIGURATION}"

BINARY="${PRODUCT_DIR}/DevType"
if [[ ! -x "${BINARY}" ]]; then
  # Deterministic: last path from sorted find (no fragile unsorted head -1).
  BINARY="$(find ".build" -path "*${CONFIGURATION}/DevType" -type f -perm +111 2>/dev/null | sort | tail -n 1)"
fi
if [[ -z "${BINARY}" || ! -x "${BINARY}" ]]; then
  echo "error: built DevType binary not found under .build/" >&2
  exit 1
fi

XPC_WORKER_BINARY="$(dirname "${BINARY}")/DevTypeLLMWorker"
if [[ ! -x "${XPC_WORKER_BINARY}" ]]; then
  XPC_WORKER_BINARY="$(find ".build" -path "*${CONFIGURATION}/DevTypeLLMWorker" -type f -perm +111 2>/dev/null | sort | tail -n 1)"
fi
if [[ -z "${XPC_WORKER_BINARY}" || ! -x "${XPC_WORKER_BINARY}" ]]; then
  echo "error: built DevTypeLLMWorker XPC binary not found under .build/" >&2
  exit 1
fi

# The UI string tables are ExpanderEngine's SwiftPM resource bundle, built next to the binary.
# LocalizationTables loads it from Contents/Resources; without it every label is a raw key.
ENGINE_RESOURCES_NAME="DevType_ExpanderEngine.bundle"
ENGINE_RESOURCES_SRC="$(dirname "${BINARY}")/${ENGINE_RESOURCES_NAME}"
ENGINE_RESOURCES_DST="${RESOURCES_DIR}/${ENGINE_RESOURCES_NAME}"
if [[ ! -d "${ENGINE_RESOURCES_SRC}" ]]; then
  echo "error: built ${ENGINE_RESOURCES_NAME} not found next to ${BINARY}" >&2
  exit 1
fi

# Semantic color assets (Colors.xcassets) and offline Markdown/Mermaid preview assets live in
# DevTypeAppCore's SwiftPM resource bundle, built next to the binary.
# DevTypeTheme and MarkdownPreviewWebController load them from Contents/Resources.
APPCORE_RESOURCES_NAME="DevType_DevTypeAppCore.bundle"
APPCORE_RESOURCES_SRC="$(dirname "${BINARY}")/${APPCORE_RESOURCES_NAME}"
APPCORE_RESOURCES_DST="${RESOURCES_DIR}/${APPCORE_RESOURCES_NAME}"
if [[ ! -d "${APPCORE_RESOURCES_SRC}" ]]; then
  echo "error: built ${APPCORE_RESOURCES_NAME} not found next to ${BINARY}" >&2
  exit 1
fi

# Assert Info.plist identity before packaging.
if ! grep -q "<string>${BUNDLE_ID}</string>" "${PLIST_SRC}"; then
  echo "error: ${PLIST_SRC} missing CFBundleIdentifier ${BUNDLE_ID}" >&2
  exit 1
fi
if ! grep -q "<key>CFBundleExecutable</key>" "${PLIST_SRC}" || ! awk '/<key>CFBundleExecutable<\/key>/{getline; while($0 ~ /^[[:space:]]*$/) getline; exit !($0 ~ /<string>DevType<\/string>/)}' "${PLIST_SRC}"; then
  echo "error: ${PLIST_SRC} CFBundleExecutable must be DevType" >&2
  exit 1
fi
if ! grep -q "<key>LSUIElement</key>" "${PLIST_SRC}"; then
  echo "error: ${PLIST_SRC} missing LSUIElement" >&2
  exit 1
fi
# Ensure LSUIElement is true (next non-empty line after the key).
LSUI_VALUE="$(awk '/<key>LSUIElement<\/key>/{getline; while($0 ~ /^[[:space:]]*$/) getline; print}' "${PLIST_SRC}")"
if [[ "${LSUI_VALUE}" != *"<true/>"* ]]; then
  echo "error: LSUIElement must be true (got: ${LSUI_VALUE})" >&2
  exit 1
fi
# Keep TCC usage descriptions in the packaged plist (required for prompts).
for USAGE_KEY in NSAccessibilityUsageDescription NSInputMonitoringUsageDescription NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription; do
  if ! grep -q "<key>${USAGE_KEY}</key>" "${PLIST_SRC}"; then
    echo "error: ${PLIST_SRC} missing ${USAGE_KEY}" >&2
    exit 1
  fi
done

NEW_SOURCE_HASH="$(sha256_file "${BINARY}")"
NEW_ENTITLEMENTS_HASH="$(devtype_entitlements_hash "${ENTITLEMENTS}")"
OLD_SOURCE_HASH=""
if [[ -f "${SOURCE_HASH_STAMP}" ]]; then
  OLD_SOURCE_HASH="$(tr -d '[:space:]' < "${SOURCE_HASH_STAMP}")"
fi

BINARY_UNCHANGED=0
if [[ -n "${OLD_SOURCE_HASH}" && "${NEW_SOURCE_HASH}" == "${OLD_SOURCE_HASH}" ]]; then
  BINARY_UNCHANGED=1
fi

# Embedded whisper.framework (PR #186). When the executable links it, a missing copy is fatal:
# the packaged app would otherwise die in dyld at launch.
WHISPER_FW_SRC="${PRODUCT_DIR}/whisper.framework"
WHISPER_FW_HASH_STAMP="${APP_BUNDLE}.whisper-framework-sha256"
REQUIRE_WHISPER_FW=0
if devtype_binary_links_whisper_framework "${BINARY}"; then
  REQUIRE_WHISPER_FW=1
fi
NEW_WHISPER_FW_HASH=""
if [[ -d "${WHISPER_FW_SRC}" ]]; then
  NEW_WHISPER_FW_HASH="$(devtype_whisper_framework_hash "${WHISPER_FW_SRC}")"
elif [[ "${REQUIRE_WHISPER_FW}" -eq 1 ]]; then
  echo "error: ${BINARY} links whisper.framework but ${WHISPER_FW_SRC} is missing" >&2
  exit 1
fi
OLD_WHISPER_FW_HASH=""
if [[ -f "${WHISPER_FW_HASH_STAMP}" ]]; then
  OLD_WHISPER_FW_HASH="$(tr -d '[:space:]' < "${WHISPER_FW_HASH_STAMP}")"
fi
WHISPER_FW_UNCHANGED=0
if [[ "${NEW_WHISPER_FW_HASH}" == "${OLD_WHISPER_FW_HASH}" ]]; then
  WHISPER_FW_UNCHANGED=1
fi

NEW_XPC_WORKER_HASH="$(devtype_xpc_service_inputs_hash "${XPC_WORKER_BINARY}" "${XPC_PLIST_STAGED}" "${XPC_ENTITLEMENTS}")"
OLD_XPC_WORKER_HASH=""
if [[ -f "${XPC_WORKER_HASH_STAMP}" ]]; then
  OLD_XPC_WORKER_HASH="$(tr -d '[:space:]' < "${XPC_WORKER_HASH_STAMP}")"
fi
XPC_WORKER_UNCHANGED=0
if [[ -n "${OLD_XPC_WORKER_HASH}" \
   && "${NEW_XPC_WORKER_HASH}" == "${OLD_XPC_WORKER_HASH}" \
   && -d "${XPC_SERVICE_DST}" ]] \
   && devtype_xpc_worker_resolves_frameworks "${XPC_SERVICE_DST}/Contents/MacOS/DevTypeLLMWorker"; then
  XPC_WORKER_UNCHANGED=1
fi

# Embedded llama.framework (Packages/LocalLLMRuntime binary target). When the executable links it,
# a missing copy is fatal: the packaged app would otherwise die in dyld at launch.
LLAMA_FW_SRC="${PRODUCT_DIR}/llama.framework"
LLAMA_FW_HASH_STAMP="${APP_BUNDLE}.llama-framework-sha256"
REQUIRE_LLAMA_FW=0
if devtype_binary_links_llama_framework "${BINARY}"; then
  REQUIRE_LLAMA_FW=1
fi
NEW_LLAMA_FW_HASH=""
if [[ -d "${LLAMA_FW_SRC}" ]]; then
  NEW_LLAMA_FW_HASH="$(devtype_llama_framework_hash "${LLAMA_FW_SRC}")"
elif [[ "${REQUIRE_LLAMA_FW}" -eq 1 ]]; then
  echo "error: ${BINARY} links llama.framework but ${LLAMA_FW_SRC} is missing" >&2
  exit 1
fi
OLD_LLAMA_FW_HASH=""
if [[ -f "${LLAMA_FW_HASH_STAMP}" ]]; then
  OLD_LLAMA_FW_HASH="$(tr -d '[:space:]' < "${LLAMA_FW_HASH_STAMP}")"
fi
LLAMA_FW_UNCHANGED=0
if [[ "${NEW_LLAMA_FW_HASH}" == "${OLD_LLAMA_FW_HASH}" ]]; then
  LLAMA_FW_UNCHANGED=1
fi

ENTITLEMENTS_CURRENT=0
if devtype_entitlements_are_current \
    "${ENTITLEMENTS}" "${ENTITLEMENTS_HASH_STAMP}" "${APP_BUNDLE}"; then
  ENTITLEMENTS_CURRENT=1
fi

# Identity-critical support: Info.plist + PkgInfo. Cosmetic Resources (icons) alone
# must not force resign — updating sealed resources without resign would invalidate
# the signature, so when we skip resign we leave Resources untouched to preserve CDHash.
identity_plist_unchanged() {
  local packaged="${CONTENTS}/Info.plist"
  [[ -f "${packaged}" ]] || return 1
  local src_id pkg_id src_exec pkg_exec
  src_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${PLIST_SRC}" 2>/dev/null || true)"
  pkg_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${packaged}" 2>/dev/null || true)"
  src_exec="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${PLIST_SRC}" 2>/dev/null || true)"
  pkg_exec="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${packaged}" 2>/dev/null || true)"
  [[ "${src_id}" == "${BUNDLE_ID}" && "${pkg_id}" == "${BUNDLE_ID}" ]] || return 1
  [[ "${src_exec}" == "DevType" && "${pkg_exec}" == "DevType" ]] || return 1
  # Full plist compare for usage descriptions / identity — if only icons change, plist still matches.
  # §7.6: compare against the version-stamped staging copy, not the raw source, so a
  # version bump correctly forces a resign but an unchanged build still skips it.
  cmp -s "${PLIST_STAGED}" "${packaged}"
}

# System-owned permission prompts read UsageDescription values from localized
# InfoPlist.strings files. Treat those files as identity support, not optional
# cosmetics: a translation-only edit must rebuild the signed resource seal and
# appear in the next bundle instead of being deferred until the binary changes.
localized_info_resources_match() {
  local source_file packaged_file relative
  while IFS= read -r source_file; do
    relative="${source_file#"${ROOT}"/Resources/}"
    packaged_file="${RESOURCES_DIR}/${relative}"
    [[ -f "${packaged_file}" ]] || return 1
    cmp -s "${source_file}" "${packaged_file}" || return 1
  done < <(find "${ROOT}/Resources" -mindepth 2 -maxdepth 2 -type f \
    -path '*.lproj/InfoPlist.strings' -print 2>/dev/null | sort)

  # Also reject a stale localization removed from the source tree. Otherwise a
  # previously packaged permission reason could survive indefinitely.
  while IFS= read -r packaged_file; do
    relative="${packaged_file#"${RESOURCES_DIR}"/}"
    [[ -f "${ROOT}/Resources/${relative}" ]] || return 1
  done < <(find "${RESOURCES_DIR}" -mindepth 2 -maxdepth 2 -type f \
    -path '*.lproj/InfoPlist.strings' -print 2>/dev/null | sort)
}

# The string tables are not cosmetic either: a strings-only edit leaves the binary unchanged, and
# skipping the resign would ship the previous tables indefinitely. SwiftPM signs the bundle it
# builds, so compare the payload and leave the nested signature out of the comparison.
engine_resources_match() {
  [[ -d "${ENGINE_RESOURCES_DST}" ]] || return 1
  diff -rq -x _CodeSignature "${ENGINE_RESOURCES_SRC}" "${ENGINE_RESOURCES_DST}" >/dev/null 2>&1
}

appcore_resources_match() {
  [[ -d "${APPCORE_RESOURCES_DST}" ]] || return 1
  diff -rq -x _CodeSignature "${APPCORE_RESOURCES_SRC}" "${APPCORE_RESOURCES_DST}" >/dev/null 2>&1
}

VERSION_CORE="${VERSION_SHORT%%[-+]*}"
RELEASE_NOTES_SRC="${ROOT}/docs/releases/v${VERSION_CORE}.md"
RELEASE_NOTES_DST="${RESOURCES_DIR}/ReleaseNotes.md"

# Curated release notes are surfaced offline from Preferences ("View Release Notes").
# Keep them part of the sealed resource identity so notes edits refresh the bundle.
release_notes_match() {
  if [[ -s "${RELEASE_NOTES_SRC}" ]]; then
    [[ -f "${RELEASE_NOTES_DST}" ]] && cmp -s "${RELEASE_NOTES_SRC}" "${RELEASE_NOTES_DST}"
  else
    [[ ! -e "${RELEASE_NOTES_DST}" ]]
  fi
}

IDENTITY_SUPPORT_UNCHANGED=1
if ! engine_resources_match; then
  IDENTITY_SUPPORT_UNCHANGED=0
fi
if ! appcore_resources_match; then
  IDENTITY_SUPPORT_UNCHANGED=0
fi
if ! identity_plist_unchanged; then
  IDENTITY_SUPPORT_UNCHANGED=0
fi
if [[ ! -f "${CONTENTS}/PkgInfo" ]]; then
  IDENTITY_SUPPORT_UNCHANGED=0
fi
if ! localized_info_resources_match; then
  IDENTITY_SUPPORT_UNCHANGED=0
fi
if ! release_notes_match; then
  IDENTITY_SUPPORT_UNCHANGED=0
fi

COSMETIC_CHANGED=0
if [[ -d "${ROOT}/Resources" ]]; then
  for resfile in "${ROOT}/Resources"/*; do
    if [[ -f "${resfile}" ]]; then
      resname="$(basename "${resfile}")"
      # Info.plist is handled separately as identity support; entitlements are a
      # signing input, not a bundle resource.
      is_excluded_resource "${resname}" && continue
      if [[ ! -f "${RESOURCES_DIR}/${resname}" ]] || ! cmp -s "${resfile}" "${RESOURCES_DIR}/${resname}"; then
        COSMETIC_CHANGED=1
      fi
    fi
  done
fi

PACKAGED_EXE="${MACOS_DIR}/DevType"
BINARY_ALIGN_OK=0
if packaged_binary_aligns_with_spm "${BINARY}" "${PACKAGED_EXE}"; then
  BINARY_ALIGN_OK=1
fi

SKIP_RESIGN=0
if [[ "${BINARY_UNCHANGED}" -eq 1 \
   && "${IDENTITY_SUPPORT_UNCHANGED}" -eq 1 \
   && "${BINARY_ALIGN_OK}" -eq 1 \
   && "${ENTITLEMENTS_CURRENT}" -eq 1 \
   && "${XPC_WORKER_UNCHANGED}" -eq 1 \
   && "${LLAMA_FW_UNCHANGED}" -eq 1 \
   && "${WHISPER_FW_UNCHANGED}" -eq 1 ]] \
   && bundle_codesign_ok "${APP_BUNDLE}" \
   && devtype_bundle_hardened_runtime_matches "${APP_BUNDLE}" "${HARDENED}"; then
  SKIP_RESIGN=1
elif [[ "${BINARY_UNCHANGED}" -eq 1 && "${IDENTITY_SUPPORT_UNCHANGED}" -eq 1 ]] \
   && ! packaged_binary_aligns_with_spm "${BINARY}" "${PACKAGED_EXE}"; then
  echo "==> packaged MacOS/DevType does not align with SPM product — will resign"
fi

if [[ "${SKIP_RESIGN}" -eq 1 ]]; then
  echo "==> packaging ${APP_BUNDLE} (unchanged identity — preserving signature / CDHash)"
  if [[ "${COSMETIC_CHANGED}" -eq 1 ]]; then
    echo "    note: cosmetic Resources differ but resign skipped to preserve CDHash"
    echo "    (icons/resources refresh on next binary or Info.plist change)"
  fi
else
  echo "==> packaging ${APP_BUNDLE}"
  # Prefer in-place updates over rm -rf so the bundle path stays continuous for TCC.
  mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

  # Copy the version-stamped plist so usage descriptions and identity stay intact
  # while CFBundleShortVersionString / CFBundleVersion carry real values (§7.6).
  cp "${PLIST_STAGED}" "${CONTENTS}/Info.plist"

  if [[ "${BINARY_UNCHANGED}" -eq 1 && -x "${PACKAGED_EXE}" ]] \
     && packaged_binary_aligns_with_spm "${BINARY}" "${PACKAGED_EXE}"; then
    echo "    binary content unchanged — keeping existing MacOS/DevType"
  else
    cp "${BINARY}" "${PACKAGED_EXE}"
    chmod +x "${PACKAGED_EXE}"
  fi

  # Copy all resources except signing inputs / the separately-staged plist.
  if [[ -d "${ROOT}/Resources" ]]; then
    # Remove only stale localized Info.plist overrides; `cp -R` below updates or
    # adds the source-owned language directories but intentionally does not
    # delete unrelated bundle resources.
    while IFS= read -r packaged_info; do
      relative="${packaged_info#"${RESOURCES_DIR}"/}"
      if [[ ! -f "${ROOT}/Resources/${relative}" ]]; then
        rm -f "${packaged_info}"
        rmdir "$(dirname "${packaged_info}")" 2>/dev/null || true
      fi
    done < <(find "${RESOURCES_DIR}" -mindepth 2 -maxdepth 2 -type f \
      -path '*.lproj/InfoPlist.strings' -print 2>/dev/null | sort)
    for resfile in "${ROOT}/Resources"/*; do
      [[ -e "${resfile}" ]] || continue
      is_excluded_resource "$(basename "${resfile}")" && continue
      cp -R "${resfile}" "${RESOURCES_DIR}/"
    done
  fi

  # Replace, not merge: a table removed from the source must not survive in the bundle.
  rm -rf "${ENGINE_RESOURCES_DST}"
  cp -R "${ENGINE_RESOURCES_SRC}" "${ENGINE_RESOURCES_DST}"
  rm -rf "${APPCORE_RESOURCES_DST}"
  cp -R "${APPCORE_RESOURCES_SRC}" "${APPCORE_RESOURCES_DST}"

  # Bundle matching curated release notes for offline "View Release Notes" in Preferences.
  if [[ -s "${RELEASE_NOTES_SRC}" ]]; then
    cp "${RELEASE_NOTES_SRC}" "${RELEASE_NOTES_DST}"
  else
    rm -f "${RELEASE_NOTES_DST}"
  fi

  # Embed dynamic frameworks produced by SwiftPM binary targets (whisper.framework, llama.framework)
  # so the packaged .app launches without relying on .build/ rpaths.
  FRAMEWORKS_DIR="${CONTENTS}/Frameworks"
  if [[ -d "${WHISPER_FW_SRC}" ]]; then
    mkdir -p "${FRAMEWORKS_DIR}"
    rm -rf "${FRAMEWORKS_DIR}/whisper.framework"
    cp -R "${WHISPER_FW_SRC}" "${FRAMEWORKS_DIR}/whisper.framework"
    if ! grep -q '@executable_path/../Frameworks' < <(otool -l "${PACKAGED_EXE}" 2>/dev/null); then
      install_name_tool -add_rpath "@executable_path/../Frameworks" "${PACKAGED_EXE}"
    fi
  fi
  if [[ -d "${LLAMA_FW_SRC}" ]]; then
    mkdir -p "${FRAMEWORKS_DIR}"
    rm -rf "${FRAMEWORKS_DIR}/llama.framework"
    cp -R "${LLAMA_FW_SRC}" "${FRAMEWORKS_DIR}/llama.framework"
    if ! grep -q '@executable_path/../Frameworks' < <(otool -l "${PACKAGED_EXE}" 2>/dev/null); then
      install_name_tool -add_rpath "@executable_path/../Frameworks" "${PACKAGED_EXE}"
    fi
  fi

  # PkgInfo marks this as an application bundle (APPL / ???? creator).
  printf 'APPL????' > "${CONTENTS}/PkgInfo"

  # Embed the provisioning profile only when signing a provisioned Developer ID build
  # with Data Protection Keychain entitlements; remove any stale profile on local builds.
  if [[ "${USES_RELEASE_ENTITLEMENTS}" -eq 1 && -f "${PROVISIONING_PROFILE}" ]]; then
    cp "${PROVISIONING_PROFILE}" "${CONTENTS}/embedded.provisionprofile"
  else
    rm -f "${CONTENTS}/embedded.provisionprofile"
  fi

  # Assemble the isolated offline XPC worker service bundle (com.devtype.llm-worker.xpc).
  rm -rf "${XPC_SERVICE_DST}"
  mkdir -p "${XPC_SERVICE_DST}/Contents/MacOS"
  cp "${XPC_WORKER_BINARY}" "${XPC_SERVICE_DST}/Contents/MacOS/DevTypeLLMWorker"
  chmod +x "${XPC_SERVICE_DST}/Contents/MacOS/DevTypeLLMWorker"
  cp "${XPC_PLIST_STAGED}" "${XPC_SERVICE_DST}/Contents/Info.plist"

  # The nested whisper.framework and XPC service are signed first, on their own (no --deep).
  if [[ -d "${FRAMEWORKS_DIR}/whisper.framework" ]]; then
    devtype_sign_whisper_framework "${SIGN_ARG}" "${HARDENED}" "${FRAMEWORKS_DIR}/whisper.framework"
  fi
  devtype_sign_xpc_service "${SIGN_ARG}" "${HARDENED}" "${XPC_SERVICE_DST}" "${XPC_ENTITLEMENTS}"
  if [[ -d "${FRAMEWORKS_DIR}/llama.framework" ]]; then
    devtype_sign_llama_framework "${SIGN_ARG}" "${HARDENED}" "${FRAMEWORKS_DIR}/llama.framework"
  fi

  # Sign with stable bundle ID (no --deep; sign the bundle itself).
  # Only runs when SPM binary or identity support changed (or prior signature invalid).
  # §7.5: notarization requires the Hardened Runtime. It is OFF by default so local
  # dev signing behaviour is unchanged, and ON automatically for a Developer ID
  # identity (the only identity that can be notarized) or when forced explicitly.
  CODESIGN_EXTRA=(--entitlements "${ENTITLEMENTS}")
  if [[ "${HARDENED}" == "1" ]]; then
    CODESIGN_EXTRA+=(--options runtime --timestamp)
    echo "    signing: ${SIGN_MODE} (${SIGN_ARG}) [hardened runtime]"
  else
    echo "    signing: ${SIGN_MODE} (${SIGN_ARG})"
  fi
  # bash 3.2 (system /bin/bash) treats "${empty[@]}" as unbound under `set -u`, so the
  # default non-hardened path would abort here. The `+` expansion drops to nothing instead.
  codesign --force --sign "${SIGN_ARG}" --identifier "${BUNDLE_ID}" \
    ${CODESIGN_EXTRA[@]+"${CODESIGN_EXTRA[@]}"} "${APP_BUNDLE}" >/dev/null
fi

# Verify codesign identifier matches Info.plist CFBundleIdentifier (TCC identity).
SIGNED_INFO="$(codesign_info "${APP_BUNDLE}")"
SIGNED_ID="$(awk -F= '/^Identifier=/{print $2; exit}' <<<"${SIGNED_INFO}")"
if [[ "${SIGNED_ID}" != "${BUNDLE_ID}" ]]; then
  echo "error: codesign Identifier=${SIGNED_ID} does not match ${BUNDLE_ID}" >&2
  exit 1
fi

# Verify usage descriptions survived packaging (required for TCC prompts / Settings listing).
for USAGE_KEY in NSAccessibilityUsageDescription NSInputMonitoringUsageDescription NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription; do
  if ! /usr/libexec/PlistBuddy -c "Print :${USAGE_KEY}" "${CONTENTS}/Info.plist" >/dev/null 2>&1; then
    echo "error: packaged Info.plist missing ${USAGE_KEY}" >&2
    exit 1
  fi
done
URL_SCHEME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleURLTypes:0:CFBundleURLSchemes:0' "${CONTENTS}/Info.plist" 2>/dev/null || true)"
if [[ "${URL_SCHEME}" != "devtype" ]]; then
  echo "error: packaged Info.plist missing devtype URL scheme (got '${URL_SCHEME}')" >&2
  exit 1
fi
SERVICE_MESSAGE="$(/usr/libexec/PlistBuddy -c 'Print :NSServices:0:NSMessage' "${CONTENTS}/Info.plist" 2>/dev/null || true)"
if [[ "${SERVICE_MESSAGE}" != "newSnippetFromSelection" ]]; then
  echo "error: packaged Info.plist missing Services message newSnippetFromSelection (got '${SERVICE_MESSAGE}')" >&2
  exit 1
fi
verify_narrow_local_network_ats "${CONTENTS}/Info.plist"

# The system, not DevType's in-process localization table, renders these prompt
# reasons. Validate the files inside the sealed bundle so a source-only resource
# or a broken copy loop cannot silently fall back to English.
LOCALIZED_INFO_COUNT=0
for SOURCE_LOCALIZED_INFO in "${ROOT}"/Resources/*.lproj/InfoPlist.strings; do
  [[ -f "${SOURCE_LOCALIZED_INFO}" ]] || continue
  LOCALIZED_INFO_COUNT=$((LOCALIZED_INFO_COUNT + 1))
  LANGUAGE_DIR="$(basename "$(dirname "${SOURCE_LOCALIZED_INFO}")")"
  PACKAGED_LOCALIZED_INFO="${RESOURCES_DIR}/${LANGUAGE_DIR}/InfoPlist.strings"
  if [[ ! -f "${PACKAGED_LOCALIZED_INFO}" ]]; then
    echo "error: packaged resources missing ${LANGUAGE_DIR}/InfoPlist.strings" >&2
    exit 1
  fi
  plutil -lint "${PACKAGED_LOCALIZED_INFO}" >/dev/null
  for USAGE_KEY in NSAccessibilityUsageDescription NSInputMonitoringUsageDescription NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription; do
    if ! /usr/libexec/PlistBuddy -c "Print :${USAGE_KEY}" "${PACKAGED_LOCALIZED_INFO}" >/dev/null 2>&1; then
      echo "error: ${LANGUAGE_DIR}/InfoPlist.strings missing ${USAGE_KEY}" >&2
      exit 1
    fi
  done
done
if [[ "${LOCALIZED_INFO_COUNT}" -eq 0 ]]; then
  echo "error: no localized InfoPlist.strings permission resources found" >&2
  exit 1
fi
# Same reasoning for the in-app string tables: verify what the sealed bundle carries.
if ! engine_resources_match; then
  echo "error: packaged ${ENGINE_RESOURCES_NAME} does not match the built one" >&2
  exit 1
fi
ENGINE_TABLE_COUNT=0
while IFS= read -r PACKAGED_TABLE; do
  ENGINE_TABLE_COUNT=$((ENGINE_TABLE_COUNT + 1))
  plutil -lint "${PACKAGED_TABLE}" >/dev/null
done < <(find "${ENGINE_RESOURCES_DST}" -path '*.lproj/*.strings' -type f | sort)
if [[ "${ENGINE_TABLE_COUNT}" -eq 0 ]]; then
  echo "error: ${ENGINE_RESOURCES_NAME} carries no .lproj string tables" >&2
  exit 1
fi
if ! appcore_resources_match; then
  echo "error: packaged ${APPCORE_RESOURCES_NAME} does not match the built one" >&2
  exit 1
fi
if [[ -z "$(find "${APPCORE_RESOURCES_DST}" -name 'Assets.car' -type f 2>/dev/null)" ]]; then
  echo "error: ${APPCORE_RESOURCES_NAME} carries no compiled Assets.car" >&2
  exit 1
fi
if [[ -z "$(find "${APPCORE_RESOURCES_DST}" -path '*/MarkdownPreview/index.html' -type f 2>/dev/null)" ]]; then
  echo "error: ${APPCORE_RESOURCES_NAME} carries no MarkdownPreview/index.html" >&2
  exit 1
fi
PACKAGED_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${CONTENTS}/Info.plist")"
if [[ "${PACKAGED_ID}" != "${BUNDLE_ID}" ]]; then
  echo "error: packaged CFBundleIdentifier=${PACKAGED_ID} does not match ${BUNDLE_ID}" >&2
  exit 1
fi

if ! codesign --verify --strict "${APP_BUNDLE}" >/dev/null 2>&1; then
  echo "error: codesign --verify failed for ${APP_BUNDLE}" >&2
  exit 1
fi
if ! devtype_signed_entitlements_match "${ENTITLEMENTS}" "${APP_BUNDLE}"; then
  echo "error: embedded entitlements do not match ${ENTITLEMENTS}" >&2
  exit 1
fi
if [[ "${SIGN_KIND}" != "developer-id" ]] && devtype_entitlements_has_data_protection_keychain "${ENTITLEMENTS}"; then
  echo "error: non-Developer-ID build (${SIGN_KIND}) must not embed Data Protection Keychain entitlements" >&2
  exit 1
fi
if ! devtype_bundle_hardened_runtime_matches "${APP_BUNDLE}" "${HARDENED}"; then
  echo "error: packaged Hardened Runtime state does not match effective policy ${HARDENED}" >&2
  exit 1
fi
if ! devtype_verify_whisper_framework "${APP_BUNDLE}" "${REQUIRE_WHISPER_FW}" "${HARDENED}"; then
  exit 1
fi
if ! devtype_verify_xpc_service "${APP_BUNDLE}" 1 "${HARDENED}"; then
  exit 1
fi
if ! devtype_verify_llama_framework "${APP_BUNDLE}" "${REQUIRE_LLAMA_FW}" "${HARDENED}"; then
  exit 1
fi

# Record both successful-package inputs only after signature, entitlement, and runtime checks pass.
# (Cannot compare MacOS/DevType sha256 to SPM — codesign rewrites the Mach-O signature blob.)
printf '%s\n' "${NEW_SOURCE_HASH}" > "${SOURCE_HASH_STAMP}"
printf '%s\n' "${NEW_ENTITLEMENTS_HASH}" > "${ENTITLEMENTS_HASH_STAMP}"
printf '%s\n' "${NEW_XPC_WORKER_HASH}" > "${XPC_WORKER_HASH_STAMP}"
if [[ -n "${NEW_WHISPER_FW_HASH}" ]]; then
  printf '%s\n' "${NEW_WHISPER_FW_HASH}" > "${WHISPER_FW_HASH_STAMP}"
else
  rm -f "${WHISPER_FW_HASH_STAMP}"
fi
if [[ -n "${NEW_LLAMA_FW_HASH}" ]]; then
  printf '%s\n' "${NEW_LLAMA_FW_HASH}" > "${LLAMA_FW_HASH_STAMP}"
else
  rm -f "${LLAMA_FW_HASH_STAMP}"
fi

CDHASH="$(awk -F= '/^CDHash=/{print $2; exit}' <<<"${SIGNED_INFO}")"
# The designated requirement is what TCC stores; print it so a CDHash-pinned bundle
# (grants reset on every rebuild) is visible at a glance.
REQUIREMENT_OUT="$(codesign -d -r- "${APP_BUNDLE}" 2>/dev/null || true)"
DESIGNATED_REQ="$(awk '/designated => /{sub(/^# */, ""); sub(/^designated => /, ""); print; exit}' \
  <<<"${REQUIREMENT_OUT}")"

# Remove competing legacy build/ bundles (exact + .stale leftovers).
if [[ -d "${STALE_APP}" ]]; then
  echo "warning: removing stale ${STALE_APP} (competes with ${APP_BUNDLE} for TCC / same bundle ID)."
  rm -rf "${STALE_APP}"
fi
if [[ -d "${STALE_SUFFIX}" ]]; then
  echo "warning: removing stale ${STALE_SUFFIX}"
  rm -rf "${STALE_SUFFIX}"
fi
shopt -s nullglob
for stale in "${ROOT}/build"/DevType.app.stale*; do
  echo "warning: removing stale ${stale}"
  rm -rf "${stale}"
done
shopt -u nullglob

echo "==> done: ${APP_BUNDLE}"
echo "    CFBundleIdentifier: ${BUNDLE_ID}"
echo "    codesign Identifier: ${SIGNED_ID}"
echo "    CDHash: ${CDHASH}"
echo "    Signing: ${SIGN_KIND} (${SIGN_ARG})"
echo "    Designated requirement: ${DESIGNATED_REQ:-unknown}"
echo "    Source sha256: ${NEW_SOURCE_HASH}"
echo "    Entitlements sha256: ${NEW_ENTITLEMENTS_HASH}"
echo "    Hardened Runtime: $([[ "${HARDENED}" == "1" ]] && echo enabled || echo disabled)"
if [[ "${SKIP_RESIGN}" -eq 1 ]]; then
  echo "    Resign: skipped (binary + identity plist unchanged; cosmetic-only changes deferred)"
else
  echo "    Resign: performed"
fi
if [[ "${SIGN_MODE}" == "ad-hoc" ]]; then
  echo "    Warning: ad-hoc signature — requirement is CDHash-pinned, so TCC grants reset"
  echo "             on every binary change. Fix once: ./Scripts/make-signing-cert.sh"
fi
echo "    Binary: ${BINARY}"
echo "    Run: open ${APP_BUNDLE}"
echo "    Or:  ${MACOS_DIR}/DevType"
echo "    Tip: install to Applications / Launchpad: ./Scripts/install-app.sh"
echo "    Tip: quit all other DevType copies before granting permissions"
if [[ "${SIGN_MODE}" == "certificate" ]]; then
  echo "    Tip: TCC grants are pinned to the certificate — they survive rebuilds"
  if [[ "${SIGN_KIND}" == "local" ]]; then
    echo "    Tip: this is the self-signed fallback. An Apple-issued certificate (free Apple ID,"
    echo "         Xcode > Settings > Accounts > Manage Certificates) additionally gives keychain"
    echo "         items a stable teamid: partition instead of a per-build cdhash: one."
  fi
else
  echo "    Tip: TCC grants stick across launches; they reset if the binary changes and is re-signed"
fi
