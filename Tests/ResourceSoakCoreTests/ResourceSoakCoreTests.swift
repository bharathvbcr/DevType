import Foundation
import ResourceSoakCore
import TestWindowShield
import XCTest

final class ResourceSoakCoreTests: XCTestCase {
    func testWindowShieldInstalled() {
        XCTAssertTrue(DTTestWindowShieldIsInstalled())
    }

    func testOptionsParseDefaultsAndOverrides() throws {
        let defaults = try ResourceSoakOptions.parse([])
        XCTAssertEqual(defaults.durationSeconds, 180.0)
        XCTAssertEqual(defaults.sampleIntervalSeconds, 5.0)
        XCTAssertEqual(defaults.burstIterations, 2_000)
        XCTAssertEqual(defaults.whisperModel, "tiny.en")
        XCTAssertFalse(defaults.skipWhisper)

        let custom = try ResourceSoakOptions.parse([
            "--duration", "120",
            "--interval", "10",
            "--burst-iterations", "500",
            "--burst-settle", "5",
            "--whisper-model", "base.en",
            "--whisper-port", "19090",
            "--whisper-idle", "20",
            "--skip-whisper",
            "--output", "/tmp/soak.json",
            "--release-tag", "v1.6.2"
        ])
        XCTAssertEqual(custom.durationSeconds, 120.0)
        XCTAssertEqual(custom.sampleIntervalSeconds, 10.0)
        XCTAssertEqual(custom.burstIterations, 500)
        XCTAssertEqual(custom.burstSettleSeconds, 5.0)
        XCTAssertEqual(custom.whisperModel, "base.en")
        XCTAssertEqual(custom.whisperPort, 19_090)
        XCTAssertEqual(custom.whisperIdleSeconds, 20.0)
        XCTAssertTrue(custom.skipWhisper)
        XCTAssertEqual(custom.outputPath, "/tmp/soak.json")
        XCTAssertEqual(custom.releaseTag, "v1.6.2")
    }

    func testOptionsRejectInvalidArguments() {
        XCTAssertThrowsError(try ResourceSoakOptions.parse(["--whisper-model", "large"]))
        XCTAssertThrowsError(try ResourceSoakOptions.parse(["--duration", "1"]))
        XCTAssertThrowsError(try ResourceSoakOptions.parse(["--unknown-flag"]))
    }

    func testMemoryGrowthSlopeLinearRegression() {
        // 4 samples: sample 0 is warm-up, samples 1..3 grow by 1 MiB per minute.
        let mib: UInt64 = 1_048_576
        let samples = [
            makeSample(elapsed: 0, footprint: 20 * mib, cpuUser: 0.1, cpuSys: 0.05),
            makeSample(elapsed: 60, footprint: 30 * mib, cpuUser: 0.2, cpuSys: 0.1),
            makeSample(elapsed: 120, footprint: 31 * mib, cpuUser: 0.3, cpuSys: 0.15),
            makeSample(elapsed: 180, footprint: 32 * mib, cpuUser: 0.4, cpuSys: 0.2)
        ]

        let slope = ResourceSoakStatistics.memoryGrowthSlopeBytesPerMinute(samples: samples)
        XCTAssertEqual(slope, Double(mib), accuracy: 1.0)

        let cpu = ResourceSoakStatistics.steadyStateCPUPercent(samples: samples)
        // deltaCPU = (0.4 + 0.2) - (0.1 + 0.05) = 0.45s over 180s = 0.25%
        XCTAssertEqual(cpu, 0.25, accuracy: 0.01)
    }

    func testExpansionBurstSummaryComputesRetainedDelta() {
        let summary = ResourceSoakStatistics.summarizeExpansionBurst(
            iterations: 2_000,
            matchedCount: 2_000,
            durationSeconds: 1.25,
            preBurstPhysFootprintBytes: 40_000_000,
            peakPhysFootprintBytes: 52_000_000,
            postSettlePhysFootprintBytes: 41_500_000
        )
        XCTAssertEqual(summary.postBurstRetainedDeltaBytes, 1_500_000)
        XCTAssertEqual(summary.peakPhysFootprintBytes, 52_000_000)
    }

    func testReportJSONRoundTrip() throws {
        let sample = makeSample(elapsed: 5.0, footprint: 42_000_000, cpuUser: 0.1, cpuSys: 0.05)
        let report = ResourceSoakReport(
            generatedAt: "2026-12-15T00:00:00Z",
            buildConfiguration: "release",
            releaseTag: "v1.6.2",
            environment: ResourceSoakEnvironment(
                macOSVersion: "Version 15.0",
                hardwareModel: "Mac15,6",
                chip: "Apple M3 Pro",
                physicalMemoryBytes: 18 * 1_073_741_824,
                processorCount: 11
            ),
            configuration: ResourceSoakConfiguration(
                durationSeconds: 180,
                sampleIntervalSeconds: 5,
                burstIterations: 2_000,
                burstSettleSeconds: 10,
                whisperModelID: "tiny.en",
                whisperIdleSeconds: 15,
                timerCadences: ["SecureInputMonitor=350ms"]
            ),
            idle: ResourceSoakStatistics.summarizeIdle(samples: [sample]),
            expansionBurst: ResourceSoakStatistics.summarizeExpansionBurst(
                iterations: 2_000,
                matchedCount: 2_000,
                durationSeconds: 1.5,
                preBurstPhysFootprintBytes: 42_000_000,
                peakPhysFootprintBytes: 48_000_000,
                postSettlePhysFootprintBytes: 43_000_000
            ),
            whisperServer: WhisperServerStageSummary(
                status: .skipped,
                modelID: "tiny.en",
                catalogModelBytes: 77_704_715,
                skipReason: "whisper_binary_not_installed"
            ),
            samples: [sample]
        )

        let encoded = try report.encodeJSON()
        let decoded = try JSONDecoder().decode(ResourceSoakReport.self, from: encoded)
        XCTAssertEqual(decoded, report)
    }

    private func makeSample(
        elapsed: Double,
        footprint: UInt64,
        cpuUser: Double,
        cpuSys: Double
    ) -> ResourceSoakSample {
        ResourceSoakSample(
            elapsedSeconds: elapsed,
            stage: .idle,
            hostPhysFootprintBytes: footprint,
            hostResidentBytes: footprint,
            hostPeakResidentBytes: footprint,
            hostCompressedBytes: 0,
            hostCPUUserSeconds: cpuUser,
            hostCPUSystemSeconds: cpuSys,
            hostCPUUsagePercent: 0.2,
            hostThreadCount: 6,
            childActive: false,
            childPhysFootprintBytes: nil,
            childResidentBytes: nil,
            governorEvictions: 0
        )
    }
}
