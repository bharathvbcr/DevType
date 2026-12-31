import ExpanderEngine
import Foundation

public struct VoiceReliabilitySummary: Codable, Equatable, Sendable {
    public let injectedFaultScenarios: Int
    public let recoveredSessions: Int
    public let crashRecoveryRate: Double
    public let deliveryAttempts: Int
    public let wrongAppDeliveries: Int
    public let wrongAppDeliveryRate: Double
    public let lostTextCount: Int
    public let lostTextRate: Double

    public init(
        injectedFaultScenarios: Int,
        recoveredSessions: Int,
        deliveryAttempts: Int,
        wrongAppDeliveries: Int,
        lostTextCount: Int
    ) {
        self.injectedFaultScenarios = injectedFaultScenarios
        self.recoveredSessions = recoveredSessions
        self.crashRecoveryRate = injectedFaultScenarios > 0
            ? VoiceEvalMetrics.roundFour(Double(recoveredSessions) / Double(injectedFaultScenarios))
            : 1.0
        self.deliveryAttempts = deliveryAttempts
        self.wrongAppDeliveries = wrongAppDeliveries
        self.wrongAppDeliveryRate = deliveryAttempts > 0
            ? VoiceEvalMetrics.roundFour(Double(wrongAppDeliveries) / Double(deliveryAttempts))
            : 0.0
        self.lostTextCount = lostTextCount
        self.lostTextRate = deliveryAttempts > 0
            ? VoiceEvalMetrics.roundFour(Double(lostTextCount) / Double(deliveryAttempts))
            : 0.0
    }
}

public struct VoiceStageLatencySummary: Codable, Equatable, Sendable {
    public let sampleCount: Int
    public let audioFinalizeMs: EmpiricalNoiseFloor
    public let flacEncodeMs: EmpiricalNoiseFloor
    public let recognitionMs: EmpiricalNoiseFloor
    public let correctionMs: EmpiricalNoiseFloor
    public let diffMs: EmpiricalNoiseFloor
    public let deliveryMs: EmpiricalNoiseFloor
    public let totalStopToInsertMs: EmpiricalNoiseFloor

    public init(
        sampleCount: Int,
        audioFinalizeMs: EmpiricalNoiseFloor,
        flacEncodeMs: EmpiricalNoiseFloor,
        recognitionMs: EmpiricalNoiseFloor,
        correctionMs: EmpiricalNoiseFloor,
        diffMs: EmpiricalNoiseFloor,
        deliveryMs: EmpiricalNoiseFloor,
        totalStopToInsertMs: EmpiricalNoiseFloor
    ) {
        self.sampleCount = sampleCount
        self.audioFinalizeMs = audioFinalizeMs
        self.flacEncodeMs = flacEncodeMs
        self.recognitionMs = recognitionMs
        self.correctionMs = correctionMs
        self.diffMs = diffMs
        self.deliveryMs = deliveryMs
        self.totalStopToInsertMs = totalStopToInsertMs
    }

    public static func from(
        traces: [VoiceFinishLatencyTrace],
        minimumNoiseFloorMs: Double = 1.0
    ) -> VoiceStageLatencySummary {
        VoiceStageLatencySummary(
            sampleCount: traces.count,
            audioFinalizeMs: EmpiricalNoiseFloor.compute(
                samples: traces.compactMap(\.audioFinalizeMs),
                minimumFloor: minimumNoiseFloorMs
            ),
            flacEncodeMs: EmpiricalNoiseFloor.compute(
                samples: traces.compactMap(\.flacEncodeMs),
                minimumFloor: minimumNoiseFloorMs
            ),
            recognitionMs: EmpiricalNoiseFloor.compute(
                samples: traces.compactMap(\.recognitionMs),
                minimumFloor: minimumNoiseFloorMs
            ),
            correctionMs: EmpiricalNoiseFloor.compute(
                samples: traces.compactMap(\.correctionMs),
                minimumFloor: minimumNoiseFloorMs
            ),
            diffMs: EmpiricalNoiseFloor.compute(
                samples: traces.compactMap(\.diffMs),
                minimumFloor: minimumNoiseFloorMs
            ),
            deliveryMs: EmpiricalNoiseFloor.compute(
                samples: traces.compactMap(\.deliveryMs),
                minimumFloor: minimumNoiseFloorMs
            ),
            totalStopToInsertMs: EmpiricalNoiseFloor.compute(
                samples: traces.map(\.totalStopToInsertMs),
                minimumFloor: minimumNoiseFloorMs
            )
        )
    }
}

public struct VoiceProviderEvalResult: Codable, Equatable, Sendable {
    public let speechProvider: VoiceTerminalDiagnostic.Provider
    public let correctionProvider: VoiceTerminalDiagnostic.Provider
    public let privacyRoute: PrivacyRoute
    public let clipScores: [ClipScore]
    public let aggregateQuality: AggregateQualityMetrics
    public let byCategory: [String: AggregateQualityMetrics]
    public let byNoiseBand: [String: AggregateQualityMetrics]
    public let stageLatency: VoiceStageLatencySummary
    public let gateVerdict: VoiceGateVerdict?

    public init(
        speechProvider: VoiceTerminalDiagnostic.Provider,
        correctionProvider: VoiceTerminalDiagnostic.Provider,
        privacyRoute: PrivacyRoute,
        clipScores: [ClipScore],
        stageLatency: VoiceStageLatencySummary,
        gateVerdict: VoiceGateVerdict? = nil
    ) {
        self.speechProvider = speechProvider
        self.correctionProvider = correctionProvider
        self.privacyRoute = privacyRoute
        self.clipScores = clipScores
        self.aggregateQuality = VoiceEvalMetrics.aggregate(clipScores)
        self.byCategory = VoiceEvalMetrics.aggregateByCategory(clipScores)
        self.byNoiseBand = VoiceEvalMetrics.aggregateByNoiseBand(clipScores)
        self.stageLatency = stageLatency
        self.gateVerdict = gateVerdict
    }
}

/// Privacy-safe Tier 1 voice evaluation report.
///
/// Emits only numeric metrics, corpus clip IDs, categories, noise bands, and finite provider
/// enums — deliberately zero transcript strings, clipboard contents, or local user paths.
public struct VoiceEvalReport: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let generatedAt: String
    public let corpusVersion: String
    public let privacyRoute: PrivacyRoute
    public let provenance: VoiceBaselineCalibration
    public let providers: [VoiceProviderEvalResult]
    public let reliability: VoiceReliabilitySummary
    public let passed: Bool

    public init(
        schemaVersion: Int = VoiceEvalReport.currentSchemaVersion,
        generatedAt: String,
        corpusVersion: String,
        privacyRoute: PrivacyRoute = .onDeviceOnly,
        provenance: VoiceBaselineCalibration,
        providers: [VoiceProviderEvalResult],
        reliability: VoiceReliabilitySummary,
        passed: Bool
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.corpusVersion = corpusVersion
        self.privacyRoute = privacyRoute
        self.provenance = provenance
        self.providers = providers
        self.reliability = reliability
        self.passed = passed
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decodeJSON(_ data: Data) throws -> VoiceEvalReport {
        try JSONDecoder().decode(VoiceEvalReport.self, from: data)
    }
}

public enum VoiceEvalMarkdownRenderer {
    public static func render(_ report: VoiceEvalReport) -> String {
        let status = report.passed ? "PASS" : "FAIL"
        var lines: [String] = [
            "# DevType Tier 1 Voice Evaluation Report",
            "",
            "| Metadata | Value |",
            "|---|---|",
            "| Status | **\(status)** |",
            "| Generated At | `\(report.generatedAt)` |",
            "| Corpus Version | `\(report.corpusVersion)` |",
            "| Privacy Route | `\(report.privacyRoute.rawValue)` |",
            "| Commit SHA | `\(String(report.provenance.gitSHA.prefix(12)))` |",
            "| macOS Version | `\(report.provenance.macosVersion)` |",
            "| Hardware Model | `\(report.provenance.hardwareModel)` |",
            "| Calibration Samples | `\(report.provenance.sampleCount)` (`\(report.provenance.method)`) |",
            "",
            "## Provider Quality & Stop-to-Text Latency",
            "",
            "| Speech Provider | Corrector | Raw WER | Post WER | Post CER | Span Pres. | Dict Match | Silent FP | Stop-to-Text Median / Noise Floor (ms) |",
            "|---|---|---:|---:|---:|---:|---:|---:|---:|"
        ]

        for provider in report.providers {
            let q = provider.aggregateQuality
            let lat = provider.stageLatency.totalStopToInsertMs
            lines.append(String(
                format: "| `%@` | `%@` | %.2f%% | %.2f%% | %.2f%% | %.2f%% | %.2f%% | %.2f%% | %.1f / %.1f |",
                provider.speechProvider.rawValue,
                provider.correctionProvider.rawValue,
                q.rawWER * 100.0,
                q.postCorrectionWER * 100.0,
                q.postCorrectionCER * 100.0,
                q.protectedSpanPreservationRate * 100.0,
                q.dictionaryExactMatchRate * 100.0,
                q.silentFalsePositiveRate * 100.0,
                lat.median,
                lat.noiseFloor
            ))
        }

        let rel = report.reliability
        lines.append(contentsOf: [
            "",
            "## Fault Injection & Delivery Reliability",
            "",
            "| Metric | Value |",
            "|---|---:|",
            String(
                format: "| Crash Recovery Rate | %.2f%% (%d/%d) |",
                rel.crashRecoveryRate * 100.0,
                rel.recoveredSessions,
                rel.injectedFaultScenarios
            ),
            String(
                format: "| Wrong-App Delivery Rate | %.2f%% (%d/%d) |",
                rel.wrongAppDeliveryRate * 100.0,
                rel.wrongAppDeliveries,
                rel.deliveryAttempts
            ),
            String(
                format: "| Lost-Text Rate | %.2f%% (%d/%d) |",
                rel.lostTextRate * 100.0,
                rel.lostTextCount,
                rel.deliveryAttempts
            ),
            ""
        ])

        for provider in report.providers {
            if let verdict = provider.gateVerdict, !verdict.violations.isEmpty {
                lines.append("### Gate Violations (`\(provider.speechProvider.rawValue)`)")
                lines.append("")
                for violation in verdict.violations {
                    lines.append("- \(violation)")
                }
                lines.append("")
            }
        }

        return lines.joined(separator: "\n")
    }
}
