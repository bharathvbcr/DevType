#!/usr/bin/env bash
# Optional DevCouncil strict specification gate for local CI (step 0b).
#
# Runs `devcouncil spec validate --all --strict` when `devcouncil` is on PATH.
# Fails loudly when DEVTYPE_REQUIRE_DEVCOUNCIL=1 is set and `devcouncil` is missing.
# Otherwise prints a loud SKIPPED notice explaining that baseline structural checks
# still run in Scripts/ci-hygiene.sh via Scripts/validate-specs.py.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

if command -v devcouncil >/dev/null 2>&1; then
  exec devcouncil spec validate --all --strict
fi

if [[ "${DEVTYPE_REQUIRE_DEVCOUNCIL:-0}" == "1" ]]; then
  echo "error: DEVTYPE_REQUIRE_DEVCOUNCIL=1 is set, but 'devcouncil' was not found on PATH." >&2
  echo "Install devcouncil or unset DEVTYPE_REQUIRE_DEVCOUNCIL to rely on Scripts/validate-specs.py." >&2
  exit 1
fi

echo "  SKIPPED: 'devcouncil' is not on PATH, so DevCouncil strict validation did NOT run."
echo "  Only baseline structural checks will run via Scripts/validate-specs.py in step 1 (Scripts/ci-hygiene.sh)."
echo "  To enforce DevCouncil locally, run: DEVTYPE_REQUIRE_DEVCOUNCIL=1 ./Scripts/ci-local.sh"
