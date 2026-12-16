#!/usr/bin/env bash
# Publish only a verified draft. Failed uploads remain drafts and can be retried;
# an already-public release is immutable and must never be clobbered by a rerun.
# Once this script undrafts a release, a failed public download check returns it
# to draft. Otherwise /releases/latest would offer a release whose bytes did not
# match the built DMG. Replacing an already-public release (DEVTYPE_ALLOW_REPUBLISH)
# does not re-draft: that release was public before this script ran.
#
# DEVTYPE_ALLOW_REPUBLISH=1 is the one deliberate exception, for a hot patch that has to
# keep its version. It replaces the notes and the DMG on an already-public release and
# runs the same download-and-compare verification. It is off by default and says loudly
# what it is doing, because everyone who already downloaded that version ends up with
# different bytes under the same version string — the build number is the only tell.
# Usage: GH_REPO=owner/repo Scripts/publish-release.sh <tag> <dist-dir>
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
die() { echo "error: $*" >&2; exit 1; }
[[ $# -eq 2 ]] || die "usage: $0 <vMAJOR.MINOR.PATCH> <dist-dir>"
TAG="$1"
DIST="$2"
[[ -n "${GH_REPO:-}" ]] || die "GH_REPO must identify the publication repository"
"${ROOT}/Scripts/release-preflight.sh" "${TAG}"
SELECTION="$("${ROOT}/Scripts/select-release-dmg.sh" "${DIST}" "${TAG#v}")"
LOCAL_DMG="$(sed -n 's/^dmg_path=//p' <<<"${SELECTION}")"
EXPECTED_DMG="DevType-${TAG#v}.dmg"
EXPECTED_CHECKSUM="${EXPECTED_DMG}.sha256"
EXPECTED_CLAIMS="devtype-claims.json"
EXPECTED_CLAIMS_CHECKSUM="${EXPECTED_CLAIMS}.sha256"
EXPECTED_CAPABILITIES="devtype-capabilities.json"
EXPECTED_CAPABILITIES_CHECKSUM="${EXPECTED_CAPABILITIES}.sha256"
EXPECTED_BENCHMARK_REPORT="benchmark-report.json"
EXPECTED_BENCHMARK_REPORT_CHECKSUM="${EXPECTED_BENCHMARK_REPORT}.sha256"
EXPECTED_BENCHMARK="macos-text-replacement-baseline.json"
EXPECTED_RESOURCE_SOAK="resource-soak-report.json"
EXPECTED_AI_EVAL_SCORECARD="ai-eval-scorecard.json"
DIST_DIR="$(dirname "${LOCAL_DMG}")"
LOCAL_CHECKSUM="${DIST_DIR}/${EXPECTED_CHECKSUM}"
SOURCE_CLAIMS="${ROOT}/docs/benchmarks/${EXPECTED_CLAIMS}"
SOURCE_CAPABILITIES="${ROOT}/docs/capabilities.json"
LOCAL_CLAIMS="${DIST_DIR}/${EXPECTED_CLAIMS}"
LOCAL_CLAIMS_CHECKSUM="${DIST_DIR}/${EXPECTED_CLAIMS_CHECKSUM}"
LOCAL_CAPABILITIES="${DIST_DIR}/${EXPECTED_CAPABILITIES}"
LOCAL_CAPABILITIES_CHECKSUM="${DIST_DIR}/${EXPECTED_CAPABILITIES_CHECKSUM}"
LOCAL_BENCHMARK_REPORT="${DIST_DIR}/${EXPECTED_BENCHMARK_REPORT}"
LOCAL_BENCHMARK_REPORT_CHECKSUM="${DIST_DIR}/${EXPECTED_BENCHMARK_REPORT_CHECKSUM}"
LOCAL_BENCHMARK="${DIST_DIR}/${EXPECTED_BENCHMARK}"
LOCAL_RESOURCE_SOAK="${DIST_DIR}/${EXPECTED_RESOURCE_SOAK}"
LOCAL_AI_EVAL_SCORECARD="${DIST_DIR}/${EXPECTED_AI_EVAL_SCORECARD}"
HAS_BENCHMARK_REPORT=0
if [[ -f "${LOCAL_BENCHMARK_REPORT}" ]]; then
  [[ -s "${LOCAL_BENCHMARK_REPORT}" ]] || die "benchmark report file is empty: ${LOCAL_BENCHMARK_REPORT}"
  HAS_BENCHMARK_REPORT=1
fi
HAS_BENCHMARK=0
if [[ -f "${LOCAL_BENCHMARK}" ]]; then
  [[ -s "${LOCAL_BENCHMARK}" ]] || die "benchmark file is empty: ${LOCAL_BENCHMARK}"
  HAS_BENCHMARK=1
fi
HAS_RESOURCE_SOAK=0
if [[ -f "${LOCAL_RESOURCE_SOAK}" ]]; then
  [[ -s "${LOCAL_RESOURCE_SOAK}" ]] || die "resource soak report is empty: ${LOCAL_RESOURCE_SOAK}"
  HAS_RESOURCE_SOAK=1
fi
HAS_AI_EVAL_SCORECARD=0
if [[ -f "${LOCAL_AI_EVAL_SCORECARD}" ]]; then
  [[ -s "${LOCAL_AI_EVAL_SCORECARD}" ]] || die "AI eval scorecard file is empty: ${LOCAL_AI_EVAL_SCORECARD}"
  HAS_AI_EVAL_SCORECARD=1
fi
NOTES="${ROOT}/docs/releases/${TAG}.md"
HEAD_COMMIT="$(git -C "${ROOT}" rev-parse HEAD)"
[[ -s "${SOURCE_CLAIMS}" ]] || die "claims contract is missing or empty: ${SOURCE_CLAIMS}"
[[ -s "${SOURCE_CAPABILITIES}" ]] || die "capabilities manifest is missing or empty: ${SOURCE_CAPABILITIES}"

stage_contract_asset() {
  local src="$1"
  local dest_name="$2"
  local dest_path="${DIST_DIR}/${dest_name}"
  local checksum_path="${dest_path}.sha256"
  if [[ ! -f "${dest_path}" ]]; then
    cp "${src}" "${dest_path}"
  else
    cmp -s "${src}" "${dest_path}" || die "staged ${dest_name} differs from ${src}"
  fi
  if [[ ! -f "${checksum_path}" ]]; then
    (cd "${DIST_DIR}" && shasum -a 256 "${dest_name}" > "${dest_name}.sha256")
  fi
}

stage_contract_asset "${SOURCE_CLAIMS}" "${EXPECTED_CLAIMS}"
stage_contract_asset "${SOURCE_CAPABILITIES}" "${EXPECTED_CAPABILITIES}"
if [[ "${HAS_BENCHMARK_REPORT}" -eq 1 && ! -f "${LOCAL_BENCHMARK_REPORT_CHECKSUM}" ]]; then
  (cd "${DIST_DIR}" && shasum -a 256 "${EXPECTED_BENCHMARK_REPORT}" > "${EXPECTED_BENCHMARK_REPORT_CHECKSUM}")
fi

verify_checksum_pair() {
  local dir="$1"
  local dmg_name="$2"
  local checksum_name="$3"
  local checksum_path="${dir}/${checksum_name}"
  [[ -s "${checksum_path}" ]] || die "checksum file is missing or empty: ${checksum_path}"
  local expected_line
  expected_line="$(cd "${dir}" && shasum -a 256 "${dmg_name}")"
  local line_count=0 line first_line=""
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line_count=$((line_count + 1))
    if [[ "${line_count}" -eq 1 ]]; then
      first_line="${line}"
    fi
  done < "${checksum_path}"
  [[ "${line_count}" -eq 1 && "${first_line}" == "${expected_line}" ]] \
    || die "checksum file ${checksum_name} does not match ${dmg_name}"
  (
    cd "${dir}"
    shasum -a 256 -c "${checksum_name}" >/dev/null
  ) || die "shasum verification failed for ${checksum_name}"
}
verify_checksum_pair "${DIST_DIR}" "${EXPECTED_DMG}" "${EXPECTED_CHECKSUM}"
verify_checksum_pair "${DIST_DIR}" "${EXPECTED_CLAIMS}" "${EXPECTED_CLAIMS_CHECKSUM}"
verify_checksum_pair "${DIST_DIR}" "${EXPECTED_CAPABILITIES}" "${EXPECTED_CAPABILITIES_CHECKSUM}"
if [[ "${HAS_BENCHMARK_REPORT}" -eq 1 ]]; then
  verify_checksum_pair "${DIST_DIR}" "${EXPECTED_BENCHMARK_REPORT}" "${EXPECTED_BENCHMARK_REPORT_CHECKSUM}"
fi

verify_remote_tag() {
  local refs="" remote_commit attempt
  for attempt in 1 2 3 4 5; do
    if refs="$(git -C "${ROOT}" ls-remote --exit-code origin "refs/tags/${TAG}" "refs/tags/${TAG}^{}" 2>/dev/null)"; then
      break
    fi
    [[ "${attempt}" -lt 5 ]] || die "cannot resolve remote tag ${TAG} after bounded retries"
    sleep "$((attempt * 2))"
  done
  # Annotated tags peel to commits; lightweight tags already name the commit.
  remote_commit="$(awk -v tag="refs/tags/${TAG}" '
    $2 == tag { direct = $1 }
    $2 == tag "^{}" { peeled = $1 }
    END { print (peeled != "" ? peeled : direct) }
  ' <<<"${refs}")"
  [[ "${remote_commit}" == "${HEAD_COMMIT}" ]] \
    || die "remote tag ${TAG} does not match checkout ${HEAD_COMMIT}"
}
verify_remote_tag

# The Release workflow publishes on tag push and calls this same script. Running it by hand
# while that workflow is in flight puts two publishers on one immutable release. The
# already-published check below is the backstop, but it only fires *after* a draft has been
# created and a DMG uploaded — and whichever publisher loses the race dies with a confusing
# "already published" error on a release that is actually fine.
#
# Refuse early instead. Deliberately fail-open: a queued/in_progress run we can positively see
# blocks, and anything else (no gh, no network, an unparseable answer) warns and proceeds,
# because a guard that cannot read the truth must not be the thing that stops a release.
concurrent_release_run() {
  [[ -z "${GITHUB_ACTIONS:-}" ]] || return 1          # we ARE the workflow
  [[ "${DEVTYPE_ALLOW_CONCURRENT_PUBLISH:-0}" != "1" ]] || return 1
  local runs
  runs="$(gh run list --repo "${GH_REPO}" --workflow Release --branch "${TAG}" \
            --json status --jq '.[].status' 2>/dev/null)" || {
    echo "warning: could not check for an in-flight Release workflow — proceeding" >&2
    return 1
  }
  grep -qE '^(queued|in_progress|waiting|requested|pending)$' <<<"${runs}"
}
# Called only on the paths that are about to *mutate* the release. An already-published tag
# must still refuse with its own clearer error, and must still do so having made nothing but
# read-only API calls — `test_published_release_is_never_overwritten` pins that.
require_no_concurrent_release_run() {
  concurrent_release_run || return 0
  die "a Release workflow run for ${TAG} is already in flight — it publishes this tag itself.
       Wait for it, or set DEVTYPE_ALLOW_CONCURRENT_PUBLISH=1 to publish by hand anyway."
}

VERIFY_DIR="$(mktemp -d "${TMPDIR:-/tmp}/devtype-release-verify.XXXXXX")"
trap 'rm -rf "${VERIFY_DIR}"' EXIT

# Enumerate all pages, including drafts. API/auth failures must not be interpreted
# as an absent release; a capped list could miss an existing published version.
REPUBLISH=0
gh api --paginate "repos/${GH_REPO}/releases?per_page=100" \
  --jq ".[] | select(.tag_name == \"${TAG}\") | .draft" > "${VERIFY_DIR}/draft-state"
case "$(cat "${VERIFY_DIR}/draft-state")" in
  '')
    require_no_concurrent_release_run
    gh release create "${TAG}" --draft --verify-tag --target "${HEAD_COMMIT}" \
      --title "DevType ${TAG}" --notes-file "${NOTES}"
    ;;
  true)
    require_no_concurrent_release_run
    gh release edit "${TAG}" --verify-tag --title "DevType ${TAG}" \
      --notes-file "${NOTES}" --prerelease=false
    ;;
  false)
    # Fail closed: a rerun, a retry, or a second publisher must still bounce off a public
    # release. Only an explicit opt-in gets past, and only after the same concurrency guard.
    [[ "${DEVTYPE_ALLOW_REPUBLISH:-0}" == "1" ]] \
      || die "${TAG} is already published; refusing to overwrite public release assets or notes.
       Set DEVTYPE_ALLOW_REPUBLISH=1 to replace its notes, DMG, and checksum on purpose."
    require_no_concurrent_release_run
    REPUBLISH=1
    echo "warning: DEVTYPE_ALLOW_REPUBLISH=1 — replacing the published ${TAG} release" >&2
    echo "warning: anyone who already downloaded ${EXPECTED_DMG} now has different bytes under the same version" >&2
    gh release edit "${TAG}" --verify-tag --title "DevType ${TAG}" \
      --notes-file "${NOTES}" --prerelease=false
    ;;
  *) die "ambiguous release state for ${TAG}" ;;
esac

UPLOAD_FILES=(
  "${LOCAL_DMG}"
  "${LOCAL_CHECKSUM}"
  "${LOCAL_CLAIMS}"
  "${LOCAL_CLAIMS_CHECKSUM}"
  "${LOCAL_CAPABILITIES}"
  "${LOCAL_CAPABILITIES_CHECKSUM}"
)
if [[ "${HAS_BENCHMARK_REPORT}" -eq 1 ]]; then
  UPLOAD_FILES+=("${LOCAL_BENCHMARK_REPORT}" "${LOCAL_BENCHMARK_REPORT_CHECKSUM}")
fi
if [[ "${HAS_BENCHMARK}" -eq 1 ]]; then
  UPLOAD_FILES+=("${LOCAL_BENCHMARK}")
fi
if [[ "${HAS_RESOURCE_SOAK}" -eq 1 ]]; then
  UPLOAD_FILES+=("${LOCAL_RESOURCE_SOAK}")
fi
if [[ "${HAS_AI_EVAL_SCORECARD}" -eq 1 ]]; then
  UPLOAD_FILES+=("${LOCAL_AI_EVAL_SCORECARD}")
fi

uploaded=0
for attempt in 1 2 3 4 5; do
  if gh release upload "${TAG}" "${UPLOAD_FILES[@]}" --clobber; then
    uploaded=1
    break
  fi
  [[ "${attempt}" -lt 5 ]] || break
  sleep "$((attempt * 2))"
done
[[ "${uploaded}" -eq 1 ]] || die "could not upload ${UPLOAD_FILES[*]} after bounded retries"

download_release_asset() {
  local asset_name="$1"
  local downloaded=0 attempt
  for attempt in 1 2 3 4 5; do
    if gh release download "${TAG}" --pattern "${asset_name}" --dir "${VERIFY_DIR}" --clobber; then
      downloaded=1
      break
    fi
    [[ "${attempt}" -lt 5 ]] || break
    sleep "$((attempt * 2))"
  done
  [[ "${downloaded}" -eq 1 ]] || die "could not download ${asset_name} after bounded retries"
}

verify_release() {
  local expected_draft="$1" attempt view_ok=0
  for attempt in 1 2 3 4 5; do
    if gh release view "${TAG}" --json tagName,name,isDraft,isPrerelease,body,assets \
      > "${VERIFY_DIR}/release.json"; then
      view_ok=1
      break
    fi
    [[ "${attempt}" -lt 5 ]] || break
    sleep "$((attempt * 2))"
  done
  [[ "${view_ok}" -eq 1 ]] || die "could not retrieve release metadata for ${TAG} after bounded retries"
  # JSON parsing preserves trailing newlines and rejects missing/null booleans.
  # Shell command substitution silently strips newlines from both note bodies.
  python3 - "${VERIFY_DIR}/release.json" "${NOTES}" "${TAG}" "${expected_draft}" \
    > "${VERIFY_DIR}/asset-names.txt" <<'PY'
import json
from pathlib import Path
import sys

metadata_path, notes_path, tag, draft = sys.argv[1:]
metadata = json.loads(Path(metadata_path).read_text())
def require(condition, message):
    if not condition:
        sys.exit("error: " + message)
require(metadata.get("tagName") == tag, "release tag mismatch")
require(metadata.get("name") == "DevType " + tag, "release title mismatch")
require(metadata.get("isDraft") is (draft == "true"), "unexpected release draft state")
require(metadata.get("isPrerelease") is False, "unexpected prerelease state")
body = metadata.get("body")
require(isinstance(body, str) and body.encode("utf-8") == Path(notes_path).read_bytes(),
        "release body differs from curated notes")
assets = metadata.get("assets")
require(isinstance(assets, list), "release assets unavailable")
for asset in assets:
    require(isinstance(asset, dict) and isinstance(asset.get("name"), str), "invalid asset metadata")
    print(asset["name"])
PY
  ASSET_VERIFY_FLAGS=()
  if [[ "${HAS_BENCHMARK_REPORT}" -eq 1 ]]; then
    ASSET_VERIFY_FLAGS+=(--with-benchmark-report)
  fi
  if [[ "${HAS_BENCHMARK}" -eq 1 ]]; then
    ASSET_VERIFY_FLAGS+=(--with-benchmark)
  fi
  if [[ "${HAS_RESOURCE_SOAK}" -eq 1 ]]; then
    ASSET_VERIFY_FLAGS+=(--with-resource-soak)
  fi
  if [[ "${HAS_AI_EVAL_SCORECARD}" -eq 1 ]]; then
    ASSET_VERIFY_FLAGS+=(--with-ai-eval-scorecard)
  fi
  if [[ ${#ASSET_VERIFY_FLAGS[@]} -gt 0 ]]; then
    "${ROOT}/Scripts/verify-release-asset-list.sh" "${EXPECTED_DMG}" "${ASSET_VERIFY_FLAGS[@]}" < "${VERIFY_DIR}/asset-names.txt"
  else
    "${ROOT}/Scripts/verify-release-asset-list.sh" "${EXPECTED_DMG}" < "${VERIFY_DIR}/asset-names.txt"
  fi

  rm -f \
    "${VERIFY_DIR}/${EXPECTED_DMG}" \
    "${VERIFY_DIR}/${EXPECTED_CHECKSUM}" \
    "${VERIFY_DIR}/${EXPECTED_CLAIMS}" \
    "${VERIFY_DIR}/${EXPECTED_CLAIMS_CHECKSUM}" \
    "${VERIFY_DIR}/${EXPECTED_CAPABILITIES}" \
    "${VERIFY_DIR}/${EXPECTED_CAPABILITIES_CHECKSUM}" \
    "${VERIFY_DIR}/${EXPECTED_BENCHMARK_REPORT}" \
    "${VERIFY_DIR}/${EXPECTED_BENCHMARK_REPORT_CHECKSUM}" \
    "${VERIFY_DIR}/${EXPECTED_BENCHMARK}" \
    "${VERIFY_DIR}/${EXPECTED_RESOURCE_SOAK}" \
    "${VERIFY_DIR}/${EXPECTED_AI_EVAL_SCORECARD}"
  download_release_asset "${EXPECTED_DMG}"
  download_release_asset "${EXPECTED_CHECKSUM}"
  download_release_asset "${EXPECTED_CLAIMS}"
  download_release_asset "${EXPECTED_CLAIMS_CHECKSUM}"
  download_release_asset "${EXPECTED_CAPABILITIES}"
  download_release_asset "${EXPECTED_CAPABILITIES_CHECKSUM}"
  if [[ "${HAS_BENCHMARK_REPORT}" -eq 1 ]]; then
    download_release_asset "${EXPECTED_BENCHMARK_REPORT}"
    download_release_asset "${EXPECTED_BENCHMARK_REPORT_CHECKSUM}"
    cmp -s "${LOCAL_BENCHMARK_REPORT}" "${VERIFY_DIR}/${EXPECTED_BENCHMARK_REPORT}" \
      || die "uploaded benchmark report JSON differs from the locally verified artifact"
    cmp -s "${LOCAL_BENCHMARK_REPORT_CHECKSUM}" "${VERIFY_DIR}/${EXPECTED_BENCHMARK_REPORT_CHECKSUM}" \
      || die "uploaded benchmark report checksum differs from the locally verified checksum"
    verify_checksum_pair "${VERIFY_DIR}" "${EXPECTED_BENCHMARK_REPORT}" "${EXPECTED_BENCHMARK_REPORT_CHECKSUM}"
  fi
  if [[ "${HAS_BENCHMARK}" -eq 1 ]]; then
    download_release_asset "${EXPECTED_BENCHMARK}"
    cmp -s "${LOCAL_BENCHMARK}" "${VERIFY_DIR}/${EXPECTED_BENCHMARK}" \
      || die "uploaded benchmark JSON differs from the locally verified artifact"
  fi
  if [[ "${HAS_RESOURCE_SOAK}" -eq 1 ]]; then
    download_release_asset "${EXPECTED_RESOURCE_SOAK}"
    cmp -s "${LOCAL_RESOURCE_SOAK}" "${VERIFY_DIR}/${EXPECTED_RESOURCE_SOAK}" \
      || die "uploaded resource soak report differs from the locally verified artifact"
  fi
  if [[ "${HAS_AI_EVAL_SCORECARD}" -eq 1 ]]; then
    download_release_asset "${EXPECTED_AI_EVAL_SCORECARD}"
    cmp -s "${LOCAL_AI_EVAL_SCORECARD}" "${VERIFY_DIR}/${EXPECTED_AI_EVAL_SCORECARD}" \
      || die "uploaded AI eval scorecard JSON differs from the locally verified artifact"
  fi
  "${ROOT}/Scripts/select-release-dmg.sh" "${VERIFY_DIR}" "${TAG#v}" >/dev/null
  cmp -s "${LOCAL_DMG}" "${VERIFY_DIR}/${EXPECTED_DMG}" \
    || die "uploaded DMG differs from the locally built artifact"
  cmp -s "${LOCAL_CHECKSUM}" "${VERIFY_DIR}/${EXPECTED_CHECKSUM}" \
    || die "uploaded checksum differs from the locally generated checksum"
  cmp -s "${LOCAL_CLAIMS}" "${VERIFY_DIR}/${EXPECTED_CLAIMS}" \
    || die "uploaded claims JSON differs from ${LOCAL_CLAIMS}"
  cmp -s "${LOCAL_CLAIMS_CHECKSUM}" "${VERIFY_DIR}/${EXPECTED_CLAIMS_CHECKSUM}" \
    || die "uploaded claims checksum differs from ${LOCAL_CLAIMS_CHECKSUM}"
  cmp -s "${LOCAL_CAPABILITIES}" "${VERIFY_DIR}/${EXPECTED_CAPABILITIES}" \
    || die "uploaded capabilities JSON differs from ${LOCAL_CAPABILITIES}"
  cmp -s "${LOCAL_CAPABILITIES_CHECKSUM}" "${VERIFY_DIR}/${EXPECTED_CAPABILITIES_CHECKSUM}" \
    || die "uploaded capabilities checksum differs from ${LOCAL_CAPABILITIES_CHECKSUM}"
  verify_checksum_pair "${VERIFY_DIR}" "${EXPECTED_DMG}" "${EXPECTED_CHECKSUM}"
  verify_checksum_pair "${VERIFY_DIR}" "${EXPECTED_CLAIMS}" "${EXPECTED_CLAIMS_CHECKSUM}"
  verify_checksum_pair "${VERIFY_DIR}" "${EXPECTED_CAPABILITIES}" "${EXPECTED_CAPABILITIES_CHECKSUM}"
}

if [[ "${REPUBLISH}" -eq 1 ]]; then
  # The release was public the whole way through: there is no draft state to check and
  # nothing to undraft. The public verification is the same one the normal path ends on,
  # so a replacement that did not land still fails here rather than reporting success.
  verify_remote_tag
  verify_release false
else
  verify_release true
  verify_remote_tag
  undraft_ok=0
  for attempt in 1 2 3 4 5; do
    if gh release edit "${TAG}" --draft=false --verify-tag; then
      undraft_ok=1
      break
    fi
    [[ "${attempt}" -lt 5 ]] || break
    sleep "$((attempt * 2))"
  done
  [[ "${undraft_ok}" -eq 1 ]] || die "could not undraft release ${TAG} after bounded retries"
  # verify_release exits on failure. Run it in a subshell so this script can
  # put the release back into draft before giving up. `die` inside the
  # subshell does not exit this process.
  if ! ( verify_release false ); then
    echo "error: public verification of ${TAG} failed; returning the release to draft" >&2
    redrafted=0
    for attempt in 1 2 3 4 5; do
      if gh release edit "${TAG}" --draft=true --verify-tag; then
        redrafted=1
        break
      fi
      [[ "${attempt}" -lt 5 ]] || break
      sleep "$((attempt * 2))"
    done
    if [[ "${redrafted}" -eq 1 ]]; then
      die "public verification of ${TAG} failed; the release is a draft again and is not offered"
    fi
    die "public verification of ${TAG} failed and the release could not be returned to draft; delete or re-draft it by hand so clients are not offered it"
  fi
fi
echo "verified GitHub release ${TAG}: curated notes, ${EXPECTED_DMG}, ${EXPECTED_CHECKSUM}, and ${EXPECTED_CLAIMS} match"
