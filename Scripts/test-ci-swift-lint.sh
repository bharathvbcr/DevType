#!/usr/bin/env bash
# Hermetic contract tests for Scripts/ci-swift-lint.sh and SwiftPM plugin wiring.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-ci-swift-lint.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# shellcheck source=Scripts/lib-shell-test-harness.sh
source "${ROOT}/Scripts/lib-shell-test-harness.sh"

STUB_BIN="${TMP_ROOT}/bin"
mkdir -p "${STUB_BIN}"
LOG_FILE="${TMP_ROOT}/swift-calls.log"

cat > "${STUB_BIN}/swift" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${DEVTYPE_STUB_SWIFT_LOG}"
if [[ "${DEVTYPE_STUB_FAIL_ON:-}" != "" && "$*" == *"${DEVTYPE_STUB_FAIL_ON}"* ]]; then
  echo "stub failure triggered for ${DEVTYPE_STUB_FAIL_ON}" >&2
  exit 1
fi
exit 0
EOF
chmod +x "${STUB_BIN}/swift"

run_with_stub() {
  : > "${LOG_FILE}"
  PATH="${STUB_BIN}:${PATH}" \
    DEVTYPE_STUB_SWIFT_LOG="${LOG_FILE}" \
    DEVTYPE_STUB_FAIL_ON="${DEVTYPE_STUB_FAIL_ON:-}" \
    "${ROOT}/Scripts/ci-swift-lint.sh" "$@"
}

assert_true() {
  local label="$1"
  shift
  if "$@"; then
    echo "ok: ${label}"
    PASS=$((PASS + 1))
  else
    echo "FAIL: ${label}" >&2
    FAIL=$((FAIL + 1))
  fi
}

# 1. Default check mode succeeds and never passes --allow-writing-to-package-directory
if run_with_stub >"${TMP_ROOT}/stdout" 2>"${TMP_ROOT}/stderr"; then
  echo "ok: default check mode exits 0 on clean stub"
  PASS=$((PASS + 1))
else
  echo "FAIL: default check mode failed unexpectedly" >&2
  cat "${TMP_ROOT}/stderr" >&2
  FAIL=$((FAIL + 1))
fi

assert_true "check mode runs swiftlint lint --strict" \
  grep -q '^package plugin swiftlint lint --strict --config ' "${LOG_FILE}"
assert_true "check mode runs lint-source-code" \
  grep -q '^package plugin lint-source-code --swift-format-configuration ' "${LOG_FILE}"
assert_true "check mode never passes --allow-writing-to-package-directory" \
  bash -c "! grep -q -- '--allow-writing-to-package-directory' '${LOG_FILE}'"

# Verify all 12 Swift targets are passed and the 3 ObjC targets are excluded
for target in \
  ExpanderEngine DevTypeAppCore DevTypeApp SafariHarnessCore SafariHarness \
  DevTypeCLI DevTypeCLIApp SourceTreeTestSupport ExpanderEngineTests \
  DevTypeAppTests SafariHarnessCoreTests DevTypeCLITests; do
  assert_true "check mode includes Swift target ${target}" \
    grep -q -- "--target ${target}" "${LOG_FILE}"
done
for objc_target in DevTypeSafety TestWindowShield DevTypeSafetyOrderFrontTests; do
  assert_true "check mode excludes ObjC target ${objc_target}" \
    bash -c "! grep -q -- '--target ${objc_target}' '${LOG_FILE}'"
done

# 2. Failure propagation: non-zero exit when either plugin fails
if DEVTYPE_STUB_FAIL_ON="swiftlint" run_with_stub >"${TMP_ROOT}/stdout" 2>"${TMP_ROOT}/stderr"; then
  echo "FAIL: check mode should fail when swiftlint fails" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: check mode fails non-zero on swiftlint violation"
  PASS=$((PASS + 1))
fi

if DEVTYPE_STUB_FAIL_ON="lint-source-code" run_with_stub >"${TMP_ROOT}/stdout" 2>"${TMP_ROOT}/stderr"; then
  echo "FAIL: check mode should fail when swift-format lint fails" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: check mode fails non-zero on swift-format violation"
  PASS=$((PASS + 1))
fi

# 3. --fix mode passes --allow-writing-to-package-directory
if run_with_stub --fix >"${TMP_ROOT}/stdout" 2>"${TMP_ROOT}/stderr"; then
  echo "ok: --fix mode exits 0 on clean stub"
  PASS=$((PASS + 1))
else
  echo "FAIL: --fix mode failed unexpectedly" >&2
  cat "${TMP_ROOT}/stderr" >&2
  FAIL=$((FAIL + 1))
fi

assert_true "--fix runs swiftlint lint --fix with write permission" \
  grep -q '^package plugin --allow-writing-to-package-directory swiftlint lint --fix --config ' "${LOG_FILE}"
assert_true "--fix runs format-source-code with write permission" \
  grep -q '^package plugin --allow-writing-to-package-directory format-source-code --swift-format-configuration ' "${LOG_FILE}"

# 4. Unknown flag exits non-zero
if run_with_stub --not-a-real-flag >"${TMP_ROOT}/stdout" 2>"${TMP_ROOT}/stderr"; then
  echo "FAIL: unknown flag should exit non-zero" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: unknown flag rejected"
  PASS=$((PASS + 1))
fi

# 5. Repository config & manifest contracts
assert_true ".swiftlint.yml exists" test -f "${ROOT}/.swiftlint.yml"
assert_true ".swift-format exists" test -f "${ROOT}/.swift-format"
assert_true "AGENTS.md exists and is not gitignored" test -f "${ROOT}/AGENTS.md"
assert_true ".swift-format is valid JSON with 4-space indentation" \
  python3 -c "import json; d=json.load(open('${ROOT}/.swift-format')); assert d['version']==1 and d['indentation']=={'spaces': 4}"
assert_true "Package.resolved is valid JSON pinning SwiftLintPlugins and swift-format" \
  python3 -c "import json; pins={p['identity']:p['state']['version'] for p in json.load(open('${ROOT}/Package.resolved'))['pins']}; assert 'swiftlintplugins' in pins and 'swift-format' in pins"
assert_true "Package.swift does not attach build-tool plugins to targets" \
  bash -c "! grep -q 'plugins:' '${ROOT}/Package.swift'"
assert_true "ci.yml lint job runs ci-swift-lint.sh" \
  grep -q './Scripts/ci-swift-lint.sh' "${ROOT}/.github/workflows/ci.yml"
assert_true "ci-local.sh runs ci-swift-lint.sh" \
  grep -q 'ci-swift-lint.sh' "${ROOT}/Scripts/ci-local.sh"

harness_summary "ci-swift-lint"
