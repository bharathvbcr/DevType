import Foundation

/// Structured violation emitted when a benchmark run exceeds regression-gate ceilings.
public struct GateViolation: Equatable, Sendable, CustomStringConvertible {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "[\(code)] \(message)" }
}

/// Pure pass/fail verdict returned by `RegressionGate.evaluate`.
public struct GateVerdict: Equatable, Sendable {
    public let passed: Bool
    public let violations: [GateViolation]

    public init(passed: Bool, violations: [GateViolation]) {
        self.passed = passed
        self.violations = violations
    }
}

/// Evaluates DevType against macOS built-in Text Replacement ceilings.
public enum RegressionGate {
    public static func evaluate(
        surfaces: [SurfaceBenchmarkResult],
        memory: MemoryMetrics,
        thresholds: GateThresholds
    ) -> GateVerdict {
        var violations: [GateViolation] = []

        if surfaces.isEmpty {
            violations.append(GateViolation(
                code: "no_surfaces",
                message: "no benchmark surfaces were measured"
            ))
        }

        var totalDevDelivered = 0
        var totalDevAttempted = 0
        var activeRatios: [Double] = []

        for surface in surfaces {
            totalDevDelivered += surface.devType.delivered
            totalDevAttempted += surface.devType.attempted

            if surface.devType.attempted <= 0 {
                violations.append(GateViolation(
                    code: "surface_no_trials",
                    message: "\(surface.id.rawValue): DevType recorded 0 attempted trials"
                ))
            }
            if surface.devType.latencyMs.samples.isEmpty {
                violations.append(GateViolation(
                    code: "surface_no_samples",
                    message: "\(surface.id.rawValue): DevType recorded no latency samples"
                ))
            }
            if surface.devType.deliveryRate < thresholds.minDevTypeDeliveryRate {
                violations.append(GateViolation(
                    code: "surface_delivery_rate",
                    message: String(
                        format: "%@: DevType delivery rate %.2f%% is below ceiling %.2f%%",
                        surface.id.rawValue,
                        surface.devType.deliveryRate * 100.0,
                        thresholds.minDevTypeDeliveryRate * 100.0
                    )
                ))
            }

            if surface.macOSBaseline.delivered > 0, surface.p95LatencyRatio > 0 {
                activeRatios.append(surface.p95LatencyRatio)
                if surface.p95LatencyRatio > thresholds.maxP95LatencyRatio {
                    violations.append(GateViolation(
                        code: "surface_p95_ratio",
                        message: String(
                            format: "%@: p95 latency ratio %.2fx exceeds ceiling %.2fx (DevType %.1f ms vs macOS %.1f ms)",
                            surface.id.rawValue,
                            surface.p95LatencyRatio,
                            thresholds.maxP95LatencyRatio,
                            surface.devType.latencyMs.p95,
                            surface.macOSBaseline.latencyMs.p95
                        )
                    ))
                }
            }
        }

        let overallDevRate = BenchmarkStatistics.deliveryRate(
            delivered: totalDevDelivered,
            attempted: totalDevAttempted
        )
        if totalDevAttempted > 0, overallDevRate < thresholds.minDevTypeDeliveryRate {
            violations.append(GateViolation(
                code: "overall_delivery_rate",
                message: String(
                    format: "overall DevType delivery rate %.2f%% is below ceiling %.2f%%",
                    overallDevRate * 100.0,
                    thresholds.minDevTypeDeliveryRate * 100.0
                )
            ))
        }

        if let worstRatio = activeRatios.max(), worstRatio > thresholds.maxP95LatencyRatio {
            violations.append(GateViolation(
                code: "overall_p95_ratio",
                message: String(
                    format: "worst-surface p95 latency ratio %.2fx exceeds ceiling %.2fx",
                    worstRatio,
                    thresholds.maxP95LatencyRatio
                )
            ))
        }

        if !memory.rssOverheadMB.isFinite || memory.rssOverheadMB > thresholds.maxRssOverheadMB {
            violations.append(GateViolation(
                code: "rss_overhead",
                message: String(
                    format: "RSS overhead %.1f MB (DevType %.1f MB vs macOS baseline %.1f MB) exceeds ceiling %.1f MB",
                    memory.rssOverheadMB,
                    memory.devTypeRssMB,
                    memory.macOSBaselineDaemonRssMB,
                    thresholds.maxRssOverheadMB
                )
            ))
        }

        return GateVerdict(passed: violations.isEmpty, violations: violations)
    }

    public static func evaluate(report: BaselineBenchmarkReport) -> GateVerdict {
        evaluate(surfaces: report.surfaces, memory: report.memory, thresholds: report.thresholds)
    }

    /// Builds a complete `BenchmarkSummary` and updates each surface's `passed` flag.
    public static func summarize(
        surfaces: [SurfaceBenchmarkResult],
        memory: MemoryMetrics,
        thresholds: GateThresholds
    ) -> (surfaces: [SurfaceBenchmarkResult], summary: BenchmarkSummary) {
        let updatedSurfaces = surfaces.map { surface -> SurfaceBenchmarkResult in
            var copy = surface
            let deliveryOK = copy.devType.attempted > 0
                && !copy.devType.latencyMs.samples.isEmpty
                && copy.devType.deliveryRate >= thresholds.minDevTypeDeliveryRate
            let ratioOK = copy.macOSBaseline.delivered == 0
                || copy.p95LatencyRatio <= thresholds.maxP95LatencyRatio
            copy.passed = deliveryOK && ratioOK
            return copy
        }

        let verdict = evaluate(surfaces: updatedSurfaces, memory: memory, thresholds: thresholds)
        let devDelivered = updatedSurfaces.reduce(0) { $0 + $1.devType.delivered }
        let devAttempted = updatedSurfaces.reduce(0) { $0 + $1.devType.attempted }
        let baseDelivered = updatedSurfaces.reduce(0) { $0 + $1.macOSBaseline.delivered }
        let baseAttempted = updatedSurfaces.reduce(0) { $0 + $1.macOSBaseline.attempted }
        let activeRatios = updatedSurfaces
            .filter { $0.macOSBaseline.delivered > 0 && $0.p95LatencyRatio > 0 }
            .map(\.p95LatencyRatio)
        let overallRatio = activeRatios.isEmpty
            ? 0.0
            : BenchmarkStatistics.roundToTwoDecimals(
                activeRatios.reduce(0.0, +) / Double(activeRatios.count)
            )

        let summary = BenchmarkSummary(
            devTypeDeliveryRate: BenchmarkStatistics.deliveryRate(
                delivered: devDelivered,
                attempted: devAttempted
            ),
            macOSBaselineDeliveryRate: BenchmarkStatistics.deliveryRate(
                delivered: baseDelivered,
                attempted: baseAttempted
            ),
            overallP95LatencyRatio: overallRatio,
            rssOverheadMB: BenchmarkStatistics.roundToTenths(memory.rssOverheadMB),
            gatePassed: verdict.passed,
            violations: verdict.violations.map(\.description)
        )
        return (updatedSurfaces, summary)
    }
}
