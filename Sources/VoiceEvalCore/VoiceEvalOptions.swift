import ExpanderEngine
import Foundation

public enum VoiceEvalProviderSelection: String, CaseIterable, Codable, Equatable, Sendable {
    case whisper
    case appleAnalyzer = "apple-analyzer"
    case appleLegacy = "apple-legacy"
    case allLocal = "all"
}

public enum VoiceEvalCorrectorSelection: String, CaseIterable, Codable, Equatable, Sendable {
    case deterministic
    case none
}

public struct VoiceEvalCLIOptions: Equatable, Sendable {
    public var showHelp: Bool = false
    public var dryRun: Bool = false
    public var provider: VoiceEvalProviderSelection = .allLocal
    public var corrector: VoiceEvalCorrectorSelection = .deterministic
    public var privacyRoute: PrivacyRoute = .onDeviceOnly
    public var corpusPath: String?
    public var baselinePath: String?
    public var categoryFilter: VoiceEvalCategory?
    public var calibrateSamples: Int = 1
    public var jsonOutPath: String?
    public var markdownOutPath: String?
    public var writeBaselinePath: String?
    public var allowProvisionalBaseline: Bool = false

    public struct ParseError: Error, Equatable, LocalizedError, CustomStringConvertible {
        public let description: String
        public var errorDescription: String? { description }
        public init(_ description: String) { self.description = description }
    }

    public static let usageText = """
    DevType Tier 1 Headless Voice Evaluation Harness.
    Replays committed 16 kHz mono WAV fixtures through real on-device SpeechRecognizer
    adapters and CorrectionPipeline without mock transcripts or cloud API spend.

    usage: swift run -c release VoiceEvalHarness [options]

    options
      --provider P             Local ASR adapter: whisper, apple-analyzer, apple-legacy, all (default all).
      --corrector C            Post-corrector: deterministic, none (default deterministic).
      --corpus PATH            Path to a custom voice eval manifest.json (defaults to bundled corpus).
      --baseline PATH          Path to Eval/voice-baseline.json for regression gating.
      --category CAT           Filter clips to one category (clean, noisy, accent, technical, selfCorrection, silence).
      --calibrate-samples N    Number of repeated calibration passes for empirical noise floor (1..15, default 1).
      --write-baseline PATH    Write calibrated voice-baseline.json from --calibrate-samples runs.
      --json-out PATH          Write privacy-safe JSON report to PATH.
      --markdown-out PATH      Write privacy-safe Markdown summary to PATH.
      --dry-run                Validate corpus, baseline, and provider readiness without running ASR.
      --allow-provisional      Allow evaluating against a provisional baseline (default forbids provisional).
      --help, -h               Print this help text.
    """

    public static func parse(_ arguments: [String]) throws -> VoiceEvalCLIOptions {
        var options = VoiceEvalCLIOptions()
        var index = 0

        func nextValue(_ flag: String) throws -> String {
            index += 1
            guard index < arguments.count else {
                throw ParseError("\(flag) requires a value")
            }
            return arguments[index]
        }

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "--help", "-h":
                options.showHelp = true
            case "--dry-run":
                options.dryRun = true
            case "--allow-provisional":
                options.allowProvisionalBaseline = true
            case "--provider":
                let raw = try nextValue(arg).lowercased()
                if raw == "gemini" || raw == "cloud" {
                    throw ParseError(
                        "cloud provider '\(raw)' is forbidden in Tier 1 voice eval; default runs enforce .onDeviceOnly privacy routing with zero paid API spend"
                    )
                }
                guard let parsed = VoiceEvalProviderSelection(rawValue: raw) else {
                    throw ParseError("unknown --provider '\(raw)'; expected whisper, apple-analyzer, apple-legacy, or all")
                }
                options.provider = parsed
            case "--corrector":
                let raw = try nextValue(arg).lowercased()
                guard let parsed = VoiceEvalCorrectorSelection(rawValue: raw) else {
                    throw ParseError("unknown --corrector '\(raw)'; expected deterministic or none")
                }
                options.corrector = parsed
            case "--corpus":
                options.corpusPath = try nextValue(arg)
            case "--baseline":
                options.baselinePath = try nextValue(arg)
            case "--category":
                let raw = try nextValue(arg)
                guard let parsed = VoiceEvalCategory(rawValue: raw) else {
                    throw ParseError("unknown --category '\(raw)'")
                }
                options.categoryFilter = parsed
            case "--calibrate-samples":
                guard let count = Int(try nextValue(arg)), (1...15).contains(count) else {
                    throw ParseError("--calibrate-samples must be an integer between 1 and 15")
                }
                options.calibrateSamples = count
            case "--write-baseline":
                options.writeBaselinePath = try nextValue(arg)
            case "--json-out":
                options.jsonOutPath = try nextValue(arg)
            case "--markdown-out":
                options.markdownOutPath = try nextValue(arg)
            default:
                throw ParseError("unknown argument \(arg)")
            }
            index += 1
        }
        return options
    }
}
