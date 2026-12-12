#!/usr/bin/env bash
# Hermetic contract tests for Scripts/verify-specs.sh.
# Exercises all three gate modes without relying on a host devcouncil binary.
set -euo pipefail

# Isolate from caller environment (e.g. DEVTYPE_REQUIRE_DEVCOUNCIL=1 ./Scripts/ci-local.sh).
unset DEVTYPE_REQUIRE_DEVCOUNCIL

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-verify-specs.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# shellcheck source=Scripts/lib-shell-test-harness.sh
source "${ROOT}/Scripts/lib-shell-test-harness.sh"
harness_subject "${ROOT}/Scripts/verify-specs.sh" "${TMP_ROOT}"

# Build a minimal PATH directory guaranteed not to contain devcouncil.
NO_DEVCOUNCIL_BIN="${TMP_ROOT}/no-devcouncil-bin"
mkdir -p "${NO_DEVCOUNCIL_BIN}"
for tool in bash env dirname cat; do
  tool_path="$(command -v "${tool}")"
  ln -s "${tool_path}" "${NO_DEVCOUNCIL_BIN}/${tool}"
done

# Build a PATH directory with a stubbed passing devcouncil binary.
PASS_BIN="${TMP_ROOT}/pass-bin"
mkdir -p "${PASS_BIN}"
ARGS_LOG="${TMP_ROOT}/devcouncil-args.log"
PWD_LOG="${TMP_ROOT}/devcouncil-pwd.log"
cat <<EOF > "${PASS_BIN}/devcouncil"
#!/usr/bin/env bash
printf '%s\n' "\$*" > "${ARGS_LOG}"
pwd > "${PWD_LOG}"
echo "ok: all specs valid"
exit 0
EOF
chmod +x "${PASS_BIN}/devcouncil"

# Build a PATH directory with a stubbed failing devcouncil binary (distinct exit code 2).
FAIL_BIN="${TMP_ROOT}/fail-bin"
mkdir -p "${FAIL_BIN}"
cat <<'EOF' > "${FAIL_BIN}/devcouncil"
#!/usr/bin/env bash
echo "spec validation failed: missing required section" >&2
exit 2
EOF
chmod +x "${FAIL_BIN}/devcouncil"

# 1. Missing devcouncil, flag unset: exits 0 with loud SKIPPED notice and strict command hint.
PATH="${NO_DEVCOUNCIL_BIN}" expect_ok "missing devcouncil with flag unset skips cleanly"
if ! grep -q "SKIPPED:" "${TMP_ROOT}/stdout"; then
  echo "FAIL: missing devcouncil did not print SKIPPED: banner" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: missing devcouncil printed SKIPPED: banner"
  PASS=$((PASS + 1))
fi
if ! grep -q "DEVTYPE_REQUIRE_DEVCOUNCIL=1 ./Scripts/ci-local.sh" "${TMP_ROOT}/stdout"; then
  echo "FAIL: skip notice did not show strict enforcement command" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: skip notice showed strict enforcement command"
  PASS=$((PASS + 1))
fi

# 2. Missing devcouncil, flag explicitly 0: exits 0 with loud SKIPPED notice.
DEVTYPE_REQUIRE_DEVCOUNCIL=0 PATH="${NO_DEVCOUNCIL_BIN}" expect_ok "missing devcouncil with flag=0 skips cleanly"
if ! grep -q "SKIPPED:" "${TMP_ROOT}/stdout"; then
  echo "FAIL: missing devcouncil with flag=0 did not print SKIPPED: banner" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: missing devcouncil with flag=0 printed SKIPPED: banner"
  PASS=$((PASS + 1))
fi

# 3. Missing devcouncil, DEVTYPE_REQUIRE_DEVCOUNCIL=1: fails loudly with clear stderr.
DEVTYPE_REQUIRE_DEVCOUNCIL=1 PATH="${NO_DEVCOUNCIL_BIN}" expect_fail "missing devcouncil with strict flag fails"
if ! grep -q "devcouncil" "${TMP_ROOT}/stderr" || ! grep -q "DEVTYPE_REQUIRE_DEVCOUNCIL=1" "${TMP_ROOT}/stderr"; then
  echo "FAIL: strict failure did not explain missing devcouncil and DEVTYPE_REQUIRE_DEVCOUNCIL=1" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: strict failure reported clear error on stderr"
  PASS=$((PASS + 1))
fi

# 4. Present passing devcouncil, flag unset: runs automatically from repo root with exact args.
cd "${TMP_ROOT}"
PATH="${PASS_BIN}:${NO_DEVCOUNCIL_BIN}" expect_ok "present passing devcouncil runs automatically"
cd "${ROOT}"
if [[ "$(cat "${ARGS_LOG}")" != "spec validate --all --strict" ]]; then
  echo "FAIL: expected args 'spec validate --all --strict', got '$(cat "${ARGS_LOG}")'" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: devcouncil invoked with 'spec validate --all --strict'"
  PASS=$((PASS + 1))
fi
if [[ "$(cat "${PWD_LOG}")" != "${ROOT}" ]]; then
  echo "FAIL: expected cwd '${ROOT}', got '$(cat "${PWD_LOG}")'" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: devcouncil invoked from repository root"
  PASS=$((PASS + 1))
fi

# 5. Present failing devcouncil, flag unset: propagates exact non-zero exit code and stderr.
set +e
PATH="${FAIL_BIN}:${NO_DEVCOUNCIL_BIN}" "${ROOT}/Scripts/verify-specs.sh" >"${TMP_ROOT}/stdout" 2>"${TMP_ROOT}/stderr"
FAIL_EXIT=$?
set -e
if [[ "${FAIL_EXIT}" -ne 2 ]]; then
  echo "FAIL: expected exit code 2 from failing devcouncil, got ${FAIL_EXIT}" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: failing devcouncil exit code (2) propagated without masking"
  PASS=$((PASS + 1))
fi
if ! grep -q "spec validation failed" "${TMP_ROOT}/stderr"; then
  echo "FAIL: failing devcouncil stderr was not preserved" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: failing devcouncil stderr preserved"
  PASS=$((PASS + 1))
fi

# 6. Present passing devcouncil, DEVTYPE_REQUIRE_DEVCOUNCIL=1: exits 0.
DEVTYPE_REQUIRE_DEVCOUNCIL=1 PATH="${PASS_BIN}:${NO_DEVCOUNCIL_BIN}" expect_ok "present passing devcouncil with strict flag succeeds"

# 7. Present failing devcouncil, DEVTYPE_REQUIRE_DEVCOUNCIL=1: exits non-zero.
DEVTYPE_REQUIRE_DEVCOUNCIL=1 PATH="${FAIL_BIN}:${NO_DEVCOUNCIL_BIN}" expect_fail "present failing devcouncil with strict flag fails"

harness_summary "verify specs"
