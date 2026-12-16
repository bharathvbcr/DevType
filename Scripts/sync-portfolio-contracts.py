#!/usr/bin/env python3
"""Build and send a repository_dispatch event notifying Portfolio-VBCR of a DevType release.

DevType never stores a Portfolio-VBCR Contents: write PAT. Instead, DevType publishes
checksummed contract assets on the GitHub Release and dispatches a lightweight
`devtype-release-published` event so Portfolio-VBCR pulls and verifies those assets
using its own built-in GITHUB_TOKEN.
"""

from __future__ import annotations

import argparse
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
DEFAULT_SOURCE_REPO = "bharathvbcr/DevType"
DEFAULT_TARGET_REPO = "bharathvbcr/Portfolio-VBCR"
DISPATCH_EVENT_TYPE = "devtype-release-published"
GITHUB_API_BASE = "https://api.github.com"


def load_contract_files(repo_root: Path, release_tag: str | None = None) -> tuple[dict, dict, str, str]:
    claims_path = repo_root / CLAIMS_REL
    capabilities_path = repo_root / CAPABILITIES_REL
    if not claims_path.is_file():
        raise FileNotFoundError(f"Missing claims contract: {claims_path}")
    if not capabilities_path.is_file():
        raise FileNotFoundError(f"Missing capabilities manifest: {capabilities_path}")

    claims_text = claims_path.read_text(encoding="utf-8")
    capabilities_text = capabilities_path.read_text(encoding="utf-8")
    claims = json.loads(claims_text)
    capabilities = json.loads(capabilities_text)

    if not isinstance(claims, dict) or claims.get("schemaVersion") != 2:
        raise ValueError(f"{CLAIMS_REL} must be a schemaVersion 2 JSON object")
    if not isinstance(capabilities, dict):
        raise ValueError(f"{CAPABILITIES_REL} must be a JSON object")

    claims_tag = claims.get("tag")
    claims_version = claims.get("version")
    capabilities_version = capabilities.get("version")
    if not isinstance(claims_tag, str) or not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", claims_tag):
        raise ValueError(f"{CLAIMS_REL} has invalid SemVer tag: {claims_tag!r}")
    if claims_version != claims_tag[1:]:
        raise ValueError(f"{CLAIMS_REL} version {claims_version!r} disagrees with tag {claims_tag!r}")
    if capabilities_version != claims_version:
        raise ValueError(
            f"{CAPABILITIES_REL} version {capabilities_version!r} disagrees with {CLAIMS_REL} version {claims_version!r}"
        )
    if release_tag is not None and claims_tag != release_tag:
        raise ValueError(f"{CLAIMS_REL} tag {claims_tag!r} disagrees with requested release tag {release_tag!r}")

    return claims, capabilities, claims_text, capabilities_text


def build_dispatch_payload(
    repo_root: Path,
    *,
    release_tag: str | None = None,
    source_repo: str = DEFAULT_SOURCE_REPO,
    target_repo: str = DEFAULT_TARGET_REPO,
) -> dict:
    claims, _capabilities, claims_text, capabilities_text = load_contract_files(repo_root, release_tag=release_tag)
    tag = claims["tag"]
    version = claims["version"]
    commit = claims["commit"]
    claims_sha256 = hashlib.sha256(claims_text.encode("utf-8")).hexdigest()
    capabilities_sha256 = hashlib.sha256(capabilities_text.encode("utf-8")).hexdigest()

    return {
        "targetRepo": target_repo,
        "eventType": DISPATCH_EVENT_TYPE,
        "clientPayload": {
            "sourceRepo": source_repo,
            "releaseTag": tag,
            "version": version,
            "commit": commit,
            "assets": {
                "devtype-claims.json": claims_sha256,
                "devtype-capabilities.json": capabilities_sha256,
            },
        },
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
            "User-Agent": "devtype-release-contract-dispatch",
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


def send_repository_dispatch(payload: dict, token: str, *, api_base: str = GITHUB_API_BASE) -> dict:
    repo = payload["targetRepo"]
    status, resp = github_request(
        "POST",
        f"repos/{repo}/dispatches",
        token,
        body={
            "event_type": payload["eventType"],
            "client_payload": payload["clientPayload"],
        },
        api_base=api_base,
    )
    if status not in (200, 201, 204):
        raise RuntimeError(f"Failed to send repository_dispatch to {repo} (HTTP {status}): {resp}")
    return {
        "action": "dispatched",
        "targetRepo": repo,
        "eventType": payload["eventType"],
        "releaseTag": payload["clientPayload"]["releaseTag"],
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Notify Portfolio-VBCR of a DevType release via repository_dispatch")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--release-tag", default=None, help="Expected SemVer release tag (vMAJOR.MINOR.PATCH)")
    parser.add_argument("--source-repo", default=DEFAULT_SOURCE_REPO)
    parser.add_argument("--target-repo", default=DEFAULT_TARGET_REPO)
    parser.add_argument("--dry-run", action="store_true", help="Validate contracts and emit dispatch payload without network calls")
    parser.add_argument("--dispatch", action="store_true", help="Send repository_dispatch event (default when not --dry-run)")
    parser.add_argument("--payload-out", type=Path, default=None, help="Optional path to write the dispatch payload JSON")
    args = parser.parse_args(argv)

    payload = build_dispatch_payload(
        args.repo_root.resolve(),
        release_tag=args.release_tag,
        source_repo=args.source_repo,
        target_repo=args.target_repo,
    )

    if args.payload_out is not None:
        args.payload_out.parent.mkdir(parents=True, exist_ok=True)
        args.payload_out.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    if args.dry_run:
        print(json.dumps({"mode": "dry-run", **payload}, indent=2))
        return 0

    token = os.environ.get("PORTFOLIO_DISPATCH_TOKEN", "").strip()
    if not token:
        print(
            f"::notice::PORTFOLIO_DISPATCH_TOKEN is not configured; "
            f"Portfolio-VBCR's scheduled pull workflow will ingest {payload['clientPayload']['releaseTag']}."
        )
        return 0

    result = send_repository_dispatch(payload, token)
    print(
        f"dispatched {result['eventType']} to {result['targetRepo']} for {result['releaseTag']}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
