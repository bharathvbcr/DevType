import CryptoKit
import Foundation

/// A single test case from the official CommonMark spec JSON (`spec.json`).
public struct CommonMarkSpecCase: Codable, Equatable, Sendable {
    public let markdown: String
    public let html: String
    public let example: Int
    public let startLine: Int
    public let endLine: Int
    public let section: String

    enum CodingKeys: String, CodingKey {
        case markdown
        case html
        case example
        case startLine = "start_line"
        case endLine = "end_line"
        case section
    }

    public init(
        markdown: String,
        html: String,
        example: Int,
        startLine: Int,
        endLine: Int,
        section: String
    ) {
        self.markdown = markdown
        self.html = html
        self.example = example
        self.startLine = startLine
        self.endLine = endLine
        self.section = section
    }
}

/// A single GFM extension or Mermaid conformance fixture case.
public struct MarkdownExtensionCase: Codable, Equatable, Sendable {
    public let id: String
    public let category: String
    public let title: String
    public let markdown: String
    public let expectedHTML: String
    public let forbiddenHTMLSubstrings: [String]?
    public let requiredPlainSubstrings: [String]?
    public let expectMermaidFallback: Bool?

    public init(
        id: String,
        category: String,
        title: String,
        markdown: String,
        expectedHTML: String,
        forbiddenHTMLSubstrings: [String]? = nil,
        requiredPlainSubstrings: [String]? = nil,
        expectMermaidFallback: Bool? = nil
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.markdown = markdown
        self.expectedHTML = expectedHTML
        self.forbiddenHTMLSubstrings = forbiddenHTMLSubstrings
        self.requiredPlainSubstrings = requiredPlainSubstrings
        self.expectMermaidFallback = expectMermaidFallback
    }
}

/// Versioned fixture file for GFM extensions or Mermaid diagrams.
public struct MarkdownExtensionFixtureSet: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let suite: String
    public let cases: [MarkdownExtensionCase]

    public init(
        schemaVersion: Int,
        corpusVersion: String,
        suite: String,
        cases: [MarkdownExtensionCase]
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.suite = suite
        self.cases = cases
    }
}

/// A single shared Mermaid SVG / Markdown XSS fixture case synchronized across DevType and Portfolio-VBCR.
public struct MermaidXSSCase: Codable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let mode: String
    public let rawSvg: String?
    public let markdown: String?
    public let forbidTags: [String]
    public let forbidUnsafeUris: Bool
    public let requiredSelectors: [String]?
    public let expectedPreservedHrefs: [String]?

    public init(
        id: String,
        title: String,
        mode: String,
        rawSvg: String? = nil,
        markdown: String? = nil,
        forbidTags: [String],
        forbidUnsafeUris: Bool = true,
        requiredSelectors: [String]? = nil,
        expectedPreservedHrefs: [String]? = nil
    ) {
        self.id = id
        self.title = title
        self.mode = mode
        self.rawSvg = rawSvg
        self.markdown = markdown
        self.forbidTags = forbidTags
        self.forbidUnsafeUris = forbidUnsafeUris
        self.requiredSelectors = requiredSelectors
        self.expectedPreservedHrefs = expectedPreservedHrefs
    }
}

/// Versioned Mermaid XSS fixture corpus shared across repositories.
public struct MermaidXSSFixtureSet: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let corpusVersion: String
    public let suite: String
    public let cases: [MermaidXSSCase]

    public init(
        schemaVersion: Int,
        corpusVersion: String,
        suite: String,
        cases: [MermaidXSSCase]
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.suite = suite
        self.cases = cases
    }
}

/// SHA-256 provenance metadata for the shared Mermaid XSS fixture corpus.
public struct MermaidXSSProvenance: Codable, Equatable, Sendable {
    public let schemaVersion: String
    public let corpusVersion: String
    public let suite: String
    public let file: String
    public let caseCount: Int
    public let sha256: String
    public let sharedRepos: [String]

    public init(
        schemaVersion: String,
        corpusVersion: String,
        suite: String,
        file: String,
        caseCount: Int,
        sha256: String,
        sharedRepos: [String]
    ) {
        self.schemaVersion = schemaVersion
        self.corpusVersion = corpusVersion
        self.suite = suite
        self.file = file
        self.caseCount = caseCount
        self.sha256 = sha256
        self.sharedRepos = sharedRepos
    }
}

/// A repository documentation Markdown file discovered under `docs/`.
public struct MarkdownDocsFile: Equatable, Sendable {
    public let relativePath: String
    public let content: String
    public let lineCount: Int

    public init(relativePath: String, content: String) {
        self.relativePath = relativePath
        self.content = content
        self.lineCount = content.isEmpty ? 0 : content.split(separator: "\n", omittingEmptySubsequences: false).count
    }
}

public enum MarkdownEvalCorpusError: Error, LocalizedError, Equatable, Sendable {
    case missingBundledResource(String)
    case unsupportedSchemaVersion(Int)
    case emptyCorpus(String)
    case docsDirectoryNotFound(String)
    case noMarkdownDocsFound(String)
    case provenanceDigestMismatch(expected: String, actual: String)
    case provenanceCaseCountMismatch(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .missingBundledResource(let name):
            return "Bundled resource '\(name)' not found in MarkdownEvalCore."
        case .unsupportedSchemaVersion(let version):
            return "Unsupported fixture schemaVersion: \(version)."
        case .emptyCorpus(let name):
            return "Evaluation corpus '\(name)' contains no cases."
        case .docsDirectoryNotFound(let path):
            return "Docs directory not found at '\(path)'."
        case .noMarkdownDocsFound(let path):
            return "No .md files found under '\(path)'."
        case .provenanceDigestMismatch(let expected, let actual):
            return "Mermaid XSS corpus SHA-256 mismatch: expected '\(expected)', got '\(actual)'."
        case .provenanceCaseCountMismatch(let expected, let actual):
            return "Mermaid XSS corpus caseCount mismatch: provenance expects \(expected), corpus has \(actual)."
        }
    }
}

/// Loads bundled CommonMark, GFM, and Mermaid corpora and discovers repository `docs/**/*.md` files.
public enum MarkdownEvalCorpus {
    public static let commonMarkSpecVersion = "0.31.2"
    public static let corpusVersion = "1.0.0"

    public static func loadBundledCommonMarkSpec() throws -> [CommonMarkSpecCase] {
        let url = try bundledResourceURL(name: "commonmark-0.31.2.spec", ext: "json")
        let data = try Data(contentsOf: url)
        let cases = try JSONDecoder().decode([CommonMarkSpecCase].self, from: data)
        guard !cases.isEmpty else {
            throw MarkdownEvalCorpusError.emptyCorpus("commonmark-0.31.2.spec.json")
        }
        return cases
    }

    public static func loadBundledGFMFixtures() throws -> MarkdownExtensionFixtureSet {
        try loadExtensionFixtureSet(resourceName: "gfm-extensions.v1")
    }

    public static func loadBundledMermaidFixtures() throws -> MarkdownExtensionFixtureSet {
        try loadExtensionFixtureSet(resourceName: "mermaid-fixtures.v1")
    }

    public static func loadBundledMermaidXSSFixtures() throws -> MermaidXSSFixtureSet {
        let fixtureURL = try bundledResourceURL(name: "mermaid-xss-fixtures.v1", ext: "json")
        let provenanceURL = try bundledResourceURL(name: "mermaid-xss-provenance.v1", ext: "json")
        let fixtureData = try Data(contentsOf: fixtureURL)
        let provenanceData = try Data(contentsOf: provenanceURL)
        return try verifyMermaidXSSProvenance(fixtureData: fixtureData, provenanceData: provenanceData)
    }

    public static func verifyMermaidXSSProvenance(
        fixtureData: Data,
        provenanceData: Data
    ) throws -> MermaidXSSFixtureSet {
        let provenance = try JSONDecoder().decode(MermaidXSSProvenance.self, from: provenanceData)
        let actualDigest = SHA256.hash(data: fixtureData)
            .map { String(format: "%02x", $0) }
            .joined()
        let expectedDigest = provenance.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard actualDigest == expectedDigest else {
            throw MarkdownEvalCorpusError.provenanceDigestMismatch(
                expected: expectedDigest,
                actual: actualDigest
            )
        }

        let fixtureSet = try JSONDecoder().decode(MermaidXSSFixtureSet.self, from: fixtureData)
        guard fixtureSet.schemaVersion == 1 else {
            throw MarkdownEvalCorpusError.unsupportedSchemaVersion(fixtureSet.schemaVersion)
        }
        guard !fixtureSet.cases.isEmpty else {
            throw MarkdownEvalCorpusError.emptyCorpus("mermaid-xss-fixtures.v1")
        }
        guard fixtureSet.cases.count == provenance.caseCount else {
            throw MarkdownEvalCorpusError.provenanceCaseCountMismatch(
                expected: provenance.caseCount,
                actual: fixtureSet.cases.count
            )
        }
        return fixtureSet
    }

    public static func discoverDocsFiles(in directory: URL) throws -> [MarkdownDocsFile] {
        let fileManager = FileManager.default
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
            throw MarkdownEvalCorpusError.docsDirectoryNotFound(directory.path)
        }

        let standardizedBase = directory.standardizedFileURL.path
        let prefix = standardizedBase.hasSuffix("/") ? standardizedBase : standardizedBase + "/"

        guard let enumerator = fileManager.enumerator(
            at: directory.standardizedFileURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw MarkdownEvalCorpusError.docsDirectoryNotFound(directory.path)
        }

        var files: [MarkdownDocsFile] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension.lowercased() == "md" else { continue }
            let standardizedPath = fileURL.standardizedFileURL.path
            let relative: String
            if standardizedPath.hasPrefix(prefix) {
                relative = String(standardizedPath.dropFirst(prefix.count))
            } else {
                relative = fileURL.lastPathComponent
            }
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            files.append(MarkdownDocsFile(relativePath: relative, content: content))
        }

        files.sort { $0.relativePath < $1.relativePath }
        guard !files.isEmpty else {
            throw MarkdownEvalCorpusError.noMarkdownDocsFound(directory.path)
        }
        return files
    }

    /// Discovers Markdown files across one or more corpus directories.
    ///
    /// When a single directory is supplied, relative paths are preserved as-is. When multiple
    /// directories are supplied, each file's relative path is prefixed with its corpus directory
    /// label so paths from different roots remain distinct and deterministic.
    public static func discoverDocsFiles(in directories: [URL]) throws -> [MarkdownDocsFile] {
        guard !directories.isEmpty else { return [] }
        if directories.count == 1 {
            return try discoverDocsFiles(in: directories[0])
        }

        var labelCounts: [String: Int] = [:]
        let baseLabels = directories.map { $0.standardizedFileURL.lastPathComponent }
        for label in baseLabels {
            labelCounts[label, default: 0] += 1
        }

        var combined: [MarkdownDocsFile] = []
        for (index, directory) in directories.enumerated() {
            let discovered = try discoverDocsFiles(in: directory)
            let baseLabel = baseLabels[index]
            let prefix = (labelCounts[baseLabel] ?? 0) > 1 ? "\(index)-\(baseLabel)" : baseLabel
            for file in discovered {
                combined.append(MarkdownDocsFile(
                    relativePath: "\(prefix)/\(file.relativePath)",
                    content: file.content
                ))
            }
        }

        combined.sort { $0.relativePath < $1.relativePath }
        return combined
    }

    private static func loadExtensionFixtureSet(resourceName: String) throws -> MarkdownExtensionFixtureSet {
        let url = try bundledResourceURL(name: resourceName, ext: "json")
        let data = try Data(contentsOf: url)
        let set = try JSONDecoder().decode(MarkdownExtensionFixtureSet.self, from: data)
        guard set.schemaVersion == 1 else {
            throw MarkdownEvalCorpusError.unsupportedSchemaVersion(set.schemaVersion)
        }
        guard !set.cases.isEmpty else {
            throw MarkdownEvalCorpusError.emptyCorpus(resourceName)
        }
        return set
    }

    private static func bundledResourceURL(name: String, ext: String) throws -> URL {
        if let url = Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Resources")
            ?? Bundle.module.url(forResource: name, withExtension: ext) {
            return url
        }
        throw MarkdownEvalCorpusError.missingBundledResource("\(name).\(ext)")
    }
}
