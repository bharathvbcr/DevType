#!/usr/bin/env python3
"""Atomically promote Casks/devtype.rb and publishedVersion metadata via a CI-tested PR."""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import sys
import urllib.error
import urllib.request
from pathlib import Path

CASK_PATH = "Casks/devtype.rb"
CAPABILITIES_PATH = "docs/capabilities.json"
CLAIMS_PATH = "docs/benchmarks/devtype-claims.json"
DEFAULT_REPO = "bharathvbcr/DevType"
DEFAULT_BASE_BRANCH = "main"
GITHUB_API_BASE = "https://api.github.com"

SEMVER_TAG_RE = re.compile(r"^v[0-9]+\.[0-9]+\.[0-9]+$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")


def validate_inputs(release_tag: str, dmg_sha256: str) -> tuple[str, str]:
    if not SEMVER_TAG_RE.fullmatch(release_tag):
        raise ValueError(f"Release tag '{release_tag}' is not strict SemVer vMAJOR.MINOR.PATCH")
    normalized_sha = dmg_sha256.strip().lower()
    if not SHA256_RE.fullmatch(normalized_sha):
        raise ValueError(f"DMG SHA-256 must be a 64-character hex digest (got {dmg_sha256!r})")
    return release_tag[1:], normalized_sha


def update_cask_content(cask_text: str, version: str, dmg_sha256: str) -> str:
    updated, version_count = re.subn(
        r'^(\s*version\s+)"[^"]*"(\s*)$',
        rf'\1"{version}"\2',
        cask_text,
        count=1,
        flags=re.MULTILINE,
    )
    if version_count != 1:
        raise ValueError(f"Could not locate version stanza in {CASK_PATH}")

    updated, sha_count = re.subn(
        r'^(\s*sha256\s+)(?::no_check|"[0-9a-fA-F]{64}")(\s*)$',
        rf'\1"{dmg_sha256}"\2',
        updated,
        count=1,
        flags=re.MULTILINE,
    )
    if sha_count != 1:
        raise ValueError(f"Could not locate sha256 stanza in {CASK_PATH}")
    return updated


def update_capabilities_content(capabilities_text: str, version: str) -> str:
    doc = json.loads(capabilities_text)
    if not isinstance(doc, dict):
        raise ValueError(f"{CAPABILITIES_PATH} must be a JSON object")
    updated = dict(doc)
    updated["publishedVersion"] = version
    if updated.get("nextVersion") == version:
        updated["nextVersion"] = None
    return json.dumps(updated, indent=2, ensure_ascii=False) + "\n"


def update_claims_content(claims_text: str, version: str) -> str:
    doc = json.loads(claims_text)
    if not isinstance(doc, dict):
        raise ValueError(f"{CLAIMS_PATH} must be a JSON object")
    updated = dict(doc)
    updated["publishedVersion"] = version
    updated["tag"] = f"v{version}"
    if updated.get("nextVersion") == version:
        updated["nextVersion"] = None
    return json.dumps(updated, indent=2, ensure_ascii=False) + "\n"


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
            "User-Agent": "devtype-release-promotion",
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


def fetch_file_from_branch(
    repo: str,
    branch: str,
    file_path: str,
    token: str,
    *,
    api_base: str = GITHUB_API_BASE,
) -> str:
    status, resp = github_request(
        "GET",
        f"repos/{repo}/contents/{file_path}?ref={branch}",
        token,
        api_base=api_base,
    )
    if status != 200 or not isinstance(resp, dict) or not isinstance(resp.get("content"), str):
        raise RuntimeError(f"Failed to read {file_path} from {repo}@{branch} (HTTP {status}): {resp}")
    return base64.b64decode(resp["content"]).decode("utf-8")


def build_promotion_plan(
    *,
    repo: str,
    base_branch: str,
    release_tag: str,
    dmg_sha256: str,
    cask_text: str,
    capabilities_text: str,
    claims_text: str,
) -> dict:
    version, normalized_sha = validate_inputs(release_tag, dmg_sha256)
    head_branch = f"chore/promote-{release_tag}"
    commit_message = f"chore(release): promote {release_tag} cask and publishedVersion"
    pr_title = f"chore(release): promote {release_tag} cask and publishedVersion"
    pr_body = (
        f"Automated atomic release promotion for published GitHub Release `{release_tag}`.\n\n"
        f"- Updates `{CASK_PATH}` to version `{version}` (`sha256` `{normalized_sha}`).\n"
        f"- Updates `publishedVersion` to `{version}` in `{CAPABILITIES_PATH}` and `{CLAIMS_PATH}`.\n"
        f"- Clears `nextVersion` when it matched `{version}`.\n\n"
        "Opened with a dedicated promotion token so CI (`verify-release-docs.sh --check-cask-parity`) "
        "runs automatically against this pull request before merge.\n"
    )
    return {
        "repo": repo,
        "baseBranch": base_branch,
        "headBranch": head_branch,
        "releaseTag": release_tag,
        "version": version,
        "dmgSha256": normalized_sha,
        "commitMessage": commit_message,
        "pullRequest": {
            "title": pr_title,
            "body": pr_body,
            "base": base_branch,
            "head": head_branch,
        },
        "files": [
            {"path": CASK_PATH, "content": update_cask_content(cask_text, version, normalized_sha)},
            {"path": CAPABILITIES_PATH, "content": update_capabilities_content(capabilities_text, version)},
            {"path": CLAIMS_PATH, "content": update_claims_content(claims_text, version)},
        ],
    }


def open_or_update_promotion_pr(
    plan: dict,
    token: str,
    *,
    api_base: str = GITHUB_API_BASE,
) -> dict:
    repo = plan["repo"]
    base_branch = plan["baseBranch"]
    head_branch = plan["headBranch"]

    ref_status, base_ref = github_request(
        "GET",
        f"repos/{repo}/git/ref/heads/{base_branch}",
        token,
        api_base=api_base,
    )
    if ref_status != 200 or not isinstance(base_ref, dict):
        raise RuntimeError(f"Failed to read {repo} base branch '{base_branch}' (HTTP {ref_status}): {base_ref}")
    base_commit_sha = base_ref["object"]["sha"]

    commit_status, base_commit = github_request(
        "GET",
        f"repos/{repo}/git/commits/{base_commit_sha}",
        token,
        api_base=api_base,
    )
    if commit_status != 200 or not isinstance(base_commit, dict):
        raise RuntimeError(
            f"Failed to read base commit '{base_commit_sha}' on {repo} (HTTP {commit_status}): {base_commit}"
        )
    base_tree_sha = base_commit["tree"]["sha"]

    tree_entries: list[dict] = []
    for file_spec in plan["files"]:
        blob_status, blob_resp = github_request(
            "POST",
            f"repos/{repo}/git/blobs",
            token,
            body={"content": file_spec["content"], "encoding": "utf-8"},
            api_base=api_base,
        )
        if blob_status not in (200, 201) or not isinstance(blob_resp, dict) or not isinstance(blob_resp.get("sha"), str):
            raise RuntimeError(
                f"Failed to create git blob for {file_spec['path']} (HTTP {blob_status}): {blob_resp}"
            )
        tree_entries.append(
            {
                "path": file_spec["path"],
                "mode": "100644",
                "type": "blob",
                "sha": blob_resp["sha"],
            }
        )

    tree_status, tree_resp = github_request(
        "POST",
        f"repos/{repo}/git/trees",
        token,
        body={"base_tree": base_tree_sha, "tree": tree_entries},
        api_base=api_base,
    )
    if tree_status not in (200, 201) or not isinstance(tree_resp, dict) or not isinstance(tree_resp.get("sha"), str):
        raise RuntimeError(f"Failed to create git tree on {repo} (HTTP {tree_status}): {tree_resp}")

    new_commit_status, new_commit = github_request(
        "POST",
        f"repos/{repo}/git/commits",
        token,
        body={
            "message": plan["commitMessage"],
            "tree": tree_resp["sha"],
            "parents": [base_commit_sha],
        },
        api_base=api_base,
    )
    if (
        new_commit_status not in (200, 201)
        or not isinstance(new_commit, dict)
        or not isinstance(new_commit.get("sha"), str)
    ):
        raise RuntimeError(f"Failed to create atomic commit on {repo} (HTTP {new_commit_status}): {new_commit}")
    new_commit_sha = new_commit["sha"]

    head_status, _ = github_request(
        "GET",
        f"repos/{repo}/git/ref/heads/{head_branch}",
        token,
        api_base=api_base,
    )
    if head_status == 404:
        create_ref_status, create_ref_resp = github_request(
            "POST",
            f"repos/{repo}/git/refs",
            token,
            body={"ref": f"refs/heads/{head_branch}", "sha": new_commit_sha},
            api_base=api_base,
        )
        if create_ref_status not in (200, 201):
            raise RuntimeError(
                f"Failed to create promotion branch '{head_branch}' (HTTP {create_ref_status}): {create_ref_resp}"
            )
    elif head_status == 200:
        update_ref_status, update_ref_resp = github_request(
            "PATCH",
            f"repos/{repo}/git/refs/heads/{head_branch}",
            token,
            body={"sha": new_commit_sha, "force": True},
            api_base=api_base,
        )
        if update_ref_status not in (200, 201):
            raise RuntimeError(
                f"Failed to update promotion branch '{head_branch}' (HTTP {update_ref_status}): {update_ref_resp}"
            )
    else:
        raise RuntimeError(f"Unexpected status checking promotion branch '{head_branch}': HTTP {head_status}")

    owner = repo.split("/", 1)[0]
    list_status, existing_prs = github_request(
        "GET",
        f"repos/{repo}/pulls?state=open&base={base_branch}&head={owner}:{head_branch}",
        token,
        api_base=api_base,
    )
    if list_status == 200 and isinstance(existing_prs, list) and existing_prs:
        pr = existing_prs[0]
        return {
            "action": "updated",
            "url": pr.get("html_url"),
            "number": pr.get("number"),
            "commitSha": new_commit_sha,
        }

    pr_status, pr_resp = github_request(
        "POST",
        f"repos/{repo}/pulls",
        token,
        body=plan["pullRequest"],
        api_base=api_base,
    )
    if pr_status not in (200, 201) or not isinstance(pr_resp, dict):
        raise RuntimeError(f"Failed to open promotion pull request on {repo} (HTTP {pr_status}): {pr_resp}")
    return {
        "action": "created",
        "url": pr_resp.get("html_url"),
        "number": pr_resp.get("number"),
        "commitSha": new_commit_sha,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Atomically promote Casks/devtype.rb and publishedVersion via a CI-tested pull request"
    )
    parser.add_argument("--release-tag", required=True, help="Published SemVer release tag (vMAJOR.MINOR.PATCH)")
    parser.add_argument("--dmg-sha256", required=True, help="64-char hex SHA-256 of the published DMG")
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", DEFAULT_REPO))
    parser.add_argument("--base-branch", default=DEFAULT_BASE_BRANCH)
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Build the atomic promotion plan from local files without making GitHub API calls",
    )
    parser.add_argument("--plan-out", type=Path, default=None, help="Optional path to write the promotion plan JSON")
    args = parser.parse_args(argv)

    if args.dry_run:
        root = args.repo_root.resolve()
        plan = build_promotion_plan(
            repo=args.repo,
            base_branch=args.base_branch,
            release_tag=args.release_tag,
            dmg_sha256=args.dmg_sha256,
            cask_text=(root / CASK_PATH).read_text(encoding="utf-8"),
            capabilities_text=(root / CAPABILITIES_PATH).read_text(encoding="utf-8"),
            claims_text=(root / CLAIMS_PATH).read_text(encoding="utf-8"),
        )
        if args.plan_out is not None:
            args.plan_out.parent.mkdir(parents=True, exist_ok=True)
            args.plan_out.write_text(json.dumps(plan, indent=2) + "\n", encoding="utf-8")
        print(
            json.dumps(
                {
                    "mode": "dry-run",
                    "repo": plan["repo"],
                    "baseBranch": plan["baseBranch"],
                    "headBranch": plan["headBranch"],
                    "releaseTag": plan["releaseTag"],
                    "version": plan["version"],
                    "files": [f["path"] for f in plan["files"]],
                },
                indent=2,
            )
        )
        return 0

    token = os.environ.get("RELEASE_PROMOTION_TOKEN", "").strip()
    if not token:
        print(
            "error: RELEASE_PROMOTION_TOKEN is required to open a CI-tested release promotion pull request "
            "(configure a GitHub App installation token or fine-grained PAT in the 'release' environment)",
            file=sys.stderr,
        )
        return 1

    # Always read main's files rather than the tag checkout so concurrent edits on main are preserved.
    cask_text = fetch_file_from_branch(args.repo, args.base_branch, CASK_PATH, token)
    capabilities_text = fetch_file_from_branch(args.repo, args.base_branch, CAPABILITIES_PATH, token)
    claims_text = fetch_file_from_branch(args.repo, args.base_branch, CLAIMS_PATH, token)

    plan = build_promotion_plan(
        repo=args.repo,
        base_branch=args.base_branch,
        release_tag=args.release_tag,
        dmg_sha256=args.dmg_sha256,
        cask_text=cask_text,
        capabilities_text=capabilities_text,
        claims_text=claims_text,
    )
    if args.plan_out is not None:
        args.plan_out.parent.mkdir(parents=True, exist_ok=True)
        args.plan_out.write_text(json.dumps(plan, indent=2) + "\n", encoding="utf-8")

    result = open_or_update_promotion_pr(plan, token)
    print(
        f"{result['action']} release promotion PR for {plan['releaseTag']}: "
        f"{result.get('url')} (commit {result.get('commitSha', '')[:12]})"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
