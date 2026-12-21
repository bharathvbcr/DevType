#!/usr/bin/env bash
# `swift build -c release` compiles every non-test target, including the test-support ones,
# and release builds have no testability. A `@testable import` in such a target must sit
# behind a compile condition, or packaging fails.
#
# Usage: test-release-build-targets.sh [repo-root]
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

PASS=0
FAIL=0
# Every directory holding a non-test target: all of Sources, and Tests/*Support plus the shield.
while IFS= read -r file; do
  if awk '
    /^[[:space:]]*#if[[:space:]].*(DEBUG|DEVTYPE_BENCH_ONLY)/ { guarded = 1 }
    /^[[:space:]]*@testable[[:space:]]+import[[:space:]]/ { if (!guarded) bad = 1 }
    END { exit bad }
  ' "${file}"; then
    PASS=$((PASS + 1))
  else
    echo "FAIL: ${file#"${ROOT}"/} has an unguarded @testable import; 'swift build -c release' will fail" >&2
    FAIL=$((FAIL + 1))
  fi
done < <(find "${ROOT}/Sources" "${ROOT}"/Tests/*Support "${ROOT}/Tests/TestWindowShield" -type f -name '*.swift' | sort)

if [[ "${PASS}" -eq 0 && "${FAIL}" -eq 0 ]]; then
  echo "FAIL: no sources found under ${ROOT}; nothing was checked" >&2
  exit 1
fi
echo "release build target tests: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
