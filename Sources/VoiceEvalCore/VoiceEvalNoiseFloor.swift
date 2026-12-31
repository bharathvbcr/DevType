import Foundation

/// Empirical baseline and noise floor computed from repeated calibration samples using the
/// median-and-range method matching `docs/benchmarks/hosted-macos-26-baseline.json`.
public struct EmpiricalNoiseFloor: Codable, Equatable, Sendable {
    public let sampleCount: Int
    public let median: Double
    public let min: Double
    public let max: Double
    public let range: Double
    public let noiseFloor: Double

    public init(
        sampleCount: Int,
        median: Double,
        min: Double,
        max: Double,
        range: Double,
        noiseFloor: Double
    ) {
        self.sampleCount = sampleCount
        self.median = median
        self.min = min
        self.max = max
        self.range = range
        self.noiseFloor = noiseFloor
    }

    public static func compute(
        samples: [Double],
        minimumFloor: Double = 1.0
    ) -> EmpiricalNoiseFloor {
        let sorted = samples.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else {
            return EmpiricalNoiseFloor(
                sampleCount: 0,
                median: 0.0,
                min: 0.0,
                max: 0.0,
                range: 0.0,
                noiseFloor: minimumFloor
            )
        }
        let medianValue: Double
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            medianValue = (sorted[mid - 1] + sorted[mid]) / 2.0
        } else {
            medianValue = sorted[mid]
        }
        let minVal = sorted.first ?? 0.0
        let maxVal = sorted.last ?? 0.0
        let rangeVal = Swift.max(0.0, maxVal - minVal)
        let floorVal = Swift.max(rangeVal, minimumFloor)
        return EmpiricalNoiseFloor(
            sampleCount: sorted.count,
            median: roundThree(medianValue),
            min: roundThree(minVal),
            max: roundThree(maxVal),
            range: roundThree(rangeVal),
            noiseFloor: roundThree(floorVal)
        )
    }

    private static func roundThree(_ value: Double) -> Double {
        (value * 1_000.0).rounded() / 1_000.0
    }
}

public struct VoiceBaselineCalibration: Codable, Equatable, Sendable {
    public let method: String
    public let pureRelease: Bool
    public let sampleCount: Int
    public let runner: String
    public let gitSHA: String
    public let macosVersion: String
    public let hardwareModel: String
    public let measuredAt: String
    public let provisional: Bool

    public init(
        method: String = "median_and_empirical_noise_floor",
        pureRelease: Bool = true,
        sampleCount: Int,
        runner: String,
        gitSHA: String,
        macosVersion: String,
        hardwareModel: String,
        measuredAt: String,
        provisional: Bool = false
    ) {
        self.method = method
        self.pureRelease = pureRelease
        self.sampleCount = sampleCount
        self.runner = runner
        self.gitSHA = gitSHA
        self.macosVersion = macosVersion
        self.hardwareModel = hardwareModel
        self.measuredAt = measuredAt
        self.provisional = provisional
    }
}

public struct VoiceMetricBaseline: Codable, Equatable, Sendable {
    public let baseline: Double
    public let ceiling: Double
    public let noiseFloor: Double
    public let provenance: String

    public init(
        baseline: Double,
        ceiling: Double,
        noiseFloor: Double,
        provenance: String
    ) {
        self.baseline = baseline
        self.ceiling = ceiling
        self.noiseFloor = noiseFloor
        self.provenance = provenance
    }
}

public struct VoiceQualityThresholds: Codable, Equatable, Sendable {
    public let maxRawWER: Double
    public let maxRawCER: Double
    public let maxPostCorrectionWER: Double
    public let maxPostCorrectionCER: Double
    public let minProtectedSpanPreservationRate: Double
    public let minDictionaryExactMatchRate: Double
    public let maxSilentFalsePositiveRate: Double
    public let maxWrongAppDeliveryRate: Double
    public let maxLostTextRate: Double
    public let minCrashRecoveryRate: Double

    public static let `default` = VoiceQualityThresholds(
        maxRawWER: 0.25,
        maxRawCER: 0.15,
        maxPostCorrectionWER: 0.18,
        maxPostCorrectionCER: 0.10,
        minProtectedSpanPreservationRate: 0.95,
        minDictionaryExactMatchRate: 0.90,
        maxSilentFalsePositiveRate: 0.05,
        maxWrongAppDeliveryRate: 0.0,
        maxLostTextRate: 0.0,
        minCrashRecoveryRate: 1.0
    )

    public init(
        maxRawWER: Double,
        maxRawCER: Double,
        maxPostCorrectionWER: Double,
        maxPostCorrectionCER: Double,
        minProtectedSpanPreservationRate: Double,
        minDictionaryExactMatchRate: Double,
        maxSilentFalsePositiveRate: Double,
        maxWrongAppDeliveryRate: Double,
        maxLostTextRate: Double,
        minCrashRecoveryRate: Double
    ) {
        self.maxRawWER = maxRawWER
        self.maxRawCER = maxRawCER
        self.maxPostCorrectionWER = maxPostCorrectionWER
        self.maxPostCorrectionCER = maxPostCorrectionCER
        self.minProtectedSpanPreservationRate = minProtectedSpanPreservationRate
        self.minDictionaryExactMatchRate = minDictionaryExactMatchRate
        self.maxSilentFalsePositiveRate = maxSilentFalsePositiveRate
        self.maxWrongAppDeliveryRate = maxWrongAppDeliveryRate
        self.maxLostTextRate = maxLostTextRate
        self.minCrashRecoveryRate = minCrashRecoveryRate
    }
}

public struct VoiceEvalBaseline: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let defaultMaxRegressionFactor: Double
    public let calibration: VoiceBaselineCalibration
    public let thresholds: VoiceQualityThresholds
    public let latencyMetrics: [String: VoiceMetricBaseline]

    public init(
        schemaVersion: Int = 1,
        corpusVersion: String = "1.0.0",
        defaultMaxRegressionFactor: Double = 2.0,
        calibration: VoiceBaselineCalibration,
        thresholds: VoiceQualityThresholds = .default,
        latencyMetrics: [String: VoiceMetricBaseline]
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.defaultMaxRegressionFactor = defaultMaxRegressionFactor
        self.calibration = calibration
        self.thresholds = thresholds
        self.latencyMetrics = latencyMetrics
    }

    public static func load(from url: URL) throws -> VoiceEvalBaseline {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(VoiceEvalBaseline.self, from: data)
    }

    public func validate(forbidProvisional: Bool = true) throws {
        if forbidProvisional, calibration.provisional {
            throw VoiceEvalBaselineError.provisionalBaselineForbidden
        }
        guard !calibration.gitSHA.isEmpty,
              calibration.gitSHA.lowercased() != "unmeasured",
              !calibration.macosVersion.isEmpty,
              !calibration.hardwareModel.isEmpty,
              !calibration.measuredAt.isEmpty,
              calibration.sampleCount > 0 else {
            throw VoiceEvalBaselineError.incompleteProvenance
        }
        guard defaultMaxRegressionFactor > 1.0 else {
            throw VoiceEvalBaselineError.invalidRegressionFactor(defaultMaxRegressionFactor)
        }
    }
}

public enum VoiceEvalBaselineError: Error, Equatable, LocalizedError, Sendable {
    case provisionalBaselineForbidden
    case incompleteProvenance
    case invalidRegressionFactor(Double)

    public var errorDescription: String? {
        switch self {
        case .provisionalBaselineForbidden:
            return "Voice eval baseline is marked provisional; calibrated provenance is required."
        case .incompleteProvenance:
            return "Voice eval baseline is missing required gitSHA, macosVersion, hardwareModel, measuredAt, or sampleCount."
        case .invalidRegressionFactor(let factor):
            return "Voice eval baseline defaultMaxRegressionFactor (\(factor)) must be greater than 1.0."
        }
    }
}

public struct VoiceGateViolation: Codable, Equatable, Sendable, CustomStringConvertible {
    public let code: String
    public let metric: String
    public let message: String

    public init(code: String, metric: String, message: String) {
        self.code = code
        self.metric = metric
        self.message = message
    }

    public var description: String {
        "[\(code)] \(metric): \(message)"
    }
}

public struct VoiceGateVerdict: Codable, Equatable, Sendable {
    public let passed: Bool
    public let violations: [VoiceGateViolation]

    public init(passed: Bool, violations: [VoiceGateViolation]) {
        self.passed = passed
        self.violations = violations
    }
}

public enum VoiceEvalRegressionGate {
    /// Evaluates a single latency metric against its calibrated baseline, empirical `noiseFloor`,
    /// relative `maxRegressionFactor`, and hard `ceiling`.
    ///
    /// A sample passes if it stays within `ceiling` AND within
    /// `max(baseline * maxRegressionFactor, baseline + noiseFloor)`.
    public static func evaluateLatencyMetric(
        name: String,
        measuredMs: Double,
        reference: VoiceMetricBaseline,
        maxRegressionFactor: Double
    ) -> [VoiceGateViolation] {
        var violations: [VoiceGateViolation] = []
        guard measuredMs.isFinite, measuredMs >= 0 else {
            return [VoiceGateViolation(
                code: "invalid_metric",
                metric: name,
                message: "measured latency is not finite or negative"
            )]
        }

        if measuredMs > reference.ceiling {
            violations.append(VoiceGateViolation(
                code: "latency_ceiling_exceeded",
                metric: name,
                message: String(
                    format: "measured %.2f ms exceeds hard ceiling %.2f ms",
                    measuredMs,
                    reference.ceiling
                )
            ))
        }

        let allowedWithNoise = max(
            reference.baseline * maxRegressionFactor,
            reference.baseline + reference.noiseFloor
        )
        if measuredMs > allowedWithNoise {
            violations.append(VoiceGateViolation(
                code: "latency_regression",
                metric: name,
                message: String(
                    format: "measured %.2f ms exceeds allowed %.2f ms (baseline %.2f ms, noiseFloor %.2f ms, factor %.2fx)",
                    measuredMs,
                    allowedWithNoise,
                    reference.baseline,
                    reference.noiseFloor,
                    maxRegressionFactor
                )
            ))
        }

        return violations
    }

    public static func evaluate(
        quality: AggregateQualityMetrics,
        reliability: VoiceReliabilitySummary,
        measuredLatenciesMs: [String: Double],
        baseline: VoiceEvalBaseline
    ) -> VoiceGateVerdict {
        var violations: [VoiceGateViolation] = []
        let t = baseline.thresholds

        if quality.rawWER > t.maxRawWER {
            violations.append(VoiceGateViolation(
                code: "raw_wer_exceeded",
                metric: "quality.raw_wer",
                message: String(format: "%.4f exceeds ceiling %.4f", quality.rawWER, t.maxRawWER)
            ))
        }
        if quality.rawCER > t.maxRawCER {
            violations.append(VoiceGateViolation(
                code: "raw_cer_exceeded",
                metric: "quality.raw_cer",
                message: String(format: "%.4f exceeds ceiling %.4f", quality.rawCER, t.maxRawCER)
            ))
        }
        if quality.postCorrectionWER > t.maxPostCorrectionWER {
            violations.append(VoiceGateViolation(
                code: "post_correction_wer_exceeded",
                metric: "quality.post_correction_wer",
                message: String(format: "%.4f exceeds ceiling %.4f", quality.postCorrectionWER, t.maxPostCorrectionWER)
            ))
        }
        if quality.postCorrectionCER > t.maxPostCorrectionCER {
            violations.append(VoiceGateViolation(
                code: "post_correction_cer_exceeded",
                metric: "quality.post_correction_cer",
                message: String(format: "%.4f exceeds ceiling %.4f", quality.postCorrectionCER, t.maxPostCorrectionCER)
            ))
        }
        if quality.protectedSpanPreservationRate < t.minProtectedSpanPreservationRate {
            violations.append(VoiceGateViolation(
                code: "protected_span_regression",
                metric: "quality.protected_span_preservation_rate",
                message: String(
                    format: "%.4f is below minimum %.4f",
                    quality.protectedSpanPreservationRate,
                    t.minProtectedSpanPreservationRate
                )
            ))
        }
        if quality.dictionaryExactMatchRate < t.minDictionaryExactMatchRate {
            violations.append(VoiceGateViolation(
                code: "dictionary_exact_match_regression",
                metric: "quality.dictionary_exact_match_rate",
                message: String(
                    format: "%.4f is below minimum %.4f",
                    quality.dictionaryExactMatchRate,
                    t.minDictionaryExactMatchRate
                )
            ))
        }
        if quality.silentFalsePositiveRate > t.maxSilentFalsePositiveRate {
            violations.append(VoiceGateViolation(
                code: "silent_false_positive_exceeded",
                metric: "quality.silent_false_positive_rate",
                message: String(
                    format: "%.4f exceeds ceiling %.4f",
                    quality.silentFalsePositiveRate,
                    t.maxSilentFalsePositiveRate
                )
            ))
        }
        if reliability.wrongAppDeliveryRate > t.maxWrongAppDeliveryRate {
            violations.append(VoiceGateViolation(
                code: "wrong_app_delivery",
                metric: "reliability.wrong_app_delivery_rate",
                message: String(
                    format: "%.4f exceeds ceiling %.4f",
                    reliability.wrongAppDeliveryRate,
                    t.maxWrongAppDeliveryRate
                )
            ))
        }
        if reliability.lostTextRate > t.maxLostTextRate {
            violations.append(VoiceGateViolation(
                code: "lost_text",
                metric: "reliability.lost_text_rate",
                message: String(
                    format: "%.4f exceeds ceiling %.4f",
                    reliability.lostTextRate,
                    t.maxLostTextRate
                )
            ))
        }
        if reliability.crashRecoveryRate < t.minCrashRecoveryRate {
            violations.append(VoiceGateViolation(
                code: "crash_recovery_regression",
                metric: "reliability.crash_recovery_rate",
                message: String(
                    format: "%.4f is below minimum %.4f",
                    reliability.crashRecoveryRate,
                    t.minCrashRecoveryRate
                )
            ))
        }

        for (metricName, ref) in baseline.latencyMetrics.sorted(by: { $0.key < $1.key }) {
            if let measured = measuredLatenciesMs[metricName] {
                violations.append(contentsOf: evaluateLatencyMetric(
                    name: metricName,
                    measuredMs: measured,
                    reference: ref,
                    maxRegressionFactor: baseline.defaultMaxRegressionFactor
                ))
            }
        }

        return VoiceGateVerdict(passed: violations.isEmpty, violations: violations)
    }
}
