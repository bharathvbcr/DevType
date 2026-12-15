import Foundation

/// Renders `docs/BENCHMARKS.md` from a verified `BaselineBenchmarkReport`.
public enum BenchmarkMarkdownRenderer {
    public static func render(_ report: BaselineBenchmarkReport) -> String {
        let shortSha = String(report.commitSha.prefix(12))
        let statusLabel = report.summary.gatePassed ? "PASS" : "FAIL"
        var lines: [String] = [
            "# DevType vs. macOS Built-in Text Replacement Benchmarks",
            "",
            "Automated end-to-end HID benchmark comparing **DevType** against macOS built-in Text Replacement (`NSUserReplacementItems`) using interleaved **ABBA** rounds on an isolated self-hosted macOS GUI runner.",
            "",
            "## Latest Verified Run",
            "",
            "| Metadata | Value |",
            "|---|---|",
            "| Status | **\(statusLabel)** (`\(report.status)`) |",
            "| Generated At | `\(report.generatedAt)` |",
            "| Commit SHA | `\(shortSha)` (`\(report.commitSha)`) |",
            "| Release Tag | \(report.releaseTag.map { "`\($0)`" } ?? "n/a") |",
            "| macOS Version | \(report.environment.macOSVersion) |",
            "| Hardware Model | \(report.environment.hardwareModel) (\(report.environment.chip)) |",
            "| Keyboard Layout | `\(report.environment.keyboardLayout)` |",
            "| Runner Isolation | `\(report.environment.runnerIsolation)` |",
            "| Methodology | `\(report.methodology.order)` (\(report.methodology.rounds) measured rounds + \(report.methodology.warmupRounds) warmup, seed `\(report.methodology.seed)`) |",
            "",
            "## Surface Comparison (DevType vs. macOS Built-in Text Replacement)",
            "",
            "| Surface | DevType Delivery | macOS Built-in Delivery | DevType p50 / p95 (ms) | macOS p50 / p95 (ms) | p95 Ratio | Gate |",
            "|---|---:|---:|---:|---:|---:|---|"
        ]

        for surface in report.surfaces {
            let devDelivery = String(
                format: "%.1f%% (%d/%d)",
                surface.devType.deliveryRate * 100.0,
                surface.devType.delivered,
                surface.devType.attempted
            )
            let macDelivery = String(
                format: "%.1f%% (%d/%d)",
                surface.macOSBaseline.deliveryRate * 100.0,
                surface.macOSBaseline.delivered,
                surface.macOSBaseline.attempted
            )
            let devLatency = String(
                format: "%.1f / %.1f",
                surface.devType.latencyMs.p50,
                surface.devType.latencyMs.p95
            )
            let macLatency = surface.macOSBaseline.delivered > 0
                ? String(
                    format: "%.1f / %.1f",
                    surface.macOSBaseline.latencyMs.p50,
                    surface.macOSBaseline.latencyMs.p95
                )
                : "n/a (not delivered)"
            let ratioText = surface.macOSBaseline.delivered > 0
                ? String(format: "%.2fx", surface.p95LatencyRatio)
                : "n/a"
            let gateText = surface.passed ? "PASS" : "FAIL"
            lines.append("| \(surface.label) | \(devDelivery) | \(macDelivery) | \(devLatency) | \(macLatency) | \(ratioText) | \(gateText) |")
        }

        lines.append(contentsOf: [
            "",
            "## Resident Memory (RSS)",
            "",
            "| Metric | Measured | Ceiling |",
            "|---|---:|---:|",
            String(format: "| DevType RSS | %.1f MB | — |", report.memory.devTypeRssMB),
            String(format: "| macOS Text Replacement Daemon RSS | %.1f MB | — |", report.memory.macOSBaselineDaemonRssMB),
            String(format: "| RSS Overhead | %.1f MB | <= %.1f MB |", report.memory.rssOverheadMB, report.thresholds.maxRssOverheadMB),
            "",
            "## Regression-Gate Ceilings",
            "",
            String(format: "- **DevType delivery rate:** >= %.1f%% overall and per surface", report.thresholds.minDevTypeDeliveryRate * 100.0),
            String(format: "- **p95 latency ratio (DevType / macOS):** <= %.2fx on surfaces where macOS built-in Text Replacement delivers", report.thresholds.maxP95LatencyRatio),
            String(format: "- **Resident memory overhead:** <= %.1f MB above the macOS baseline daemon", report.thresholds.maxRssOverheadMB),
            ""
        ])

        if let liveExpansions = report.liveExpansions, !liveExpansions.isEmpty {
            lines.append(contentsOf: [
                "",
                "## Live Expansion Stage Latencies (p50 / p90 ms)",
                "",
                "| Surface | Scenario | Delivery | Total p50 / p90 | AX Gate p90 | Macro p90 | RTF p90 | Erase p90 | Paste Hold p90 |",
                "|---|---|---:|---:|---:|---:|---:|---:|---:|"
            ])
            for item in liveExpansions {
                let delivery = String(
                    format: "%.1f%% (%d/%d)",
                    item.deliveryRate * 100.0,
                    item.delivered,
                    item.attempted
                )
                let p50 = item.stageLatenciesMs.p50
                let p90 = item.stageLatenciesMs.p90
                lines.append(String(
                    format: "| `%@` | %@ | %@ | %.1f / %.1f | %.1f | %.1f | %.1f | %.1f | %.1f |",
                    item.surface.rawValue,
                    item.label,
                    delivery,
                    p50.total,
                    p90.total,
                    p90.axGate,
                    p90.macroRender,
                    p90.rtfCompile,
                    p90.erase,
                    p90.pasteHold
                ))
            }
        }

        if !report.summary.violations.isEmpty {
            lines.append("## Gate Violations")
            lines.append("")
            for violation in report.summary.violations {
                lines.append("- \(violation)")
            }
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }
}
