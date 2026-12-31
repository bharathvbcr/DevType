import CryptoKit
import Foundation
import Security

/// Opt-in passphrase-encrypted `secrets.syncvault` engine stored inside a `.devtype` package.
///
/// Local live secrets always stay in each Mac's local `ConsolidatedSecretBackingStore`
/// (`secrets.enc` + `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` device key). When the user
/// opts in to encrypted secret sync, DevType seals secret metadata, plaintext values, and
/// deletion tombstones into `secrets.syncvault` inside the synced `.devtype` package using
/// PBKDF2-HMAC-SHA256 (`SecretVaultBackup.deriveKey`) and `CryptoKit` `AES.GCM` with header AAD.
///
/// The sync passphrase is never written to the `.devtype` package, the synced folder, or
/// `UserDefaults`. Unlocking on a Mac requires explicit `BiometricGate` authorization in the UI.
public enum SecretSyncVault {
    public static let fileName = LibraryPackage.secretSyncVaultFileName
    public static let containerFormat = "devtype-secret-sync-vault"
    public static let containerVersion = 1
    public static let payloadVersion = 1
    public static let kdfAlgorithm = SecretVaultBackup.kdfAlgorithm
    public static let defaultIterations = SecretVaultBackup.defaultIterations
    public static let minimumIterations = SecretVaultBackup.minimumIterations
    public static let maximumIterations = SecretVaultBackup.maximumIterations
    public static let saltByteCount = SecretVaultBackup.saltByteCount
    public static let maximumVaultBytes = SecretVaultBackup.maximumVaultBytes

    public struct EncryptedSyncDocument: Codable, Equatable {
        public let format: String
        public let version: Int
        public let kdf: SecretVaultBackup.KDFParameters
        public let salt: String
        public let ciphertext: String
        public let updatedAt: Date

        public init(
            format: String,
            version: Int,
            kdf: SecretVaultBackup.KDFParameters,
            salt: String,
            ciphertext: String,
            updatedAt: Date
        ) {
            self.format = format
            self.version = version
            self.kdf = kdf
            self.salt = salt
            self.ciphertext = ciphertext
            self.updatedAt = updatedAt
        }
    }

    public struct SyncRecord: Codable, Equatable {
        public let id: UUID
        public let secret: SecretModel?
        public let value: String?
        public let modifiedAt: Date
        public let isDeleted: Bool

        public init(
            id: UUID,
            secret: SecretModel?,
            value: String?,
            modifiedAt: Date,
            isDeleted: Bool
        ) {
            self.id = id
            self.secret = secret
            self.value = value
            self.modifiedAt = modifiedAt
            self.isDeleted = isDeleted
        }

        public static func live(secret: SecretModel, value: String) -> SyncRecord {
            SyncRecord(
                id: secret.id,
                secret: secret,
                value: value,
                modifiedAt: secret.updatedAt,
                isDeleted: false
            )
        }

        public static func tombstone(id: UUID, deletedAt: Date) -> SyncRecord {
            SyncRecord(
                id: id,
                secret: nil,
                value: nil,
                modifiedAt: deletedAt,
                isDeleted: true
            )
        }
    }

    public struct SyncPayload: Codable, Equatable {
        public let version: Int
        public let updatedAt: Date
        public let records: [SyncRecord]

        public init(
            version: Int = SecretSyncVault.payloadVersion,
            updatedAt: Date = Date(),
            records: [SyncRecord]
        ) {
            self.version = version
            self.updatedAt = updatedAt
            self.records = records
        }
    }

    public struct ReconciliationPlan: Equatable {
        public let inserts: [SyncRecord]
        public let updates: [SyncRecord]
        public let deletes: [UUID]
        public let mergedRecords: [SyncRecord]
        public let needsRemoteWrite: Bool

        public init(
            inserts: [SyncRecord],
            updates: [SyncRecord],
            deletes: [UUID],
            mergedRecords: [SyncRecord],
            needsRemoteWrite: Bool
        ) {
            self.inserts = inserts
            self.updates = updates
            self.deletes = deletes
            self.mergedRecords = mergedRecords
            self.needsRemoteWrite = needsRemoteWrite
        }
    }

    public struct ReconciliationResult: Equatable {
        public let inserted: Int
        public let updated: Int
        public let deleted: Int
        public let totalRecords: Int
        /// Local secrets whose value could not be read and that this sync could not repair from the
        /// synced copy. They are neither uploaded nor deleted.
        public let unreadable: Int

        public var totalChanged: Int { inserted + updated + deleted }

        public init(
            inserted: Int = 0,
            updated: Int = 0,
            deleted: Int = 0,
            totalRecords: Int = 0,
            unreadable: Int = 0
        ) {
            self.inserted = inserted
            self.updated = updated
            self.deleted = deleted
            self.totalRecords = totalRecords
            self.unreadable = unreadable
        }
    }

    public enum SyncError: Error, Equatable {
        case emptyPassphrase
        case vaultTooLarge
        case invalidFormat
        case unsupportedVersion(Int)
        case unsupportedKDF
        case keyDerivationFailed
        case encryptionFailed
        case authenticationFailed
        case invalidPayload
        case vaultRecoveryRequired
        case secretStoreWriteFailed
        case libraryCommitFailed
        case missingPackage
        case ioFailed
        /// Turning sync off was refused: the vault holds changes this Mac has not read.
        case unseenVaultChanges
    }

    // MARK: - In-Memory Session & Local Tombstones

    /// Process-memory-only state. Never persisted to disk, packages, or `UserDefaults`.
    private static let sessionLock = NSLock()
    private static var unlockedPassphrasesByPackagePath: [String: String] = [:]
    private static var lastKnownVaultDigestByPackagePath: [String: Data] = [:]
    /// Session mirror of the durable tombstones, keyed like them by package path. It keeps a
    /// deletion syncing in this session when the sealed store could not be written (logged).
    private static var localTombstonesByPackagePath: SyncTombstoneMap = [:]
    /// Serializes every read-merge-write of `secrets.syncvault` in this process. Pushes start
    /// from the edit path (`mutationQueue`), the external-change watcher (`coalesceQueue`), the
    /// Secrets window and Preferences (global queues); without one owner two reconciles could read
    /// the same vault and the second write would drop the first one's records. Recursive because
    /// `pushLocalChangesIfUnlocked` reconciles through `reconcileFromPackage`. Never held while
    /// waiting on the main thread; callers already run off-main and outside `rmwLock`.
    private static let reconciliationLock = NSRecursiveLock()
    /// Test seam: called with `true` when a vault reconciliation starts and `false` when it ends.
    static var reconciliationProbe: ((_ entering: Bool) -> Void)?
    /// Test seam: overrides `writeEncryptedVault(_:in:)` to deterministically simulate remote write failures.
    static var writeEncryptedVaultOverride: ((Data, URL) throws -> Void)?

    private static func serializedReconciliation<T>(_ body: () throws -> T) rethrows -> T {
        reconciliationLock.lock()
        defer { reconciliationLock.unlock() }
        return try body()
    }

    public static func isUnlocked(for packageURL: URL) -> Bool {
        let key = packageURL.standardizedFileURL.path
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return unlockedPassphrasesByPackagePath[key] != nil
    }

    /// True when `packageURL` holds a sync vault this session has not unlocked. A secret listed
    /// without a value may then be waiting in that vault. A library outside a `.devtype` package
    /// (`nil`) has no vault and is never locked.
    public static func isLocked(in packageURL: URL?) -> Bool {
        guard let packageURL else { return false }
        return hasSyncVault(in: packageURL) && !isUnlocked(for: packageURL)
    }

    public static func lock(packageURL: URL? = nil) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        if let packageURL {
            let key = packageURL.standardizedFileURL.path
            unlockedPassphrasesByPackagePath.removeValue(forKey: key)
            lastKnownVaultDigestByPackagePath.removeValue(forKey: key)
        } else {
            unlockedPassphrasesByPackagePath.removeAll()
            lastKnownVaultDigestByPackagePath.removeAll()
        }
    }

    /// Atomically transfers an unlocked session (cached passphrase, vault digest, and pending
    /// deletion tombstones) from `previousPackageURL` to `newPackageURL` during Move Library.
    ///
    /// Verifies that the destination `secrets.syncvault` on disk matches `expectedDigest` before
    /// handing over the passphrase so a concurrent swap at the target path falls back to locked
    /// state. Never acquires `reconciliationLock`, keeping lock ordering safe when called while
    /// `SnippetStore.rmwLock` is held during `commitRelocationUnlocked`.
    @discardableResult
    static func transferUnlockedSession(
        from previousPackageURL: URL,
        to newPackageURL: URL,
        expectedDigest: Data,
        secretStore: SecretStore
    ) -> Bool {
        let oldKey = packageKey(previousPackageURL)
        let newKey = packageKey(newPackageURL)
        if oldKey == newKey {
            return isUnlocked(for: newPackageURL)
        }

        let actualDigest = currentVaultDigest(in: newPackageURL)
        let digestMatches = actualDigest == expectedDigest
        let now = Date()

        sessionLock.lock()
        let passphrase = unlockedPassphrasesByPackagePath.removeValue(forKey: oldKey)
        lastKnownVaultDigestByPackagePath.removeValue(forKey: oldKey)

        let transferred: Bool
        if let passphrase, digestMatches {
            unlockedPassphrasesByPackagePath[newKey] = passphrase
            lastKnownVaultDigestByPackagePath[newKey] = expectedDigest
            if let oldSessionTombstones = localTombstonesByPackagePath.removeValue(forKey: oldKey),
               !oldSessionTombstones.isEmpty {
                var merged = localTombstonesByPackagePath[newKey] ?? [:]
                for (id, date) in oldSessionTombstones where (merged[id].map { $0 < date } ?? true) {
                    merged[id] = date
                }
                localTombstonesByPackagePath[newKey] = boundedTombstones(merged, now: now)
            }
            transferred = true
        } else {
            unlockedPassphrasesByPackagePath.removeValue(forKey: newKey)
            lastKnownVaultDigestByPackagePath.removeValue(forKey: newKey)
            transferred = false
        }
        sessionLock.unlock()

        if transferred {
            let persisted = secretStore.updateSyncTombstones { map in
                guard let oldEntries = map.removeValue(forKey: oldKey), !oldEntries.isEmpty else {
                    return
                }
                var merged = map[newKey] ?? [:]
                for (id, date) in oldEntries where (merged[id].map { $0 < date } ?? true) {
                    merged[id] = date
                }
                map[newKey] = boundedTombstones(merged, now: now)
            }
            if !persisted {
                DevTypeLog.store.error(
                    "[SecretSync] Could not migrate durable deletion tombstones in secrets.enc after moving the library"
                )
            }
        }

        return transferred
    }

    // MARK: - Durable Deletion Tombstones

    /// Most tombstones kept per package; the oldest beyond this are dropped (and logged).
    public static let maximumTombstonesPerPackage = 2_000
    /// Tombstones older than this are dropped: every Mac that syncs the package has long since
    /// reconciled, and a live record newer than the deletion would win anyway.
    public static let maximumTombstoneAge: TimeInterval = 180 * 24 * 60 * 60

    private static func packageKey(_ packageURL: URL) -> String {
        packageURL.standardizedFileURL.path
    }

    /// Records an explicit user deletion of a secret so the next unlock or push of
    /// `packageURL`'s `secrets.syncvault` carries it, even across a restart while locked.
    /// Only the two explicit delete paths (Secrets window, snippet edit transaction) call this;
    /// resets, restores and library loads never do. A `nil` package is a no-op: only a
    /// `.devtype` package can hold a sync vault.
    public static func recordLocalDeletion(
        id: UUID,
        packageURL: URL?,
        at date: Date = Date(),
        secretStore: SecretStore
    ) {
        guard let packageURL else { return }
        let key = packageKey(packageURL)
        sessionLock.lock()
        var sessionEntries = localTombstonesByPackagePath[key] ?? [:]
        if let existing = sessionEntries[id], existing >= date {
            // Keep the newer tombstone timestamp.
        } else {
            sessionEntries[id] = date
        }
        localTombstonesByPackagePath[key] = boundedTombstones(sessionEntries, now: date)
        sessionLock.unlock()

        let persisted = secretStore.updateSyncTombstones { map in
            var entries = map[key] ?? [:]
            if let existing = entries[id], existing >= date { return }
            entries[id] = date
            map[key] = boundedTombstones(entries, now: date)
        }
        if !persisted {
            DevTypeLog.store.error(
                "[SecretSync] Could not persist a deletion tombstone in secrets.enc; the deletion syncs only while DevType stays open"
            )
        }
    }

    /// The pending tombstones for `packageURL`: durable ones merged with this session's mirror.
    public static func localTombstones(for packageURL: URL, secretStore: SecretStore) -> [UUID: Date] {
        let key = packageKey(packageURL)
        var merged = secretStore.loadSyncTombstones()[key] ?? [:]
        sessionLock.lock()
        let sessionEntries = localTombstonesByPackagePath[key] ?? [:]
        sessionLock.unlock()
        for (id, date) in sessionEntries where (merged[id].map { $0 < date } ?? true) {
            merged[id] = date
        }
        return merged
    }

    /// Drops tombstones older than `maximumTombstoneAge` and keeps the newest
    /// `maximumTombstonesPerPackage`, logging what a cap removed.
    static func boundedTombstones(_ entries: [UUID: Date], now: Date) -> [UUID: Date] {
        let cutoff = now.addingTimeInterval(-maximumTombstoneAge)
        var bounded = entries.filter { $0.value >= cutoff }
        if bounded.count > maximumTombstonesPerPackage {
            let kept = bounded.sorted { $0.value > $1.value }.prefix(maximumTombstonesPerPackage)
            bounded = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        let dropped = entries.count - bounded.count
        if dropped > 0 {
            DevTypeLog.store.error(
                "[SecretSync] Dropped \(dropped, privacy: .public) deletion tombstones past the age or count cap"
            )
        }
        return bounded
    }

    /// Removes the tombstones `publishedRecords` now carries (a tombstone at least as new) or
    /// supersedes (a live record newer than the deletion), from both the durable store and the
    /// session mirror. Runs only after the merged vault was written or found current.
    private static func pruneCarriedTombstones(
        _ tombstones: [UUID: Date],
        publishedRecords: [SyncRecord],
        packageURL: URL,
        secretStore: SecretStore
    ) {
        guard !tombstones.isEmpty else { return }
        let recordsByID = Dictionary(uniqueKeysWithValues: publishedRecords.map { ($0.id, $0) })
        var carried: [UUID: Date] = [:]
        for (id, deletedAt) in tombstones {
            guard let record = recordsByID[id] else { continue }
            if record.isDeleted ? record.modifiedAt >= deletedAt : record.modifiedAt > deletedAt {
                carried[id] = deletedAt
            }
        }
        guard !carried.isEmpty else { return }
        let key = packageKey(packageURL)
        func prune(_ entries: inout [UUID: Date]) {
            for (id, deletedAt) in carried where (entries[id].map { $0 <= deletedAt } ?? false) {
                entries.removeValue(forKey: id)
            }
        }
        sessionLock.lock()
        if var sessionEntries = localTombstonesByPackagePath[key] {
            prune(&sessionEntries)
            localTombstonesByPackagePath[key] = sessionEntries.isEmpty ? nil : sessionEntries
        }
        sessionLock.unlock()
        let persisted = secretStore.updateSyncTombstones { map in
            guard var entries = map[key] else { return }
            prune(&entries)
            map[key] = entries.isEmpty ? nil : entries
        }
        if !persisted {
            DevTypeLog.store.error("[SecretSync] Could not prune published deletion tombstones from secrets.enc")
        }
    }

    /// Forgets every pending tombstone for `packageURL` (secret sync was turned off for it).
    private static func clearTombstones(for packageURL: URL, secretStore: SecretStore) {
        let key = packageKey(packageURL)
        sessionLock.lock()
        localTombstonesByPackagePath.removeValue(forKey: key)
        sessionLock.unlock()
        let persisted = secretStore.updateSyncTombstones { map in
            map.removeValue(forKey: key)
        }
        if !persisted {
            DevTypeLog.store.error("[SecretSync] Could not clear deletion tombstones from secrets.enc after disabling sync")
        }
    }

    /// Clears pending tombstones for `packageURL` when an overwritten package's stale vault is removed.
    static func clearPendingTombstones(for packageURL: URL, secretStore: SecretStore) {
        clearTombstones(for: packageURL, secretStore: secretStore)
    }

    /// Moves pending durable and in-memory deletion tombstones from `oldPackageURL` to
    /// `newPackageURL` after a `.devtype` library move migrates `secrets.syncvault`.
    /// Never acquires `reconciliationLock` so callers may invoke it while holding `rmwLock`.
    public static func migrateTombstones(
        from oldPackageURL: URL,
        to newPackageURL: URL,
        secretStore: SecretStore,
        now: Date = Date()
    ) {
        let oldKey = packageKey(oldPackageURL)
        let newKey = packageKey(newPackageURL)
        guard oldKey != newKey else { return }

        sessionLock.lock()
        let movedSession = localTombstonesByPackagePath.removeValue(forKey: oldKey)
        if let movedSession, !movedSession.isEmpty {
            let bounded = boundedTombstones(movedSession, now: now)
            localTombstonesByPackagePath[newKey] = bounded.isEmpty ? nil : bounded
        } else {
            localTombstonesByPackagePath.removeValue(forKey: newKey)
        }
        sessionLock.unlock()

        let persisted = secretStore.updateSyncTombstones { map in
            let movedDurable = map.removeValue(forKey: oldKey)
            if let movedDurable, !movedDurable.isEmpty {
                let bounded = boundedTombstones(movedDurable, now: now)
                map[newKey] = bounded.isEmpty ? nil : bounded
            } else {
                map.removeValue(forKey: newKey)
            }
        }
        if !persisted {
            DevTypeLog.store.error(
                "[SecretSync] Could not migrate deletion tombstones in secrets.enc to the new library path"
            )
        }
    }

    public static func lastKnownVaultDigest(for packageURL: URL) -> Data? {
        let key = packageURL.standardizedFileURL.path
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return lastKnownVaultDigestByPackagePath[key]
    }

    /// Returns the SHA256 digest of `secrets.syncvault` on disk in `packageURL`,
    /// or `nil` if the vault file does not exist or cannot be read within `maximumVaultBytes`.
    public static func currentVaultDigest(in packageURL: URL) -> Data? {
        guard hasSyncVault(in: packageURL),
              let data = try? readEncryptedVault(in: packageURL) else {
            return nil
        }
        return sha256Digest(of: data)
    }

    /// Returns `true` when `packageURL` is unlocked in this session, has a `secrets.syncvault`
    /// on disk, and its on-disk SHA256 digest differs from the last written or reconciled digest.
    public static func hasExternalVaultChange(in packageURL: URL) -> Bool {
        guard isUnlocked(for: packageURL),
              let onDisk = currentVaultDigest(in: packageURL) else {
            return false
        }
        return onDisk != lastKnownVaultDigest(for: packageURL)
    }

    /// Returns `true` when `secrets.syncvault` is not the file this session last read or wrote, so
    /// deleting it could lose another Mac's change. A vault that cannot be read counts too.
    public static func mayHoldUnseenChanges(in packageURL: URL) -> Bool {
        guard hasSyncVault(in: packageURL) else { return false }
        guard let onDisk = currentVaultDigest(in: packageURL) else { return true }
        return onDisk != lastKnownVaultDigest(for: packageURL)
    }

    static func resetSessionForTesting() {
        sessionLock.lock()
        unlockedPassphrasesByPackagePath.removeAll()
        lastKnownVaultDigestByPackagePath.removeAll()
        localTombstonesByPackagePath.removeAll()
        writeEncryptedVaultOverride = nil
        sessionLock.unlock()
    }

    static func sha256Digest(of data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    private static func rememberVaultDigest(_ digest: Data, for packageURL: URL) {
        let key = packageURL.standardizedFileURL.path
        sessionLock.lock()
        lastKnownVaultDigestByPackagePath[key] = digest
        sessionLock.unlock()
    }

    private static func rememberPassphrase(_ passphrase: String, for packageURL: URL) {
        let key = packageURL.standardizedFileURL.path
        sessionLock.lock()
        unlockedPassphrasesByPackagePath[key] = passphrase
        sessionLock.unlock()
    }

    private static func cachedPassphrase(for packageURL: URL) -> String? {
        let key = packageURL.standardizedFileURL.path
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return unlockedPassphrasesByPackagePath[key]
    }

    // MARK: - Package Location Helpers

    public static func vaultURL(in packageURL: URL) -> URL {
        LibraryPackage.secretSyncVaultURL(in: packageURL)
    }

    public static func hasSyncVault(in packageURL: URL) -> Bool {
        FileManager.default.fileExists(atPath: vaultURL(in: packageURL).path)
    }

    /// The iCloud Drive placeholder path (`.secrets.syncvault.icloud`) for an evicted sync vault.
    public static func evictedPlaceholderURL(in packageURL: URL) -> URL {
        packageURL.appendingPathComponent(".\(fileName).icloud")
    }

    /// True only when `secrets.syncvault` is absent on disk AND its `.secrets.syncvault.icloud`
    /// placeholder file exists. Checking the placeholder directly avoids false waits/timeouts on
    /// packages in an iCloud container that have never enabled secret sync.
    public static func hasEvictedPlaceholder(in packageURL: URL) -> Bool {
        !hasSyncVault(in: packageURL)
            && FileManager.default.fileExists(atPath: evictedPlaceholderURL(in: packageURL).path)
    }

    // MARK: - Encrypt / Decrypt

    private static func randomSalt() throws -> Data {
        var salt = Data(count: saltByteCount)
        let status = salt.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let baseAddress = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, saltByteCount, baseAddress)
        }
        guard status == errSecSuccess else { throw SyncError.keyDerivationFailed }
        return salt
    }

    private static func authenticatedHeaderData(
        format: String,
        version: Int,
        kdf: SecretVaultBackup.KDFParameters,
        salt: String
    ) -> Data {
        Data("\(format)|\(version)|\(kdf.algorithm)|\(kdf.iterations)|\(salt)".utf8)
    }

    public static func encrypt(
        records: [SyncRecord],
        passphrase: String,
        iterations: Int = defaultIterations,
        now: Date = Date()
    ) throws -> Data {
        guard !passphrase.isEmpty else { throw SyncError.emptyPassphrase }
        try validateRecords(records)

        let salt = try randomSalt()
        let key: SymmetricKey
        do {
            key = try SecretVaultBackup.deriveKey(
                passphrase: passphrase,
                salt: salt,
                iterations: iterations
            )
        } catch SecretVaultBackup.VaultError.emptyPassphrase {
            throw SyncError.emptyPassphrase
        } catch SecretVaultBackup.VaultError.unsupportedKDF {
            throw SyncError.unsupportedKDF
        } catch {
            throw SyncError.keyDerivationFailed
        }

        let saltString = salt.base64EncodedString()
        let kdf = SecretVaultBackup.KDFParameters(algorithm: kdfAlgorithm, iterations: iterations)
        let aad = authenticatedHeaderData(
            format: containerFormat,
            version: containerVersion,
            kdf: kdf,
            salt: saltString
        )

        let sortedRecords = records.sorted { $0.id.uuidString < $1.id.uuidString }
        let payload = SyncPayload(version: payloadVersion, updatedAt: now, records: sortedRecords)
        let encoder = makeJSONEncoder()
        let plaintext: Data
        do {
            plaintext = try encoder.encode(payload)
        } catch {
            throw SyncError.encryptionFailed
        }

        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        } catch {
            throw SyncError.encryptionFailed
        }
        guard let combined = sealed.combined else { throw SyncError.encryptionFailed }

        let document = EncryptedSyncDocument(
            format: containerFormat,
            version: containerVersion,
            kdf: kdf,
            salt: saltString,
            ciphertext: combined.base64EncodedString(),
            updatedAt: now
        )
        let encoded: Data
        do {
            encoded = try encoder.encode(document)
        } catch {
            throw SyncError.encryptionFailed
        }
        guard encoded.count <= maximumVaultBytes else { throw SyncError.vaultTooLarge }
        return encoded
    }

    public static func decrypt(
        _ data: Data,
        passphrase: String
    ) throws -> SyncPayload {
        guard !passphrase.isEmpty else { throw SyncError.emptyPassphrase }
        guard data.count <= maximumVaultBytes else { throw SyncError.vaultTooLarge }

        let decoder = makeJSONDecoder()
        let document: EncryptedSyncDocument
        do {
            document = try decoder.decode(EncryptedSyncDocument.self, from: data)
        } catch {
            throw SyncError.invalidFormat
        }

        guard document.format == containerFormat else { throw SyncError.invalidFormat }
        guard document.version == containerVersion else {
            throw SyncError.unsupportedVersion(document.version)
        }
        guard document.kdf.algorithm == kdfAlgorithm,
              document.kdf.iterations >= minimumIterations,
              document.kdf.iterations <= maximumIterations else {
            throw SyncError.unsupportedKDF
        }
        guard let salt = Data(base64Encoded: document.salt), salt.count == saltByteCount else {
            throw SyncError.invalidFormat
        }
        guard let combined = Data(base64Encoded: document.ciphertext) else {
            throw SyncError.authenticationFailed
        }

        let key: SymmetricKey
        do {
            key = try SecretVaultBackup.deriveKey(
                passphrase: passphrase,
                salt: salt,
                iterations: document.kdf.iterations
            )
        } catch SecretVaultBackup.VaultError.emptyPassphrase {
            throw SyncError.emptyPassphrase
        } catch SecretVaultBackup.VaultError.unsupportedKDF {
            throw SyncError.unsupportedKDF
        } catch {
            throw SyncError.keyDerivationFailed
        }

        let aad = authenticatedHeaderData(
            format: document.format,
            version: document.version,
            kdf: document.kdf,
            salt: document.salt
        )

        let plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            plaintext = try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw SyncError.authenticationFailed
        }

        let payload: SyncPayload
        do {
            payload = try decoder.decode(SyncPayload.self, from: plaintext)
        } catch {
            throw SyncError.invalidPayload
        }
        guard payload.version == payloadVersion else {
            throw SyncError.unsupportedVersion(payload.version)
        }
        try validateRecords(payload.records)
        return payload
    }

    // MARK: - Coordinated Package I/O

    /// Reads `secrets.syncvault` from `packageURL` using `NSFileCoordinator`, `O_NOFOLLOW`,
    /// and the `maximumVaultBytes` bound.
    public static func readEncryptedVault(in packageURL: URL) throws -> Data {
        let target = vaultURL(in: packageURL)
        do {
            return try LibraryPackage.coordinatedReadMember(at: target, maxBytes: maximumVaultBytes)
        } catch LibraryPackage.MemberReadError.oversized {
            throw SyncError.vaultTooLarge
        } catch LibraryPackage.MemberReadError.notRegularFile {
            throw SyncError.invalidFormat
        } catch {
            throw SyncError.ioFailed
        }
    }

    /// Writes `secrets.syncvault` atomically inside `packageURL` with `0600` permissions via
    /// `NSFileCoordinator`.
    public static func writeEncryptedVault(_ data: Data, in packageURL: URL) throws {
        if let override = writeEncryptedVaultOverride {
            try override(data, packageURL)
            return
        }
        guard data.count <= maximumVaultBytes else { throw SyncError.vaultTooLarge }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: packageURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw SyncError.missingPackage
        }
        let target = vaultURL(in: packageURL)
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var writeError: Error?
        coordinator.coordinate(writingItemAt: target, options: .forReplacing, error: &coordinationError) { url in
            do {
                try FilePermissions.atomicWrite(data, to: url)
            } catch {
                writeError = error
            }
        }
        if coordinationError != nil || writeError != nil {
            throw SyncError.ioFailed
        }
        rememberVaultDigest(sha256Digest(of: data), for: packageURL)
    }

    /// Removes `secrets.syncvault` from `packageURL` without touching any local secrets in
    /// `ConsolidatedSecretBackingStore` or `SnippetStore`.
    ///
    /// With `refusingUnseenChanges`, throws `.unseenVaultChanges` instead of deleting a vault that
    /// changed since this session last read it.
    public static func disableSync(
        in packageURL: URL,
        secretStore: SecretStore,
        refusingUnseenChanges: Bool = false
    ) throws {
        try serializedReconciliation {
            if refusingUnseenChanges, mayHoldUnseenChanges(in: packageURL) {
                throw SyncError.unseenVaultChanges
            }
            try removeSyncVault(in: packageURL)
            clearTombstones(for: packageURL, secretStore: secretStore)
        }
    }

    /// Removes `secrets.syncvault` from `packageURL` using coordinated deletion and locks any
    /// in-memory session for that package path. Used during relocation staging and rollback.
    static func removeVaultFile(in packageURL: URL) throws {
        try removeSyncVault(in: packageURL)
    }

    private static func removeSyncVault(in packageURL: URL) throws {
        lock(packageURL: packageURL)
        let target = vaultURL(in: packageURL)
        let fm = FileManager.default
        guard fm.fileExists(atPath: target.path) else { return }

        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var removeError: Error?
        coordinator.coordinate(writingItemAt: target, options: .forDeleting, error: &coordinationError) { url in
            do {
                if fm.fileExists(atPath: url.path) {
                    try fm.removeItem(at: url)
                }
            } catch {
                removeError = error
            }
        }
        if coordinationError != nil || removeError != nil {
            throw SyncError.ioFailed
        }
    }

    // MARK: - Multi-Mac Reconciliation

    /// Computes a deterministic per-record timestamp reconciliation plan between a remote
    /// `SyncPayload` and local secrets + tombstones.
    public static func planReconciliation(
        remote: SyncPayload?,
        localSecrets: [SecretModel],
        localValues: [UUID: String],
        localTombstones: [UUID: Date] = [:],
        unreadableIDs: Set<UUID> = []
    ) -> ReconciliationPlan {
        let remoteByID = Dictionary(
            uniqueKeysWithValues: (remote?.records ?? []).map { ($0.id, $0) }
        )
        let localSecretByID = Dictionary(
            uniqueKeysWithValues: localSecrets.map { ($0.id, $0) }
        )

        var allIDs = Set(remoteByID.keys)
        allIDs.formUnion(localSecretByID.keys)
        allIDs.formUnion(localTombstones.keys)

        var inserts: [SyncRecord] = []
        var updates: [SyncRecord] = []
        var deletes: [UUID] = []
        var mergedRecords: [SyncRecord] = []
        var needsRemoteWrite = remote == nil

        for id in allIDs.sorted(by: { $0.uuidString < $1.uuidString }) {
            let remoteRecord = remoteByID[id]
            let localSecret = localSecretByID[id]
            let localValue = localValues[id]
            let localTombstone = localTombstones[id]

            // A listed secret whose value cannot be read is not a deletion and has nothing to
            // upload. Repair it from the synced copy, unless this Mac's record is newer: the
            // failure may be a locked keychain, and an older copy must not replace that edit.
            if let localSecret, unreadableIDs.contains(id),
               localTombstone.map({ $0 <= localSecret.updatedAt }) ?? true {
                if let remoteRecord {
                    mergedRecords.append(remoteRecord)
                    if !remoteRecord.isDeleted, remoteRecord.modifiedAt >= localSecret.updatedAt {
                        updates.append(remoteRecord)
                    }
                }
                continue
            }

            let localRecord: SyncRecord?
            if let localSecret, let localValue, !localValue.isEmpty {
                if let localTombstone, localTombstone > localSecret.updatedAt {
                    localRecord = .tombstone(id: id, deletedAt: localTombstone)
                } else {
                    localRecord = .live(secret: localSecret, value: localValue)
                }
            } else if let localTombstone {
                localRecord = .tombstone(id: id, deletedAt: localTombstone)
            } else {
                localRecord = nil
            }

            switch (remoteRecord, localRecord) {
            case (let rem?, nil):
                mergedRecords.append(rem)
                if !rem.isDeleted {
                    inserts.append(rem)
                }

            case (nil, let loc?):
                mergedRecords.append(loc)
                needsRemoteWrite = true

            case (let rem?, let loc?):
                if rem.modifiedAt > loc.modifiedAt {
                    mergedRecords.append(rem)
                    if rem.isDeleted {
                        if localSecret != nil {
                            deletes.append(id)
                        }
                    } else if localSecret != nil {
                        updates.append(rem)
                    } else {
                        inserts.append(rem)
                    }
                } else if loc.modifiedAt > rem.modifiedAt {
                    mergedRecords.append(loc)
                    needsRemoteWrite = true
                } else {
                    // Equal timestamps: deterministic tie-breaker.
                    // If remote is a tombstone and local is live at the exact same instant, prefer tombstone;
                    // otherwise keep local to avoid unnecessary churn.
                    if rem.isDeleted && !loc.isDeleted {
                        mergedRecords.append(rem)
                        if localSecret != nil {
                            deletes.append(id)
                        }
                    } else {
                        mergedRecords.append(loc)
                        if rem != loc {
                            needsRemoteWrite = true
                        }
                    }
                }

            case (nil, nil):
                break
            }
        }

        return ReconciliationPlan(
            inserts: inserts,
            updates: updates,
            deletes: deletes,
            mergedRecords: mergedRecords,
            needsRemoteWrite: needsRemoteWrite
        )
    }

    /// Enables opt-in secret sync for `packageURL`. If `secrets.syncvault` already exists in the
    /// package, decrypts and reconciles it with local secrets before writing the merged vault.
    @discardableResult
    public static func enableSync(
        in packageURL: URL,
        passphrase: String,
        snippetStore: SnippetStore,
        secretStore: SecretStore? = nil,
        iterations: Int = defaultIterations,
        now: Date = Date(),
        additionalTombstones: [UUID: Date] = [:]
    ) throws -> ReconciliationResult {
        guard !passphrase.isEmpty else { throw SyncError.emptyPassphrase }
        let resolvedSecretStore = secretStore ?? snippetStore.secretStore
        if resolvedSecretStore.vaultHealth().isKeyLossOrMismatch {
            throw SyncError.vaultRecoveryRequired
        }
        return try serializedReconciliation {
            try enableSyncSerialized(
                in: packageURL,
                passphrase: passphrase,
                snippetStore: snippetStore,
                secretStore: resolvedSecretStore,
                iterations: iterations,
                now: now,
                additionalTombstones: additionalTombstones
            )
        }
    }

    private static func enableSyncSerialized(
        in packageURL: URL,
        passphrase: String,
        snippetStore: SnippetStore,
        secretStore resolvedSecretStore: SecretStore,
        iterations: Int,
        now: Date,
        additionalTombstones: [UUID: Date]
    ) throws -> ReconciliationResult {
        let remotePayload: SyncPayload?
        let remoteVaultDigest: Data?
        if hasSyncVault(in: packageURL) {
            let existingData = try readEncryptedVault(in: packageURL)
            remotePayload = try decrypt(existingData, passphrase: passphrase)
            remoteVaultDigest = sha256Digest(of: existingData)
        } else {
            remotePayload = nil
            remoteVaultDigest = nil
        }

        let result = try applyAndPublish(
            remotePayload: remotePayload,
            remoteVaultDigest: remoteVaultDigest,
            packageURL: packageURL,
            passphrase: passphrase,
            snippetStore: snippetStore,
            secretStore: resolvedSecretStore,
            iterations: iterations,
            forceWrite: remotePayload == nil,
            now: now,
            additionalTombstones: additionalTombstones
        )
        rememberPassphrase(passphrase, for: packageURL)
        return result
    }

    /// Unlocks `secrets.syncvault` in `packageURL` with `passphrase`, reconciles remote changes
    /// into this Mac's local `ConsolidatedSecretBackingStore` and `SnippetStore`, and writes back
    /// any newer local changes or tombstones.
    @discardableResult
    public static func reconcileFromPackage(
        at packageURL: URL,
        passphrase: String,
        snippetStore: SnippetStore,
        secretStore: SecretStore? = nil,
        iterations: Int = defaultIterations,
        now: Date = Date(),
        additionalTombstones: [UUID: Date] = [:]
    ) throws -> ReconciliationResult {
        guard !passphrase.isEmpty else { throw SyncError.emptyPassphrase }
        let resolvedSecretStore = secretStore ?? snippetStore.secretStore
        if resolvedSecretStore.vaultHealth().isKeyLossOrMismatch {
            throw SyncError.vaultRecoveryRequired
        }

        return try serializedReconciliation {
            let encrypted = try readEncryptedVault(in: packageURL)
            let remotePayload = try decrypt(encrypted, passphrase: passphrase)
            let result = try applyAndPublish(
                remotePayload: remotePayload,
                remoteVaultDigest: sha256Digest(of: encrypted),
                packageURL: packageURL,
                passphrase: passphrase,
                snippetStore: snippetStore,
                secretStore: resolvedSecretStore,
                iterations: iterations,
                forceWrite: false,
                now: now,
                additionalTombstones: additionalTombstones
            )
            rememberPassphrase(passphrase, for: packageURL)
            return result
        }
    }

    /// If `packageURL` is unlocked in process memory and has a `secrets.syncvault`, reconciles
    /// and pushes any newer local changes or tombstones, returning the reconciliation summary.
    /// Returns `nil` when locked or disabled.
    @discardableResult
    public static func reconcileIfUnlocked(
        in packageURL: URL,
        snippetStore: SnippetStore,
        secretStore: SecretStore? = nil,
        iterations: Int = defaultIterations,
        now: Date = Date(),
        additionalTombstones: [UUID: Date] = [:]
    ) throws -> ReconciliationResult? {
        try serializedReconciliation {
            guard hasSyncVault(in: packageURL),
                  let passphrase = cachedPassphrase(for: packageURL) else {
                return nil
            }
            do {
                return try reconcileFromPackage(
                    at: packageURL,
                    passphrase: passphrase,
                    snippetStore: snippetStore,
                    secretStore: secretStore,
                    iterations: iterations,
                    now: now,
                    additionalTombstones: additionalTombstones
                )
            } catch SyncError.authenticationFailed {
                // The cached passphrase no longer opens the vault, usually because another Mac
                // changed it. Lock, so the app offers to unlock with the new one.
                lock(packageURL: packageURL)
                throw SyncError.authenticationFailed
            }
        }
    }

    /// If `packageURL` is unlocked in process memory and has a `secrets.syncvault`, reconciles
    /// and pushes any newer local changes or tombstones. Returns `false` when locked or disabled.
    @discardableResult
    public static func pushLocalChangesIfUnlocked(
        in packageURL: URL,
        snippetStore: SnippetStore,
        secretStore: SecretStore? = nil,
        iterations: Int = defaultIterations,
        now: Date = Date(),
        additionalTombstones: [UUID: Date] = [:]
    ) throws -> Bool {
        try reconcileIfUnlocked(
            in: packageURL,
            snippetStore: snippetStore,
            secretStore: secretStore,
            iterations: iterations,
            now: now,
            additionalTombstones: additionalTombstones
        ) != nil
    }

    /// Re-encrypts `secrets.syncvault` under `newPassphrase` while the package is unlocked.
    ///
    /// Reconciles under the old passphrase first, so nothing another Mac pushed is left out, then
    /// re-seals exactly the records on disk. The new blob is decrypted and compared before it
    /// replaces the old one in a single atomic write. The cached passphrase changes only after
    /// that write, so any failure leaves the old vault readable with the old passphrase.
    /// Throws `.authenticationFailed` when the package is locked in this session.
    @discardableResult
    public static func changePassphrase(
        in packageURL: URL,
        newPassphrase: String,
        snippetStore: SnippetStore,
        secretStore: SecretStore? = nil,
        iterations: Int = defaultIterations,
        now: Date = Date(),
        additionalTombstones: [UUID: Date] = [:]
    ) throws -> ReconciliationResult {
        guard !newPassphrase.isEmpty else { throw SyncError.emptyPassphrase }
        return try serializedReconciliation {
            guard let currentPassphrase = cachedPassphrase(for: packageURL),
                  let result = try reconcileIfUnlocked(
                      in: packageURL,
                      snippetStore: snippetStore,
                      secretStore: secretStore,
                      iterations: iterations,
                      now: now,
                      additionalTombstones: additionalTombstones
                  ) else {
                throw SyncError.authenticationFailed
            }
            let currentData = try readEncryptedVault(in: packageURL)
            let currentRecords = try decrypt(currentData, passphrase: currentPassphrase).records
            let resealed = try encrypt(
                records: currentRecords,
                passphrase: newPassphrase,
                iterations: iterations,
                now: now
            )
            guard try decrypt(resealed, passphrase: newPassphrase).records.count == currentRecords.count else {
                throw SyncError.encryptionFailed
            }
            // Key derivation takes long enough for a synced folder to deliver another Mac's
            // vault. Replacing that one with these older records would drop its changes.
            guard try readEncryptedVault(in: packageURL) == currentData else {
                throw SyncError.ioFailed
            }
            try writeEncryptedVault(resealed, in: packageURL)
            rememberPassphrase(newPassphrase, for: packageURL)
            return result
        }
    }

    // MARK: - Private Apply & Publish

    fileprivate struct StagedWrite {
        let id: UUID
        let value: String
        let wasUpdate: Bool
    }

    struct LocalApplyRollbackState {
        /// The library's secrets as the apply mutation found them.
        fileprivate let previousSecrets: [SecretModel]
        /// The same list as that mutation committed it.
        fileprivate let committedSecrets: [SecretModel]
        fileprivate let previousSnapshot: SecretStore.ValueSnapshot
        fileprivate let appliedWrites: [StagedWrite]
        let deferredDeletes: [UUID]
    }

    private static func applyAndPublish(
        remotePayload: SyncPayload?,
        remoteVaultDigest: Data?,
        packageURL: URL,
        passphrase: String,
        snippetStore: SnippetStore,
        secretStore: SecretStore,
        iterations: Int,
        forceWrite: Bool,
        now: Date,
        additionalTombstones: [UUID: Date]
    ) throws -> ReconciliationResult {
        let probe = reconciliationProbe
        probe?(true)
        defer { probe?(false) }
        let localSecrets = snippetStore.loadSecrets()
        let localSnapshot = secretStore.snapshotVaultValues(for: localSecrets.map(\.id))
        // Only this package's deletions: another package's tombstones wait for that package.
        var mergedTombstones = localTombstones(for: packageURL, secretStore: secretStore)
        for (id, date) in additionalTombstones {
            if let existing = mergedTombstones[id] {
                mergedTombstones[id] = max(existing, date)
            } else {
                mergedTombstones[id] = date
            }
        }

        let plan = planReconciliation(
            remote: remotePayload,
            localSecrets: localSecrets,
            localValues: localSnapshot.values,
            localTombstones: mergedTombstones,
            unreadableIDs: localSnapshot.unreadableIDs
        )
        let stillUnreadable = localSnapshot.unreadableIDs
            .subtracting(plan.updates.map(\.id))
            .subtracting(plan.deletes)
        if !stillUnreadable.isEmpty {
            DevTypeLog.store.error(
                "[SecretSync] \(stillUnreadable.count, privacy: .public) local secrets are unreadable and were left out of the sync"
            )
        }

        let protectedIDs = Set(plan.inserts.map(\.id))
            .union(plan.updates.map(\.id))
            .union(plan.deletes)
        let lease = protectedIDs.isEmpty ? nil : secretStore.protectFromOrphanPurge(protectedIDs)
        defer { lease?.end() }

        var stagedLocalState: LocalApplyRollbackState?
        if !plan.inserts.isEmpty || !plan.updates.isEmpty || !plan.deletes.isEmpty {
            stagedLocalState = try applyLocalChanges(
                plan: plan,
                snippetStore: snippetStore,
                secretStore: secretStore
            )
        }

        if forceWrite || plan.needsRemoteWrite {
            do {
                let sealed = try encrypt(
                    records: plan.mergedRecords,
                    passphrase: passphrase,
                    iterations: iterations,
                    now: now
                )
                try writeEncryptedVault(sealed, in: packageURL)
            } catch {
                if let stagedLocalState {
                    compensateLocalChanges(
                        stagedLocalState,
                        snippetStore: snippetStore,
                        secretStore: secretStore
                    )
                }
                throw error
            }
        } else if let remoteVaultDigest {
            rememberVaultDigest(remoteVaultDigest, for: packageURL)
        }

        if let stagedLocalState {
            // Publishing takes long enough for a deleted secret to be restored from a backup.
            let liveIDs = Set(snippetStore.loadSecrets().map(\.id))
            for deletedID in stagedLocalState.deferredDeletes where !liveIDs.contains(deletedID) {
                _ = secretStore.remove(for: deletedID)
            }
        }

        SecretBackupPreferences(defaults: snippetStore.deviceDefaults).recordSyncedCopy(
            SecretVersions(plan.mergedRecords.compactMap(\.secret)),
            in: packageURL
        )

        pruneCarriedTombstones(
            mergedTombstones,
            publishedRecords: plan.mergedRecords,
            packageURL: packageURL,
            secretStore: secretStore
        )

        return ReconciliationResult(
            inserted: plan.inserts.count,
            updated: plan.updates.count,
            deleted: plan.deletes.count,
            totalRecords: plan.mergedRecords.count,
            unreadable: stillUnreadable.count
        )
    }

    @discardableResult
    static func applyLocalChanges(
        plan: ReconciliationPlan,
        snippetStore: SnippetStore,
        secretStore: SecretStore
    ) throws -> LocalApplyRollbackState {
        let writeRecords = plan.inserts + plan.updates
        let stagedIDs = Set(writeRecords.map(\.id)).union(plan.deletes)
        let lease = stagedIDs.isEmpty ? nil : secretStore.protectFromOrphanPurge(stagedIDs)
        defer { lease?.end() }

        let updatedIDs = plan.updates.map(\.id)
        let preflightIDs = writeRecords.map(\.id) + plan.deletes
        let previousSnapshot = secretStore.snapshotVaultValues(for: preflightIDs)

        var appliedWrites: [StagedWrite] = []
        let updateIDSet = Set(updatedIDs)
        for record in writeRecords {
            guard let value = record.value, !value.isEmpty else {
                rollbackSecretStoreWrites(
                    appliedWrites,
                    previousSnapshot: previousSnapshot,
                    secretStore: secretStore
                )
                throw SyncError.invalidPayload
            }
            switch secretStore.store(value, for: record.id) {
            case .success:
                appliedWrites.append(
                    StagedWrite(id: record.id, value: value, wasUpdate: updateIDSet.contains(record.id))
                )
            case .failure:
                rollbackSecretStoreWrites(
                    appliedWrites,
                    previousSnapshot: previousSnapshot,
                    secretStore: secretStore
                )
                throw SyncError.secretStoreWriteFailed
            }
        }

        var previousSecrets: [SecretModel] = []
        let deleteIDSet = Set(plan.deletes)
        let mutationResult = snippetStore.mutateGroups(
            safetyKind: nil,
            origin: .remoteSyncApply
        ) { groups in
            var document = SnippetDocument(groups: groups)
            previousSecrets = document.secrets
            if !deleteIDSet.isEmpty {
                document.secrets.removeAll { deleteIDSet.contains($0.id) }
            }
            for record in writeRecords {
                guard let model = record.secret else { return false }
                if let index = document.secrets.firstIndex(where: { $0.id == model.id }) {
                    document.secrets[index] = model
                } else {
                    document.secrets.append(model)
                }
            }
            groups = document.transactionGroups
            return true
        }

        switch mutationResult {
        case .saved(_, let committed), .unchanged(let committed):
            return LocalApplyRollbackState(
                previousSecrets: previousSecrets,
                committedSecrets: SnippetDocument(groups: committed).secrets,
                previousSnapshot: previousSnapshot,
                appliedWrites: appliedWrites,
                deferredDeletes: plan.deletes
            )
        case .rejected, .refused:
            rollbackSecretStoreWrites(
                appliedWrites,
                previousSnapshot: previousSnapshot,
                secretStore: secretStore
            )
            throw SyncError.libraryCommitFailed
        }
    }

    private static func rollbackSecretStoreWrites(
        _ appliedWrites: [StagedWrite],
        previousSnapshot: SecretStore.ValueSnapshot,
        secretStore: SecretStore
    ) {
        for item in appliedWrites.reversed() {
            if let previous = previousSnapshot.values[item.id] {
                secretStore.revertStagedValue(item.value, to: previous, for: item.id)
            } else if !item.wasUpdate, previousSnapshot.absentIDs.contains(item.id) {
                secretStore.revertStagedValue(item.value, to: nil, for: item.id)
            }
        }
    }

    /// Undoes a committed local apply after the shared vault could not be written.
    ///
    /// The library and the store stay editable while the vault is encrypted and written, so only
    /// records that still hold exactly what this sync wrote are reverted. A record edited, removed
    /// or re-added since then belongs to the user. A record whose prior value was unreadable keeps
    /// the synced copy: its old title must not end up beside a value it never had.
    private static func compensateLocalChanges(
        _ state: LocalApplyRollbackState,
        snippetStore: SnippetStore,
        secretStore: SecretStore
    ) {
        let revertibleWrites = state.appliedWrites.filter { item in
            !state.previousSnapshot.unreadableIDs.contains(item.id)
                && secretStore.holdsValue(item.value, for: item.id)
        }
        let previousByID = Dictionary(state.previousSecrets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let committedByID = Dictionary(state.committedSecrets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let deletedIDs = Set(state.deferredDeletes)

        var revertedIDs: Set<UUID> = []
        var reinsertedIDs: Set<UUID> = []
        let result = snippetStore.mutateGroups(
            safetyKind: nil,
            origin: .remoteSyncApply
        ) { groups in
            var document = SnippetDocument(groups: groups)
            for item in revertibleWrites {
                guard let index = document.secrets.firstIndex(where: { $0.id == item.id }),
                      document.secrets[index] == committedByID[item.id] else { continue }
                if let previous = previousByID[item.id] {
                    document.secrets[index] = previous
                } else {
                    document.secrets.remove(at: index)
                }
                revertedIDs.insert(item.id)
            }
            for (index, secret) in state.previousSecrets.enumerated()
                where deletedIDs.contains(secret.id)
                && !document.secrets.contains(where: { $0.id == secret.id }) {
                document.secrets.insert(secret, at: min(index, document.secrets.count))
                reinsertedIDs.insert(secret.id)
            }
            groups = document.transactionGroups
            return true
        }

        switch result {
        case .saved, .unchanged:
            break
        case .rejected, .refused:
            // The library still lists the synced records, so their synced values stay with them.
            DevTypeLog.store.error("[SecretSync] Could not undo local changes after a failed vault write")
            return
        }

        rollbackSecretStoreWrites(
            state.appliedWrites.filter { revertedIDs.contains($0.id) },
            previousSnapshot: state.previousSnapshot,
            secretStore: secretStore
        )
        for deletedID in reinsertedIDs {
            if let previous = state.previousSnapshot.values[deletedID],
               !secretStore.hasSecret(for: deletedID) {
                _ = secretStore.store(previous, for: deletedID)
            }
        }
    }

    // MARK: - Validation & Serialization

    private static func validateRecords(_ records: [SyncRecord]) throws {
        var seenIDs = Set<UUID>()
        for record in records {
            guard seenIDs.insert(record.id).inserted else {
                throw SyncError.invalidPayload
            }
            if record.isDeleted {
                guard record.secret == nil, record.value == nil else {
                    throw SyncError.invalidPayload
                }
            } else {
                guard let secret = record.secret,
                      secret.id == record.id,
                      let value = record.value,
                      !value.isEmpty else {
                    throw SyncError.invalidPayload
                }
            }
        }
    }

    private static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
