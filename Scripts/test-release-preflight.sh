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
  local next_json="${2:-null}"
  cat > "${REPO}/docs/benchmarks/devtype-claims.json" <<JSON
{
  "schemaVersion": 2,
  "publishedVersion": "${tag#v}",
  "nextVersion": ${next_json},
  "tag": "${tag}",
  "commit": "0123456789abcdef0123456789abcdef01234567",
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
      "gitSha": "0123456789abcdef0123456789abcdef01234567",
      "executedTests": 1,
      "suites": ["AuditBenchmarkTests"],
      "reportSha256": "1111111111111111111111111111111111111111111111111111111111111111",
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

printf '%s\n' '# DevType v0.1.0' > "${REPO}/docs/releases/v0.1.0.md"
write_claims v0.1.0
git -C "${REPO}" add docs Sources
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
printf '%s\n' '# DevType v0.2.0' > "${REPO}/docs/releases/v0.2.0.md"
write_claims v0.2.0
git -C "${REPO}" add Sources docs
git -C "${REPO}" commit -q -m 'test: tracing defaulted on'
git -C "${REPO}" tag -f v0.2.0 >/dev/null 2>&1
expect_fail "release refused while voice tracing defaults on" v0.2.0 "${REPO}"

printf '%s\n' '    public static let voiceTracingDefaultsOn = false' > "${VOICE_DIR}/VoicePreferences.swift"
git -C "${REPO}" add Sources
git -C "${REPO}" commit -q --amend --no-edit
git -C "${REPO}" tag -f v0.2.0 >/dev/null 2>&1
expect_ok "release allowed once voice tracing defaults off" v0.2.0 "${REPO}"

printf '%s' '# DevType v0.3.0' > "${REPO}/docs/releases/v0.3.0.md"
write_claims v0.3.0
git -C "${REPO}" add docs
git -C "${REPO}" commit -q -m 'test: notes without terminating newline'
git -C "${REPO}" tag v0.3.0
expect_fail "notes without a terminating newline rejected" v0.3.0 "${REPO}"

printf '%s\n' '# DevType v0.4.0' > "${REPO}/docs/releases/v0.4.0.md"
write_claims v0.3.0
git -C "${REPO}" add docs
git -C "${REPO}" commit -q -m 'test: stale claims tag'
git -C "${REPO}" tag v0.4.0
expect_fail "claims JSON with mismatched release tag rejected" v0.4.0 "${REPO}"

harness_summary "release preflight"
