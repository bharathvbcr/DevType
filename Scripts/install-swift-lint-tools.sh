#!/usr/bin/env bash
# Downloads and SHA-256-verifies pinned SwiftLint and SwiftFormat binaries.
# Used by .github/actions/swift-lint-tools and optionally for local developer setup.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=Scripts/swift-lint-tools.env
source "${ROOT}/Scripts/swift-lint-tools.env"

TARGET_DIR="${1:-${HOME}/.cache/devtype-swift-lint-tools/bin}"
mkdir -p "${TARGET_DIR}"

sha256_file() {
  local file="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}" | awk '{ print $1 }'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{ print $1 }'
  else
    echo "error: neither shasum nor sha256sum is available for checksum verification" >&2
    exit 1
  fi
}

verify_sha256() {
  local file="$1"
  local expected="$2"
  local label="$3"
  local actual
  actual="$(sha256_file "${file}")"
  if [[ "${actual}" != "${expected}" ]]; then
    echo "error: SHA-256 mismatch for ${label}" >&2
    echo "  expected: ${expected}" >&2
    echo "  actual:   ${actual}" >&2
    exit 1
  fi
}

OS="$(uname -s)"
ARCH="$(uname -m)"

case "${OS}" in
  Darwin)
    SL_URL="${SWIFTLINT_MACOS_URL}"
    SL_SHA256="${SWIFTLINT_MACOS_SHA256}"
    SF_URL="${SWIFTFORMAT_MACOS_URL}"
    SF_SHA256="${SWIFTFORMAT_MACOS_SHA256}"
    SF_ARCHIVE_BIN="swiftformat"
    ;;
  Linux)
    if [[ "${ARCH}" != "x86_64" ]]; then
      echo "error: unsupported Linux architecture '${ARCH}' for prebuilt lint binaries" >&2
      exit 1
    fi
    SL_URL="${SWIFTLINT_LINUX_AMD64_URL}"
    SL_SHA256="${SWIFTLINT_LINUX_AMD64_SHA256}"
    SF_URL="${SWIFTFORMAT_LINUX_AMD64_URL}"
    SF_SHA256="${SWIFTFORMAT_LINUX_AMD64_SHA256}"
    SF_ARCHIVE_BIN="swiftformat_linux"
    ;;
  *)
    echo "error: unsupported OS '${OS}'" >&2
    exit 1
    ;;
esac

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/devtype-swift-lint-install.XXXXXX")"
trap 'rm -rf "${TMP_DIR}"' EXIT

install_swiftlint() {
  local bin="${TARGET_DIR}/swiftlint"
  if [[ -x "${bin}" ]]; then
    local current
    current="$("${bin}" version 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    if [[ "${current}" == "${SWIFTLINT_VERSION}" ]]; then
      echo "SwiftLint ${SWIFTLINT_VERSION} already present at ${bin}"
      return 0
    fi
  fi

  local archive="${TMP_DIR}/swiftlint.zip"
  local extract="${TMP_DIR}/swiftlint-extract"
  echo "Downloading SwiftLint ${SWIFTLINT_VERSION}..."
  curl -fsSL --retry 3 --retry-delay 2 -o "${archive}" "${SL_URL}"
  verify_sha256 "${archive}" "${SL_SHA256}" "SwiftLint ${SWIFTLINT_VERSION}"
  mkdir -p "${extract}"
  unzip -qo "${archive}" -d "${extract}"
  if [[ ! -f "${extract}/swiftlint" ]]; then
    echo "error: swiftlint binary not found in archive" >&2
    exit 1
  fi
  install -m 0755 "${extract}/swiftlint" "${bin}"
  if [[ -f "${extract}/swiftlint-static" ]]; then
    install -m 0755 "${extract}/swiftlint-static" "${TARGET_DIR}/swiftlint-static"
  fi
  local installed
  installed="$("${bin}" version | head -n 1 | tr -d '[:space:]')"
  if [[ "${installed}" != "${SWIFTLINT_VERSION}" ]]; then
    echo "error: installed SwiftLint version '${installed}' does not match pinned '${SWIFTLINT_VERSION}'" >&2
    exit 1
  fi
  echo "Installed SwiftLint ${installed} -> ${bin}"
}

install_swiftformat() {
  local bin="${TARGET_DIR}/swiftformat"
  if [[ -x "${bin}" ]]; then
    local current
    current="$("${bin}" --version 2>/dev/null | head -n 1 | tr -d '[:space:]' || true)"
    if [[ "${current}" == "${SWIFTFORMAT_VERSION}" ]]; then
      echo "SwiftFormat ${SWIFTFORMAT_VERSION} already present at ${bin}"
      return 0
    fi
  fi

  local archive="${TMP_DIR}/swiftformat.zip"
  local extract="${TMP_DIR}/swiftformat-extract"
  echo "Downloading SwiftFormat ${SWIFTFORMAT_VERSION}..."
  curl -fsSL --retry 3 --retry-delay 2 -o "${archive}" "${SF_URL}"
  verify_sha256 "${archive}" "${SF_SHA256}" "SwiftFormat ${SWIFTFORMAT_VERSION}"
  mkdir -p "${extract}"
  unzip -qo "${archive}" -d "${extract}"
  if [[ ! -f "${extract}/${SF_ARCHIVE_BIN}" ]]; then
    echo "error: ${SF_ARCHIVE_BIN} binary not found in archive" >&2
    exit 1
  fi
  install -m 0755 "${extract}/${SF_ARCHIVE_BIN}" "${bin}"
  local installed
  installed="$("${bin}" --version | head -n 1 | tr -d '[:space:]')"
  if [[ "${installed}" != "${SWIFTFORMAT_VERSION}" ]]; then
    echo "error: installed SwiftFormat version '${installed}' does not match pinned '${SWIFTFORMAT_VERSION}'" >&2
    exit 1
  fi
  echo "Installed SwiftFormat ${installed} -> ${bin}"
}

install_swiftlint
install_swiftformat
