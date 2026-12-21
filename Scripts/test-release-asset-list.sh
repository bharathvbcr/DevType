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
  [[ "${out}" == "verified published asset inventory: ${expected}, ${expected}.sha256, devtype-claims.json, devtype-claims.json.sha256, devtype-capabilities.json, devtype-capabilities.json.sha256, benchmark-report.json, benchmark-report.json.sha256" ]] || {
    echo "FAIL: ${label} — unexpected output: ${out}" >&2
    FAIL=$((FAIL + 1))
    return
  }
  PASS=$((PASS + 1))
}

BASE_CONTRACTS=$'devtype-claims.json\ndevtype-claims.json.sha256\ndevtype-capabilities.json\ndevtype-capabilities.json.sha256\nbenchmark-report.json\nbenchmark-report.json.sha256\n'
BASE_SET=$'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\n'"${BASE_CONTRACTS}"

expect_fail "empty release rejected" "DevType-0.1.2.dmg" ""
expect_ok "DMG, checksum, contracts, and benchmark report accepted" "DevType-0.1.2.dmg" "${BASE_SET}"
expect_ok "reordered contracts, benchmark report, checksum, and DMG accepted" "DevType-0.1.2.dmg" $'benchmark-report.json.sha256\ndevtype-capabilities.json.sha256\ndevtype-claims.json\nDevType-0.1.2.dmg.sha256\nbenchmark-report.json\ndevtype-capabilities.json\ndevtype-claims.json.sha256\nDevType-0.1.2.dmg\n'
expect_fail "DMG and checksum without contracts rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\n'
expect_fail "missing benchmark report rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\ndevtype-claims.json\ndevtype-claims.json.sha256\ndevtype-capabilities.json\ndevtype-capabilities.json.sha256\n'
expect_fail "missing benchmark report sha256 rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\ndevtype-claims.json\ndevtype-claims.json.sha256\ndevtype-capabilities.json\ndevtype-capabilities.json.sha256\nbenchmark-report.json\n'
expect_fail "missing capabilities contract rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\ndevtype-claims.json\ndevtype-claims.json.sha256\nbenchmark-report.json\nbenchmark-report.json.sha256\n'
expect_fail "missing claims checksum rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\ndevtype-claims.json\ndevtype-capabilities.json\ndevtype-capabilities.json.sha256\nbenchmark-report.json\nbenchmark-report.json.sha256\n'
expect_fail "single DMG without checksum rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\n'
expect_fail "single checksum without DMG rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg.sha256\n'
expect_fail "duplicate DMG rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg\n'"${BASE_CONTRACTS}"
expect_fail "duplicate checksum rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg.sha256\nDevType-0.1.2.dmg.sha256\n'"${BASE_CONTRACTS}"
expect_fail "duplicate claims rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\ndevtype-claims.json\n'"${BASE_CONTRACTS}"
expect_fail "wrong-version DMG with checksum and contracts rejected" "DevType-0.1.2.dmg" $'DevType-0.1.1.dmg\nDevType-0.1.2.dmg.sha256\n'"${BASE_CONTRACTS}"
expect_fail "right DMG with wrong-version checksum and contracts rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nDevType-0.1.1.dmg.sha256\n'"${BASE_CONTRACTS}"
expect_fail "stale DMG beside expected set rejected" "DevType-0.1.2.dmg" $'DevType-0.1.1.dmg\n'"${BASE_SET}"
expect_fail "unexpected side asset beside DMG and contracts rejected" "DevType-0.1.2.dmg" $'DevType-0.1.2.dmg\nchecksums.txt\n'"${BASE_CONTRACTS}"
expect_fail "unexpected side asset beside expected set rejected" "DevType-0.1.2.dmg" "${BASE_SET}"$'checksums.txt\n'
expect_fail "blank asset name beside expected set rejected" "DevType-0.1.2.dmg" "${BASE_SET}"$'\n'
expect_fail "malformed expected name rejected" "DevType-0.1.2-rc1.dmg" $'DevType-0.1.2-rc1.dmg\nDevType-0.1.2-rc1.dmg.sha256\n'"${BASE_CONTRACTS}"

# --with-benchmark-report backward-compatible flag still accepts the mandatory set and rejects omission
if out="$(printf '%s' "${BASE_SET}" | "${VERIFIER}" "DevType-0.1.2.dmg" --with-benchmark-report 2>&1)" \
  && [[ "${out}" == "verified published asset inventory: DevType-0.1.2.dmg, DevType-0.1.2.dmg.sha256, devtype-claims.json, devtype-claims.json.sha256, devtype-capabilities.json, devtype-capabilities.json.sha256, benchmark-report.json, benchmark-report.json.sha256" ]]; then
  PASS=$((PASS + 1))
else
  echo "FAIL: --with-benchmark-report valid set rejected: ${out:-}" >&2
  FAIL=$((FAIL + 1))
fi

# --with-benchmark inventory checks
if out="$(printf '%s' "${BASE_SET}"$'macos-text-replacement-baseline.json\n' | "${VERIFIER}" "DevType-0.1.2.dmg" --with-benchmark 2>&1)" \
  && [[ "${out}" == "verified published asset inventory: DevType-0.1.2.dmg, DevType-0.1.2.dmg.sha256, devtype-claims.json, devtype-claims.json.sha256, devtype-capabilities.json, devtype-capabilities.json.sha256, benchmark-report.json, benchmark-report.json.sha256, macos-text-replacement-baseline.json" ]]; then
  PASS=$((PASS + 1))
else
  echo "FAIL: --with-benchmark valid set rejected: ${out:-}" >&2
  FAIL=$((FAIL + 1))
fi

expect_fail_with_benchmark() {
  local label="$1"
  local assets="$2"
  if printf '%s' "${assets}" | "${VERIFIER}" "DevType-0.1.2.dmg" --with-benchmark >/dev/null 2>&1; then
    echo "FAIL: ${label} — verifier exited 0, expected nonzero" >&2
    FAIL=$((FAIL + 1))
  else
    PASS=$((PASS + 1))
  fi
}

expect_fail_with_benchmark "--with-benchmark missing benchmark JSON" "${BASE_SET}"
expect_fail_with_benchmark "--with-benchmark missing claims" $'DevType-0.1.2.dmg\nDevType-0.1.2.dmg.sha256\nmacos-text-replacement-baseline.json\n'
expect_fail_with_benchmark "--with-benchmark duplicate benchmark JSON" "${BASE_SET}"$'macos-text-replacement-baseline.json\nmacos-text-replacement-baseline.json\n'
expect_fail_with_benchmark "--with-benchmark side asset beside the full set" "${BASE_SET}"$'macos-text-replacement-baseline.json\nchecksums.txt\n'

# --with-ai-eval-scorecard inventory checks
if out="$(printf '%s' "${BASE_SET}"$'ai-eval-scorecard.json\n' | "${VERIFIER}" "DevType-0.1.2.dmg" --with-ai-eval-scorecard 2>&1)" \
  && [[ "${out}" == "verified published asset inventory: DevType-0.1.2.dmg, DevType-0.1.2.dmg.sha256, devtype-claims.json, devtype-claims.json.sha256, devtype-capabilities.json, devtype-capabilities.json.sha256, benchmark-report.json, benchmark-report.json.sha256, ai-eval-scorecard.json" ]]; then
  PASS=$((PASS + 1))
else
  echo "FAIL: --with-ai-eval-scorecard valid set rejected: ${out:-}" >&2
  FAIL=$((FAIL + 1))
fi

if out="$(printf '%s' "${BASE_SET}"$'macos-text-replacement-baseline.json\nai-eval-scorecard.json\n' | "${VERIFIER}" "DevType-0.1.2.dmg" --with-benchmark --with-ai-eval-scorecard 2>&1)" \
  && [[ "${out}" == "verified published asset inventory: DevType-0.1.2.dmg, DevType-0.1.2.dmg.sha256, devtype-claims.json, devtype-claims.json.sha256, devtype-capabilities.json, devtype-capabilities.json.sha256, benchmark-report.json, benchmark-report.json.sha256, macos-text-replacement-baseline.json, ai-eval-scorecard.json" ]]; then
  PASS=$((PASS + 1))
else
  echo "FAIL: --with-benchmark --with-ai-eval-scorecard valid set rejected: ${out:-}" >&2
  FAIL=$((FAIL + 1))
fi

if printf '%s' "${BASE_SET}" | "${VERIFIER}" "DevType-0.1.2.dmg" --with-ai-eval-scorecard >/dev/null 2>&1; then
  echo "FAIL: --with-ai-eval-scorecard missing scorecard JSON accepted" >&2
  FAIL=$((FAIL + 1))
else
  PASS=$((PASS + 1))
fi

# --with-resource-soak inventory checks
if out="$(printf '%s' "${BASE_SET}"$'resource-soak-report.json\n' | "${VERIFIER}" "DevType-0.1.2.dmg" --with-resource-soak 2>&1)" \
  && [[ "${out}" == "verified published asset inventory: DevType-0.1.2.dmg, DevType-0.1.2.dmg.sha256, devtype-claims.json, devtype-claims.json.sha256, devtype-capabilities.json, devtype-capabilities.json.sha256, benchmark-report.json, benchmark-report.json.sha256, resource-soak-report.json" ]]; then
  PASS=$((PASS + 1))
else
  echo "FAIL: --with-resource-soak valid set rejected: ${out:-}" >&2
  FAIL=$((FAIL + 1))
fi

if out="$(printf '%s' "${BASE_SET}"$'macos-text-replacement-baseline.json\nresource-soak-report.json\n' | "${VERIFIER}" "DevType-0.1.2.dmg" --with-benchmark --with-resource-soak 2>&1)" \
  && [[ "${out}" == "verified published asset inventory: DevType-0.1.2.dmg, DevType-0.1.2.dmg.sha256, devtype-claims.json, devtype-claims.json.sha256, devtype-capabilities.json, devtype-capabilities.json.sha256, benchmark-report.json, benchmark-report.json.sha256, macos-text-replacement-baseline.json, resource-soak-report.json" ]]; then
  PASS=$((PASS + 1))
else
  echo "FAIL: --with-benchmark --with-resource-soak valid set rejected: ${out:-}" >&2
  FAIL=$((FAIL + 1))
fi

if out="$(printf '%s' "${BASE_SET}"$'macos-text-replacement-baseline.json\nresource-soak-report.json\nai-eval-scorecard.json\n' | "${VERIFIER}" "DevType-0.1.2.dmg" --with-benchmark --with-resource-soak --with-ai-eval-scorecard 2>&1)" \
  && [[ "${out}" == "verified published asset inventory: DevType-0.1.2.dmg, DevType-0.1.2.dmg.sha256, devtype-claims.json, devtype-claims.json.sha256, devtype-capabilities.json, devtype-capabilities.json.sha256, benchmark-report.json, benchmark-report.json.sha256, macos-text-replacement-baseline.json, resource-soak-report.json, ai-eval-scorecard.json" ]]; then
  PASS=$((PASS + 1))
else
  echo "FAIL: --with-benchmark --with-resource-soak --with-ai-eval-scorecard valid set rejected: ${out:-}" >&2
  FAIL=$((FAIL + 1))
fi
echo "release-asset-list tests: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
