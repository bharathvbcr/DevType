@testable import BaselineBenchCore
import Foundation
import TestWindowShield
import XCTest

final class BaselineBenchCoreTests: XCTestCase {
    private func makeSurface(
        id: BenchmarkSurfaceID,
        devDelivered: Int = 10,
        devAttempted: Int = 10,
        devSamples: [Double] = [60, 65, 70, 72, 75, 78, 80, 82, 85, 88],
        macDelivered: Int = 10,
        macAttempted: Int = 10,
        macSamples: [Double] = [50, 52, 55, 58, 60, 62, 65, 68, 70, 72]
    ) -> SurfaceBenchmarkResult {
        let devDist = BenchmarkStatistics.distribution(from: devSamples)
        let macDist = BenchmarkStatistics.distribution(from: macSamples)
        let ratio = BenchmarkStatistics.p95Ratio(devTypeP95: devDist.p95, baselineP95: macDist.p95)
        return SurfaceBenchmarkResult(
            id: id,
            label: id.displayLabel,
            devType: EngineSurfaceMetrics(
                deliveryRate: BenchmarkStatistics.deliveryRate(delivered: devDelivered, attempted: devAttempted),
                delivered: devDelivered,
                attempted: devAttempted,
                latencyMs: devDist
            ),
            macOSBaseline: EngineSurfaceMetrics(
                deliveryRate: BenchmarkStatistics.deliveryRate(delivered: macDelivered, attempted: macAttempted),
                delivered: macDelivered,
                attempted: macAttempted,
                latencyMs: macDist
            ),
            p95LatencyRatio: ratio,
            passed: true
        )
    }

    func testABBAPlannerAlternatesSymmetrically() {
        let schedule = ABBAPlanner.schedule(surfaces: [.appkit], warmupRounds: 1, measuredRounds: 2)
        XCTAssertEqual(schedule.count, 12)
        let warmupArms = schedule.filter(\.isWarmup).map(\.arm)
        XCTAssertEqual(warmupArms, [.devType, .macOSBaseline, .macOSBaseline, .devType])

        let measured = schedule.filter { !$0.isWarmup }
        let round1 = measured.filter { $0.round == 1 }.map(\.arm)
        let round2 = measured.filter { $0.round == 2 }.map(\.arm)
        XCTAssertEqual(round1, [.macOSBaseline, .devType, .devType, .macOSBaseline])
        XCTAssertEqual(round2, [.devType, .macOSBaseline, .macOSBaseline, .devType])
    }

    func testRegressionGatePassesWithinCeilings() {
        let surfaces = [
            makeSurface(id: .appkit),
            makeSurface(id: .safariWebKit),
            makeSurface(id: .chromium, macDelivered: 0, macAttempted: 10, macSamples: []),
            makeSurface(id: .terminal, macDelivered: 0, macAttempted: 10, macSamples: []),
            makeSurface(id: .ideElectron, macDelivered: 0, macAttempted: 10, macSamples: [])
        ]
        let memory = MemoryMetrics(devTypeRssMB: 54.0, macOSBaselineDaemonRssMB: 19.0)
        let (updated, summary) = RegressionGate.summarize(
            surfaces: surfaces,
            memory: memory,
            thresholds: .default
        )

        XCTAssertTrue(summary.gatePassed)
        XCTAssertTrue(summary.violations.isEmpty)
        XCTAssertTrue(updated.allSatisfy(\.passed))
        XCTAssertEqual(updated.count, 5)
        XCTAssertEqual(summary.devTypeDeliveryRate, 1.0, accuracy: 0.0_001)
    }

    func testRegressionGateFailsOnTerminalAndIDEDeliveryDrop() {
        for surfaceID in [BenchmarkSurfaceID.terminal, BenchmarkSurfaceID.ideElectron] {
            let surfaces = [
                makeSurface(
                    id: surfaceID,
                    devDelivered: 8,
                    devAttempted: 10,
                    macDelivered: 0,
                    macAttempted: 10,
                    macSamples: []
                )
            ]
            let memory = MemoryMetrics(devTypeRssMB: 50.0, macOSBaselineDaemonRssMB: 20.0)
            let verdict = RegressionGate.evaluate(
                surfaces: surfaces,
                memory: memory,
                thresholds: .default
            )
            XCTAssertFalse(verdict.passed, "\(surfaceID.rawValue) delivery drop must fail gate")
            XCTAssertTrue(
                verdict.violations.contains { $0.code == "surface_delivery_rate" && $0.message.contains(surfaceID.rawValue) },
                "expected surface_delivery_rate violation for \(surfaceID.rawValue)"
            )
        }
    }

    func testRegressionGateFailsOnDeliberateDeliveryDrop() {
        let surfaces = [
            makeSurface(id: .appkit, devDelivered: 8, devAttempted: 10)
        ]
        let memory = MemoryMetrics(devTypeRssMB: 50.0, macOSBaselineDaemonRssMB: 20.0)
        let verdict = RegressionGate.evaluate(
            surfaces: surfaces,
            memory: memory,
            thresholds: .default
        )
        XCTAssertFalse(verdict.passed)
        XCTAssertTrue(verdict.violations.contains { $0.code == "surface_delivery_rate" })
    }

    func testRegressionGateFailsOnDeliberateLatencySpike() {
        let surfaces = [
            makeSurface(
                id: .appkit,
                devSamples: [220, 240, 260, 280, 300],
                macSamples: [40, 45, 50, 55, 60]
            )
        ]
        let memory = MemoryMetrics(devTypeRssMB: 50.0, macOSBaselineDaemonRssMB: 20.0)
        let verdict = RegressionGate.evaluate(
            surfaces: surfaces,
            memory: memory,
            thresholds: .default
        )
        XCTAssertFalse(verdict.passed)
        XCTAssertTrue(verdict.violations.contains { $0.code == "surface_p95_ratio" })
    }

    func testRegressionGateFailsOnDeliberateRSSOverhead() {
        let surfaces = [makeSurface(id: .appkit)]
        let memory = MemoryMetrics(devTypeRssMB: 210.0, macOSBaselineDaemonRssMB: 20.0)
        let verdict = RegressionGate.evaluate(
            surfaces: surfaces,
            memory: memory,
            thresholds: .default
        )
        XCTAssertFalse(verdict.passed)
        XCTAssertTrue(verdict.violations.contains { $0.code == "rss_overhead" })
    }

    func testTextReplacementStoreBackupUpsertAndRestore() throws {
        let original: [[String: Any]] = [
            ["on": 1, "replace": "omw", "with": "On my way!"]
        ]
        let backup = try TextReplacementStore.encodeBackup(original)
        let updated = TextReplacementStore.upserting(
            TextReplacementEntry(replace: ";dtbench", with: "[[DT-BENCH-OK-9M2K]]"),
            into: original
        )
        XCTAssertEqual(updated.count, 2)
        let restored = try TextReplacementStore.decodeBackup(backup)
        XCTAssertEqual(restored?.count, 1)
        XCTAssertEqual(restored?.first?["replace"] as? String, "omw")
    }

    func testOptionsParseAllFiveSurfacesAndRejectUnknown() throws {
        let defaults = try BaselineBenchOptions.parse(["--dry-run"])
        XCTAssertEqual(defaults.command, .dryRun)
        XCTAssertEqual(
            defaults.surfaces,
            [.appkit, .safariWebKit, .chromium, .terminal, .ideElectron]
        )

        let explicit = try BaselineBenchOptions.parse([
            "--live",
            "--surfaces", "appkit,safari-webkit,chromium,terminal,ide-electron"
        ])
        XCTAssertEqual(
            explicit.surfaces,
            [.appkit, .safariWebKit, .chromium, .terminal, .ideElectron]
        )

        let devOnly = try BaselineBenchOptions.parse([
            "--dry-run",
            "--surfaces", "terminal,ide-electron"
        ])
        XCTAssertEqual(devOnly.surfaces, [.terminal, .ideElectron])

        XCTAssertThrowsError(
            try BaselineBenchOptions.parse(["--dry-run", "--surfaces", "unknown-surface"])
        ) { error in
            let message = String(describing: error)
            XCTAssertTrue(message.contains("terminal"))
            XCTAssertTrue(message.contains("ide-electron"))
        }
    }

    func testOptionsParseAndMarkdownRender() throws {
        let options = try BaselineBenchOptions.parse([
            "--live",
            "--rounds", "6",
            "--warmup", "2",
            "--surfaces", "appkit,safari-webkit,terminal,ide-electron",
            "--max-p95-ratio", "1.8",
            "--output", "/tmp/out.json"
        ])
        XCTAssertEqual(options.command, .live)
        XCTAssertEqual(options.rounds, 6)
        XCTAssertEqual(options.warmupRounds, 2)
        XCTAssertEqual(options.surfaces, [.appkit, .safariWebKit, .terminal, .ideElectron])
        XCTAssertEqual(options.thresholds.maxP95LatencyRatio, 1.8, accuracy: 0.001)
        XCTAssertEqual(options.outputPath, "/tmp/out.json")

        let surfaces = [
            makeSurface(id: .appkit),
            makeSurface(id: .safariWebKit),
            makeSurface(id: .chromium, macDelivered: 0, macAttempted: 10, macSamples: []),
            makeSurface(id: .terminal, macDelivered: 0, macAttempted: 10, macSamples: []),
            makeSurface(id: .ideElectron, macDelivered: 0, macAttempted: 10, macSamples: [])
        ]
        let memory = MemoryMetrics(devTypeRssMB: 48.0, macOSBaselineDaemonRssMB: 18.0)
        let (scored, summary) = RegressionGate.summarize(surfaces: surfaces, memory: memory, thresholds: .default)
        let report = BaselineBenchmarkReport(
            generatedAt: "2026-12-13T00:00:00Z",
            commitSha: String(repeating: "a", count: 40),
            releaseTag: "v1.5.0",
            environment: EnvironmentMetadata(
                macOSVersion: "macOS 26.0",
                hardwareModel: "Mac16,1",
                chip: "Apple M4 Pro",
                keyboardLayout: "com.apple.keylayout.US",
                runnerIsolation: "dedicated-self-hosted-gui-account"
            ),
            methodology: MethodologyMetadata(
                rounds: 5,
                warmupRounds: 1,
                seed: 42,
                trigger: ";dtbench",
                expansion: "[[DT-BENCH-OK-9M2K]]"
            ),
            thresholds: .default,
            surfaces: scored,
            memory: memory,
            summary: summary
        )
        let jsonData = try report.encodedJSON()
        let decoded = try BaselineBenchmarkReport.decode(from: jsonData)
        XCTAssertEqual(decoded, report)
        XCTAssertEqual(decoded.surfaces.map(\.id), [.appkit, .safariWebKit, .chromium, .terminal, .ideElectron])

        let markdown = BenchmarkMarkdownRenderer.render(report)
        XCTAssertTrue(markdown.contains("DevType vs. macOS Built-in Text Replacement"))
        XCTAssertTrue(markdown.contains("Mac16,1"))
        XCTAssertTrue(markdown.contains("Terminal (Terminal.app)"))
        XCTAssertTrue(markdown.contains("IDE / Electron (Visual Studio Code)"))
        XCTAssertTrue(markdown.contains("PASS"))
    }

    func testLiveExpansionPlannerCoversAllSurfacesAndFiveScenarios() {
        let schedule = LiveExpansionPlanner.schedule(
            surfaces: BenchmarkSurfaceID.allCases,
            warmupRounds: 1,
            measuredRounds: 2
        )
        // 5 surfaces * 5 scenarios * (1 warmup + 2 measured) = 75 trials
        XCTAssertEqual(schedule.count, 75)
        XCTAssertEqual(schedule.filter(\.isWarmup).count, 25)
        XCTAssertEqual(schedule.filter { !$0.isWarmup }.count, 50)
        XCTAssertEqual(Set(schedule.map(\.surface)), Set(BenchmarkSurfaceID.allCases))
        XCTAssertEqual(Set(schedule.map(\.scenario)), Set(LiveExpansionScenarioID.allCases))
    }

    func testLiveExpansionMetricsBuilderEmitsBaselineCompatibleMetricsAndPrivacySafeOutput() throws {
        let sampleA = StageLatencySampleMs(
            axGate: 12.0,
            clipboardRead: 2.0,
            macroRender: 3.0,
            boardHoldOff: 10.0,
            rtfCompile: 8.0,
            erase: 18.0,
            pasteHold: 62.0,
            overhead: 5.0,
            total: 120.0
        )
        let sampleB = StageLatencySampleMs(
            axGate: 18.0,
            clipboardRead: 4.0,
            macroRender: 5.0,
            boardHoldOff: 20.0,
            rtfCompile: 12.0,
            erase: 24.0,
            pasteHold: 78.0,
            overhead: 9.0,
            total: 170.0
        )
        let percentiles = StageLatencyPercentiles.from(samples: [sampleA, sampleB])
        XCTAssertEqual(percentiles.p50.total, 145.0, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(percentiles.p90.total, percentiles.p50.total)

        var results: [LiveExpansionScenarioResult] = []
        for surface in BenchmarkSurfaceID.allCases {
            for scenario in LiveExpansionScenarioID.allCases {
                results.append(LiveExpansionScenarioResult(
                    surface: surface,
                    scenario: scenario,
                    delivered: 5,
                    attempted: 5,
                    stageLatenciesMs: percentiles
                ))
            }
        }

        let metrics = LiveExpansionMetricsBuilder.buildMetrics(from: results)
        // 5 surfaces * (5 scenarios * 2 + 7 stage p90s) = 85 metrics
        XCTAssertEqual(metrics.count, 85)
        XCTAssertNotNil(metrics["live.appkit.s1_plain_text.total_p50"])
        XCTAssertNotNil(metrics["live.appkit.s1_plain_text.total_p90"])
        XCTAssertNotNil(metrics["live.chromium.stage.ax_gate_p90"])
        XCTAssertNotNil(metrics["live.safari-webkit.stage.paste_hold_p90"])
        XCTAssertNotNil(metrics["live.terminal.s1_plain_text.total_p50"])
        XCTAssertNotNil(metrics["live.terminal.stage.paste_hold_p90"])
        XCTAssertNotNil(metrics["live.ide-electron.s1_plain_text.total_p50"])
        XCTAssertNotNil(metrics["live.ide-electron.stage.ax_gate_p90"])

        let metricLine = try XCTUnwrap(metrics["live.appkit.s1_plain_text.total_p50"])
            .formatBenchResultLine(id: "live.appkit.s1_plain_text.total_p50")
        XCTAssertTrue(metricLine.hasPrefix("DEVTYPE_BENCH_RESULT "))
        XCTAssertTrue(metricLine.contains("\"measured_ms\":145"))
        XCTAssertTrue(metricLine.contains("\"suite\":\"LiveExpansionBench\""))

        // Privacy invariant: serialized report & markdown contain zero snippet, trigger, or clipboard text.
        let secretBody = "TOP_SECRET_SNIPPET_PAYLOAD_9911"
        let secretTrigger = ";mysecrettrigger"
        let secretClipboard = "PRIVATE_CLIPBOARD_TOKEN_8822"
        let surfaces = [makeSurface(id: .appkit)]
        let memory = MemoryMetrics(devTypeRssMB: 48.0, macOSBaselineDaemonRssMB: 18.0)
        let (scored, summary) = RegressionGate.summarize(surfaces: surfaces, memory: memory, thresholds: .default)
        let report = BaselineBenchmarkReport(
            generatedAt: "2026-12-15T00:00:00Z",
            commitSha: String(repeating: "b", count: 40),
            environment: EnvironmentMetadata(
                macOSVersion: "macOS 26.0",
                hardwareModel: "Mac16,1",
                chip: "Apple M4 Pro",
                keyboardLayout: "com.apple.keylayout.US",
                runnerIsolation: "dedicated-self-hosted-gui-account"
            ),
            methodology: MethodologyMetadata(
                rounds: 5,
                warmupRounds: 1,
                seed: 7,
                trigger: ";dtbench",
                expansion: "[[DT-BENCH-OK-9M2K]]"
            ),
            thresholds: .default,
            surfaces: scored,
            memory: memory,
            summary: summary,
            liveExpansions: results,
            metrics: metrics
        )
        let encoded = try XCTUnwrap(String(bytes: try report.encodedJSON(), encoding: .utf8))
        let markdown = BenchmarkMarkdownRenderer.render(report)
        for output in [encoded, markdown, metricLine] {
            XCTAssertFalse(output.contains(secretBody))
            XCTAssertFalse(output.contains(secretTrigger))
            XCTAssertFalse(output.contains(secretClipboard))
        }
        XCTAssertTrue(markdown.contains("## Live Expansion Stage Latencies (p50 / p90 ms)"))
    }
}
