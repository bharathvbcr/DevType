import CryptoKit
import Darwin
import Foundation

/// Kind of executable macro supported by DevType.
public enum ScriptMacroKind: String, Codable, Equatable, Hashable, Sendable {
    case shell
    case script
}

/// Extracted executable macro command from a snippet template.
public struct ScriptCommandDescriptor: Equatable, Hashable, Sendable {
    public enum Syntax: String, Equatable, Hashable, Sendable {
        case textExpander
        case mustache
    }

    public let kind: ScriptMacroKind
    public let command: String
    public let syntax: Syntax

    public init(kind: ScriptMacroKind, command: String, syntax: Syntax) {
        self.kind = kind
        self.command = command
        self.syntax = syntax
    }
}

/// Trust state for a snippet's executable commands.
public enum ScriptApprovalStatus: Equatable, Sendable {
    case none
    case blockedSecret
    case unapproved(commands: [ScriptCommandDescriptor])
    case approved(hash: String, commands: [ScriptCommandDescriptor])

    public var hasExecutableCommands: Bool {
        switch self {
        case .none: return false
        case .blockedSecret, .unapproved, .approved: return true
        }
    }

    public var isApproved: Bool {
        if case .approved = self { return true }
        return false
    }
}

public enum ScriptApprovalError: Error, Equatable, Sendable {
    case noExecutableCommands
    case blockedInSecretSnippet
    case biometricCancelled
    case biometricFailed(String)
    case persistenceFailed(String)
}

/// Extracts all `%shell:...%`, `%script:...%`, `{{shell:...}}`, and `{{script:...}}`
/// commands from template source without executing them.
public enum ScriptMacroExtractor {
    public static func extract(from content: String) -> [ScriptCommandDescriptor] {
        var commands: [ScriptCommandDescriptor] = []

        // 1. TextExpander syntax via MacroParser (respects %% escapes and scan bounds).
        let tokens = MacroParser.parse(content)
        for token in tokens {
            switch token {
            case .shell(let command):
                commands.append(ScriptCommandDescriptor(kind: .shell, command: command, syntax: .textExpander))
            case .script(let command):
                commands.append(ScriptCommandDescriptor(kind: .script, command: command, syntax: .textExpander))
            default:
                break
            }
        }

        // 2. Mustache syntax via MacroDocument tag compilation (handles nested tags cleanly).
        var document = MacroDocument(content)
        document.compileMustacheTags()
        if document.failure == nil {
            let sortedOps = document.operations.sorted { lhs, rhs in
                if lhs.range.location != rhs.range.location {
                    return lhs.range.location < rhs.range.location
                }
                return lhs.range.length < rhs.range.length
            }
            let ns = document.text as NSString
            for op in sortedOps {
                guard case .tag = op.kind, op.range.length >= 4 else { continue }
                let bodyRange = NSRange(location: op.range.location + 2, length: op.range.length - 4)
                let body = ns.substring(with: bodyRange)
                guard let colon = body.firstIndex(of: ":") else { continue }
                let name = String(body[..<colon])
                let spec = String(body[body.index(after: colon)...])
                switch name {
                case "shell":
                    commands.append(ScriptCommandDescriptor(kind: .shell, command: spec, syntax: .mustache))
                case "script":
                    commands.append(ScriptCommandDescriptor(kind: .script, command: spec, syntax: .mustache))
                default:
                    break
                }
            }
        }

        return commands
    }

    /// What expanding a snippet may execute. Approval hashes the commands in the snippet's own
    /// text (the editor and `ScriptTrustLedger.status` both read `replacementText`), so the
    /// engine checks the same commands. A command that only appears once nested snippets are
    /// inlined was never shown to the user for this snippet and is refused rather than run or
    /// silently folded into a hash that can never match an approval.
    public enum ExecutionPlan: Equatable, Sendable {
        case none
        case run([ScriptCommandDescriptor])
        case refusedNestedExecutable
    }

    public static func executionPlan(ownContent: String, nestedResolved: String) -> ExecutionPlan {
        let own = extract(from: ownContent)
        let afterNesting = extract(from: nestedResolved)
        let approvable = Set(own)
        guard afterNesting.allSatisfy({ approvable.contains($0) }) else {
            return .refusedNestedExecutable
        }
        return own.isEmpty ? .none : .run(own)
    }

    public static func containsExecutableMacros(_ content: String) -> Bool {
        !extract(from: content).isEmpty
    }

    /// Deterministic SHA-256 hex digest over all executable commands in `content`.
    /// Editing any single character of any command changes this digest.
    public static func contentHash(for content: String) -> String? {
        let commands = extract(from: content)
        guard !commands.isEmpty else { return nil }
        return contentHash(for: commands)
    }

    public static func contentHash(for commands: [ScriptCommandDescriptor]) -> String? {
        guard !commands.isEmpty else { return nil }
        var hasher = SHA256()
        for descriptor in commands {
            let kindData = Data(descriptor.kind.rawValue.utf8)
            let cmdData = Data(descriptor.command.utf8)
            let header = "\(kindData.count):\(cmdData.count)\n"
            hasher.update(data: Data(header.utf8))
            hasher.update(data: kindData)
            hasher.update(data: Data([0]))
            hasher.update(data: cmdData)
            hasher.update(data: Data([0]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Device-local, owner-only (`0600`) SHA-256 trust ledger stored outside the synced library file.
///
/// Approvals are keyed by snippet UUID and bound to the exact SHA-256 content hash of the
/// snippet's executable commands. Any local or synced edit to a command invalidates approval.
public final class ScriptTrustLedger: @unchecked Sendable {
    public static let shared = ScriptTrustLedger()

    public static let defaultFileName = "script-trust-ledger.json"

    public struct Record: Codable, Equatable, Sendable {
        public let hash: String
        public let approvedAt: Date

        public init(hash: String, approvedAt: Date = Date()) {
            self.hash = hash
            self.approvedAt = approvedAt
        }
    }

    private struct DiskPayload: Codable {
        let schemaVersion: Int
        let records: [String: Record]
    }

    public let fileURL: URL
    private let lock = NSLock()
    private var records: [UUID: Record] = [:]

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? SupportDirectory.file(Self.defaultFileName)
        self.records = Self.loadRecords(from: self.fileURL)
    }

    public func isApproved(snippetID: UUID, content: String) -> Bool {
        guard let hash = ScriptMacroExtractor.contentHash(for: content) else { return false }
        return isApproved(snippetID: snippetID, contentHash: hash)
    }

    public func isApproved(snippetID: UUID, contentHash: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return records[snippetID]?.hash == contentHash
    }

    public func approvedHash(for snippetID: UUID) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return records[snippetID]?.hash
    }

    public func status(for snippet: SnippetModel) -> ScriptApprovalStatus {
        let commands = ScriptMacroExtractor.extract(from: snippet.replacementText)
        guard !commands.isEmpty else { return .none }
        if snippet.isSecret { return .blockedSecret }
        guard let hash = ScriptMacroExtractor.contentHash(for: commands) else { return .none }
        if isApproved(snippetID: snippet.id, contentHash: hash) {
            return .approved(hash: hash, commands: commands)
        }
        return .unapproved(commands: commands)
    }

    public func status(snippetID: UUID?, content: String, isSecret: Bool = false) -> ScriptApprovalStatus {
        let commands = ScriptMacroExtractor.extract(from: content)
        guard !commands.isEmpty else { return .none }
        if isSecret { return .blockedSecret }
        guard let hash = ScriptMacroExtractor.contentHash(for: commands) else { return .none }
        if let snippetID, isApproved(snippetID: snippetID, contentHash: hash) {
            return .approved(hash: hash, commands: commands)
        }
        return .unapproved(commands: commands)
    }

    @discardableResult
    public func approve(snippetID: UUID, content: String, now: Date = Date()) throws -> String {
        guard let hash = ScriptMacroExtractor.contentHash(for: content) else {
            throw ScriptApprovalError.noExecutableCommands
        }
        try approve(snippetID: snippetID, contentHash: hash, now: now)
        return hash
    }

    public func approve(snippetID: UUID, contentHash: String, now: Date = Date()) throws {
        lock.lock()
        let previous = records[snippetID]
        records[snippetID] = Record(hash: contentHash, approvedAt: now)
        let snapshot = records
        lock.unlock()

        do {
            try Self.persist(records: snapshot, to: fileURL)
        } catch {
            lock.lock()
            if let previous {
                records[snippetID] = previous
            } else {
                records.removeValue(forKey: snippetID)
            }
            lock.unlock()
            throw ScriptApprovalError.persistenceFailed(error.localizedDescription)
        }
    }

    /// Removes the snippet's approval, on disk first. Fails closed: when the ledger cannot be
    /// written, the in-memory record is restored and the error thrown, because an approval that
    /// looks revoked in the editor but survives on disk would come back on the next launch.
    public func revoke(snippetID: UUID) throws {
        lock.lock()
        guard let previous = records.removeValue(forKey: snippetID) else {
            lock.unlock()
            return
        }
        let snapshot = records
        lock.unlock()

        do {
            try Self.persist(records: snapshot, to: fileURL)
        } catch {
            lock.lock()
            if records[snippetID] == nil {
                records[snippetID] = previous
            }
            lock.unlock()
            throw ScriptApprovalError.persistenceFailed(error.localizedDescription)
        }
    }

    public func reload() {
        let loaded = Self.loadRecords(from: fileURL)
        lock.lock()
        records = loaded
        lock.unlock()
    }

    /// Approves a command hash, optionally gating the approval with `BiometricGate`
    /// (Touch ID or the login password) when enabled in `ScriptMacroPreferences`.
    public func approveWithGate(
        snippetID: UUID?,
        content: String,
        snippetTitle: String,
        isSecret: Bool = false,
        gate: BiometricGate = .shared,
        defaults: UserDefaults = .standard,
        completion: @escaping (Result<String, ScriptApprovalError>) -> Void
    ) {
        guard !isSecret else {
            Self.dispatchToMain { completion(.failure(.blockedInSecretSnippet)) }
            return
        }
        guard let hash = ScriptMacroExtractor.contentHash(for: content) else {
            Self.dispatchToMain { completion(.failure(.noExecutableCommands)) }
            return
        }

        let commitApproval: () -> Void = { [weak self] in
            guard let self else {
                Self.dispatchToMain { completion(.failure(.biometricCancelled)) }
                return
            }
            if let snippetID {
                do {
                    try self.approve(snippetID: snippetID, contentHash: hash)
                    Self.dispatchToMain { completion(.success(hash)) }
                } catch let err as ScriptApprovalError {
                    Self.dispatchToMain { completion(.failure(err)) }
                } catch {
                    Self.dispatchToMain { completion(.failure(.persistenceFailed(error.localizedDescription))) }
                }
            } else {
                // Brand-new unsaved snippet: return the authorized hash so the editor can
                // bind it to `snippet.id` when the snippet is saved.
                Self.dispatchToMain { completion(.success(hash)) }
            }
        }

        let availability = gate.availability()
        if ScriptMacroPreferences.requireBiometry(defaults: defaults, availability: availability),
           availability.canGate {
            let reason = LocalizationManager.shared.s("script.auth.reason", snippetTitle)
            gate.authorize(reason: reason) { outcome in
                switch outcome {
                case .authorized:
                    commitApproval()
                case .cancelled:
                    Self.dispatchToMain { completion(.failure(.biometricCancelled)) }
                case .failed(let message):
                    Self.dispatchToMain { completion(.failure(.biometricFailed(message))) }
                }
            }
        } else {
            commitApproval()
        }
    }

    // MARK: - Persistence (`0600` owner-only)

    private static func loadRecords(from url: URL) -> [UUID: Record] {
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(DiskPayload.self, from: data) else {
            return [:]
        }
        var mapped: [UUID: Record] = [:]
        for (rawID, record) in payload.records {
            if let uuid = UUID(uuidString: rawID) {
                mapped[uuid] = record
            }
        }
        return mapped
    }

    private static func persist(records: [UUID: Record], to url: URL) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
            )
        }

        var keyed: [String: Record] = [:]
        for (id, record) in records {
            keyed[id.uuidString] = record
        }
        let payload = DiskPayload(schemaVersion: 1, records: keyed)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)

        // Write to a sibling temporary file with `0600` permissions BEFORE renaming so the
        // ledger is never world-readable at any point on disk.
        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
        let created = fm.createFile(
            atPath: tempURL.path,
            contents: data,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o600))]
        )
        guard created else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        _ = chmod(tempURL.path, S_IRUSR | S_IWUSR)

        if rename(tempURL.path, url.path) != 0 {
            let err = errno
            try? fm.removeItem(at: tempURL)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        _ = chmod(url.path, S_IRUSR | S_IWUSR)
    }

    private static func dispatchToMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
