#!/usr/bin/env python3
"""Append a MarkdownEvalHarness JSON scorecard snapshot to an eval-history worktree
and emit a multi-commit Markdown trend table for GITHUB_STEP_SUMMARY."""

from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
from pathlib import Path
from typing import Any


def _safe_slug(value: str, fallback: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9_-]+", "", value or "")
    return cleaned or fallback


def _format_pct(value: float | None) -> str:
    if value is None:
        return "n/a"
    return f"{value * 100.0:.1f}%"


def _format_delta(current: float | None, previous: float | None) -> str:
    if current is None or previous is None:
        return "—"
    delta_pp = (current - previous) * 100.0
    sign = "+" if delta_pp >= 0 else ""
    return f"{sign}{delta_pp:.1f}pp"


def extract_history_entry(scorecard: dict[str, Any]) -> dict[str, Any]:
    """Extract a compact longitudinal summary record from a full JSON scorecard."""
    metadata = scorecard.get("metadata") or {}
    overall = scorecard.get("overall") or {}
    commonmark = scorecard.get("commonMark") or {}
    mermaid = scorecard.get("mermaidWebView") or {}
    docs = scorecard.get("docsCorpus") or {}
    gate = scorecard.get("gate") or {}

    return {
        "generatedAtISO8601": str(metadata.get("generatedAtISO8601") or ""),
        "gitSHA": metadata.get("gitSHA"),
        "gitRef": metadata.get("gitRef"),
        "gatePassed": bool(gate.get("passed", False)),
        "overallPassedCases": overall.get("passedCases"),
        "overallTotalCases": overall.get("totalCases"),
        "overallPassRate": overall.get("passRate"),
        "commonMarkRawPassRate": commonmark.get("rawPassRate"),
        "commonMarkPolicyAdjustedPassRate": commonmark.get("policyAdjustedPassRate"),
        "commonMarkExcludedCases": commonmark.get("excludedCases"),
        "mermaidWebViewPassedCases": mermaid.get("passedCases"),
        "mermaidWebViewTotalCases": mermaid.get("totalCases"),
        "mermaidWebViewPassRate": mermaid.get("passRate"),
        "mermaidWebViewElapsedMs": mermaid.get("totalElapsedMs"),
        "docsCorpusPassRate": docs.get("passRate"),
    }


def render_trend_markdown(entries: list[dict[str, Any]], max_rows: int = 10) -> str:
    """Render a Markdown trend table across the most recent eval-history entries."""
    recent = entries[-max_rows:] if max_rows > 0 else entries
    lines = [
        "## Markdown Conformance History Trend",
        "",
        "| Timestamp (UTC) | Commit | Policy-Adjusted CM | Delta | Raw CM | Overall | Mermaid WKWebView | Gate |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |",
    ]
    start_index = max(0, len(entries) - len(recent))
    for offset, entry in enumerate(recent):
        idx = start_index + offset
        prev = entries[idx - 1] if idx > 0 else None
        ts = str(entry.get("generatedAtISO8601") or "unknown")
        sha = str(entry.get("gitSHA") or "local")[:7]
        policy_cm = entry.get("commonMarkPolicyAdjustedPassRate")
        prev_policy_cm = prev.get("commonMarkPolicyAdjustedPassRate") if prev else None
        raw_cm = entry.get("commonMarkRawPassRate")
        overall_rate = entry.get("overallPassRate")
        mermaid_rate = entry.get("mermaidWebViewPassRate")
        mermaid_passed = entry.get("mermaidWebViewPassedCases")
        mermaid_total = entry.get("mermaidWebViewTotalCases")
        if mermaid_passed is not None and mermaid_total is not None:
            mermaid_cell = f"{mermaid_passed}/{mermaid_total} ({_format_pct(mermaid_rate)})"
        else:
            mermaid_cell = _format_pct(mermaid_rate)
        gate_cell = "PASS" if entry.get("gatePassed") else "FAIL"
        lines.append(
            f"| `{ts}` | `{sha}` | {_format_pct(policy_cm)} | "
            f"{_format_delta(policy_cm, prev_policy_cm)} | {_format_pct(raw_cm)} | "
            f"{_format_pct(overall_rate)} | {mermaid_cell} | {gate_cell} |"
        )
    lines.append("")
    return "\n".join(lines)


def publish_history(
    scorecard_path: Path,
    history_dir: Path,
    summary_out: Path | None = None,
    max_trend_rows: int = 10,
    require_mermaid_webview: bool = False,
) -> tuple[Path, list[dict[str, Any]]]:
    """Append scorecard snapshot into history_dir and optionally write trend summary."""
    scorecard = json.loads(scorecard_path.read_text(encoding="utf-8"))
    entry = extract_history_entry(scorecard)
    if require_mermaid_webview:
        total = entry.get("mermaidWebViewTotalCases")
        passed = entry.get("mermaidWebViewPassedCases")
        rate = entry.get("mermaidWebViewPassRate")
        if total is None or passed is None or rate is None or total <= 0:
            raise ValueError(
                "scorecard is missing populated mermaidWebView results "
                "(ensure MarkdownEvalHarness ran with --verify-mermaid-webview)"
            )

    history_dir.mkdir(parents=True, exist_ok=True)
    snapshots_dir = history_dir / "snapshots"
    snapshots_dir.mkdir(parents=True, exist_ok=True)

    ts_slug = _safe_slug(entry["generatedAtISO8601"].replace(":", "").replace("-", ""), "snapshot")
    sha_slug = _safe_slug(str(entry.get("gitSHA") or "local")[:12], "local")
    snapshot_file = snapshots_dir / f"{ts_slug}-{sha_slug}.json"
    shutil.copyfile(scorecard_path, snapshot_file)

    history_file = history_dir / "history.json"
    if history_file.exists():
        history_doc = json.loads(history_file.read_text(encoding="utf-8"))
        entries: list[dict[str, Any]] = list(history_doc.get("entries") or [])
    else:
        entries = []

    entry_key = (entry.get("gitSHA"), entry.get("generatedAtISO8601"))
    entries = [
        existing
        for existing in entries
        if (existing.get("gitSHA"), existing.get("generatedAtISO8601")) != entry_key
    ]
    entries.append(entry)

    payload = {
        "schemaVersion": 1,
        "entries": entries,
    }
    history_file.write_text(json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    trend_md = render_trend_markdown(entries, max_rows=max_trend_rows)
    if summary_out is not None:
        summary_out.parent.mkdir(parents=True, exist_ok=True)
        with summary_out.open("a", encoding="utf-8") as handle:
            handle.write("\n" + trend_md)

    return snapshot_file, entries


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Publish Markdown eval scorecard to eval-history.")
    parser.add_argument("--scorecard", required=True, type=Path, help="Path to JSON scorecard.")
    parser.add_argument("--history-dir", required=True, type=Path, help="Path to eval-history checkout.")
    parser.add_argument("--summary-out", type=Path, default=None, help="Path to append Markdown trend table.")
    parser.add_argument("--max-trend-rows", type=int, default=10, help="Maximum trend rows to render.")
    parser.add_argument(
        "--require-mermaid-webview",
        action="store_true",
        help="Fail if the scorecard lacks populated mermaidWebView results.",
    )
    args = parser.parse_args(argv)

    if not args.scorecard.is_file():
        print(f"error: scorecard file not found: {args.scorecard}", file=sys.stderr)
        return 1

    try:
        snapshot_file, entries = publish_history(
            scorecard_path=args.scorecard,
            history_dir=args.history_dir,
            summary_out=args.summary_out,
            max_trend_rows=args.max_trend_rows,
            require_mermaid_webview=args.require_mermaid_webview,
        )
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    print(f"Archived snapshot {snapshot_file.name} ({len(entries)} total entries)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
