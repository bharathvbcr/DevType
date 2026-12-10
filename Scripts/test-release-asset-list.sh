#!/usr/bin/env bash
# Regression tests for the published GitHub release asset inventory gate.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERIFIER="${ROOT}/Scripts/verify-release-asset-list.sh"

PASS=0
FAIL=0

expect_fail() {
  local label="$1"
  local expected_dmg="$2"
  local expected_checksum="$3"
  local assets="$4"
  if printf '%s' "${assets}" | "${VERIFIER}" "${expected_dmg}" "${expected_checksum}" >/dev/null 2>&1; then
    echo "FAIL: ${label} — verifier exited 0, expected nonzero" >&2
    FAIL=$((FAIL + 1))
  else
    PASS=$((PASS + 1))
  fi
}

expect_ok() {
  local label="$1"
  local expected_dmg="$2"
  local expected_checksum="$3"
  local assets="$4"
  local out
  if ! out="$(printf '%s' "${assets}" | "${VERIFIER}" "${expected_dmg}" "${expected_checksum}" 2>&1)"; then
    echo "FAIL: ${label} — verifier exited nonzero: ${out}" >&2
    FAIL=$((FAIL + 1))
    return
  fi
  [[ "${out}" == "verified published asset inventory: ${expected_dmg}, ${expected_checksum}" ]] || {
    echo "FAIL: ${label} — unexpected output: ${out}" >&2
    FAIL=$((FAIL + 1))
    return
  }
  PASS=$((PASS + 1))
}

expect_fail "empty release rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" ""
expect_ok "DMG then checksum accepted" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\n'
expect_ok "checksum then DMG accepted" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.2.dmg.sha256\nDevType-0.1.2.dmg\n'
expect_fail "missing checksum rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.2.dmg\n'
expect_fail "missing DMG rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.2.dmg.sha256\n'
expect_fail "wrong-version DMG rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.1.dmg\nDevType-0.1.2.dmg.sha256\n'
expect_fail "wrong-version checksum rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.2.dmg\nDevType-0.1.1.dmg.sha256\n'
expect_fail "duplicate DMG rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg\n'
expect_fail "duplicate checksum rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.2.dmg.sha256\nDevType-0.1.2.dmg.sha256\n'
expect_fail "stale DMG beside expected rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.1.dmg\nDevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\n'
expect_fail "unexpected checksums.txt replacing .sha256 rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.2.dmg\nchecksums.txt\n'
expect_fail "unexpected side asset checksums.txt rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\nchecksums.txt\n'
expect_fail "blank asset name rejected" "DevType-0.1.2.dmg" "DevType-0.1.2.dmg.sha256" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\n\n'
expect_fail "malformed expected DMG name rejected" "DevType-0.1.2-rc1.dmg" "DevType-0.1.2-rc1.dmg.sha256" $'DevType-0.1.2-rc1.dmg\nDevType-0.1.2-rc1.dmg.sha256\n'
expect_fail "mismatched expected checksum argument rejected" "DevType-0.1.2.dmg" "DevType-0.1.1.dmg.sha256" $'DevType-0.1.2.dmg\nDevType-0.1.1.dmg.sha256\n'

echo "release-asset-list tests: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
