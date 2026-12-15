import ExpanderEngine
import Foundation

/// The five end-to-end expansion scenarios executed on live macOS GUI surfaces.
public enum LiveExpansionScenarioID: String, CaseIterable, Codable, Equatable, Sendable {
    case s1PlainText = "s1_plain_text"
    case s2MacroHeavy = "s2_macro_heavy"
    case s3MarkdownRTF = "s3_markdown_rtf"
    case s4LargeLibrary2000 = "s4_large_library_2000"
    case s5BackToBackHoldOff = "s5_back_to_back_hold_off"

    public var displayLabel: String {
        switch self {
        case .s1PlainText:
            return "S1 plain text expansion"
        case .s2MacroHeavy:
            return "S2 macro-heavy expansion"
        case .s3MarkdownRTF:
            return "S3 markdown RTF expansion"
        case .s4LargeLibrary2000:
            return "S4 2000-snippet library expansion"
        case .s5BackToBackHoldOff:
            return "S5 back-to-back board hold-off expansion"
        }
    }

    public func totalP50CeilingMs(for surface: BenchmarkSurfaceID) -> Double {
        let surfaceFactor: Double = surface == .appkit ? 1.0 : 1.25
        let base: Double
        switch self {
        case .s1PlainText: base = 350.0
        case .s2MacroHeavy: base = 400.0
        case .s3MarkdownRTF: base = 450.0
        case .s4LargeLibrary2000: base = 400.0
        case .s5BackToBackHoldOff: base = 750.0
        }
        return BenchmarkStatistics.roundToTenths(base * surfaceFactor)
    }

    public func totalP90CeilingMs(for surface: BenchmarkSurfaceID) -> Double {
        let surfaceFactor: Double = surface == .appkit ? 1.0 : 1.25
        let base: Double
        switch self {
        case .s1PlainText: base = 500.0
        case .s2MacroHeavy: base = 550.0
        case .s3MarkdownRTF: base = 600.0
        case .s4LargeLibrary2000: base = 550.0
        case .s5BackToBackHoldOff: base = 1_000.0
        }
        return BenchmarkStatistics.roundToTenths(base * surfaceFactor)
    }
}

/// One scheduled trial in the live GUI expansion scenario sequence.
public struct LiveExpansionTrial: Equatable, Sendable {
    public let surface: BenchmarkSurfaceID
    public let scenario: LiveExpansionScenarioID
    public let round: Int
    public let isWarmup: Bool

    public init(
        surface: BenchmarkSurfaceID,
        scenario: LiveExpansionScenarioID,
        round: Int,
        isWarmup: Bool
    ) {
        self.surface = surface
        self.scenario = scenario
        self.round = round
        self.isWarmup = isWarmup
    }
}

/// Deterministic scheduler for live GUI expansion scenarios across surfaces.
public enum LiveExpansionPlanner {
    public static func schedule(
        surfaces: [BenchmarkSurfaceID],
        scenarios: [LiveExpansionScenarioID] = LiveExpansionScenarioID.allCases,
        warmupRounds: Int,
        measuredRounds: Int
    ) -> [LiveExpansionTrial] {
        precondition(warmupRounds >= 0, "warmupRounds must be non-negative")
        precondition(measuredRounds > 0, "measuredRounds must be positive")

        var trials: [LiveExpansionTrial] = []
        let totalRounds = warmupRounds + measuredRounds
        for surface in surfaces {
            for scenario in scenarios {
                for roundIndex in 0..<totalRounds {
                    trials.append(LiveExpansionTrial(
                        surface: surface,
                        scenario: scenario,
                        round: roundIndex,
                        isWarmup: roundIndex < warmupRounds
                    ))
                }
            }
        }
        return trials
    }
}

/// Numeric-only stage durations in milliseconds derived from `ExpansionTrace.StageDurations`.
/// Never carries snippet bodies, triggers, or clipboard contents.
public struct StageLatencySampleMs: Codable, Equatable, Sendable {
    public var axGate: Double
    public var clipboardRead: Double
    public var macroRender: Double
    public var boardHoldOff: Double
    public var rtfCompile: Double
    public var erase: Double
    public var pasteHold: Double
    public var overhead: Double
    public var total: Double

    public static let zero = StageLatencySampleMs(
        axGate: 0,
        clipboardRead: 0,
        macroRender: 0,
        boardHoldOff: 0,
        rtfCompile: 0,
        erase: 0,
        pasteHold: 0,
        overhead: 0,
        total: 0
    )

    public init(
        axGate: Double,
        clipboardRead: Double,
        macroRender: Double,
        boardHoldOff: Double,
        rtfCompile: Double,
        erase: Double,
        pasteHold: Double,
        overhead: Double,
        total: Double
    ) {
        self.axGate = Self.clean(axGate)
        self.clipboardRead = Self.clean(clipboardRead)
        self.macroRender = Self.clean(macroRender)
        self.boardHoldOff = Self.clean(boardHoldOff)
        self.rtfCompile = Self.clean(rtfCompile)
        self.erase = Self.clean(erase)
        self.pasteHold = Self.clean(pasteHold)
        self.overhead = Self.clean(overhead)
        self.total = Self.clean(total)
    }

    public init(from durations: ExpansionTrace.StageDurations) {
        self.init(
            axGate: durations.axGate * 1_000.0,
            clipboardRead: durations.clipboardRead * 1_000.0,
            macroRender: durations.macroRender * 1_000.0,
            boardHoldOff: durations.boardHoldOff * 1_000.0,
            rtfCompile: durations.rtfCompile * 1_000.0,
            erase: durations.erase * 1_000.0,
            pasteHold: durations.pasteHold * 1_000.0,
            overhead: durations.overhead * 1_000.0,
            total: durations.total * 1_000.0
        )
    }

    public static func combining(_ samples: [StageLatencySampleMs]) -> StageLatencySampleMs {
        guard !samples.isEmpty else { return .zero }
        return StageLatencySampleMs(
            axGate: samples.reduce(0) { $0 + $1.axGate },
            clipboardRead: samples.reduce(0) { $0 + $1.clipboardRead },
            macroRender: samples.reduce(0) { $0 + $1.macroRender },
            boardHoldOff: samples.reduce(0) { $0 + $1.boardHoldOff },
            rtfCompile: samples.reduce(0) { $0 + $1.rtfCompile },
            erase: samples.reduce(0) { $0 + $1.erase },
            pasteHold: samples.reduce(0) { $0 + $1.pasteHold },
            overhead: samples.reduce(0) { $0 + $1.overhead },
            total: samples.reduce(0) { $0 + $1.total }
        )
    }

    private static func clean(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0.0 }
        return BenchmarkStatistics.roundToTwoDecimals(value)
    }
}

/// p50 and p90 stage latency breakdown in milliseconds across measured trials.
public struct StageLatencyPercentiles: Codable, Equatable, Sendable {
    public var p50: StageLatencySampleMs
    public var p90: StageLatencySampleMs

    public init(p50: StageLatencySampleMs, p90: StageLatencySampleMs) {
        self.p50 = p50
        self.p90 = p90
    }

    public static func from(samples: [StageLatencySampleMs]) -> StageLatencyPercentiles {
        guard !samples.isEmpty else {
            return StageLatencyPercentiles(p50: .zero, p90: .zero)
        }
        func pct(_ q: Double, _ keyPath: KeyPath<StageLatencySampleMs, Double>) -> Double {
            BenchmarkStatistics.roundToTwoDecimals(
                BenchmarkStatistics.percentile(samples.map { $0[keyPath: keyPath] }, q: q)
            )
        }
        let p50 = StageLatencySampleMs(
            axGate: pct(0.50, \.axGate),
            clipboardRead: pct(0.50, \.clipboardRead),
            macroRender: pct(0.50, \.macroRender),
            boardHoldOff: pct(0.50, \.boardHoldOff),
            rtfCompile: pct(0.50, \.rtfCompile),
            erase: pct(0.50, \.erase),
            pasteHold: pct(0.50, \.pasteHold),
            overhead: pct(0.50, \.overhead),
            total: pct(0.50, \.total)
        )
        let p90 = StageLatencySampleMs(
            axGate: pct(0.90, \.axGate),
            clipboardRead: pct(0.90, \.clipboardRead),
            macroRender: pct(0.90, \.macroRender),
            boardHoldOff: pct(0.90, \.boardHoldOff),
            rtfCompile: pct(0.90, \.rtfCompile),
            erase: pct(0.90, \.erase),
            pasteHold: pct(0.90, \.pasteHold),
            overhead: pct(0.90, \.overhead),
            total: pct(0.90, \.total)
        )
        return StageLatencyPercentiles(p50: p50, p90: p90)
    }
}

/// Privacy-stripped result for one live expansion scenario on one surface.
public struct LiveExpansionScenarioResult: Codable, Equatable, Sendable {
    public var surface: BenchmarkSurfaceID
    public var scenario: LiveExpansionScenarioID
    public var label: String
    public var delivered: Int
    public var attempted: Int
    public var deliveryRate: Double
    public var stageLatenciesMs: StageLatencyPercentiles

    public init(
        surface: BenchmarkSurfaceID,
        scenario: LiveExpansionScenarioID,
        label: String? = nil,
        delivered: Int,
        attempted: Int,
        deliveryRate: Double? = nil,
        stageLatenciesMs: StageLatencyPercentiles
    ) {
        self.surface = surface
        self.scenario = scenario
        self.label = label ?? scenario.displayLabel
        self.delivered = delivered
        self.attempted = attempted
        self.deliveryRate = deliveryRate ?? BenchmarkStatistics.deliveryRate(
            delivered: delivered,
            attempted: attempted
        )
        self.stageLatenciesMs = stageLatenciesMs
    }
}

/// Machine-readable metric entry compatible with `Scripts/check-benchmark-baseline.py`
/// and `DEVTYPE_BENCH_RESULT` line emission.
public struct LiveBenchmarkMetric: Codable, Equatable, Sendable {
    public var suite: String
    public var measuredMs: Double
    public var ceilingMs: Double?
    public var label: String?

    enum CodingKeys: String, CodingKey {
        case suite
        case measuredMs = "measured_ms"
        case ceilingMs = "ceiling_ms"
        case label
    }

    public init(
        suite: String,
        measuredMs: Double,
        ceilingMs: Double? = nil,
        label: String? = nil
    ) {
        self.suite = suite
        self.measuredMs = BenchmarkStatistics.roundToTwoDecimals(measuredMs)
        self.ceilingMs = ceilingMs.map(BenchmarkStatistics.roundToTwoDecimals)
        self.label = label
    }

    public func formatBenchResultLine(id: String) -> String {
        var payload: [String: Any] = [
            "id": id,
            "suite": suite,
            "measured_ms": measuredMs
        ]
        if let ceilingMs, ceilingMs.isFinite {
            payload["ceiling_ms"] = ceilingMs
        }
        if let label, !label.isEmpty {
            payload["label"] = label
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let json = String(bytes: data, encoding: .utf8) else {
            return "DEVTYPE_BENCH_RESULT {\"id\":\"\(id)\",\"measured_ms\":\(measuredMs),\"suite\":\"\(suite)\"}"
        }
        return "DEVTYPE_BENCH_RESULT \(json)"
    }
}

/// Converts live expansion scenario results into `check-benchmark-baseline.py` metrics.
public enum LiveExpansionMetricsBuilder {
    public static let suiteName = "LiveExpansionBench"

    private static let stageCeilingsMs: [(key: String, label: String, ceiling: Double, path: KeyPath<StageLatencySampleMs, Double>)] = [
        ("ax_gate_p90", "AX gate p90", 250.0, \.axGate),
        ("clipboard_read_p90", "Clipboard read p90", 50.0, \.clipboardRead),
        ("macro_render_p90", "Macro render p90", 50.0, \.macroRender),
        ("board_hold_off_p90", "Board hold-off p90", 250.0, \.boardHoldOff),
        ("rtf_compile_p90", "RTF compile p90", 120.0, \.rtfCompile),
        ("erase_p90", "Erase p90", 150.0, \.erase),
        ("paste_hold_p90", "Paste hold p90", 450.0, \.pasteHold)
    ]

    public static func buildMetrics(from results: [LiveExpansionScenarioResult]) -> [String: LiveBenchmarkMetric] {
        var metrics: [String: LiveBenchmarkMetric] = [:]
        var bySurface: [BenchmarkSurfaceID: [LiveExpansionScenarioResult]] = [:]

        for result in results {
            bySurface[result.surface, default: []].append(result)
            let prefix = "live.\(result.surface.rawValue).\(result.scenario.rawValue)"
            metrics["\(prefix).total_p50"] = LiveBenchmarkMetric(
                suite: suiteName,
                measuredMs: result.stageLatenciesMs.p50.total,
                ceilingMs: result.scenario.totalP50CeilingMs(for: result.surface),
                label: "\(result.surface.rawValue) \(result.label) total p50"
            )
            metrics["\(prefix).total_p90"] = LiveBenchmarkMetric(
                suite: suiteName,
                measuredMs: result.stageLatenciesMs.p90.total,
                ceilingMs: result.scenario.totalP90CeilingMs(for: result.surface),
                label: "\(result.surface.rawValue) \(result.label) total p90"
            )
        }

        for (surface, surfaceResults) in bySurface {
            for stage in stageCeilingsMs {
                let worstP90 = surfaceResults.map { $0.stageLatenciesMs.p90[keyPath: stage.path] }.max() ?? 0.0
                let metricID = "live.\(surface.rawValue).stage.\(stage.key)"
                metrics[metricID] = LiveBenchmarkMetric(
                    suite: suiteName,
                    measuredMs: worstP90,
                    ceilingMs: stage.ceiling,
                    label: "\(surface.rawValue) \(stage.label)"
                )
            }
        }

        return metrics
    }
}
