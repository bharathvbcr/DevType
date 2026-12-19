import CryptoKit
import Foundation

/// On-disk manifest for a per-group plain-text DevType library directory.
///
/// Layout:
/// - `<libraryDir>/manifest.json` — schema/layout version and deterministic group order.
/// - `<libraryDir>/secrets.json` — metadata-only `[SecretModel]` array (values stay in Keychain).
/// - `<libraryDir>/groups/<slug>-<idPrefix>.json` — one key-sorted, pretty-printed JSON file per `SnippetGroup`.
public struct LibraryDirectoryManifest: Codable, Equatable {
    public static let currentFormatVersion = 1

    public struct GroupFileEntry: Codable, Equatable {
        public let id: UUID
        public let fileName: String

        public init(id: UUID, fileName: String) {
            self.id = id
            self.fileName = fileName
        }
    }

    public var schemaVersion: Int
    public var formatVersion: Int
    public var groups: [GroupFileEntry]

    public init(
        schemaVersion: Int = SnippetDocument.currentSchemaVersion,
        formatVersion: Int = LibraryDirectoryManifest.currentFormatVersion,
        groups: [GroupFileEntry]
    ) {
        self.schemaVersion = schemaVersion
        self.formatVersion = formatVersion
        self.groups = groups
    }
}

/// Pure serialization, reading, differential writing, and verification helpers for
/// per-group plain-text library directories.
public enum LibraryDirectoryFormat {
    public static let manifestFileName = "manifest.json"
    public static let secretsFileName = "secrets.json"
    public static let groupsDirectoryName = "groups"

    public struct PerFileFailure: Equatable {
        public let relativePath: String
        public let reason: String

        public init(relativePath: String, reason: String) {
            self.relativePath = relativePath
            self.reason = reason
        }
    }

    struct ReadResult {
        var document: SnippetDocument?
        var fileDigests: [String: SnippetStore.FileDigest] = [:]
        var compositeDigest: SnippetStore.FileDigest = .absent
        var failures: [PerFileFailure] = []
        var hasPartialOrUnreadableFiles = false
        var directoryWasPresent = false
        var isBlank = false
    }

    struct WriteResult {
        let writtenRelativePaths: [String]
        let removedRelativePaths: [String]
        let fileDigests: [String: SnippetStore.FileDigest]
        let compositeDigest: SnippetStore.FileDigest
    }

    /// Returns true when `url` is an existing directory containing per-group layout markers
    /// (`manifest.json`, its iCloud placeholder `.manifest.json.icloud`, or a `groups/` folder).
    public static func hasPerGroupMarkers(at url: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        if fm.fileExists(atPath: manifestURL(in: url).path)
            || fm.fileExists(atPath: url.appendingPathComponent(".\(manifestFileName).icloud").path) {
            return true
        }
        var groupsIsDirectory: ObjCBool = false
        if fm.fileExists(atPath: groupsDirectoryURL(in: url).path, isDirectory: &groupsIsDirectory),
           groupsIsDirectory.boolValue {
            return true
        }
        return false
    }

    /// Returns true only when `url` is an existing directory laid out as a per-group library:
    /// it holds `manifest.json` (or its iCloud placeholder) or a `groups/` directory, or — for
    /// non-package directories — it is a freshly created empty folder chosen for directory storage.
    ///
    /// A path that does not exist is never a directory library: an evicted or missing configured
    /// location must surface as a missing library, not be seeded as an empty directory. An empty
    /// `.devtype` package defaults to monolithic `snippets.json` unless per-group markers exist.
    public static func isDirectoryLibrary(at url: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        if hasPerGroupMarkers(at: url) {
            return true
        }
        guard !LibraryPackage.isPackageURL(url) else { return false }
        let visibleEntries = (try? fm.contentsOfDirectory(atPath: url.path))?
            .filter { !$0.hasPrefix(".") } ?? []
        return visibleEntries.isEmpty
    }

    public static func manifestURL(in root: URL) -> URL {
        root.appendingPathComponent(manifestFileName)
    }

    public static func secretsURL(in root: URL) -> URL {
        root.appendingPathComponent(secretsFileName)
    }

    public static func groupsDirectoryURL(in root: URL) -> URL {
        root.appendingPathComponent(groupsDirectoryName, isDirectory: true)
    }

    /// Deterministic, Git-friendly, collision-free filename for a group:
    /// `<slug>-<first-8-hex-of-uuid>.json`.
    public static func fileName(for group: SnippetGroup) -> String {
        let slug = slugify(group.name)
        let idPrefix = group.id.uuidString
            .replacingOccurrences(of: "-", with: "")
            .prefix(8)
            .lowercased()
        return "\(slug)-\(idPrefix).json"
    }

    static func slugify(_ raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var result = ""
        var lastWasDash = false
        for scalar in lowered.unicodeScalars {
            if (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39) {
                result.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash, !result.isEmpty {
                result.append("-")
                lastWasDash = true
            }
        }
        let trimmed = result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if trimmed.isEmpty { return "group" }
        return String(trimmed.prefix(40))
    }

    static func deterministicEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    /// Computes a deterministic composite SHA-256 digest over all tracked relative paths and
    /// their per-file digests. Unreadable files force `.unreadable`; empty map yields `.absent`.
    static func compositeDigest(from fileDigests: [String: SnippetStore.FileDigest]) -> SnippetStore.FileDigest {
        guard !fileDigests.isEmpty else { return .absent }
        var combined = Data()
        for path in fileDigests.keys.sorted() {
            guard let digest = fileDigests[path] else { continue }
            switch digest {
            case .unreadable:
                return .unreadable
            case .absent:
                combined.append(Data("\(path):absent\n".utf8))
            case .sha(let hex):
                combined.append(Data("\(path):\(hex)\n".utf8))
            }
        }
        return .sha(SnippetStore.sha256(of: combined))
    }

    /// Computes per-file SHA-256 digests and composite digest for all non-conflict JSON files
    /// in a directory library without decoding them.
    static func scanDigests(at root: URL) -> (fileDigests: [String: SnippetStore.FileDigest], composite: SnippetStore.FileDigest) {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return ([:], .absent)
        }

        var digests: [String: SnippetStore.FileDigest] = [:]
        for name in [manifestFileName, secretsFileName] {
            let url = root.appendingPathComponent(name)
            if fm.fileExists(atPath: url.path) {
                digests[name] = SnippetStore.currentFileDigest(at: url)
            }
        }

        let groupsDir = groupsDirectoryURL(in: root)
        if let names = try? fm.contentsOfDirectory(atPath: groupsDir.path) {
            for name in names.sorted() {
                guard name.hasSuffix(".json"), !isProviderConflictCopyName(name) else { continue }
                let rel = "\(groupsDirectoryName)/\(name)"
                digests[rel] = SnippetStore.currentFileDigest(at: groupsDir.appendingPathComponent(name))
            }
        }

        return (digests, compositeDigest(from: digests))
    }

    /// Returns true if a filename looks like a cloud-provider conflict copy rather than a live group file.
    static func isProviderConflictCopyName(_ fileName: String) -> Bool {
        detectConflictSource(inFileName: fileName) != nil
    }

    static func detectConflictSource(inFileName fileName: String) -> SnippetStore.ConflictVersion.Source? {
        let lowered = fileName.lowercased()
        if lowered.contains("conflicted copy") {
            return .dropbox
        }
        if lowered.contains(".sync-conflict-") {
            return .syncthing
        }
        if lowered.contains("-copy") || lowered.contains(" - copy") {
            return .oneDrive
        }
        return nil
    }

    /// Reads and validates the entire directory library (`manifest.json`, `secrets.json`, and all
    /// group files in `groups/`), reporting per-file errors without stopping at the first failure.
    ///
    /// `includeUnlistedGroupFiles` keeps the active library's behaviour of reading group files a
    /// sync delivered before their manifest; an import passes `false` so only what the manifest
    /// lists is read. `readFileOverride` lets an importer read through its own bounded,
    /// budgeted reader instead of the store's.
    static func readDirectory(
        at root: URL,
        maximumBytes: Int = LibraryConflictRecovery.maximumCandidateBytes,
        coordinated: Bool = true,
        includeUnlistedGroupFiles: Bool = true,
        readFileOverride: ((URL) throws -> Data)? = nil
    ) -> ReadResult {
        // Pass `coordinated: false` only from inside a coordinated access to `root`.
        let readFile: (URL) throws -> Data = readFileOverride ?? { url in
            coordinated
                ? try SnippetStore.coordinatedRead(at: url, maximumBytes: maximumBytes)
                : try SnippetStore.uncoordinatedBoundedRead(at: url, maximumBytes: maximumBytes)
        }
        var out = ReadResult()
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return out
        }

        let manifestFile = manifestURL(in: root)
        let secretsFile = secretsURL(in: root)
        let groupsDir = groupsDirectoryURL(in: root)
        let hasManifest = fm.fileExists(atPath: manifestFile.path)
        let hasSecrets = fm.fileExists(atPath: secretsFile.path)
        let groupFileNames = (try? fm.contentsOfDirectory(atPath: groupsDir.path))?
            .filter { $0.hasSuffix(".json") && !isProviderConflictCopyName($0) }
            .sorted() ?? []

        if !hasManifest && !hasSecrets && groupFileNames.isEmpty {
            out.directoryWasPresent = false
            return out
        }
        out.directoryWasPresent = true

        let decoder = JSONDecoder()
        var schemaVersion = SnippetDocument.currentSchemaVersion
        var orderedEntries: [LibraryDirectoryManifest.GroupFileEntry] = []

        if hasManifest {
            do {
                let raw = try readFile(manifestFile)
                out.fileDigests[manifestFileName] = .sha(SnippetStore.sha256(of: raw))
                if SnippetStore.isBlankLibraryPayload(raw) {
                    out.failures.append(PerFileFailure(relativePath: manifestFileName, reason: "Manifest file is empty."))
                    out.hasPartialOrUnreadableFiles = true
                } else {
                    let manifest = try decoder.decode(LibraryDirectoryManifest.self, from: raw)
                    schemaVersion = manifest.schemaVersion
                    orderedEntries = manifest.groups
                }
            } catch {
                out.fileDigests[manifestFileName] = .unreadable
                out.failures.append(PerFileFailure(relativePath: manifestFileName, reason: error.localizedDescription))
                out.hasPartialOrUnreadableFiles = true
            }
        } else {
            out.failures.append(PerFileFailure(relativePath: manifestFileName, reason: "Missing manifest.json."))
            out.hasPartialOrUnreadableFiles = true
        }

        var decodedSecrets: [SecretModel] = []
        if hasSecrets {
            do {
                let raw = try readFile(secretsFile)
                out.fileDigests[secretsFileName] = .sha(SnippetStore.sha256(of: raw))
                if !SnippetStore.isBlankLibraryPayload(raw) {
                    decodedSecrets = try decoder.decode([SecretModel].self, from: raw)
                }
            } catch {
                out.fileDigests[secretsFileName] = .unreadable
                out.failures.append(PerFileFailure(relativePath: secretsFileName, reason: error.localizedDescription))
                out.hasPartialOrUnreadableFiles = true
            }
        }

        // Build ordered list of group files: manifest order first, plus any newly synced
        // group files present in `groups/` that are not yet listed in `manifest.json`.
        var seenFileNames = Set<String>()
        var filesToRead: [String] = []
        for entry in orderedEntries {
            if seenFileNames.insert(entry.fileName).inserted {
                filesToRead.append(entry.fileName)
            }
        }
        if includeUnlistedGroupFiles {
            for diskName in groupFileNames where seenFileNames.insert(diskName).inserted {
                filesToRead.append(diskName)
            }
        }

        var decodedGroups: [SnippetGroup] = []
        for name in filesToRead {
            let relPath = "\(groupsDirectoryName)/\(name)"
            let fileURL = groupsDir.appendingPathComponent(name)
            guard fm.fileExists(atPath: fileURL.path) else {
                out.fileDigests[relPath] = .absent
                out.failures.append(PerFileFailure(relativePath: relPath, reason: "Group file is missing (possible partial sync)."))
                out.hasPartialOrUnreadableFiles = true
                continue
            }
            do {
                let raw = try readFile(fileURL)
                out.fileDigests[relPath] = .sha(SnippetStore.sha256(of: raw))
                if SnippetStore.isBlankLibraryPayload(raw) {
                    out.failures.append(PerFileFailure(relativePath: relPath, reason: "Group file is empty."))
                    out.hasPartialOrUnreadableFiles = true
                    continue
                }
                let group = try decoder.decode(SnippetGroup.self, from: raw)
                guard group.id != SnippetDocument.secretGroupID else {
                    out.failures.append(PerFileFailure(relativePath: relPath, reason: "Group uses reserved secret collection ID."))
                    out.hasPartialOrUnreadableFiles = true
                    continue
                }
                decodedGroups.append(group)
            } catch {
                out.fileDigests[relPath] = .unreadable
                out.failures.append(PerFileFailure(relativePath: relPath, reason: error.localizedDescription))
                out.hasPartialOrUnreadableFiles = true
            }
        }

        out.compositeDigest = compositeDigest(from: out.fileDigests)

        guard out.failures.isEmpty else {
            return out
        }

        let document = SnippetDocument(
            schemaVersion: schemaVersion,
            groups: decodedGroups,
            secrets: decodedSecrets
        )
        guard document.hasUniqueSecretIDs else {
            out.failures.append(PerFileFailure(
                relativePath: secretsFileName,
                reason: "Secret identifiers must be unique and distinct from snippet identifiers."
            ))
            out.hasPartialOrUnreadableFiles = true
            return out
        }
        out.document = document
        return out
    }

    typealias EncodedFiles = (payloads: [String: Data], groupFileNames: Set<String>)

    /// Encodes a `SnippetDocument` into its deterministic per-group file payloads
    /// (`manifest.json`, `secrets.json`, and `groups/<slug>-<idPrefix>.json`) without
    /// touching the filesystem.
    ///
    /// Throws `SnippetStore.OversizedLibraryWrite` when any one file would be over the per-file
    /// bound `readDirectory` enforces, so no caller can write a directory library it cannot read.
    static func encodedFiles(for document: SnippetDocument) throws -> EncodedFiles {
        let normalized = SnippetDocument(
            schemaVersion: max(document.schemaVersion, SnippetDocument.currentSchemaVersion),
            groups: document.groups,
            secrets: document.secrets
        )
        let encoder = deterministicEncoder()

        var entries: [LibraryDirectoryManifest.GroupFileEntry] = []
        var desiredPayloads: [String: Data] = [:]
        var usedGroupFiles = Set<String>()

        for group in normalized.groups {
            var candidateName = fileName(for: group)
            if usedGroupFiles.contains(candidateName) {
                candidateName = "\(slugify(group.name))-\(group.id.uuidString.lowercased()).json"
            }
            usedGroupFiles.insert(candidateName)
            entries.append(LibraryDirectoryManifest.GroupFileEntry(id: group.id, fileName: candidateName))
            let groupData = try encoder.encode(group)
            desiredPayloads["\(groupsDirectoryName)/\(candidateName)"] = groupData
        }

        let manifest = LibraryDirectoryManifest(
            schemaVersion: normalized.schemaVersion,
            formatVersion: LibraryDirectoryManifest.currentFormatVersion,
            groups: entries
        )
        desiredPayloads[manifestFileName] = try encoder.encode(manifest)
        desiredPayloads[secretsFileName] = try encoder.encode(normalized.secrets)
        for relPath in desiredPayloads.keys.sorted() {
            if let data = desiredPayloads[relPath] {
                try SnippetStore.requireWithinReadBound(data)
            }
        }
        return (desiredPayloads, usedGroupFiles)
    }

    /// Writes a `SnippetDocument` into `root`, rewriting ONLY files whose SHA-256 digest
    /// changed relative to `previousDigests` (or that do not yet exist on disk) and removing
    /// group files for deleted groups. Every written file is written atomically.
    static func writeDirectory(
        at root: URL,
        document: SnippetDocument,
        previousDigests: [String: SnippetStore.FileDigest] = [:]
    ) throws -> WriteResult {
        try writeDirectory(at: root, encoded: encodedFiles(for: document), previousDigests: previousDigests)
    }

    /// Writes payloads already produced (and bounded) by `encodedFiles(for:)`.
    static func writeDirectory(
        at root: URL,
        encoded: EncodedFiles,
        previousDigests: [String: SnippetStore.FileDigest] = [:]
    ) throws -> WriteResult {
        let fm = FileManager.default
        let groupsDir = groupsDirectoryURL(in: root)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: groupsDir, withIntermediateDirectories: true)

        let desiredPayloads = encoded.payloads
        let usedGroupFiles = encoded.groupFileNames

        var newDigests: [String: SnippetStore.FileDigest] = [:]
        var written: [String] = []
        var removed: [String] = []

        // Write only modified or missing files atomically.
        for relPath in desiredPayloads.keys.sorted() {
            guard let data = desiredPayloads[relPath] else { continue }
            let newDigest = SnippetStore.FileDigest.sha(SnippetStore.sha256(of: data))
            newDigests[relPath] = newDigest
            let destination = root.appendingPathComponent(relPath)
            let onDiskMatches: Bool
            if previousDigests[relPath] == newDigest, fm.fileExists(atPath: destination.path) {
                onDiskMatches = true
            } else if fm.fileExists(atPath: destination.path),
                      SnippetStore.currentFileDigest(at: destination) == newDigest {
                onDiskMatches = true
            } else {
                onDiskMatches = false
            }
            guard !onDiskMatches else { continue }
            try data.write(to: destination, options: .atomic)
            written.append(relPath)
        }

        // Remove stale group files that are no longer part of the library (never touch conflict
        // copies). Only a file DevType itself last wrote or read, still byte-identical to that
        // version, is removed: a group file another Mac synced in since then is not in
        // `previousDigests` (or no longer matches it) and is kept, so the next read picks it up
        // instead of a concurrent add being deleted.
        if let existingGroupFiles = try? fm.contentsOfDirectory(atPath: groupsDir.path) {
            for name in existingGroupFiles.sorted() {
                guard name.hasSuffix(".json"), !isProviderConflictCopyName(name) else { continue }
                guard !usedGroupFiles.contains(name) else { continue }
                let relPath = "\(groupsDirectoryName)/\(name)"
                let staleURL = groupsDir.appendingPathComponent(name)
                guard let known = previousDigests[relPath], case .sha = known,
                      SnippetStore.currentFileDigest(at: staleURL) == known else {
                    continue
                }
                try fm.removeItem(at: staleURL)
                removed.append(relPath)
            }
        }

        return WriteResult(
            writtenRelativePaths: written,
            removedRelativePaths: removed,
            fileDigests: newDigests,
            compositeDigest: compositeDigest(from: newDigests)
        )
    }

    /// Reads back a directory library and confirms it decodes identically to `expected`.
    static func verifyDirectory(at root: URL, expected: SnippetDocument) -> Bool {
        verifyDirectory(at: root, expected: expected, coordinated: true)
    }

    static func verifyDirectory(at root: URL, expected: SnippetDocument, coordinated: Bool) -> Bool {
        let read = readDirectory(at: root, coordinated: coordinated)
        guard read.failures.isEmpty, let decoded = read.document else { return false }
        let normalizedExpected = SnippetDocument(
            schemaVersion: max(expected.schemaVersion, SnippetDocument.currentSchemaVersion),
            groups: expected.groups,
            secrets: expected.secrets
        )
        return decoded.groups == normalizedExpected.groups && decoded.secrets == normalizedExpected.secrets
    }
}
