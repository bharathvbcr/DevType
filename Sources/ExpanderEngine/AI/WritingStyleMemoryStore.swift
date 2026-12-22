import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CryptoKit
import Darwin
import Foundation
import Security

/// Dedicated Keychain key backing for `WritingStyleMemoryStore`.
///
/// Intentionally separate from `ConsolidatedSecretBackingStore` (`com.devtype.masterkey` /
/// `secrets.enc`) so style reads and writes never touch user secrets or trigger Touch ID.
public protocol WritingStyleKeyStore: Sendable {
    func loadKey() -> SymmetricKey?
    func saveKey(_ key: SymmetricKey) -> Bool
    func deleteKey()
}

/// Keychain-backed 256-bit symmetric key store for `writing-style.enc`.
public final class KeychainWritingStyleKeyStore: WritingStyleKeyStore, @unchecked Sendable {
    public static let defaultServiceName = "com.devtype.writing-style.v1"
    public static let defaultAccountName = "com.devtype.writing-style.key"

    private let serviceName: String
    private let accountName: String

    public init(
        serviceName: String = KeychainWritingStyleKeyStore.defaultServiceName,
        accountName: String = KeychainWritingStyleKeyStore.defaultAccountName
    ) {
        self.serviceName = serviceName
        self.accountName = accountName
    }

    public func loadKey() -> SymmetricKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: accountName,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              data.count == 32 else {
            return nil
        }
        return SymmetricKey(data: data)
    }

    public func saveKey(_ key: SymmetricKey) -> Bool {
        let keyData = key.withUnsafeBytes { Data($0) }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: accountName
        ]
        let existingStatus = SecItemCopyMatching(baseQuery as CFDictionary, nil)
        if existingStatus == errSecSuccess {
            let update: [String: Any] = [kSecValueData as String: keyData]
            return SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary) == errSecSuccess
        }
        if existingStatus == errSecItemNotFound {
            var addQuery = baseQuery
            addQuery[kSecValueData as String] = keyData
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    public func deleteKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: accountName
        ]
        _ = SecItemDelete(query as CFDictionary)
    }
}

/// Deterministic in-memory key store for headless unit tests without touching the host Keychain.
public final class InMemoryWritingStyleKeyStore: WritingStyleKeyStore, @unchecked Sendable {
    private let lock = UnfairLock()
    private var storedKey: SymmetricKey?

    public init(initialKey: SymmetricKey? = nil) {
        self.storedKey = initialKey
    }

    public func loadKey() -> SymmetricKey? {
        lock.withLock { storedKey }
    }

    public func saveKey(_ key: SymmetricKey) -> Bool {
        lock.withLock {
            storedKey = key
            return true
        }
    }

    public func deleteKey() {
        lock.withLock { storedKey = nil }
    }
}

/// Compact, token-budgeted style context injected exclusively into verified local AI backends.
public struct WritingStylePromptContext: Sendable, Equatable {
    public let summary: String
    public let estimatedTokens: Int

    public init(summary: String, estimatedTokens: Int) {
        self.summary = summary
        self.estimatedTokens = estimatedTokens
    }
}

/// Source provenance for a learned writing-style entry.
public enum WritingStyleSource: String, Codable, Equatable, Sendable {
    case voiceDictionary
    case acceptedTransform
    case repeatedPhrase
    case manual
}

/// Category of an inspectable entry in `WritingStyleMemoryStore`.
public enum WritingStyleEntryKind: String, Codable, Equatable, Sendable {
    case vocabulary
    case phrase
    case appTone
}

/// Unified inspectable entry surfaced in Preferences -> AI -> Writing Memory.
public struct WritingStyleInspectorEntry: Equatable, Identifiable, Sendable {
    public let id: String
    public let kind: WritingStyleEntryKind
    public let title: String
    public let detail: String
    public let source: WritingStyleSource
    public let bundleID: String?
    public let updatedAt: TimeInterval

    public init(
        id: String,
        kind: WritingStyleEntryKind,
        title: String,
        detail: String,
        source: WritingStyleSource,
        bundleID: String? = nil,
        updatedAt: TimeInterval = 0
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.source = source
        self.bundleID = bundleID
        self.updatedAt = updatedAt
    }
}

/// Device-local, AES-GCM encrypted writing-style profile store persisted as `writing-style.enc`
/// under Application Support.
///
/// Privacy invariants:
/// - Never stored in or synced via `.devtype` library packages.
/// - Encrypted with its own 256-bit Keychain symmetric key (never shares `secrets.enc` or Touch ID).
/// - Fail-closed capture gates refuse Secure Event Input, `NSSecureTextField`/`AXSecureTextField`,
///   muted/paused apps, `SecretModel`, `SnippetModel(isSecret: true)`, and ineligible tokens.
/// - Bounded storage via LRU eviction and bounded prompt context via `defaultPromptTokenBudget`.
public final class WritingStyleMemoryStore: @unchecked Sendable {
    public static let shared = WritingStyleMemoryStore()

    public static let archiveFileName = "writing-style.enc"
    public static let archiveSchemaVersion = 1
    public static let maximumArchiveBytes = 2 * 1_024 * 1_024
    public static let maximumVocabularyEntries = 200
    public static let maximumPhraseEntries = 150
    public static let maximumToneOverrideEntries = 64
    public static let defaultPromptTokenBudget = 96
    public static let maximumPromptCharacters = 384

    public struct VocabularyRecord: Codable, Equatable, Sendable {
        public let id: String
        public var spoken: String?
        public var term: String
        public var source: WritingStyleSource
        public var usageCount: Int
        public var updatedAt: TimeInterval

        public init(
            id: String,
            spoken: String? = nil,
            term: String,
            source: WritingStyleSource,
            usageCount: Int = 1,
            updatedAt: TimeInterval
        ) {
            self.id = id
            self.spoken = spoken
            self.term = term
            self.source = source
            self.usageCount = usageCount
            self.updatedAt = updatedAt
        }
    }

    public struct PhraseRecord: Codable, Equatable, Sendable {
        public let id: String
        public var text: String
        public var bundleID: String?
        public var source: WritingStyleSource
        public var occurrences: Int
        public var updatedAt: TimeInterval

        public init(
            id: String,
            text: String,
            bundleID: String? = nil,
            source: WritingStyleSource,
            occurrences: Int = 1,
            updatedAt: TimeInterval
        ) {
            self.id = id
            self.text = text
            self.bundleID = bundleID
            self.source = source
            self.occurrences = occurrences
            self.updatedAt = updatedAt
        }
    }

    private struct ArchiveEnvelope: Codable {
        let version: Int
        let sealedPayload: String
    }

    private struct ProfileDocument: Codable, Equatable {
        var version: Int
        var isPaused: Bool
        var salt: Data
        var vocabulary: [VocabularyRecord]
        var phrases: [PhraseRecord]
        var appToneOverrides: [String: String]
        var dismissedVoiceSpokenKeys: [String]

        init(
            version: Int = WritingStyleMemoryStore.archiveSchemaVersion,
            isPaused: Bool = false,
            salt: Data = WritingStyleMemoryStore.makeSalt(),
            vocabulary: [VocabularyRecord] = [],
            phrases: [PhraseRecord] = [],
            appToneOverrides: [String: String] = [:],
            dismissedVoiceSpokenKeys: [String] = []
        ) {
            self.version = version
            self.isPaused = isPaused
            self.salt = salt
            self.vocabulary = vocabulary
            self.phrases = phrases
            self.appToneOverrides = appToneOverrides
            self.dismissedVoiceSpokenKeys = dismissedVoiceSpokenKeys
        }
    }

    private let lock = UnfairLock()
    private let fileURL: URL
    private let keyStore: any WritingStyleKeyStore
    private let appRuleStore: AppRuleStore
    private let voiceDictionaryProvider: @Sendable () -> [String: String]
    private let isSecureEventInputEnabled: @Sendable () -> Bool
    private let isSecureFieldFocused: @Sendable () -> Bool
    private let nowProvider: @Sendable () -> TimeInterval
    private var cachedKey: SymmetricKey?
    private var document: ProfileDocument
    private var listeners: [UUID: @Sendable () -> Void] = [:]

    /// The login keychain, except under XCTest (see `SupportDirectory.isTestHost`).
    public static func defaultKeyStore() -> any WritingStyleKeyStore {
        defaultKeyStore(isTestHost: SupportDirectory.isTestHost)
    }

    static func defaultKeyStore(isTestHost: Bool) -> any WritingStyleKeyStore {
        isTestHost ? InMemoryWritingStyleKeyStore() : KeychainWritingStyleKeyStore()
    }

    public init(
        fileURL: URL? = nil,
        keyStore: any WritingStyleKeyStore = WritingStyleMemoryStore.defaultKeyStore(),
        appRuleStore: AppRuleStore = .shared,
        voiceDictionaryProvider: @escaping @Sendable () -> [String: String] = {
            VoicePreferences.customDictionary
        },
        isSecureEventInputEnabled: @escaping @Sendable () -> Bool = {
            IsSecureEventInputEnabled()
        },
        isSecureFieldFocused: @escaping @Sendable () -> Bool = {
            WritingStyleMemoryStore.defaultIsSecureFieldFocused()
        },
        nowProvider: @escaping @Sendable () -> TimeInterval = {
            Date().timeIntervalSince1970
        }
    ) {
        self.fileURL = fileURL
            ?? SupportDirectory.devType.appendingPathComponent(Self.archiveFileName, isDirectory: false)
        self.keyStore = keyStore
        self.appRuleStore = appRuleStore
        self.voiceDictionaryProvider = voiceDictionaryProvider
        self.isSecureEventInputEnabled = isSecureEventInputEnabled
        self.isSecureFieldFocused = isSecureFieldFocused
        self.nowProvider = nowProvider
        self.document = ProfileDocument()

        if let loaded = loadEncryptedDocument() {
            self.document = loaded
        }
    }

    /// Location of the encrypted `writing-style.enc` archive on disk.
    public var archiveURL: URL { fileURL }

    /// Whether global style learning is currently paused.
    public var isPaused: Bool {
        lock.withLock { document.isPaused }
    }

    /// Non-reversible SHA-256 hex fingerprint of the local salt (rotates on `reset()`).
    public var saltFingerprint: String {
        let salt = lock.withLock { document.salt }
        return SHA256.hash(data: salt).map { String(format: "%02x", $0) }.joined()
    }

    /// Pauses or resumes global writing-style learning and persists the state.
    public func setPaused(_ paused: Bool) {
        let changed: Bool = lock.withLock {
            guard document.isPaused != paused else { return false }
            document.isPaused = paused
            saveEncryptedDocumentLocked()
            return true
        }
        if changed {
            notifyListeners()
        }
    }

    /// Registers an observer invoked whenever stored entries or pause state change.
    @discardableResult
    public func addListener(_ listener: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        lock.withLock {
            listeners[token] = listener
        }
        return token
    }

    public func removeListener(_ token: UUID) {
        lock.withLock {
            listeners.removeValue(forKey: token)
        }
    }

    // MARK: - Fail-Closed Capture Gates

    /// Unconditionally refuses `SecretModel` records.
    @discardableResult
    public func record(secret: SecretModel, bundleID: String? = nil) -> Bool {
        _ = secret
        _ = bundleID
        return false
    }

    /// Refuses `SnippetModel` when `isSecret == true`, otherwise records eligible phrase text.
    @discardableResult
    public func record(snippet: SnippetModel, bundleID: String? = nil) -> Bool {
        guard !snippet.isSecret, !snippet.isImageSnippet else { return false }
        return recordRepeatedPhrase(snippet.replacementText, bundleID: bundleID)
    }

    /// Returns `true` only when all fail-closed privacy gates allow capture for `bundleID`.
    public func canCapture(bundleID: String? = nil) -> Bool {
        if isPaused { return false }
        if isSecureEventInputEnabled() { return false }
        if isSecureFieldFocused() { return false }
        if let bundleID, !bundleID.isEmpty {
            let policy = appRuleStore.styleLearningPolicy(for: bundleID)
            if policy == .mute || policy == .pause {
                return false
            }
        }
        return true
    }

    /// Mirrors edits from `VoicePreferences.customDictionary` into the encrypted local
    /// vocabulary index without altering Voice dictionary reads.
    @discardableResult
    public func syncVoiceDictionary(_ dictionary: [String: String]) -> Bool {
        guard canCapture(bundleID: nil) else { return false }
        let now = nowProvider()
        let changed: Bool = lock.withLock {
            var didMutate = false
            let dismissed = Set(document.dismissedVoiceSpokenKeys.map { $0.lowercased() })
            var activeSpoken = Set<String>()

            for (rawSpoken, rawTerm) in dictionary {
                let spoken = rawSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
                let term = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !spoken.isEmpty, Self.isEligibleVocabularyTerm(term) else { continue }
                let lowerSpoken = spoken.lowercased()
                activeSpoken.insert(lowerSpoken)
                guard !dismissed.contains(lowerSpoken) else { continue }

                let recordID = Self.vocabularyID(term: term)
                if let index = document.vocabulary.firstIndex(where: { $0.id == recordID }) {
                    if document.vocabulary[index].spoken != spoken || document.vocabulary[index].term != term {
                        document.vocabulary[index].spoken = spoken
                        document.vocabulary[index].term = term
                        document.vocabulary[index].updatedAt = now
                        didMutate = true
                    }
                } else {
                    document.vocabulary.append(
                        VocabularyRecord(
                            id: recordID,
                            spoken: spoken,
                            term: term,
                            source: .voiceDictionary,
                            usageCount: 1,
                            updatedAt: now
                        )
                    )
                    didMutate = true
                }
            }

            let beforeCount = document.vocabulary.count
            document.vocabulary.removeAll { record in
                guard record.source == .voiceDictionary,
                      let spoken = record.spoken?.lowercased() else {
                    return false
                }
                return !activeSpoken.contains(spoken)
            }
            if document.vocabulary.count != beforeCount {
                didMutate = true
            }

            if didMutate {
                evictVocabularyLocked()
                saveEncryptedDocumentLocked()
            }
            return didMutate
        }
        if changed {
            notifyListeners()
        }
        return changed
    }

    /// Records a manual or bridged domain vocabulary term behind fail-closed capture gates.
    @discardableResult
    public func recordVocabularyTerm(
        _ term: String,
        spoken: String? = nil,
        source: WritingStyleSource = .manual,
        bundleID: String? = nil
    ) -> Bool {
        guard canCapture(bundleID: bundleID) else { return false }
        let cleanTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isEligibleVocabularyTerm(cleanTerm) else { return false }
        let cleanSpoken = spoken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSpoken = (cleanSpoken?.isEmpty ?? true) ? nil : cleanSpoken
        let now = nowProvider()
        let id = Self.vocabularyID(term: cleanTerm)

        lock.withLock {
            if let resolvedSpoken {
                document.dismissedVoiceSpokenKeys.removeAll {
                    $0.caseInsensitiveCompare(resolvedSpoken) == .orderedSame
                }
            }
            if let index = document.vocabulary.firstIndex(where: { $0.id == id }) {
                document.vocabulary[index].term = cleanTerm
                if let resolvedSpoken {
                    document.vocabulary[index].spoken = resolvedSpoken
                }
                document.vocabulary[index].usageCount += 1
                document.vocabulary[index].updatedAt = now
            } else {
                document.vocabulary.append(
                    VocabularyRecord(
                        id: id,
                        spoken: resolvedSpoken,
                        term: cleanTerm,
                        source: source,
                        usageCount: 1,
                        updatedAt: now
                    )
                )
            }
            evictVocabularyLocked()
            saveEncryptedDocumentLocked()
        }
        notifyListeners()
        return true
    }

    /// Promotes a non-sensitive repeated phrase from `TypedRepetitionDetector`.
    @discardableResult
    public func recordRepeatedPhrase(
        _ phrase: String,
        bundleID: String? = nil,
        occurrences: Int = TypedRepetitionDetector.repeatThreshold
    ) -> Bool {
        guard canCapture(bundleID: bundleID) else { return false }
        guard TypedRepetitionDetector.isEligible(phrase) else { return false }
        let cleanPhrase = phrase
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard TypedRepetitionDetector.isEligible(cleanPhrase) else { return false }

        let canonicalBundle = bundleID.flatMap(AppRuleStore.normalizeBundleID)
        let now = nowProvider()
        let id = Self.phraseID(phrase: cleanPhrase)

        lock.withLock {
            if let index = document.phrases.firstIndex(where: { $0.id == id }) {
                document.phrases[index].occurrences += max(1, occurrences)
                document.phrases[index].updatedAt = now
                if let canonicalBundle {
                    document.phrases[index].bundleID = canonicalBundle
                }
            } else {
                document.phrases.append(
                    PhraseRecord(
                        id: id,
                        text: cleanPhrase,
                        bundleID: canonicalBundle,
                        source: .repeatedPhrase,
                        occurrences: max(1, occurrences),
                        updatedAt: now
                    )
                )
            }
            evictPhrasesLocked()
            saveEncryptedDocumentLocked()
        }
        notifyListeners()
        return true
    }

    /// Captures eligible phrasing patterns from an accepted local AI transform output.
    @discardableResult
    public func recordAcceptedTransform(
        output: String,
        bundleID: String? = nil,
        isSecret: Bool = false
    ) -> Bool {
        guard !isSecret, canCapture(bundleID: bundleID) else { return false }
        let candidateLines = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard let firstEligible = candidateLines.first(where: { TypedRepetitionDetector.isEligible($0) }) else {
            return false
        }
        let cleanPhrase = firstEligible
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard TypedRepetitionDetector.isEligible(cleanPhrase) else { return false }

        let canonicalBundle = bundleID.flatMap(AppRuleStore.normalizeBundleID)
        let now = nowProvider()
        let id = Self.phraseID(phrase: cleanPhrase)

        lock.withLock {
            if let index = document.phrases.firstIndex(where: { $0.id == id }) {
                document.phrases[index].occurrences += 1
                document.phrases[index].updatedAt = now
                if let canonicalBundle {
                    document.phrases[index].bundleID = canonicalBundle
                }
            } else {
                document.phrases.append(
                    PhraseRecord(
                        id: id,
                        text: cleanPhrase,
                        bundleID: canonicalBundle,
                        source: .acceptedTransform,
                        occurrences: 1,
                        updatedAt: now
                    )
                )
            }
            evictPhrasesLocked()
            saveEncryptedDocumentLocked()
        }
        notifyListeners()
        return true
    }

    /// Stores a local per-app tone override (also reflected in prompt context when app is not muted).
    @discardableResult
    public func setAppToneOverride(_ toneHint: String?, for bundleID: String) -> Bool {
        guard let canonical = AppRuleStore.normalizeBundleID(bundleID) else { return false }
        let trimmed = toneHint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved: String? = (trimmed?.isEmpty ?? true)
            ? nil
            : String((trimmed ?? "").prefix(AppRule.maximumStyleToneHintLength))

        lock.withLock {
            if let resolved {
                document.appToneOverrides[canonical] = resolved
                if document.appToneOverrides.count > Self.maximumToneOverrideEntries {
                    let excess = document.appToneOverrides.count - Self.maximumToneOverrideEntries
                    for key in document.appToneOverrides.keys.sorted().prefix(excess) {
                        document.appToneOverrides.removeValue(forKey: key)
                    }
                }
            } else {
                document.appToneOverrides.removeValue(forKey: canonical)
            }
            saveEncryptedDocumentLocked()
        }
        notifyListeners()
        return true
    }

    // MARK: - Queries, Inspection & Prompt Context

    /// Returns the merged shared vocabulary index (encrypted profile entries plus bridged
    /// `VoicePreferences.customDictionary` entries), sorted by recency and usage.
    public func resolvedVocabulary() -> [VocabularyRecord] {
        let voiceDict = voiceDictionaryProvider()
        return lock.withLock {
            mergedVocabularyLocked(voiceDictionary: voiceDict)
        }
    }

    /// Returns all stored phrasing patterns, sorted most-recent first.
    public func storedPhrases() -> [PhraseRecord] {
        lock.withLock {
            document.phrases.sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt {
                    return lhs.updatedAt > rhs.updatedAt
                }
                return lhs.occurrences > rhs.occurrences
            }
        }
    }

    /// Returns all inspectable entries (vocabulary, phrasing patterns, and per-app tone hints)
    /// for the Preferences -> AI -> Writing Memory inspector.
    public func inspectEntries() -> [WritingStyleInspectorEntry] {
        let voiceDict = voiceDictionaryProvider()
        let appRuleTones = appRuleStore.allStylePreferences()
        return lock.withLock {
            var entries: [WritingStyleInspectorEntry] = []

            let vocab = mergedVocabularyLocked(voiceDictionary: voiceDict)
            for item in vocab {
                let detail: String
                if let spoken = item.spoken, !spoken.isEmpty {
                    detail = "\(spoken) → \(item.term)"
                } else {
                    detail = item.term
                }
                entries.append(
                    WritingStyleInspectorEntry(
                        id: item.id,
                        kind: .vocabulary,
                        title: item.term,
                        detail: detail,
                        source: item.source,
                        updatedAt: item.updatedAt
                    )
                )
            }

            let phrases = document.phrases.sorted { $0.updatedAt > $1.updatedAt }
            for phrase in phrases {
                entries.append(
                    WritingStyleInspectorEntry(
                        id: phrase.id,
                        kind: .phrase,
                        title: phrase.text,
                        detail: phrase.bundleID ?? "Global",
                        source: phrase.source,
                        bundleID: phrase.bundleID,
                        updatedAt: phrase.updatedAt
                    )
                )
            }

            var seenToneBundles = Set<String>()
            for pref in appRuleTones {
                if let tone = pref.toneHint {
                    seenToneBundles.insert(pref.bundleID.lowercased())
                    entries.append(
                        WritingStyleInspectorEntry(
                            id: Self.toneID(bundleID: pref.bundleID),
                            kind: .appTone,
                            title: pref.bundleID,
                            detail: tone,
                            source: .manual,
                            bundleID: pref.bundleID,
                            updatedAt: 0
                        )
                    )
                }
            }
            for (bundleID, tone) in document.appToneOverrides.sorted(by: { $0.key < $1.key }) {
                guard !seenToneBundles.contains(bundleID.lowercased()) else { continue }
                entries.append(
                    WritingStyleInspectorEntry(
                        id: Self.toneID(bundleID: bundleID),
                        kind: .appTone,
                        title: bundleID,
                        detail: tone,
                        source: .manual,
                        bundleID: bundleID,
                        updatedAt: 0
                    )
                )
            }

            return entries
        }
    }

    /// Deletes a single entry by its inspector `id`.
    @discardableResult
    public func deleteEntry(id: String) -> Bool {
        let voiceDict = voiceDictionaryProvider()
        var removedFromAppRules = false

        if id.hasPrefix("tone:") {
            let bundleID = String(id.dropFirst("tone:".count))
            if appRuleStore.styleToneHint(for: bundleID) != nil {
                let existingPolicy = appRuleStore.rule(for: bundleID)?.styleLearningPolicy
                appRuleStore.setStylePreferences(
                    learningPolicy: existingPolicy,
                    toneHint: nil,
                    for: bundleID
                )
                removedFromAppRules = true
            }
        }

        let removedFromStore: Bool = lock.withLock {
            var didMutate = false

            if let vocabIndex = document.vocabulary.firstIndex(where: { $0.id == id }) {
                let removed = document.vocabulary.remove(at: vocabIndex)
                if let spoken = removed.spoken?.lowercased(),
                   !document.dismissedVoiceSpokenKeys.contains(spoken) {
                    document.dismissedVoiceSpokenKeys.append(spoken)
                }
                didMutate = true
            } else if id.hasPrefix("vocab:") {
                for (spoken, term) in voiceDict where Self.vocabularyID(term: term) == id {
                    let lower = spoken.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !lower.isEmpty, !document.dismissedVoiceSpokenKeys.contains(lower) {
                        document.dismissedVoiceSpokenKeys.append(lower)
                        didMutate = true
                    }
                }
            }

            if let phraseIndex = document.phrases.firstIndex(where: { $0.id == id }) {
                document.phrases.remove(at: phraseIndex)
                didMutate = true
            }

            if id.hasPrefix("tone:") {
                let bundleID = String(id.dropFirst("tone:".count))
                if document.appToneOverrides.removeValue(forKey: bundleID) != nil {
                    didMutate = true
                }
            }

            if didMutate {
                saveEncryptedDocumentLocked()
            }
            return didMutate
        }

        let changed = removedFromStore || removedFromAppRules
        if changed {
            notifyListeners()
        }
        return changed
    }

    /// Wipes all stored entries, removes `writing-style.enc` from disk, and rotates the local salt.
    public func reset() {
        lock.withLock {
            let newSalt = Self.makeSalt()
            let paused = document.isPaused
            document = ProfileDocument(
                version: Self.archiveSchemaVersion,
                isPaused: paused,
                salt: newSalt,
                vocabulary: [],
                phrases: [],
                appToneOverrides: [:],
                dismissedVoiceSpokenKeys: []
            )
            try? FileManager.default.removeItem(at: fileURL)
        }
        notifyListeners()
    }

    /// Builds a compact, token-budgeted local style summary for `bundleID`.
    /// Returns `nil` when the target app is muted, Secure Event Input is active, or no style
    /// signals are available.
    public func buildPromptContext(
        for bundleID: String?,
        maxTokens: Int = WritingStyleMemoryStore.defaultPromptTokenBudget
    ) -> WritingStylePromptContext? {
        guard maxTokens > 0 else { return nil }
        if isSecureEventInputEnabled() { return nil }
        if let bundleID, !bundleID.isEmpty,
           appRuleStore.styleLearningPolicy(for: bundleID) == .mute {
            return nil
        }

        let canonicalBundle = bundleID.flatMap(AppRuleStore.normalizeBundleID)
        let toneHint: String? = {
            if let ruleTone = appRuleStore.styleToneHint(for: canonicalBundle) {
                return ruleTone
            }
            guard let canonicalBundle else { return nil }
            return lock.withLock { document.appToneOverrides[canonicalBundle] }
        }()

        let voiceDict = voiceDictionaryProvider()
        let (vocabTerms, matchingPhrases): ([String], [String]) = lock.withLock {
            let mergedVocab = mergedVocabularyLocked(voiceDictionary: voiceDict)
                .map(\.term)
            let scopedPhrases = document.phrases
                .sorted { lhs, rhs in
                    let lhsMatch = (lhs.bundleID != nil && lhs.bundleID == canonicalBundle)
                    let rhsMatch = (rhs.bundleID != nil && rhs.bundleID == canonicalBundle)
                    if lhsMatch != rhsMatch { return lhsMatch }
                    if lhs.occurrences != rhs.occurrences { return lhs.occurrences > rhs.occurrences }
                    return lhs.updatedAt > rhs.updatedAt
                }
                .map(\.text)
            return (mergedVocab, scopedPhrases)
        }

        var lines: [String] = []
        if let toneHint, !toneHint.isEmpty {
            let candidate = "Tone for this app: \(toneHint)."
            if AITokenBudget.estimateTokensHeuristic(candidate) <= maxTokens {
                lines.append(candidate)
            }
        }

        if !vocabTerms.isEmpty {
            var chosenTerms: [String] = []
            for term in vocabTerms {
                let candidateLine = "Preferred terms: " + (chosenTerms + [term]).joined(separator: ", ") + "."
                let candidateSummary = (lines + [candidateLine]).joined(separator: "\n")
                if AITokenBudget.estimateTokensHeuristic(candidateSummary) <= maxTokens,
                   candidateSummary.count <= Self.maximumPromptCharacters {
                    chosenTerms.append(term)
                } else {
                    break
                }
            }
            if !chosenTerms.isEmpty {
                lines.append("Preferred terms: " + chosenTerms.joined(separator: ", ") + ".")
            }
        }

        if !matchingPhrases.isEmpty {
            var chosenPhrases: [String] = []
            for phrase in matchingPhrases {
                let quoted = "\"\(phrase)\""
                let candidateLine = "Preferred phrasing: " + (chosenPhrases + [quoted]).joined(separator: "; ") + "."
                let candidateSummary = (lines + [candidateLine]).joined(separator: "\n")
                if AITokenBudget.estimateTokensHeuristic(candidateSummary) <= maxTokens,
                   candidateSummary.count <= Self.maximumPromptCharacters {
                    chosenPhrases.append(quoted)
                } else {
                    break
                }
            }
            if !chosenPhrases.isEmpty {
                lines.append("Preferred phrasing: " + chosenPhrases.joined(separator: "; ") + ".")
            }
        }

        let summary = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return nil }
        let tokens = AITokenBudget.estimateTokensHeuristic(summary)
        return WritingStylePromptContext(summary: summary, estimatedTokens: tokens)
    }

    // MARK: - Eligibility & Bounds

    /// Rejects empty strings, control characters, overly long tokens, and digit-heavy strings
    /// so passwords, API keys, and account numbers never enter the vocabulary index.
    public static func isEligibleVocabularyTerm(_ term: String) -> Bool {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 48 else { return false }
        guard trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        let digits = trimmed.filter(\.isNumber).count
        guard digits * 2 < trimmed.count else { return false }
        // Reject long single-token strings that look like secrets, hashes, or bearer tokens.
        if !trimmed.contains(" "), trimmed.count > 24 {
            return false
        }
        return true
    }

    private func mergedVocabularyLocked(voiceDictionary: [String: String]) -> [VocabularyRecord] {
        var byID: [String: VocabularyRecord] = [:]
        for record in document.vocabulary {
            byID[record.id] = record
        }
        let dismissed = Set(document.dismissedVoiceSpokenKeys.map { $0.lowercased() })
        for (rawSpoken, rawTerm) in voiceDictionary {
            let spoken = rawSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
            let term = rawTerm.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !spoken.isEmpty, Self.isEligibleVocabularyTerm(term) else { continue }
            guard !dismissed.contains(spoken.lowercased()) else { continue }
            let id = Self.vocabularyID(term: term)
            if byID[id] == nil {
                byID[id] = VocabularyRecord(
                    id: id,
                    spoken: spoken,
                    term: term,
                    source: .voiceDictionary,
                    usageCount: 1,
                    updatedAt: 0
                )
            }
        }
        return byID.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            if lhs.usageCount != rhs.usageCount {
                return lhs.usageCount > rhs.usageCount
            }
            return lhs.term.localizedCaseInsensitiveCompare(rhs.term) == .orderedAscending
        }
    }

    private func evictVocabularyLocked() {
        let overflow = document.vocabulary.count - Self.maximumVocabularyEntries
        guard overflow > 0 else { return }
        document.vocabulary.sort { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.usageCount > rhs.usageCount
        }
        document.vocabulary.removeLast(overflow)
    }

    private func evictPhrasesLocked() {
        let overflow = document.phrases.count - Self.maximumPhraseEntries
        guard overflow > 0 else { return }
        document.phrases.sort { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            return lhs.occurrences > rhs.occurrences
        }
        document.phrases.removeLast(overflow)
    }

    private static func vocabularyID(term: String) -> String {
        "vocab:" + term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func phraseID(phrase: String) -> String {
        "phrase:" + TypedRepetitionDetector.normalize(phrase)
    }

    private static func toneID(bundleID: String) -> String {
        "tone:" + (AppRuleStore.normalizeBundleID(bundleID) ?? bundleID)
    }

    private static func makeSalt() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    public static func defaultIsSecureFieldFocused() -> Bool {
        if Thread.isMainThread,
           let responder = NSApp?.keyWindow?.firstResponder,
           responder is NSSecureTextField {
            return true
        }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        guard status == .success, let focusedRef else {
            return false
        }
        guard CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return false
        }
        let element = unsafeBitCast(focusedRef, to: AXUIElement.self)
        var roleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
           let role = roleRef as? String,
           role == "AXSecureTextField" || role == "AXSecureTextArea" {
            return true
        }
        var subroleRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
           let subrole = subroleRef as? String,
           subrole == "AXSecureTextField" || subrole == "AXSecureTextArea" {
            return true
        }
        return false
    }

    // MARK: - Encrypted Persistence (`writing-style.enc`)

    private func resolveKeyLocked(createIfMissing: Bool) -> SymmetricKey? {
        if let cachedKey {
            return cachedKey
        }
        if let existing = keyStore.loadKey() {
            cachedKey = existing
            return existing
        }
        guard createIfMissing else { return nil }
        let fresh = SymmetricKey(size: .bits256)
        guard keyStore.saveKey(fresh) else {
            return nil
        }
        cachedKey = fresh
        return fresh
    }

    private func loadEncryptedDocument() -> ProfileDocument? {
        let fd = open(fileURL.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= Self.maximumArchiveBytes else {
            return nil
        }

        var data = Data()
        while data.count <= Self.maximumArchiveBytes {
            let chunkLimit = min(65_536, Self.maximumArchiveBytes + 1 - data.count)
            guard let chunk = try? handle.read(upToCount: chunkLimit), !chunk.isEmpty else { break }
            data.append(chunk)
        }
        guard data.count <= Self.maximumArchiveBytes,
              let envelope = try? JSONDecoder().decode(ArchiveEnvelope.self, from: data),
              envelope.version == Self.archiveSchemaVersion,
              let key = resolveKeyLocked(createIfMissing: false),
              let combined = Data(base64Encoded: envelope.sealedPayload),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plaintext = try? AES.GCM.open(box, using: key),
              let decoded = try? JSONDecoder().decode(ProfileDocument.self, from: plaintext) else {
            return nil
        }
        return decoded
    }

    private func saveEncryptedDocumentLocked() {
        guard let key = resolveKeyLocked(createIfMissing: true) else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let plaintext = try? encoder.encode(document),
              let sealed = try? AES.GCM.seal(plaintext, using: key),
              let combined = sealed.combined else {
            return
        }
        let envelope = ArchiveEnvelope(
            version: Self.archiveSchemaVersion,
            sealedPayload: combined.base64EncodedString()
        )
        guard let archiveData = try? encoder.encode(envelope) else { return }

        let parent = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        do {
            try archiveData.write(to: fileURL, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            DevTypeLog.store.error(
                "[WritingStyle] failed to persist encrypted profile: \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
        }
    }

    private func notifyListeners() {
        let current = lock.withLock { Array(listeners.values) }
        for listener in current {
            listener()
        }
    }
}
