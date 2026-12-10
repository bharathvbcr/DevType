#!/usr/bin/env bash
# Fast local test run: the suite in parallel, then every failure again serially.
#
# `./Scripts/test.sh` runs the suite serially, which is the verdict CI and ci:local use. SwiftPM's
# `--parallel` runs one xctest process per test class. Those processes compete for the CPU
# (summed per-test time rose from about 315 s serial to about 1,420 s in one parallel run), so a
# parallel run can fail timing-sensitive tests that pass alone. Before each test process got a
# private `UserDefaults.standard` (Tests/TestWindowShield), they also shared the machine-wide
# xctest preferences domain: five parallel runs then failed 12 to 16 tests beyond the serial
# baseline each, a different set every time. With it, three 8-worker runs failed 0, 0 and 4 beyond
# the baseline, the 4 being Paste timing tests at higher machine load. Timing noise is what is
# left, so this script still re-checks every failure alone:
#
#   1. one parallel pass over everything;
#   2. every test that failed in it runs again, alone and serially;
#   3. a test counts as failed only if it fails in the serial pass too. One that fails only in
#      parallel is reported as parallel-only and does not fail the run.
#
# A pass in the parallel run is a real pass of that test. What this cannot promise is a serial
# run's ordering effects, so the verdict that counts for a merge is still `./Scripts/test.sh` or
# `./Scripts/ci-local.sh`. CI does not use this script.
#
# Fails closed. Both passes are read from SwiftPM's xunit report, never from console text. No
# report (a build error, a crashed worker), a parallel pass that exited nonzero without a failed
# test in its report, and a serial pass that ran fewer tests than failed are all failures.
#
#   ./Scripts/test-fast.sh [extra swift test arguments]
#
#   DEVTYPE_TEST_WORKERS   parallel workers (default: half the cores, at least 2)
#   DEVTYPE_TEST_SCRIPT    the runner (default: Scripts/test.sh); a stub for the self-test
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNNER="${DEVTYPE_TEST_SCRIPT:-${ROOT}/Scripts/test.sh}"

cores="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
workers="${DEVTYPE_TEST_WORKERS:-$(( cores / 2 > 2 ? cores / 2 : 2 ))}"
if [[ ! "${workers}" =~ ^[1-9][0-9]*$ ]]; then
  echo "error: DEVTYPE_TEST_WORKERS must be a positive integer (got '${workers}')" >&2
  exit 2
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/devtype-test-fast.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT

# "Target.Class/method" of every failed test case in an xunit report, one per line, unique.
failed_tests() {
  awk -F'"' '/<testcase /{ id = $2 "/" $4 } /<failure/{ print id }' "$1" | sort -u
}

# Number of test cases recorded in an xunit report.
recorded_tests() {
  grep -c '<testcase ' "$1" || true
}

# run <xunit-report> <runner argument>...  Echoes only failure lines and returns the runner's own
# status, which a pipeline would otherwise hide.
run() {
  local report="$1" status
  shift
  set +e
  "${RUNNER}" "$@" --xunit-output "${report}" 2>&1 | grep --line-buffered -E "error:|Compiling|Build complete|Test Suite 'Selected tests' (passed|failed)"
  status="${PIPESTATUS[0]}"
  set -e
  return "${status}"
}

PARALLEL_XML="${WORK}/parallel.xml"
SERIAL_XML="${WORK}/serial.xml"

echo "==> Parallel pass (${workers} workers)"
parallel_status=0
run "${PARALLEL_XML}" --parallel --num-workers "${workers}" "$@" || parallel_status=$?

if [[ ! -s "${PARALLEL_XML}" ]]; then
  echo "==> FAILED: the parallel pass (exit ${parallel_status}) wrote no xunit report: a build error or a crashed worker. Re-run ./Scripts/test.sh for the console output." >&2
  exit 1
fi

total="$(recorded_tests "${PARALLEL_XML}")"
failures="$(failed_tests "${PARALLEL_XML}")"

if [[ -z "${failures}" ]]; then
  if [[ "${parallel_status}" -ne 0 || "${total}" -eq 0 ]]; then
    echo "==> FAILED: the parallel pass exited ${parallel_status} with ${total} test(s) recorded and no failed test in its report." >&2
    exit 1
  fi
  echo "==> PASSED: ${total} tests passed in parallel"
  exit 0
fi

count="$(printf '%s\n' "${failures}" | wc -l | tr -d ' ')"
echo "==> ${count} of ${total} test(s) failed in the parallel pass; running each again serially"

filters=()
while IFS= read -r id; do
  filters+=(--filter "^${id}\$")
done <<< "${failures}"

# --skip-build: the parallel pass just built. The caller's extra arguments are not repeated, since
# a `--filter` among them would narrow this pass to nothing.
# `--parallel --num-workers 1`: `swift test` writes an xunit report only in parallel mode, and one
# worker runs the failed tests one after another, each in its own process with no neighbour, which
# is what "alone" has to mean here.
serial_status=0
run "${SERIAL_XML}" --skip-build --parallel --num-workers 1 "${filters[@]}" || serial_status=$?

if [[ ! -s "${SERIAL_XML}" ]]; then
  echo "==> FAILED: the serial pass (exit ${serial_status}) wrote no xunit report, so the ${count} failure(s) were not re-checked." >&2
  exit 1
fi

serial_ran="$(recorded_tests "${SERIAL_XML}")"
if [[ "${serial_ran}" -lt "${count}" ]]; then
  echo "==> FAILED: the serial pass ran ${serial_ran} test(s) for ${count} failure(s); a filter matched nothing, so they were not re-checked." >&2
  exit 1
fi

confirmed="$(failed_tests "${SERIAL_XML}")"
if [[ -z "${confirmed}" ]]; then
  if [[ "${serial_status}" -ne 0 ]]; then
    echo "==> FAILED: the serial pass exited ${serial_status} with no failed test in its report." >&2
    exit 1
  fi
  echo "==> PASSED: ${total} tests ran; ${count} failed only in parallel and passed alone:"
  while IFS= read -r id; do
    printf '    parallel-only: %s\n' "${id}"
  done <<< "${failures}"
  exit 0
fi

parallel_only="$(comm -23 <(printf '%s\n' "${failures}") <(printf '%s\n' "${confirmed}"))"
echo "==> FAILED: these fail when run alone too:" >&2
while IFS= read -r id; do
  printf '    %s\n' "${id}" >&2
done <<< "${confirmed}"
echo "    (A test that only passes after other tests have run also fails alone. To check a name" >&2
echo "     against the real verdict: ./Scripts/test.sh --filter '<Target>.<Class>' )" >&2
if [[ -n "${parallel_only}" ]]; then
  echo "    (failed only in parallel, passed alone:)" >&2
  while IFS= read -r id; do
    printf '    parallel-only: %s\n' "${id}" >&2
  done <<< "${parallel_only}"
fi
exit 1
