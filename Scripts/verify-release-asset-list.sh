#!/usr/bin/env bash
# Verify that a published GitHub release contains exactly the intended DMG,
# its companion SHA-256 checksum file, and devtype-claims.json.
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
EXPECTED_CLAIMS="devtype-claims.json"

# bash 3.2 (system /bin/bash) has no mapfile — collect via read loop.
ASSETS=()
while IFS= read -r asset || [[ -n "${asset}" ]]; do
  ASSETS+=("${asset}")
done

if [[ ${#ASSETS[@]} -eq 0 ]]; then
  die "published release has no assets; expected ${EXPECTED}, ${EXPECTED_CHECKSUM}, and ${EXPECTED_CLAIMS}"
fi

if [[ ${#ASSETS[@]} -ne 3 ]]; then
  {
    echo "error: published release must contain exactly three assets (${EXPECTED}, ${EXPECTED_CHECKSUM}, and ${EXPECTED_CLAIMS}); found ${#ASSETS[@]}:"
    printf '  %q\n' "${ASSETS[@]}"
  } >&2
  exit 1
fi

has_dmg=0
has_checksum=0
has_claims=0
for asset in "${ASSETS[@]}"; do
  case "${asset}" in
    "${EXPECTED}") has_dmg=$((has_dmg + 1)) ;;
    "${EXPECTED_CHECKSUM}") has_checksum=$((has_checksum + 1)) ;;
    "${EXPECTED_CLAIMS}") has_claims=$((has_claims + 1)) ;;
    *)
      {
        echo "error: unexpected published asset '${asset}'; expected (${EXPECTED}, ${EXPECTED_CHECKSUM}, ${EXPECTED_CLAIMS}); found:"
        printf '  %q\n' "${ASSETS[@]}"
      } >&2
      exit 1
      ;;
  esac
done

if [[ "${has_dmg}" -eq 1 && "${has_checksum}" -eq 1 && "${has_claims}" -eq 1 ]]; then
  echo "verified published asset inventory: ${EXPECTED}, ${EXPECTED_CHECKSUM}, ${EXPECTED_CLAIMS}"
else
  {
    echo "error: published assets do not match required set (${EXPECTED}, ${EXPECTED_CHECKSUM}, and ${EXPECTED_CLAIMS}); found:"
    printf '  %q\n' "${ASSETS[@]}"
  } >&2
  exit 1
fi
