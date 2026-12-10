#!/usr/bin/env bash
# Hermetic self-test for Scripts/ci-swift-lint.sh, config files, and CI wiring.
# Executed by Scripts/ci-release-fixtures.sh without requiring network access
# or preinstalled SwiftLint/SwiftFormat binaries.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=Scripts/swift-lint-tools.env
source "${ROOT}/Scripts/swift-lint-tools.env"

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-ci-swift-lint.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

PASS=0
FAIL=0

pass() {
  echo "ok: $1"
  PASS=$((PASS + 1))
}

fail() {
  echo "FAIL: $1" >&2
  FAIL=$((FAIL + 1))
}

# 1. Verify required repository files and manifest pins exist
for required in \
  ".swiftlint.yml" \
  ".swiftformat" \
  "Scripts/swift-lint-tools.env" \
  "Scripts/install-swift-lint-tools.sh" \
  "Scripts/ci-swift-lint.sh" \
  ".github/actions/swift-lint-tools/action.yml" \
  "AGENTS.md"; do
  if [[ -s "${ROOT}/${required}" ]]; then
    pass "exists: ${required}"
  else
    fail "missing or empty: ${required}"
  fi
done

# 2. Verify pinned checksums are 64-char hex SHA-256 digests
for var in SWIFTLINT_MACOS_SHA256 SWIFTFORMAT_MACOS_SHA256 SWIFTLINT_LINUX_AMD64_SHA256 SWIFTFORMAT_LINUX_AMD64_SHA256; do
  val="${!var:-}"
  if [[ "${val}" =~ ^[0-9a-f]{64}$ ]]; then
    pass "valid sha256: ${var}"
  else
    fail "invalid sha256 for ${var}: '${val}'"
  fi
done

# 3. Verify CI workflow wiring and guardrails
CI_YML="${ROOT}/.github/workflows/ci.yml"
if grep -q './.github/actions/swift-lint-tools' "${CI_YML}" && grep -q './Scripts/ci-swift-lint.sh' "${CI_YML}"; then
  pass "ci.yml wires swift-lint-tools action and ci-swift-lint.sh"
else
  fail "ci.yml missing swift-lint-tools action or ci-swift-lint.sh"
fi

if grep -q './Scripts/ci-hygiene.sh' "${CI_YML}"; then
  pass "ci.yml preserves ci-hygiene.sh"
else
  fail "ci.yml dropped ci-hygiene.sh"
fi

if grep -q 'contents: read' "${CI_YML}"; then
  pass "ci.yml preserves permissions: contents: read"
else
  fail "ci.yml missing permissions: contents: read"
fi

# 4. Build stub binaries to test ci-swift-lint.sh hermetically
STUB_DIR="${TMP_ROOT}/bin"
FIXTURE_DIR="${TMP_ROOT}/fixtures"
LOG_DIR="${TMP_ROOT}/logs"
mkdir -p "${STUB_DIR}" "${FIXTURE_DIR}" "${LOG_DIR}"

cat <<EOF > "${FIXTURE_DIR}/Clean.swift"
import Foundation

let cleanValue = 42
EOF

cat <<EOF > "${FIXTURE_DIR}/ViolationLint.swift"
import Foundation

let badTry = try! JSONSerialization.data(withJSONObject: [])
EOF

cat <<EOF > "${FIXTURE_DIR}/ViolationFormat.swift"
import Foundation

let badFormat=1
EOF

# Create configurable stub swiftlint
cat <<'EOF' > "${STUB_DIR}/swiftlint"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "version" ]]; then
  echo "${STUB_SWIFTLINT_VERSION}"
  exit 0
fi
printf '%s\n' "$*" > "${STUB_LOG_DIR}/swiftlint.args"
for arg in "$@"; do
  if [[ -f "${arg}" ]] && grep -qE 'try!|as!' "${arg}"; then
    echo "${arg}:3:14: error: Force Try Violation: Force tries should be avoided (force_try)"
    exit 2
  fi
done
exit 0
EOF
chmod +x "${STUB_DIR}/swiftlint"

# Create configurable stub swiftformat
cat <<'EOF' > "${STUB_DIR}/swiftformat"
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then
  echo "${STUB_SWIFTFORMAT_VERSION}"
  exit 0
fi
printf '%s\n' "$*" > "${STUB_LOG_DIR}/swiftformat.args"
is_lint=0
for arg in "$@"; do
  if [[ "${arg}" == "--lint" ]]; then
    is_lint=1
  fi
done
if [[ "${is_lint}" == "1" ]]; then
  for arg in "$@"; do
    if [[ -f "${arg}" ]] && grep -q 'badFormat=1' "${arg}"; then
      echo "${arg}:3:1: error: (spaceAroundOperators) Add space around operator."
      exit 1
    fi
  done
fi
exit 0
EOF
chmod +x "${STUB_DIR}/swiftformat"

# 4a. Missing tool fails loudly
if PATH="/usr/bin:/bin" HOME="${TMP_ROOT}/empty-home" \
  SWIFTLINT_BIN="" SWIFTFORMAT_BIN="" \
  "${ROOT}/Scripts/ci-swift-lint.sh" --no-baseline "${FIXTURE_DIR}/Clean.swift" \
  >"${TMP_ROOT}/out" 2>"${TMP_ROOT}/err"; then
  fail "missing tools should fail loudly"
else
  pass "missing tools fail non-zero"
fi

# 4b. SwiftLint version mismatch fails loudly
if STUB_SWIFTLINT_VERSION="0.0.1" STUB_SWIFTFORMAT_VERSION="${SWIFTFORMAT_VERSION}" \
  STUB_LOG_DIR="${LOG_DIR}" \
  SWIFTLINT_BIN="${STUB_DIR}/swiftlint" SWIFTFORMAT_BIN="${STUB_DIR}/swiftformat" \
  "${ROOT}/Scripts/ci-swift-lint.sh" --no-baseline "${FIXTURE_DIR}/Clean.swift" \
  >"${TMP_ROOT}/out" 2>"${TMP_ROOT}/err"; then
  fail "SwiftLint version mismatch should fail"
else
  if grep -qi "SwiftLint version mismatch" "${TMP_ROOT}/err"; then
    pass "SwiftLint version mismatch fails loudly"
  else
    fail "SwiftLint version mismatch did not report clear error"
  fi
fi

# 4c. SwiftFormat version mismatch fails loudly
if STUB_SWIFTLINT_VERSION="${SWIFTLINT_VERSION}" STUB_SWIFTFORMAT_VERSION="0.0.1" \
  STUB_LOG_DIR="${LOG_DIR}" \
  SWIFTLINT_BIN="${STUB_DIR}/swiftlint" SWIFTFORMAT_BIN="${STUB_DIR}/swiftformat" \
  "${ROOT}/Scripts/ci-swift-lint.sh" --no-baseline "${FIXTURE_DIR}/Clean.swift" \
  >"${TMP_ROOT}/out" 2>"${TMP_ROOT}/err"; then
  fail "SwiftFormat version mismatch should fail"
else
  if grep -qi "SwiftFormat version mismatch" "${TMP_ROOT}/err"; then
    pass "SwiftFormat version mismatch fails loudly"
  else
    fail "SwiftFormat version mismatch did not report clear error"
  fi
fi

# 4d. Clean synthetic Swift file passes and forwards --strict and --lint
if STUB_SWIFTLINT_VERSION="${SWIFTLINT_VERSION}" STUB_SWIFTFORMAT_VERSION="${SWIFTFORMAT_VERSION}" \
  STUB_LOG_DIR="${LOG_DIR}" \
  SWIFTLINT_BIN="${STUB_DIR}/swiftlint" SWIFTFORMAT_BIN="${STUB_DIR}/swiftformat" \
  "${ROOT}/Scripts/ci-swift-lint.sh" --no-baseline "${FIXTURE_DIR}/Clean.swift" \
  >"${TMP_ROOT}/out" 2>"${TMP_ROOT}/err"; then
  if grep -q -- '--strict' "${LOG_DIR}/swiftlint.args" && grep -q -- '--lint' "${LOG_DIR}/swiftformat.args"; then
    pass "clean file passes with --strict and --lint"
  else
    fail "missing --strict or --lint flag in tool invocation"
  fi
else
  fail "clean synthetic file should pass"
fi

# 4e. Synthetic SwiftLint violation exits non-zero
if STUB_SWIFTLINT_VERSION="${SWIFTLINT_VERSION}" STUB_SWIFTFORMAT_VERSION="${SWIFTFORMAT_VERSION}" \
  STUB_LOG_DIR="${LOG_DIR}" \
  SWIFTLINT_BIN="${STUB_DIR}/swiftlint" SWIFTFORMAT_BIN="${STUB_DIR}/swiftformat" \
  "${ROOT}/Scripts/ci-swift-lint.sh" --no-baseline "${FIXTURE_DIR}/ViolationLint.swift" \
  >"${TMP_ROOT}/out" 2>"${TMP_ROOT}/err"; then
  fail "synthetic SwiftLint violation should exit non-zero"
else
  pass "synthetic SwiftLint violation exits non-zero"
fi

# 4f. Synthetic SwiftFormat violation exits non-zero
if STUB_SWIFTLINT_VERSION="${SWIFTLINT_VERSION}" STUB_SWIFTFORMAT_VERSION="${SWIFTFORMAT_VERSION}" \
  STUB_LOG_DIR="${LOG_DIR}" \
  SWIFTLINT_BIN="${STUB_DIR}/swiftlint" SWIFTFORMAT_BIN="${STUB_DIR}/swiftformat" \
  "${ROOT}/Scripts/ci-swift-lint.sh" --no-baseline "${FIXTURE_DIR}/ViolationFormat.swift" \
  >"${TMP_ROOT}/out" 2>"${TMP_ROOT}/err"; then
  fail "synthetic SwiftFormat violation should exit non-zero"
else
  pass "synthetic SwiftFormat violation exits non-zero"
fi

# 4g. --fix mode runs swiftformat without --lint and swiftlint with --fix
if STUB_SWIFTLINT_VERSION="${SWIFTLINT_VERSION}" STUB_SWIFTFORMAT_VERSION="${SWIFTFORMAT_VERSION}" \
  STUB_LOG_DIR="${LOG_DIR}" \
  SWIFTLINT_BIN="${STUB_DIR}/swiftlint" SWIFTFORMAT_BIN="${STUB_DIR}/swiftformat" \
  "${ROOT}/Scripts/ci-swift-lint.sh" --fix --no-baseline "${FIXTURE_DIR}/Clean.swift" \
  >"${TMP_ROOT}/out" 2>"${TMP_ROOT}/err"; then
  if grep -q -- '--fix' "${LOG_DIR}/swiftlint.args" && ! grep -q -- '--lint' "${LOG_DIR}/swiftformat.args"; then
    pass "--fix mode runs swiftformat and swiftlint --fix"
  else
    fail "--fix mode passed unexpected flags"
  fi
else
  fail "--fix mode should succeed on clean file"
fi

echo "ci-swift-lint tests: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
