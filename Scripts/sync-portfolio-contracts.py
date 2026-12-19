#!/usr/bin/env python3
"""Build or open a Portfolio-VBCR contract-sync pull request for a DevType release."""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

CLAIMS_REL = Path("docs/benchmarks/devtype-claims.json")
CAPABILITIES_REL = Path("docs/capabilities.json")
BENCHMARK_REPORT_REL = Path("docs/benchmarks/benchmark-report.json")
DEFAULT_TARGET_REPO = "bharathvbcr/Portfolio-VBCR"
DEFAULT_BASE_BRANCH = "main"
TARGET_CLAIMS_PATH = "src/data/devtypeClaims.json"
TARGET_CAPABILITIES_PATH = "src/data/devtypeCapabilities.json"
GITHUB_API_BASE = "https://api.github.com"


def _semver_tuple(ver: str) -> tuple[int, int, int]:
    major, minor, patch = ver.split(".")
    return (int(major), int(minor), int(patch))


def _validate_split_versions(doc: dict, rel_path: Path | str) -> tuple[str, str | None]:
    published = doc.get("publishedVersion")
    next_version = doc.get("nextVersion")
    if not isinstance(published, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", published):
        raise ValueError(f"{rel_path} has invalid SemVer publishedVersion: {published!r}")
    if next_version is not None:
        if not isinstance(next_version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", next_version):
            raise ValueError(f"{rel_path} has invalid SemVer nextVersion: {next_version!r}")
        if _semver_tuple(next_version) <= _semver_tuple(published):
            raise ValueError(
                f"{rel_path} nextVersion {next_version!r} must be greater than publishedVersion {published!r}"
            )
    return published, next_version


def load_contract_files(
    repo_root: Path,
    release_tag: str | None = None,
    *,
    require_benchmark_report: bool = False,
    claims_path: Path | None = None,
    report_path: Path | None = None,
    expected_commit: str | None = None,
) -> tuple[dict, dict, str, str]:
    resolved_claims = (
        claims_path
        if claims_path is not None and claims_path.is_absolute()
        else (repo_root / (claims_path if claims_path is not None else CLAIMS_REL))
    )
    capabilities_path = repo_root / CAPABILITIES_REL
    if not resolved_claims.is_file():
        raise FileNotFoundError(f"Missing claims contract: {resolved_claims}")
    if not capabilities_path.is_file():
        raise FileNotFoundError(f"Missing capabilities manifest: {capabilities_path}")

    claims_label = str(claims_path) if claims_path is not None else str(CLAIMS_REL)
    claims_text = resolved_claims.read_text(encoding="utf-8")
    capabilities_text = capabilities_path.read_text(encoding="utf-8")
    claims = json.loads(claims_text)
    capabilities = json.loads(capabilities_text)

    if not isinstance(claims, dict) or claims.get("schemaVersion") != 2:
        raise ValueError(f"{claims_label} must be a schemaVersion 2 JSON object")
    if not isinstance(capabilities, dict):
        raise ValueError(f"{CAPABILITIES_REL} must be a JSON object")

    claims_published, claims_next = _validate_split_versions(claims, claims_label)
    caps_published, caps_next = _validate_split_versions(capabilities, CAPABILITIES_REL)

    claims_tag = claims.get("tag")
    if not isinstance(claims_tag, str) or not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", claims_tag):
        raise ValueError(f"{claims_label} has invalid SemVer tag: {claims_tag!r}")
    if claims_tag != f"v{claims_published}":
        raise ValueError(f"{claims_label} tag {claims_tag!r} disagrees with publishedVersion {claims_published!r}")
    if caps_published != claims_published:
        raise ValueError(
            f"{CAPABILITIES_REL} publishedVersion {caps_published!r} disagrees with "
            f"{claims_label} publishedVersion {claims_published!r}"
        )
    if caps_next != claims_next:
        raise ValueError(
            f"{CAPABILITIES_REL} nextVersion {caps_next!r} disagrees with {claims_label} nextVersion {claims_next!r}"
        )

    target_version = claims_published
    if release_tag is not None:
        allowed_tags = {f"v{claims_published}"}
        if claims_next is not None:
            allowed_tags.add(f"v{claims_next}")
        if release_tag not in allowed_tags:
            raise ValueError(
                f"{claims_label} publishedVersion/nextVersion ({', '.join(sorted(allowed_tags))}) "
                f"disagrees with requested release tag {release_tag!r}"
            )
        target_version = release_tag[1:]

    commit = claims.get("commit")
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{7,40}", commit):
        raise ValueError(f"{claims_label} has invalid commit SHA: {commit!r}")
    benchmarks = claims.get("benchmarks")
    provenance = benchmarks.get("provenance") if isinstance(benchmarks, dict) else None
    if not isinstance(provenance, dict):
        raise ValueError(f"{claims_label} is missing benchmarks.provenance")
    prov_sha = provenance.get("gitSha")
    if not isinstance(prov_sha, str) or not re.fullmatch(r"[0-9a-f]{7,40}", prov_sha):
        raise ValueError(f"{claims_label} has invalid benchmarks.provenance.gitSha: {prov_sha!r}")
    if commit.lower() != prov_sha.lower():
        raise ValueError(
            f"{claims_label} commit ({commit}) disagrees with benchmarks.provenance.gitSha ({prov_sha})"
        )
    if expected_commit is not None and commit != expected_commit:
        raise ValueError(f"{claims_label} commit {commit!r} disagrees with expected commit {expected_commit!r}")
    report_sha = provenance.get("reportSha256")
    if not isinstance(report_sha, str) or not re.fullmatch(r"[0-9a-f]{64}", report_sha):
        raise ValueError(f"{claims_label} has invalid benchmarks.provenance.reportSha256: {report_sha!r}")

    # An explicit report (the release job's artifact) must exist; otherwise the committed
    # docs/benchmarks report is checked when present and required for release-tag syncs.
    if report_path is not None:
        resolved_report = report_path if report_path.is_absolute() else (repo_root / report_path)
        if not resolved_report.is_file():
            raise FileNotFoundError(f"Missing benchmark report: {resolved_report}")
    else:
        resolved_report = repo_root / BENCHMARK_REPORT_REL
        if not resolved_report.is_file():
            if require_benchmark_report or release_tag is not None:
                raise FileNotFoundError(f"Missing benchmark report required for contract sync: {resolved_report}")
            resolved_report = None
    if resolved_report is not None:
        report_bytes = resolved_report.read_bytes()
        if not report_bytes:
            raise ValueError(f"Benchmark report is empty: {resolved_report}")
        actual_sha = hashlib.sha256(report_bytes).hexdigest()
        if actual_sha != report_sha.lower():
            raise ValueError(
                f"{resolved_report} SHA-256 ({actual_sha}) disagrees with "
                f"{claims_label} benchmarks.provenance.reportSha256 ({report_sha})"
            )
        report_doc = json.loads(report_bytes.decode("utf-8"))
        if not isinstance(report_doc, dict) or report_doc.get("configuration") != "release":
            raise ValueError(f"Benchmark report {resolved_report} must be a release-configuration JSON object")
        report_git_sha = report_doc.get("git_sha")
        if not isinstance(report_git_sha, str) or report_git_sha.lower() != commit.lower():
            raise ValueError(
                f"Benchmark report git_sha ({report_git_sha}) disagrees with "
                f"benchmarks.provenance.gitSha ({prov_sha})"
            )

    # Emit a promoted, downstream-safe contract that preserves publishedVersion/nextVersion
    # while keeping the legacy `version` alias populated with the published release version
    # so Portfolio-VBCR consumers never read an unreleased nextVersion.
    synced_claims = dict(claims)
    synced_claims["publishedVersion"] = target_version
    synced_claims["version"] = target_version
    synced_claims["tag"] = f"v{target_version}"
    if synced_claims.get("nextVersion") == target_version:
        synced_claims["nextVersion"] = None

    synced_capabilities = dict(capabilities)
    synced_capabilities["publishedVersion"] = target_version
    synced_capabilities["version"] = target_version
    if synced_capabilities.get("nextVersion") == target_version:
        synced_capabilities["nextVersion"] = None

    return (
        synced_claims,
        synced_capabilities,
        json.dumps(synced_claims, indent=2, ensure_ascii=False) + "\n",
        json.dumps(synced_capabilities, indent=2, ensure_ascii=False) + "\n",
    )


def build_sync_payload(
    repo_root: Path,
    *,
    release_tag: str | None = None,
    claims_path: Path | None = None,
    report_path: Path | None = None,
    expected_commit: str | None = None,
    target_repo: str = DEFAULT_TARGET_REPO,
    base_branch: str = DEFAULT_BASE_BRANCH,
    require_benchmark_report: bool = False,
) -> dict:
    claims, capabilities, claims_text, capabilities_text = load_contract_files(
        repo_root,
        release_tag=release_tag,
        require_benchmark_report=require_benchmark_report,
        claims_path=claims_path,
        report_path=report_path,
        expected_commit=expected_commit,
    )
    claims_source = str(claims_path) if claims_path is not None else str(CLAIMS_REL)
    tag = claims["tag"]
    version = claims["publishedVersion"]
    commit = claims["commit"]
    caps = claims.get("capabilities", {})
    total = caps.get("totalTransforms")
    local_count = caps.get("localTransformCount")
    model_count = caps.get("modelTransformCount")

    branch = f"chore/sync-devtype-contracts-{tag}"
    title = f"chore(devtype): sync contracts for {tag}"
    body = (
        f"Automated contract sync for DevType `{tag}` (`{commit[:12]}`).\n\n"
        f"- Updates `{TARGET_CLAIMS_PATH}` (schema v{claims['schemaVersion']}: "
        f"{total} transforms = {local_count} local + {model_count} model-backed, "
        f"`measurementCoverage`, and `{len(claims.get('retiredClaimPatterns', []))}` shared `retiredClaimPatterns`).\n"
        f"- Updates `{TARGET_CAPABILITIES_PATH}` (publishedVersion `{capabilities['publishedVersion']}`).\n\n"
        "This pull request is intentionally **not** auto-merged and requires "
        "`.github/workflows/frontend-ci.yml` to pass plus maintainer review.\n"
    )

    return {
        "targetRepo": target_repo,
        "baseBranch": base_branch,
        "headBranch": branch,
        "releaseTag": tag,
        "publishedVersion": version,
        "version": version,
        "commit": commit,
        "autoMerge": False,
        "pullRequest": {
            "title": title,
            "body": body,
            "base": base_branch,
            "head": branch,
        },
        "files": [
            {
                "source": claims_source,
                "target": TARGET_CLAIMS_PATH,
                "content": claims_text,
            },
            {
                "source": str(CAPABILITIES_REL),
                "target": TARGET_CAPABILITIES_PATH,
                "content": capabilities_text,
            },
        ],
    }


def github_request(
    method: str,
    path: str,
    token: str,
    body: dict | None = None,
    api_base: str = GITHUB_API_BASE,
) -> tuple[int, dict | list | None]:
    url = f"{api_base.rstrip('/')}/{path.lstrip('/')}"
    data = json.dumps(body).encode("utf-8") if body is not None else None
    req = urllib.request.Request(
        url,
        data=data,
        method=method,
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "devtype-release-contract-sync",
            **({"Content-Type": "application/json"} if data is not None else {}),
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            raw = resp.read().decode("utf-8")
            return resp.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(raw) if raw else None
        except json.JSONDecodeError:
            parsed = {"message": raw}
        return exc.code, parsed


def open_or_update_sync_pr(payload: dict, token: str, *, api_base: str = GITHUB_API_BASE) -> dict:
    repo = payload["targetRepo"]
    base_branch = payload["baseBranch"]
    head_branch = payload["headBranch"]
    tag = payload["releaseTag"]

    status, base_ref = github_request("GET", f"repos/{repo}/git/ref/heads/{base_branch}", token, api_base=api_base)
    if status != 200 or not isinstance(base_ref, dict):
        raise RuntimeError(f"Failed to read {repo} base branch '{base_branch}' (HTTP {status}): {base_ref}")
    base_sha = base_ref["object"]["sha"]

    head_status, _ = github_request("GET", f"repos/{repo}/git/ref/heads/{head_branch}", token, api_base=api_base)
    if head_status == 404:
        create_status, created = github_request(
            "POST",
            f"repos/{repo}/git/refs",
            token,
            body={"ref": f"refs/heads/{head_branch}", "sha": base_sha},
            api_base=api_base,
        )
        if create_status not in (200, 201):
            raise RuntimeError(f"Failed to create branch '{head_branch}' (HTTP {create_status}): {created}")
    elif head_status != 200:
        raise RuntimeError(f"Unexpected status checking branch '{head_branch}': HTTP {head_status}")

    for file_spec in payload["files"]:
        target_path = file_spec["target"]
        encoded = base64.b64encode(file_spec["content"].encode("utf-8")).decode("ascii")
        existing_status, existing = github_request(
            "GET",
            f"repos/{repo}/contents/{target_path}?ref={head_branch}",
            token,
            api_base=api_base,
        )
        put_body: dict = {
            "message": f"chore(devtype): sync {target_path} for {tag}",
            "content": encoded,
            "branch": head_branch,
        }
        if existing_status == 200 and isinstance(existing, dict) and isinstance(existing.get("sha"), str):
            put_body["sha"] = existing["sha"]
        elif existing_status not in (200, 404):
            raise RuntimeError(f"Failed to read {target_path} on {head_branch} (HTTP {existing_status}): {existing}")

        put_status, put_resp = github_request(
            "PUT",
            f"repos/{repo}/contents/{target_path}",
            token,
            body=put_body,
            api_base=api_base,
        )
        if put_status not in (200, 201):
            raise RuntimeError(f"Failed to update {target_path} on {head_branch} (HTTP {put_status}): {put_resp}")

    owner = repo.split("/", 1)[0]
    list_status, existing_prs = github_request(
        "GET",
        f"repos/{repo}/pulls?state=open&base={base_branch}&head={owner}:{head_branch}",
        token,
        api_base=api_base,
    )
    if list_status == 200 and isinstance(existing_prs, list) and existing_prs:
        pr = existing_prs[0]
        return {"action": "updated", "url": pr.get("html_url"), "number": pr.get("number")}

    pr_status, pr_resp = github_request(
        "POST",
        f"repos/{repo}/pulls",
        token,
        body=payload["pullRequest"],
        api_base=api_base,
    )
    if pr_status not in (200, 201) or not isinstance(pr_resp, dict):
        raise RuntimeError(f"Failed to open pull request on {repo} (HTTP {pr_status}): {pr_resp}")
    return {"action": "created", "url": pr_resp.get("html_url"), "number": pr_resp.get("number")}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Sync DevType release contracts to Portfolio-VBCR")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--release-tag", default=None, help="Expected SemVer release tag (vMAJOR.MINOR.PATCH)")
    parser.add_argument(
        "--claims-path",
        type=Path,
        default=None,
        help="Path to release-generated devtype-claims.json (defaults to docs/benchmarks/devtype-claims.json)",
    )
    parser.add_argument(
        "--report-path",
        type=Path,
        default=None,
        help="Optional path to benchmark-report.json to verify reportSha256 and git_sha",
    )
    parser.add_argument(
        "--expected-commit",
        default=None,
        help="Optional git commit SHA that claims commit and provenance.gitSha must match",
    )
    parser.add_argument("--target-repo", default=DEFAULT_TARGET_REPO)
    parser.add_argument("--base-branch", default=DEFAULT_BASE_BRANCH)
    parser.add_argument("--dry-run", action="store_true", help="Validate contracts and emit sync payload without network calls")
    parser.add_argument("--payload-out", type=Path, default=None, help="Optional path to write the sync payload JSON")
    args = parser.parse_args(argv)

    claims_path = args.claims_path.resolve() if args.claims_path is not None else None
    report_path = args.report_path.resolve() if args.report_path is not None else None

    payload = build_sync_payload(
        args.repo_root.resolve(),
        release_tag=args.release_tag,
        claims_path=claims_path,
        report_path=report_path,
        expected_commit=args.expected_commit,
        target_repo=args.target_repo,
        base_branch=args.base_branch,
        require_benchmark_report=not args.dry_run or args.release_tag is not None,
    )

    if args.payload_out is not None:
        args.payload_out.parent.mkdir(parents=True, exist_ok=True)
        args.payload_out.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    if args.dry_run:
        summary = {
            "mode": "dry-run",
            "targetRepo": payload["targetRepo"],
            "baseBranch": payload["baseBranch"],
            "headBranch": payload["headBranch"],
            "releaseTag": payload["releaseTag"],
            "version": payload["version"],
            "autoMerge": payload["autoMerge"],
            "files": [f["target"] for f in payload["files"]],
            "pullRequestTitle": payload["pullRequest"]["title"],
        }
        print(json.dumps(summary, indent=2))
        return 0

    token = os.environ.get("PORTFOLIO_SYNC_TOKEN", "").strip()
    if not token:
        print(
            f"::notice::PORTFOLIO_SYNC_TOKEN is not configured; skipping automated Portfolio-VBCR PR for {payload['releaseTag']}."
        )
        return 0

    result = open_or_update_sync_pr(payload, token)
    print(f"{result['action']} Portfolio-VBCR contract-sync PR for {payload['releaseTag']}: {result.get('url')}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
