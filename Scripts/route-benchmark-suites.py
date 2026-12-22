#!/usr/bin/env python3
"""Map changed repository paths to extended (full-only) PR benchmark suites.

Determines which of the 8 extended benchmark suites (excluded from the core
10-suite `benchmark-pr` tier) should run in blocking paired mode on a pull
request. Changes to shared core modules, build manifests, or benchmark
infrastructure route all 8 extended suites so transitive regressions cannot
bypass the path router.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import pathlib
import subprocess
import sys

EXTENDED_SUITES: tuple[str, ...] = (
    "AIMarkdownStripperTests",
    "FollowThroughBenchmarkTests",
    "LocalAITransformBenchmarkTests",
    "PaletteSearchBenchmarkTests",
    "PostPasteActionCoordinatorTests",
    "SnippetStoreAsyncMutationTests",
    "VoiceDictationFinishBenchmarkTests",
    "VoiceStreamingBenchmarkTests",
    "VoiceSynthesisBenchmarkTests",
)

# Shared core modules, build/CI configuration, and benchmark harness files
# whose changes can transitively affect any extended benchmark suite.
SHARED_CORE_PATTERNS: tuple[str, ...] = (
    "Package.swift",
    "Package.resolved",
    ".github/workflows/ci.yml",
    "Scripts/run-benchmarks.sh",
    "Scripts/run-benchmark-gate.py",
    "Scripts/check-benchmark-baseline.py",
    "Scripts/route-benchmark-suites.py",
    "Scripts/calibrate-benchmark-baseline.py",
    "docs/benchmarks/hosted-macos-26-baseline.json",
    "Tests/BenchmarkTestSupport/*",
    "Tests/TestWindowShield/*",
    "Tests/DevTypeBenchmarkTests/BenchmarkGate+XCTest.swift",
    "Sources/ExpanderEngine/Models/SnippetModel.swift",
    "Sources/ExpanderEngine/Models/SnippetGroupTree.swift",
    "Sources/ExpanderEngine/Models/LibraryLocation.swift",
    "Sources/ExpanderEngine/Models/SupportDirectory.swift",
    "Sources/ExpanderEngine/Models/PersistedFileLoader.swift",
    "Sources/ExpanderEngine/Models/FilePermissions.swift",
    "Sources/ExpanderEngine/Logging/*",
    "Sources/ExpanderEngine/Engine/UnfairLock.swift",
    "Sources/ExpanderEngine/Engine/SaturatingArithmetic.swift",
    "Sources/ExpanderEngine/Engine/ResourceGovernor.swift",
)

# Domain-specific path glob patterns mapped to each of the 8 extended suites.
SUITE_PATH_PATTERNS: dict[str, tuple[str, ...]] = {
    "AIMarkdownStripperTests": (
        "Sources/ExpanderEngine/AI/*",
        "Tests/DevTypeBenchmarkTests/AIMarkdownStripperBenchmarkTests.swift",
        "Tests/ExpanderEngineTests/*AIMarkdown*",
        "Tests/ExpanderEngineTests/*MarkdownStripper*",
    ),
    "FollowThroughBenchmarkTests": (
        "Sources/DevTypeAppCore/MacroPalette*",
        "Sources/DevTypeAppCore/ConflictResolverSnapshot.swift",
        "Sources/DevTypeAppCore/SnippetConflictResolverSheet.swift",
        "Sources/DevTypeAppCore/Palette*",
        "Sources/DevTypeAppCore/InlineSearchPanel.swift",
        "Sources/ExpanderEngine/Macros/*",
        "Sources/ExpanderEngine/Localization/*",
        "Tests/DevTypeBenchmarkTests/FollowThroughBenchmarkTests.swift",
    ),
    "LocalAITransformBenchmarkTests": (
        "Sources/ExpanderEngine/AI/*",
        "Sources/DevTypeAppCore/AI*",
        "Sources/AIEvalCore/*",
        "Tests/DevTypeBenchmarkTests/LocalAITransformBenchmarkTests.swift",
        "Tests/AIEvalCoreTests/*",
    ),
    "PaletteSearchBenchmarkTests": (
        "Sources/DevTypeAppCore/Palette*",
        "Sources/DevTypeAppCore/InlineSearchPanel.swift",
        "Sources/DevTypeAppCore/MacroPalette*",
        "Sources/DevTypeAppCore/SnippetListFilter.swift",
        "Sources/DevTypeAppCore/SnippetManagerFilter.swift",
        "Sources/DevTypeAppCore/TokenizedFilter.swift",
        "Sources/ExpanderEngine/Matching/*",
        "Tests/DevTypeBenchmarkTests/PaletteSearchBenchmarkTests.swift",
    ),
    "PostPasteActionCoordinatorTests": (
        "Sources/ExpanderEngine/Engine/PostPasteActionCoordinator.swift",
        "Sources/ExpanderEngine/Engine/TextInjectionPipeline*",
        "Sources/ExpanderEngine/Engine/EventTapEngine*",
        "Sources/ExpanderEngine/Engine/Delivery*",
        "Sources/ExpanderEngine/Engine/PasteboardBroker.swift",
        "Sources/ExpanderEngine/Engine/BoardHoldOff.swift",
        "Tests/DevTypeBenchmarkTests/PostPasteActionCoordinatorBenchmarkTests.swift",
    ),
    "SnippetStoreAsyncMutationTests": (
        "Sources/ExpanderEngine/Models/SnippetStore*",
        "Sources/ExpanderEngine/Models/Library*",
        "Sources/ExpanderEngine/Models/DebouncedSidecarWriter.swift",
        "Sources/DevTypeAppCore/SnippetManager*Mutation*",
        "Tests/DevTypeBenchmarkTests/SnippetStoreAsyncMutationBenchmarkTests.swift",
    ),
    "VoiceDictationFinishBenchmarkTests": (
        "Sources/ExpanderEngine/Voice/*",
        "Sources/DevTypeAppCore/Voice*",
        "Sources/DevTypeAppCore/Dictation*",
        "Sources/DevTypeAppCore/TranscriptionStudio*",
        "Sources/DevTypeAppCore/RecentDictations*",
        "Sources/DevTypeAppCore/RecoveredDictation*",
        "Sources/DevTypeAppCore/InlineSpeech*",
        "Sources/DevTypeAppCore/SpeechPlayback*",
        "Sources/DevTypeAppCore/SpokenWord*",
        "Tests/DevTypeBenchmarkTests/VoiceDictationFinishBenchmarkTests.swift",
    ),
    "VoiceStreamingBenchmarkTests": (
        "Sources/ExpanderEngine/Voice/*",
        "Sources/DevTypeAppCore/Voice*",
        "Sources/DevTypeAppCore/Dictation*",
        "Tests/DevTypeBenchmarkTests/VoiceStreamingBenchmarkTests.swift",
    ),
    "VoiceSynthesisBenchmarkTests": (
        "Sources/ExpanderEngine/Voice/*",
        "Sources/DevTypeAppCore/Voice*",
        "Tests/DevTypeBenchmarkTests/VoiceSynthesisBenchmarkTests.swift",
    ),
}


def _normalize_path(raw: str) -> str:
    cleaned = raw.strip().replace("\\", "/")
    while cleaned.startswith("./"):
        cleaned = cleaned[2:]
    return cleaned


def _matches_any(path: str, patterns: tuple[str, ...]) -> bool:
    for pattern in patterns:
        if fnmatch.fnmatch(path, pattern):
            return True
    return False


def route_paths(paths: list[str], *, all_suites: bool = False) -> dict[str, object]:
    """Return routing decision for a list of repository-relative changed paths."""
    normalized = sorted({_normalize_path(p) for p in paths if _normalize_path(p)})
    if all_suites:
        suites = list(EXTENDED_SUITES)
        return {
            "should_run": True,
            "suites": suites,
            "suites_csv": ",".join(suites),
            "suite_count": len(suites),
            "reason": "all-suites-requested",
            "matched_shared_core": [],
        }

    matched_shared = [p for p in normalized if _matches_any(p, SHARED_CORE_PATTERNS)]
    if matched_shared:
        suites = list(EXTENDED_SUITES)
        return {
            "should_run": True,
            "suites": suites,
            "suites_csv": ",".join(suites),
            "suite_count": len(suites),
            "reason": "shared-core-change",
            "matched_shared_core": matched_shared,
        }

    routed: set[str] = set()
    for path in normalized:
        for suite, patterns in SUITE_PATH_PATTERNS.items():
            if _matches_any(path, patterns):
                routed.add(suite)

    suites = sorted(routed)
    return {
        "should_run": bool(suites),
        "suites": suites,
        "suites_csv": ",".join(suites),
        "suite_count": len(suites),
        "reason": "domain-path-match" if suites else "no-extended-paths-changed",
        "matched_shared_core": [],
    }


def _changed_paths_from_git(repo_root: pathlib.Path, base_ref: str, head_ref: str) -> list[str]:
    result = subprocess.run(
        ["git", "-C", str(repo_root), "diff", "--name-only", f"{base_ref}...{head_ref}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise RuntimeError(f"git diff {base_ref}...{head_ref} failed: {detail}")
    return [line.strip() for line in result.stdout.splitlines() if line.strip()]


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Route changed PR paths to extended benchmark suites."
    )
    parser.add_argument(
        "--base-ref",
        default=None,
        help="Base git ref/SHA for git diff --name-only <base>...<head>.",
    )
    parser.add_argument(
        "--head-ref",
        default="HEAD",
        help="Head git ref/SHA for git diff (default: HEAD).",
    )
    parser.add_argument(
        "--repo-root",
        type=pathlib.Path,
        default=pathlib.Path(__file__).resolve().parent.parent,
        help="Git repository root (default: repo root).",
    )
    parser.add_argument(
        "--paths",
        nargs="*",
        default=None,
        help="Explicit list of changed repository-relative paths.",
    )
    parser.add_argument(
        "--paths-file",
        type=pathlib.Path,
        default=None,
        help="Optional newline-delimited file of changed paths.",
    )
    parser.add_argument(
        "--all-suites",
        action="store_true",
        help="Force routing all 8 extended suites (e.g. run-benchmarks PR label).",
    )
    parser.add_argument(
        "--github-output",
        type=pathlib.Path,
        default=None,
        help="Optional $GITHUB_OUTPUT file path to append step outputs.",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)

    paths: list[str] = []
    if args.paths:
        paths.extend(args.paths)
    if args.paths_file is not None:
        try:
            paths.extend(args.paths_file.read_text(encoding="utf-8").splitlines())
        except OSError as exc:
            print(f"error: failed to read --paths-file {args.paths_file}: {exc}", file=sys.stderr)
            return 2
    if args.base_ref is not None and not args.all_suites:
        try:
            paths.extend(_changed_paths_from_git(args.repo_root.resolve(), args.base_ref, args.head_ref))
        except RuntimeError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2

    decision = route_paths(paths, all_suites=args.all_suites)

    if args.github_output is not None:
        args.github_output.parent.mkdir(parents=True, exist_ok=True)
        with args.github_output.open("a", encoding="utf-8") as handle:
            handle.write(f"should_run={'true' if decision['should_run'] else 'false'}\n")
            handle.write(f"suites={decision['suites_csv']}\n")
            handle.write(f"suite_count={decision['suite_count']}\n")
            handle.write(f"reason={decision['reason']}\n")

    print(json.dumps(decision, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
