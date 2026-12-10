#!/usr/bin/env bash
# Swift lint and format verification via version-pinned SwiftPM command plugins.
# Shared by .github/workflows/ci.yml and Scripts/ci-local.sh.
#
# Default mode is strictly read-only (no --allow-writing-to-package-directory)
# and exits non-zero on any warning, error, or formatting diagnostic.
# Pass --fix to apply autocorrections and in-place formatting.
# Pass --write-baseline to generate/update .swiftlint-baseline.json for phased rollout.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

MODE="check"
for arg in "$@"; do
  case "${arg}" in
    --fix)
      MODE="fix"
      ;;
    --write-baseline)
      MODE="write-baseline"
      ;;
    -h|--help)
      cat <<'EOF'
Usage: Scripts/ci-swift-lint.sh [--fix | --write-baseline]

  (default)          Read-only strict SwiftLint + swift-format lint verification.
                     Exits non-zero on any warning, error, or formatting violation.
  --fix              Run SwiftLint --fix and swift-format format-source-code in place
                     (the only edit mode that passes --allow-writing-to-package-directory).
  --write-baseline   Write .swiftlint-baseline.json for phased rollout across legacy files.
EOF
      exit 0
      ;;
    *)
      echo "error: unknown argument '${arg}' (expected --fix, --write-baseline, or --help)" >&2
      exit 2
      ;;
  esac
done

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

# All 12 Swift targets in Package.swift (explicitly excluding the 3 Objective-C targets:
# DevTypeSafety, TestWindowShield, and DevTypeSafetyOrderFrontTests).
SWIFT_TARGETS=(
  ExpanderEngine
  DevTypeAppCore
  DevTypeApp
  SafariHarnessCore
  SafariHarness
  DevTypeCLI
  DevTypeCLIApp
  SourceTreeTestSupport
  ExpanderEngineTests
  DevTypeAppTests
  SafariHarnessCoreTests
  DevTypeCLITests
)

TARGET_ARGS=()
for target in "${SWIFT_TARGETS[@]}"; do
  TARGET_ARGS+=(--target "${target}")
done

SWIFTLINT_CONFIG="${ROOT}/.swiftlint.yml"
SWIFT_FORMAT_CONFIG="${ROOT}/.swift-format"
SWIFTLINT_BASELINE="${ROOT}/.swiftlint-baseline.json"

if [[ ! -f "${SWIFTLINT_CONFIG}" ]]; then
  echo "error: missing ${SWIFTLINT_CONFIG}" >&2
  exit 1
fi
if [[ ! -f "${SWIFT_FORMAT_CONFIG}" ]]; then
  echo "error: missing ${SWIFT_FORMAT_CONFIG}" >&2
  exit 1
fi

case "${MODE}" in
  check)
    echo "==> SwiftLint (strict, read-only)"
    SWIFTLINT_ARGS=(lint --strict --config "${SWIFTLINT_CONFIG}")
    if [[ -f "${SWIFTLINT_BASELINE}" ]]; then
      echo "  (using phased-rollout baseline: .swiftlint-baseline.json)"
      SWIFTLINT_ARGS+=(--baseline "${SWIFTLINT_BASELINE}")
    fi
    swift package plugin swiftlint "${SWIFTLINT_ARGS[@]}"

    echo "==> swift-format (strict lint, read-only across 12 Swift targets)"
    swift package plugin lint-source-code \
      --swift-format-configuration "${SWIFT_FORMAT_CONFIG}" \
      "${TARGET_ARGS[@]}"

    echo "==> Swift lint and format checks passed"
    ;;

  fix)
    echo "==> SwiftLint (--fix, writing to package directory)"
    swift package plugin --allow-writing-to-package-directory \
      swiftlint lint --fix --config "${SWIFTLINT_CONFIG}"

    echo "==> swift-format (format-source-code, writing to package directory)"
    swift package plugin --allow-writing-to-package-directory \
      format-source-code \
      --swift-format-configuration "${SWIFT_FORMAT_CONFIG}" \
      "${TARGET_ARGS[@]}"

    echo "==> Swift lint --fix and format-source-code completed"
    ;;

  write-baseline)
    echo "==> Writing SwiftLint baseline to .swiftlint-baseline.json"
    swift package plugin --allow-writing-to-package-directory \
      swiftlint lint --config "${SWIFTLINT_CONFIG}" \
      --write-baseline "${SWIFTLINT_BASELINE}"
    echo "==> Wrote ${SWIFTLINT_BASELINE}"
    ;;
esac
