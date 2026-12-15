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

        public var totalChanged: Int { inserted + updated + deleted }

        public init(inserted: Int = 0, updated: Int = 0, deleted: Int = 0, totalRecords: Int = 0) {
            self.inserted = inserted
            self.updated = updated
            self.deleted = deleted
            self.totalRecords = totalRecords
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
    }

    // MARK: - In-Memory Session & Local Tombstones

    /// Process-memory-only state. Never persisted to disk, packages, or `UserDefaults`.
    private static let sessionLock = NSLock()
    private static var unlockedPassphrasesByPackagePath: [String: String] = [:]
    private static var lastKnownVaultDigestByPackagePath: [String: Data] = [:]
    private static var localTombstonesByID: [UUID: Date] = [:]
    /// Serializes every read-merge-write of `secrets.syncvault` in this process. Pushes start
    /// from the edit path (`mutationQueue`), the external-change watcher (`coalesceQueue`), the
    /// Secrets window and Preferences (global queues); without one owner two reconciles could read
    /// the same vault and the second write would drop the first one's records. Recursive because
    /// `pushLocalChangesIfUnlocked` reconciles through `reconcileFromPackage`. Never held while
    /// waiting on the main thread; callers already run off-main and outside `rmwLock`.
    private static let reconciliationLock = NSRecursiveLock()
    /// Test seam: called with `true` when a vault reconciliation starts and `false` when it ends.
    static var reconciliationProbe: ((_ entering: Bool) -> Void)?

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

    public static func recordLocalDeletion(id: UUID, at date: Date = Date()) {
        sessionLock.lock()
        localTombstonesByID[id] = date
        sessionLock.unlock()
    }

    public static func localTombstones() -> [UUID: Date] {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return localTombstonesByID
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

    static func resetSessionForTesting() {
        sessionLock.lock()
        unlockedPassphrasesByPackagePath.removeAll()
        lastKnownVaultDigestByPackagePath.removeAll()
        localTombstonesByID.removeAll()
        sessionLock.unlock()
    }

    private static func sha256Digest(of data: Data) -> Data {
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
    public static func disableSync(in packageURL: URL) throws {
        try serializedReconciliation { try removeSyncVault(in: packageURL) }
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
        localTombstones: [UUID: Date] = [:]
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
            return try reconcileFromPackage(
                at: packageURL,
                passphrase: passphrase,
                snippetStore: snippetStore,
                secretStore: secretStore,
                iterations: iterations,
                now: now,
                additionalTombstones: additionalTombstones
            )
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

    // MARK: - Private Apply & Publish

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
        let localValues = secretStore.exportVaultValues(for: localSecrets.map(\.id))
        var tombstones = localTombstones()
        for (id, date) in additionalTombstones {
            if let existing = tombstones[id] {
                tombstones[id] = max(existing, date)
            } else {
                tombstones[id] = date
            }
        }

        let plan = planReconciliation(
            remote: remotePayload,
            localSecrets: localSecrets,
            localValues: localValues,
            localTombstones: tombstones
        )

        if !plan.inserts.isEmpty || !plan.updates.isEmpty || !plan.deletes.isEmpty {
            try applyLocalChanges(
                plan: plan,
                snippetStore: snippetStore,
                secretStore: secretStore
            )
        }

        if forceWrite || plan.needsRemoteWrite {
            let sealed = try encrypt(
                records: plan.mergedRecords,
                passphrase: passphrase,
                iterations: iterations,
                now: now
            )
            try writeEncryptedVault(sealed, in: packageURL)
        } else if let remoteVaultDigest {
            rememberVaultDigest(remoteVaultDigest, for: packageURL)
        }

        return ReconciliationResult(
            inserted: plan.inserts.count,
            updated: plan.updates.count,
            deleted: plan.deletes.count,
            totalRecords: plan.mergedRecords.count
        )
    }

    private static func applyLocalChanges(
        plan: ReconciliationPlan,
        snippetStore: SnippetStore,
        secretStore: SecretStore
    ) throws {
        let writeRecords = plan.inserts + plan.updates
        let stagedIDs = Set(writeRecords.map(\.id))
        let lease = secretStore.protectFromOrphanPurge(stagedIDs)
        defer { lease.end() }

        let updatedIDs = plan.updates.map(\.id)
        let previousValues = secretStore.exportVaultValues(for: updatedIDs)

        var appliedWrites: [(id: UUID, wasUpdate: Bool)] = []
        func rollbackValues() {
            for item in appliedWrites.reversed() {
                if item.wasUpdate, let previous = previousValues[item.id] {
                    _ = secretStore.store(previous, for: item.id)
                } else {
                    _ = secretStore.remove(for: item.id)
                }
            }
        }

        let updateIDSet = Set(updatedIDs)
        for record in writeRecords {
            guard let value = record.value, !value.isEmpty else {
                rollbackValues()
                throw SyncError.invalidPayload
            }
            switch secretStore.store(value, for: record.id) {
            case .success:
                appliedWrites.append((id: record.id, wasUpdate: updateIDSet.contains(record.id)))
            case .failure:
                rollbackValues()
                throw SyncError.secretStoreWriteFailed
            }
        }

        let deleteIDSet = Set(plan.deletes)
        let mutationResult = snippetStore.mutateGroups(
            safetyKind: nil,
            origin: .remoteSyncApply
        ) { groups in
            var document = SnippetDocument(groups: groups)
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
        case .saved, .unchanged:
            for deletedID in plan.deletes {
                _ = secretStore.remove(for: deletedID)
            }
        case .rejected, .refused:
            rollbackValues()
            throw SyncError.libraryCommitFailed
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
