import Foundation

/// Per-category pass-rate gate and committed baseline reference.
public struct MarkdownCategoryBaseline: Codable, Equatable, Sendable {
    public let suite: String
    public let minPassRate: Double
    public let baselinePassRate: Double
    public let maxRegression: Double?

    public init(
        suite: String,
        minPassRate: Double,
        baselinePassRate: Double,
        maxRegression: Double? = nil
    ) {
        self.suite = suite
        self.minPassRate = minPassRate
        self.baselinePassRate = baselinePassRate
        self.maxRegression = maxRegression
    }
}

/// Committed baseline file (`Eval/markdown-baseline.json`) used to enforce conformance regression gates.
public struct MarkdownEvalBaseline: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let commonMarkSpecVersion: String
    public let defaultMaxRegression: Double
    public let docsCorpusMinPassRate: Double
    public let categories: [String: MarkdownCategoryBaseline]

    public init(
        schemaVersion: Int = 1,
        corpusVersion: String = MarkdownEvalCorpus.corpusVersion,
        commonMarkSpecVersion: String = MarkdownEvalCorpus.commonMarkSpecVersion,
        defaultMaxRegression: Double = 0.0,
        docsCorpusMinPassRate: Double = 1.0,
        categories: [String: MarkdownCategoryBaseline]
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.commonMarkSpecVersion = commonMarkSpecVersion
        self.defaultMaxRegression = defaultMaxRegression
        self.docsCorpusMinPassRate = docsCorpusMinPassRate
        self.categories = categories
    }

    public static func load(from url: URL) throws -> MarkdownEvalBaseline {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(MarkdownEvalBaseline.self, from: data)
    }

    public func encodeJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public func validate() throws {
        guard schemaVersion == 1 else {
            throw MarkdownEvalBaselineError.unsupportedSchemaVersion(schemaVersion)
        }
        guard defaultMaxRegression >= 0.0 else {
            throw MarkdownEvalBaselineError.invalidThreshold("defaultMaxRegression must be non-negative")
        }
        guard docsCorpusMinPassRate >= 0.0 && docsCorpusMinPassRate <= 1.0 else {
            throw MarkdownEvalBaselineError.invalidThreshold("docsCorpusMinPassRate must be within 0...1")
        }
        for (name, rule) in categories {
            guard rule.minPassRate >= 0.0 && rule.minPassRate <= 1.0 else {
                throw MarkdownEvalBaselineError.invalidThreshold("Category '\(name)' minPassRate out of bounds")
            }
            guard rule.baselinePassRate >= 0.0 && rule.baselinePassRate <= 1.0 else {
                throw MarkdownEvalBaselineError.invalidThreshold("Category '\(name)' baselinePassRate out of bounds")
            }
            if let maxDrop = rule.maxRegression, maxDrop < 0.0 {
                throw MarkdownEvalBaselineError.invalidThreshold("Category '\(name)' maxRegression must be non-negative")
            }
        }
    }

    public func threshold(for category: String, suite: String) -> MarkdownCategoryBaseline {
        if let configured = categories[category] {
            return configured
        }
        return MarkdownCategoryBaseline(
            suite: suite,
            minPassRate: 0.0,
            baselinePassRate: 0.0,
            maxRegression: defaultMaxRegression
        )
    }
}

public enum MarkdownEvalBaselineError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case invalidThreshold(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let version):
            return "Unsupported markdown baseline schemaVersion: \(version)."
        case .invalidThreshold(let detail):
            return "Invalid markdown baseline threshold: \(detail)."
        }
    }
}

public struct MarkdownGateFailure: Codable, Equatable, Sendable {
    public let category: String
    public let reason: String

    public init(category: String, reason: String) {
        self.category = category
        self.reason = reason
    }
}

public struct MarkdownGateVerdict: Codable, Equatable, Sendable {
    public let passed: Bool
    public let failures: [MarkdownGateFailure]

    public init(failures: [MarkdownGateFailure]) {
        self.failures = failures
        self.passed = failures.isEmpty
    }
}

/// Evaluates per-category pass rates and docs corpus checks against a committed baseline.
public enum MarkdownEvalGateEvaluator {
    private static let epsilon = 1e-9

    public static func evaluate(
        categories: [MarkdownCategorySummary],
        docsCorpus: MarkdownDocsCorpusSummary?,
        baseline: MarkdownEvalBaseline
    ) -> MarkdownGateVerdict {
        var failures: [MarkdownGateFailure] = []

        for summary in categories {
            let rule = baseline.threshold(for: summary.category, suite: summary.suite)

            if summary.passRate + epsilon < rule.minPassRate {
                failures.append(MarkdownGateFailure(
                    category: summary.category,
                    reason: String(
                        format: "Pass rate %.1f%% dropped below minimum threshold %.1f%%",
                        summary.passRate * 100.0,
                        rule.minPassRate * 100.0
                    )
                ))
            }

            let allowedDrop = rule.maxRegression ?? baseline.defaultMaxRegression
            let regressionFloor = max(0.0, rule.baselinePassRate - allowedDrop)
            if summary.passRate + epsilon < regressionFloor {
                failures.append(MarkdownGateFailure(
                    category: summary.category,
                    reason: String(
                        format: "Pass rate %.1f%% regressed from baseline %.1f%% (floor %.1f%%)",
                        summary.passRate * 100.0,
                        rule.baselinePassRate * 100.0,
                        regressionFloor * 100.0
                    )
                ))
            }
        }

        if let docs = docsCorpus {
            if docs.passRate + epsilon < baseline.docsCorpusMinPassRate {
                failures.append(MarkdownGateFailure(
                    category: "docs_corpus",
                    reason: String(
                        format: "Docs corpus pass rate %.1f%% (%d/%d) dropped below threshold %.1f%%",
                        docs.passRate * 100.0,
                        docs.passedFiles,
                        docs.totalFiles,
                        baseline.docsCorpusMinPassRate * 100.0
                    )
                ))
            }
        }

        return MarkdownGateVerdict(failures: failures)
    }
}
