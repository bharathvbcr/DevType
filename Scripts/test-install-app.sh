#!/usr/bin/env bash
# Hermetic regression tests for install-app.sh's validation, rollback, and canonical-path cleanup.
# Every app path is under a temporary directory; this test never reads or writes either real
# Applications directory and never signals a real DevType process.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALLER="${ROOT}/Scripts/install-app.sh"
TEST_ROOT="$(mktemp -d /tmp/devtype-install-test.XXXXXX)"
trap 'rm -rf "${TEST_ROOT}"' EXIT

PASS=0
FAIL=0

pass() {
  echo "  ok   $1"
  PASS=$((PASS + 1))
}

fail() {
  echo "  FAIL $1" >&2
  FAIL=$((FAIL + 1))
}

make_bundle() {
  local path="$1"
  local identifier="$2"
  local marker="$3"
  local requirement="${4:-identifier \"${identifier}\"}"
  mkdir -p "${path}/Contents/MacOS"
  plutil -create xml1 "${path}/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string ${identifier}" \
    "${path}/Contents/Info.plist" >/dev/null
  /usr/libexec/PlistBuddy -c 'Add :CFBundleExecutable string DevType' \
    "${path}/Contents/Info.plist" >/dev/null
  /usr/libexec/PlistBuddy -c 'Add :CFBundlePackageType string APPL' \
    "${path}/Contents/Info.plist" >/dev/null
  cp /usr/bin/true "${path}/Contents/MacOS/DevType"
  printf '%s\n' "${marker}" > "${path}/fixture-marker"
  printf '%s\n' "${requirement}" > "${path}/designated-requirement"
  touch "${path}/signature-valid"
}

make_case() {
  local name="$1"
  CASE_ENV=()
  CASE_ROOT="${TEST_ROOT}/${name}"
  CASE_REPO="${CASE_ROOT}/repo"
  CASE_SYSTEM_DEST="${CASE_ROOT}/system/DevType.app"
  CASE_USER_DEST="${CASE_ROOT}/user/DevType.app"
  CASE_INSTALLER="${CASE_REPO}/Scripts/install-app.sh"
  CASE_OUTPUT="${CASE_ROOT}/installer.out"
  CASE_ERROR="${CASE_ROOT}/installer.err"
  CASE_TCC_RESET_LOG="${CASE_ROOT}/tcc-reset.log"
  CASE_PACKAGE_LOG="${CASE_ROOT}/package.log"
  CASE_PKILL_LOG="${CASE_ROOT}/pkill.log"
  CASE_STUBS="${CASE_ROOT}/stubs"

  mkdir -p "${CASE_REPO}/Scripts" "${CASE_STUBS}" "${CASE_ROOT}/home"
  sed \
    -e "s|^SYSTEM_DEST=.*$|SYSTEM_DEST=\"${CASE_SYSTEM_DEST}\"|" \
    -e "s|^USER_DEST=.*$|USER_DEST=\"${CASE_USER_DEST}\"|" \
    "${INSTALLER}" > "${CASE_INSTALLER}"
  chmod +x "${CASE_INSTALLER}"

  cat > "${CASE_REPO}/Scripts/package-app.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
# The harness creates the exact packaged fixture before invoking the installer.
: "${STUB_PACKAGE_LOG:?}"
printf 'identity=%s\n' "${DEVTYPE_SIGN_IDENTITY-<unset>}" >> "${STUB_PACKAGE_LOG}"
exit "${STUB_PACKAGE_RC:-0}"
STUB

  cat > "${CASE_REPO}/Scripts/reset-tcc.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
: "${STUB_TCC_RESET_LOG:?}"
printf 'reset\n' >> "${STUB_TCC_RESET_LOG}"
STUB

  cat > "${CASE_STUBS}/pgrep" <<'STUB'
#!/usr/bin/env bash
exit "${STUB_PGREP_RC:-1}"
STUB

  cat > "${CASE_STUBS}/pkill" <<'STUB'
#!/usr/bin/env bash
printf 'pkill %s\n' "$*" >> "${STUB_PKILL_LOG:?}"
exit 0
STUB

  cat > "${CASE_STUBS}/codesign" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
app="${!#}"
if [[ "$1" == "--verify" ]]; then
  if [[ "${STUB_FAIL_INSTALLED_VERIFY:-0}" == "1" ]] && \
     { [[ "${app}" == "${STUB_SYSTEM_DEST}" ]] || \
       [[ "${app}" == "${STUB_USER_DEST}" ]]; }; then
    exit 71
  fi
  [[ -f "${app}/signature-valid" ]] || exit 1
  # `-R=<requirement>`: exit 3 like the real tool when the code does not satisfy it. A bundle
  # satisfies its own requirement and any other listed in `also-satisfies`.
  for arg in "$@"; do
    if [[ "${arg}" == -R=* ]]; then
      wanted="${arg#-R=}"
      [[ "$(cat "${app}/designated-requirement" 2>/dev/null)" == "${wanted}" ]] && exit 0
      grep -Fxq -- "${wanted}" "${app}/also-satisfies" 2>/dev/null && exit 0
      exit 3
    fi
  done
  exit 0
fi
if [[ "$1" == "-d" && "${2:-}" == "-r-" ]]; then
  [[ -d "${app}" ]] || exit 1
  [[ -f "${app}/designated-requirement" ]] || exit 1
  printf '# designated => %s\n' "$(<"${app}/designated-requirement")" >&2
  exit
fi
if [[ "$1" == "-dvvv" ]]; then
  identifier="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
    "${app}/Contents/Info.plist" 2>/dev/null || true)"
  echo "Identifier=${identifier}" >&2
  if [[ -f "${app}/authority" ]]; then
    authority="$(<"${app}/authority")"
  else
    authority='DevType Test Identity'
  fi
  [[ -z "${authority}" ]] || echo "Authority=${authority}" >&2
  exit
fi
exit 2
STUB

  cat > "${CASE_STUBS}/ditto" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
/usr/bin/ditto "$@"
destination="${!#}"
if [[ "${STUB_CORRUPT_STAGE:-0}" == "1" && "${destination}" == *.new.* ]]; then
  /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.example.impostor' \
    "${destination}/Contents/Info.plist" >/dev/null
fi
STUB

  cat > "${CASE_STUBS}/mv" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
source_path="$1"
destination="$2"
if [[ "${STUB_FAIL_INSTALL_MOVES:-0}" == "1" && "${source_path}" == *.new.* ]] && \
   { [[ "${destination}" == "${STUB_SYSTEM_DEST}" ]] || \
     [[ "${destination}" == "${STUB_USER_DEST}" ]]; }; then
  exit 73
fi
exec /bin/mv "$@"
STUB

  chmod +x \
    "${CASE_REPO}/Scripts/package-app.sh" \
    "${CASE_REPO}/Scripts/reset-tcc.sh" \
    "${CASE_STUBS}/pgrep" \
    "${CASE_STUBS}/pkill" \
    "${CASE_STUBS}/codesign" \
    "${CASE_STUBS}/ditto" \
    "${CASE_STUBS}/mv"
}

run_case() {
  local corrupt_stage="${1:-0}"
  local fail_install_moves="${2:-0}"
  local fail_installed_verify="${3:-0}"
  local rc=0
  # The caller's own signing knobs must not leak into a hermetic case.
  env -u DEVTYPE_SIGN_IDENTITY -u DEVTYPE_ALLOW_PERMISSION_RESET \
    ${CASE_ENV[@]+"${CASE_ENV[@]}"} \
    PATH="${CASE_STUBS}:${PATH}" \
    HOME="${CASE_ROOT}/home" \
    STUB_PACKAGE_LOG="${CASE_PACKAGE_LOG}" \
    STUB_PKILL_LOG="${CASE_PKILL_LOG}" \
    STUB_CORRUPT_STAGE="${corrupt_stage}" \
    STUB_FAIL_INSTALL_MOVES="${fail_install_moves}" \
    STUB_FAIL_INSTALLED_VERIFY="${fail_installed_verify}" \
    STUB_SYSTEM_DEST="${CASE_SYSTEM_DEST}" \
    STUB_USER_DEST="${CASE_USER_DEST}" \
    STUB_TCC_RESET_LOG="${CASE_TCC_RESET_LOG}" \
    "${CASE_INSTALLER}" debug >"${CASE_OUTPUT}" 2>"${CASE_ERROR}" || rc=$?
  return "${rc}"
}

marker_is() {
  local app="$1"
  local expected="$2"
  [[ -f "${app}/fixture-marker" ]] && \
    [[ "$(<"${app}/fixture-marker")" == "${expected}" ]]
}

quarantine_contains() {
  local expected="$1"
  local marker
  while IFS= read -r marker; do
    [[ "$(<"${marker}")" == "${expected}" ]] && return 0
  done < <(find "${CASE_REPO}/build/.quarantine" -type f -name fixture-marker 2>/dev/null)
  return 1
}

tcc_reset_count() {
  if [[ ! -f "${CASE_TCC_RESET_LOG}" ]]; then
    printf '0\n'
    return
  fi
  awk 'END { print NR }' "${CASE_TCC_RESET_LOG}"
}

echo "==> valid install preserves every displaced bundle and removes the canonical duplicate"
make_case valid
make_bundle "${CASE_REPO}/.build/DevType.app" com.devtype.app new-source
make_bundle "${CASE_SYSTEM_DEST}" com.devtype.app old-system
make_bundle "${CASE_USER_DEST}" com.devtype.app old-user
if run_case; then
  if marker_is "${CASE_SYSTEM_DEST}" new-source; then
    pass "verified bundle installed at preferred destination"
  else
    fail "preferred destination does not contain the new bundle"
  fi
  if [[ ! -e "${CASE_USER_DEST}" ]]; then
    pass "alternate same-bundle destination was removed"
  else
    fail "alternate same-bundle destination survived a successful install"
  fi
  if quarantine_contains old-system \
      && quarantine_contains old-user \
      && quarantine_contains new-source; then
    pass "old destination, alternate destination, and package source are all recoverable"
  else
    fail "quarantine did not retain every displaced bundle with a unique path"
  fi
  if ! grep -Fq 'Single identity' "${CASE_OUTPUT}"; then
    pass "installer does not claim it searched the whole machine for duplicates"
  else
    fail "installer printed the false 'Single identity' claim"
  fi
else
  fail "valid installation unexpectedly failed"
fi

echo "==> copied bundle is validated before either destination is displaced"
make_case invalid-stage
make_bundle "${CASE_REPO}/.build/DevType.app" com.devtype.app new-source
make_bundle "${CASE_SYSTEM_DEST}" com.devtype.app old-system
make_bundle "${CASE_USER_DEST}" com.devtype.app old-user
if run_case 1 0; then
  fail "installer accepted a staged bundle with the wrong identifier"
else
  if marker_is "${CASE_SYSTEM_DEST}" old-system \
      && marker_is "${CASE_USER_DEST}" old-user; then
    pass "invalid staging leaves both existing destinations untouched"
  else
    fail "invalid staging displaced an existing destination"
  fi
fi

echo "==> a failed final move rolls each old destination back"
make_case failed-move
make_bundle "${CASE_REPO}/.build/DevType.app" com.devtype.app new-source
make_bundle "${CASE_SYSTEM_DEST}" com.devtype.app old-system
make_bundle "${CASE_USER_DEST}" com.devtype.app old-user
if run_case 0 1; then
  fail "installer reported success when both final moves failed"
else
  if marker_is "${CASE_SYSTEM_DEST}" old-system \
      && marker_is "${CASE_USER_DEST}" old-user; then
    pass "failed moves restore both previous destinations"
  else
    fail "a failed move destroyed a previous destination"
  fi
fi

echo "==> a failed in-place verification restores each old destination"
make_case failed-installed-verification
make_bundle "${CASE_REPO}/.build/DevType.app" com.devtype.app new-source
make_bundle "${CASE_SYSTEM_DEST}" com.devtype.app old-system
make_bundle "${CASE_USER_DEST}" com.devtype.app old-user
if run_case 0 0 1; then
  fail "installer reported success after forced in-place verification failures"
else
  if marker_is "${CASE_SYSTEM_DEST}" old-system \
      && marker_is "${CASE_USER_DEST}" old-user; then
    pass "failed in-place verification restores both previous destinations"
  else
    fail "in-place verification failure destroyed a previous destination"
  fi
fi

echo "==> unrelated alternate bundle is never quarantined by pathname alone"
make_case unrelated-alternate
make_bundle "${CASE_REPO}/.build/DevType.app" com.devtype.app new-source
make_bundle "${CASE_USER_DEST}" com.example.unrelated unrelated-user-app
if run_case; then
  if marker_is "${CASE_SYSTEM_DEST}" new-source \
      && marker_is "${CASE_USER_DEST}" unrelated-user-app; then
    pass "only an alternate with the DevType bundle identifier is quarantined"
  else
    fail "installer removed an unrelated alternate-path app"
  fi
else
  fail "install with an unrelated alternate-path app unexpectedly failed"
fi

echo "==> TCC continuity follows the DevType bundle that was actually replaced"
make_case tcc-selected-fallback
make_bundle \
  "${CASE_REPO}/.build/DevType.app" \
  com.devtype.app \
  new-source \
  'identifier "com.devtype.app" and anchor apple generic'
make_bundle \
  "${CASE_SYSTEM_DEST}" \
  com.example.unrelated \
  unrelated-system-app \
  'identifier "com.devtype.app" and anchor apple generic'
make_bundle \
  "${CASE_USER_DEST}" \
  com.devtype.app \
  old-user \
  'identifier "com.devtype.app" and cdhash H"old-user"'
if run_case; then
  if marker_is "${CASE_SYSTEM_DEST}" unrelated-system-app \
      && marker_is "${CASE_USER_DEST}" new-source; then
    pass "fallback preserves the unrelated system app and replaces the user DevType copy"
  else
    fail "fallback displaced the wrong bundle or failed to install the user copy"
  fi
  if [[ "$(tcc_reset_count)" == "1" ]]; then
    pass "changed requirement resets TCC exactly once"
  else
    fail "changed requirement did not reset TCC exactly once"
  fi
  if grep -Fq "old (${CASE_USER_DEST}): identifier \"com.devtype.app\" and cdhash H\"old-user\"" "${CASE_OUTPUT}" \
      && grep -Fq 'new: identifier "com.devtype.app" and anchor apple generic' "${CASE_OUTPUT}"; then
    pass "TCC comparison reports the replaced user bundle requirement"
  else
    fail "TCC comparison used a requirement from the wrong destination"
  fi
else
  fail "valid fallback installation unexpectedly failed"
fi

echo "==> unchanged requirement does not reset TCC"
make_case tcc-unchanged
make_bundle \
  "${CASE_REPO}/.build/DevType.app" \
  com.devtype.app \
  new-source \
  'identifier "com.devtype.app" and anchor apple generic'
make_bundle \
  "${CASE_SYSTEM_DEST}" \
  com.example.unrelated \
  unrelated-system-app \
  'identifier "com.example.unrelated" and cdhash H"impostor"'
make_bundle \
  "${CASE_USER_DEST}" \
  com.devtype.app \
  old-user \
  'identifier "com.devtype.app" and anchor apple generic'
if run_case; then
  if marker_is "${CASE_SYSTEM_DEST}" unrelated-system-app \
      && marker_is "${CASE_USER_DEST}" new-source \
      && [[ ! -e "${CASE_TCC_RESET_LOG}" ]]; then
    pass "unchanged fallback DevType requirement leaves TCC records intact"
  else
    fail "unrelated system requirement triggered a reset or was displaced"
  fi
else
  fail "unchanged-requirement installation unexpectedly failed"
fi

echo "==> first install without an existing DevType does not reset TCC"
make_case tcc-first-install
make_bundle \
  "${CASE_REPO}/.build/DevType.app" \
  com.devtype.app \
  new-source \
  'identifier "com.devtype.app" and anchor apple generic'
if run_case; then
  if [[ ! -e "${CASE_TCC_RESET_LOG}" ]]; then
    pass "first install has no stale DevType requirement to reset"
  else
    fail "first install reset TCC without a prior DevType bundle"
  fi
else
  fail "first installation unexpectedly failed"
fi

echo "==> unreadable prior DevType requirement resets TCC rather than assuming continuity"
make_case tcc-old-requirement-unreadable
make_bundle \
  "${CASE_REPO}/.build/DevType.app" \
  com.devtype.app \
  new-source \
  'identifier "com.devtype.app" and anchor apple generic'
make_bundle "${CASE_SYSTEM_DEST}" com.devtype.app old-system
rm "${CASE_SYSTEM_DEST}/designated-requirement"
if run_case; then
  if marker_is "${CASE_SYSTEM_DEST}" new-source \
      && [[ "$(tcc_reset_count)" == "1" ]]; then
    pass "unknown prior continuity installs safely and resets TCC exactly once"
  else
    fail "unknown prior continuity was treated as unchanged"
  fi
else
  fail "install with an unreadable prior requirement unexpectedly failed"
fi

echo "==> unreadable packaged requirement fails before an installed bundle is displaced"
make_case tcc-new-requirement-unreadable
make_bundle "${CASE_REPO}/.build/DevType.app" com.devtype.app new-source
rm "${CASE_REPO}/.build/DevType.app/designated-requirement"
make_bundle "${CASE_SYSTEM_DEST}" com.devtype.app old-system
if run_case; then
  fail "installer accepted a package with an unreadable designated requirement"
else
  if marker_is "${CASE_SYSTEM_DEST}" old-system \
      && [[ ! -e "${CASE_TCC_RESET_LOG}" ]]; then
    pass "unknown new identity leaves the installed bundle and TCC records untouched"
  else
    fail "unknown new identity mutated the existing installation"
  fi
fi

# --- signing continuity -----------------------------------------------------
# The regression this exists for: a Mac gained a second certificate, the next update silently
# re-signed DevType with it, and every permission was wiped without a word beforehand.
APPLE_DEV_CN='Apple Development: dev@example.com (ABCDE12345)'
DEVID_CN='Developer ID Application: Example (TEAM123456)'
APPLE_DEV_REQ="identifier \"com.devtype.app\" and anchor apple generic and certificate leaf[subject.CN] = \"${APPLE_DEV_CN}\""
DEVID_REQ='identifier "com.devtype.app" and anchor apple generic and certificate leaf[subject.OU] = TEAM123456'

make_signed_bundle() {
  local path="$1" marker="$2" authority="$3" requirement="$4"
  make_bundle "${path}" com.devtype.app "${marker}" "${requirement}"
  printf '%s' "${authority}" > "${path}/authority"
}

packaged_identity() { sed -n 's/^identity=//p' "${CASE_PACKAGE_LOG}" 2>/dev/null; }

check() {
  local desc="$1"
  shift
  if "$@"; then pass "${desc}"; else fail "${desc}"; fi
}

echo "==> an update signs with the certificate the installed copy already uses"
make_case continuity-pin
make_signed_bundle "${CASE_REPO}/.build/DevType.app" new-source "${APPLE_DEV_CN}" "${APPLE_DEV_REQ}"
make_signed_bundle "${CASE_SYSTEM_DEST}" old-system "${APPLE_DEV_CN}" "${APPLE_DEV_REQ}"
if run_case; then
  check "packaging is pinned to the installed certificate" \
    test "$(packaged_identity)" = "${APPLE_DEV_CN}"
  check "a pinned update leaves permissions alone" test "$(tcc_reset_count)" = 0
else
  fail "pinned update unexpectedly failed"
fi

echo "==> the user-Applications copy supplies the certificate when it is the only DevType"
make_case continuity-pin-user
make_signed_bundle "${CASE_REPO}/.build/DevType.app" new-source "${DEVID_CN}" "${DEVID_REQ}"
make_bundle "${CASE_SYSTEM_DEST}" com.example.unrelated unrelated
printf 'Unrelated Signer' > "${CASE_SYSTEM_DEST}/authority"
make_signed_bundle "${CASE_USER_DEST}" old-user "${DEVID_CN}" "${DEVID_REQ}"
if run_case; then
  check "an unrelated app never supplies the certificate" \
    test "$(packaged_identity)" = "${DEVID_CN}"
else
  fail "user-copy pinned update unexpectedly failed"
fi

echo "==> a build that would lose permissions is refused before anything is touched"
make_case continuity-refuse
make_signed_bundle "${CASE_REPO}/.build/DevType.app" new-source "${DEVID_CN}" "${DEVID_REQ}"
make_signed_bundle "${CASE_SYSTEM_DEST}" old-system "${APPLE_DEV_CN}" "${APPLE_DEV_REQ}"
CASE_ENV=("DEVTYPE_SIGN_IDENTITY=${DEVID_CN}" STUB_PGREP_RC=0)
if run_case; then
  fail "installer switched certificates without being asked"
else
  pass "installer refuses to switch certificates without being asked"
fi
check "the installed app is untouched by a refusal" marker_is "${CASE_SYSTEM_DEST}" old-system
check "the running app is not quit by a refusal" test ! -e "${CASE_PKILL_LOG}"
check "permissions are untouched by a refusal" test "$(tcc_reset_count)" = 0
check "the refusal names the way to proceed" \
  grep -Fq 'DEVTYPE_ALLOW_PERMISSION_RESET=1' "${CASE_ERROR}"
check "an explicit identity reaches packaging unchanged" \
  test "$(packaged_identity)" = "${DEVID_CN}"

echo "==> two installed copies with different certificates are not resolved by a silent reset"
make_case continuity-copies-disagree
make_signed_bundle "${CASE_REPO}/.build/DevType.app" new-source "${DEVID_CN}" "${DEVID_REQ}"
make_signed_bundle "${CASE_SYSTEM_DEST}" old-system "${DEVID_CN}" "${DEVID_REQ}"
make_signed_bundle "${CASE_USER_DEST}" old-user "${APPLE_DEV_CN}" "${APPLE_DEV_REQ}"
if run_case; then
  fail "disagreeing copies were resolved by resetting permissions"
else
  check "disagreeing copies are both left in place" \
    marker_is "${CASE_SYSTEM_DEST}" old-system
  check "the refusal says to remove the unused copy" \
    grep -Fq 'remove the' "${CASE_ERROR}"
fi

echo "==> an accepted certificate switch installs and resets exactly once"
make_case continuity-accept
make_signed_bundle "${CASE_REPO}/.build/DevType.app" new-source "${DEVID_CN}" "${DEVID_REQ}"
make_signed_bundle "${CASE_SYSTEM_DEST}" old-system "${APPLE_DEV_CN}" "${APPLE_DEV_REQ}"
CASE_ENV=(DEVTYPE_ALLOW_PERMISSION_RESET=1)
if run_case; then
  check "accepted switch installs the new build" marker_is "${CASE_SYSTEM_DEST}" new-source
  check "accepted switch resets once" test "$(tcc_reset_count)" = 1
  check "accepting a switch lets packaging choose the best certificate" \
    test "$(packaged_identity)" = '<unset>'
else
  fail "accepted certificate switch unexpectedly failed"
fi

echo "==> only the exact opt-in value permits a reset"
make_case continuity-optin-zero
make_signed_bundle "${CASE_REPO}/.build/DevType.app" new-source "${DEVID_CN}" "${DEVID_REQ}"
make_signed_bundle "${CASE_SYSTEM_DEST}" old-system "${APPLE_DEV_CN}" "${APPLE_DEV_REQ}"
CASE_ENV=(DEVTYPE_ALLOW_PERMISSION_RESET=0)
if run_case; then
  fail "DEVTYPE_ALLOW_PERMISSION_RESET=0 permitted a reset"
else
  check "DEVTYPE_ALLOW_PERMISSION_RESET=0 still refuses" marker_is "${CASE_SYSTEM_DEST}" old-system
fi

echo "==> continuity is what macOS checks, not matching requirement text"
make_case continuity-semantic
make_signed_bundle "${CASE_REPO}/.build/DevType.app" new-source "${DEVID_CN}" "${DEVID_REQ} /* reworded */"
printf '%s\n' "${DEVID_REQ}" > "${CASE_REPO}/.build/DevType.app/also-satisfies"
make_signed_bundle "${CASE_SYSTEM_DEST}" old-system "${DEVID_CN}" "${DEVID_REQ}"
if run_case; then
  check "a build that satisfies the old requirement keeps permissions" \
    test "$(tcc_reset_count)" = 0
else
  fail "a build satisfying the old requirement was refused"
fi

echo "==> an unusable installed certificate stops the update and says why"
make_case continuity-cert-missing
make_signed_bundle "${CASE_REPO}/.build/DevType.app" new-source "${APPLE_DEV_CN}" "${APPLE_DEV_REQ}"
make_signed_bundle "${CASE_SYSTEM_DEST}" old-system "${APPLE_DEV_CN}" "${APPLE_DEV_REQ}"
CASE_ENV=(STUB_PACKAGE_RC=1)
if run_case; then
  fail "installer continued after packaging failed"
else
  check "failed packaging leaves the installed app alone" marker_is "${CASE_SYSTEM_DEST}" old-system
  check "failed packaging explains the pinned certificate" \
    grep -Fq "${APPLE_DEV_CN}" "${CASE_ERROR}"
fi

echo "==> an ad-hoc copy has no certificate to keep, so packaging chooses"
make_case continuity-adhoc
make_signed_bundle "${CASE_REPO}/.build/DevType.app" new-source "${DEVID_CN}" "${DEVID_REQ}"
make_signed_bundle "${CASE_SYSTEM_DEST}" old-system '' 'cdhash H"0123456789abcdef"'
if run_case; then
  check "ad-hoc copy does not pin packaging" test "$(packaged_identity)" = '<unset>'
  check "ad-hoc grants are cleared once" test "$(tcc_reset_count)" = 1
else
  fail "upgrading an ad-hoc copy unexpectedly failed"
fi

echo
if [[ "${FAIL}" -ne 0 ]]; then
  echo "install-app tests: ${FAIL} failed, ${PASS} passed" >&2
  exit 1
fi
echo "install-app tests: ${PASS}/${PASS} passed"
