#!/usr/bin/env bash
# Regression tests for notarization authentication and signing preflight in Scripts/release.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/devtype-release-notary.XXXXXX")"
trap 'rm -rf "${FIXTURE}"' EXIT

# Create an isolated repo fixture so stubbed package-app.sh cannot touch the real worktree.
REPO="${FIXTURE}/repo"
mkdir -p "${REPO}/Scripts" "${FIXTURE}/bin"
cp "${ROOT}/Scripts/release.sh" "${REPO}/Scripts/release.sh"
cp "${ROOT}/Scripts/release-signing-preflight.sh" "${REPO}/Scripts/release-signing-preflight.sh"
chmod +x "${REPO}/Scripts/release.sh" "${REPO}/Scripts/release-signing-preflight.sh"

# Stub package-app.sh: exit with a sentinel code (42) once preflight and notary auth pass.
cat > "${REPO}/Scripts/package-app.sh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
echo "PACKAGE_REACHED identity=${DEVTYPE_SIGN_IDENTITY:-} hardened=${DEVTYPE_HARDENED_RUNTIME:-}"
exit 42
STUB
chmod +x "${REPO}/Scripts/package-app.sh"

# Stub signing-identity resolver.
RESOLVER="${FIXTURE}/resolver"
cat > "${RESOLVER}" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s' "${STUB_IDENTITY:-developer-id	Developer ID Application: Example (TEAM123456)}"
STUB
chmod +x "${RESOLVER}"

# Stub xcrun to log notarytool invocations and return configurable exit code.
XCRUN_LOG="${FIXTURE}/xcrun.log"
cat > "${FIXTURE}/bin/xcrun" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${STUB_XCRUN_LOG}"
exit "${STUB_XCRUN_RC:-0}"
STUB
chmod +x "${FIXTURE}/bin/xcrun"

PASS=0
FAIL=0

reset_log() {
  : > "${XCRUN_LOG}"
}

expect_error() {
  local label="$1" expected="$2"
  shift 2
  local output rc=0
  reset_log
  output="$(env PATH="${FIXTURE}/bin:${PATH}" \
    STUB_XCRUN_LOG="${XCRUN_LOG}" \
    DEVTYPE_SIGNING_RESOLVER="${RESOLVER}" \
    "$@" "${REPO}/Scripts/release.sh" 2>&1)" || rc=$?
  if [[ "${rc}" -ne 0 && "${rc}" -ne 42 ]] && grep -Fq "${expected}" <<<"${output}"; then
    echo "ok: ${label}"
    PASS=$((PASS + 1))
  else
    echo "FAIL: ${label} — rc=${rc}" >&2
    printf '%s\n' "${output}" >&2
    FAIL=$((FAIL + 1))
  fi
}

expect_preflight_pass() {
  local label="$1" expected_xcrun="$2"
  shift 2
  local output rc=0
  reset_log
  output="$(env PATH="${FIXTURE}/bin:${PATH}" \
    STUB_XCRUN_LOG="${XCRUN_LOG}" \
    DEVTYPE_SIGNING_RESOLVER="${RESOLVER}" \
    "$@" "${REPO}/Scripts/release.sh" 2>&1)" || rc=$?
  if [[ "${rc}" -eq 42 ]] \
     && grep -Fq "PACKAGE_REACHED identity=Developer ID Application: Example (TEAM123456) hardened=1" <<<"${output}" \
     && grep -Fqx "${expected_xcrun}" "${XCRUN_LOG}"; then
    echo "ok: ${label}"
    PASS=$((PASS + 1))
  else
    echo "FAIL: ${label} — rc=${rc}" >&2
    echo "output:" >&2
    printf '%s\n' "${output}" >&2
    echo "xcrun log:" >&2
    cat "${XCRUN_LOG}" >&2
    FAIL=$((FAIL + 1))
  fi
}

API_KEY="${FIXTURE}/AuthKey_TEST.p8"
printf '%s\n' '-----BEGIN PRIVATE KEY-----' > "${API_KEY}"
EMPTY_KEY="${FIXTURE}/empty.p8"
: > "${EMPTY_KEY}"

# 1. Partial App Store Connect API key env vars fail closed.
expect_error \
  "partial API key config (missing key ID and issuer) fails closed" \
  "App Store Connect API key auth requires all of DEVTYPE_NOTARY_KEY_PATH, DEVTYPE_NOTARY_KEY_ID, and DEVTYPE_NOTARY_ISSUER_ID" \
  DEVTYPE_NOTARY_KEY_PATH="${API_KEY}"

expect_error \
  "partial API key config (missing issuer) fails closed" \
  "App Store Connect API key auth requires all of DEVTYPE_NOTARY_KEY_PATH, DEVTYPE_NOTARY_KEY_ID, and DEVTYPE_NOTARY_ISSUER_ID" \
  DEVTYPE_NOTARY_KEY_PATH="${API_KEY}" \
  DEVTYPE_NOTARY_KEY_ID="KEY1234567"

# 2. Missing or empty API key file fails closed.
expect_error \
  "missing API key file fails closed" \
  "DEVTYPE_NOTARY_KEY_PATH is missing, unreadable, or empty" \
  DEVTYPE_NOTARY_KEY_PATH="${FIXTURE}/missing.p8" \
  DEVTYPE_NOTARY_KEY_ID="KEY1234567" \
  DEVTYPE_NOTARY_ISSUER_ID="00000000-0000-0000-0000-000000000000"

expect_error \
  "empty API key file fails closed" \
  "DEVTYPE_NOTARY_KEY_PATH is missing, unreadable, or empty" \
  DEVTYPE_NOTARY_KEY_PATH="${EMPTY_KEY}" \
  DEVTYPE_NOTARY_KEY_ID="KEY1234567" \
  DEVTYPE_NOTARY_ISSUER_ID="00000000-0000-0000-0000-000000000000"

# 3. Missing Developer ID identity fails closed before notarytool.
expect_error \
  "missing Developer ID identity fails closed" \
  "notarized distribution requires Developer ID Application signing" \
  STUB_IDENTITY=$'ad-hoc\t-'

# 4. Default local keychain profile auth works (DevTypeNotary).
expect_preflight_pass \
  "default DevTypeNotary keychain profile passes preflight" \
  "notarytool history --keychain-profile DevTypeNotary" \
  STUB_XCRUN_RC=0

# 5. Keychain profile with custom ephemeral keychain passes --keychain.
expect_preflight_pass \
  "custom DEVTYPE_NOTARY_KEYCHAIN is forwarded to notarytool" \
  "notarytool history --keychain-profile CustomProfile --keychain /tmp/ephemeral.keychain-db" \
  DEVTYPE_NOTARY_PROFILE="CustomProfile" \
  DEVTYPE_NOTARY_KEYCHAIN="/tmp/ephemeral.keychain-db" \
  STUB_XCRUN_RC=0

# 6. Explicit App Store Connect API key auth passes --key/--key-id/--issuer.
expect_preflight_pass \
  "explicit App Store Connect API key flags are forwarded to notarytool" \
  "notarytool history --key ${API_KEY} --key-id KEY1234567 --issuer 00000000-0000-0000-0000-000000000000" \
  DEVTYPE_NOTARY_KEY_PATH="${API_KEY}" \
  DEVTYPE_NOTARY_KEY_ID="KEY1234567" \
  DEVTYPE_NOTARY_ISSUER_ID="00000000-0000-0000-0000-000000000000" \
  STUB_XCRUN_RC=0

# 7. Failing API key history check fails closed with clear error.
expect_error \
  "failing API key auth fails closed" \
  "notarytool App Store Connect API key authentication failed" \
  DEVTYPE_NOTARY_KEY_PATH="${API_KEY}" \
  DEVTYPE_NOTARY_KEY_ID="KEY1234567" \
  DEVTYPE_NOTARY_ISSUER_ID="00000000-0000-0000-0000-000000000000" \
  STUB_XCRUN_RC=1

# 8. Failing keychain profile history check fails closed with clear error.
expect_error \
  "missing keychain profile fails closed" \
  "notarytool profile 'DevTypeNotary' not found" \
  STUB_XCRUN_RC=1

# 9. Local dry-run skips notarization auth and proceeds to packaging.
reset_log
dry_rc=0
dry_out="$(env PATH="${FIXTURE}/bin:${PATH}" \
  STUB_XCRUN_LOG="${XCRUN_LOG}" \
  DEVTYPE_SIGNING_RESOLVER="${RESOLVER}" \
  DEVTYPE_SKIP_NOTARIZE=1 \
  STUB_IDENTITY=$'ad-hoc\t-' \
  "${REPO}/Scripts/release.sh" 2>&1)" || dry_rc=$?
if [[ "${dry_rc}" -eq 42 && ! -s "${XCRUN_LOG}" ]]; then
  echo "ok: local dry-run skips notarization preflight"
  PASS=$((PASS + 1))
else
  echo "FAIL: local dry-run — rc=${dry_rc}" >&2
  printf '%s\n' "${dry_out}" >&2
  FAIL=$((FAIL + 1))
fi

echo "release notarization tests: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
