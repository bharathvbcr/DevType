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
            makeSurface(id: .chromium, macDelivered: 0, macAttempted: 10, macSamples: [])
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
        XCTAssertEqual(summary.devTypeDeliveryRate, 1.0, accuracy: 0.0_001)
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

    func testOptionsParseAndMarkdownRender() throws {
        let options = try BaselineBenchOptions.parse([
            "--live",
            "--rounds", "6",
            "--warmup", "2",
            "--surfaces", "appkit,safari-webkit",
            "--max-p95-ratio", "1.8",
            "--output", "/tmp/out.json"
        ])
        XCTAssertEqual(options.command, .live)
        XCTAssertEqual(options.rounds, 6)
        XCTAssertEqual(options.warmupRounds, 2)
        XCTAssertEqual(options.surfaces, [.appkit, .safariWebKit])
        XCTAssertEqual(options.thresholds.maxP95LatencyRatio, 1.8, accuracy: 0.001)
        XCTAssertEqual(options.outputPath, "/tmp/out.json")

        let surfaces = [makeSurface(id: .appkit)]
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

        let markdown = BenchmarkMarkdownRenderer.render(report)
        XCTAssertTrue(markdown.contains("DevType vs. macOS Built-in Text Replacement"))
        XCTAssertTrue(markdown.contains("Mac16,1"))
        XCTAssertTrue(markdown.contains("PASS"))
    }
}
