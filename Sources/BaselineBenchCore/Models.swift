import Foundation

/// Field surfaces benchmarked by `BaselineBench`.
public enum BenchmarkSurfaceID: String, CaseIterable, Codable, Equatable, Sendable {
    case appkit
    case safariWebKit = "safari-webkit"
    case chromium
    case terminal
    case ideElectron = "ide-electron"

    public var displayLabel: String {
        switch self {
        case .appkit: return "AppKit (NSTextView / NSTextField)"
        case .safariWebKit: return "Safari WebKit (input / contenteditable)"
        case .chromium: return "Chromium-class browser (Chrome)"
        case .terminal: return "Terminal (Terminal.app)"
        case .ideElectron: return "IDE / Electron (Visual Studio Code)"
        }
    }
}

/// Which text expansion engine is under test in an ABBA trial slot.
public enum BenchmarkArm: String, CaseIterable, Codable, Equatable, Sendable {
    case devType = "devtype"
    case macOSBaseline = "macos-text-replacement"
}

/// Hardware, OS, and runner metadata required for every published benchmark artifact.
public struct EnvironmentMetadata: Codable, Equatable, Sendable {
    public var macOSVersion: String
    public var hardwareModel: String
    public var chip: String
    public var keyboardLayout: String
    public var runnerIsolation: String

    public init(
        macOSVersion: String,
        hardwareModel: String,
        chip: String,
        keyboardLayout: String,
        runnerIsolation: String
    ) {
        self.macOSVersion = macOSVersion
        self.hardwareModel = hardwareModel
        self.chip = chip
        self.keyboardLayout = keyboardLayout
        self.runnerIsolation = runnerIsolation
    }
}

/// Experimental design metadata recorded alongside measurements.
public struct MethodologyMetadata: Codable, Equatable, Sendable {
    public var order: String
    public var rounds: Int
    public var warmupRounds: Int
    public var seed: UInt64
    public var trigger: String
    public var expansion: String
    public var baselineSource: String

    public init(
        order: String = "ABBA",
        rounds: Int,
        warmupRounds: Int,
        seed: UInt64,
        trigger: String,
        expansion: String,
        baselineSource: String = "NSUserReplacementItems"
    ) {
        self.order = order
        self.rounds = rounds
        self.warmupRounds = warmupRounds
        self.seed = seed
        self.trigger = trigger
        self.expansion = expansion
        self.baselineSource = baselineSource
    }
}

/// Regression-gate ceilings enforced in CI against macOS built-in Text Replacement.
public struct GateThresholds: Codable, Equatable, Sendable {
    /// Minimum acceptable DevType delivery rate (0.0...1.0), overall and per surface.
    public var minDevTypeDeliveryRate: Double
    /// Maximum acceptable ratio of DevType p95 latency to macOS built-in Text Replacement p95 latency.
    public var maxP95LatencyRatio: Double
    /// Maximum acceptable resident memory (RSS) overhead in MB above the macOS baseline daemon.
    public var maxRssOverheadMB: Double

    public static let `default` = GateThresholds(
        minDevTypeDeliveryRate: 0.99,
        maxP95LatencyRatio: 2.0,
        maxRssOverheadMB: 120.0
    )

    public init(
        minDevTypeDeliveryRate: Double,
        maxP95LatencyRatio: Double,
        maxRssOverheadMB: Double
    ) {
        self.minDevTypeDeliveryRate = minDevTypeDeliveryRate
        self.maxP95LatencyRatio = maxP95LatencyRatio
        self.maxRssOverheadMB = maxRssOverheadMB
    }
}

/// Distribution summary plus raw sample timings in milliseconds.
public struct LatencyDistribution: Codable, Equatable, Sendable {
    public var p50: Double
    public var p95: Double
    public var min: Double
    public var max: Double
    public var samples: [Double]

    public init(p50: Double, p95: Double, min: Double, max: Double, samples: [Double]) {
        self.p50 = p50
        self.p95 = p95
        self.min = min
        self.max = max
        self.samples = samples
    }
}

/// Delivery and latency measurements for one engine on one surface.
public struct EngineSurfaceMetrics: Codable, Equatable, Sendable {
    public var deliveryRate: Double
    public var delivered: Int
    public var attempted: Int
    public var latencyMs: LatencyDistribution

    public init(
        deliveryRate: Double,
        delivered: Int,
        attempted: Int,
        latencyMs: LatencyDistribution
    ) {
        self.deliveryRate = deliveryRate
        self.delivered = delivered
        self.attempted = attempted
        self.latencyMs = latencyMs
    }
}

/// Head-to-head comparison for one surface.
public struct SurfaceBenchmarkResult: Codable, Equatable, Sendable {
    public var id: BenchmarkSurfaceID
    public var label: String
    public var devType: EngineSurfaceMetrics
    public var macOSBaseline: EngineSurfaceMetrics
    public var p95LatencyRatio: Double
    public var passed: Bool

    public init(
        id: BenchmarkSurfaceID,
        label: String,
        devType: EngineSurfaceMetrics,
        macOSBaseline: EngineSurfaceMetrics,
        p95LatencyRatio: Double,
        passed: Bool
    ) {
        self.id = id
        self.label = label
        self.devType = devType
        self.macOSBaseline = macOSBaseline
        self.p95LatencyRatio = p95LatencyRatio
        self.passed = passed
    }
}

/// Resident memory comparison in megabytes.
public struct MemoryMetrics: Codable, Equatable, Sendable {
    public var devTypeRssMB: Double
    public var macOSBaselineDaemonRssMB: Double
    public var rssOverheadMB: Double

    public init(
        devTypeRssMB: Double,
        macOSBaselineDaemonRssMB: Double,
        rssOverheadMB: Double? = nil
    ) {
        self.devTypeRssMB = devTypeRssMB
        self.macOSBaselineDaemonRssMB = macOSBaselineDaemonRssMB
        self.rssOverheadMB = rssOverheadMB ?? Swift.max(0.0, devTypeRssMB - macOSBaselineDaemonRssMB)
    }
}

/// Aggregate summary and regression-gate verdict.
public struct BenchmarkSummary: Codable, Equatable, Sendable {
    public var devTypeDeliveryRate: Double
    public var macOSBaselineDeliveryRate: Double
    public var overallP95LatencyRatio: Double
    public var rssOverheadMB: Double
    public var gatePassed: Bool
    public var violations: [String]

    public init(
        devTypeDeliveryRate: Double,
        macOSBaselineDeliveryRate: Double,
        overallP95LatencyRatio: Double,
        rssOverheadMB: Double,
        gatePassed: Bool,
        violations: [String]
    ) {
        self.devTypeDeliveryRate = devTypeDeliveryRate
        self.macOSBaselineDeliveryRate = macOSBaselineDeliveryRate
        self.overallP95LatencyRatio = overallP95LatencyRatio
        self.rssOverheadMB = rssOverheadMB
        self.gatePassed = gatePassed
        self.violations = violations
    }
}

/// Top-level JSON artifact published as `macos-text-replacement-baseline.json`.
public struct BaselineBenchmarkReport: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var generatedAt: String
    public var status: String
    public var commitSha: String
    public var releaseTag: String?
    public var environment: EnvironmentMetadata
    public var methodology: MethodologyMetadata
    public var thresholds: GateThresholds
    public var surfaces: [SurfaceBenchmarkResult]
    public var memory: MemoryMetrics
    public var summary: BenchmarkSummary
    public var liveExpansions: [LiveExpansionScenarioResult]?
    public var metrics: [String: LiveBenchmarkMetric]?

    public init(
        schemaVersion: Int = BaselineBenchmarkReport.currentSchemaVersion,
        generatedAt: String,
        status: String = "verified",
        commitSha: String,
        releaseTag: String? = nil,
        environment: EnvironmentMetadata,
        methodology: MethodologyMetadata,
        thresholds: GateThresholds,
        surfaces: [SurfaceBenchmarkResult],
        memory: MemoryMetrics,
        summary: BenchmarkSummary,
        liveExpansions: [LiveExpansionScenarioResult]? = nil,
        metrics: [String: LiveBenchmarkMetric]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.status = status
        self.commitSha = commitSha
        self.releaseTag = releaseTag
        self.environment = environment
        self.methodology = methodology
        self.thresholds = thresholds
        self.surfaces = surfaces
        self.memory = memory
        self.summary = summary
        self.liveExpansions = liveExpansions
        self.metrics = metrics
    }

    public func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func decode(from data: Data) throws -> BaselineBenchmarkReport {
        try JSONDecoder().decode(BaselineBenchmarkReport.self, from: data)
    }
}
