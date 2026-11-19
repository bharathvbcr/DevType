#!/usr/bin/env bash
# Regression tests for the verdict logic of Scripts/test-fast.sh, against a stub runner that
# writes the xunit reports SwiftPM would. No Swift toolchain is involved.
#
# The property under test: only a test that fails serially fails the run, and a check that could
# not run (no report, nothing re-checked) never reads as a pass.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-test-fast.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# shellcheck source=Scripts/lib-shell-test-harness.sh
source "${ROOT}/Scripts/lib-shell-test-harness.sh"
harness_subject "${ROOT}/Scripts/test-fast.sh" "${TMP_ROOT}"

STUB="${TMP_ROOT}/stub-runner.sh"
cat > "${STUB}" <<'STUB_EOF'
#!/usr/bin/env bash
# Stands in for Scripts/test.sh. STUB_SCENARIO picks what the parallel and serial passes report.
set -eu
xml=""; mode=parallel; prev=""; parallel_flag=0; workers=""
for arg in "$@"; do
  [[ "${prev}" == "--xunit-output" ]] && xml="${arg}"
  [[ "${prev}" == "--num-workers" ]] && workers="${arg}"
  [[ "${arg}" == "--parallel" ]] && parallel_flag=1
  [[ "${arg}" == "--filter" ]] && mode=serial
  prev="${arg}"
done
# Real `swift test` writes an xunit report only with --parallel, and a confirmation pass that runs
# beside other workers is not "alone". Mimic both, or the stub would pass a script that never gets
# a report in practice.
if [[ "${parallel_flag}" -eq 0 ]]; then exit 1; fi
if [[ "${mode}" == "serial" && "${workers}" != "1" ]]; then exit 1; fi
pass() { printf '<testcase classname="%s" name="%s" time="0.1">\n</testcase>\n' "$1" "$2"; }
fail() { printf '<testcase classname="%s" name="%s" time="0.1">\n<failure message="failure"></failure>\n</testcase>\n' "$1" "$2"; }
report() { { echo '<?xml version="1.0"?><testsuites><testsuite name="TestResults">'; cat; echo '</testsuite></testsuites>'; } > "${xml}"; }

case "${STUB_SCENARIO}:${mode}" in
  clean:parallel)            { pass A.One t1; pass A.One t2; } | report ;;
  flake:parallel)            { pass A.One t1; fail A.One t2; } | report; exit 1 ;;
  flake:serial)              { pass A.One t2; } | report ;;
  real:parallel)             { pass A.One t1; fail A.One t2; } | report; exit 1 ;;
  real:serial)               { fail A.One t2; } | report; exit 1 ;;
  crash:parallel)            exit 1 ;;
  exit1nofail:parallel)      { pass A.One t1; } | report; exit 1 ;;
  nofilter:parallel)         { fail A.One t2; } | report; exit 1 ;;
  nofilter:serial)           { :; } | report ;;
  mixed:parallel)            { fail A.One t1; fail B.Two t9; } | report; exit 1 ;;
  mixed:serial)              { pass A.One t1; fail B.Two t9; } | report; exit 1 ;;
  zero:parallel)             { :; } | report ;;
  serialcrash:parallel)      { fail A.One t2; } | report; exit 1 ;;
  serialcrash:serial)        exit 1 ;;
  serialnofail:parallel)     { fail A.One t2; } | report; exit 1 ;;
  serialnofail:serial)       { pass A.One t2; } | report; exit 1 ;;
  *) echo "stub: unhandled ${STUB_SCENARIO}:${mode}" >&2; exit 99 ;;
esac
STUB_EOF
chmod +x "${STUB}"
export DEVTYPE_TEST_SCRIPT="${STUB}"

scenario() { export STUB_SCENARIO="$1"; }

scenario clean;        expect_ok   "clean parallel pass passes without a serial pass"
scenario flake;        expect_ok   "a failure that passes alone is parallel-only and does not fail the run"
scenario real;         expect_fail "a failure that fails alone too fails the run"
scenario crash;        expect_fail "a parallel pass with no report fails closed"
scenario exit1nofail;  expect_fail "a parallel pass that exits 1 with no failed test fails closed"
scenario nofilter;     expect_fail "a serial pass that ran nothing does not clear the failure"
scenario mixed;        expect_fail "one confirmed failure among flakes fails the run"
scenario zero;         expect_fail "a pass that recorded zero tests fails closed"
scenario serialcrash;  expect_fail "a serial pass with no report fails closed"
scenario serialnofail; expect_fail "a serial pass that exits 1 with no failed test fails closed"

scenario clean
DEVTYPE_TEST_WORKERS=0   expect_fail "zero workers rejected"
DEVTYPE_TEST_WORKERS=abc expect_fail "non-numeric workers rejected"
DEVTYPE_TEST_WORKERS=3   expect_ok   "an explicit worker count is accepted"

# The flake and the confirmed failure must be told apart in the output, not just in the status.
scenario flake
"${ROOT}/Scripts/test-fast.sh" >"${TMP_ROOT}/flake.out" 2>&1 || true
if grep -q 'parallel-only: A.One/t2' "${TMP_ROOT}/flake.out"; then
  echo "ok: a flake is named parallel-only"; PASS=$((PASS + 1))
else
  echo "FAIL: a flake is not named parallel-only" >&2; cat "${TMP_ROOT}/flake.out" >&2; FAIL=$((FAIL + 1))
fi
scenario mixed
"${ROOT}/Scripts/test-fast.sh" >"${TMP_ROOT}/mixed.out" 2>&1 || true
if grep -q 'B.Two/t9' "${TMP_ROOT}/mixed.out" && grep -q 'parallel-only: A.One/t1' "${TMP_ROOT}/mixed.out"; then
  echo "ok: confirmed failure and flake both reported"; PASS=$((PASS + 1))
else
  echo "FAIL: confirmed failure and flake not both reported" >&2; cat "${TMP_ROOT}/mixed.out" >&2; FAIL=$((FAIL + 1))
fi

harness_summary "test-fast verdict"
