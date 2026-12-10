#!/usr/bin/env bash
# Contract and unit tests for Scripts/ci-swift-lint.sh and .swift-format.
# Runs hermetically with stubbed Swift toolchains, and additionally runs live
# `swift format` checks whenever Xcode 16+ / Swift 6+ is installed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LINTER="${ROOT}/Scripts/ci-swift-lint.sh"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-ci-swift-lint.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

PASS=0
FAIL=0

record_pass() {
  echo "ok: $1"
  PASS=$((PASS + 1))
}

record_fail() {
  echo "FAIL: $1" >&2
  FAIL=$((FAIL + 1))
}

expect_ok() {
  local label="$1"
  shift
  if ! "$@" >"${TMP_ROOT}/stdout" 2>"${TMP_ROOT}/stderr"; then
    echo "FAIL: ${label} — expected success" >&2
    cat "${TMP_ROOT}/stdout" >&2
    cat "${TMP_ROOT}/stderr" >&2
    FAIL=$((FAIL + 1))
    return
  fi
  record_pass "${label}"
}

expect_fail() {
  local label="$1"
  shift
  if "$@" >"${TMP_ROOT}/stdout" 2>"${TMP_ROOT}/stderr"; then
    echo "FAIL: ${label} — expected nonzero exit" >&2
    cat "${TMP_ROOT}/stdout" >&2
    FAIL=$((FAIL + 1))
    return
  fi
  record_pass "${label}"
}

stderr_has() {
  local label="$1"
  local needle="$2"
  if ! grep -Fq -- "${needle}" "${TMP_ROOT}/stderr"; then
    echo "FAIL: ${label} — stderr did not contain '${needle}'" >&2
    cat "${TMP_ROOT}/stderr" >&2
    FAIL=$((FAIL + 1))
    return
  fi
  record_pass "${label}"
}

# 1. Validate .swift-format JSON config at repository root.
if python3 - "${ROOT}/.swift-format" <<'PY'
import json, sys
path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    cfg = json.load(f)
assert cfg.get("version") == 1, f"expected version 1, got {cfg.get('version')}"
assert cfg.get("indentation") == {"spaces": 4}, f"expected 4-space indentation, got {cfg.get('indentation')}"
assert cfg.get("lineLength") == 120, f"expected lineLength 120, got {cfg.get('lineLength')}"
assert isinstance(cfg.get("rules"), dict) and len(cfg["rules"]) > 0, "rules must be a non-empty object"
PY
then
  record_pass ".swift-format is valid JSON with 4-space indentation and 120-char lineLength"
else
  record_fail ".swift-format validation failed"
fi

# 2. Static wiring checks for CI, local CI, .gitignore, AGENTS.md, and Package.swift.
if grep -q './Scripts/ci-swift-lint.sh' "${ROOT}/.github/workflows/ci.yml"; then
  record_pass "ci.yml invokes ./Scripts/ci-swift-lint.sh"
else
  record_fail "ci.yml does not invoke ./Scripts/ci-swift-lint.sh"
fi

if grep -q 'continue-on-error' "${ROOT}/.github/workflows/ci.yml"; then
  record_fail "ci.yml must not mask failures with continue-on-error"
else
  record_pass "ci.yml does not use continue-on-error"
fi

if grep -q 'ci-swift-lint.sh' "${ROOT}/Scripts/ci-local.sh"; then
  record_pass "ci-local.sh invokes ci-swift-lint.sh"
else
  record_fail "ci-local.sh does not invoke ci-swift-lint.sh"
fi

if grep -Eq '^AGENTS\.md$' "${ROOT}/.gitignore"; then
  record_fail ".gitignore still ignores AGENTS.md"
else
  record_pass ".gitignore does not ignore AGENTS.md"
fi

if [[ -f "${ROOT}/AGENTS.md" ]] && grep -q './Scripts/ci-swift-lint.sh' "${ROOT}/AGENTS.md"; then
  record_pass "AGENTS.md exists and documents ./Scripts/ci-swift-lint.sh"
else
  record_fail "AGENTS.md missing or does not document ./Scripts/ci-swift-lint.sh"
fi

# 3. Hermetic mock `swift` toolchain for deterministic unit testing on any host.
MOCK_SWIFT="${TMP_ROOT}/mock-swift"
MOCK_LOG="${TMP_ROOT}/mock-swift.log"
cat > "${MOCK_SWIFT}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

if [[ -n "${MOCK_SWIFT_LOG:-}" ]]; then
  printf '%s\n' "$*" >> "${MOCK_SWIFT_LOG}"
fi

if [[ "${1:-}" == "--version" ]]; then
  echo "${MOCK_SWIFT_VERSION:-Apple Swift version 6.1 (swiftlang-6.1.0)}"
  exit 0
fi

if [[ "${1:-}" == "format" ]]; then
  shift
  if [[ "${1:-}" == "--version" ]]; then
    if [[ "${MOCK_FORMAT_VERSION_FAIL:-0}" == "1" ]]; then
      echo "error: unknown subcommand 'format'" >&2
      exit 1
    fi
    echo "601.0.0"
    exit 0
  fi

  subcmd="${1:-}"
  shift
  in_place=0
  strict=0
  targets=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --in-place|-i) in_place=1; shift ;;
      --strict) strict=1; shift ;;
      --recursive|-r) shift ;;
      --configuration) shift 2 ;;
      *) targets+=("$1"); shift ;;
    esac
  done

  collect_swift() {
    local t
    for t in "$@"; do
      if [[ -f "$t" && "$t" == *.swift ]]; then
        printf '%s\n' "$t"
      elif [[ -d "$t" ]]; then
        find "$t" -type f -name '*.swift' | LC_ALL=C sort
      fi
    done
  }

  if [[ "${subcmd}" == "format" ]]; then
    while IFS= read -r f; do
      [[ -z "$f" ]] && continue
      if grep -q 'BAD_FORMAT' "$f"; then
        if [[ "${in_place}" -eq 1 ]]; then
          python3 - "$f" <<'PY'
import sys
p = sys.argv[1]
with open(p, "r", encoding="utf-8") as fh:
    text = fh.read()
text = text.replace("BAD_FORMAT", "GOOD_FORMAT")
with open(p, "w", encoding="utf-8") as fh:
    fh.write(text)
PY
        fi
      fi
    done < <(collect_swift "${targets[@]}")
    exit 0
  fi

  if [[ "${subcmd}" == "lint" ]]; then
    lint_failed=0
    while IFS= read -r f; do
      [[ -z "$f" ]] && continue
      if grep -q 'BAD_LINT' "$f"; then
        echo "${f}:1:1: warning: [MockLint] lint violation detected" >&2
        lint_failed=1
      fi
    done < <(collect_swift "${targets[@]}")
    if [[ "${lint_failed}" -ne 0 && "${strict}" -eq 1 ]]; then
      exit 1
    fi
    exit 0
  fi
fi

echo "mock-swift: unexpected arguments: $*" >&2
exit 1
EOF
chmod +x "${MOCK_SWIFT}"

# Create a scratch repository fixture with Swift targets, ObjC targets, and .strings resources.
FIXTURE_REPO="${TMP_ROOT}/repo"
mkdir -p \
  "${FIXTURE_REPO}/Sources/ExpanderEngine" \
  "${FIXTURE_REPO}/Sources/DevTypeSafety/include" \
  "${FIXTURE_REPO}/Tests/ExpanderEngineTests" \
  "${FIXTURE_REPO}/Tests/TestWindowShield" \
  "${FIXTURE_REPO}/Tests/DevTypeSafetyOrderFrontTests" \
  "${FIXTURE_REPO}/Resources/en.lproj"

cp "${ROOT}/.swift-format" "${FIXTURE_REPO}/.swift-format"
printf 'let package = "Package"\n' > "${FIXTURE_REPO}/Package.swift"
printf 'struct Compliant {\n    let value = 1\n}\n' > "${FIXTURE_REPO}/Sources/ExpanderEngine/Compliant.swift"
printf 'struct CompliantTests {\n    let ok = true\n}\n' > "${FIXTURE_REPO}/Tests/ExpanderEngineTests/CompliantTests.swift"
printf '// BAD_FORMAT BAD_LINT ObjC file must never be touched\n' > "${FIXTURE_REPO}/Sources/DevTypeSafety/DevTypeSafety.m"
printf '// BAD_FORMAT ObjC header\n' > "${FIXTURE_REPO}/Sources/DevTypeSafety/include/DevTypeSafety.h"
printf '// BAD_FORMAT ObjC shield\n' > "${FIXTURE_REPO}/Tests/TestWindowShield/TestWindowShield.m"
printf '// BAD_FORMAT ObjC test\n' > "${FIXTURE_REPO}/Tests/DevTypeSafetyOrderFrontTests/OrderFront.m"
printf '"key" = "BAD_FORMAT";\n' > "${FIXTURE_REPO}/Resources/en.lproj/InfoPlist.strings"

# 3a. Compliant repo passes and never passes ObjC targets to swift format.
: > "${MOCK_LOG}"
expect_ok "compliant Swift input passes" \
  env DEVTYPE_SWIFT_LINT_ROOT="${FIXTURE_REPO}" SWIFT_BIN="${MOCK_SWIFT}" MOCK_SWIFT_LOG="${MOCK_LOG}" \
  "${LINTER}"

for objc_target in DevTypeSafety TestWindowShield DevTypeSafetyOrderFrontTests; do
  if grep -q "${objc_target}" "${MOCK_LOG}"; then
    record_fail "Objective-C target ${objc_target} was passed to swift format"
  else
    record_pass "Objective-C target ${objc_target} is excluded"
  fi
done

# 3b. Malformed formatting fails non-zero and does not mutate the working tree.
printf 'let x = "BAD_FORMAT"\n' > "${FIXTURE_REPO}/Sources/ExpanderEngine/Malformed.swift"
expect_fail "unformatted Swift input fails check mode" \
  env DEVTYPE_SWIFT_LINT_ROOT="${FIXTURE_REPO}" SWIFT_BIN="${MOCK_SWIFT}" \
  "${LINTER}"
stderr_has "unformatted check suggests --fix" "--fix"

if grep -q 'BAD_FORMAT' "${FIXTURE_REPO}/Sources/ExpanderEngine/Malformed.swift"; then
  record_pass "check mode does not mutate Swift files"
else
  record_fail "check mode unexpectedly modified Swift file"
fi

# 3c. --fix formats Swift files in place and leaves ObjC and .strings untouched.
expect_ok "--fix formats non-compliant Swift files in place" \
  env DEVTYPE_SWIFT_LINT_ROOT="${FIXTURE_REPO}" SWIFT_BIN="${MOCK_SWIFT}" \
  "${LINTER}" --fix

if grep -q 'GOOD_FORMAT' "${FIXTURE_REPO}/Sources/ExpanderEngine/Malformed.swift"; then
  record_pass "--fix updated non-compliant Swift file"
else
  record_fail "--fix did not update non-compliant Swift file"
fi

if grep -q 'BAD_FORMAT' "${FIXTURE_REPO}/Sources/DevTypeSafety/DevTypeSafety.m" && \
   grep -q 'BAD_FORMAT' "${FIXTURE_REPO}/Resources/en.lproj/InfoPlist.strings"; then
  record_pass "--fix left Objective-C and .strings files untouched"
else
  record_fail "--fix altered Objective-C or .strings files"
fi

# 3d. Lint violation fails non-zero even when formatting is clean.
printf 'let y = "BAD_LINT"\n' > "${FIXTURE_REPO}/Sources/ExpanderEngine/LintFail.swift"
expect_fail "lint violation fails strict check" \
  env DEVTYPE_SWIFT_LINT_ROOT="${FIXTURE_REPO}" SWIFT_BIN="${MOCK_SWIFT}" \
  "${LINTER}"
rm -f "${FIXTURE_REPO}/Sources/ExpanderEngine/LintFail.swift"

# 3e. Toolchain readiness checks: Swift 5.x and missing `swift format` fail loudly.
expect_fail "Swift 5.10 toolchain is rejected" \
  env DEVTYPE_SWIFT_LINT_ROOT="${FIXTURE_REPO}" SWIFT_BIN="${MOCK_SWIFT}" \
  MOCK_SWIFT_VERSION="Apple Swift version 5.10 (swiftlang-5.10.0)" \
  "${LINTER}"
stderr_has "Swift 5.10 error mentions Xcode 16 / Swift 6" "Xcode 16"

expect_fail "missing swift format subcommand is rejected" \
  env DEVTYPE_SWIFT_LINT_ROOT="${FIXTURE_REPO}" SWIFT_BIN="${MOCK_SWIFT}" \
  MOCK_FORMAT_VERSION_FAIL=1 \
  "${LINTER}"
stderr_has "missing swift format mentions Xcode 16" "Xcode 16"

expect_fail "missing swift binary is rejected" \
  env DEVTYPE_SWIFT_LINT_ROOT="${FIXTURE_REPO}" SWIFT_BIN="${TMP_ROOT}/does-not-exist-swift" \
  "${LINTER}"

# 3f. Incremental --changed-only mode in a temporary git repository.
(
  cd "${FIXTURE_REPO}"
  git init -q -b main
  git config user.name "Test"
  git config user.email "test@example.invalid"
  git add .
  git commit -qm "baseline"
)

expect_ok "--changed-only with no changed Swift files passes" \
  env DEVTYPE_SWIFT_LINT_ROOT="${FIXTURE_REPO}" SWIFT_BIN="${MOCK_SWIFT}" \
  "${LINTER}" --changed-only --base main

printf 'let changed = "BAD_FORMAT"\n' > "${FIXTURE_REPO}/Sources/ExpanderEngine/ChangedBad.swift"
expect_fail "--changed-only catches unformatted new Swift file" \
  env DEVTYPE_SWIFT_LINT_ROOT="${FIXTURE_REPO}" SWIFT_BIN="${MOCK_SWIFT}" \
  "${LINTER}" --changed-only --base main
rm -f "${FIXTURE_REPO}/Sources/ExpanderEngine/ChangedBad.swift"

# 4. Live integration test when real Xcode 16+ / Swift 6+ `swift format` is installed.
if command -v swift >/dev/null 2>&1 && swift format --version >/dev/null 2>&1; then
  LIVE_DIR="${TMP_ROOT}/live"
  mkdir -p "${LIVE_DIR}"
  cat > "${LIVE_DIR}/Compliant.swift" <<'EOF'
struct LiveCompliant {
    let value: Int

    func doubled() -> Int {
        return value * 2
    }
}
EOF
  cat > "${LIVE_DIR}/Malformed.swift" <<'EOF'
struct LiveMalformed {
  let value: Int;
  func doubled() -> Int {
    if (value > 0) { return value * 2; }
    return 0
  }
}
EOF

  expect_ok "live swift format passes on compliant Swift file" \
    "${LINTER}" --config "${ROOT}/.swift-format" "${LIVE_DIR}/Compliant.swift"
  expect_fail "live swift format fails on malformed Swift file" \
    "${LINTER}" --config "${ROOT}/.swift-format" "${LIVE_DIR}/Malformed.swift"
fi

echo "ci-swift-lint tests: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
