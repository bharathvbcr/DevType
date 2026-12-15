import Foundation

public struct ResourceSoakOptions: Equatable, Sendable {
    public enum ParseError: Error, Equatable, LocalizedError {
        case missingValue(String)
        case invalidValue(flag: String, value: String)
        case unknownFlag(String)

        public var errorDescription: String? {
            switch self {
            case .missingValue(let flag):
                return "Missing value for \(flag)"
            case .invalidValue(let flag, let value):
                return "Invalid value '\(value)' for \(flag)"
            case .unknownFlag(let flag):
                return "Unknown argument '\(flag)'"
            }
        }
    }

    public static let defaultDurationSeconds: TimeInterval = 180.0
    public static let defaultSampleIntervalSeconds: TimeInterval = 5.0
    public static let defaultBurstIterations: Int = 2_000
    public static let defaultBurstSettleSeconds: TimeInterval = 10.0
    public static let defaultWhisperModel: String = "tiny.en"
    public static let defaultWhisperPort: Int = 18_178
    public static let defaultWhisperIdleSeconds: TimeInterval = 15.0

    public var durationSeconds: TimeInterval
    public var sampleIntervalSeconds: TimeInterval
    public var burstIterations: Int
    public var burstSettleSeconds: TimeInterval
    public var whisperModel: String
    public var whisperPort: Int
    public var whisperIdleSeconds: TimeInterval
    public var skipWhisper: Bool
    public var outputPath: String?
    public var releaseTag: String?
    public var showHelp: Bool

    public init(
        durationSeconds: TimeInterval = ResourceSoakOptions.defaultDurationSeconds,
        sampleIntervalSeconds: TimeInterval = ResourceSoakOptions.defaultSampleIntervalSeconds,
        burstIterations: Int = ResourceSoakOptions.defaultBurstIterations,
        burstSettleSeconds: TimeInterval = ResourceSoakOptions.defaultBurstSettleSeconds,
        whisperModel: String = ResourceSoakOptions.defaultWhisperModel,
        whisperPort: Int = ResourceSoakOptions.defaultWhisperPort,
        whisperIdleSeconds: TimeInterval = ResourceSoakOptions.defaultWhisperIdleSeconds,
        skipWhisper: Bool = false,
        outputPath: String? = nil,
        releaseTag: String? = nil,
        showHelp: Bool = false
    ) {
        self.durationSeconds = durationSeconds
        self.sampleIntervalSeconds = sampleIntervalSeconds
        self.burstIterations = burstIterations
        self.burstSettleSeconds = burstSettleSeconds
        self.whisperModel = whisperModel
        self.whisperPort = whisperPort
        self.whisperIdleSeconds = whisperIdleSeconds
        self.skipWhisper = skipWhisper
        self.outputPath = outputPath
        self.releaseTag = releaseTag
        self.showHelp = showHelp
    }

    public static let usageText: String = """
    Usage: ResourceSoak [options]

    Options:
      --duration <seconds>         Idle soak duration in seconds (default: 180)
      --interval <seconds>         Sampling interval in seconds (default: 5)
      --burst-iterations <count>   Headless expansion burst iterations (default: 2000)
      --burst-settle <seconds>     Post-burst memory settle window in seconds (default: 10)
      --whisper-model <id>         Catalog model ID: tiny.en or base.en (default: tiny.en)
      --whisper-port <port>        Loopback port for managed whisper-server (default: 18178)
      --whisper-idle <seconds>     Steady-state idle sampling for whisper-server (default: 15)
      --skip-whisper               Skip the live whisper-server profiling stage
      --output <path>              Write time-series JSON report to <path>
      --release-tag <tag>          Optional release tag stamped into report metadata
      -h, --help                   Show this help message
    """

    public static func parse(_ arguments: [String]) throws -> ResourceSoakOptions {
        var options = ResourceSoakOptions()
        var index = 0

        func nextValue(for flag: String) throws -> String {
            let valueIndex = index + 1
            guard valueIndex < arguments.count else {
                throw ParseError.missingValue(flag)
            }
            index = valueIndex
            return arguments[valueIndex]
        }

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "-h", "--help":
                options.showHelp = true
            case "--duration":
                let raw = try nextValue(for: arg)
                guard let value = Double(raw), value.isFinite, value >= 5.0 else {
                    throw ParseError.invalidValue(flag: arg, value: raw)
                }
                options.durationSeconds = value
            case "--interval":
                let raw = try nextValue(for: arg)
                guard let value = Double(raw), value.isFinite, value >= 0.5, value <= 60.0 else {
                    throw ParseError.invalidValue(flag: arg, value: raw)
                }
                options.sampleIntervalSeconds = value
            case "--burst-iterations":
                let raw = try nextValue(for: arg)
                guard let value = Int(raw), value >= 10, value <= 100_000 else {
                    throw ParseError.invalidValue(flag: arg, value: raw)
                }
                options.burstIterations = value
            case "--burst-settle":
                let raw = try nextValue(for: arg)
                guard let value = Double(raw), value.isFinite, value >= 1.0, value <= 120.0 else {
                    throw ParseError.invalidValue(flag: arg, value: raw)
                }
                options.burstSettleSeconds = value
            case "--whisper-model":
                let raw = try nextValue(for: arg)
                guard raw == "tiny.en" || raw == "base.en" else {
                    throw ParseError.invalidValue(flag: arg, value: raw)
                }
                options.whisperModel = raw
            case "--whisper-port":
                let raw = try nextValue(for: arg)
                guard let value = Int(raw), (1_024...65_535).contains(value) else {
                    throw ParseError.invalidValue(flag: arg, value: raw)
                }
                options.whisperPort = value
            case "--whisper-idle":
                let raw = try nextValue(for: arg)
                guard let value = Double(raw), value.isFinite, value >= 2.0, value <= 300.0 else {
                    throw ParseError.invalidValue(flag: arg, value: raw)
                }
                options.whisperIdleSeconds = value
            case "--skip-whisper":
                options.skipWhisper = true
            case "--output":
                let raw = try nextValue(for: arg)
                guard !raw.isEmpty else {
                    throw ParseError.invalidValue(flag: arg, value: raw)
                }
                options.outputPath = raw
            case "--release-tag":
                let raw = try nextValue(for: arg)
                guard !raw.isEmpty else {
                    throw ParseError.invalidValue(flag: arg, value: raw)
                }
                options.releaseTag = raw
            default:
                throw ParseError.unknownFlag(arg)
            }
            index += 1
        }

        if options.sampleIntervalSeconds > options.durationSeconds {
            options.sampleIntervalSeconds = max(0.5, options.durationSeconds / 2.0)
        }

        return options
    }
}
