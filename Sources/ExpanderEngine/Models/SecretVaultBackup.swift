import CommonCrypto
import CryptoKit
import Foundation
import Security

/// Passphrase-encrypted `.devtypevault` backup and restore engine.
///
/// Uses only Apple platform cryptography (`CommonCrypto` PBKDF2-HMAC-SHA256 + `CryptoKit`
/// AES-256-GCM) with zero third-party dependencies. Plaintext values and `SecretModel`
/// metadata are sealed together inside the GCM ciphertext; container header parameters
/// (format, version, KDF algorithm, iteration count, and salt) are authenticated as GCM
/// additional authenticated data (AAD) so any header tampering fails decryption.
public enum SecretVaultBackup {
    public static let fileExtension = "devtypevault"
    public static let containerFormat = "devtype-encrypted-vault"
    public static let containerVersion = 1
    public static let payloadVersion = 1
    public static let kdfAlgorithm = "pbkdf2-hmac-sha256"
    public static let defaultIterations = 600_000
    public static let minimumIterations = 100_000
    public static let maximumIterations = 5_000_000
    public static let saltByteCount = 32
    public static let keyByteCount = 32
    public static let maximumVaultBytes = 64 * 1_024 * 1_024

    public struct KDFParameters: Codable, Equatable {
        public let algorithm: String
        public let iterations: Int

        public init(algorithm: String = SecretVaultBackup.kdfAlgorithm,
                    iterations: Int = SecretVaultBackup.defaultIterations) {
            self.algorithm = algorithm
            self.iterations = iterations
        }
    }

    public struct EncryptedVaultDocument: Codable, Equatable {
        public let format: String
        public let version: Int
        public let kdf: KDFParameters
        public let salt: String
        public let ciphertext: String
        public let createdAt: Date

        public init(format: String, version: Int, kdf: KDFParameters,
                    salt: String, ciphertext: String, createdAt: Date) {
            self.format = format
            self.version = version
            self.kdf = kdf
            self.salt = salt
            self.ciphertext = ciphertext
            self.createdAt = createdAt
        }
    }

    public struct VaultEntry: Codable, Equatable {
        public let secret: SecretModel
        public let value: String

        public init(secret: SecretModel, value: String) {
            self.secret = secret
            self.value = value
        }
    }

    public struct VaultPayload: Codable, Equatable {
        public let version: Int
        public let exportedAt: Date
        public let entries: [VaultEntry]

        public init(version: Int = SecretVaultBackup.payloadVersion,
                    exportedAt: Date = Date(),
                    entries: [VaultEntry]) {
            self.version = version
            self.exportedAt = exportedAt
            self.entries = entries
        }
    }

    public enum ConflictPolicy: String, CaseIterable, Equatable {
        case skipExisting
        case overwriteExisting
        case keepBoth
    }

    public struct RestorePlan: Equatable {
        public let totalEntries: Int
        public let newCount: Int
        public let conflictCount: Int

        public init(totalEntries: Int, newCount: Int, conflictCount: Int) {
            self.totalEntries = totalEntries
            self.newCount = newCount
            self.conflictCount = conflictCount
        }
    }

    public struct RestoreResult: Equatable {
        public let imported: Int
        public let overwritten: Int
        public let skipped: Int
        public let duplicated: Int

        public var totalRestored: Int { imported + overwritten + duplicated }

        public init(imported: Int = 0, overwritten: Int = 0, skipped: Int = 0, duplicated: Int = 0) {
            self.imported = imported
            self.overwritten = overwritten
            self.skipped = skipped
            self.duplicated = duplicated
        }
    }

    public enum VaultError: Error, Equatable {
        case emptyPassphrase
        case noSecretsToExport
        case missingSecretValues(count: Int)
        case vaultTooLarge
        case invalidFormat
        case unsupportedVersion(Int)
        case unsupportedKDF
        case keyDerivationFailed
        case encryptionFailed
        case authenticationFailed
        case invalidPayload
        /// The live vault's master key is missing or does not match its archive. A restore will
        /// not reset the vault on its own: the user confirms a reset separately first.
        case vaultRecoveryRequired
        case secretStoreWriteFailed
        case libraryCommitFailed
    }

    // MARK: - Key derivation & AAD

    public static func deriveKey(
        passphrase: String,
        salt: Data,
        iterations: Int = defaultIterations
    ) throws -> SymmetricKey {
        guard !passphrase.isEmpty else { throw VaultError.emptyPassphrase }
        guard salt.count == saltByteCount,
              iterations >= minimumIterations,
              iterations <= maximumIterations else {
            throw VaultError.unsupportedKDF
        }

        var derivedBytes = [UInt8](repeating: 0, count: keyByteCount)
        let passwordCount = passphrase.utf8.count
        let status: Int32 = passphrase.withCString { passwordCString in
            salt.withUnsafeBytes { saltBuffer in
                guard let saltPointer = saltBuffer.bindMemory(to: UInt8.self).baseAddress else {
                    return Int32(kCCParamError)
                }
                return CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passwordCString,
                    passwordCount,
                    saltPointer,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations),
                    &derivedBytes,
                    derivedBytes.count
                )
            }
        }
        guard status == Int32(kCCSuccess) else { throw VaultError.keyDerivationFailed }
        let key = SymmetricKey(data: derivedBytes)
        for index in derivedBytes.indices {
            derivedBytes[index] = 0
        }
        return key
    }

    private static func randomSalt() throws -> Data {
        var salt = Data(count: saltByteCount)
        let status = salt.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let baseAddress = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, saltByteCount, baseAddress)
        }
        guard status == errSecSuccess else { throw VaultError.keyDerivationFailed }
        return salt
    }

    private static func authenticatedHeaderData(
        format: String,
        version: Int,
        kdf: KDFParameters,
        salt: String
    ) -> Data {
        Data("\(format)|\(version)|\(kdf.algorithm)|\(kdf.iterations)|\(salt)".utf8)
    }

    // MARK: - Encrypt / Decrypt

    public static func encrypt(
        entries: [VaultEntry],
        passphrase: String,
        iterations: Int = defaultIterations,
        now: Date = Date()
    ) throws -> Data {
        guard !passphrase.isEmpty else { throw VaultError.emptyPassphrase }
        guard !entries.isEmpty else { throw VaultError.noSecretsToExport }
        try validateEntries(entries)

        let salt = try randomSalt()
        let key = try deriveKey(passphrase: passphrase, salt: salt, iterations: iterations)
        let saltString = salt.base64EncodedString()
        let kdf = KDFParameters(algorithm: kdfAlgorithm, iterations: iterations)
        let aad = authenticatedHeaderData(
            format: containerFormat,
            version: containerVersion,
            kdf: kdf,
            salt: saltString
        )

        let payload = VaultPayload(version: payloadVersion, exportedAt: now, entries: entries)
        let encoder = makeJSONEncoder()
        let plaintext: Data
        do {
            plaintext = try encoder.encode(payload)
        } catch {
            throw VaultError.encryptionFailed
        }

        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        } catch {
            throw VaultError.encryptionFailed
        }
        guard let combined = sealed.combined else { throw VaultError.encryptionFailed }

        let document = EncryptedVaultDocument(
            format: containerFormat,
            version: containerVersion,
            kdf: kdf,
            salt: saltString,
            ciphertext: combined.base64EncodedString(),
            createdAt: now
        )
        let encoded: Data
        do {
            encoded = try encoder.encode(document)
        } catch {
            throw VaultError.encryptionFailed
        }
        guard encoded.count <= maximumVaultBytes else { throw VaultError.vaultTooLarge }
        return encoded
    }

    public static func decrypt(
        _ data: Data,
        passphrase: String
    ) throws -> VaultPayload {
        guard !passphrase.isEmpty else { throw VaultError.emptyPassphrase }
        guard data.count <= maximumVaultBytes else { throw VaultError.vaultTooLarge }

        let decoder = makeJSONDecoder()
        let document: EncryptedVaultDocument
        do {
            document = try decoder.decode(EncryptedVaultDocument.self, from: data)
        } catch {
            throw VaultError.invalidFormat
        }

        guard document.format == containerFormat else { throw VaultError.invalidFormat }
        guard document.version == containerVersion else {
            throw VaultError.unsupportedVersion(document.version)
        }
        guard document.kdf.algorithm == kdfAlgorithm,
              document.kdf.iterations >= minimumIterations,
              document.kdf.iterations <= maximumIterations else {
            throw VaultError.unsupportedKDF
        }
        guard let salt = Data(base64Encoded: document.salt), salt.count == saltByteCount else {
            throw VaultError.invalidFormat
        }
        guard let combined = Data(base64Encoded: document.ciphertext) else {
            throw VaultError.authenticationFailed
        }

        let key = try deriveKey(
            passphrase: passphrase,
            salt: salt,
            iterations: document.kdf.iterations
        )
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
            throw VaultError.authenticationFailed
        }

        let payload: VaultPayload
        do {
            payload = try decoder.decode(VaultPayload.self, from: plaintext)
        } catch {
            throw VaultError.invalidPayload
        }
        guard payload.version == payloadVersion else {
            throw VaultError.unsupportedVersion(payload.version)
        }
        try validateEntries(payload.entries)
        return payload
    }

    // MARK: - Store Export & Atomic Restore

    /// Collects all stored secrets and their values and seals them into `.devtypevault` bytes.
    /// UI callers MUST gate this behind `BiometricGate` before calling.
    public static func exportVault(
        snippetStore: SnippetStore,
        secretStore: SecretStore? = nil,
        passphrase: String,
        iterations: Int = defaultIterations,
        now: Date = Date()
    ) throws -> Data {
        let secrets = snippetStore.loadSecrets()
        guard !secrets.isEmpty else { throw VaultError.noSecretsToExport }
        let resolvedSecretStore = secretStore ?? snippetStore.secretStore
        let values = resolvedSecretStore.exportVaultValues(for: secrets.map(\.id))

        var entries: [VaultEntry] = []
        var missingCount = 0
        for secret in secrets {
            guard let value = values[secret.id], !value.isEmpty else {
                missingCount += 1
                continue
            }
            entries.append(VaultEntry(secret: secret, value: value))
        }
        guard missingCount == 0 else {
            throw VaultError.missingSecretValues(count: missingCount)
        }
        return try encrypt(entries: entries, passphrase: passphrase, iterations: iterations, now: now)
    }

    /// Writes encrypted vault bytes atomically with owner-only `0600` permissions.
    public static func writeEncryptedVault(_ data: Data, to url: URL) throws {
        guard data.count <= maximumVaultBytes else { throw VaultError.vaultTooLarge }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FilePermissions.atomicWrite(data, to: url)
    }

    /// Reads a `.devtypevault` file with the size bound enforced before decoding.
    public static func readEncryptedVault(from url: URL) throws -> Data {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attributes[.size] as? NSNumber, size.intValue > maximumVaultBytes {
            throw VaultError.vaultTooLarge
        }
        let data = try Data(contentsOf: url)
        guard data.count <= maximumVaultBytes else { throw VaultError.vaultTooLarge }
        return data
    }

    public static func planRestore(
        payload: VaultPayload,
        existingSecrets: [SecretModel]
    ) -> RestorePlan {
        let existingIDs = Set(existingSecrets.map(\.id))
        var newCount = 0
        var conflictCount = 0
        for entry in payload.entries {
            if existingIDs.contains(entry.secret.id) {
                conflictCount += 1
            } else {
                newCount += 1
            }
        }
        return RestorePlan(
            totalEntries: payload.entries.count,
            newCount: newCount,
            conflictCount: conflictCount
        )
    }

    /// Atomically restores a decrypted payload into `snippetStore` and `secretStore`, re-sealing
    /// every restored value under the target Mac's master key. Any failure rolls back staged
    /// secret values and leaves the existing library unchanged.
    @discardableResult
    public static func restore(
        payload: VaultPayload,
        conflictPolicy: ConflictPolicy,
        snippetStore: SnippetStore,
        secretStore: SecretStore? = nil
    ) throws -> RestoreResult {
        try validateEntries(payload.entries)
        let resolvedSecretStore = secretStore ?? snippetStore.secretStore

        // Never reset implicitly. A reset quarantines the archive and replaces the master key —
        // and with a synchronized key, every other Mac's sealed secrets with it. The user
        // confirms that separately (`SecretVaultFlow.beginReset`); restore only refuses.
        if resolvedSecretStore.vaultHealth().isKeyLossOrMismatch {
            throw VaultError.vaultRecoveryRequired
        }

        let existingSecrets = snippetStore.loadSecrets()
        let existingIDs = Set(existingSecrets.map(\.id))

        enum PlannedAction {
            case insert(SecretModel, String)
            case overwrite(SecretModel, String)
            case duplicate(SecretModel, String)

            var model: SecretModel {
                switch self {
                case .insert(let model, _), .overwrite(let model, _), .duplicate(let model, _):
                    return model
                }
            }

            var value: String {
                switch self {
                case .insert(_, let value), .overwrite(_, let value), .duplicate(_, let value):
                    return value
                }
            }
        }

        var actions: [PlannedAction] = []
        var imported = 0
        var overwritten = 0
        var skipped = 0
        var duplicated = 0

        for entry in payload.entries {
            if existingIDs.contains(entry.secret.id) {
                switch conflictPolicy {
                case .skipExisting:
                    skipped += 1
                case .overwriteExisting:
                    actions.append(.overwrite(entry.secret, entry.value))
                    overwritten += 1
                case .keepBoth:
                    let cloned = SecretModel(
                        id: UUID(),
                        title: entry.secret.title,
                        label: entry.secret.label,
                        enabled: entry.secret.enabled,
                        tags: entry.secret.tags,
                        includeApps: entry.secret.includeApps,
                        excludeApps: entry.secret.excludeApps,
                        createdAt: entry.secret.createdAt,
                        updatedAt: entry.secret.updatedAt,
                        usageCount: entry.secret.usageCount
                    )
                    actions.append(.duplicate(cloned, entry.value))
                    duplicated += 1
                }
            } else {
                actions.append(.insert(entry.secret, entry.value))
                imported += 1
            }
        }

        guard !actions.isEmpty else {
            return RestoreResult(
                imported: imported,
                overwritten: overwritten,
                skipped: skipped,
                duplicated: duplicated
            )
        }

        let stagedIDs = Set(actions.map(\.model.id))
        let lease = resolvedSecretStore.protectFromOrphanPurge(stagedIDs)
        defer { lease.end() }

        let overwrittenIDs: [UUID] = actions.compactMap { action in
            if case .overwrite(let model, _) = action { return model.id }
            return nil
        }
        // An unreadable prior value does not stop an explicit overwrite: a damaged local vault is
        // exactly when the backup is needed. It has nothing to put back, so a rollback leaves the
        // staged value in place instead of deleting the entry.
        let previousSnapshot = resolvedSecretStore.snapshotVaultValues(for: overwrittenIDs)

        var appliedActions: [PlannedAction] = []
        func rollbackValues() {
            for applied in appliedActions.reversed() {
                switch applied {
                case .overwrite(let model, let value):
                    if let previous = previousSnapshot.values[model.id] {
                        resolvedSecretStore.revertStagedValue(value, to: previous, for: model.id)
                    }
                case .insert(let model, _), .duplicate(let model, _):
                    _ = resolvedSecretStore.remove(for: model.id)
                }
            }
        }

        for action in actions {
            switch resolvedSecretStore.store(action.value, for: action.model.id) {
            case .success:
                appliedActions.append(action)
            case .failure:
                rollbackValues()
                throw VaultError.secretStoreWriteFailed
            }
        }

        let mutationResult = snippetStore.mutateGroups { groups in
            var document = SnippetDocument(groups: groups)
            for action in actions {
                switch action {
                case .overwrite(let model, _):
                    if let index = document.secrets.firstIndex(where: { $0.id == model.id }) {
                        document.secrets[index] = model
                    } else {
                        document.secrets.append(model)
                    }
                case .insert(let model, _), .duplicate(let model, _):
                    guard !document.secrets.contains(where: { $0.id == model.id }) else {
                        return false
                    }
                    document.secrets.append(model)
                }
            }
            groups = document.transactionGroups
            return true
        }

        switch mutationResult {
        case .saved, .unchanged:
            return RestoreResult(
                imported: imported,
                overwritten: overwritten,
                skipped: skipped,
                duplicated: duplicated
            )
        case .rejected, .refused:
            rollbackValues()
            throw VaultError.libraryCommitFailed
        }
    }

    // MARK: - Helpers

    private static func validateEntries(_ entries: [VaultEntry]) throws {
        var seenIDs = Set<UUID>()
        for entry in entries {
            guard !entry.value.isEmpty,
                  seenIDs.insert(entry.secret.id).inserted else {
                throw VaultError.invalidPayload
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
