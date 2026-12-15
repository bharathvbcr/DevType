#!/usr/bin/env bash
# Downloads and SHA-256-verifies the pinned Ruff binary.
# Used by .github/actions/ruff-tool and for local developer setup.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=Scripts/ruff-tool.env
source "${ROOT}/Scripts/ruff-tool.env"

TARGET_DIR="${1:-${HOME}/.cache/devtype-ruff-tool/bin}"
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
    case "${ARCH}" in
      arm64)
        RUFF_URL="${RUFF_MACOS_ARM64_URL}"
        RUFF_SHA256="${RUFF_MACOS_ARM64_SHA256}"
        RUFF_ARCHIVE_DIR="ruff-aarch64-apple-darwin"
        ;;
      x86_64)
        RUFF_URL="${RUFF_MACOS_X86_64_URL}"
        RUFF_SHA256="${RUFF_MACOS_X86_64_SHA256}"
        RUFF_ARCHIVE_DIR="ruff-x86_64-apple-darwin"
        ;;
      *)
        echo "error: unsupported macOS architecture '${ARCH}' for prebuilt Ruff binary" >&2
        exit 1
        ;;
    esac
    ;;
  Linux)
    if [[ "${ARCH}" != "x86_64" ]]; then
      echo "error: unsupported Linux architecture '${ARCH}' for prebuilt Ruff binary" >&2
      exit 1
    fi
    RUFF_URL="${RUFF_LINUX_AMD64_URL}"
    RUFF_SHA256="${RUFF_LINUX_AMD64_SHA256}"
    RUFF_ARCHIVE_DIR="ruff-x86_64-unknown-linux-gnu"
    ;;
  *)
    echo "error: unsupported OS '${OS}'" >&2
    exit 1
    ;;
esac

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/devtype-ruff-install.XXXXXX")"
trap 'rm -rf "${TMP_DIR}"' EXIT

install_ruff() {
  local bin="${TARGET_DIR}/ruff"
  if [[ -x "${bin}" ]]; then
    local current
    current="$("${bin}" --version 2>/dev/null | head -n 1 | awk '{ print $2 }' || true)"
    if [[ "${current}" == "${RUFF_VERSION}" ]]; then
      echo "Ruff ${RUFF_VERSION} already present at ${bin}"
      return 0
    fi
  fi

  local archive="${TMP_DIR}/ruff.tar.gz"
  local extract="${TMP_DIR}/ruff-extract"
  echo "Downloading Ruff ${RUFF_VERSION}..."
  curl -fsSL --retry 3 --retry-delay 2 -o "${archive}" "${RUFF_URL}"
  verify_sha256 "${archive}" "${RUFF_SHA256}" "Ruff ${RUFF_VERSION}"
  mkdir -p "${extract}"
  tar -xzf "${archive}" -C "${extract}"
  if [[ ! -f "${extract}/${RUFF_ARCHIVE_DIR}/ruff" ]]; then
    echo "error: ruff binary not found in archive" >&2
    exit 1
  fi
  install -m 0755 "${extract}/${RUFF_ARCHIVE_DIR}/ruff" "${bin}"
  local installed
  installed="$("${bin}" --version | head -n 1 | awk '{ print $2 }')"
  if [[ "${installed}" != "${RUFF_VERSION}" ]]; then
    echo "error: installed Ruff version '${installed}' does not match pinned '${RUFF_VERSION}'" >&2
    exit 1
  fi
  echo "Installed Ruff ${installed} -> ${bin}"
}

install_ruff
