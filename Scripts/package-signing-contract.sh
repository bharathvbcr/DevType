#!/usr/bin/env bash
# Shared, side-effect-free signing invariants for package-app.sh and its hermetic regression test.
# This file is sourced; keep every public symbol under the devtype_ prefix.

devtype_entitlements_hash() {
  local plist="$1"
  # plistlib recursively sorts dictionary keys before emitting a binary plist. Hashing a raw/XML
  # or `plutil` conversion would make semantically identical dictionaries depend on key order.
  python3 -c 'import plistlib, sys; value = plistlib.load(open(sys.argv[1], "rb")); sys.stdout.buffer.write(plistlib.dumps(value, fmt=plistlib.FMT_BINARY, sort_keys=True))' "${plist}" \
    | shasum -a 256 \
    | awk '{print $1}'
}

devtype_empty_entitlements_hash() {
  python3 -c 'import plistlib, sys; sys.stdout.buffer.write(plistlib.dumps({}, fmt=plistlib.FMT_BINARY, sort_keys=True))' \
    | shasum -a 256 \
    | awk '{print $1}'
}

# `codesign --xml --entitlements -` emits no payload when the signature has no entitlement blob.
# Treat that as an empty dictionary, which is semantically identical to an empty source plist.
devtype_signed_entitlements_hash() {
  local signed_target="$1"
  local extracted
  local command_status
  local hash_status

  extracted="$(mktemp -t devtype-signed-entitlements)" || return 1
  if codesign -d --xml --entitlements - "${signed_target}" \
      >"${extracted}" 2>/dev/null; then
    command_status=0
  else
    command_status=$?
  fi
  if [[ "${command_status}" -ne 0 ]]; then
    rm -f "${extracted}"
    return "${command_status}"
  fi

  if [[ -s "${extracted}" ]]; then
    if devtype_entitlements_hash "${extracted}"; then
      hash_status=0
    else
      hash_status=$?
    fi
  else
    if devtype_empty_entitlements_hash; then
      hash_status=0
    else
      hash_status=$?
    fi
  fi
  rm -f "${extracted}"
  return "${hash_status}"
}

devtype_signed_entitlements_match() {
  local source_plist="$1"
  local signed_target="$2"
  local expected_hash
  local embedded_hash

  expected_hash="$(devtype_entitlements_hash "${source_plist}")" || return 1
  embedded_hash="$(devtype_signed_entitlements_hash "${signed_target}")" || return 1
  [[ "${embedded_hash}" == "${expected_hash}" ]]
}

devtype_entitlements_stamp_matches() {
  local source_plist="$1"
  local stamp="$2"
  local expected_hash
  local stamped_hash

  [[ -f "${stamp}" ]] || return 1
  expected_hash="$(devtype_entitlements_hash "${source_plist}")" || return 1
  stamped_hash="$(tr -d '[:space:]' < "${stamp}")"
  [[ "${#stamped_hash}" -eq 64 && "${stamped_hash}" != *[!0-9a-f]* ]] || return 1
  [[ "${stamped_hash}" == "${expected_hash}" ]]
}

# The skip-resign path is allowed only when both the successful-package stamp and the actual
# signature describe the current source entitlement set. Either signal alone can be stale.
devtype_entitlements_are_current() {
  local source_plist="$1"
  local stamp="$2"
  local signed_target="$3"

  devtype_entitlements_stamp_matches "${source_plist}" "${stamp}" \
    && devtype_signed_entitlements_match "${source_plist}" "${signed_target}"
}

devtype_effective_hardened_runtime() {
  local requested="$1"
  local sign_kind="$2"

  case "${requested}" in
    auto)
      if [[ "${sign_kind}" == "developer-id" ]]; then
        printf '1\n'
      else
        printf '0\n'
      fi
      ;;
    0|1)
      printf '%s\n' "${requested}"
      ;;
    *)
      return 1
      ;;
  esac
}

devtype_select_entitlements() {
  local sign_kind="$1"
  local root_dir="$2"
  local provisioning_profile="${3:-}"

  # Data Protection Keychain entitlements (keychain-access-groups) require a provisioning
  # profile and Developer ID signing; AMFI SIGKILLs self-signed or ad-hoc binaries that
  # claim them. Fall back to the local entitlement profile whenever either is absent.
  if [[ "${sign_kind}" == "developer-id" && -n "${provisioning_profile}" && -f "${provisioning_profile}" ]]; then
    printf '%s\n' "${root_dir}/Resources/DevType.release.entitlements"
  else
    printf '%s\n' "${root_dir}/Resources/DevType.entitlements"
  fi
}

devtype_entitlements_has_data_protection_keychain() {
  local plist="$1"
  # At least one keychain-access-groups element. plutil ships with macOS; no python3 needed.
  plutil -extract keychain-access-groups.0 raw -o /dev/null "${plist}" >/dev/null 2>&1
}

# Resources/DevType.release.entitlements is a template: `$(AppIdentifierPrefix)` is an Xcode
# build setting that codesign never expands, so signing the file as-is would claim a literal
# "$(AppIdentifierPrefix)com.devtype.app.vault" group the profile does not grant. Render it
# against the *decoded* provisioning profile (`security cms -D -i <profile>`): substitute the
# profile's TeamIdentifier, and copy the application / team identifier entitlements the profile
# itself grants, when it grants them. Fails (non-zero) rather than emitting an unexpanded template.
devtype_render_release_entitlements() {
  local template="$1"
  local profile_plist="$2"
  local out="$3"
  local team key value
  team="$(/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' "${profile_plist}" 2>/dev/null)" || team=""
  if [[ ! "${team}" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "error: provisioning profile has no valid TeamIdentifier" >&2
    return 1
  fi
  # shellcheck disable=SC2016 # the literal Xcode setting "$(AppIdentifierPrefix)" is the match
  sed -e 's/\$(AppIdentifierPrefix)/'"${team}"'./g' "${template}" > "${out}"
  # shellcheck disable=SC2016 # a literal "$(" means an unexpanded build setting
  if grep -Fq '$(' "${out}"; then
    echo "error: ${template} still has an unexpanded build setting after rendering" >&2
    return 1
  fi
  for key in com.apple.application-identifier com.apple.developer.team-identifier; do
    if value="$(/usr/libexec/PlistBuddy -c "Print :Entitlements:${key}" "${profile_plist}" 2>/dev/null)"; then
      /usr/libexec/PlistBuddy -c "Delete :${key}" "${out}" >/dev/null 2>&1 || true
      /usr/libexec/PlistBuddy -c "Add :${key} string ${value}" "${out}" >/dev/null
    fi
  done
  plutil -lint "${out}" >/dev/null
}

devtype_bundle_hardened_runtime_matches() {
  local signed_target="$1"
  local required="$2"
  local signing_info

  signing_info="$(codesign -dv "${signed_target}" 2>&1)" || return 1
  case "${required}" in
    1)
      grep -q 'flags=.*runtime' <<<"${signing_info}"
      ;;
    0)
      ! grep -q 'flags=.*runtime' <<<"${signing_info}"
      ;;
    *)
      return 1
      ;;
  esac
}

# --- Embedded whisper.framework (SwiftPM binary target, PR #186) -------------------------------

devtype_whisper_framework_path() {
  printf '%s\n' "$1/Contents/Frameworks/whisper.framework"
}

# 0 when the Mach-O links whisper.framework (so the packaged app dies in dyld without it).
devtype_binary_links_whisper_framework() {
  local binary="$1"
  grep -q 'whisper\.framework/' < <(otool -L "${binary}" 2>/dev/null)
}

# Content fingerprint of a framework tree (relative paths + file bytes, symlink targets). A changed
# framework must force the re-sign path even when the DevType binary itself is unchanged.
devtype_whisper_framework_hash() {
  local framework="$1"
  [[ -d "${framework}" && ! -L "${framework}" ]] || return 1
  (
    cd "${framework}" || exit 1
    find . \( -type f -o -type l \) -print | LC_ALL=C sort | while IFS= read -r entry; do
      if [[ -L "${entry}" ]]; then
        printf 'L %s -> %s\n' "${entry}" "$(readlink "${entry}")"
      else
        printf 'F %s %s\n' "${entry}" "$(shasum -a 256 "${entry}" | awk '{print $1}')"
      fi
    done
  ) | shasum -a 256 | awk '{print $1}'
}

# Signs the nested framework before the bundle (no --deep), with the bundle's runtime policy.
devtype_sign_whisper_framework() {
  local sign_arg="$1"
  local hardened="$2"
  local framework="$3"
  local extra=()
  if [[ "${hardened}" == "1" ]]; then
    extra+=(--options runtime --timestamp)
  fi
  codesign --force --sign "${sign_arg}" ${extra[@]+"${extra[@]}"} "${framework}" >/dev/null
}

# Packaged-bundle check: the framework must be a real directory (never a symlink out of the
# bundle), pass a strict signature check, and match the bundle's Hardened Runtime state.
# required=1 (the executable links it) turns absence into a failure.
devtype_verify_whisper_framework() {
  local app="$1"
  local required="${2:-0}"
  local hardened="${3:-}"
  local framework
  framework="$(devtype_whisper_framework_path "${app}")"

  if [[ ! -e "${framework}" && ! -L "${framework}" ]]; then
    if [[ "${required}" == "1" ]]; then
      echo "error: ${app} links whisper.framework but Contents/Frameworks/whisper.framework is missing" >&2
      return 1
    fi
    return 0
  fi
  if [[ -L "${framework}" || ! -d "${framework}" ]]; then
    echo "error: ${framework} must be a regular directory inside the bundle" >&2
    return 1
  fi
  if ! codesign --verify --strict "${framework}" >/dev/null 2>&1; then
    echo "error: ${framework} failed codesign --verify --strict" >&2
    return 1
  fi
  if [[ -n "${hardened}" ]]; then
    if ! devtype_bundle_hardened_runtime_matches "${framework}" "${hardened}"; then
      echo "error: ${framework} Hardened Runtime state does not match ${hardened}" >&2
      return 1
    fi
  fi
  return 0
}

# --- Embedded XPC service (com.devtype.llm-worker.xpc) ---------------------------------------

devtype_xpc_service_path() {
  printf '%s\n' "$1/Contents/XPCServices/com.devtype.llm-worker.xpc"
}

# The worker is its own process, so dyld resolves its @rpath frameworks from the worker's own
# load commands, not the app's. Package.swift links this rpath into DevTypeLLMWorker.
devtype_xpc_frameworks_rpath() {
  printf '%s\n' '@executable_path/../../../../Frameworks'
}

# 0 when the worker links no embedded framework, or carries the rpath that finds them.
devtype_xpc_worker_resolves_frameworks() {
  local worker="$1"
  local rpaths
  if ! devtype_binary_links_llama_framework "${worker}" \
    && ! devtype_binary_links_whisper_framework "${worker}"; then
    return 0
  fi
  rpaths="$(otool -l "${worker}" 2>/dev/null | awk '
    $1 == "cmd" { rpath = ($2 == "LC_RPATH") }
    rpath && $1 == "path" { print $2 }')"
  grep -Fxq -- "$(devtype_xpc_frameworks_rpath)" <<<"${rpaths}"
}

# Content fingerprint of the XPC worker inputs (binary + staged Info.plist + entitlements).
devtype_xpc_service_inputs_hash() {
  local worker_bin="$1"
  local info_plist="$2"
  local entitlements="$3"
  {
    printf 'bin %s\n' "$(shasum -a 256 "${worker_bin}" | awk '{print $1}')"
    printf 'plist %s\n' "$(shasum -a 256 "${info_plist}" | awk '{print $1}')"
    printf 'ent %s\n' "$(devtype_entitlements_hash "${entitlements}")"
  } | shasum -a 256 | awk '{print $1}'
}

# Signs the nested XPC service before the outer app bundle (no --deep), with the bundle's
# Hardened Runtime policy and strictly offline entitlements.
devtype_sign_xpc_service() {
  local sign_arg="$1"
  local hardened="$2"
  local xpc_bundle="$3"
  local entitlements="$4"
  local extra=(--entitlements "${entitlements}")
  if [[ "${hardened}" == "1" ]]; then
    extra+=(--options runtime --timestamp)
  fi
  codesign --force --sign "${sign_arg}" --identifier "com.devtype.llm-worker" \
    ${extra[@]+"${extra[@]}"} "${xpc_bundle}" >/dev/null
}

# Packaged-bundle check: com.devtype.llm-worker.xpc must be a real directory with valid
# XPC! Info.plist metadata, executable binary, strict codesign verification, matching
# Hardened Runtime state, and zero network entitlements.
devtype_verify_xpc_service() {
  local app="$1"
  local required="${2:-0}"
  local hardened="${3:-}"
  local xpc_bundle xpc_plist xpc_exec xpc_id xpc_pkg xpc_ent_tmp
  xpc_bundle="$(devtype_xpc_service_path "${app}")"

  if [[ ! -e "${xpc_bundle}" && ! -L "${xpc_bundle}" ]]; then
    if [[ "${required}" == "1" ]]; then
      echo "error: ${app} is missing required Contents/XPCServices/com.devtype.llm-worker.xpc" >&2
      return 1
    fi
    return 0
  fi
  if [[ -L "${xpc_bundle}" || ! -d "${xpc_bundle}" ]]; then
    echo "error: ${xpc_bundle} must be a regular directory inside the bundle" >&2
    return 1
  fi

  xpc_plist="${xpc_bundle}/Contents/Info.plist"
  xpc_exec="${xpc_bundle}/Contents/MacOS/DevTypeLLMWorker"
  if [[ ! -f "${xpc_plist}" || ! -x "${xpc_exec}" ]]; then
    echo "error: ${xpc_bundle} is missing Contents/Info.plist or executable Contents/MacOS/DevTypeLLMWorker" >&2
    return 1
  fi

  xpc_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${xpc_plist}" 2>/dev/null || true)"
  xpc_pkg="$(/usr/libexec/PlistBuddy -c 'Print :CFBundlePackageType' "${xpc_plist}" 2>/dev/null || true)"
  if [[ "${xpc_id}" != "com.devtype.llm-worker" ]]; then
    echo "error: ${xpc_plist} CFBundleIdentifier must be com.devtype.llm-worker (got '${xpc_id}')" >&2
    return 1
  fi
  if [[ "${xpc_pkg}" != "XPC!" ]]; then
    echo "error: ${xpc_plist} CFBundlePackageType must be XPC! (got '${xpc_pkg}')" >&2
    return 1
  fi

  if ! devtype_xpc_worker_resolves_frameworks "${xpc_exec}"; then
    echo "error: ${xpc_exec} links an embedded framework it cannot load (missing rpath $(devtype_xpc_frameworks_rpath))" >&2
    return 1
  fi

  if ! codesign --verify --strict "${xpc_bundle}" >/dev/null 2>&1; then
    echo "error: ${xpc_bundle} failed codesign --verify --strict" >&2
    return 1
  fi
  if [[ -n "${hardened}" ]]; then
    if ! devtype_bundle_hardened_runtime_matches "${xpc_bundle}" "${hardened}"; then
      echo "error: ${xpc_bundle} Hardened Runtime state does not match ${hardened}" >&2
      return 1
    fi
  fi

  # Offline guardrail: the XPC worker must never carry network entitlements.
  xpc_ent_tmp="$(mktemp -t devtype-xpc-entitlements)" || return 1
  if codesign -d --xml --entitlements - "${xpc_bundle}" >"${xpc_ent_tmp}" 2>/dev/null && [[ -s "${xpc_ent_tmp}" ]]; then
    local forbidden_key
    for forbidden_key in \
      com.apple.security.network.client \
      com.apple.security.network.server; do
      if plutil -extract "${forbidden_key}" raw -o /dev/null "${xpc_ent_tmp}" >/dev/null 2>&1; then
        rm -f "${xpc_ent_tmp}"
        echo "error: ${xpc_bundle} must not claim network entitlement ${forbidden_key}" >&2
        return 1
      fi
    done
  fi
  rm -f "${xpc_ent_tmp}"
}

# --- Embedded llama.framework (SwiftPM binary target in Packages/LocalLLMRuntime) --------------

devtype_llama_framework_path() {
  printf '%s\n' "$1/Contents/Frameworks/llama.framework"
}

# 0 when the Mach-O links llama.framework (so the packaged app dies in dyld without it).
devtype_binary_links_llama_framework() {
  local binary="$1"
  grep -q 'llama\.framework/' < <(otool -L "${binary}" 2>/dev/null)
}

# Content fingerprint of llama.framework (relative paths + file bytes, symlink targets).
devtype_llama_framework_hash() {
  devtype_whisper_framework_hash "$1"
}

# Signs the nested llama.framework before the bundle (no --deep), with the bundle's runtime policy.
devtype_sign_llama_framework() {
  devtype_sign_whisper_framework "$@"
}

# Packaged-bundle check: llama.framework must be a real directory (never a symlink out of the
# bundle), pass a strict signature check, and match the bundle's Hardened Runtime state.
# required=1 (the executable links it) turns absence into a failure.
devtype_verify_llama_framework() {
  local app="$1"
  local required="${2:-0}"
  local hardened="${3:-}"
  local framework
  framework="$(devtype_llama_framework_path "${app}")"

  if [[ ! -e "${framework}" && ! -L "${framework}" ]]; then
    if [[ "${required}" == "1" ]]; then
      echo "error: ${app} links llama.framework but Contents/Frameworks/llama.framework is missing" >&2
      return 1
    fi
    return 0
  fi
  if [[ -L "${framework}" || ! -d "${framework}" ]]; then
    echo "error: ${framework} must be a regular directory inside the bundle" >&2
    return 1
  fi
  if ! codesign --verify --strict "${framework}" >/dev/null 2>&1; then
    echo "error: ${framework} failed codesign --verify --strict" >&2
    return 1
  fi
  if [[ -n "${hardened}" ]]; then
    if ! devtype_bundle_hardened_runtime_matches "${framework}" "${hardened}"; then
      echo "error: ${framework} Hardened Runtime state does not match ${hardened}" >&2
      return 1
    fi
  fi
  return 0
}
