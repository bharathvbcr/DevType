#!/usr/bin/env bash
# Verify DevCouncil specifications (step 0b of Scripts/ci-local.sh).
#
# Modes:
#   1. `devcouncil` is on PATH: runs `devcouncil spec validate --all --strict`
#      from the repository root and propagates its exact exit code.
#   2. `devcouncil` is missing and DEVTYPE_REQUIRE_DEVCOUNCIL=1: fails loudly
#      with a non-zero exit code so strict/release runs cannot silently skip.
#   3. `devcouncil` is missing and DEVTYPE_REQUIRE_DEVCOUNCIL is unset (or != 1):
#      prints an explicit SKIPPED notice with remediation instructions and exits 0.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

if command -v devcouncil >/dev/null 2>&1; then
  exec devcouncil spec validate --all --strict
fi

if [[ "${DEVTYPE_REQUIRE_DEVCOUNCIL:-0}" == "1" ]]; then
  echo "error: devcouncil binary not found on PATH and DEVTYPE_REQUIRE_DEVCOUNCIL=1 is set" >&2
  echo "error: install devcouncil on PATH to run 'devcouncil spec validate --all --strict'" >&2
  exit 1
fi

echo "  SKIPPED: devcouncil is not on PATH, so DevCouncil specification validation did NOT run."
echo "  Install devcouncil on PATH to validate specs/ automatically, or enforce this gate with:"
echo "  DEVTYPE_REQUIRE_DEVCOUNCIL=1 ./Scripts/ci-local.sh"
exit 0
