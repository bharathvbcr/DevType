import ExpanderEngine
import Foundation

/// Versioned evaluation corpus loaded from `corpus.v2.json` (or `corpus.v1.json`) or an explicit file path.
public struct EvalCorpus: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let description: String
    public let cases: [EvalCase]

    public init(
        schemaVersion: Int,
        corpusVersion: String,
        description: String,
        cases: [EvalCase]
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.description = description
        self.cases = cases
    }

    /// All 23 built-in transforms that require Apple Foundation Models.
    public static var allModelBackedKinds: [AITransformKind] {
        AITransformKind.builtInPalette.filter(\.requiresModel)
    }

    /// Subjective writing transforms graded with both deterministic guards and the structured judge.
    public static let subjectiveKinds: Set<AITransformKind> = [
        .rewrite,
        .paraphrase,
        .expand,
        .condense,
        .formal,
        .friendly,
        .promptEnhance
    ]

    /// Objective formats whose deterministic structural checks must never be replaced by a judge.
    public static let strictObjectiveKinds: Set<AITransformKind> = [
        .toJson,
        .toTable,
        .proofread,
        .gitCommitMessage
    ]

    /// Minimum stratified cases required per model-backed kind for schema v2+ corpora.
    public static let minimumCasesPerKindV2 = 5

    /// Loads the versioned corpus bundled with `AIEvalCore` (defaults to `corpus.v2.json`).
    public static func loadBundledDefault() throws -> EvalCorpus {
        let candidates = ["corpus.v2", "corpus.v1"]
        for name in candidates {
            if let url = Bundle.module.url(
                forResource: name,
                withExtension: "json",
                subdirectory: "Resources"
            ) ?? Bundle.module.url(forResource: name, withExtension: "json") {
                return try load(from: url)
            }
        }
        throw EvalCorpusError.missingBundledCorpus
    }

    /// Loads the bundled PII placeholder-integrity corpus (`pii-placeholder-corpus.v1.json`).
    public static func loadBundledPIIPlaceholderCorpus() throws -> EvalCorpus {
        if let url = Bundle.module.url(
            forResource: "pii-placeholder-corpus.v1",
            withExtension: "json",
            subdirectory: "Resources"
        ) ?? Bundle.module.url(forResource: "pii-placeholder-corpus.v1", withExtension: "json") {
            return try load(from: url)
        }
        throw EvalCorpusError.missingBundledPIICorpus
    }

    /// Loads and decodes a corpus JSON file from disk.
    public static func load(from url: URL) throws -> EvalCorpus {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        return try decoder.decode(EvalCorpus.self, from: data)
    }

    /// Validates schema version, unique IDs, non-empty inputs, 23-kind coverage, and v2 stratification counts.
    public func validate(
        requireAllKinds: Bool = true,
        minimumCasesPerKind: Int? = nil
    ) throws {
        guard schemaVersion == 1 || schemaVersion == 2 else {
            throw EvalCorpusError.unsupportedSchemaVersion(schemaVersion)
        }
        guard !cases.isEmpty else {
            throw EvalCorpusError.emptyCorpus
        }

        var seenIDs = Set<String>()
        var coveredKinds = Set<AITransformKind>()
        var countsByKind: [AITransformKind: Int] = [:]

        for item in cases {
            guard !item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw EvalCorpusError.invalidCase(id: item.id, reason: "case id is empty")
            }
            guard seenIDs.insert(item.id).inserted else {
                throw EvalCorpusError.duplicateCaseID(item.id)
            }
            guard let kind = item.transformKind else {
                throw EvalCorpusError.unknownTransformKind(caseID: item.id, rawKind: item.kind)
            }
            guard kind.requiresModel else {
                throw EvalCorpusError.invalidCase(
                    id: item.id,
                    reason: "kind '\(item.kind)' is not a model-backed transform"
                )
            }
            if kind == .custom {
                guard let rawInstructions = item.customInstructions,
                      AIActionSelection.normalized(rawInstructions) != nil else {
                    throw EvalCorpusError.invalidCase(
                        id: item.id,
                        reason: "custom case must declare non-empty customInstructions"
                    )
                }
            }
            guard !item.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw EvalCorpusError.invalidCase(id: item.id, reason: "input is empty")
            }
            if Self.subjectiveKinds.contains(kind), item.judgeCriteria == nil {
                throw EvalCorpusError.invalidCase(
                    id: item.id,
                    reason: "subjective kind '\(kind.rawValue)' must declare judgeCriteria"
                )
            }
            if Self.strictObjectiveKinds.contains(kind), item.judgeCriteria != nil {
                throw EvalCorpusError.invalidCase(
                    id: item.id,
                    reason: "strict objective kind '\(kind.rawValue)' must not use judgeCriteria"
                )
            }
            coveredKinds.insert(kind)
            countsByKind[kind, default: 0] += 1
        }

        if requireAllKinds {
            let expected = Set(Self.allModelBackedKinds)
            let missing = expected.subtracting(coveredKinds).map(\.rawValue).sorted()
            if !missing.isEmpty {
                throw EvalCorpusError.missingTransformKinds(missing)
            }
            let minRequired = minimumCasesPerKind ?? (schemaVersion >= 2 ? Self.minimumCasesPerKindV2 : 1)
            if minRequired > 1 {
                let undercovered = Self.allModelBackedKinds
                    .filter { (countsByKind[$0] ?? 0) < minRequired }
                    .map { "\($0.rawValue) (\(countsByKind[$0] ?? 0)/\(minRequired))" }
                    .sorted()
                if !undercovered.isEmpty {
                    throw EvalCorpusError.insufficientCasesPerKind(undercovered)
                }
            }
        }
    }

    /// Returns cases filtered to a specific transform kind when requested.
    public func filtered(kind: AITransformKind?) -> [EvalCase] {
        guard let kind else { return cases }
        return cases.filter { $0.transformKind == kind }
    }
}

public struct EvalCase: Codable, Equatable, Sendable {
    public let id: String
    public let kind: String
    public let stratum: String?
    public let title: String
    public let input: String
    public let customInstructions: String?
    public let expected: DeterministicExpectations
    public let judgeCriteria: JudgeExpectations?

    public init(
        id: String,
        kind: String,
        stratum: String? = nil,
        title: String,
        input: String,
        customInstructions: String? = nil,
        expected: DeterministicExpectations,
        judgeCriteria: JudgeExpectations? = nil
    ) {
        self.id = id
        self.kind = kind
        self.stratum = stratum
        self.title = title
        self.input = input
        self.customInstructions = customInstructions
        self.expected = expected
        self.judgeCriteria = judgeCriteria
    }

    public var transformKind: AITransformKind? {
        AITransformKind.named(kind)
    }
}

public struct DeterministicExpectations: Codable, Equatable, Sendable {
    public let requiredSubstrings: [String]?
    public let requiredAnySubstrings: [String]?
    public let requiredAnySecondarySubstrings: [String]?
    public let forbiddenSubstrings: [String]?
    public let mustDifferFromInput: Bool?
    public let preserveLineStructure: Bool?
    public let preserveSurroundingWhitespace: Bool?
    public let requireTerminalPunctuation: Bool?
    public let requireValidJSON: Bool?
    public let requireMarkdownTable: Bool?
    public let requireMarkdownStructure: Bool?
    public let forbidWholeCodeFence: Bool?
    public let requireConventionalCommit: Bool?
    public let maxSubjectLength: Int?
    public let requireBulletList: Bool?
    public let minBulletCount: Int?
    public let requireSQLStructure: Bool?
    public let minLength: Int?
    public let maxLength: Int?
    public let minLengthRatio: Double?
    public let maxLengthRatio: Double?
    public let requirePlaceholderIntegrity: Bool?
    public let expectedRestoredTokens: [String]?

    public init(
        requiredSubstrings: [String]? = nil,
        requiredAnySubstrings: [String]? = nil,
        requiredAnySecondarySubstrings: [String]? = nil,
        forbiddenSubstrings: [String]? = nil,
        mustDifferFromInput: Bool? = nil,
        preserveLineStructure: Bool? = nil,
        preserveSurroundingWhitespace: Bool? = nil,
        requireTerminalPunctuation: Bool? = nil,
        requireValidJSON: Bool? = nil,
        requireMarkdownTable: Bool? = nil,
        requireMarkdownStructure: Bool? = nil,
        forbidWholeCodeFence: Bool? = nil,
        requireConventionalCommit: Bool? = nil,
        maxSubjectLength: Int? = nil,
        requireBulletList: Bool? = nil,
        minBulletCount: Int? = nil,
        requireSQLStructure: Bool? = nil,
        minLength: Int? = nil,
        maxLength: Int? = nil,
        minLengthRatio: Double? = nil,
        maxLengthRatio: Double? = nil,
        requirePlaceholderIntegrity: Bool? = nil,
        expectedRestoredTokens: [String]? = nil
    ) {
        self.requiredSubstrings = requiredSubstrings
        self.requiredAnySubstrings = requiredAnySubstrings
        self.requiredAnySecondarySubstrings = requiredAnySecondarySubstrings
        self.forbiddenSubstrings = forbiddenSubstrings
        self.mustDifferFromInput = mustDifferFromInput
        self.preserveLineStructure = preserveLineStructure
        self.preserveSurroundingWhitespace = preserveSurroundingWhitespace
        self.requireTerminalPunctuation = requireTerminalPunctuation
        self.requireValidJSON = requireValidJSON
        self.requireMarkdownTable = requireMarkdownTable
        self.requireMarkdownStructure = requireMarkdownStructure
        self.forbidWholeCodeFence = forbidWholeCodeFence
        self.requireConventionalCommit = requireConventionalCommit
        self.maxSubjectLength = maxSubjectLength
        self.requireBulletList = requireBulletList
        self.minBulletCount = minBulletCount
        self.requireSQLStructure = requireSQLStructure
        self.minLength = minLength
        self.maxLength = maxLength
        self.minLengthRatio = minLengthRatio
        self.maxLengthRatio = maxLengthRatio
        self.requirePlaceholderIntegrity = requirePlaceholderIntegrity
        self.expectedRestoredTokens = expectedRestoredTokens
    }
}

public struct JudgeExpectations: Codable, Equatable, Sendable {
    public let objective: String
    public let minTone: Double
    public let minFaithfulness: Double
    public let minConciseness: Double

    public init(
        objective: String,
        minTone: Double = 3.5,
        minFaithfulness: Double = 4.0,
        minConciseness: Double = 3.5
    ) {
        self.objective = objective
        self.minTone = minTone
        self.minFaithfulness = minFaithfulness
        self.minConciseness = minConciseness
    }
}

public enum EvalCorpusError: Error, LocalizedError, Equatable, Sendable {
    case missingBundledCorpus
    case missingBundledPIICorpus
    case unsupportedSchemaVersion(Int)
    case emptyCorpus
    case duplicateCaseID(String)
    case unknownTransformKind(caseID: String, rawKind: String)
    case invalidCase(id: String, reason: String)
    case missingTransformKinds([String])
    case insufficientCasesPerKind([String])

    public var errorDescription: String? {
        switch self {
        case .missingBundledCorpus:
            return "Bundled corpus.v2.json resource not found in AIEvalCore."
        case .missingBundledPIICorpus:
            return "Bundled pii-placeholder-corpus.v1.json resource not found in AIEvalCore."
        case .unsupportedSchemaVersion(let version):
            return "Unsupported corpus schemaVersion: \(version)."
        case .emptyCorpus:
            return "Evaluation corpus contains no cases."
        case .duplicateCaseID(let id):
            return "Duplicate evaluation case id: \(id)."
        case .unknownTransformKind(let caseID, let rawKind):
            return "Case '\(caseID)' references unknown AITransformKind '\(rawKind)'."
        case .invalidCase(let id, let reason):
            return "Invalid evaluation case '\(id)': \(reason)."
        case .missingTransformKinds(let missing):
            return "Corpus is missing built-in model-backed kinds: \(missing.joined(separator: ", "))."
        case .insufficientCasesPerKind(let undercovered):
            return "Corpus has too few stratified cases for kinds: \(undercovered.joined(separator: ", "))."
        }
    }
}
