#!/usr/bin/env bash
# Regression tests for Scripts/verify-specs.sh (DevCouncil optional/strict gate).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SUBJECT="${ROOT}/Scripts/verify-specs.sh"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-verify-specs.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

PASS=0
FAIL=0

# Build a minimal PATH directory that contains only `bash` and `dirname` (no `devcouncil`).
NO_DC_BIN="${TMP_ROOT}/bin-no-devcouncil"
mkdir -p "${NO_DC_BIN}"
ln -s "$(command -v bash)" "${NO_DC_BIN}/bash"
ln -s "$(command -v dirname)" "${NO_DC_BIN}/dirname"

# Build a PATH directory with a stub `devcouncil` that records arguments and exits 0.
OK_DC_BIN="${TMP_ROOT}/bin-ok-devcouncil"
mkdir -p "${OK_DC_BIN}"
ln -s "$(command -v bash)" "${OK_DC_BIN}/bash"
ln -s "$(command -v dirname)" "${OK_DC_BIN}/dirname"
ARGS_LOG="${TMP_ROOT}/devcouncil-args.txt"
cat > "${OK_DC_BIN}/devcouncil" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" > "${ARGS_LOG}"
echo "devcouncil stub passed"
exit 0
EOF
chmod +x "${OK_DC_BIN}/devcouncil"

# Build a PATH directory with a stub `devcouncil` that fails non-zero.
FAIL_DC_BIN="${TMP_ROOT}/bin-fail-devcouncil"
mkdir -p "${FAIL_DC_BIN}"
ln -s "$(command -v bash)" "${FAIL_DC_BIN}/bash"
ln -s "$(command -v dirname)" "${FAIL_DC_BIN}/dirname"
cat > "${FAIL_DC_BIN}/devcouncil" <<'EOF'
#!/usr/bin/env bash
echo "devcouncil stub failure" >&2
exit 2
EOF
chmod +x "${FAIL_DC_BIN}/devcouncil"

# 1. Missing devcouncil without DEVTYPE_REQUIRE_DEVCOUNCIL -> exit 0 + loud SKIPPED notice.
if env -u DEVTYPE_REQUIRE_DEVCOUNCIL PATH="${NO_DC_BIN}" "${SUBJECT}" >"${TMP_ROOT}/out1" 2>"${TMP_ROOT}/err1"; then
  if grep -q 'SKIPPED:' "${TMP_ROOT}/out1" && grep -q 'validate-specs.py' "${TMP_ROOT}/out1"; then
    echo "ok: missing devcouncil skips loudly with baseline notice"
    PASS=$((PASS + 1))
  else
    echo "FAIL: missing devcouncil did not emit expected SKIPPED notice" >&2
    cat "${TMP_ROOT}/out1" >&2
    FAIL=$((FAIL + 1))
  fi
else
  echo "FAIL: missing devcouncil without strict flag should exit 0" >&2
  cat "${TMP_ROOT}/err1" >&2
  FAIL=$((FAIL + 1))
fi

# 2. Missing devcouncil with DEVTYPE_REQUIRE_DEVCOUNCIL=0 -> exit 0 + SKIPPED notice.
if env DEVTYPE_REQUIRE_DEVCOUNCIL=0 PATH="${NO_DC_BIN}" "${SUBJECT}" >"${TMP_ROOT}/out2" 2>"${TMP_ROOT}/err2"; then
  if grep -q 'SKIPPED:' "${TMP_ROOT}/out2"; then
    echo "ok: DEVTYPE_REQUIRE_DEVCOUNCIL=0 skips loudly"
    PASS=$((PASS + 1))
  else
    echo "FAIL: DEVTYPE_REQUIRE_DEVCOUNCIL=0 did not emit SKIPPED notice" >&2
    FAIL=$((FAIL + 1))
  fi
else
  echo "FAIL: DEVTYPE_REQUIRE_DEVCOUNCIL=0 should exit 0" >&2
  FAIL=$((FAIL + 1))
fi

# 3. Missing devcouncil with DEVTYPE_REQUIRE_DEVCOUNCIL=1 -> exit non-zero + error on stderr.
if env DEVTYPE_REQUIRE_DEVCOUNCIL=1 PATH="${NO_DC_BIN}" "${SUBJECT}" >"${TMP_ROOT}/out3" 2>"${TMP_ROOT}/err3"; then
  echo "FAIL: DEVTYPE_REQUIRE_DEVCOUNCIL=1 without devcouncil should fail" >&2
  FAIL=$((FAIL + 1))
else
  if grep -q 'DEVTYPE_REQUIRE_DEVCOUNCIL=1' "${TMP_ROOT}/err3"; then
    echo "ok: DEVTYPE_REQUIRE_DEVCOUNCIL=1 fails loudly when devcouncil is absent"
    PASS=$((PASS + 1))
  else
    echo "FAIL: strict failure did not explain DEVTYPE_REQUIRE_DEVCOUNCIL=1" >&2
    cat "${TMP_ROOT}/err3" >&2
    FAIL=$((FAIL + 1))
  fi
fi

# 4. Present passing devcouncil -> exit 0 and receives exact strict arguments.
if env -u DEVTYPE_REQUIRE_DEVCOUNCIL PATH="${OK_DC_BIN}" "${SUBJECT}" >"${TMP_ROOT}/out4" 2>"${TMP_ROOT}/err4"; then
  recorded="$(cat "${ARGS_LOG}")"
  if [[ "${recorded}" == "spec validate --all --strict" ]]; then
    echo "ok: present devcouncil invoked with 'spec validate --all --strict'"
    PASS=$((PASS + 1))
  else
    echo "FAIL: unexpected devcouncil arguments: '${recorded}'" >&2
    FAIL=$((FAIL + 1))
  fi
else
  echo "FAIL: passing devcouncil stub should exit 0" >&2
  cat "${TMP_ROOT}/err4" >&2
  FAIL=$((FAIL + 1))
fi

# 5. Present failing devcouncil -> propagates non-zero exit (never silenced).
if env -u DEVTYPE_REQUIRE_DEVCOUNCIL PATH="${FAIL_DC_BIN}" "${SUBJECT}" >"${TMP_ROOT}/out5" 2>"${TMP_ROOT}/err5"; then
  echo "FAIL: failing devcouncil stub must not be silenced" >&2
  FAIL=$((FAIL + 1))
else
  echo "ok: failing devcouncil exits non-zero"
  PASS=$((PASS + 1))
fi

echo "verify specs tests: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
