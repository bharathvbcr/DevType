import ExpanderEngine
import Foundation

/// Parsed CLI options for `AIEvalHarness`.
public struct EvalCLIOptions: Equatable, Sendable {
    public var trials: Int
    public var corpusPath: String?
    public var baselinePath: String?
    public var jsonOutPath: String?
    public var markdownOutPath: String?
    public var kindFilter: AITransformKind?
    public var maxDeferralRetries: Int
    public var deferralBackoffMilliseconds: Int
    public var skipJudge: Bool
    public var skipPipelines: Bool
    public var skipLatencyBenchmarks: Bool
    public var showHelp: Bool

    public init(
        trials: Int = 3,
        corpusPath: String? = nil,
        baselinePath: String? = nil,
        jsonOutPath: String? = nil,
        markdownOutPath: String? = nil,
        kindFilter: AITransformKind? = nil,
        maxDeferralRetries: Int = 3,
        deferralBackoffMilliseconds: Int = 1_500,
        skipJudge: Bool = false,
        skipPipelines: Bool = false,
        skipLatencyBenchmarks: Bool = false,
        showHelp: Bool = false
    ) {
        self.trials = trials
        self.corpusPath = corpusPath
        self.baselinePath = baselinePath
        self.jsonOutPath = jsonOutPath
        self.markdownOutPath = markdownOutPath
        self.kindFilter = kindFilter
        self.maxDeferralRetries = maxDeferralRetries
        self.deferralBackoffMilliseconds = deferralBackoffMilliseconds
        self.skipJudge = skipJudge
        self.skipPipelines = skipPipelines
        self.skipLatencyBenchmarks = skipLatencyBenchmarks
        self.showHelp = showHelp
    }

    public static let usageText = """
    Usage: AIEvalHarness [options]

    Options:
      --trials N                 Number of trials per corpus case (default: 3)
      --corpus PATH              Path to corpus JSON (default: bundled corpus.v2.json)
      --baseline PATH            Path to committed baseline JSON (default: strict built-in defaults)
      --json-out PATH            Write machine-readable JSON scorecard to PATH
      --markdown-out PATH        Write human-readable Markdown scorecard to PATH
      --kind RAW_VALUE           Filter evaluation to a single AITransformKind raw value
      --deferral-retries N       Max automatic retries on AITransformError.deferredBySystem (default: 3)
      --deferral-backoff-ms MS   Delay in milliseconds between deferral retries (default: 1500)
      --skip-judge               Disable subjective judge scoring (deterministic rubrics only)
      --skip-pipelines           Skip non-transform AI pipelines (palette routing, voice correction, snippet tagging)
      --skip-latency-benchmarks  Skip streaming latency and multi-line amplification benchmarks
      -h, --help                 Show this help message
    """

    public static func parse(_ arguments: [String]) throws -> EvalCLIOptions {
        var options = EvalCLIOptions()
        var index = 0

        func nextValue(for flag: String) throws -> String {
            guard index + 1 < arguments.count else {
                throw EvalCLIOptionsError.missingValue(flag)
            }
            index += 1
            return arguments[index]
        }

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "-h", "--help":
                options.showHelp = true
            case "--trials":
                let raw = try nextValue(for: arg)
                guard let value = Int(raw), value >= 1 else {
                    throw EvalCLIOptionsError.invalidInteger(flag: arg, value: raw)
                }
                options.trials = value
            case "--corpus":
                options.corpusPath = try nextValue(for: arg)
            case "--baseline":
                options.baselinePath = try nextValue(for: arg)
            case "--json-out":
                options.jsonOutPath = try nextValue(for: arg)
            case "--markdown-out":
                options.markdownOutPath = try nextValue(for: arg)
            case "--kind":
                let raw = try nextValue(for: arg)
                guard let kind = AITransformKind.named(raw), kind.requiresModel, kind != .custom else {
                    throw EvalCLIOptionsError.invalidKind(raw)
                }
                options.kindFilter = kind
            case "--deferral-retries":
                let raw = try nextValue(for: arg)
                guard let value = Int(raw), value >= 0 else {
                    throw EvalCLIOptionsError.invalidInteger(flag: arg, value: raw)
                }
                options.maxDeferralRetries = value
            case "--deferral-backoff-ms":
                let raw = try nextValue(for: arg)
                guard let value = Int(raw), value >= 0 else {
                    throw EvalCLIOptionsError.invalidInteger(flag: arg, value: raw)
                }
                options.deferralBackoffMilliseconds = value
            case "--skip-judge":
                options.skipJudge = true
            case "--skip-pipelines":
                options.skipPipelines = true
            case "--skip-latency-benchmarks":
                options.skipLatencyBenchmarks = true
            default:
                throw EvalCLIOptionsError.unknownFlag(arg)
            }
            index += 1
        }

        return options
    }
}

public enum EvalCLIOptionsError: Error, LocalizedError, Equatable, Sendable {
    case unknownFlag(String)
    case missingValue(String)
    case invalidInteger(flag: String, value: String)
    case invalidKind(String)

    public var errorDescription: String? {
        switch self {
        case .unknownFlag(let flag):
            return "Unknown option: \(flag)"
        case .missingValue(let flag):
            return "Missing value for option: \(flag)"
        case .invalidInteger(let flag, let value):
            return "Invalid integer '\(value)' for option \(flag)"
        case .invalidKind(let raw):
            return "Unknown or non-model AITransformKind: '\(raw)'"
        }
    }
}
