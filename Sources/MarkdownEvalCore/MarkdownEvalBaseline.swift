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

/// Classification of an intentional security or product-policy divergence from the CommonMark spec.
public enum MarkdownPolicyExclusionKind: String, Codable, Equatable, Sendable {
    /// Excludes an entire CommonMark category (e.g. `HTML blocks`, `Raw HTML`, `Images`).
    case category
    /// Excludes individual CommonMark cases whose expected HTML requires a link URI scheme
    /// disallowed by `MarkdownLinkPolicy` (relative, scheme-relative, or unlisted schemes).
    case disallowedLinkSchemes
}

/// Documents an intentional security divergence separately from compiler conformance failures.
public struct MarkdownPolicyExclusion: Codable, Equatable, Sendable {
    public let id: String
    public let kind: MarkdownPolicyExclusionKind
    public let category: String?
    public let reason: String

    public init(
        id: String,
        kind: MarkdownPolicyExclusionKind,
        category: String? = nil,
        reason: String
    ) {
        self.id = id
        self.kind = kind
        self.category = category
        self.reason = reason
    }
}

/// Committed baseline file (`Eval/markdown-baseline.json`) used to enforce conformance regression gates.
public struct MarkdownEvalBaseline: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public static let defaultPolicyExclusions: [MarkdownPolicyExclusion] = [
        MarkdownPolicyExclusion(
            id: "security.html_blocks",
            kind: .category,
            category: "HTML blocks",
            reason: "DevType escapes raw HTML blocks instead of injecting raw HTML into pasteboard or preview."
        ),
        MarkdownPolicyExclusion(
            id: "security.raw_html",
            kind: .category,
            category: "Raw HTML",
            reason: "DevType escapes inline raw HTML to prevent XSS and attribute breakout."
        ),
        MarkdownPolicyExclusion(
            id: "security.images",
            kind: .category,
            category: "Images",
            reason: "DevType renders images as offline alt text (never <img> tags) to prevent remote fetches and tracking pixels."
        ),
        MarkdownPolicyExclusion(
            id: "security.gfm_disallowed_raw_html",
            kind: .category,
            category: "Disallowed Raw HTML (extension)",
            reason: "DevType escapes all raw HTML rather than only the 9 GFM tagfilter tags to prevent XSS and attribute breakout."
        ),
        MarkdownPolicyExclusion(
            id: "security.disallowed_link_schemes",
            kind: .disallowedLinkSchemes,
            reason: "MarkdownLinkPolicy allowlists only explicit https, http, and mailto URI schemes; relative and unlisted schemes are intentionally stripped."
        )
    ]

    public let schemaVersion: Int
    public let corpusVersion: String
    public let commonMarkSpecVersion: String
    public let defaultMaxRegression: Double
    public let docsCorpusMinPassRate: Double
    public let policyExclusions: [MarkdownPolicyExclusion]
    public let categories: [String: MarkdownCategoryBaseline]

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case corpusVersion
        case commonMarkSpecVersion
        case defaultMaxRegression
        case docsCorpusMinPassRate
        case policyExclusions
        case categories
    }

    public init(
        schemaVersion: Int = MarkdownEvalBaseline.currentSchemaVersion,
        corpusVersion: String = MarkdownEvalCorpus.corpusVersion,
        commonMarkSpecVersion: String = MarkdownEvalCorpus.commonMarkSpecVersion,
        defaultMaxRegression: Double = 0.0,
        docsCorpusMinPassRate: Double = 1.0,
        policyExclusions: [MarkdownPolicyExclusion] = [],
        categories: [String: MarkdownCategoryBaseline]
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.commonMarkSpecVersion = commonMarkSpecVersion
        self.defaultMaxRegression = defaultMaxRegression
        self.docsCorpusMinPassRate = docsCorpusMinPassRate
        self.policyExclusions = policyExclusions
        self.categories = categories
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        self.corpusVersion = try container.decode(String.self, forKey: .corpusVersion)
        self.commonMarkSpecVersion = try container.decode(String.self, forKey: .commonMarkSpecVersion)
        self.defaultMaxRegression = try container.decode(Double.self, forKey: .defaultMaxRegression)
        self.docsCorpusMinPassRate = try container.decode(Double.self, forKey: .docsCorpusMinPassRate)
        self.policyExclusions = try container.decodeIfPresent([MarkdownPolicyExclusion].self, forKey: .policyExclusions) ?? []
        self.categories = try container.decode([String: MarkdownCategoryBaseline].self, forKey: .categories)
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
        guard schemaVersion == 1 || schemaVersion == Self.currentSchemaVersion else {
            throw MarkdownEvalBaselineError.unsupportedSchemaVersion(schemaVersion)
        }
        guard defaultMaxRegression >= 0.0 else {
            throw MarkdownEvalBaselineError.invalidThreshold("defaultMaxRegression must be non-negative")
        }
        guard docsCorpusMinPassRate >= 0.0 && docsCorpusMinPassRate <= 1.0 else {
            throw MarkdownEvalBaselineError.invalidThreshold("docsCorpusMinPassRate must be within 0...1")
        }
        var seenExclusionIDs: Set<String> = []
        for exclusion in policyExclusions {
            let trimmedID = exclusion.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedID.isEmpty else {
                throw MarkdownEvalBaselineError.invalidThreshold("policyExclusion id must not be empty")
            }
            guard seenExclusionIDs.insert(trimmedID).inserted else {
                throw MarkdownEvalBaselineError.invalidThreshold("Duplicate policyExclusion id '\(trimmedID)'")
            }
            let trimmedReason = exclusion.reason.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedReason.isEmpty else {
                throw MarkdownEvalBaselineError.invalidThreshold("policyExclusion '\(trimmedID)' reason must not be empty")
            }
            if exclusion.kind == .category {
                let trimmedCategory = exclusion.category?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !trimmedCategory.isEmpty else {
                    throw MarkdownEvalBaselineError.invalidThreshold(
                        "policyExclusion '\(trimmedID)' of kind 'category' requires a non-empty category"
                    )
                }
            }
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

    public func isCategoryExcludedByPolicy(_ category: String) -> Bool {
        policyExclusions.contains { exclusion in
            exclusion.kind == .category
                && exclusion.category?.caseInsensitiveCompare(category) == .orderedSame
        }
    }

    public var excludesDisallowedLinkSchemes: Bool {
        policyExclusions.contains { $0.kind == .disallowedLinkSchemes }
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

/// Evaluates per-category pass rates, docs corpus checks, and optional WKWebView Mermaid verification
/// against a committed baseline.
public enum MarkdownEvalGateEvaluator {
    private static let epsilon = 1e-9

    public static func evaluate(
        categories: [MarkdownCategorySummary],
        docsCorpus: MarkdownDocsCorpusSummary?,
        baseline: MarkdownEvalBaseline,
        mermaidWebView: MarkdownMermaidWebViewSummary? = nil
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

        if let webView = mermaidWebView {
            if webView.diagrams.isEmpty {
                failures.append(MarkdownGateFailure(
                    category: "mermaid_webview",
                    reason: "Mermaid WKWebView verification ran with 0 diagrams"
                ))
            }
            for diagram in webView.diagrams where !diagram.passed {
                failures.append(MarkdownGateFailure(
                    category: "mermaid_webview.\(diagram.id)",
                    reason: diagram.detail ?? "Mermaid WKWebView verification failed"
                ))
            }
        }

        return MarkdownGateVerdict(failures: failures)
    }
}
