#!/usr/bin/env python3
"""Exercise the real publisher against a local Git remote and a stateful gh double."""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TAG = "v0.1.4"
DMG = "DevType-0.1.4.dmg"
CHECKSUM = f"{DMG}.sha256"
CLAIMS = "devtype-claims.json"
CLAIMS_SHA = f"{CLAIMS}.sha256"
CAPS = "devtype-capabilities.json"
CAPS_SHA = f"{CAPS}.sha256"
BENCH_REPORT = "benchmark-report.json"
BENCH_REPORT_SHA = f"{BENCH_REPORT}.sha256"
BASE_ASSETS = [DMG, CHECKSUM, CLAIMS, CLAIMS_SHA, CAPS, CAPS_SHA, BENCH_REPORT, BENCH_REPORT_SHA]

GH_DOUBLE = r'''
import json, os, pathlib, sys
p = pathlib.Path(os.environ["RELEASE_TEST_STATE"])
s = json.loads(p.read_text())
a = sys.argv[1:]
s["calls"].append(a)
def finish(code=0):
    p.write_text(json.dumps(s))
    sys.exit(code)
def option(name):
    return a[a.index(name) + 1]
def fail(message):
    print(message, file=sys.stderr)
    finish(1)
mode = s["mode"]
if a[0] == "api":
    if mode == "api_failure": fail("HTTP 503: service unavailable")
    if "--paginate" not in a: fail("release inventory must be paginated")
    if mode == "malformed_state": print("null")
    elif s["exists"]: print(str(s["draft"]).lower())
elif a[:2] == ["release", "create"]:
    if "--draft" not in a or "--verify-tag" not in a: fail("unsafe creation")
    if s["exists"]: fail("release already exists")
    s.update(exists=True, draft=True, body=pathlib.Path(option("--notes-file")).read_text(), assets=[])
elif a[:2] == ["release", "edit"]:
    if "--draft=false" in a:
        if mode == "publish_failure": fail("publish failed")
        s["draft"] = False
    elif "--draft=true" in a:
        if mode == "redraft_failure": fail("could not redraft")
        s["draft"] = True
    else:
        s["body"] = pathlib.Path(option("--notes-file")).read_text()
elif a[:2] == ["release", "upload"]:
    s["uploads"] = s.get("uploads", 0) + 1
    if not s["draft"] and os.environ.get("DEVTYPE_ALLOW_REPUBLISH") != "1":
        fail("attempted to overwrite a public asset")
    if mode == "upload_failure" or (mode == "transient_upload" and s["uploads"] < 3):
        fail("upload failed")
    files = [arg for arg in a[3:] if not arg.startswith("-")]
    uploaded_map = s.get("uploaded_files", {})
    names = []
    for f in files:
        fp = pathlib.Path(f)
        names.append(fp.name)
        uploaded_map[fp.name] = fp.read_bytes().hex()
    s["assets"] = names
    s["uploaded_files"] = uploaded_map
    if mode == "reverse_asset_order":
        s["assets"] = list(reversed(s["assets"]))
    if mode == "missing_checksum_asset":
        s["assets"] = [n for n in s["assets"] if not n.endswith(".sha256")]
    if mode == "extra_asset":
        s["assets"].append("stale.zip")
elif a[:2] == ["release", "view"]:
    if mode == "view_failure": fail("metadata unavailable")
    body = s["body"]
    if mode == "body_mismatch": body += "changed"
    if mode == "body_newline": body += "\n"
    value = dict(tagName="v0.1.4", name="DevType v0.1.4", isDraft=s["draft"],
                 isPrerelease=False, body=body, assets=[dict(name=n) for n in s["assets"]])
    if mode == "wrong_tag": value["tagName"] = "v0.1.3"
    if mode == "wrong_title": value["name"] = "Wrong title"
    if mode == "prerelease": value["isPrerelease"] = True
    if mode == "null_draft": value["isDraft"] = None
    if mode == "public_during_verification": value["isDraft"] = False
    if mode == "no_assets": value["assets"] = []
    if mode == "malformed_metadata": print("not json")
    else: print(json.dumps(value))
elif a[:2] == ["run", "list"]:
    if mode == "run_list_failure": fail("gh run list unavailable")
    for status in s.get("release_runs", []): print(status)
elif a[:2] == ["release", "download"]:
    s["downloads"] += 1
    pattern = option("--pattern")
    if mode == "download_failure" or (mode == "transient_download" and s["downloads"] < 3):
        fail("download failed")
    if mode == "checksum_download_failure" and pattern.endswith(".sha256"):
        fail("checksum download failed")
    uploaded_map = s.get("uploaded_files", {})
    if pattern not in uploaded_map:
        fail(f"asset not found: {pattern}")
    data = bytes.fromhex(uploaded_map[pattern])
    if pattern.endswith(".dmg"):
        if mode == "corrupt_download" or (
                mode in ("corrupt_public_download", "redraft_failure") and not s["draft"]):
            data = b"corrupt download"
    elif pattern.endswith(".sha256"):
        if mode == "corrupt_checksum_download" or (
                mode == "corrupt_public_checksum_download" and not s["draft"]):
            data = ("0" * 64 + f"  {pattern[:-len('.sha256')]}\n").encode("utf-8")
    pathlib.Path(option("--dir"), pattern).write_bytes(data)
else:
    fail("unexpected gh command: " + repr(a))
finish()
'''


class ReleaseWorkflowTests(unittest.TestCase):
    def test_publication_depends_on_full_ci(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        release_job = workflow.split("\n  release:\n", 1)[1]
        self.assertIn("needs: [ci, baseline-benchmark, resource-soak, ai-eval]", release_job)
        self.assertIn("uses: ./.github/workflows/ci.yml", workflow)
        self.assertIn("uses: ./.github/workflows/baseline-benchmark.yml", workflow)
        self.assertIn("uses: ./.github/workflows/resource-soak.yml", workflow)
        self.assertIn("uses: ./.github/workflows/ai-eval.yml", workflow)
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        self.assertIn("workflow_call:", ci)
        # One matrix job, both images. `needs: [test]` waits for every leg, and
        # fail-fast stays off so a macOS 15 failure still reports Xcode 27.
        self.assertIn("- runner: macos-15", ci)
        self.assertIn("- runner: xcode-27", ci)
        self.assertIn("fail-fast: false", ci)
        package = ci.split("\n  package:\n", 1)[1].split("\n  lint:\n", 1)[0]
        self.assertIn("needs: [test]", package)
        # Reusable workflows inherit github.workflow from the caller. A distinct
        # group avoids cancelling/deadlocking the parent Release workflow.
        self.assertIn("group: ci-${{ github.workflow }}-${{ github.ref }}", ci)
        # Cancel only superseded PR runs so main, manual dispatch, and release calls finish.
        self.assertIn("cancel-in-progress: ${{ github.event_name == 'pull_request' }}", ci)
        self.assertNotIn("cancel-in-progress: true", ci)
        self.assertIn("cancel-in-progress: false", workflow)

    @staticmethod
    def _permissions(block, indent):
        """Scopes of the `permissions:` mapping at `indent` in a workflow block, or None."""
        found = re.search(rf"^{indent}permissions:\n((?:{indent}  .*\n)+)", block, re.M)
        return dict(re.findall(r"^\s+([a-z-]+): (\w+)", found.group(1), re.M)) if found else None

    def _jobs(self, name):
        text = (ROOT / ".github/workflows" / name).read_text()
        head, body = text.split("\njobs:\n", 1)
        parts = re.split(r"^  ([\w-]+):\n", body, flags=re.M)[1:]
        return self._permissions(head, "") or {}, dict(zip(parts[::2], parts[1::2]))

    def test_called_workflows_never_ask_for_more_than_their_caller_allows(self):
        """GitHub refuses to start a workflow when a called job requests more than its caller
        allows, even a job whose `if` would skip it. That stopped the first v1.5.0 release run."""
        rank = {"none": 0, "read": 1, "write": 2}
        checked = []

        def check(name, allowed, trail):
            default, jobs = self._jobs(name)
            for job, body in jobs.items():
                asked = self._permissions(body, "    ")
                asked = default if asked is None else asked
                if allowed is not None:
                    for scope, level in asked.items():
                        self.assertLessEqual(
                            rank[level], rank[allowed.get(scope, "none")],
                            f"{trail}{name}: job '{job}' asks for {scope}: {level}",
                        )
                    checked.append(job)
                called = re.search(r"^    uses: \./\.github/workflows/(\S+)", body, re.M)
                if called:
                    check(called.group(1), asked, f"{trail}{name} > ")

        check("release.yml", None, "")
        self.assertIn("markdown-eval-history", checked)
        self.assertIn("benchmark-markdown-history", checked)

    def test_only_main_branch_history_jobs_in_ci_can_write(self):
        """release.yml lets ci.yml ask for contents: write, so every CI job a tag runs has to
        stay read-only through ci.yml itself."""
        default, jobs = self._jobs("ci.yml")
        self.assertEqual(default, {"contents": "read"})
        writers = {
            job for job, body in jobs.items()
            if "write" in (self._permissions(body, "    ") or {}).values()
        }
        self.assertEqual(writers, {"markdown-eval-history", "benchmark-markdown-history"})
        for job in writers:
            condition = jobs[job].split("runs-on:", 1)[0]
            self.assertIn("github.ref == 'refs/heads/main'", condition, job)

    def test_ai_eval_gates_release_once_its_runner_exists_and_is_attested(self):
        """AI eval runs automatically only when vars.AI_EVAL_RUNNER is 'true': with no registered
        macos-26 self-hosted runner, a job queued for it would hold every tagged release (and
        every PR and nightly run) forever. Once it runs, a failure blocks the release, and a
        successful scorecard is downloaded, attested and published. Nightly drift opens an issue."""
        release_wf = (ROOT / ".github/workflows/release.yml").read_text()
        ai_eval_wf = (ROOT / ".github/workflows/ai-eval.yml").read_text()
        jobs = release_wf.split("\njobs:\n", 1)[1]
        ai_job = jobs.split("\n  ai-eval:\n", 1)[1].split("\n\n", 1)[0]
        self.assertIn("vars.AI_EVAL_RUNNER == 'true'", ai_job)
        release_job = release_wf.split("\n  release:\n", 1)[1]
        release_if = release_job.split("runs-on:", 1)[0]
        self.assertIn("always()", release_if)
        self.assertIn(
            "(needs.ai-eval.result == 'success' || needs.ai-eval.result == 'skipped')", release_if
        )
        download = release_job.split("- name: Download verified AI eval scorecard artifact", 1)[1]
        download = download.split("\n      - name:", 1)[0]
        self.assertIn("if: needs.ai-eval.result == 'success'", download)
        self.assertNotIn(
            "cp ai-eval-artifacts/ai-eval-scorecard.json",
            release_job.split('if [[ "${AI_EVAL_RESULT}" == "success" ]]', 1)[0],
        )
        self.assertIn("if [[ -f dist/ai-eval-scorecard.json ]]", release_job)
        # PR and nightly runs wait for the registered runner; dispatch and workflow_call do not.
        self.assertIn("vars.AI_EVAL_RUNNER == 'true'", ai_eval_wf)
        self.assertIn("(github.event_name != 'pull_request' && github.event_name != 'schedule')", ai_eval_wf)
        # External fork PR guard remains enforced on the self-hosted Mac.
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", ai_eval_wf)
        # Nightly schedule failures open or update an ai-drift GitHub issue.
        self.assertIn("if: failure() && github.event_name == 'schedule'", ai_eval_wf)
        self.assertIn("ai-drift", ai_eval_wf)

    def test_unregistered_baseline_runner_cannot_hold_or_break_a_release(self):
        """baseline-benchmark runs on a self-hosted GUI runner that may not exist. It must be
        opt-in, a skip must not block publication, and its result is never committed to main after publish."""
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        jobs = workflow.split("\njobs:\n", 1)[1]
        bench_job = jobs.split("\n  baseline-benchmark:\n", 1)[1].split("\n\n", 1)[0]
        self.assertIn("vars.BASELINE_BENCH_RUNNER == 'true'", bench_job)
        release_job = workflow.split("\n  release:\n", 1)[1]
        self.assertIn("always()", release_job.split("runs-on:", 1)[0])
        self.assertIn("needs.ci.result == 'success'", release_job)
        self.assertIn("needs.baseline-benchmark.result == 'skipped'", release_job)
        download = release_job.split("- name: Download verified baseline benchmark artifact", 1)[1]
        download = download.split("\n      - name:", 1)[0]
        self.assertIn("if: needs.baseline-benchmark.result == 'success'", download)
        self.assertNotIn("cp benchmark-artifacts/macos-text-replacement-baseline.json dist/", release_job.split(
            'if [[ "${BASELINE_BENCH_RESULT}" == "success" ]]', 1)[0])
        self.assertNotIn("HEAD:main", workflow)
        self.assertNotIn("git push", workflow)
        # Same artifact action family on both ends of the hand-off.
        self.assertRegex(release_job, r"actions/download-artifact@[0-9a-f]{40} # v7\.")
        bench = (ROOT / ".github/workflows/baseline-benchmark.yml").read_text()
        self.assertRegex(bench, r"actions/upload-artifact@[0-9a-f]{40} # v7\.")
        # Called from release.yml; a push:tags trigger ran it twice per tag.
        on_block = bench.split("\non:\n", 1)[1].split("\nconcurrency:", 1)[0]
        self.assertNotIn("push:", on_block)
        self.assertIn("workflow_call:", on_block)

    def test_release_promotion_is_blocking_atomic_job(self):
        """Post-release Homebrew Cask and publishedVersion promotion runs in a dedicated
        blocking job (no continue-on-error: true) after publish-release.sh succeeds, using
        RELEASE_PROMOTION_TOKEN so the opened PR automatically triggers CI."""
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        release_job = workflow.split("\n  release:\n", 1)[1].split("\n  promote-release:\n", 1)[0]
        self.assertNotIn("- name: Update Homebrew Cask", release_job)
        self.assertNotIn("continue-on-error: true", release_job)
        self.assertIn("dmg_sha256: ${{ steps.publish-release.outputs.dmg_sha256 }}", release_job)

        promote_job = workflow.split("\n  promote-release:\n", 1)[1].split("\n  sync-portfolio-contracts:\n", 1)[0]
        self.assertIn("needs: [release]", promote_job)
        # Without a status function GitHub adds an implicit success(), and an optional job
        # skipped upstream of `release` then skips promotion (as happened for v1.5.0).
        # !cancelled() alone would also promote after a failed release, so every clause has to
        # hold: compare the whole condition, not its parts.
        condition = re.search(r"(?m)^    if: >-\n((?:      .*\n)+)", promote_job)
        self.assertIsNotNone(condition)
        self.assertEqual(
            " ".join(condition.group(1).split()),
            "!cancelled() && github.ref_type == 'tag' && needs.release.result == 'success'",
        )
        self.assertIn("environment: release", promote_job)
        self.assertIn("contents: read", promote_job)
        self.assertNotIn("continue-on-error: true", promote_job)
        self.assertNotIn("git push", promote_job)
        self.assertIn("RELEASE_PROMOTION_TOKEN", promote_job)
        self.assertIn("Scripts/promote-release.py", promote_job)
        self.assertIn("needs.release.outputs.dmg_sha256", promote_job)

    def test_provenance_covers_every_published_asset(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        release_job = workflow.split("\n  release:\n", 1)[1]
        subjects = release_job.split("- name: Collect provenance subjects", 1)[1].split("- name: Attest", 1)[0]
        for path in ("dist/DevType-*.dmg", "dist/DevType-*.dmg.sha256",
                     "dist/devtype-claims.json", "dist/devtype-claims.json.sha256",
                     "dist/devtype-capabilities.json", "dist/devtype-capabilities.json.sha256",
                     "dist/benchmark-report.json", "dist/benchmark-report.json.sha256",
                     "dist/macos-text-replacement-baseline.json"):
            self.assertIn(f'echo "{path}"', subjects)
        self.assertNotIn("docs/benchmarks/devtype-claims.json", subjects)
        self.assertNotIn("if [[ -f dist/benchmark-report.json ]]", subjects)
        self.assertIn("subject-path: ${{ steps.provenance-subjects.outputs.paths }}", release_job)
        attest = release_job.index("- name: Attest build provenance")
        self.assertLess(release_job.index("- name: Collect provenance subjects"), attest)
        self.assertLess(attest, release_job.index("- name: Verify draft and publish release"))

    def test_release_workflow_runs_mandatory_benchmarks_and_emits_claims_before_signing(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        release_job = workflow.split("\n  release:\n", 1)[1].split("\n  sync-portfolio-contracts:\n", 1)[0]
        bench_step = release_job.split("- name: Run mandatory full-tier release benchmarks", 1)[1].split(
            "\n      - name:", 1
        )[0]
        self.assertIn("Scripts/run-benchmark-gate.py", bench_step)
        self.assertIn("--tier full", bench_step)
        self.assertIn("--output .build/benchmark-report.json", bench_step)
        self.assertNotRegex(bench_step, r"(?m)^\s*continue-on-error\s*:")

        emit_step = release_job.split("- name: Emit and verify release claims contract", 1)[1].split(
            "\n      - name:", 1
        )[0]
        self.assertIn("Scripts/emit-devtype-claims.py", emit_step)
        self.assertIn("--require-report", emit_step)
        self.assertIn("--report .build/benchmark-report.json", emit_step)
        self.assertIn("--output dist/devtype-claims.json", emit_step)
        self.assertIn("Scripts/verify-doc-claims.py", emit_step)
        self.assertIn("--claims-path dist/devtype-claims.json", emit_step)
        self.assertIn("--report-path dist/benchmark-report.json", emit_step)
        self.assertIn('--expected-commit "${GITHUB_SHA}"', emit_step)

        self.assertNotIn("cp docs/benchmarks/devtype-claims.json dist/devtype-claims.json", release_job)
        self.assertLess(
            release_job.index("- name: Run mandatory full-tier release benchmarks"),
            release_job.index("- name: Configure signing keychain and notary profile"),
        )
        self.assertLess(
            release_job.index("- name: Emit and verify release claims contract"),
            release_job.index("- name: Configure signing keychain and notary profile"),
        )

    def test_tag_push_does_not_start_a_second_ci_suite(self):
        """Release already calls CI. A parallel `on.push.tags` suite contended
        for macOS runners without adding a distinct gate."""
        ci = (ROOT / ".github/workflows/ci.yml").read_text()
        on_push, _, _ = ci.partition("\n  pull_request:")
        self.assertNotIn("tags:", on_push)

    def test_release_job_does_not_rerun_the_engine_suite(self):
        """A green reusable CI job plus a flaky ci-local rerun failed v0.1.6 publish."""
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        self.assertNotIn("./Scripts/ci-local.sh", workflow)
        self.assertNotIn("swift test", workflow)
        self.assertIn("./Scripts/ci-release-fixtures.sh", workflow)
        lint = (ROOT / ".github/workflows/ci.yml").read_text()
        self.assertIn("./Scripts/ci-hygiene.sh", lint)
        hygiene = (ROOT / "Scripts/ci-hygiene.sh").read_text()
        self.assertIn("./Scripts/ci-release-fixtures.sh", hygiene)
        self.assertNotIn("swift test", hygiene)
        self.assertNotIn("swift build", hygiene)

    def test_workflow_uses_the_tested_publication_owner(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        self.assertNotIn("softprops/action-gh-release", workflow)
        self.assertIn('./Scripts/publish-release.sh "${GITHUB_REF_NAME}"', workflow)
        fixtures = (ROOT / "Scripts/ci-release-fixtures.sh").read_text()
        self.assertIn("test-release-publication.py", fixtures)
        local = (ROOT / "Scripts/ci-local.sh").read_text()
        self.assertIn("ci-hygiene.sh", local)
        hygiene = (ROOT / "Scripts/ci-hygiene.sh").read_text()
        self.assertIn("ci-release-fixtures.sh", hygiene)

    def test_release_workflow_enforces_signing_notarization_and_provenance(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        release_job = workflow.split("\n  release:\n", 1)[1]
        self.assertIn("environment: release", release_job)
        self.assertIn("runs-on: xcode-27", release_job)
        self.assertIn("DEVTYPE_REQUIRE_FOUNDATION_MODELS: '1'", release_job)
        self.assertIn("id-token: write", release_job)
        self.assertIn("attestations: write", release_job)
        self.assertNotIn("DEVTYPE_ALLOW_UNTRUSTED_RELEASE", release_job)
        self.assertNotIn("DEVTYPE_SKIP_AUTO_CERT", release_job)
        self.assertNotIn("DEVTYPE_SKIP_NOTARIZE", release_job)
        self.assertIn("security create-keychain", release_job)
        self.assertIn("security set-key-partition-list", release_job)
        self.assertIn("xcrun notarytool store-credentials", release_job)
        self.assertIn("if: always()", release_job)
        self.assertIn("security delete-keychain", release_job)
        self.assertRegex(
            release_job,
            r"uses:\s+actions/attest-build-provenance@[0-9a-f]{40}\b",
        )
        self.assertIn("dist/DevType-*.dmg", release_job)
        self.assertIn("dist/DevType-*.dmg.sha256", release_job)
        # The published report is the release job's own full-tier run (#436), never the committed
        # docs/benchmarks copy, and it is always staged (no optional-report branch).
        self.assertIn("cp .build/benchmark-report.json dist/benchmark-report.json", release_job)
        self.assertNotIn("cp docs/benchmarks/benchmark-report.json dist/benchmark-report.json", release_job)
        self.assertNotIn("if [[ -f dist/benchmark-report.json ]]", release_job)

    def test_prepare_release_workflow_opens_reviewable_pr_without_auto_merge(self):
        wf = (ROOT / ".github/workflows/prepare-release.yml").read_text()
        self.assertIn("workflow_dispatch:", wf)
        self.assertIn("runs-on: xcode-27", wf)
        self.assertIn("Scripts/run-benchmark-gate.py", wf)
        self.assertIn("--tier full", wf)
        self.assertIn("Scripts/emit-devtype-claims.py", wf)
        self.assertIn("--require-report", wf)
        self.assertIn("Scripts/verify-doc-claims.py --release-tag", wf)
        self.assertIn("docs/benchmarks/benchmark-report.json", wf)
        self.assertIn("docs/benchmarks/devtype-claims.json", wf)
        self.assertIn("chore/prepare-release-${RELEASE_TAG}", wf)
        self.assertIn("gh pr create", wf)
        self.assertNotIn("git push", wf)
        self.assertNotIn("gh pr merge", wf)
        self.assertNotIn("auto-merge", wf.replace("never auto-merge", "").replace("never auto-merged", ""))


class PublicationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="devtype-publication-")
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.repo = self.base / "repo"
        self.repo.mkdir()
        shutil.copytree(ROOT / "Scripts", self.repo / "Scripts")
        # PublicationTests exercises publish-release.sh in a minimal fixture repo without full Swift sources.
        verify_docs_stub = self.repo / "Scripts/verify-release-docs.sh"
        verify_docs_stub.write_text("#!/usr/bin/env bash\nexit 0\n")
        verify_docs_stub.chmod(0o755)
        notes = self.repo / "docs/releases"
        notes.mkdir(parents=True)
        (notes / f"{TAG}.md").write_text("# DevType v0.1.4\n\nCurated notes.\n")
        swift_dir = self.repo / "Sources/ExpanderEngine/AI"
        swift_dir.mkdir(parents=True)
        (swift_dir / "AITransformKind.swift").write_text(
            "public enum AITransformKind {\n"
            "    public var requiresModel: Bool {\n"
            "        switch self {\n"
            "        case .removeMarkdown:\n"
            "            return false\n"
            "        case .proofread:\n"
            "            return true\n"
            "        }\n"
            "    }\n"
            "}\n"
        )
        (self.repo / "docs/capabilities.json").write_text(
            json.dumps({"publishedVersion": TAG[1:], "nextVersion": None}, indent=2) + "\n"
        )
        claims_dir = self.repo / "docs/benchmarks"
        claims_dir.mkdir(parents=True)
        (self.repo / ".gitignore").write_text("dist/\n.build/\n")
        self.git("init", "-q")
        self.git("config", "user.name", "Release Test")
        self.git("config", "user.email", "release@example.invalid")
        self.git("add", "Scripts", "Sources", ".gitignore")
        self.git("commit", "-qm", "initial code fixture")
        measured_sha = self.git("rev-parse", "HEAD")

        suites = [
            "AppRulePacingBenchmarkTests",
            "AuditBenchmarkTests",
            "BrowserAXURLBenchmarkTests",
            "CloudAITransformBenchmarkTests",
            "DeadKeyTapBenchmarkTests",
            "ExpansionHotPathBenchmarkTests",
            "FillInMacroBenchmarkTests",
            "FollowThroughBenchmarkTests",
            "LibraryDirectoryBenchmarkTests",
            "LocalAITransformBenchmarkTests",
            "MarkdownCompilerBenchmarkTests",
            "MultiSegmentExpansionBenchmarkTests",
            "PaletteSearchBenchmarkTests",
            "PasteboardSnapshotBenchmarkTests",
            "PostPasteActionCoordinatorTests",
            "RTFDCompilerBenchmarkTests",
            "SelectionMonitorBenchmarkTests",
            "SnippetStoreAsyncMutationTests",
            "TriggerAliasScalingBenchmarkTests",
            "TriggerConflictTests",
            "VoiceDictationFinishBenchmarkTests",
            "VoiceStreamingBenchmarkTests",
            "VoiceSynthesisBenchmarkTests",
        ]
        report_payload = (
            json.dumps(
                {
                    "schema_version": 1,
                    "generated_at": "2026-10-14T00:00:00Z",
                    "git_sha": measured_sha,
                    "configuration": "release",
                    "executed_tests": len(suites),
                    "suites": suites,
                    "metrics": {
                        f"fixture.{suite}": {
                            "suite": suite,
                            "label": f"Fixture metric for {suite}",
                            "measured_ms": 1.69,
                            "ceiling_ms": 40,
                        }
                        for suite in suites
                    },
                },
                indent=2,
            )
            + "\n"
        )
        (claims_dir / BENCH_REPORT).write_text(report_payload)
        report_sha256 = hashlib.sha256(report_payload.encode("utf-8")).hexdigest()
        (claims_dir / CLAIMS).write_text(
            json.dumps(
                {
                    "schemaVersion": 2,
                    "publishedVersion": TAG[1:],
                    "nextVersion": None,
                    "tag": TAG,
                    "commit": measured_sha,
                    "generatedAt": "2026-10-14T00:00:00Z",
                    "minMacOS": "14.0",
                    "aiModelMinMacOS": "26.0",
                    "capabilities": {
                        "localTransforms": ["removeMarkdown"],
                        "modelTransforms": ["proofread"],
                        "totalTransforms": 2,
                        "localTransformCount": 1,
                        "modelTransformCount": 1,
                        "requiresModelSource": "Sources/ExpanderEngine/AI/AITransformKind.swift",
                    },
                    "measurementCoverage": {
                        "microbenchmarks": {
                            "measured": True,
                            "source": "Scripts/run-benchmarks.sh",
                            "notes": "Release XCTest microbenchmarks.",
                        },
                        "endToEndExpansionLatency": {
                            "measured": False,
                            "source": None,
                            "notes": "Unmeasured in fixture.",
                        },
                        "memoryRss": {
                            "measured": False,
                            "source": None,
                            "notes": "Unmeasured in fixture.",
                        },
                        "aiLatencyQuality": {
                            "measured": False,
                            "source": None,
                            "notes": "Unmeasured in fixture.",
                        },
                        "dictationLatency": {
                            "measured": False,
                            "source": None,
                            "notes": "Unmeasured in fixture.",
                        },
                    },
                    "retiredClaimPatterns": [
                        {
                            "id": "unmeasured-microseconds",
                            "pattern": r"\bin microseconds\b",
                            "flags": "i",
                            "domain": "microbenchmarks",
                            "reason": "Unmeasured latency claim",
                        }
                    ],
                    "benchmarks": {
                        "configuration": "release",
                        "recordedDate": "2026-10-14",
                        "source": "Scripts/run-benchmarks.sh",
                        "provenance": {
                            "gitSha": measured_sha,
                            "executedTests": len(suites),
                            "suites": suites,
                            "reportSha256": report_sha256,
                            "recordedAt": "2026-10-14T00:00:00Z",
                        },
                        "metrics": {
                            f"fixture.{suite}": {
                                "suite": suite,
                                "label": f"Fixture metric for {suite}",
                                "measuredMs": 1.69,
                                "ceilingMs": 40,
                                "unit": "ms",
                                "method": "min-of-5",
                            }
                            for suite in suites
                        },
                    },
                },
                indent=2,
            )
            + "\n"
        )
        self.git("add", "docs")
        self.git("commit", "-qm", "release fixture")
        self.git("tag", "-a", TAG, "-m", TAG)
        self.remote = self.base / "remote.git"
        self.git("init", "--bare", "-q", str(self.remote))
        self.git("remote", "add", "origin", str(self.remote))
        self.git("push", "-q", "origin", f"refs/tags/{TAG}")
        dist = self.repo / "dist"
        dist.mkdir()
        self.write_dist_artifacts(b"valid fixture DMG")
        self.state_path = self.base / "state.json"
        self.state = {
            "mode": "ok",
            "calls": [],
            "downloads": 0,
            "exists": False,
            "draft": True,
            "body": "old notes",
            "assets": [],
            "uploaded_files": {},
            "release_runs": [],
        }
        bin_dir = self.base / "bin"
        bin_dir.mkdir()
        for name, code in (("gh", GH_DOUBLE), ("sleep", "pass\n")):
            path = bin_dir / name
            path.write_text(f"#!{sys.executable}\n" + code)
            path.chmod(0o755)
        self.env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}",
                        GH_REPO="release-test/fixture", RELEASE_TEST_STATE=str(self.state_path))

    def write_dist_artifacts(self, dmg_bytes):
        dist = self.repo / "dist"
        (dist / DMG).write_bytes(dmg_bytes)
        digest = hashlib.sha256(dmg_bytes).hexdigest()
        (dist / CHECKSUM).write_text(f"{digest}  {DMG}\n")
        head_commit = self.git("rev-parse", "HEAD")
        suites = [
            "AuditBenchmarkTests",
            "CloudAITransformBenchmarkTests",
            "ExpansionHotPathBenchmarkTests",
            "FollowThroughBenchmarkTests",
            "LocalAITransformBenchmarkTests",
            "MarkdownCompilerBenchmarkTests",
            "PaletteSearchBenchmarkTests",
            "PasteboardSnapshotBenchmarkTests",
            "PostPasteActionCoordinatorTests",
            "SelectionMonitorBenchmarkTests",
            "SnippetStoreAsyncMutationTests",
            "TriggerConflictTests",
            "VoiceStreamingBenchmarkTests",
        ]
        report_payload = {
            "schema_version": 1,
            "generated_at": "2026-10-14T00:00:00Z",
            "git_sha": head_commit,
            "configuration": "release",
            "executed_tests": len(suites),
            "suites": suites,
            "metrics": {
                f"fixture.{suite}": {
                    "suite": suite,
                    "label": f"Fixture metric for {suite}",
                    "measured_ms": 1.69,
                    "ceiling_ms": 40.0,
                }
                for suite in suites
            },
        }
        report_bytes = (json.dumps(report_payload, indent=2) + "\n").encode("utf-8")
        (dist / BENCH_REPORT).write_bytes(report_bytes)
        report_sha = hashlib.sha256(report_bytes).hexdigest()
        (dist / BENCH_REPORT_SHA).write_text(f"{report_sha}  {BENCH_REPORT}\n")

        claims_doc = json.loads((self.repo / "docs/benchmarks" / CLAIMS).read_text(encoding="utf-8"))
        claims_doc["commit"] = head_commit
        claims_doc["benchmarks"]["provenance"]["gitSha"] = head_commit
        claims_doc["benchmarks"]["provenance"]["reportSha256"] = report_sha
        claims_bytes = (json.dumps(claims_doc, indent=2) + "\n").encode("utf-8")
        (dist / CLAIMS).write_bytes(claims_bytes)
        claims_sha = hashlib.sha256(claims_bytes).hexdigest()
        (dist / CLAIMS_SHA).write_text(f"{claims_sha}  {CLAIMS}\n")

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, check=True,
                              capture_output=True, text=True).stdout.strip()

    def publish(self, mode="ok", success=True, release_runs=None, extra_env=None):
        self.state["mode"] = mode
        if release_runs is not None:
            self.state["release_runs"] = release_runs
        self.state_path.write_text(json.dumps(self.state))
        env = dict(self.env, **(extra_env or {}))
        # The guard must behave like a developer's shell, not like a workflow runner.
        env.pop("GITHUB_ACTIONS", None)
        result = subprocess.run(["bash", "Scripts/publish-release.sh", TAG, "dist"],
                                cwd=self.repo, env=env, capture_output=True,
                                text=True, timeout=20, check=False)
        self.state = json.loads(self.state_path.read_text())
        output = result.stdout + result.stderr
        if success:
            self.assertEqual(result.returncode, 0, output)
        else:
            self.assertNotEqual(result.returncode, 0, output)
        return output

    def assert_not_published(self):
        self.assertTrue(self.state["draft"])
        self.assertFalse(any("--draft=false" in c for c in self.state["calls"]))

    def test_publish_only_after_verified_download(self):
        self.publish()
        calls = self.state["calls"]
        publish = next(i for i, c in enumerate(calls) if "--draft=false" in c)
        for asset in BASE_ASSETS:
            self.assertTrue(any(c[:2] == ["release", "download"] and asset in c for c in calls[:publish]), asset)
            self.assertTrue(any(c[:2] == ["release", "download"] and asset in c for c in calls[publish + 1:]), asset)
        self.assertEqual(self.state["assets"], BASE_ASSETS)
        self.assertFalse(self.state["draft"])

    def test_publish_accepts_reversed_asset_order(self):
        self.publish("reverse_asset_order")
        self.assertEqual(self.state["assets"], list(reversed(BASE_ASSETS)))
        self.assertFalse(self.state["draft"])

    def test_failed_draft_can_be_retried(self):
        self.publish("upload_failure", success=False)
        self.assert_not_published()
        self.publish()
        self.assertEqual(sum(c[:2] == ["release", "create"] for c in self.state["calls"]), 1)

    def test_in_flight_release_workflow_blocks_a_manual_publish(self):
        """The Release workflow publishes on tag push. A second publisher racing it leaves
        whichever one loses dying on an immutable release that is actually fine."""
        output = self.publish(release_runs=["in_progress"], success=False)
        self.assertIn("already in flight", output)
        self.assert_not_published()
        # Refused before mutating anything: only read-only lookups may have happened.
        self.assertTrue(all(c[0] in ("api", "run") for c in self.state["calls"]),
                        self.state["calls"])

    def test_a_finished_release_run_does_not_block_publishing(self):
        self.publish(release_runs=["completed", "completed"])
        self.assertFalse(self.state["draft"])

    def test_concurrent_publish_can_be_overridden_explicitly(self):
        self.publish(release_runs=["in_progress"],
                     extra_env={"DEVTYPE_ALLOW_CONCURRENT_PUBLISH": "1"})
        self.assertFalse(self.state["draft"])

    def test_an_unreadable_run_list_never_blocks_a_release(self):
        """Fail-open on purpose: a guard that cannot read the truth must not be the thing
        that stops a release."""
        output = self.publish(mode="run_list_failure")
        self.assertIn("could not check for an in-flight Release workflow", output)
        self.assertFalse(self.state["draft"])

    def test_published_release_is_never_overwritten(self):
        self.state.update(exists=True, draft=False)
        self.assertIn("already published", self.publish(success=False))
        self.assertTrue(all(c[0] == "api" for c in self.state["calls"]))

    def test_the_refusal_names_the_way_past_it(self):
        """A guard that stops a legitimate hot patch without saying how is a dead end."""
        self.state.update(exists=True, draft=False)
        self.assertIn("DEVTYPE_ALLOW_REPUBLISH=1", self.publish(success=False))

    def test_republish_replaces_notes_and_asset_and_verifies_the_public_download(self):
        """The one deliberate exception: a hot patch that has to keep its version.

        It must still prove what it published, so the public download-and-compare runs
        exactly as it does on the normal path — a replacement that silently did not land
        has to fail here, not report success.
        """
        stale_dmg = b"stale published DMG"
        stale_checksum = f"{hashlib.sha256(stale_dmg).hexdigest()}  {DMG}\n".encode()
        stale_claims = b'{"stale":true}\n'
        self.state.update(
            exists=True,
            draft=False,
            body="stale notes",
            assets=[DMG, CHECKSUM, CLAIMS],
            uploaded_files={
                DMG: stale_dmg.hex(),
                CHECKSUM: stale_checksum.hex(),
                CLAIMS: stale_claims.hex(),
            },
        )
        new_dmg = b"hot-patched fixture DMG"
        self.write_dist_artifacts(new_dmg)
        new_checksum = (self.repo / "dist" / CHECKSUM).read_bytes()
        new_claims = (self.repo / "dist" / CLAIMS).read_bytes()
        output = self.publish(extra_env={"DEVTYPE_ALLOW_REPUBLISH": "1"})
        calls = self.state["calls"]
        self.assertTrue(any(c[:2] == ["release", "edit"] for c in calls), "notes must be replaced")
        self.assertTrue(any(c[:2] == ["release", "upload"] for c in calls), "DMG, checksum, and claims must be replaced")
        self.assertTrue(any(c[:2] == ["release", "download"] and DMG in c for c in calls),
                        "the replacement DMG must be downloaded back and compared")
        self.assertTrue(any(c[:2] == ["release", "download"] and CHECKSUM in c for c in calls),
                        "the replacement checksum must be downloaded back and compared")
        self.assertTrue(any(c[:2] == ["release", "download"] and CLAIMS in c for c in calls),
                        "the replacement claims JSON must be downloaded back and compared")
        self.assertEqual(self.state["body"], (self.repo / f"docs/releases/{TAG}.md").read_text())
        self.assertEqual(self.state["assets"], BASE_ASSETS)
        self.assertEqual(bytes.fromhex(self.state["uploaded_files"][DMG]), new_dmg)
        self.assertEqual(bytes.fromhex(self.state["uploaded_files"][CHECKSUM]), new_checksum)
        self.assertEqual(bytes.fromhex(self.state["uploaded_files"][CLAIMS]), new_claims)
        self.assertEqual(
            bytes.fromhex(self.state["uploaded_files"][CAPS]),
            (self.repo / "docs/capabilities.json").read_bytes(),
        )
        # Never silently: the operator has to see what this did to a public release.
        self.assertIn("replacing the published", output)
        self.assertIn("different bytes under the same version", output)
        # A public release is never re-drafted on the way through.
        self.assertFalse(any("--draft" in " ".join(c) and "--draft=false" not in " ".join(c)
                             for c in calls))

    def test_republish_still_fails_when_the_public_download_does_not_match(self):
        """The hatch relaxes who may write, never whether the result is verified."""
        self.state.update(exists=True, draft=False)
        self.publish("corrupt_download", success=False,
                     extra_env={"DEVTYPE_ALLOW_REPUBLISH": "1"})

    def test_republish_still_fails_when_the_public_checksum_does_not_match(self):
        self.state.update(exists=True, draft=False)
        self.publish("corrupt_checksum_download", success=False,
                     extra_env={"DEVTYPE_ALLOW_REPUBLISH": "1"})

    def test_republish_respects_the_in_flight_workflow_guard(self):
        """Two publishers on one public release is exactly what the concurrency guard is for."""
        self.state.update(exists=True, draft=False)
        output = self.publish(success=False, release_runs=["in_progress"],
                              extra_env={"DEVTYPE_ALLOW_REPUBLISH": "1"})
        self.assertIn("already in flight", output)
        self.assertFalse(any(c[:2] == ["release", "upload"] for c in self.state["calls"]))

    def test_corrupt_or_unverifiable_drafts_remain_unpublished(self):
        for mode in ("api_failure", "malformed_state", "view_failure", "malformed_metadata",
                     "body_mismatch", "body_newline", "extra_asset", "missing_checksum_asset",
                     "no_assets", "wrong_tag", "wrong_title", "prerelease", "null_draft",
                     "public_during_verification", "corrupt_download",
                     "corrupt_checksum_download", "checksum_download_failure", "publish_failure"):
            with self.subTest(mode=mode):
                self.state.update(exists=False, draft=True, calls=[], downloads=0,
                                  assets=[], uploaded_files={})
                self.publish(mode, success=False)
                self.assertTrue(self.state["draft"])
                if mode != "publish_failure":
                    self.assert_not_published()

    def test_missing_local_checksum_fails_before_touching_github(self):
        (self.repo / "dist" / CHECKSUM).unlink()
        self.publish(success=False)
        self.assertEqual(self.state["calls"], [])

    def test_empty_local_checksum_fails_before_touching_github(self):
        (self.repo / "dist" / CHECKSUM).write_text("")
        self.publish(success=False)
        self.assertEqual(self.state["calls"], [])

    def test_mismatched_local_checksum_fails_before_touching_github(self):
        (self.repo / "dist" / CHECKSUM).write_text(("0" * 64) + f"  {DMG}\n")
        self.publish(success=False)
        self.assertEqual(self.state["calls"], [])

    def test_download_retries_are_bounded(self):
        self.publish("download_failure", success=False)
        self.assertEqual(self.state["downloads"], 5)
        self.assert_not_published()

    def test_transient_download_recovers(self):
        self.publish("transient_download")
        self.assertEqual(self.state["downloads"], len(BASE_ASSETS) * 2 + 2)

    def test_transient_upload_recovers(self):
        self.publish("transient_upload")
        self.assertEqual(self.state.get("uploads"), 3)
        self.assertFalse(self.state["draft"])

    def test_public_verification_failure_returns_the_release_to_draft(self):
        """A public download that does not match must not stay on /releases/latest."""
        output = self.publish("corrupt_public_download", success=False)
        self.assertTrue(self.state["draft"])
        self.assertTrue(any("--draft=true" in c for c in self.state["calls"]))
        self.assertIn("draft again", output)

    def test_public_checksum_verification_failure_returns_the_release_to_draft(self):
        output = self.publish("corrupt_public_checksum_download", success=False)
        self.assertTrue(self.state["draft"])
        self.assertTrue(any("--draft=true" in c for c in self.state["calls"]))
        self.assertIn("draft again", output)

    def test_public_verification_failure_stays_failed_when_redraft_fails(self):
        output = self.publish("redraft_failure", success=False)
        self.assertFalse(self.state["draft"])
        self.assertIn("could not be returned to draft", output)

    def test_missing_remote_tag_cannot_be_created_by_publication(self):
        self.git("--git-dir", str(self.remote), "update-ref", "-d", f"refs/tags/{TAG}")
        self.publish(success=False)
        self.assertEqual(self.state["calls"], [])

    def test_moved_remote_tag_is_rejected(self):
        self.git("commit", "--allow-empty", "-qm", "other commit")
        self.git("push", "-q", "origin", f"+HEAD:refs/tags/{TAG}")
        self.git("checkout", "-q", TAG)
        self.publish(success=False)
        self.assertEqual(self.state["calls"], [])

    def test_dirty_source_is_rejected(self):
        (self.repo / "uncommitted.txt").write_text("uncommitted")
        self.publish(success=False)
        self.assertEqual(self.state["calls"], [])

    def test_publishes_verified_benchmark_json_alongside_dmg(self):
        benchmark = self.repo / "dist/macos-text-replacement-baseline.json"
        benchmark.write_text('{"schemaVersion":1,"status":"verified"}\n')
        self.publish()
        self.assertFalse(self.state["draft"])
        self.assertIn("macos-text-replacement-baseline.json", self.state["assets"])
        self.assertIn("macos-text-replacement-baseline.json", self.state["uploaded_files"])

    def test_publishes_verified_benchmark_report_json_with_checksum(self):
        self.publish()
        self.assertFalse(self.state["draft"])
        self.assertIn(BENCH_REPORT, self.state["assets"])
        self.assertIn(BENCH_REPORT_SHA, self.state["assets"])
        self.assertIn(BENCH_REPORT, self.state["uploaded_files"])
        self.assertIn(BENCH_REPORT_SHA, self.state["uploaded_files"])
        # Release-generated dist/devtype-claims.json intentionally differs from committed docs/benchmarks/devtype-claims.json.
        self.assertNotEqual(
            (self.repo / "dist" / CLAIMS).read_bytes(),
            (self.repo / "docs/benchmarks" / CLAIMS).read_bytes(),
        )

    def test_missing_benchmark_report_fails_before_touching_github(self):
        (self.repo / "dist" / BENCH_REPORT).unlink()
        output = self.publish(success=False)
        self.assertIn("required benchmark report", output)
        self.assertEqual(self.state["calls"], [])

    def test_mismatched_report_sha256_fails_before_touching_github(self):
        claims_path = self.repo / "dist" / CLAIMS
        claims = json.loads(claims_path.read_text(encoding="utf-8"))
        claims["benchmarks"]["provenance"]["reportSha256"] = "2" * 64
        claims_bytes = (json.dumps(claims, indent=2) + "\n").encode("utf-8")
        claims_path.write_bytes(claims_bytes)
        (self.repo / "dist" / CLAIMS_SHA).write_text(f"{hashlib.sha256(claims_bytes).hexdigest()}  {CLAIMS}\n")
        output = self.publish(success=False)
        self.assertIn("reportSha256", output)
        self.assertEqual(self.state["calls"], [])

    def test_stale_claims_commit_fails_before_touching_github(self):
        claims_path = self.repo / "dist" / CLAIMS
        claims = json.loads(claims_path.read_text(encoding="utf-8"))
        claims["commit"] = "0" * 40
        claims_bytes = (json.dumps(claims, indent=2) + "\n").encode("utf-8")
        claims_path.write_bytes(claims_bytes)
        (self.repo / "dist" / CLAIMS_SHA).write_text(f"{hashlib.sha256(claims_bytes).hexdigest()}  {CLAIMS}\n")
        output = self.publish(success=False)
        self.assertIn("expected commit", output)
        self.assertEqual(self.state["calls"], [])

    def test_mismatched_staged_benchmark_report_is_rejected(self):
        (self.repo / "dist" / BENCH_REPORT).write_text('{"configuration":"release","tampered":true}\n')
        output = self.publish(success=False)
        # The staged report is verified against the release-generated claims (#436) rather than
        # byte-compared with a committed copy, so tampering surfaces as a reportSha256 mismatch.
        self.assertIn("benchmarks.provenance.reportSha256", output)
        self.assertIn("failed release verification", output)
        self.assertEqual(self.state["calls"], [])


if __name__ == "__main__":
    unittest.main()
