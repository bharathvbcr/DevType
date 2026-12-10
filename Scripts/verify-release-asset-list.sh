#!/usr/bin/env bash
# Verify that a published GitHub release contains exactly the intended DMG
# and its companion SHA-256 checksum file.
# Asset names are read one per line from stdin (the shape emitted by gh --jq).
set -euo pipefail

die() { echo "error: $*" >&2; exit 1; }

if [[ $# -ne 1 ]]; then
  echo "usage: $0 DevType-MAJOR.MINOR.PATCH.dmg" >&2
  exit 64
fi

EXPECTED="$1"
[[ "${EXPECTED}" =~ ^DevType-[0-9]+\.[0-9]+\.[0-9]+\.dmg$ ]] \
  || die "expected asset '${EXPECTED}' is not a strict DevType release DMG name"
EXPECTED_CHECKSUM="${EXPECTED}.sha256"

# bash 3.2 (system /bin/bash) has no mapfile — collect via read loop.
ASSETS=()
while IFS= read -r asset || [[ -n "${asset}" ]]; do
  ASSETS+=("${asset}")
done

if [[ ${#ASSETS[@]} -eq 0 ]]; then
  die "published release has no assets; expected ${EXPECTED} and ${EXPECTED_CHECKSUM}"
fi

if [[ ${#ASSETS[@]} -ne 2 ]]; then
  {
    echo "error: published release must contain exactly two assets (${EXPECTED} and ${EXPECTED_CHECKSUM}); found ${#ASSETS[@]}:"
    printf '  %q\n' "${ASSETS[@]}"
  } >&2
  exit 1
fi

if [[ ( "${ASSETS[0]}" == "${EXPECTED}" && "${ASSETS[1]}" == "${EXPECTED_CHECKSUM}" ) \
   || ( "${ASSETS[0]}" == "${EXPECTED_CHECKSUM}" && "${ASSETS[1]}" == "${EXPECTED}" ) ]]; then
  echo "verified published asset inventory: ${EXPECTED}, ${EXPECTED_CHECKSUM}"
else
  {
    echo "error: published assets do not match required pair (${EXPECTED} and ${EXPECTED_CHECKSUM}); found:"
    printf '  %q\n' "${ASSETS[@]}"
  } >&2
  exit 1
fi
