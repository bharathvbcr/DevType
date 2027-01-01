#!/usr/bin/env python3
"""Append a Markdown release benchmark JSON report snapshot to a benchmark-history
worktree and emit a multi-commit latency trend table for GITHUB_STEP_SUMMARY."""

from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
from pathlib import Path
from typing import Any

TREND_COLUMNS: tuple[tuple[str, str], ...] = (
    ("markdown.single_doc_compile", "Single Doc (ms)"),
    ("markdown.large_doc_preview", "Large Preview (ms)"),
    ("markdown.large_doc_preview_html", "Large HTML (ms)"),
    ("markdown.rich_doc_preview_html", "Rich GFM HTML (ms)"),
    ("markdown.docs_corpus_preview_html", "Docs Corpus HTML (ms)"),
    ("markdown.webview_mermaid_preview_render", "Mermaid 1x (ms)"),
    ("markdown.webview_mermaid_multi_diagram_render", "Mermaid 4x (ms)"),
)

# Legacy metric IDs preserved for historical snapshots on the benchmark-history branch.
LEGACY_METRIC_FALLBACKS: dict[str, tuple[str, ...]] = {
    "markdown.docs_corpus_preview_html": ("markdown.docs_corpus_preview_html_42",),
}


def _lookup_metric(metrics: dict[str, Any] | None, metric_id: str) -> float | None:
    if not isinstance(metrics, dict):
        return None
    if metric_id in metrics:
        return metrics.get(metric_id)
    for legacy_id in LEGACY_METRIC_FALLBACKS.get(metric_id, ()):
        if legacy_id in metrics:
            return metrics.get(legacy_id)
    return None


def _safe_slug(value: str, fallback: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9_-]+", "", value or "")
    return cleaned or fallback


def _format_ms_with_delta(current: float | None, previous: float | None) -> str:
    if current is None:
        return "n/a"
    base = f"{current:.2f}"
    if previous is None or previous <= 0:
        return base
    pct = ((current - previous) / previous) * 100.0
    sign = "+" if pct >= 0 else ""
    return f"{base} ({sign}{pct:.1f}%)"


def extract_history_entry(report: dict[str, Any]) -> dict[str, Any]:
    """Extract a compact longitudinal latency record from a benchmark report JSON."""
    raw_metrics = report.get("metrics") or {}
    metrics_ms: dict[str, float] = {}
    for metric_id, payload in sorted(raw_metrics.items()):
        if not isinstance(payload, dict):
            continue
        measured = payload.get("measured_ms")
        if isinstance(measured, (int, float)) and not isinstance(measured, bool):
            metrics_ms[str(metric_id)] = round(float(measured), 4)

    retried = report.get("retried_metrics")
    retried_list = [str(item) for item in retried] if isinstance(retried, list) else []

    return {
        "generatedAtISO8601": str(report.get("generated_at") or ""),
        "gitSHA": report.get("git_sha"),
        "configuration": report.get("configuration"),
        "tier": report.get("tier"),
        "executedTests": report.get("executed_tests"),
        "metrics": metrics_ms,
        "retriedMetrics": sorted(retried_list),
    }


def render_trend_markdown(entries: list[dict[str, Any]], max_rows: int = 10) -> str:
    """Render a multi-commit Markdown latency trend table across recent snapshots."""
    recent = entries[-max_rows:] if max_rows > 0 else entries
    headers = ["Timestamp (UTC)", "Commit"] + [label for _, label in TREND_COLUMNS]
    aligns = ["---", "---"] + ["---:" for _ in TREND_COLUMNS]
    lines = [
        "## Markdown Benchmark Latency Trend",
        "",
        "| " + " | ".join(headers) + " |",
        "| " + " | ".join(aligns) + " |",
    ]

    start_index = max(0, len(entries) - len(recent))
    for offset, entry in enumerate(recent):
        idx = start_index + offset
        prev = entries[idx - 1] if idx > 0 else None
        prev_metrics = prev.get("metrics") if isinstance(prev, dict) else None
        cur_metrics = entry.get("metrics") if isinstance(entry.get("metrics"), dict) else {}

        ts = str(entry.get("generatedAtISO8601") or "unknown")
        sha = str(entry.get("gitSHA") or "local")[:7]
        cells = [f"`{ts}`", f"`{sha}`"]
        for metric_id, _ in TREND_COLUMNS:
            cur_val = _lookup_metric(cur_metrics, metric_id)
            prev_val = _lookup_metric(prev_metrics, metric_id)
            cells.append(_format_ms_with_delta(cur_val, prev_val))
        lines.append("| " + " | ".join(cells) + " |")

    lines.append("")
    return "\n".join(lines)


def publish_history(
    report_path: Path,
    history_dir: Path,
    summary_out: Path | None = None,
    max_trend_rows: int = 10,
) -> tuple[Path, list[dict[str, Any]]]:
    """Append benchmark report snapshot into history_dir and optionally write trend summary."""
    report = json.loads(report_path.read_text(encoding="utf-8"))
    entry = extract_history_entry(report)

    history_dir.mkdir(parents=True, exist_ok=True)
    snapshots_dir = history_dir / "snapshots"
    snapshots_dir.mkdir(parents=True, exist_ok=True)

    ts_slug = _safe_slug(
        entry["generatedAtISO8601"].replace(":", "").replace("-", ""),
        "snapshot",
    )
    sha_slug = _safe_slug(str(entry.get("gitSHA") or "local")[:12], "local")
    snapshot_file = snapshots_dir / f"{ts_slug}-{sha_slug}.json"
    shutil.copyfile(report_path, snapshot_file)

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
    history_file.write_text(
        json.dumps(payload, indent=2, sort_keys=True) + "\n",
        encoding="utf-8",
    )

    trend_md = render_trend_markdown(entries, max_rows=max_trend_rows)
    if summary_out is not None:
        summary_out.parent.mkdir(parents=True, exist_ok=True)
        with summary_out.open("a", encoding="utf-8") as handle:
            handle.write("\n" + trend_md)

    return snapshot_file, entries


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Publish Markdown benchmark report to benchmark-history."
    )
    parser.add_argument(
        "--report",
        required=True,
        type=Path,
        help="Path to benchmark-report-markdown.json.",
    )
    parser.add_argument(
        "--history-dir",
        required=True,
        type=Path,
        help="Path to benchmark-history checkout.",
    )
    parser.add_argument(
        "--summary-out",
        type=Path,
        default=None,
        help="Path to append Markdown latency trend table.",
    )
    parser.add_argument(
        "--max-trend-rows",
        type=int,
        default=10,
        help="Maximum trend rows to render.",
    )
    args = parser.parse_args(argv)

    if not args.report.is_file():
        print(f"error: benchmark report file not found: {args.report}", file=sys.stderr)
        return 1

    snapshot_file, entries = publish_history(
        report_path=args.report,
        history_dir=args.history_dir,
        summary_out=args.summary_out,
        max_trend_rows=args.max_trend_rows,
    )
    print(f"Archived snapshot {snapshot_file.name} ({len(entries)} total entries)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
