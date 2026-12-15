#!/usr/bin/env bash
# Verify that a published GitHub release contains exactly the intended DMG,
# its companion SHA-256 checksum file, devtype-claims.json, and (when
# --with-benchmark is passed) the verified macos-text-replacement-baseline.json
# benchmark artifact.
# Asset names are read one per line from stdin (the shape emitted by gh --jq).
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

WITH_BENCHMARK=0
if [[ $# -eq 2 && "$2" == "--with-benchmark" ]]; then
  WITH_BENCHMARK=1
elif [[ $# -ne 1 ]]; then
  echo "usage: $0 DevType-MAJOR.MINOR.PATCH.dmg [--with-benchmark]" >&2
  exit 64
fi

EXPECTED="$1"
[[ "${EXPECTED}" =~ ^DevType-[0-9]+\.[0-9]+\.[0-9]+\.dmg$ ]] \
  || die "expected asset '${EXPECTED}' is not a strict DevType release DMG name"
EXPECTED_CHECKSUM="${EXPECTED}.sha256"
EXPECTED_CLAIMS="devtype-claims.json"
EXPECTED_BENCHMARK="macos-text-replacement-baseline.json"

# bash 3.2 (system /bin/bash) has no mapfile — collect via read loop.
ASSETS=()
while IFS= read -r asset || [[ -n "${asset}" ]]; do
  ASSETS+=("${asset}")
done

EXPECTED_LIST=("${EXPECTED}" "${EXPECTED_CHECKSUM}" "${EXPECTED_CLAIMS}")
if [[ "${WITH_BENCHMARK}" -eq 1 ]]; then
  EXPECTED_LIST+=("${EXPECTED_BENCHMARK}")
fi

if [[ ${#ASSETS[@]} -eq 0 ]]; then
  die "published release has no assets; expected ${EXPECTED_LIST[*]}"
fi

if [[ ${#ASSETS[@]} -ne ${#EXPECTED_LIST[@]} ]]; then
  {
    echo "error: published release must contain exactly ${#EXPECTED_LIST[@]} assets (${EXPECTED_LIST[*]}); found ${#ASSETS[@]}:"
    printf '  %q\n' "${ASSETS[@]}"
  } >&2
  exit 1
fi

for required in "${EXPECTED_LIST[@]}"; do
  count=0
  for actual in "${ASSETS[@]}"; do
    if [[ "${actual}" == "${required}" ]]; then
      count=$((count + 1))
    fi
  done
  if [[ "${count}" -ne 1 ]]; then
    {
      echo "error: published assets do not match required inventory (${EXPECTED_LIST[*]}); found:"
      printf '  %q\n' "${ASSETS[@]}"
    } >&2
    exit 1
  fi
done

if [[ "${WITH_BENCHMARK}" -eq 1 ]]; then
  echo "verified published asset inventory: ${EXPECTED}, ${EXPECTED_CHECKSUM}, ${EXPECTED_CLAIMS}, ${EXPECTED_BENCHMARK}"
else
  echo "verified published asset inventory: ${EXPECTED}, ${EXPECTED_CHECKSUM}, ${EXPECTED_CLAIMS}"
fi
