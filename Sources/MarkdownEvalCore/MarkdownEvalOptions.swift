import Foundation

/// Parsed CLI options for `MarkdownEvalHarness`.
public struct MarkdownEvalCLIOptions: Equatable, Sendable {
    public var baselinePath: String?
    public var docsDirectoryPaths: [String]
    public var jsonOutPath: String?
    public var markdownOutPath: String?
    public var categoryFilter: String?
    public var writeBaselinePath: String?
    public var verifyMermaidWebView: Bool
    public var showHelp: Bool

    /// Convenience accessor for the first configured `--docs-dir` path.
    public var docsDirectoryPath: String? {
        get { docsDirectoryPaths.first }
        set { docsDirectoryPaths = newValue.map { [$0] } ?? [] }
    }

    public init(
        baselinePath: String? = nil,
        docsDirectoryPaths: [String] = [],
        jsonOutPath: String? = nil,
        markdownOutPath: String? = nil,
        categoryFilter: String? = nil,
        writeBaselinePath: String? = nil,
        verifyMermaidWebView: Bool = false,
        showHelp: Bool = false
    ) {
        self.baselinePath = baselinePath
        self.docsDirectoryPaths = docsDirectoryPaths
        self.jsonOutPath = jsonOutPath
        self.markdownOutPath = markdownOutPath
        self.categoryFilter = categoryFilter
        self.writeBaselinePath = writeBaselinePath
        self.verifyMermaidWebView = verifyMermaidWebView
        self.showHelp = showHelp
    }

    public static let usageText = """
    Usage: MarkdownEvalHarness [options]

    Options:
      --baseline PATH            Path to committed baseline JSON (default: permissive zero baseline)
      --docs-dir PATH            Path to a Markdown docs/corpus directory to evaluate (repeatable)
      --json-out PATH            Write machine-readable JSON scorecard to PATH
      --markdown-out PATH        Write human-readable Markdown scorecard to PATH
      --category NAME            Filter evaluation to a single category name
      --write-baseline PATH      Write an updated baseline JSON from the current run to PATH
      --verify-mermaid-webview   Verify Mermaid SVG rendering and fallbacks in headless WKWebView
      -h, --help                 Show this help message
    """

    public static func parse(_ arguments: [String]) throws -> MarkdownEvalCLIOptions {
        var options = MarkdownEvalCLIOptions()
        var index = 0

        func nextValue(for flag: String) throws -> String {
            guard index + 1 < arguments.count else {
                throw MarkdownEvalCLIOptionsError.missingValue(flag)
            }
            index += 1
            return arguments[index]
        }

        while index < arguments.count {
            let arg = arguments[index]
            switch arg {
            case "-h", "--help":
                options.showHelp = true
            case "--baseline":
                options.baselinePath = try nextValue(for: arg)
            case "--docs-dir":
                options.docsDirectoryPaths.append(try nextValue(for: arg))
            case "--json-out":
                options.jsonOutPath = try nextValue(for: arg)
            case "--markdown-out":
                options.markdownOutPath = try nextValue(for: arg)
            case "--category":
                options.categoryFilter = try nextValue(for: arg)
            case "--write-baseline":
                options.writeBaselinePath = try nextValue(for: arg)
            case "--verify-mermaid-webview":
                options.verifyMermaidWebView = true
            default:
                throw MarkdownEvalCLIOptionsError.unknownFlag(arg)
            }
            index += 1
        }

        return options
    }
}

public enum MarkdownEvalCLIOptionsError: Error, LocalizedError, Equatable, Sendable {
    case unknownFlag(String)
    case missingValue(String)

    public var errorDescription: String? {
        switch self {
        case .unknownFlag(let flag):
            return "Unknown option: \(flag)"
        case .missingValue(let flag):
            return "Missing value for option: \(flag)"
        }
    }
}
