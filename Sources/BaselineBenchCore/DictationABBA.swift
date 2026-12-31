import Foundation
import VoiceEvalCore

/// Which dictation engine is under test in an interleaved Tier 2 ABBA slot.
public enum DictationBenchmarkArm: String, CaseIterable, Codable, Equatable, Sendable {
    case devTypeDictation = "devtype-dictation"
    case appleBuiltInDictation = "apple-builtin-dictation"
}

/// One scheduled trial in a Tier 2 dictation ABBA comparison.
public struct DictationABBATrial: Equatable, Sendable {
    public let clipID: String
    public let round: Int
    public let slotInRound: Int
    public let arm: DictationBenchmarkArm
    public let isWarmup: Bool

    public init(
        clipID: String,
        round: Int,
        slotInRound: Int,
        arm: DictationBenchmarkArm,
        isWarmup: Bool
    ) {
        self.clipID = clipID
        self.round = round
        self.slotInRound = slotInRound
        self.arm = arm
        self.isWarmup = isWarmup
    }
}

extension ABBAPlanner {
    /// Schedules symmetric interleaved ABBA dictation rounds comparing DevType dictation
    /// against macOS built-in Dictation across committed audio clips.
    ///
    /// Even rounds execute `[DevType, Apple, Apple, DevType]`; odd rounds flip to
    /// `[Apple, DevType, DevType, Apple]` to cancel thermal drift and background daemon jitter.
    public static func scheduleDictation(
        clipIDs: [String],
        warmupRounds: Int,
        measuredRounds: Int
    ) -> [DictationABBATrial] {
        precondition(warmupRounds >= 0, "warmupRounds must be non-negative")
        precondition(measuredRounds > 0, "measuredRounds must be positive")

        var trials: [DictationABBATrial] = []
        let totalRounds = warmupRounds + measuredRounds

        for clipID in clipIDs {
            for roundIndex in 0..<totalRounds {
                let isWarmup = roundIndex < warmupRounds
                let pattern: [DictationBenchmarkArm] = roundIndex.isMultiple(of: 2)
                    ? [.devTypeDictation, .appleBuiltInDictation, .appleBuiltInDictation, .devTypeDictation]
                    : [.appleBuiltInDictation, .devTypeDictation, .devTypeDictation, .appleBuiltInDictation]

                for (slot, arm) in pattern.enumerated() {
                    trials.append(DictationABBATrial(
                        clipID: clipID,
                        round: roundIndex,
                        slotInRound: slot,
                        arm: arm,
                        isWarmup: isWarmup
                    ))
                }
            }
        }
        return trials
    }
}

/// Privacy-safe aggregate metrics for one dictation arm on a single committed clip.
public struct DictationArmMetrics: Codable, Equatable, Sendable {
    public var attempted: Int
    public var delivered: Int
    public var deliveryRate: Double
    public var wrongAppDeliveries: Int
    public var lostTextCount: Int
    public var stopToTextLatencyMs: LatencyDistribution
    public var noiseFloorMs: Double
    public var wer: Double
    public var cer: Double

    public init(
        attempted: Int,
        delivered: Int,
        deliveryRate: Double,
        wrongAppDeliveries: Int = 0,
        lostTextCount: Int = 0,
        stopToTextLatencyMs: LatencyDistribution,
        noiseFloorMs: Double,
        wer: Double,
        cer: Double
    ) {
        self.attempted = attempted
        self.delivered = delivered
        self.deliveryRate = deliveryRate
        self.wrongAppDeliveries = wrongAppDeliveries
        self.lostTextCount = lostTextCount
        self.stopToTextLatencyMs = stopToTextLatencyMs
        self.noiseFloorMs = noiseFloorMs
        self.wer = wer
        self.cer = cer
    }
}

/// Side-by-side ABBA comparison for a single committed audio fixture.
public struct DictationClipComparison: Codable, Equatable, Sendable {
    public var clipID: String
    public var category: VoiceEvalCategory
    public var noiseBand: VoiceEvalNoiseBand
    public var devType: DictationArmMetrics
    public var appleBuiltIn: DictationArmMetrics
    public var p95LatencyRatio: Double
    public var werDelta: Double
    public var passed: Bool

    public init(
        clipID: String,
        category: VoiceEvalCategory,
        noiseBand: VoiceEvalNoiseBand,
        devType: DictationArmMetrics,
        appleBuiltIn: DictationArmMetrics,
        p95LatencyRatio: Double,
        werDelta: Double,
        passed: Bool
    ) {
        self.clipID = clipID
        self.category = category
        self.noiseBand = noiseBand
        self.devType = devType
        self.appleBuiltIn = appleBuiltIn
        self.p95LatencyRatio = p95LatencyRatio
        self.werDelta = werDelta
        self.passed = passed
    }
}

/// Regression-gate ceilings for Tier 2 live Apple Dictation ABBA comparisons.
public struct DictationThresholds: Codable, Equatable, Sendable {
    public var minDevTypeDeliveryRate: Double
    public var maxWrongAppDeliveryRate: Double
    public var maxLostTextRate: Double
    public var maxP95LatencyRatio: Double
    public var maxWerDeltaVsApple: Double

    public static let `default` = DictationThresholds(
        minDevTypeDeliveryRate: 0.99,
        maxWrongAppDeliveryRate: 0.0,
        maxLostTextRate: 0.0,
        maxP95LatencyRatio: 1.5,
        maxWerDeltaVsApple: 0.05
    )

    public init(
        minDevTypeDeliveryRate: Double,
        maxWrongAppDeliveryRate: Double,
        maxLostTextRate: Double,
        maxP95LatencyRatio: Double,
        maxWerDeltaVsApple: Double
    ) {
        self.minDevTypeDeliveryRate = minDevTypeDeliveryRate
        self.maxWrongAppDeliveryRate = maxWrongAppDeliveryRate
        self.maxLostTextRate = maxLostTextRate
        self.maxP95LatencyRatio = maxP95LatencyRatio
        self.maxWerDeltaVsApple = maxWerDeltaVsApple
    }
}

public struct DictationMethodologyMetadata: Codable, Equatable, Sendable {
    public var order: String
    public var rounds: Int
    public var warmupRounds: Int
    public var corpusVersion: String
    public var virtualAudioDevice: String
    public var privacyRoute: String
    public var baselineSource: String

    public init(
        order: String = "ABBA",
        rounds: Int,
        warmupRounds: Int,
        corpusVersion: String,
        virtualAudioDevice: String,
        privacyRoute: String = "onDeviceOnly",
        baselineSource: String = "macOS Built-in Dictation"
    ) {
        self.order = order
        self.rounds = rounds
        self.warmupRounds = warmupRounds
        self.corpusVersion = corpusVersion
        self.virtualAudioDevice = virtualAudioDevice
        self.privacyRoute = privacyRoute
        self.baselineSource = baselineSource
    }
}

public struct DictationSummary: Codable, Equatable, Sendable {
    public var devTypeDeliveryRate: Double
    public var appleBuiltInDeliveryRate: Double
    public var devTypeWrongAppDeliveryRate: Double
    public var devTypeLostTextRate: Double
    public var devTypeMeanWER: Double
    public var appleBuiltInMeanWER: Double
    public var overallP95LatencyRatio: Double
    public var devTypeNoiseFloorMs: Double
    public var appleBuiltInNoiseFloorMs: Double
    public var gatePassed: Bool
    public var violations: [String]

    public init(
        devTypeDeliveryRate: Double,
        appleBuiltInDeliveryRate: Double,
        devTypeWrongAppDeliveryRate: Double,
        devTypeLostTextRate: Double,
        devTypeMeanWER: Double,
        appleBuiltInMeanWER: Double,
        overallP95LatencyRatio: Double,
        devTypeNoiseFloorMs: Double,
        appleBuiltInNoiseFloorMs: Double,
        gatePassed: Bool,
        violations: [String]
    ) {
        self.devTypeDeliveryRate = devTypeDeliveryRate
        self.appleBuiltInDeliveryRate = appleBuiltInDeliveryRate
        self.devTypeWrongAppDeliveryRate = devTypeWrongAppDeliveryRate
        self.devTypeLostTextRate = devTypeLostTextRate
        self.devTypeMeanWER = devTypeMeanWER
        self.appleBuiltInMeanWER = appleBuiltInMeanWER
        self.overallP95LatencyRatio = overallP95LatencyRatio
        self.devTypeNoiseFloorMs = devTypeNoiseFloorMs
        self.appleBuiltInNoiseFloorMs = appleBuiltInNoiseFloorMs
        self.gatePassed = gatePassed
        self.violations = violations
    }
}

/// Privacy-safe JSON artifact for Tier 2 live Apple Dictation ABBA comparisons.
public struct DictationABBAReport: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var generatedAt: String
    public var status: String
    public var commitSha: String
    public var releaseTag: String?
    public var environment: EnvironmentMetadata
    public var methodology: DictationMethodologyMetadata
    public var thresholds: DictationThresholds
    public var clips: [DictationClipComparison]
    public var summary: DictationSummary

    public init(
        schemaVersion: Int = DictationABBAReport.currentSchemaVersion,
        generatedAt: String,
        status: String = "verified",
        commitSha: String,
        releaseTag: String? = nil,
        environment: EnvironmentMetadata,
        methodology: DictationMethodologyMetadata,
        thresholds: DictationThresholds,
        clips: [DictationClipComparison],
        summary: DictationSummary
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.status = status
        self.commitSha = commitSha
        self.releaseTag = releaseTag
        self.environment = environment
        self.methodology = methodology
        self.thresholds = thresholds
        self.clips = clips
        self.summary = summary
    }

    public func encodePrettyJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(from data: Data) throws -> DictationABBAReport {
        try JSONDecoder().decode(DictationABBAReport.self, from: data)
    }
}

extension RegressionGate {
    public static func evaluateDictation(
        clips: [DictationClipComparison],
        thresholds: DictationThresholds
    ) -> GateVerdict {
        var violations: [GateViolation] = []
        if clips.isEmpty {
            return GateVerdict(
                passed: false,
                violations: [GateViolation(
                    code: "no_clips",
                    message: "no dictation clips were measured"
                )]
            )
        }

        var totalDevAttempted = 0
        var totalDevDelivered = 0
        var totalDevWrongApp = 0
        var totalDevLostText = 0
        var activeRatios: [Double] = []

        for clip in clips {
            totalDevAttempted += clip.devType.attempted
            totalDevDelivered += clip.devType.delivered
            totalDevWrongApp += clip.devType.wrongAppDeliveries
            totalDevLostText += clip.devType.lostTextCount

            if clip.devType.attempted <= 0 {
                violations.append(GateViolation(
                    code: "clip_no_trials",
                    message: "\(clip.clipID): DevType recorded 0 attempted trials"
                ))
            }
            if clip.devType.deliveryRate < thresholds.minDevTypeDeliveryRate {
                violations.append(GateViolation(
                    code: "clip_delivery_rate",
                    message: String(
                        format: "%@: DevType delivery rate %.2f%% is below ceiling %.2f%%",
                        clip.clipID,
                        clip.devType.deliveryRate * 100.0,
                        thresholds.minDevTypeDeliveryRate * 100.0
                    )
                ))
            }
            if clip.devType.wrongAppDeliveries > 0 {
                violations.append(GateViolation(
                    code: "clip_wrong_app_delivery",
                    message: "\(clip.clipID): DevType recorded \(clip.devType.wrongAppDeliveries) wrong-app delivery(s)"
                ))
            }
            if clip.devType.lostTextCount > 0 {
                violations.append(GateViolation(
                    code: "clip_lost_text",
                    message: "\(clip.clipID): DevType recorded \(clip.devType.lostTextCount) lost-text event(s)"
                ))
            }
            if clip.appleBuiltIn.delivered > 0, clip.p95LatencyRatio > 0 {
                activeRatios.append(clip.p95LatencyRatio)
                if clip.p95LatencyRatio > thresholds.maxP95LatencyRatio {
                    violations.append(GateViolation(
                        code: "clip_p95_ratio",
                        message: String(
                            format: "%@: stop-to-text p95 ratio %.2fx exceeds ceiling %.2fx (DevType %.1f ms vs Apple %.1f ms)",
                            clip.clipID,
                            clip.p95LatencyRatio,
                            thresholds.maxP95LatencyRatio,
                            clip.devType.stopToTextLatencyMs.p95,
                            clip.appleBuiltIn.stopToTextLatencyMs.p95
                        )
                    ))
                }
            }
            if clip.werDelta > thresholds.maxWerDeltaVsApple {
                violations.append(GateViolation(
                    code: "clip_wer_regression",
                    message: String(
                        format: "%@: DevType WER delta +%.4f exceeds ceiling +%.4f (DevType %.4f vs Apple %.4f)",
                        clip.clipID,
                        clip.werDelta,
                        thresholds.maxWerDeltaVsApple,
                        clip.devType.wer,
                        clip.appleBuiltIn.wer
                    )
                ))
            }
        }

        let overallDelivery = BenchmarkStatistics.deliveryRate(
            delivered: totalDevDelivered,
            attempted: totalDevAttempted
        )
        let overallWrongAppRate = BenchmarkStatistics.deliveryRate(
            delivered: totalDevWrongApp,
            attempted: totalDevAttempted
        )
        let overallLostTextRate = BenchmarkStatistics.deliveryRate(
            delivered: totalDevLostText,
            attempted: totalDevAttempted
        )

        if totalDevAttempted > 0, overallDelivery < thresholds.minDevTypeDeliveryRate {
            violations.append(GateViolation(
                code: "overall_delivery_rate",
                message: String(
                    format: "overall DevType dictation delivery rate %.2f%% is below ceiling %.2f%%",
                    overallDelivery * 100.0,
                    thresholds.minDevTypeDeliveryRate * 100.0
                )
            ))
        }
        if overallWrongAppRate > thresholds.maxWrongAppDeliveryRate {
            violations.append(GateViolation(
                code: "overall_wrong_app_delivery",
                message: String(
                    format: "overall wrong-app delivery rate %.4f exceeds ceiling %.4f",
                    overallWrongAppRate,
                    thresholds.maxWrongAppDeliveryRate
                )
            ))
        }
        if overallLostTextRate > thresholds.maxLostTextRate {
            violations.append(GateViolation(
                code: "overall_lost_text",
                message: String(
                    format: "overall lost-text rate %.4f exceeds ceiling %.4f",
                    overallLostTextRate,
                    thresholds.maxLostTextRate
                )
            ))
        }
        if let worstRatio = activeRatios.max(), worstRatio > thresholds.maxP95LatencyRatio {
            violations.append(GateViolation(
                code: "overall_p95_ratio",
                message: String(
                    format: "worst-clip stop-to-text p95 ratio %.2fx exceeds ceiling %.2fx",
                    worstRatio,
                    thresholds.maxP95LatencyRatio
                )
            ))
        }

        return GateVerdict(passed: violations.isEmpty, violations: violations)
    }

    public static func evaluateDictation(report: DictationABBAReport) -> GateVerdict {
        evaluateDictation(clips: report.clips, thresholds: report.thresholds)
    }

    public static func summarizeDictation(
        clips: [DictationClipComparison],
        thresholds: DictationThresholds
    ) -> (clips: [DictationClipComparison], summary: DictationSummary) {
        let updated = clips.map { clip -> DictationClipComparison in
            var copy = clip
            let deliveryOK = copy.devType.attempted > 0
                && copy.devType.deliveryRate >= thresholds.minDevTypeDeliveryRate
                && copy.devType.wrongAppDeliveries == 0
                && copy.devType.lostTextCount == 0
            let ratioOK = copy.appleBuiltIn.delivered == 0
                || copy.p95LatencyRatio <= thresholds.maxP95LatencyRatio
            let werOK = copy.werDelta <= thresholds.maxWerDeltaVsApple
            copy.passed = deliveryOK && ratioOK && werOK
            return copy
        }

        let verdict = evaluateDictation(clips: updated, thresholds: thresholds)
        let devAttempted = updated.reduce(0) { $0 + $1.devType.attempted }
        let devDelivered = updated.reduce(0) { $0 + $1.devType.delivered }
        let devWrongApp = updated.reduce(0) { $0 + $1.devType.wrongAppDeliveries }
        let devLostText = updated.reduce(0) { $0 + $1.devType.lostTextCount }
        let appleAttempted = updated.reduce(0) { $0 + $1.appleBuiltIn.attempted }
        let appleDelivered = updated.reduce(0) { $0 + $1.appleBuiltIn.delivered }

        let devMeanWER = updated.isEmpty
            ? 0.0
            : VoiceEvalMetrics.roundFour(updated.map(\.devType.wer).reduce(0.0, +) / Double(updated.count))
        let appleMeanWER = updated.isEmpty
            ? 0.0
            : VoiceEvalMetrics.roundFour(updated.map(\.appleBuiltIn.wer).reduce(0.0, +) / Double(updated.count))

        let worstRatio = updated
            .filter { $0.appleBuiltIn.delivered > 0 && $0.p95LatencyRatio > 0 }
            .map(\.p95LatencyRatio)
            .max() ?? 0.0

        let devNoiseFloor = updated.map(\.devType.noiseFloorMs).max() ?? 0.0
        let appleNoiseFloor = updated.map(\.appleBuiltIn.noiseFloorMs).max() ?? 0.0

        let summary = DictationSummary(
            devTypeDeliveryRate: BenchmarkStatistics.deliveryRate(
                delivered: devDelivered,
                attempted: devAttempted
            ),
            appleBuiltInDeliveryRate: BenchmarkStatistics.deliveryRate(
                delivered: appleDelivered,
                attempted: appleAttempted
            ),
            devTypeWrongAppDeliveryRate: BenchmarkStatistics.deliveryRate(
                delivered: devWrongApp,
                attempted: devAttempted
            ),
            devTypeLostTextRate: BenchmarkStatistics.deliveryRate(
                delivered: devLostText,
                attempted: devAttempted
            ),
            devTypeMeanWER: devMeanWER,
            appleBuiltInMeanWER: appleMeanWER,
            overallP95LatencyRatio: BenchmarkStatistics.roundToTwoDecimals(worstRatio),
            devTypeNoiseFloorMs: BenchmarkStatistics.roundToTenths(devNoiseFloor),
            appleBuiltInNoiseFloorMs: BenchmarkStatistics.roundToTenths(appleNoiseFloor),
            gatePassed: verdict.passed,
            violations: verdict.violations.map(\.description)
        )

        return (updated, summary)
    }
}

extension BenchmarkMarkdownRenderer {
    public static func renderDictation(_ report: DictationABBAReport) -> String {
        let shortSha = String(report.commitSha.prefix(12))
        let statusLabel = report.summary.gatePassed ? "PASS" : "FAIL"
        var lines: [String] = [
            "# DevType vs. Apple Built-in Dictation ABBA Benchmarks",
            "",
            "Interleaved **ABBA** live dictation comparison between **DevType** and **macOS Built-in Dictation** over virtual audio routing on an isolated self-hosted Apple Silicon GUI runner.",
            "",
            "## Run Provenance",
            "",
            "| Metadata | Value |",
            "|---|---|",
            "| Status | **\(statusLabel)** (`\(report.status)`) |",
            "| Generated At | `\(report.generatedAt)` |",
            "| Commit SHA | `\(shortSha)` (`\(report.commitSha)`) |",
            "| Release Tag | \(report.releaseTag.map { "`\($0)`" } ?? "n/a") |",
            "| macOS Version | \(report.environment.macOSVersion) |",
            "| Hardware Model | \(report.environment.hardwareModel) (\(report.environment.chip)) |",
            "| Virtual Audio Device | `\(report.methodology.virtualAudioDevice)` |",
            "| Corpus Version | `\(report.methodology.corpusVersion)` |",
            "| Privacy Route | `\(report.methodology.privacyRoute)` |",
            "| Methodology | `\(report.methodology.order)` (\(report.methodology.rounds) measured + \(report.methodology.warmupRounds) warmup rounds) |",
            "",
            "## Clip Comparison (DevType vs. Apple Built-in Dictation)",
            "",
            "| Clip ID | Category | Noise Band | DevType p50 / p95 (ms) | Apple p50 / p95 (ms) | Noise Floor (ms) | p95 Ratio | DevType WER | Apple WER | Delivery | Gate |",
            "|---|---|---|---:|---:|---:|---:|---:|---:|---:|---|"
        ]

        for clip in report.clips {
            let devLat = String(
                format: "%.1f / %.1f",
                clip.devType.stopToTextLatencyMs.p50,
                clip.devType.stopToTextLatencyMs.p95
            )
            let appleLat = clip.appleBuiltIn.delivered > 0
                ? String(
                    format: "%.1f / %.1f",
                    clip.appleBuiltIn.stopToTextLatencyMs.p50,
                    clip.appleBuiltIn.stopToTextLatencyMs.p95
                )
                : "n/a"
            let floorText = String(format: "%.1f / %.1f", clip.devType.noiseFloorMs, clip.appleBuiltIn.noiseFloorMs)
            let ratioText = clip.appleBuiltIn.delivered > 0
                ? String(format: "%.2fx", clip.p95LatencyRatio)
                : "n/a"
            let devWER = String(format: "%.2f%%", clip.devType.wer * 100.0)
            let appleWER = String(format: "%.2f%%", clip.appleBuiltIn.wer * 100.0)
            let deliveryText = String(format: "%.1f%%", clip.devType.deliveryRate * 100.0)
            let gateText = clip.passed ? "PASS" : "FAIL"
            lines.append(
                "| `\(clip.clipID)` | `\(clip.category.rawValue)` | `\(clip.noiseBand.rawValue)` | \(devLat) | \(appleLat) | \(floorText) | \(ratioText) | \(devWER) | \(appleWER) | \(deliveryText) | \(gateText) |"
            )
        }

        if !report.summary.violations.isEmpty {
            lines.append("")
            lines.append("## Gate Violations")
            lines.append("")
            for violation in report.summary.violations {
                lines.append("- \(violation)")
            }
        }

        lines.append("")
        return lines.joined(separator: "\n")
    }
}
