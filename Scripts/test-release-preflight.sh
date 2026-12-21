#!/usr/bin/env bash
# Regression tests for Scripts/release-preflight.sh.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/devtype-release-preflight.XXXXXX")"
trap 'rm -rf "${TMP_ROOT}"' EXIT

# shellcheck source=Scripts/lib-shell-test-harness.sh
source "${ROOT}/Scripts/lib-shell-test-harness.sh"
harness_subject "${ROOT}/Scripts/release-preflight.sh" "${TMP_ROOT}"

REPO="${TMP_ROOT}/repo"
mkdir -p "${REPO}/docs/releases" "${REPO}/docs/benchmarks" "${REPO}/Sources/ExpanderEngine/AI"
git -C "${REPO}" init -q
git -C "${REPO}" config user.email test@example.com
git -C "${REPO}" config user.name "DevType Release Test"
cat > "${REPO}/Sources/ExpanderEngine/AI/AITransformKind.swift" <<'SWIFT'
public enum AITransformKind {
    public var requiresModel: Bool {
        switch self {
        case .removeMarkdown:
            return false
        case .proofread:
            return true
        }
    }
}
SWIFT

write_claims() {
  local tag="$1"
  local git_sha="$2"
  local next_json="${3:-null}"
  cat > "${REPO}/docs/benchmarks/benchmark-report.json" <<JSON
{
  "schema_version": 1,
  "generated_at": "2026-10-14T00:00:00Z",
  "git_sha": "${git_sha}",
  "configuration": "release",
  "executed_tests": 1,
  "suites": ["AuditBenchmarkTests"],
  "metrics": {
    "p3_matcher_20k_keystrokes": {
      "suite": "AuditBenchmarkTests",
      "label": "P3 matcher x20k keystrokes (longest 61)",
      "measured_ms": 1.69,
      "ceiling_ms": 40
    }
  }
}
JSON
  local report_sha
  report_sha="$(python3 -c 'import hashlib, pathlib, sys; print(hashlib.sha256(pathlib.Path(sys.argv[1]).read_bytes()).hexdigest())' "${REPO}/docs/benchmarks/benchmark-report.json")"
  cat > "${REPO}/docs/benchmarks/devtype-claims.json" <<JSON
{
  "schemaVersion": 2,
  "publishedVersion": "${tag#v}",
  "nextVersion": ${next_json},
  "tag": "${tag}",
  "commit": "${git_sha}",
  "generatedAt": "2026-10-14T00:00:00Z",
  "minMacOS": "14.0",
  "aiModelMinMacOS": "26.0",
  "capabilities": {
    "localTransforms": ["removeMarkdown"],
    "modelTransforms": ["proofread"],
    "totalTransforms": 2,
    "localTransformCount": 1,
    "modelTransformCount": 1,
    "requiresModelSource": "Sources/ExpanderEngine/AI/AITransformKind.swift"
  },
  "measurementCoverage": {
    "microbenchmarks": { "measured": true, "source": "Scripts/run-benchmarks.sh", "notes": "Release XCTest microbenchmarks." },
    "endToEndExpansionLatency": { "measured": false, "source": null, "notes": "Unmeasured in fixture." },
    "memoryRss": { "measured": false, "source": null, "notes": "Unmeasured in fixture." },
    "aiLatencyQuality": { "measured": false, "source": null, "notes": "Unmeasured in fixture." },
    "dictationLatency": { "measured": false, "source": null, "notes": "Unmeasured in fixture." }
  },
  "retiredClaimPatterns": [
    {
      "id": "unmeasured-microseconds",
      "pattern": "\\\\bin microseconds\\\\b",
      "flags": "i",
      "domain": "microbenchmarks",
      "reason": "Unmeasured latency claim"
    }
  ],
  "benchmarks": {
    "configuration": "release",
    "recordedDate": "2026-10-14",
    "source": "Tests/ExpanderEngineTests/AuditBenchmarkTests.swift",
    "provenance": {
      "gitSha": "${git_sha}",
      "executedTests": 1,
      "suites": ["AuditBenchmarkTests"],
      "reportSha256": "${report_sha}",
      "recordedAt": "2026-10-14T00:00:00Z"
    },
    "metrics": {
      "p3_matcher_20k_keystrokes": {
        "label": "P3 matcher x20k keystrokes (longest 61)",
        "measuredMs": 1.69,
        "ceilingMs": 40,
        "unit": "ms",
        "method": "min-of-5"
      }
    }
  }
}
JSON
}

git -C "${REPO}" add Sources
git -C "${REPO}" commit -q -m 'test: initial code commit'
BASE_SHA="$(git -C "${REPO}" rev-parse HEAD)"

printf '%s\n' '# DevType v0.1.0' > "${REPO}/docs/releases/v0.1.0.md"
write_claims v0.1.0 "${BASE_SHA}"
git -C "${REPO}" add docs
git -C "${REPO}" commit -q -m 'test: release preflight fixture'
git -C "${REPO}" tag v0.1.0

expect_ok "clean checkout with exact tag and notes" v0.1.0 "${REPO}"
expect_fail "non-SemVer tag rejected" v0.1 "${REPO}"
expect_fail "missing tag rejected" v0.1.1 "${REPO}"

printf '%s\n' 'uncommitted' > "${REPO}/untracked.txt"
expect_fail "untracked worktree change rejected" v0.1.0 "${REPO}"
rm -f "${REPO}/untracked.txt"

printf '%s\n' 'changed' >> "${REPO}/docs/releases/v0.1.0.md"
expect_fail "tracked worktree change rejected" v0.1.0 "${REPO}"
git -C "${REPO}" checkout -- docs/releases/v0.1.0.md

git -C "${REPO}" checkout -q --detach HEAD
git -C "${REPO}" commit --allow-empty -q -m 'test: move checkout away from tag'
expect_fail "checkout not at tag rejected" v0.1.0 "${REPO}"

# The voice diagnostic trace records dictated text. Preflight must refuse a release while
# it is defaulted on, and must not object once it is off.
VOICE_DIR="${REPO}/Sources/ExpanderEngine/Voice"
mkdir -p "${VOICE_DIR}"

printf '%s\n' '    public static let voiceTracingDefaultsOn = true' > "${VOICE_DIR}/VoicePreferences.swift"
git -C "${REPO}" add Sources
git -C "${REPO}" commit -q -m 'test: tracing defaulted on'
VOICE_ON_SHA="$(git -C "${REPO}" rev-parse HEAD)"
printf '%s\n' '# DevType v0.2.0' > "${REPO}/docs/releases/v0.2.0.md"
write_claims v0.2.0 "${VOICE_ON_SHA}"
git -C "${REPO}" add docs
git -C "${REPO}" commit -q -m 'test: v0.2.0 claims with tracing on'
git -C "${REPO}" tag -f v0.2.0 >/dev/null 2>&1
expect_fail "release refused while voice tracing defaults on" v0.2.0 "${REPO}"

printf '%s\n' '    public static let voiceTracingDefaultsOn = false' > "${VOICE_DIR}/VoicePreferences.swift"
git -C "${REPO}" add Sources
git -C "${REPO}" commit -q -m 'test: tracing defaulted off'
VOICE_OFF_SHA="$(git -C "${REPO}" rev-parse HEAD)"
write_claims v0.2.0 "${VOICE_OFF_SHA}"
git -C "${REPO}" add docs
git -C "${REPO}" commit -q -m 'test: refresh v0.2.0 claims after turning tracing off'
git -C "${REPO}" tag -f v0.2.0 >/dev/null 2>&1
expect_ok "release allowed once voice tracing defaults off" v0.2.0 "${REPO}"

printf '%s' '# DevType v0.3.0' > "${REPO}/docs/releases/v0.3.0.md"
write_claims v0.3.0 "${VOICE_OFF_SHA}"
git -C "${REPO}" add docs
git -C "${REPO}" commit -q -m 'test: notes without terminating newline'
git -C "${REPO}" tag v0.3.0
expect_fail "notes without a terminating newline rejected" v0.3.0 "${REPO}"

printf '%s\n' '# DevType v0.4.0' > "${REPO}/docs/releases/v0.4.0.md"
write_claims v0.3.0 "${VOICE_OFF_SHA}"
git -C "${REPO}" add docs
git -C "${REPO}" commit -q -m 'test: stale claims tag'
git -C "${REPO}" tag v0.4.0
expect_fail "claims JSON with mismatched release tag rejected" v0.4.0 "${REPO}"

# Missing benchmark-report.json must fail closed.
printf '%s\n' '# DevType v0.5.0' > "${REPO}/docs/releases/v0.5.0.md"
write_claims v0.5.0 "${VOICE_OFF_SHA}"
rm -f "${REPO}/docs/benchmarks/benchmark-report.json"
git -C "${REPO}" add -A docs
git -C "${REPO}" commit -q -m 'test: missing benchmark report'
git -C "${REPO}" tag v0.5.0
expect_fail "missing benchmark-report.json rejected" v0.5.0 "${REPO}"

# Mismatched reportSha256 must fail closed.
printf '%s\n' '# DevType v0.6.0' > "${REPO}/docs/releases/v0.6.0.md"
write_claims v0.6.0 "${VOICE_OFF_SHA}"
printf '%s\n' '{"configuration":"release","tampered":true}' > "${REPO}/docs/benchmarks/benchmark-report.json"
git -C "${REPO}" add docs
git -C "${REPO}" commit -q -m 'test: tampered benchmark report'
git -C "${REPO}" tag v0.6.0
expect_fail "mismatched reportSha256 rejected" v0.6.0 "${REPO}"

# Code edits after provenance.gitSha must fail closed.
printf '%s\n' '# DevType v0.7.0' > "${REPO}/docs/releases/v0.7.0.md"
write_claims v0.7.0 "${VOICE_OFF_SHA}"
printf '%s\n' '// post-benchmark code change' >> "${VOICE_DIR}/VoicePreferences.swift"
git -C "${REPO}" add Sources docs
git -C "${REPO}" commit -q -m 'test: code changed after provenance gitSha'
git -C "${REPO}" tag v0.7.0
expect_fail "code edits after provenance.gitSha rejected" v0.7.0 "${REPO}"

harness_summary "release preflight"
