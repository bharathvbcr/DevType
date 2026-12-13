#!/usr/bin/env bash
# Build a self-contained whisper-server Mach-O helper from a pinned upstream
# whisper.cpp release tag with SHA-256 verification and reproducible CMake flags.
#
# Output: .build/whisper-helper/whisper-server (or $1/whisper-server)
#
# Env:
#   DEVTYPE_FORCE_REBUILD_WHISPER=1   Ignore cached helper binary and rebuild.
#   DEVTYPE_WHISPER_OSX_ARCH          Optional CMAKE_OSX_ARCHITECTURES override.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${1:-${ROOT}/.build/whisper-helper}"
OUT_BIN="${OUT_DIR}/whisper-server"
VERSION_STAMP="${OUT_DIR}/whisper-server.version"

# Pinned upstream release tag and verified source tarball SHA-256 digest.
WHISPER_CPP_VERSION="v1.9.6"
WHISPER_CPP_SHA256="7ab15dc88022d2425ad94dcffd8abbf1b6d7018089b4e48d6b40780738e0b445"
WHISPER_CPP_URL="https://github.com/ggml-org/whisper.cpp/archive/refs/tags/${WHISPER_CPP_VERSION}.tar.gz"
OSX_ARCH="${DEVTYPE_WHISPER_OSX_ARCH:-$(uname -m)}"
EXPECTED_STAMP="${WHISPER_CPP_VERSION}:${WHISPER_CPP_SHA256}:${OSX_ARCH}"

if [[ "${DEVTYPE_FORCE_REBUILD_WHISPER:-0}" != "1" \
   && -x "${OUT_BIN}" \
   && -f "${VERSION_STAMP}" \
   && "$(tr -d '[:space:]' < "${VERSION_STAMP}")" == "${EXPECTED_STAMP}" ]]; then
  echo "==> whisper-server ${WHISPER_CPP_VERSION} (${OSX_ARCH}) already built at ${OUT_BIN}"
  exit 0
fi

for tool in curl tar cmake shasum; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "error: required build tool '${tool}' is not installed" >&2
    exit 1
  fi
done

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/devtype-whisper-build.XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

TARBALL="${WORK_DIR}/whisper.cpp-${WHISPER_CPP_VERSION}.tar.gz"
echo "==> downloading whisper.cpp ${WHISPER_CPP_VERSION}"
curl --fail --location --silent --show-error --retry 3 --retry-delay 2 \
  -o "${TARBALL}" "${WHISPER_CPP_URL}"

ACTUAL_SHA256="$(shasum -a 256 "${TARBALL}" | awk '{print $1}')"
if [[ "${ACTUAL_SHA256}" != "${WHISPER_CPP_SHA256}" ]]; then
  echo "error: whisper.cpp ${WHISPER_CPP_VERSION} tarball SHA-256 mismatch" >&2
  echo "  expected: ${WHISPER_CPP_SHA256}" >&2
  echo "  actual:   ${ACTUAL_SHA256}" >&2
  exit 1
fi

echo "==> extracting whisper.cpp ${WHISPER_CPP_VERSION} (sha256 verified)"
tar -xzf "${TARBALL}" -C "${WORK_DIR}"
SRC_DIR="${WORK_DIR}/whisper.cpp-${WHISPER_CPP_VERSION#v}"
if [[ ! -d "${SRC_DIR}" ]]; then
  echo "error: expected extracted directory ${SRC_DIR}" >&2
  exit 1
fi

BUILD_DIR="${WORK_DIR}/build"
# whisper.cpp defines the whisper-server target under examples/server, which is
# gated on WHISPER_BUILD_EXAMPLES=ON. Building with --target whisper-server
# ensures only whisper-server and its dependencies are compiled.
CMAKE_ARGS=(
  -S "${SRC_DIR}"
  -B "${BUILD_DIR}"
  -DCMAKE_BUILD_TYPE=Release
  -DBUILD_SHARED_LIBS=OFF
  -DWHISPER_BUILD_SERVER=ON
  -DWHISPER_BUILD_EXAMPLES=ON
  -DWHISPER_BUILD_TESTS=OFF
  -DGGML_NATIVE=OFF
)

if [[ "$(uname -s)" == "Darwin" ]]; then
  CMAKE_ARGS+=(
    -DGGML_BLAS=ON
    -DGGML_METAL=ON
    -DGGML_METAL_EMBED_LIBRARY=ON
    -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0
    -DCMAKE_OSX_ARCHITECTURES="${OSX_ARCH}"
  )
else
  CMAKE_ARGS+=(
    -DGGML_BLAS=OFF
  )
fi

echo "==> configuring whisper-server (${OSX_ARCH})"
cmake "${CMAKE_ARGS[@]}"

echo "==> building whisper-server"
cmake --build "${BUILD_DIR}" --config Release --target whisper-server --parallel

BUILT_BIN=""
for candidate in \
  "${BUILD_DIR}/bin/whisper-server" \
  "${BUILD_DIR}/bin/Release/whisper-server" \
  "${BUILD_DIR}/examples/server/whisper-server"; do
  if [[ -x "${candidate}" ]]; then
    BUILT_BIN="${candidate}"
    break
  fi
done

if [[ -z "${BUILT_BIN}" ]]; then
  echo "error: cmake build succeeded but whisper-server binary was not found under ${BUILD_DIR}" >&2
  exit 1
fi

mkdir -p "${OUT_DIR}"
cp "${BUILT_BIN}" "${OUT_BIN}"
chmod +x "${OUT_BIN}"
printf '%s\n' "${EXPECTED_STAMP}" > "${VERSION_STAMP}"

BIN_SHA256="$(shasum -a 256 "${OUT_BIN}" | awk '{print $1}')"
echo "==> built whisper-server: ${OUT_BIN}"
echo "    version: ${WHISPER_CPP_VERSION} (${OSX_ARCH})"
echo "    sha256:  ${BIN_SHA256}"
