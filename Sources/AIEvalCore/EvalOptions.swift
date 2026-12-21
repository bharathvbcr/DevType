import ExpanderEngine
import Foundation

/// Execution backend selected via `AIEvalHarness --backend`.
public enum EvalBackendKind: String, Codable, Equatable, Sendable, CaseIterable {
    case apple
    case local
    case embedded
    case router
}

/// Parsed CLI options for `AIEvalHarness`.
public struct EvalCLIOptions: Equatable, Sendable {
    public var backend: EvalBackendKind
    public var endpoint: String?
    public var model: String?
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
        backend: EvalBackendKind = .apple,
        endpoint: String? = nil,
        model: String? = nil,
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
        self.backend = backend
        self.endpoint = endpoint
        self.model = model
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
      --backend MODE             Transform backend: apple, local, embedded, or router (default: apple)
      --endpoint URL             Loopback Ollama/OpenAI endpoint URL for --backend local|router
      --model NAME               Local or curated embedded model identifier for --backend local|embedded|router
      --trials N                 Number of trials per corpus case (default: 3)
      --corpus PATH              Path to corpus JSON (default: bundled corpus.v2.json)
      --baseline PATH            Path to committed baseline JSON (default: strict built-in defaults)
      --json-out PATH            Write machine-readable JSON scorecard to PATH
      --markdown-out PATH        Write human-readable Markdown scorecard to PATH
      --kind RAW_VALUE           Filter evaluation to a single AITransformKind raw value
      --deferral-retries N       Max automatic retries on AITransformError.deferredBySystem (default: 3)
      --deferral-backoff-ms MS   Delay in milliseconds between deferral retries (default: 1500)
      --skip-judge               Disable subjective judge scoring (deterministic rubrics only)
      --skip-pipelines           Skip non-transform AI pipelines (palette routing, voice correction, snippet tagging; --backend apple only)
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
            case "--backend":
                let raw = try nextValue(for: arg)
                guard let parsedBackend = EvalBackendKind(rawValue: raw.lowercased()) else {
                    throw EvalCLIOptionsError.invalidBackend(raw)
                }
                options.backend = parsedBackend
            case "--endpoint":
                options.endpoint = try nextValue(for: arg)
            case "--model":
                options.model = try nextValue(for: arg)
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
                guard let kind = AITransformKind.named(raw), kind.requiresModel else {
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
    case invalidBackend(String)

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
        case .invalidBackend(let raw):
            let allowed = EvalBackendKind.allCases.map(\.rawValue).joined(separator: ", ")
            return "Invalid backend '\(raw)'. Expected one of: \(allowed)"
        }
    }
}
