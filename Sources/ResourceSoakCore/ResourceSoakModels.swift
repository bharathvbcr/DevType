import Foundation

/// Privacy-safe, numeric-only time-series report emitted by the release-mode resource soak harness.
///
/// **Privacy:** contains only numeric resource counters, elapsed timestamps, hardware model tokens,
/// finite process/stage state labels, and catalog model identifiers. Never records user text,
/// snippet contents, or filesystem paths.
public struct ResourceSoakReport: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let generatedAt: String
    public let buildConfiguration: String
    public let releaseTag: String?
    public let environment: ResourceSoakEnvironment
    public let configuration: ResourceSoakConfiguration
    public let idle: IdleStageSummary
    public let expansionBurst: ExpansionBurstSummary
    public let whisperServer: WhisperServerStageSummary
    public let samples: [ResourceSoakSample]

    public init(
        schemaVersion: Int = ResourceSoakReport.currentSchemaVersion,
        generatedAt: String,
        buildConfiguration: String,
        releaseTag: String?,
        environment: ResourceSoakEnvironment,
        configuration: ResourceSoakConfiguration,
        idle: IdleStageSummary,
        expansionBurst: ExpansionBurstSummary,
        whisperServer: WhisperServerStageSummary,
        samples: [ResourceSoakSample]
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.buildConfiguration = buildConfiguration
        self.releaseTag = releaseTag
        self.environment = environment
        self.configuration = configuration
        self.idle = idle
        self.expansionBurst = expansionBurst
        self.whisperServer = whisperServer
        self.samples = samples
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case buildConfiguration = "build_configuration"
        case releaseTag = "release_tag"
        case environment
        case configuration
        case idle
        case expansionBurst = "expansion_burst"
        case whisperServer = "whisper_server"
        case samples
    }
}

public struct ResourceSoakEnvironment: Codable, Equatable, Sendable {
    public let macOSVersion: String
    public let hardwareModel: String
    public let chip: String
    public let physicalMemoryBytes: UInt64
    public let processorCount: Int

    public init(
        macOSVersion: String,
        hardwareModel: String,
        chip: String,
        physicalMemoryBytes: UInt64,
        processorCount: Int
    ) {
        self.macOSVersion = macOSVersion
        self.hardwareModel = hardwareModel
        self.chip = chip
        self.physicalMemoryBytes = physicalMemoryBytes
        self.processorCount = processorCount
    }

    enum CodingKeys: String, CodingKey {
        case macOSVersion = "macos_version"
        case hardwareModel = "hardware_model"
        case chip
        case physicalMemoryBytes = "physical_memory_bytes"
        case processorCount = "processor_count"
    }
}

public struct ResourceSoakConfiguration: Codable, Equatable, Sendable {
    public let durationSeconds: Double
    public let sampleIntervalSeconds: Double
    public let burstIterations: Int
    public let burstSettleSeconds: Double
    public let whisperModelID: String
    public let whisperIdleSeconds: Double
    public let timerCadences: [String]

    public init(
        durationSeconds: Double,
        sampleIntervalSeconds: Double,
        burstIterations: Int,
        burstSettleSeconds: Double,
        whisperModelID: String,
        whisperIdleSeconds: Double,
        timerCadences: [String]
    ) {
        self.durationSeconds = durationSeconds
        self.sampleIntervalSeconds = sampleIntervalSeconds
        self.burstIterations = burstIterations
        self.burstSettleSeconds = burstSettleSeconds
        self.whisperModelID = whisperModelID
        self.whisperIdleSeconds = whisperIdleSeconds
        self.timerCadences = timerCadences
    }

    enum CodingKeys: String, CodingKey {
        case durationSeconds = "duration_seconds"
        case sampleIntervalSeconds = "sample_interval_seconds"
        case burstIterations = "burst_iterations"
        case burstSettleSeconds = "burst_settle_seconds"
        case whisperModelID = "whisper_model_id"
        case whisperIdleSeconds = "whisper_idle_seconds"
        case timerCadences = "timer_cadences"
    }
}

public enum ResourceSoakStage: String, Codable, Equatable, Sendable {
    case idle
    case expansionBurst = "expansion_burst"
    case expansionSettle = "expansion_settle"
    case whisperColdStart = "whisper_cold_start"
    case whisperIdle = "whisper_idle"
    case whisperPostEviction = "whisper_post_eviction"
}

public struct ChildProcessMemoryUsage: Equatable, Sendable {
    public let physFootprintBytes: UInt64
    public let residentBytes: UInt64

    public init(physFootprintBytes: UInt64, residentBytes: UInt64) {
        self.physFootprintBytes = physFootprintBytes
        self.residentBytes = residentBytes
    }
}

public struct ResourceSoakSample: Codable, Equatable, Sendable {
    public let elapsedSeconds: Double
    public let stage: ResourceSoakStage
    public let hostPhysFootprintBytes: UInt64
    public let hostResidentBytes: UInt64
    public let hostPeakResidentBytes: UInt64
    public let hostCompressedBytes: UInt64
    public let hostCPUUserSeconds: Double
    public let hostCPUSystemSeconds: Double
    public let hostCPUUsagePercent: Double
    public let hostThreadCount: Int
    public let childActive: Bool
    public let childPhysFootprintBytes: UInt64?
    public let childResidentBytes: UInt64?
    public let governorEvictions: Int

    public init(
        elapsedSeconds: Double,
        stage: ResourceSoakStage,
        hostPhysFootprintBytes: UInt64,
        hostResidentBytes: UInt64,
        hostPeakResidentBytes: UInt64,
        hostCompressedBytes: UInt64,
        hostCPUUserSeconds: Double,
        hostCPUSystemSeconds: Double,
        hostCPUUsagePercent: Double,
        hostThreadCount: Int,
        childActive: Bool,
        childPhysFootprintBytes: UInt64?,
        childResidentBytes: UInt64?,
        governorEvictions: Int
    ) {
        self.elapsedSeconds = elapsedSeconds
        self.stage = stage
        self.hostPhysFootprintBytes = hostPhysFootprintBytes
        self.hostResidentBytes = hostResidentBytes
        self.hostPeakResidentBytes = hostPeakResidentBytes
        self.hostCompressedBytes = hostCompressedBytes
        self.hostCPUUserSeconds = hostCPUUserSeconds
        self.hostCPUSystemSeconds = hostCPUSystemSeconds
        self.hostCPUUsagePercent = hostCPUUsagePercent
        self.hostThreadCount = hostThreadCount
        self.childActive = childActive
        self.childPhysFootprintBytes = childPhysFootprintBytes
        self.childResidentBytes = childResidentBytes
        self.governorEvictions = governorEvictions
    }

    enum CodingKeys: String, CodingKey {
        case elapsedSeconds = "elapsed_seconds"
        case stage
        case hostPhysFootprintBytes = "host_phys_footprint_bytes"
        case hostResidentBytes = "host_resident_bytes"
        case hostPeakResidentBytes = "host_peak_resident_bytes"
        case hostCompressedBytes = "host_compressed_bytes"
        case hostCPUUserSeconds = "host_cpu_user_seconds"
        case hostCPUSystemSeconds = "host_cpu_system_seconds"
        case hostCPUUsagePercent = "host_cpu_usage_percent"
        case hostThreadCount = "host_thread_count"
        case childActive = "child_active"
        case childPhysFootprintBytes = "child_phys_footprint_bytes"
        case childResidentBytes = "child_resident_bytes"
        case governorEvictions = "governor_evictions"
    }
}

public struct IdleStageSummary: Codable, Equatable, Sendable {
    public let sampleCount: Int
    public let durationSeconds: Double
    public let steadyStateCPUPercent: Double
    public let meanInstantCPUPercent: Double
    public let initialPhysFootprintBytes: UInt64
    public let finalPhysFootprintBytes: UInt64
    public let peakPhysFootprintBytes: UInt64
    public let meanPhysFootprintBytes: UInt64
    public let memoryGrowthSlopeBytesPerMin: Double

    public init(
        sampleCount: Int,
        durationSeconds: Double,
        steadyStateCPUPercent: Double,
        meanInstantCPUPercent: Double,
        initialPhysFootprintBytes: UInt64,
        finalPhysFootprintBytes: UInt64,
        peakPhysFootprintBytes: UInt64,
        meanPhysFootprintBytes: UInt64,
        memoryGrowthSlopeBytesPerMin: Double
    ) {
        self.sampleCount = sampleCount
        self.durationSeconds = durationSeconds
        self.steadyStateCPUPercent = steadyStateCPUPercent
        self.meanInstantCPUPercent = meanInstantCPUPercent
        self.initialPhysFootprintBytes = initialPhysFootprintBytes
        self.finalPhysFootprintBytes = finalPhysFootprintBytes
        self.peakPhysFootprintBytes = peakPhysFootprintBytes
        self.meanPhysFootprintBytes = meanPhysFootprintBytes
        self.memoryGrowthSlopeBytesPerMin = memoryGrowthSlopeBytesPerMin
    }

    enum CodingKeys: String, CodingKey {
        case sampleCount = "sample_count"
        case durationSeconds = "duration_seconds"
        case steadyStateCPUPercent = "steady_state_cpu_percent"
        case meanInstantCPUPercent = "mean_instant_cpu_percent"
        case initialPhysFootprintBytes = "initial_phys_footprint_bytes"
        case finalPhysFootprintBytes = "final_phys_footprint_bytes"
        case peakPhysFootprintBytes = "peak_phys_footprint_bytes"
        case meanPhysFootprintBytes = "mean_phys_footprint_bytes"
        case memoryGrowthSlopeBytesPerMin = "memory_growth_slope_bytes_per_min"
    }
}

public struct ExpansionBurstSummary: Codable, Equatable, Sendable {
    public let iterations: Int
    public let matchedCount: Int
    public let durationSeconds: Double
    public let preBurstPhysFootprintBytes: UInt64
    public let peakPhysFootprintBytes: UInt64
    public let postSettlePhysFootprintBytes: UInt64
    public let postBurstRetainedDeltaBytes: Int64

    public init(
        iterations: Int,
        matchedCount: Int,
        durationSeconds: Double,
        preBurstPhysFootprintBytes: UInt64,
        peakPhysFootprintBytes: UInt64,
        postSettlePhysFootprintBytes: UInt64,
        postBurstRetainedDeltaBytes: Int64
    ) {
        self.iterations = iterations
        self.matchedCount = matchedCount
        self.durationSeconds = durationSeconds
        self.preBurstPhysFootprintBytes = preBurstPhysFootprintBytes
        self.peakPhysFootprintBytes = peakPhysFootprintBytes
        self.postSettlePhysFootprintBytes = postSettlePhysFootprintBytes
        self.postBurstRetainedDeltaBytes = postBurstRetainedDeltaBytes
    }

    enum CodingKeys: String, CodingKey {
        case iterations
        case matchedCount = "matched_count"
        case durationSeconds = "duration_seconds"
        case preBurstPhysFootprintBytes = "pre_burst_phys_footprint_bytes"
        case peakPhysFootprintBytes = "peak_phys_footprint_bytes"
        case postSettlePhysFootprintBytes = "post_settle_phys_footprint_bytes"
        case postBurstRetainedDeltaBytes = "post_burst_retained_delta_bytes"
    }
}

public enum WhisperServerStageStatus: String, Codable, Equatable, Sendable {
    case measured
    case skipped
    case failed
}

public struct WhisperServerStageSummary: Codable, Equatable, Sendable {
    public let status: WhisperServerStageStatus
    public let modelID: String
    public let catalogModelBytes: Int?
    public let skipReason: String?
    public let failureReason: String?
    public let coldStartSeconds: Double?
    public let coldStartChildRSSBytes: UInt64?
    public let coldStartChildPhysFootprintBytes: UInt64?
    public let idlePeakChildRSSBytes: UInt64?
    public let idlePeakChildPhysFootprintBytes: UInt64?
    public let evictionTriggered: Bool
    public let evictionReclaimed: Bool
    public let postEvictionChildActive: Bool
    public let postEvictionChildRSSBytes: UInt64?

    public init(
        status: WhisperServerStageStatus,
        modelID: String,
        catalogModelBytes: Int?,
        skipReason: String? = nil,
        failureReason: String? = nil,
        coldStartSeconds: Double? = nil,
        coldStartChildRSSBytes: UInt64? = nil,
        coldStartChildPhysFootprintBytes: UInt64? = nil,
        idlePeakChildRSSBytes: UInt64? = nil,
        idlePeakChildPhysFootprintBytes: UInt64? = nil,
        evictionTriggered: Bool = false,
        evictionReclaimed: Bool = false,
        postEvictionChildActive: Bool = false,
        postEvictionChildRSSBytes: UInt64? = nil
    ) {
        self.status = status
        self.modelID = modelID
        self.catalogModelBytes = catalogModelBytes
        self.skipReason = skipReason
        self.failureReason = failureReason
        self.coldStartSeconds = coldStartSeconds
        self.coldStartChildRSSBytes = coldStartChildRSSBytes
        self.coldStartChildPhysFootprintBytes = coldStartChildPhysFootprintBytes
        self.idlePeakChildRSSBytes = idlePeakChildRSSBytes
        self.idlePeakChildPhysFootprintBytes = idlePeakChildPhysFootprintBytes
        self.evictionTriggered = evictionTriggered
        self.evictionReclaimed = evictionReclaimed
        self.postEvictionChildActive = postEvictionChildActive
        self.postEvictionChildRSSBytes = postEvictionChildRSSBytes
    }

    enum CodingKeys: String, CodingKey {
        case status
        case modelID = "model_id"
        case catalogModelBytes = "catalog_model_bytes"
        case skipReason = "skip_reason"
        case failureReason = "failure_reason"
        case coldStartSeconds = "cold_start_seconds"
        case coldStartChildRSSBytes = "cold_start_child_rss_bytes"
        case coldStartChildPhysFootprintBytes = "cold_start_child_phys_footprint_bytes"
        case idlePeakChildRSSBytes = "idle_peak_child_rss_bytes"
        case idlePeakChildPhysFootprintBytes = "idle_peak_child_phys_footprint_bytes"
        case evictionTriggered = "eviction_triggered"
        case evictionReclaimed = "eviction_reclaimed"
        case postEvictionChildActive = "post_eviction_child_active"
        case postEvictionChildRSSBytes = "post_eviction_child_rss_bytes"
    }
}
