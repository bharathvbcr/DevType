#!/usr/bin/env bash
# Regression tests for the published GitHub release asset inventory gate.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERIFIER="${ROOT}/Scripts/verify-release-asset-list.sh"

PASS=0
FAIL=0

expect_fail() {
  local label="$1"
  local expected="$2"
  local assets="$3"
  if printf '%s' "${assets}" | "${VERIFIER}" "${expected}" >/dev/null 2>&1; then
    echo "FAIL: ${label} — verifier exited 0, expected nonzero" >&2
    FAIL=$((FAIL + 1))
  else
    PASS=$((PASS + 1))
  fi
}

expect_ok() {
  local label="$1"
  local expected="$2"
  local assets="$3"
  local out
  if ! out="$(printf '%s' "${assets}" | "${VERIFIER}" "${expected}" 2>&1)"; then
    echo "FAIL: ${label} — verifier exited nonzero: ${out}" >&2
    FAIL=$((FAIL + 1))
    return
  fi
  [[ "${out}" == "verified published asset inventory: ${expected}, ${expected}.sha256" ]] || {
    echo "FAIL: ${label} — unexpected output: ${out}" >&2
    FAIL=$((FAIL + 1))
    return
  }
  PASS=$((PASS + 1))
}

expect_fail "empty release rejected" "DevType-0.1.2.dmg" ""
expect_ok "DMG then checksum accepted" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\n'
expect_ok "checksum then DMG accepted" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg.sha256\nDevType-0.1.2.dmg\n'
expect_fail "single DMG without checksum rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\n'
expect_fail "single checksum without DMG rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg.sha256\n'
expect_fail "duplicate DMG rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg\n'
expect_fail "duplicate checksum rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg.sha256\nDevType-0.1.2.dmg.sha256\n'
expect_fail "wrong-version DMG with checksum rejected" "DevType-0.1.2.dmg" $'DevType-0.1.1.dmg\nDevType-0.1.2.dmg.sha256\n'
expect_fail "right DMG with wrong-version checksum rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.1.dmg.sha256\n'
expect_fail "stale DMG beside expected pair rejected" "DevType-0.1.2.dmg" $'DevType-0.1.1.dmg\nDevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\n'
expect_fail "unexpected side asset beside DMG rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nchecksums.txt\n'
expect_fail "unexpected side asset beside expected pair rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\nchecksums.txt\n'
expect_fail "blank asset name beside expected pair rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\n\n'
expect_fail "malformed expected name rejected" "DevType-0.1.2-rc1.dmg" $'DevType-0.1.2-rc1.dmg\nDevType-0.1.2-rc1.dmg.sha256\n'

# --with-benchmark inventory checks
if out="$(printf '%s' $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\nmacos-text-replacement-baseline.json\n' | "${VERIFIER}" "DevType-0.1.2.dmg" --with-benchmark 2>&1)" \
  && [[ "${out}" == "verified published asset inventory: DevType-0.1.2.dmg, DevType-0.1.2.dmg.sha256, macos-text-replacement-baseline.json" ]]; then
  PASS=$((PASS + 1))
else
  echo "FAIL: --with-benchmark valid 3-asset set rejected: ${out:-}" >&2
  FAIL=$((FAIL + 1))
fi

if printf '%s' $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\n' | "${VERIFIER}" "DevType-0.1.2.dmg" --with-benchmark >/dev/null 2>&1; then
  echo "FAIL: --with-benchmark accepted missing benchmark JSON" >&2
  FAIL=$((FAIL + 1))
else
  PASS=$((PASS + 1))
fi

echo "release-asset-list tests: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
