import CryptoKit
import DevTypeSafety
import Foundation
import Security

/// Keychain-backed values for snippets marked `isSecret`.
///
/// The library file is plain JSON in Application Support. A password kept there is readable by
/// anything running as the user, ends up in Time Machine and in every export, and shows up in the
/// snippet editor over the user's shoulder. `SnippetModel.encode(to:)` therefore refuses to write
/// a secret's text at all — the value lives only here, keyed by the snippet's UUID, and is fetched
/// at the moment of use.
///
/// Scope of what this does and does not protect: the value is at rest in the login keychain, ACL'd
/// to this app, and never written to disk by DevType itself. It is *not* protected against a
/// process already running as the user with debugger rights, and it is on the pasteboard for as
/// long as the paste needs it. Those are the same limits every macOS password manager has.
public final class SecretStore {
    public static let shared = SecretStore()

    /// Legacy keychain service (§8.9). Items here were created by ad-hoc-signed builds; their
    /// `change_acl` ACL entry ended up empty, so the §8.10 partition heal is a silent no-op on
    /// them and every rebuild re-triggers the login-password dialog. Read for migration only.
    public static let service = "com.devtype.app.secret"

    /// Current keychain service (§8.10). Every item here was created by the cert-pinned
    /// identity, giving it a `change_acl` entry that identity matches — which is what makes the
    /// partition heal work and rebuilds silent. Distinct from anything the app might store
    /// later, so `purgeOrphans` can enumerate *only* snippet secrets and never delete an
    /// unrelated item.
    public static let serviceV2 = "com.devtype.app.secret.v2"

    /// Why a secret operation failed, in a form the UI can act on.
    ///
    /// `OSStatus` is kept because the difference between "user clicked Deny on the keychain
    /// prompt" (`errSecAuthFailed`) and "this build is not allowed to read the item"
    /// (`errSecMissingEntitlement`, after a signing-identity change) decides what to tell the user.
    public enum Failure: Error, Equatable {
        case keychain(OSStatus)
        case emptyValue

        public var status: OSStatus? {
            if case .keychain(let status) = self { return status }
            return nil
        }
    }

    /// Aggregate, value-free result of an orphan cleanup pass.
    ///
    /// Account names are deliberately absent: even UUID-only keychain accounts are stable
    /// identifiers that do not belong in diagnostics. Callers can surface and retry the count
    /// without learning which secret failed to delete.
    public struct PurgeSummary: Equatable {
        public let attempted: Int
        public let removed: Int
        public let failed: Int
        public let deferred: Int
        public var pending: Int { failed + deferred }

        public init(attempted: Int = 0, removed: Int = 0, failed: Int = 0, deferred: Int = 0) {
            self.attempted = attempted
            self.removed = removed
            self.failed = failed
            self.deferred = deferred
        }
    }

    /// Keeps a just-staged secret out of an orphan sweep until its library transaction either
    /// commits or compensates. The lease carries no value or account text and releases itself if
    /// a caller exits early.
    public final class OrphanPurgeLease {
        private let lock = NSLock()
        private var release: (() -> Void)?

        fileprivate init(release: @escaping () -> Void) {
            self.release = release
        }

        public func end() {
            lock.lock()
            let callback = release
            release = nil
            lock.unlock()
            callback?()
        }

        deinit { end() }
    }

    private let backing: SecretBackingStore
    private let orphanPurgeExecutionLock = NSLock()
    private let orphanProtectionCondition = NSCondition()
    private var orphanProtectionCounts: [UUID: Int] = [:]
    /// Exact IDs currently past the last reversible orphan decision. A lease for the same ID waits;
    /// leases for every unrelated ID continue immediately even if securityd stalls the delete.
    private var orphanDeletionsInFlight: Set<UUID> = []

    /// §8.11: the live store is file-first with the keychain reduced to one master-key item.
    /// Tests always inject a backing — the default touches the real keychain and filesystem.
    public init(backing: SecretBackingStore = ConsolidatedSecretBackingStore()) {
        self.backing = backing
    }

    // MARK: - Accounts

    /// The keychain account for a snippet. The UUID and nothing else: a trigger or title would
    /// put user-chosen text ("gmail password") into an attribute that is readable without
    /// unlocking the item.
    public static func account(for id: UUID) -> String { id.uuidString }

    public static func snippetID(forAccount account: String) -> UUID? { UUID(uuidString: account) }

    // MARK: - Operations

    /// Store (or replace) the secret for a snippet.
    ///
    /// An empty value is rejected rather than stored: "" is indistinguishable from "no secret" at
    /// every read site, and silently accepting it would produce a secret snippet that pastes
    /// nothing while looking configured.
    @discardableResult
    public func store(_ secret: String, for id: UUID) -> Result<Void, Failure> {
        guard !secret.isEmpty else { return .failure(.emptyValue) }
        // Install protection before waiting for a possibly stalled backing operation. An in-flight
        // same-ID orphan delete finishes first, then this later write deterministically wins.
        let lease = protectFromOrphanPurge(id)
        defer { lease.end() }
        let status = backing.set(secret, account: Self.account(for: id))
        return status == errSecSuccess ? .success(()) : .failure(.keychain(status))
    }

    /// Fetch the secret for a snippet, or `nil` when there is none / it cannot be read.
    ///
    /// Deliberately not `throws`: every caller is at the point of pasting, where the only useful
    /// distinction is "have a value" vs "do not". `SecretAccessDiagnostics` carries the detail
    /// for the diagnostic report.
    public func secret(for id: UUID) -> String? {
        return backing.value(account: Self.account(for: id))
    }

    /// Read a secret without ever waiting on the main thread.
    ///
    /// Returns `true` when `completion` has already run on this thread. An uncontended archive
    /// answers that way, so `secret(for:)` and this method agree before the caller returns.
    /// Returns `false` only when the caller is on the main thread and the archive lock is busy:
    /// that is not a missing secret and not a refusal. The read continues on the archive wait
    /// queue and `completion` runs later on the main queue. A deadline refusal and a secret that
    /// was read and is absent both arrive as `nil` after the wait, not before it.
    @discardableResult
    public func deliverSecret(for id: UUID, completion: @escaping (String?) -> Void) -> Bool {
        guard Thread.isMainThread, let archive = backing as? ConsolidatedSecretBackingStore else {
            completion(secret(for: id))
            return true
        }
        return archive.deliverValue(account: Self.account(for: id), completion: completion)
    }

    public func hasSecret(for id: UUID) -> Bool {
        return backing.contains(account: Self.account(for: id))
    }

    /// Holds the backing's value transaction across editor staging, metadata publication and
    /// compensation. Acquire orphan protection first; the body may call store/read/remove.
    /// False means exclusion was unavailable and the body did not run.
    public func performExclusiveTransaction(_ body: () -> Void) -> Bool {
        backing.performExclusiveTransaction(body)
    }

    /// Snippet IDs whose secrets still live in the legacy service (§8.10). Non-empty means the
    /// one-time migration flow should be offered before those secrets are copied.
    public func snippetIDsPendingMigration() -> Set<UUID> {
        Set(backing.accountsNeedingAuthorization().compactMap(Self.snippetID(forAccount:)))
    }

    /// How many keychain accounts — snippet or not — cannot be read without the one-time dialog.
    ///
    /// `snippetIDsPendingMigration()` maps accounts to snippet UUIDs, which silently drops every
    /// infrastructure account: above all the consolidated store's master key. `migrateLegacy`
    /// already repairs those (it walks `accountsNeedingAuthorization()`), but its only caller
    /// gates on the snippet-filtered set, so a master key whose ACL was re-partitioned by a
    /// rebuild had a repair the app could never reach — the same shape as the v2 items fixed in
    /// §8.10, one layer up. Preferences ▸ Advanced ▸ Repair Secret Storage uses this count to
    /// offer the pass explicitly.
    public func accountsNeedingAuthorizationCount() -> Int {
        backing.accountsNeedingAuthorization().count
    }

    /// Run the migration batch. See `KeychainSecretBackingStore.migrateLegacy` for the dialog
    /// contract: `allowInteraction: true` is the only way this app ever shows a keychain prompt.
    @discardableResult
    public func migrateLegacy(allowInteraction: Bool) -> SecretMigrationSummary {
        backing.migrateLegacy(allowInteraction: allowInteraction)
    }

    /// See `SecretBackingStore.keychainLocked` — tells "locked" apart from "missing".
    public func isKeychainLocked() -> Bool { backing.keychainLocked() }

    /// See `SecretBackingStore.requestKeychainUnlock` — explained-first dialog doorway.
    @discardableResult
    public func requestKeychainUnlock() -> Bool { backing.requestKeychainUnlock() }

    /// §8.11: sweep keychain-resident secrets into the encrypted archive. Silent by
    /// construction; the app calls it at launch, when v2 reads are known-good for the
    /// running identity — exactly the moment to move them.
    @discardableResult
    public func consolidateSecrets() -> SecretConsolidationSummary {
        backing.consolidateIntoFile()
    }

    /// One value-free line for the diagnostic report describing where secrets live.
    public func storageDescription() -> String { backing.storageDescription() }

    /// Current Vault Sync readiness, active Keychain tier, and archive key-epoch guard state.
    public func vaultSyncStatus() -> VaultSyncStatus { backing.vaultSyncStatus() }

    /// One value-free diagnostic line describing active Keychain tier, sync state, and key guard.
    public func vaultSyncDiagnosticLine() -> String { backing.vaultSyncDiagnosticLine() }

    /// Opt into iCloud Keychain master-key sync on provisioned Developer ID builds.
    @discardableResult
    public func enableVaultSync() -> VaultSyncMigrationResult { backing.enableVaultSync() }

    /// Disable iCloud Keychain master-key sync and keep the master key on the local Keychain tier.
    @discardableResult
    public func disableVaultSync() -> Bool { backing.disableVaultSync() }

    /// Explicitly reset the encrypted vault after a key mismatch or lost master key.
    /// Quarantines any unreadable/mismatched archive copy and clears the old master key.
    @discardableResult
    public func resetVault() -> Bool { backing.resetVault() }

    /// Protects a secret staged before its snippet-library write. Protection acquisition is
    /// serialized with purge candidate selection and deletion, closing both orderings of the
    /// race: a sweep either finishes before staging starts or observes the protected ID.
    public func protectFromOrphanPurge(_ id: UUID) -> OrphanPurgeLease {
        protectFromOrphanPurge([id])
    }

    /// Batch form used by a library commit. One brief lock acquisition protects the complete set,
    /// so a large secret library does not perform one synchronization round-trip per row.
    public func protectFromOrphanPurge(_ ids: Set<UUID>) -> OrphanPurgeLease {
        orphanProtectionCondition.lock()
        while !ids.isDisjoint(with: orphanDeletionsInFlight) {
            orphanProtectionCondition.wait()
        }
        return installOrphanProtectionLocked(for: ids)
    }

    /// Nonblocking batch form for callers that already hold a broader serialization lock.
    /// Waiting there for a same-ID securityd delete would indirectly stall unrelated mutations,
    /// so an intersecting in-flight claim is refused and the caller must fail the publication.
    func tryProtectFromOrphanPurge(_ ids: Set<UUID>) -> OrphanPurgeLease? {
        orphanProtectionCondition.lock()
        guard ids.isDisjoint(with: orphanDeletionsInFlight) else {
            orphanProtectionCondition.unlock()
            return nil
        }
        return installOrphanProtectionLocked(for: ids)
    }

    /// Requires `orphanProtectionCondition` to be locked. The returned lease owns the unlock so
    /// both blocking and fail-fast acquisition use exactly the same accounting path.
    private func installOrphanProtectionLocked(for ids: Set<UUID>) -> OrphanPurgeLease {
        for id in ids { orphanProtectionCounts[id, default: 0] += 1 }
        orphanProtectionCondition.unlock()
        return OrphanPurgeLease { [weak self] in
            guard let self else { return }
            self.orphanProtectionCondition.lock()
            for id in ids {
                let remaining = (self.orphanProtectionCounts[id] ?? 1) - 1
                if remaining > 0 {
                    self.orphanProtectionCounts[id] = remaining
                } else {
                    self.orphanProtectionCounts.removeValue(forKey: id)
                }
            }
            self.orphanProtectionCondition.unlock()
        }
    }

    @discardableResult
    public func remove(for id: UUID) -> Result<Void, Failure> {
        let lease = protectFromOrphanPurge(id)
        defer { lease.end() }
        let status = backing.delete(account: Self.account(for: id))
        // Deleting something that is not there is the desired end state, not an error.
        if status == errSecSuccess || status == errSecItemNotFound { return .success(()) }
        return .failure(.keychain(status))
    }

    /// Delete every stored secret whose snippet no longer exists.
    ///
    /// Without this, deleting a secret snippet leaves its password in the keychain forever — the
    /// user believes they removed it, and nothing in the UI would ever show them otherwise.
    /// Returns aggregate counts so a keychain refusal cannot masquerade as an empty sweep.
    @discardableResult
    public func purgeOrphans(keeping liveIDs: Set<UUID>) -> PurgeSummary {
        purgeOrphans(keepingLatest: { liveIDs })
    }

    /// Store-owned cleanup variant. Account enumeration can stall in securityd, so the caller's
    /// canonical live-ID projection is evaluated only after that scan and immediately before each
    /// irreversible delete.
    ///
    /// The check→delete window is closed without holding the snippet RMW lock: candidate selection
    /// and the per-ID in-flight claim are one condition-locked transition. Every library commit
    /// leases all live secret IDs before writing. A same-ID lease therefore either wins before the
    /// claim (and the delete is skipped) or waits until the delete finishes; unrelated leases and
    /// mutations never wait behind slow backing I/O. The provider must be value-free and must not
    /// call back into `SecretStore`.
    ///
    /// `mayDelete`, when given, is a policy check on an orphan's ID: false retains it silently
    /// (not deferred, not pending). It is asked at candidate selection and again inside the
    /// conditional delete, so a policy change between the two still wins.
    @discardableResult
    func purgeOrphans(keepingLatest latestLiveIDs: () -> Set<UUID>?,
                      confirmingLatest confirmedLiveIDs: (() -> Set<UUID>?)? = nil,
                      mayDelete: ((UUID) -> Bool)? = nil) -> PurgeSummary {
        orphanPurgeExecutionLock.lock()
        defer { orphanPurgeExecutionLock.unlock() }

        // Enumerate outside the protection condition. A slow metadata query must not prevent a newly
        // staged secret from installing its lease, and every candidate is re-evaluated below.
        let storedAccounts = backing.accounts()
        var removed = 0
        var failed = 0
        var attempted = 0
        var deferred = 0
        for account in storedAccounts.sorted() {
            guard let id = Self.snippetID(forAccount: account) else { continue }

            // This decision and claim publication are atomic with lease acquisition. Missing
            // canonical state is not an empty library: retain everything and retry later.
            orphanProtectionCondition.lock()
            guard let liveIDs = latestLiveIDs() else {
                orphanProtectionCondition.unlock()
                deferred += 1
                continue
            }
            guard !liveIDs.contains(id),
                  orphanProtectionCounts[id] == nil,
                  mayDelete?(id) ?? true else {
                orphanProtectionCondition.unlock()
                continue
            }
            orphanDeletionsInFlight.insert(id)
            orphanProtectionCondition.unlock()

            let status = backing.delete(account: account, if: {
                // The backing may have waited behind an editor's complete transaction.
                // Recheck after acquiring its lock, immediately before irreversible deletion.
                let current: Set<UUID>?
                if let confirmedLiveIDs { current = confirmedLiveIDs() }
                else { current = latestLiveIDs() }
                guard let current else { deferred += 1; return false }
                return !current.contains(id) && (mayDelete?(id) ?? true)
            })

            orphanProtectionCondition.lock()
            orphanDeletionsInFlight.remove(id)
            orphanProtectionCondition.broadcast()
            orphanProtectionCondition.unlock()

            guard let status else { continue }
            attempted += 1
            // A concurrent cleanup reaching the item first has already achieved the desired
            // state, so deletion remains idempotent.
            if status == errSecSuccess || status == errSecItemNotFound {
                removed += 1
            } else {
                failed += 1
            }
        }
        return PurgeSummary(attempted: attempted, removed: removed, failed: failed, deferred: deferred)
    }

    /// Pure policy: which stored accounts are orphans, given the live snippet IDs?
    ///
    /// Split out so the destructive half can be tested without a keychain, and so the rule is
    /// stated once: an account that does not parse as a UUID is *not* ours to delete, even though
    /// it sits under our service name. Deleting what we do not understand is how a bug in this
    /// function becomes someone's lost credential.
    public static func orphanAccounts(stored: Set<String>, liveIDs: Set<UUID>) -> Set<String> {
        let live = Set(liveIDs.map(account(for:)))
        return stored.filter { candidate in
            guard snippetID(forAccount: candidate) != nil else { return false }
            return !live.contains(candidate)
        }
    }
}

// MARK: - Backing store

/// The three keychain operations `SecretStore` needs, behind a protocol so the tests never touch
/// the real keychain — which prompts, depends on the signing identity, and would leave items
/// behind on the developer's machine.
public protocol SecretBackingStore: AnyObject {
    func performExclusiveTransaction(_ body: () -> Void) -> Bool
    func set(_ value: String, account: String) -> OSStatus
    func value(account: String) -> String?
    func contains(account: String) -> Bool
    func delete(account: String) -> OSStatus
    /// Backings with deletion exclusion evaluate the predicate inside that same exclusion.
    /// Nil means retained without attempting a delete; an unavailable lock remains an error.
    func delete(account: String, if shouldDelete: () -> Bool) -> OSStatus?
    func accounts() -> Set<String>
    /// Legacy-service accounts that still need migrating (empty for stores with no legacy tier).
    func legacyAccountsPendingMigration() -> [String]
    /// Accounts that need the one-time password dialog, in either epoch.
    func accountsNeedingAuthorization() -> [String]
    /// Move every legacy item to the current service. `allowInteraction` is the ONE switch in
    /// this API that may put a system dialog on screen — callers own the moment it flips.
    func migrateLegacy(allowInteraction: Bool) -> SecretMigrationSummary
    /// Is the backing keychain currently locked? A locked keychain fails every decrypt while
    /// metadata queries keep working, which without this check masquerades as "no secret".
    func keychainLocked() -> Bool
    /// Ask the system to unlock — may show the system unlock dialog, so callers explain first.
    func requestKeychainUnlock() -> Bool
    /// §8.11: move keychain-resident secrets into the encrypted archive. Silent; safe to call
    /// every launch (no-op once everything is consolidated).
    func consolidateIntoFile() -> SecretConsolidationSummary
    /// One value-free line for the diagnostic report describing where secrets live.
    func storageDescription() -> String
    /// Current Vault Sync readiness, active Keychain tier, and archive key-epoch status.
    func vaultSyncStatus() -> VaultSyncStatus
    /// One value-free diagnostic line for `DiagnosticReport.captureSecretLines`.
    func vaultSyncDiagnosticLine() -> String
    /// Opt into iCloud Keychain master-key sync (provisioned builds only).
    func enableVaultSync() -> VaultSyncMigrationResult
    /// Opt out of iCloud Keychain master-key sync, keeping local Keychain storage.
    func disableVaultSync() -> Bool
    /// Explicitly quarantine any mismatched/unreadable archive and clear the master key.
    func resetVault() -> Bool
}

extension SecretBackingStore {
    /// Unknown backings must explicitly opt into this stronger contract, never run unlocked.
    public func performExclusiveTransaction(_ body: () -> Void) -> Bool { false }
    public func delete(account: String, if shouldDelete: () -> Bool) -> OSStatus? {
        guard shouldDelete() else { return nil }
        return delete(account: account)
    }
    /// Stores without a legacy tier (the in-memory test double) have nothing to migrate.
    public func legacyAccountsPendingMigration() -> [String] { [] }
    public func accountsNeedingAuthorization() -> [String] { [] }
    public func migrateLegacy(allowInteraction: Bool) -> SecretMigrationSummary {
        SecretMigrationSummary()
    }
    /// An in-memory store has no lock to be behind.
    public func keychainLocked() -> Bool { false }
    public func requestKeychainUnlock() -> Bool { true }
    /// Nothing to consolidate in a store without a keychain tier.
    public func consolidateIntoFile() -> SecretConsolidationSummary { SecretConsolidationSummary() }
    public func storageDescription() -> String { "in-memory" }
    public func vaultSyncStatus() -> VaultSyncStatus {
        VaultSyncStatus(
            tier: .localFileKeychain,
            readiness: .unavailableUnprovisioned,
            keyEpochStatus: .empty,
            isSyncEnabled: false
        )
    }
    public func vaultSyncDiagnosticLine() -> String {
        let status = vaultSyncStatus()
        return "tier: \(status.tier.rawValue), sync: \(status.syncDiagnosticLabel), key-fingerprint: \(status.keyEpochStatus.diagnosticLabel)"
    }
    public func enableVaultSync() -> VaultSyncMigrationResult { .unavailable(.unavailableUnprovisioned) }
    public func disableVaultSync() -> Bool { true }
    public func resetVault() -> Bool { false }
}

// MARK: - Dual-tier Keychain & Vault Sync

/// Active Keychain tier backing `com.devtype.masterkey`.
public enum SecretKeychainTier: String, Equatable {
    /// File-based login Keychain (`ThisDeviceOnly`). Always available, including self-signed builds.
    case localFileKeychain = "local-keychain"
    /// macOS Data Protection Keychain with iCloud Keychain sync (`kSecUseDataProtectionKeychain`
    /// + `kSecAttrSynchronizable`). Available only on provisioned Developer ID builds with opt-in.
    case iCloudDataProtection = "icloud-data-protection"
}

/// Whether the running build can use iCloud Keychain via the Data Protection Keychain.
public enum VaultSyncReadiness: Equatable {
    case enabled
    case availableNotEnabled
    case unavailableUnprovisioned
    case unavailableRuntime(OSStatus)
}

/// Relationship between the active master key and the on-disk `secrets.enc` archive.
public enum ArchiveKeyEpochStatus: Equatable {
    case empty
    case matched
    case legacyUntagged
    case missingKeyWithSealedEntries
    case keyFingerprintMismatch
    case unreadableArchive

    public var diagnosticLabel: String {
        switch self {
        case .empty: return "empty"
        case .matched: return "matched"
        case .legacyUntagged: return "legacy-v1"
        case .missingKeyWithSealedEntries: return "missing-key"
        case .keyFingerprintMismatch: return "MISMATCH"
        case .unreadableArchive: return "unavailable"
        }
    }

    public var isWarning: Bool {
        switch self {
        case .missingKeyWithSealedEntries, .keyFingerprintMismatch, .unreadableArchive:
            return true
        case .empty, .matched, .legacyUntagged:
            return false
        }
    }
}

/// Snapshot of Vault Sync and Key-Epoch Guard state for UI and diagnostics.
public struct VaultSyncStatus: Equatable {
    public let tier: SecretKeychainTier
    public let readiness: VaultSyncReadiness
    public let keyEpochStatus: ArchiveKeyEpochStatus
    public let isSyncEnabled: Bool

    public var isKeyGuardActive: Bool { true }

    public var syncDiagnosticLabel: String {
        switch readiness {
        case .enabled: return "enabled"
        case .availableNotEnabled: return "disabled"
        case .unavailableUnprovisioned: return "unavailable (unprovisioned)"
        case .unavailableRuntime(let status): return "unavailable (\(status))"
        }
    }

    public init(
        tier: SecretKeychainTier,
        readiness: VaultSyncReadiness,
        keyEpochStatus: ArchiveKeyEpochStatus,
        isSyncEnabled: Bool
    ) {
        self.tier = tier
        self.readiness = readiness
        self.keyEpochStatus = keyEpochStatus
        self.isSyncEnabled = isSyncEnabled
    }
}

/// Outcome of opting into iCloud Keychain Vault Sync.
public enum VaultSyncMigrationResult: Equatable {
    case migratedToICloud
    case alreadySynced
    case unavailable(VaultSyncReadiness)
    case failed(OSStatus)
}

/// Data Protection Keychain seam for `com.devtype.masterkey` synchronization.
/// Abstracted behind a protocol so unit tests can verify opt-in migration and rollback
/// without requiring an Apple provisioning profile.
public protocol MasterKeySyncBacking: AnyObject {
    /// True only when the running binary carries a provisioned `keychain-access-groups`
    /// entitlement for the Data Protection Keychain. Always false on self-signed builds.
    var isAvailable: Bool { get }
    func readSynchronizableMasterKey(account: String) -> (status: OSStatus, value: String?)
    func writeSynchronizableMasterKey(_ value: String, account: String) -> OSStatus
    func deleteSynchronizableMasterKey(account: String) -> OSStatus
}

/// Live macOS Data Protection Keychain master-key provider (`kSecUseDataProtectionKeychain`
/// + `kSecAttrSynchronizable`). Guards every call behind a runtime entitlement check so
/// self-signed local builds never touch the Data Protection Keychain or risk AMFI SIGKILL.
public final class DataProtectionKeychainMasterKeyBacking: MasterKeySyncBacking {
    private static let vaultAccessGroupSuffix = "com.devtype.app.vault"
    private let entitlementChecker: () -> Bool

    public init(entitlementChecker: (() -> Bool)? = nil) {
        self.entitlementChecker = entitlementChecker ?? Self.hasProvisionedKeychainAccessGroup
    }

    public var isAvailable: Bool {
        entitlementChecker()
    }

    public static func hasProvisionedKeychainAccessGroup() -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil)
        guard let groups = value as? [String] else { return false }
        return groups.contains { group in
            group == vaultAccessGroupSuffix || group.hasSuffix(".\(vaultAccessGroupSuffix)")
        }
    }

    private func syncQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: SecretStore.serviceV2,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: true
        ]
    }

    public func readSynchronizableMasterKey(account: String) -> (status: OSStatus, value: String?) {
        guard isAvailable else { return (errSecMissingEntitlement, nil) }
        var query = syncQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let decoded = String(data: data, encoding: .utf8) else {
            return (status, nil)
        }
        return (status, decoded)
    }

    public func writeSynchronizableMasterKey(_ value: String, account: String) -> OSStatus {
        guard isAvailable else { return errSecMissingEntitlement }
        guard let data = value.data(using: .utf8) else { return errSecParam }
        let query = syncQuery(account: account)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrDescription as String: KeychainPartitionPolicy.liveDescription,
            kSecAttrComment as String: KeychainPartitionPolicy.healComment
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus != errSecItemNotFound { return updateStatus }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrDescription as String] = KeychainPartitionPolicy.liveDescription
        insert[kSecAttrComment as String] = KeychainPartitionPolicy.healComment
        // Synchronizable items require a non-ThisDeviceOnly accessibility class.
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
        return SecItemAdd(insert as CFDictionary, nil)
    }

    public func deleteSynchronizableMasterKey(account: String) -> OSStatus {
        guard isAvailable else { return errSecMissingEntitlement }
        return SecItemDelete(syncQuery(account: account) as CFDictionary)
    }
}

/// What one consolidation pass achieved. `remaining` counts keychain-resident secrets that
/// could not be moved yet (unreadable silently, no usable master key, or archive lock unavailable).
public struct SecretConsolidationSummary: Equatable {
    public var moved: Int
    public var remaining: Int
    public var failed: Int

    public init(moved: Int = 0, remaining: Int = 0, failed: Int = 0) {
        self.moved = moved
        self.remaining = remaining
        self.failed = failed
    }
}

// MARK: - Partition policy (§8.10)

/// Why the file-based keychain asks for the login password after every rebuild, and what this
/// app does about it. Established empirically on this machine (macOS 27, 2026-08-08), because
/// TN3137 documents only that the file-based access model "is completely different" — the
/// partition mechanics below appear in no Apple document we could find.
///
/// Since macOS 10.12, reading a file-based item requires passing **two** checks:
///
/// 1. The ACL application entry — for this app, cert-pinned:
///    `identifier "com.devtype.app" and certificate root = H"…"`. Stable across rebuilds.
/// 2. The **partition list** (`partition_id` ACL entry). For apps signed by an Apple-issued
///    certificate this records `teamid:…`, which is stable. For a self-signed certificate
///    macOS falls back to recording the per-build `cdhash:…` — so the check breaks on every
///    rebuild, and "Always Allow" (which edits this list, hence the password field in that
///    dialog) authorizes one build only.
///
/// The measured escape: a **metadata-only `SecItemUpdate`** by an app that matches check 1
/// appends the caller's partition to the list — silently, and without touching the value. An
/// app that fails check 1 can vandalize the value (the `encrypt` entry is open) but its
/// partition never grants a read, so healing is gated by the certificate exactly like the read
/// itself. `KeychainSecretBackingStore.value` heals and retries before it ever lets the system
/// put a password dialog on screen.
///
/// Deletion has no such escape: `SecItemDelete` is owner-checked against the *creating build*
/// (`errSecInvalidOwnerEdit` from any other, even after a heal), so cross-build deletes destroy
/// the value in place and leave a marked husk instead — see `tombstoneDescription`.
public enum KeychainPartitionPolicy {
    /// `kSecAttrComment` written by the heal update. The write is what heals; the text is
    /// honest labeling for anyone inspecting the item in Keychain Access.
    public static let healComment = "Managed by DevType"

    /// `kSecAttrDescription` ("Kind" in Keychain Access) for a live secret.
    public static let liveDescription = "DevType secret"

    /// `kSecAttrDescription` marking an item whose value was destroyed because the item itself
    /// could not be deleted (owner build gone). Husks are invisible to every API here.
    public static let tombstoneDescription = "DevType retired secret"

    /// What a tombstoned item's value is overwritten with. Non-empty on purpose:
    /// `SecItemUpdate` silently ignores an empty `kSecValueData`, leaving the secret intact —
    /// measured, not guessed.
    public static let tombstoneValue = "retired"

    public static func isTombstone(description: String?) -> Bool {
        description == tombstoneDescription
    }
}

/// Which keychain service to try, in what order, and when a legacy hit must move (§8.10).
///
/// The split exists because the legacy items are *incurable in place*: their `change_acl` ACL
/// entry lists no applications (a leftover of ad-hoc creation plus Always-Allow surgery), so
/// the partition heal that keeps current-epoch items silent can never take effect on them —
/// measured on the real items: no comment written, no partition appended, dialog back on the
/// next build. The only fix is a fresh item created by the stable cert identity, which is
/// exactly what migration does the first time a legacy value is successfully read (one last
/// system dialog) or re-saved in the editor (no dialog at all).
public enum SecretServiceEpoch: CaseIterable, Equatable {
    case current
    case legacy

    public var service: String {
        switch self {
        case .current: return SecretStore.serviceV2
        case .legacy: return SecretStore.service
        }
    }

    /// Short name for the diagnostics trail.
    public var trailName: String {
        switch self {
        case .current: return "v2"
        case .legacy: return "legacy"
        }
    }

    /// Current first: once an account is migrated, the legacy husk must never shadow it.
    public static let readOrder: [SecretServiceEpoch] = [.current, .legacy]

    /// A value read out of the legacy service moves to the current one immediately — that
    /// read may have cost the user a password dialog, and migrating is what makes it the last.
    public static func shouldMigrate(from epoch: SecretServiceEpoch, readSucceeded: Bool) -> Bool {
        epoch == .legacy && readSucceeded
    }
}

/// The read sequence as a pure state machine, so the retry logic is table-testable without a
/// keychain. Phases: a silent attempt, a silent attempt after healing, and a final attempt with
/// the system password dialog allowed (the legitimate fallback when the signing identity itself
/// changed — Always Allow then re-pins the ACL entry and later builds heal silently again).
public enum KeychainReadPlan {
    public enum Phase: Equatable { case silent, healed, interactive }
    public enum Step: Equatable {
        /// Value in hand; stop.
        case succeed
        /// No value to be had; stop.
        case fail
        /// Metadata-touch the item to re-partition it, then retry silently.
        case heal
        /// Allow the system password dialog and retry once.
        case askUser
    }

    public static func step(after status: OSStatus, phase: Phase) -> Step {
        if status == errSecSuccess { return .succeed }
        // Absent is absent — no amount of healing or prompting invents an item.
        if status == errSecItemNotFound { return .fail }
        switch phase {
        case .silent: return .heal
        case .healed: return .askUser
        case .interactive: return .fail
        }
    }
}

/// How the most recent keychain read went — the one fact the diagnostic report needs to tell
/// "policy bug" apart from "user has no enrolled finger" apart from "keychain said no".
/// Never carries an account, a title, or a value.
public enum SecretReadOutcome: Equatable {
    case none
    case ok
    case healed
    case granted
    case failed(OSStatus)

    public var label: String {
        switch self {
        case .none: return "no reads this run"
        case .ok: return "ok"
        case .healed: return "ok (healed partition after rebuild)"
        case .granted: return "ok (user granted via password dialog)"
        case .failed(let status): return "failed (\(status))"
        }
    }
}

/// Read recorder plus a step trail, kept apart from `SecretBackingStore` so the protocol (and
/// its in-memory test double) stays three operations wide.
///
/// The trail is what turns "it prompted again" into a diagnosis: every fetch, heal, migration
/// copy and destroy appends one line with its `OSStatus`. Accounts are aliased (`item A`,
/// `item B`, …) in first-seen order — the report must never carry a real account, because the
/// account is the snippet's UUID and the report is pasted into chat windows.
public final class SecretAccessDiagnostics {
    public static let shared = SecretAccessDiagnostics()
    /// Enough for several full read/migrate cycles; old steps fall off the front.
    public static let trailCapacity = 48

    private let lock = UnfairLock()
    private var last: SecretReadOutcome = .none
    private var retrievalSucceeded: Bool?
    private var steps: [String] = []
    private var aliases: [String: String] = [:]

    public init() {}

    public func record(_ outcome: SecretReadOutcome) {
        lock.lock(); defer { lock.unlock() }
        last = outcome
    }

    public func lastRead() -> SecretReadOutcome {
        lock.lock(); defer { lock.unlock() }
        return last
    }

    /// The requested secret's result, independently of later infrastructure probes.
    public func recordRetrieval(succeeded: Bool) {
        lock.lock(); defer { lock.unlock() }
        retrievalSucceeded = succeeded
    }

    public func lastRetrievalSucceeded() -> Bool? {
        lock.lock(); defer { lock.unlock() }
        return retrievalSucceeded
    }

    /// Append one value-free step, e.g. `note("legacy fetch", -25293, account: account)`.
    public func note(_ step: String, _ status: OSStatus? = nil, account: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        var line = step
        if let account { line = "\(alias(for: account)): \(line)" }
        if let status { line += " → \(status)" }
        steps.append(line)
        if steps.count > Self.trailCapacity {
            steps.removeFirst(steps.count - Self.trailCapacity)
        }
    }

    public func trail() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return steps
    }

    /// Stable within a run, meaningless outside it. Alias assignment is first-seen order.
    private func alias(for account: String) -> String {
        if let existing = aliases[account] { return existing }
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let index = aliases.count
        let name = index < letters.count
            ? "item \(letters[letters.index(letters.startIndex, offsetBy: index)])"
            : "item #\(index + 1)"
        aliases[account] = name
        return name
    }
}

/// What one migration pass achieved. `needsUser` is the count of legacy items that could not
/// be read silently and were skipped because the pass was not allowed to show dialogs.
public struct SecretMigrationSummary: Equatable {
    public var migrated: Int
    public var needsUser: Int
    public var failed: Int

    public init(migrated: Int = 0, needsUser: Int = 0, failed: Int = 0) {
        self.migrated = migrated
        self.needsUser = needsUser
        self.failed = failed
    }
}

/// Login-keychain generic passwords.
///
/// Deliberately *not* the data-protection keychain (`kSecUseDataProtectionKeychain`): per
/// TN3137 its access groups "must be authorized by a provisioning profile", and a self-signed
/// bundle cannot carry one — a probe binary claiming the entitlement is killed outright
/// (SIGKILL from AMFI). The file-based keychain ACLs the item to this app's code signature,
/// which `Scripts/signing-identity.sh` keeps cert-pinned; the per-rebuild partition problem
/// that signature cannot solve is handled by `KeychainPartitionPolicy` healing. That heal is
/// a no-op when the build is signed by an Apple-issued certificate, whose partition is
/// `teamid:` and therefore already stable — it only earns its keep on the self-signed path.
public final class KeychainSecretBackingStore: SecretBackingStore {
    private let lock = UnfairLock()
    private let diagnostics: SecretAccessDiagnostics

    /// Accounts whose last silent read ended in `.needsUser` — the item is there and this
    /// identity cannot decrypt it without the system password dialog.
    ///
    /// Observed rather than probed: knowing this costs a keychain round trip per item, and the
    /// only honest moment to learn it is a read that has already failed. Without it a v2 item
    /// whose ACL was re-partitioned is a dead end — `value` cannot prompt, the repair pass only
    /// looked at the legacy service, and the user is told "no secret stored" about a secret
    /// that is stored and one dialog away.
    private var authorizationNeeded: Set<String> = []

    public init(diagnostics: SecretAccessDiagnostics = .shared) {
        self.diagnostics = diagnostics
    }

    private func baseQuery(service: String, account: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        return query
    }

    /// Run `body` with keychain UI suppressed, restoring the previous state after. Suppression
    /// is what turns "partition mismatch" into a status we can heal instead of a password
    /// dialog the user has to read.
    private func withoutKeychainUI<T>(_ body: () -> T) -> T {
        // Pre-seeded `true`: `DTKeychainGetUserInteractionAllowed` leaves it untouched when the
        // read fails, and restoring "allowed" is the safe direction — suppression is
        // process-wide, so leaking it would silence a prompt some other code path wanted.
        var previous: DarwinBoolean = true
        _ = DTKeychainGetUserInteractionAllowed(&previous)
        _ = DTKeychainSetUserInteractionAllowed(false)
        defer { _ = DTKeychainSetUserInteractionAllowed(previous.boolValue) }
        return body()
    }

    /// One query answering everything about an item: status, value, and whether it is a husk.
    private func fetch(service: String, account: String) -> (status: OSStatus, value: String?, tombstone: Bool) {
        var query = baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let attrs = item as? [String: Any] else {
            return (status, nil, false)
        }
        let tombstone = KeychainPartitionPolicy.isTombstone(
            description: attrs[kSecAttrDescription as String] as? String
        )
        let value = (attrs[kSecValueData as String] as? Data)
            .flatMap { String(data: $0, encoding: .utf8) }
        return (status, value, tombstone)
    }

    /// The metadata-only update that re-partitions the item to this build. Gated by the item's
    /// cert-pinned ACL entries, so only code signed like this app gains anything from it.
    private func healPartition(service: String, account: String) {
        let touch: [String: Any] = [kSecAttrComment as String: KeychainPartitionPolicy.healComment]
        _ = SecItemUpdate(baseQuery(service: service, account: account) as CFDictionary, touch as CFDictionary)
    }

    /// Write a live value into one service. Update first: SecItemAdd on an existing account
    /// returns errSecDuplicateItem, and the delete-then-add alternative loses the value if the
    /// process dies between the two. A value update also re-partitions the item to this build
    /// (measured) and resurrects a tombstoned husk — hence the explicit live description.
    private func write(_ data: Data, service: String, account: String) -> OSStatus {
        let query = baseQuery(service: service, account: account)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrDescription as String: KeychainPartitionPolicy.liveDescription,
            kSecAttrComment as String: KeychainPartitionPolicy.healComment,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus != errSecItemNotFound { return updateStatus }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrDescription as String] = KeychainPartitionPolicy.liveDescription
        insert[kSecAttrComment as String] = KeychainPartitionPolicy.healComment
        // This device only, and only while unlocked: a password snippet has no business
        // travelling to another Mac in a keychain sync or sitting readable in a backup.
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(insert as CFDictionary, nil)
    }

    /// Best-effort destruction of one service's item: delete when this build may (creator
    /// only — measured), otherwise overwrite the value in place and mark the husk. Every read
    /// surface here treats the marker as "absent".
    private func destroy(service: String, account: String) -> OSStatus {
        let status = SecItemDelete(baseQuery(service: service, account: account) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound { return status }

        let tomb: [String: Any] = [
            kSecValueData as String: Data(KeychainPartitionPolicy.tombstoneValue.utf8),
            kSecAttrDescription as String: KeychainPartitionPolicy.tombstoneDescription,
        ]
        let tombStatus = SecItemUpdate(
            baseQuery(service: service, account: account) as CFDictionary,
            tomb as CFDictionary
        )
        // The secret is gone either way the caller cares about; report the destroy result.
        return tombStatus == errSecSuccess ? errSecSuccess : status
    }

    public func set(_ value: String, account: String) -> OSStatus {
        guard let data = value.data(using: .utf8) else { return errSecParam }
        lock.lock(); defer { lock.unlock() }
        return withoutKeychainUI {
            let status = write(data, service: SecretStore.serviceV2, account: account)
            // A save is also a free migration: the plaintext is in hand, so the incurable
            // legacy copy can be destroyed without ever showing a dialog.
            if status == errSecSuccess {
                _ = destroy(service: SecretStore.service, account: account)
                // The value update re-partitions the item to this build, so whatever made the
                // old copy unreadable no longer applies.
                authorizationNeeded.remove(account)
            }
            return status
        }
    }

    private enum ReadResult {
        case absent
        case value(String?, SecretReadOutcome)
        /// Carries the status the keychain actually returned. The report used to synthesize
        /// `errSecInteractionNotAllowed` here, which named the *policy* ("we refuse to
        /// prompt") over the *cause* — so a re-partitioned ACL (`errSecAuthFailed`, fixed by
        /// the authorization pass) was indistinguishable from a locked keychain in the one
        /// line a bug report shows.
        case needsUser(OSStatus)
        case failed(OSStatus)
    }

    /// The silent read against one service: a fetch, then heal-and-retry. **Never** shows a
    /// dialog — a read that cannot complete silently reports `.needsUser` and it is the
    /// migration flow's job (and no one else's) to decide when the user sees a prompt.
    private func readSilently(epoch: SecretServiceEpoch, account: String) -> ReadResult {
        let service = epoch.service
        return withoutKeychainUI {
            var result = fetch(service: service, account: account)
            diagnostics.note("\(epoch.trailName) fetch", result.status, account: account)
            var phase = KeychainReadPlan.Phase.silent
            if KeychainReadPlan.step(after: result.status, phase: phase) == .heal {
                healPartition(service: service, account: account)
                phase = .healed
                result = fetch(service: service, account: account)
                diagnostics.note("\(epoch.trailName) fetch after heal", result.status, account: account)
            }
            switch KeychainReadPlan.step(after: result.status, phase: phase) {
            case .succeed:
                authorizationNeeded.remove(account)
                // A husk reads as "no secret", never as its placeholder value.
                if result.tombstone { return .absent }
                return .value(result.value, phase == .silent ? .ok : .healed)
            case .fail:
                authorizationNeeded.remove(account)
                // Absent is not a failure worth reporting; anything else is.
                if result.status == errSecItemNotFound { return .absent }
                return .failed(result.status)
            case .askUser, .heal:
                // A locked keychain reaches here too, and its fix is "unlock", not "authorize".
                // Recording it would route the user into the wrong flow, so leave the lock to
                // the lock diagnosis — it is transient and re-read on the next attempt.
                if !keychainLocked() { authorizationNeeded.insert(account) }
                return .needsUser(result.status)
            }
        }
    }

    /// Copy one just-read legacy value into the current service, then destroy the source.
    /// Destroy only once the copy definitely exists — a failed copy leaves the original alone.
    private func migrate(_ value: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        _ = withoutKeychainUI {
            let copied = write(data, service: SecretStore.serviceV2, account: account)
            diagnostics.note("migrate copy", copied, account: account)
            if copied == errSecSuccess {
                let destroyed = destroy(service: SecretStore.service, account: account)
                diagnostics.note("migrate destroy legacy", destroyed, account: account)
            }
            return copied
        }
    }

    public func value(account: String) -> String? {
        lock.lock(); defer { lock.unlock() }

        for epoch in SecretServiceEpoch.readOrder {
            switch readSilently(epoch: epoch, account: account) {
            case .absent:
                continue
            case .value(let value, let outcome):
                if SecretServiceEpoch.shouldMigrate(from: epoch, readSucceeded: value != nil),
                   let value {
                    migrate(value, account: account)
                }
                diagnostics.record(outcome)
                return value
            case .needsUser(let status):
                // Structurally incapable of prompting: the answer here is "run the repair
                // pass", reported through `accountsNeedingAuthorization`, never a dialog in
                // the middle of an ordinary copy. Report the keychain's own status, not the
                // policy — the cause is what a diagnosis needs.
                diagnostics.record(.failed(status))
                return nil
            case .failed(let status):
                diagnostics.record(.failed(status))
                return nil
            }
        }
        return nil
    }

    /// Legacy accounts that still hold a live item. Metadata-only, silent, cheap.
    public func legacyAccountsPendingMigration() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return withoutKeychainUI { legacyAccountsLocked() }
    }

    /// Every account that cannot be read without the one-time system password dialog —
    /// pre-§8.10 items *and* current-epoch items whose ACL was re-partitioned (a rebuild
    /// under a development certificate does this, measured). Both are repaired by the same
    /// pass; the epoch only decides which service the dialog fetch reads from.
    public func accountsNeedingAuthorization() -> [String] {
        lock.lock(); defer { lock.unlock() }
        let legacy = withoutKeychainUI { legacyAccountsLocked() }
        return Array(Set(legacy).union(authorizationNeeded)).sorted()
    }

    private func legacyAccountsLocked() -> [String] {
        var query = baseQuery(service: SecretStore.service, account: nil)
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let entries = items as? [[String: Any]] else {
            return []
        }
        return entries.compactMap { entry -> String? in
            guard !KeychainPartitionPolicy.isTombstone(
                description: entry[kSecAttrDescription as String] as? String
            ) else { return nil }
            return entry[kSecAttrAccount as String] as? String
        }.sorted()
    }

    /// Locked means every decrypt fails while metadata succeeds — the state that used to be
    /// misreported as "no secret stored". Users enable auto-lock in Keychain Access ("lock
    /// after N minutes", "lock when sleeping"); DevType must diagnose it, not deny the secret.
    public func keychainLocked() -> Bool {
        var status = SecKeychainStatus(0)
        guard DTKeychainGetDefaultStatus(&status) == errSecSuccess else {
            // No default keychain at all — not a lock problem; let reads speak for themselves.
            return false
        }
        return status & SecKeychainStatus(kSecUnlockStateStatus) == 0
    }

    /// The system unlock prompt — the login password dialog macOS itself owns. Reached only
    /// through UI that told the user why (same doorway rule as migration).
    public func requestKeychainUnlock() -> Bool {
        let status = DTKeychainUnlockDefault()
        diagnostics.note("keychain unlock request", status)
        return status == errSecSuccess
    }

    /// The one-shot batch that repairs every secret needing the system password dialog. Tries
    /// each item silently first (heal included); only with `allowInteraction` — granted by the
    /// UI *after telling the user how many dialogs to expect* — does it fall through to the
    /// system prompt, one item at a time. This function is the only interactive keychain path
    /// in the app.
    ///
    /// Covers both epochs. It used to walk the legacy service only, which left a v2 item with
    /// a re-partitioned ACL permanently unreadable: the silent read knew a dialog would fix it
    /// and nothing in the app could ever show one.
    public func migrateLegacy(allowInteraction: Bool) -> SecretMigrationSummary {
        lock.lock(); defer { lock.unlock() }
        var summary = SecretMigrationSummary()

        let legacyAccounts = Set(withoutKeychainUI { legacyAccountsLocked() })
        let accounts = Array(legacyAccounts.union(authorizationNeeded)).sorted()

        for account in accounts {
            // A legacy husk is the migration case; anything else is a current-epoch repair.
            let epoch: SecretServiceEpoch = legacyAccounts.contains(account) ? .legacy : .current
            switch readSilently(epoch: epoch, account: account) {
            case .value(let value, _):
                guard let value else { summary.failed += 1; continue }
                migrate(value, account: account)
                summary.migrated += 1
                continue
            case .absent:
                continue
            case .failed:
                summary.failed += 1
                continue
            case .needsUser:
                guard allowInteraction else {
                    summary.needsUser += 1
                    continue
                }
            }

            // The system password dialog, deliberately: the user was told it was coming.
            // Answering it is the last time — `migrate` writes the value into the current
            // service, and that value update re-partitions the item to this build, so the
            // next read succeeds silently whichever epoch it came from.
            let final = fetch(service: epoch.service, account: account)
            diagnostics.note("\(epoch.trailName) fetch with dialog", final.status, account: account)
            if final.status == errSecSuccess, !final.tombstone, let value = final.value {
                migrate(value, account: account)
                authorizationNeeded.remove(account)
                summary.migrated += 1
            } else if final.status == errSecUserCanceled {
                summary.needsUser += 1
            } else {
                summary.failed += 1
            }
        }
        diagnostics.note(
            "migration pass: \(summary.migrated) migrated, \(summary.needsUser) pending, \(summary.failed) failed"
        )
        return summary
    }

    public func contains(account: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return withoutKeychainUI {
            for epoch in SecretServiceEpoch.readOrder {
                var query = baseQuery(service: epoch.service, account: account)
                query[kSecReturnAttributes as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitOne
                var item: CFTypeRef?
                guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                      let attrs = item as? [String: Any] else {
                    continue
                }
                if !KeychainPartitionPolicy.isTombstone(
                    description: attrs[kSecAttrDescription as String] as? String
                ) { return true }
            }
            return false
        }
    }

    public func delete(account: String) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        return withoutKeychainUI {
            let current = destroy(service: SecretStore.serviceV2, account: account)
            let legacy = destroy(service: SecretStore.service, account: account)
            // "Not found in either" is the caller's success case (idempotent remove); a real
            // failure in either service is worth surfacing.
            if current == errSecSuccess || legacy == errSecSuccess { return errSecSuccess }
            return current == errSecItemNotFound ? legacy : current
        }
    }

    public func accounts() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return withoutKeychainUI {
            var found: Set<String> = []
            for epoch in SecretServiceEpoch.readOrder {
                var query = baseQuery(service: epoch.service, account: nil)
                query[kSecReturnAttributes as String] = true
                query[kSecMatchLimit as String] = kSecMatchLimitAll

                var items: CFTypeRef?
                guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
                      let entries = items as? [[String: Any]] else {
                    continue
                }
                for entry in entries {
                    guard !KeychainPartitionPolicy.isTombstone(
                        description: entry[kSecAttrDescription as String] as? String
                    ), let account = entry[kSecAttrAccount as String] as? String else { continue }
                    found.insert(account)
                }
            }
            return found
        }
    }
}

// MARK: - Encrypted archive (§8.11)

/// The sealing/opening codec for the secrets archive, split from all I/O so every byte-level
/// property is testable without a file or a keychain.
///
/// Why an archive at all: with one keychain item *per secret*, every secret carries its own
/// ACL and partition destiny — and securityd's file-keychain behaviour proved erratic enough
/// (§8.10: a heal that landed on one item and skipped its twin) that "should never prompt" was
/// not "cannot". With the values AES-GCM-sealed in a file DevType owns and only a single
/// random master key in the keychain, the entire dialog surface is one item, and reads after
/// the first per launch touch no keychain at all.
public enum EncryptedSecretArchive {
    public static let legacyVersion = 1
    public static let version = 2

    /// One sealed secret entry paired with its revision timestamp for deterministic merges.
    public struct Entry: Equatable {
        public let blob: String
        public let updatedAt: TimeInterval

        public init(blob: String, updatedAt: TimeInterval = 0) {
            self.blob = blob
            self.updatedAt = updatedAt
        }
    }

    /// Decoded archive document (v1 or v2).
    public struct Document: Equatable {
        public let version: Int
        public var keyFingerprint: String?
        public var entries: [String: Entry]

        public var blobs: [String: String] {
            entries.mapValues(\.blob)
        }

        public init(
            version: Int = EncryptedSecretArchive.version,
            keyFingerprint: String? = nil,
            entries: [String: Entry] = [:]
        ) {
            self.version = version
            self.keyFingerprint = keyFingerprint
            self.entries = entries
        }
    }

    /// Result of merging two synced archive versions.
    public enum MergeResult: Equatable {
        case merged(Document, conflicts: Set<String>)
        case keyFingerprintMismatch(local: String?, remote: String?)
    }

    struct Payload: Codable {
        let version: Int
        let keyFingerprint: String?
        let entries: [String: String]
        let entryRevisions: [String: TimeInterval]?
    }

    /// Non-reversible domain-separated commitment to a 256-bit master key.
    /// Used in the archive header to detect key-epoch mismatches without storing key material.
    public static func keyFingerprint(for key: SymmetricKey) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("devtype.archive.key-fingerprint.v2:".utf8))
        key.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Seal one value. Nonce is fresh-random per call (CryptoKit), so equal plaintexts yield
    /// different blobs; `combined` carries nonce + ciphertext + tag in one base64 string.
    public static func seal(_ value: String, key: SymmetricKey) -> String? {
        guard let box = try? AES.GCM.seal(Data(value.utf8), using: key),
              let combined = box.combined else { return nil }
        return combined.base64EncodedString()
    }

    /// Open one blob. Any tamper — flipped bit, truncation, wrong key — fails the GCM tag and
    /// returns nil rather than plausible garbage.
    public static func open(_ blob: String, key: SymmetricKey) -> String? {
        guard let data = Data(base64Encoded: blob),
              let box = try? AES.GCM.SealedBox(combined: data),
              let plain = try? AES.GCM.open(box, using: key) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    /// Deterministic encoding (sorted keys) so an unchanged archive is byte-identical.
    public static func encodeDocument(_ document: Document) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let blobs = document.entries.mapValues(\.blob)
        let revisions = document.entries.mapValues(\.updatedAt)
        let payload = Payload(
            version: document.version,
            keyFingerprint: document.keyFingerprint,
            entries: blobs,
            entryRevisions: revisions.isEmpty ? nil : revisions
        )
        return try? encoder.encode(payload)
    }

    /// Deterministic encoding for plain blob dictionaries (v1/v2 compatibility helper).
    public static func encode(_ entries: [String: String]) -> Data? {
        let wrapped = entries.mapValues { Entry(blob: $0, updatedAt: 0) }
        return encodeDocument(Document(version: version, keyFingerprint: nil, entries: wrapped))
    }

    /// Decode v1 or v2 archive bytes into a `Document`.
    /// Returns nil for malformed bytes *or a future version* so callers preserve unknown archives.
    public static func decodeDocument(_ data: Data) -> Document? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data),
              payload.version == legacyVersion || payload.version == version else { return nil }
        var entries: [String: Entry] = [:]
        entries.reserveCapacity(payload.entries.count)
        for (account, blob) in payload.entries {
            let timestamp = payload.entryRevisions?[account] ?? 0
            entries[account] = Entry(blob: blob, updatedAt: timestamp.isFinite ? timestamp : 0)
        }
        return Document(
            version: payload.version,
            keyFingerprint: payload.keyFingerprint,
            entries: entries
        )
    }

    /// nil for anything this build cannot vouch for — malformed bytes *or a future version*.
    /// The caller preserves what it cannot read; overwriting an archive some newer build wrote
    /// would destroy secrets this build merely fails to understand.
    public static func decode(_ data: Data) -> [String: String]? {
        decodeDocument(data)?.blobs
    }

    /// Merge two archive versions sealed under the same `keyFingerprint`.
    /// Fails closed whenever the two archives carry different fingerprints.
    public static func merge(local: Document, remote: Document) -> MergeResult {
        if local.keyFingerprint != remote.keyFingerprint {
            return .keyFingerprintMismatch(local: local.keyFingerprint, remote: remote.keyFingerprint)
        }
        var mergedEntries: [String: Entry] = [:]
        var conflicts: Set<String> = []
        let allKeys = Set(local.entries.keys).union(remote.entries.keys)
        for key in allKeys {
            switch (local.entries[key], remote.entries[key]) {
            case (let localEntry?, nil):
                mergedEntries[key] = localEntry
            case (nil, let remoteEntry?):
                mergedEntries[key] = remoteEntry
            case (let localEntry?, let remoteEntry?):
                if localEntry.blob == remoteEntry.blob {
                    let newest = max(localEntry.updatedAt, remoteEntry.updatedAt)
                    mergedEntries[key] = Entry(blob: localEntry.blob, updatedAt: newest)
                } else {
                    conflicts.insert(key)
                    if remoteEntry.updatedAt > localEntry.updatedAt {
                        mergedEntries[key] = remoteEntry
                    } else {
                        mergedEntries[key] = localEntry
                    }
                }
            case (nil, nil):
                break
            }
        }
        let document = Document(
            version: version,
            keyFingerprint: local.keyFingerprint ?? remote.keyFingerprint,
            entries: mergedEntries
        )
        return .merged(document, conflicts: conflicts)
    }
}

/// §8.11: file-first secret storage with the keychain reduced to one master-key item.
///
/// Layout: `secrets.enc` in Application Support holds the sealed values; the 256-bit master
/// key is a keychain item under the proven v2 service with the non-UUID account below — which
/// `SecretStore.orphanAccounts` already refuses to purge, `snippetIDsPendingMigration` cannot
/// mistake for a snippet, and the §8.10 silent/heal machinery keeps readable across rebuilds.
/// Trust anchor is unchanged: the file is useless without the key, and the key is ACL'd to
/// this app exactly as every secret item was. What changes is arithmetic: one keychain object
/// instead of N, at most one silent read per launch instead of one per copy.
///
/// The keychain tier stays underneath as fallback and migration source. An item leaves the
/// keychain only after its file copy has been decrypt-verified; a save that cannot reach the
/// master key (locked keychain) falls back to a keychain item, never fails harder than §8.10.
public final class ConsolidatedSecretBackingStore: SecretBackingStore {
    public static let masterKeyAccount = "com.devtype.masterkey"
    public static let archiveFileName = "secrets.enc"

    private let lock = UnfairLock()
    private let transactionLock = NSRecursiveLock()
    /// Guarded by transactionLock. Nested operations reuse the outer archive lease.
    private var archiveTransactionDepth = 0
    /// Contended archive exclusion waits here, never on the main thread. Serial so overlapping
    /// waiters acquire in order instead of barging past each other.
    private let archiveWaitQueue = DispatchQueue(label: "com.devtype.secrets.archive-lock")
    private static let archiveWaitQueueKey = DispatchSpecificKey<UInt8>()
    private let tier: SecretBackingStore
    private let syncBacking: MasterKeySyncBacking
    private let defaults: UserDefaults
    private let diagnostics: SecretAccessDiagnostics
    private let fileURL: URL
    /// Instance-scoped so probes and witnesses can use their own account: a foreign-owned husk
    /// squatting on the real account would trap the app in read-back-refusal fallback forever.
    private let masterAccount: String
    private var cachedKey: SymmetricKey?
    private let automaticConsolidationClock: () -> TimeInterval
    private let entryRevisionClock: () -> TimeInterval
    private var lastAutomaticConsolidationFailure: TimeInterval?
    private static let automaticConsolidationRetrySeconds: TimeInterval = 5
    /// Same bound the synchronous archive lease used to wait. Deadline is
    /// `automaticConsolidationClock() + archiveLockWaitSeconds`, not wall `Date`.
    private static let archiveLockWaitSeconds: TimeInterval = 5

    public init(
        fileURL: URL? = nil,
        tier: SecretBackingStore? = nil,
        syncBacking: MasterKeySyncBacking? = nil,
        defaults: UserDefaults = .standard,
        diagnostics: SecretAccessDiagnostics = .shared,
        masterKeyAccount: String = ConsolidatedSecretBackingStore.masterKeyAccount,
        automaticConsolidationClock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        entryRevisionClock: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.fileURL = fileURL
            ?? SnippetStore.defaultLocalSupportDirectory
                .appendingPathComponent(Self.archiveFileName)
        self.tier = tier ?? KeychainSecretBackingStore(diagnostics: diagnostics)
        self.syncBacking = syncBacking ?? DataProtectionKeychainMasterKeyBacking()
        self.defaults = defaults
        self.diagnostics = diagnostics
        self.masterAccount = masterKeyAccount
        self.automaticConsolidationClock = automaticConsolidationClock
        self.entryRevisionClock = entryRevisionClock
        archiveWaitQueue.setSpecific(key: Self.archiveWaitQueueKey, value: 1)
    }

    // MARK: File I/O (always under `lock`)

    private enum Archive {
        case missing
        case entries(EncryptedSecretArchive.Document)
        /// Bytes exist that this build cannot vouch for. Never overwritten in place.
        case unreadable
        /// The source could not be examined safely. This is never an empty archive.
        case unavailable

        var hasProtectedKeyEpoch: Bool {
            switch self {
            case .entries(let document):
                return !document.entries.isEmpty || document.keyFingerprint != nil
            case .unreadable, .unavailable:
                return true
            case .missing:
                return false
            }
        }
    }

    static let maximumArchiveBytes = 64 * 1024 * 1024
    static let maximumQuarantinedArchives = 32

    private func loadArchive() -> Archive {
        let fd = open(fileURL.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return .missing }
            diagnostics.note("archive open failed", OSStatus(errno))
            return .unavailable
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            do { try handle.close() }
            catch { diagnostics.note("archive read close failed") }
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= Self.maximumArchiveBytes else {
            diagnostics.note("archive is not a bounded regular file")
            return .unavailable
        }
        do {
            var data = Data()
            while data.count <= Self.maximumArchiveBytes {
                let count = min(65_536, Self.maximumArchiveBytes + 1 - data.count)
                guard let chunk = try handle.read(upToCount: count), !chunk.isEmpty else { break }
                data.append(chunk)
            }
            guard data.count <= Self.maximumArchiveBytes else {
                diagnostics.note("archive exceeded read limit")
                return .unavailable
            }
            guard let document = EncryptedSecretArchive.decodeDocument(data) else { return .unreadable }
            return .entries(document)
        } catch {
            diagnostics.note("archive read failed")
            return .unavailable
        }
    }

    /// One cross-process transaction covers both storage tiers: master-key discovery/creation,
    /// source reads, archive load→save→verify, and tier cleanup. Locking only the file write
    /// leaves key replacement, stale migration and delete resurrection possible across instances.
    /// Transaction exclusion precedes the brief instance-state lock. Metadata queries do not
    /// take transaction exclusion, so a library writer checking value existence cannot deadlock
    /// with an editor publishing metadata while holding this lease.
    ///
    /// Failure to acquire exclusion refuses the transaction. Running the body unlocked can
    /// destroy the only surviving credential copy. The main thread never waits: `try()` is the
    /// only probe it may use, and a busy lock refuses the synchronous call. Contended waits run
    /// on `archiveWaitQueue` until `automaticConsolidationClock()` passes the five-second
    /// deadline captured before the hop, or until that clock does not advance across a pause.
    /// A stalled clock never reaches the deadline. `transactionLock` is not held across that hop.
    private func withArchiveLock<T>(_ body: () -> T) -> T? {
        if onArchiveWaitQueue() {
            // Already on the wait queue — the thread that owns the lease, or the waiter that
            // just acquired it. Re-queueing would deadlock the serial queue.
            let deadline = automaticConsolidationClock() + Self.archiveLockWaitSeconds
            return satisfied(attemptArchiveTransaction(allowWait: true, deadline: deadline, body))
        }
        if Thread.isMainThread {
            return satisfied(attemptArchiveTransaction(allowWait: false, deadline: 0, body))
        }
        let deadline = automaticConsolidationClock() + Self.archiveLockWaitSeconds
        // `sync` runs the body before returning, so the closure stays non-escaping.
        // An `async` hop copies it into a block that is still retained when
        // `withoutActuallyEscaping` returns, and that traps under contention.
        return satisfied(runOnArchiveWaitQueue {
            self.attemptArchiveTransaction(allowWait: true, deadline: deadline, body)
        })
    }

    private enum ArchiveLockOutcome<T> {
        case ran(T)
        case busy
        case refused
    }

    private func satisfied<T>(_ outcome: ArchiveLockOutcome<T>) -> T? {
        switch outcome {
        case .ran(let value):
            return value
        case .busy:
            diagnostics.note("archive transaction busy — transaction refused")
            return nil
        case .refused:
            return nil
        }
    }

    private func onArchiveWaitQueue() -> Bool {
        DispatchQueue.getSpecific(key: Self.archiveWaitQueueKey) == 1
    }

    /// Blocks the calling thread until `work` finishes on `archiveWaitQueue`.
    /// Main must never call this: `sync` onto this queue from main can deadlock a waiter
    /// that hops back to main. The closure is non-escaping because `sync` returns only
    /// after `work` returns.
    private func runOnArchiveWaitQueue<T>(_ work: () -> T) -> T {
        precondition(!Thread.isMainThread)
        precondition(!onArchiveWaitQueue())
        return archiveWaitQueue.sync(execute: work)
    }

    /// `allowWait` is false on the main thread. It may sleep or `lock(before:)` only after
    /// `precondition(!Thread.isMainThread)`.
    private func attemptArchiveTransaction<T>(
        allowWait: Bool,
        deadline: TimeInterval,
        _ body: () -> T
    ) -> ArchiveLockOutcome<T> {
        guard acquireTransactionLock(allowWait: allowWait, deadline: deadline) else {
            return allowWait ? .refused : .busy
        }
        defer { transactionLock.unlock() }
        if archiveTransactionDepth > 0 { return .ran(body()) }
        switch acquireArchiveFileLock(allowWait: allowWait, deadline: deadline) {
        case .busy:
            return .busy
        case .refused:
            return .refused
        case .acquired(let fd):
            defer { releaseArchiveFileLock(fd) }
            archiveTransactionDepth = 1
            defer { archiveTransactionDepth = 0 }
            return .ran(body())
        }
    }

    private func acquireTransactionLock(allowWait: Bool, deadline: TimeInterval) -> Bool {
        if transactionLock.try() { return true }
        guard allowWait else { return false }
        while automaticConsolidationClock() < deadline {
            // A clock that does not move will never pass `deadline`. One stall refuses;
            // the body must not run without the lease.
            guard pausedClockAdvanced(0.01) else {
                diagnostics.note("archive lock timed out — transaction refused")
                return false
            }
            if transactionLock.lock(before: Date(timeIntervalSinceNow: 0.01)) { return true }
        }
        if transactionLock.try() { return true }
        diagnostics.note("archive lock timed out — transaction refused")
        return false
    }

    private enum FileClaim {
        case acquired(Int32)
        case busy
        case refused
    }

    private func acquireArchiveFileLock(allowWait: Bool, deadline: TimeInterval) -> FileClaim {
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockPath = fileURL.appendingPathExtension("lock").path
        var fd = openArchiveLock(lockPath)
        if fd < 0, errno == ELOOP {
            diagnostics.note("archive lock file invalid — transaction refused")
            return .refused
        }
        if fd < 0 {
            diagnostics.note("archive lock unavailable")
            // A second open, not a 50 ms sleep. The main thread must not pause here, and a
            // failed open still refuses rather than running the body unlocked.
            fd = openArchiveLock(lockPath)
        }
        guard fd >= 0 else {
            if errno == ELOOP {
                diagnostics.note("archive lock file invalid — transaction refused")
            } else {
                diagnostics.note("archive lock still unavailable — transaction refused")
            }
            return .refused
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            diagnostics.note("archive lock file invalid — transaction refused")
            if close(fd) != 0 { diagnostics.note("archive lock close failed") }
            return .refused
        }
        var interruptions = 0
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let error = errno
            if error == EINTR {
                interruptions += 1
                if interruptions > 8 {
                    diagnostics.note("archive lock failed — transaction refused")
                    if close(fd) != 0 { diagnostics.note("archive lock close failed") }
                    return .refused
                }
                continue
            }
            guard error == EWOULDBLOCK else {
                diagnostics.note("archive lock failed — transaction refused")
                if close(fd) != 0 { diagnostics.note("archive lock close failed") }
                return .refused
            }
            guard allowWait, automaticConsolidationClock() < deadline else {
                if close(fd) != 0 { diagnostics.note("archive lock close failed") }
                if allowWait {
                    diagnostics.note("archive lock timed out — transaction refused")
                    return .refused
                }
                return .busy
            }
            // Same stall rule as the in-process lease: one non-advancing sample refuses.
            guard pausedClockAdvanced(0.01) else {
                if close(fd) != 0 { diagnostics.note("archive lock close failed") }
                diagnostics.note("archive lock timed out — transaction refused")
                return .refused
            }
        }
        return .acquired(fd)
    }

    private func openArchiveLock(_ path: String) -> Int32 {
        open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
    }

    private func releaseArchiveFileLock(_ fd: Int32) {
        if flock(fd, LOCK_UN) != 0 { diagnostics.note("archive unlock failed") }
        if close(fd) != 0 { diagnostics.note("archive lock close failed") }
    }

    /// False when the injected clock does not move forward across the pause. Callers refuse
    /// the transaction: a stalled clock leaves `clock < deadline` true for the whole wait.
    private func pausedClockAdvanced(_ seconds: TimeInterval) -> Bool {
        let previous = automaticConsolidationClock()
        pauseOffMain(seconds)
        return automaticConsolidationClock() > previous
    }

    /// Short pause for a contended `flock` or the in-process lease. Never callable on main.
    private func pauseOffMain(_ seconds: TimeInterval) {
        precondition(!Thread.isMainThread)
        let clamped = seconds.isFinite && seconds > 0 ? seconds : 0
        let whole = Int(clamped)
        var request = timespec(
            tv_sec: whole,
            tv_nsec: Int((clamped - Double(whole)) * 1_000_000_000)
        )
        var remainder = timespec()
        while nanosleep(&request, &remainder) != 0 && errno == EINTR {
            request = remainder
        }
    }

    /// Main-thread read. Uncontended work finishes before return. A busy lock does not run the
    /// body and does not wait; the caller returns `false` and the completion is delivered later
    /// on the main queue. `transactionLock` is dropped before that hop.
    func deliverValue(account: String, completion: @escaping (String?) -> Void) -> Bool {
        precondition(Thread.isMainThread)
        switch attemptArchiveTransaction(allowWait: false, deadline: 0, {
            self.readHoldingArchiveLock(account: account)
        }) {
        case .ran(let value):
            diagnostics.recordRetrieval(succeeded: value != nil)
            completion(value)
            return true
        case .refused:
            diagnostics.recordRetrieval(succeeded: false)
            completion(nil)
            return true
        case .busy:
            let deadline = automaticConsolidationClock() + Self.archiveLockWaitSeconds
            archiveWaitQueue.async {
                let waited = self.attemptArchiveTransaction(allowWait: true, deadline: deadline) {
                    self.readHoldingArchiveLock(account: account)
                }
                let value: String?
                switch waited {
                case .ran(let found):
                    value = found
                case .busy:
                    self.diagnostics.note("archive transaction busy — transaction refused")
                    value = nil
                case .refused:
                    value = nil
                }
                self.diagnostics.recordRetrieval(succeeded: value != nil)
                DispatchQueue.main.async {
                    completion(value)
                }
            }
            return false
        }
    }

    public func performExclusiveTransaction(_ body: () -> Void) -> Bool {
        withArchiveLock { body(); return true } ?? false
    }

    public func delete(account: String, if shouldDelete: () -> Bool) -> OSStatus? {
        withArchiveLock { () -> OSStatus? in
            guard shouldDelete() else { return nil }
            return delete(account: account)
        } ?? errSecIO
    }

    /// The only sanctioned way to drop a keychain copy: reload the archive **from disk** and
    /// prove the entry that is about to replace it decrypts from those reloaded bytes. A save
    /// that merely returned true is not proof — the file can have been clobbered since.
    private func verifiedOnDisk(account: String, expecting value: String, key: SymmetricKey) -> Bool {
        guard case .entries(let reloaded) = loadArchive(),
              let entry = reloaded.entries[account],
              EncryptedSecretArchive.open(entry.blob, key: key) == value else {
            diagnostics.note("archive reload-verify failed — keychain copy kept", account: account)
            return false
        }
        return true
    }

    /// Atomic publication with owner-only permissions established before any content is written.
    private func saveArchive(_ document: EncryptedSecretArchive.Document) -> Bool {
        guard let data = EncryptedSecretArchive.encodeDocument(document),
              data.count <= Self.maximumArchiveBytes else { return false }
        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FilePermissions.atomicWrite(data, to: fileURL)
            return true
        } catch {
            diagnostics.note("archive save failed")
            return false
        }
    }

    /// An unreadable archive is moved aside, never deleted: those bytes may be secrets sealed
    /// by a newer build, and forensics beat tidiness. Returns true when the path is clear.
    private func quarantineUnreadableArchive() -> Bool {
        let parent = fileURL.deletingLastPathComponent()
        let prefix = fileURL.lastPathComponent + ".unreadable"
        var enumerationFailed = false
        guard let enumerator = FileManager.default.enumerator(
            at: parent, includingPropertiesForKeys: nil, options: [.skipsSubdirectoryDescendants],
            errorHandler: { _, _ in enumerationFailed = true; return false }
        ) else {
            diagnostics.note("archive quarantine could not list directory")
            return false
        }
        var count = 0
        for case let url as URL in enumerator where url.lastPathComponent.hasPrefix(prefix) {
            count += 1
            guard count < Self.maximumQuarantinedArchives else {
                diagnostics.note("archive quarantine capacity reached — preserving all copies")
                return false
            }
        }
        guard !enumerationFailed else {
            diagnostics.note("archive quarantine directory scan failed")
            return false
        }
        let aside = fileURL.appendingPathExtension(count == 0 ? "unreadable" : "unreadable.\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: fileURL, to: aside)
            diagnostics.note("archive quarantined as unreadable")
            return true
        } catch {
            // Error metadata is type/code/fingerprinted domain only: no path, account or value.
            diagnostics.note("archive quarantine move failed (\(DevTypeLog.errorMetadata(error)))")
            return false
        }
    }

    // MARK: Master key & dual-tier sync (always under the instance and archive locks)

    private var isVaultSyncEnabled: Bool {
        SecretPreferences.isICloudVaultSyncEnabled(defaults: defaults)
    }

    public var activeKeychainTier: SecretKeychainTier {
        (syncBacking.isAvailable && isVaultSyncEnabled) ? .iCloudDataProtection : .localFileKeychain
    }

    private static func decodeMasterKey(_ stored: String) -> SymmetricKey? {
        guard let raw = Data(base64Encoded: stored), raw.count == 32 else { return nil }
        return SymmetricKey(data: raw)
    }

    private func readMasterKeyFromActiveTiers() -> SymmetricKey? {
        if activeKeychainTier == .iCloudDataProtection {
            let synced = syncBacking.readSynchronizableMasterKey(account: masterAccount)
            if synced.status == errSecSuccess, let stored = synced.value {
                guard let key = Self.decodeMasterKey(stored) else {
                    diagnostics.note("synced master key malformed")
                    return nil
                }
                return key
            }
        }
        if let stored = tier.value(account: masterAccount) {
            guard let key = Self.decodeMasterKey(stored) else {
                diagnostics.note("master key malformed")
                return nil
            }
            return key
        }
        return nil
    }

    private func hasAnyMasterKeyItem() -> Bool {
        if activeKeychainTier == .iCloudDataProtection {
            let synced = syncBacking.readSynchronizableMasterKey(account: masterAccount)
            if synced.status != errSecItemNotFound && synced.status != errSecMissingEntitlement {
                return true
            }
        }
        return tier.contains(account: masterAccount)
    }

    private func keyMatchesArchive(_ key: SymmetricKey, document: EncryptedSecretArchive.Document) -> Bool {
        guard let expected = document.keyFingerprint else { return true }
        return EncryptedSecretArchive.keyFingerprint(for: key) == expected
    }

    private func evaluateKeyEpochStatus(archive: Archive, key: SymmetricKey?) -> ArchiveKeyEpochStatus {
        switch archive {
        case .missing:
            return .empty
        case .unreadable, .unavailable:
            return .unreadableArchive
        case .entries(let document):
            if document.entries.isEmpty && document.keyFingerprint == nil {
                return .empty
            }
            guard let key else {
                return document.entries.isEmpty && document.keyFingerprint == nil
                    ? .empty
                    : .missingKeyWithSealedEntries
            }
            guard let expected = document.keyFingerprint else {
                return .legacyUntagged
            }
            return EncryptedSecretArchive.keyFingerprint(for: key) == expected
                ? .matched
                : .keyFingerprintMismatch
        }
    }

    /// Exposed internally for unit tests that directly verify the fail-closed key-epoch guard.
    func masterKey(createIfNeeded: Bool) -> SymmetricKey? {
        if let cachedKey { return cachedKey }
        if let existing = readMasterKeyFromActiveTiers() {
            cachedKey = existing
            return existing
        }
        guard createIfNeeded else { return nil }

        // An item that exists but did not read back above is unreadable, not absent — a
        // rebuild re-partitioned its ACL (§8.10). Minting over it would destroy the only
        // bytes that open every sealed entry, and the archive would stay unreadable even
        // after the user answers "Always Allow" and the ACL heals. Metadata-only `contains`
        // answers this without a decrypt. Refuse: keychain fallback loses nothing, an
        // overwrite loses everything. Same conservative direction as "master key malformed".
        if hasAnyMasterKeyItem() {
            diagnostics.note("master key present but unreadable — refusing to overwrite")
            return nil
        }

        // Fail-closed key-epoch guard: never mint a fresh master key when `secrets.enc` already
        // holds sealed entries, carries a keyFingerprint, or cannot be verified empty.
        // Silent rekeying into an existing archive would strand every previously sealed secret.
        let currentArchive = loadArchive()
        if currentArchive.hasProtectedKeyEpoch {
            diagnostics.note("master key missing with existing archive — refusing to mint new key")
            return nil
        }

        let key = SymmetricKey(size: .bits256)
        let encoded = key.withUnsafeBytes { Data($0) }.base64EncodedString()

        if activeKeychainTier == .iCloudDataProtection {
            let syncStatus = syncBacking.writeSynchronizableMasterKey(encoded, account: masterAccount)
            diagnostics.note("master key created (iCloud Keychain)", syncStatus)
            if syncStatus == errSecSuccess {
                let readBack = syncBacking.readSynchronizableMasterKey(account: masterAccount)
                if readBack.status == errSecSuccess, readBack.value == encoded {
                    cachedKey = key
                    return key
                }
                _ = syncBacking.deleteSynchronizableMasterKey(account: masterAccount)
                diagnostics.note("iCloud master key read-back failed — falling back to local keychain")
            }
        }

        let status = tier.set(encoded, account: masterAccount)
        diagnostics.note("master key created", status)
        guard status == errSecSuccess else { return nil }

        // Read-back verification, and it is load-bearing: a keychain write can succeed against
        // an item this identity cannot read (the encrypt ACL entry is open; decrypt is not).
        // Trusting an unverified key would seal archives that die with this process — every
        // launch minting a new key, every restart losing every secret. No read-back, no key:
        // the store stays on per-item keychain fallback, which loses nothing.
        guard tier.value(account: masterAccount) == encoded else {
            diagnostics.note("master key read-back failed — staying on keychain fallback")
            return nil
        }
        cachedKey = key
        return key
    }

    // MARK: Vault Sync opt-in, merge & reset

    public func vaultSyncStatus() -> VaultSyncStatus {
        lock.lock(); defer { lock.unlock() }
        let archive = loadArchive()
        let key: SymmetricKey?
        if let cachedKey {
            key = cachedKey
        } else {
            key = readMasterKeyFromActiveTiers()
        }
        let readiness: VaultSyncReadiness
        if !syncBacking.isAvailable {
            readiness = .unavailableUnprovisioned
        } else if isVaultSyncEnabled {
            readiness = .enabled
        } else {
            readiness = .availableNotEnabled
        }
        return VaultSyncStatus(
            tier: activeKeychainTier,
            readiness: readiness,
            keyEpochStatus: evaluateKeyEpochStatus(archive: archive, key: key),
            isSyncEnabled: syncBacking.isAvailable && isVaultSyncEnabled
        )
    }

    public func vaultSyncDiagnosticLine() -> String {
        let status = vaultSyncStatus()
        return "tier: \(status.tier.rawValue), sync: \(status.syncDiagnosticLabel), key-fingerprint: \(status.keyEpochStatus.diagnosticLabel)"
    }

    /// Opt into iCloud Keychain master-key sync, migrating any local `com.devtype.masterkey`
    /// into the synchronizable Data Protection Keychain with read-back verification and safe
    /// rollback if the write fails.
    public func enableVaultSync() -> VaultSyncMigrationResult {
        guard syncBacking.isAvailable else {
            return .unavailable(.unavailableUnprovisioned)
        }
        return withArchiveLock {
            lock.lock(); defer { lock.unlock() }
            let archive = loadArchive()

            let existingSynced = syncBacking.readSynchronizableMasterKey(account: masterAccount)
            if existingSynced.status == errSecSuccess, let syncedEncoded = existingSynced.value {
                guard let syncedKey = Self.decodeMasterKey(syncedEncoded) else {
                    diagnostics.note("iCloud vault sync aborted — synced master key malformed")
                    return .failed(errSecDecode)
                }
                if case .entries(let document) = archive, !keyMatchesArchive(syncedKey, document: document) {
                    diagnostics.note("iCloud vault sync aborted — archive key fingerprint mismatch")
                    return .failed(errSecDecode)
                }
                SecretPreferences.setICloudVaultSyncEnabled(true, defaults: defaults)
                cachedKey = syncedKey
                diagnostics.note("iCloud vault sync enabled (adopted existing synced master key)")
                return .alreadySynced
            }

            if let localEncoded = tier.value(account: masterAccount) {
                guard let localKey = Self.decodeMasterKey(localEncoded) else {
                    diagnostics.note("iCloud vault sync aborted — local master key malformed")
                    return .failed(errSecDecode)
                }
                if case .entries(let document) = archive, !keyMatchesArchive(localKey, document: document) {
                    diagnostics.note("iCloud vault sync aborted — local key mismatches archive fingerprint")
                    return .failed(errSecDecode)
                }
                let writeStatus = syncBacking.writeSynchronizableMasterKey(localEncoded, account: masterAccount)
                guard writeStatus == errSecSuccess else {
                    diagnostics.note("iCloud master key migration write failed — rolled back", writeStatus)
                    SecretPreferences.setICloudVaultSyncEnabled(false, defaults: defaults)
                    return .failed(writeStatus)
                }
                let verify = syncBacking.readSynchronizableMasterKey(account: masterAccount)
                guard verify.status == errSecSuccess, verify.value == localEncoded else {
                    _ = syncBacking.deleteSynchronizableMasterKey(account: masterAccount)
                    SecretPreferences.setICloudVaultSyncEnabled(false, defaults: defaults)
                    diagnostics.note("iCloud master key migration read-back failed — rolled back")
                    return .failed(verify.status == errSecSuccess ? errSecIO : verify.status)
                }
                SecretPreferences.setICloudVaultSyncEnabled(true, defaults: defaults)
                cachedKey = localKey
                diagnostics.note("master key migrated to iCloud Keychain")
                return .migratedToICloud
            }

            if archive.hasProtectedKeyEpoch {
                diagnostics.note("iCloud vault sync aborted — master key missing with existing archive")
                return .failed(errSecItemNotFound)
            }

            SecretPreferences.setICloudVaultSyncEnabled(true, defaults: defaults)
            diagnostics.note("iCloud vault sync enabled for new vault")
            return .migratedToICloud
        } ?? .failed(errSecIO)
    }

    /// Disable iCloud Keychain sync and keep the master key available on the local Keychain tier.
    public func disableVaultSync() -> Bool {
        withArchiveLock {
            lock.lock(); defer { lock.unlock() }
            if syncBacking.isAvailable {
                let synced = syncBacking.readSynchronizableMasterKey(account: masterAccount)
                if synced.status == errSecSuccess, let encoded = synced.value,
                   Self.decodeMasterKey(encoded) != nil {
                    if tier.value(account: masterAccount) != encoded {
                        let localWrite = tier.set(encoded, account: masterAccount)
                        guard localWrite == errSecSuccess, tier.value(account: masterAccount) == encoded else {
                            diagnostics.note("disable vault sync refused — local master key copy failed", localWrite)
                            return false
                        }
                    }
                }
            }
            SecretPreferences.setICloudVaultSyncEnabled(false, defaults: defaults)
            diagnostics.note("iCloud vault sync disabled — using local keychain")
            return true
        } ?? false
    }

    /// Merge a remote `secrets.enc` payload into the local archive under the archive lock.
    /// Succeeds when both archives share the same `keyFingerprint`; fails closed on mismatch.
    public func mergeArchiveData(_ remoteData: Data) -> EncryptedSecretArchive.MergeResult? {
        withArchiveLock {
            lock.lock(); defer { lock.unlock() }
            guard let remote = EncryptedSecretArchive.decodeDocument(remoteData) else {
                diagnostics.note("archive conflict merge refused — remote unreadable")
                return nil
            }
            let local: EncryptedSecretArchive.Document
            switch loadArchive() {
            case .entries(let existing):
                local = existing
            case .missing:
                if let key = masterKey(createIfNeeded: false), !keyMatchesArchive(key, document: remote) {
                    return .keyFingerprintMismatch(
                        local: EncryptedSecretArchive.keyFingerprint(for: key),
                        remote: remote.keyFingerprint
                    )
                }
                guard saveArchive(remote) else { return nil }
                return .merged(remote, conflicts: [])
            case .unreadable, .unavailable:
                diagnostics.note("archive conflict merge refused — local unreadable")
                return nil
            }
            let outcome = EncryptedSecretArchive.merge(local: local, remote: remote)
            switch outcome {
            case .merged(let merged, let conflicts):
                guard saveArchive(merged) else { return nil }
                if !conflicts.isEmpty {
                    diagnostics.note("archive conflict merge resolved \(conflicts.count) concurrent entry edit(s)")
                }
                return .merged(merged, conflicts: conflicts)
            case .keyFingerprintMismatch(let localFP, let remoteFP):
                diagnostics.note("archive conflict merge refused — key fingerprint mismatch")
                return .keyFingerprintMismatch(local: localFP, remote: remoteFP)
            }
        }
    }

    /// Explicitly reset the vault: quarantines any existing `secrets.enc`, clears the cached
    /// master key, and removes the master key item so subsequent saves start a clean key epoch.
    public func resetVault() -> Bool {
        withArchiveLock {
            lock.lock(); defer { lock.unlock() }
            if FileManager.default.fileExists(atPath: fileURL.path) {
                guard quarantineUnreadableArchive() else {
                    diagnostics.note("vault reset refused — could not quarantine existing archive")
                    return false
                }
            }
            cachedKey = nil
            if syncBacking.isAvailable {
                _ = syncBacking.deleteSynchronizableMasterKey(account: masterAccount)
            }
            _ = tier.delete(account: masterAccount)
            diagnostics.note("vault reset completed — previous archive quarantined")
            return true
        } ?? false
    }

    // MARK: SecretBackingStore

    public func set(_ value: String, account: String) -> OSStatus {
        return withArchiveLock {
            lock.lock(); defer { lock.unlock() }
            let loaded = loadArchive()
            var entries: EncryptedSecretArchive.Document
            switch loaded {
            case .entries(let existing): entries = existing
            case .missing: entries = EncryptedSecretArchive.Document()
            case .unreadable:
                guard quarantineUnreadableArchive() else { return errSecIO }
                entries = EncryptedSecretArchive.Document()
            case .unavailable: return errSecIO
            }

            // Seal, verify the seal opens, persist — and only then drop any keychain copy. Any
            // failure on this path falls back to a keychain item unless the fail-closed key-epoch
            // guard tripped (missing key for an existing sealed archive or key fingerprint mismatch).
            guard let key = masterKey(createIfNeeded: true) else {
                if loaded.hasProtectedKeyEpoch && !hasAnyMasterKeyItem() {
                    diagnostics.note("write refused — master key missing for existing archive", account: account)
                    return errSecAuthFailed
                }
                return tierFallbackSet(value, account: account, entries: entries)
            }
            guard keyMatchesArchive(key, document: entries) else {
                diagnostics.note("write refused — archive key fingerprint mismatch", account: account)
                return errSecAuthFailed
            }
            guard let blob = EncryptedSecretArchive.seal(value, key: key),
                  EncryptedSecretArchive.open(blob, key: key) == value else {
                return tierFallbackSet(value, account: account, entries: entries)
            }
            entries.keyFingerprint = EncryptedSecretArchive.keyFingerprint(for: key)
            entries.entries[account] = EncryptedSecretArchive.Entry(
                blob: blob,
                updatedAt: entryRevisionClock()
            )
            guard saveArchive(entries),
                  verifiedOnDisk(account: account, expecting: value, key: key) else {
                return tierFallbackSet(value, account: account, entries: entries)
            }
            diagnostics.note("sealed into archive", account: account)
            _ = tier.delete(account: account)
            return errSecSuccess
        } ?? errSecIO
    }

    /// The fallback save, with the staleness hole the fuzz found closed: a stale sealed copy
    /// left in the archive would shadow the newer tier value on every read — the user's edited
    /// secret silently reverting. Tier write first (the new value must be durable before
    /// anything is evicted), then required eviction of the stale entry before reporting success.
    private func tierFallbackSet(
        _ value: String, account: String, entries: EncryptedSecretArchive.Document
    ) -> OSStatus {
        let status = tier.set(value, account: account)
        if status == errSecSuccess, entries.entries[account] != nil {
            var pruned = entries
            pruned.entries.removeValue(forKey: account)
            if !saveArchive(pruned) {
                diagnostics.note("stale archive entry could not be evicted", account: account)
                return errSecIO
            }
        }
        return status
    }

    public func value(account: String) -> String? {
        let result: String? = withArchiveLock { self.readHoldingArchiveLock(account: account) } ?? nil
        diagnostics.recordRetrieval(succeeded: result != nil)
        return result
    }

    /// Caller holds the archive transaction. Instance `lock` covers the cached key and the
    /// consolidation timestamp only; it is not the cross-process lease.
    private func readHoldingArchiveLock(account: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        let archive = loadArchive()
        switch archive {
        case .unavailable:
            diagnostics.note("secret read refused — archive unavailable", account: account)
            diagnostics.record(.failed(errSecIO))
            return nil
        case .missing, .entries, .unreadable: break
        }
        if case .entries(let document) = archive, let entry = document.entries[account] {
            guard let key = masterKey(createIfNeeded: false) else {
                // Sealed value present but no key: locked keychain (recoverable via the unlock
                // flow) or a deleted master key (not). The trail + report tell them apart.
                diagnostics.note("sealed value but master key unavailable", account: account)
                diagnostics.record(.failed(errSecInteractionNotAllowed))
                return nil
            }
            guard keyMatchesArchive(key, document: document) else {
                diagnostics.note("archive key fingerprint mismatch", account: account)
                diagnostics.record(.failed(errSecDecode))
                return nil
            }
            guard let value = EncryptedSecretArchive.open(entry.blob, key: key) else {
                diagnostics.note("archive decrypt failed", account: account)
                diagnostics.record(.failed(errSecDecode))
                return nil
            }
            diagnostics.record(.ok)
            return value
        }

        // Hold exclusion before reading the source: a value captured outside the transaction
        // could overwrite a newer save or resurrect a deletion while waiting to migrate.
        guard let value = tier.value(account: account) else { return nil }
        let now = automaticConsolidationClock()
        let elapsed = lastAutomaticConsolidationFailure.map { now - $0 }
        // Migration is optional after a successful read. A failed master-key/IO probe
        // must not delay every following copy. Explicit saves, repair, and sealed reads
        // still attempt immediately; this bounds only opportunistic consolidation.
        if elapsed == nil || elapsed.map({
            !$0.isFinite || $0 < 0 || $0 >= Self.automaticConsolidationRetrySeconds
        }) == true {
            lastAutomaticConsolidationFailure = consolidateLocked(account: account, value: value)
                ? nil : automaticConsolidationClock()
        }
        return value
    }

    public func contains(account: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if case .entries(let document) = loadArchive(), document.entries[account] != nil { return true }
        return tier.contains(account: account)
    }

    /// Deletes from both phases and reports honestly about each. The archive phase
    /// runs first: if its save fails, the sealed copy is still on disk, so this is a
    /// FAILED delete (`errSecIO`) even though nothing was touched — never the old
    /// `||` that let a tier success report success while `contains`/`value` kept
    /// resolving the secret from the archive.
    public func delete(account: String) -> OSStatus {
        return withArchiveLock {
            lock.lock(); defer { lock.unlock() }
            var archiveHadEntry = false
            switch loadArchive() {
            case .entries(var document):
                if document.entries.removeValue(forKey: account) != nil {
                    archiveHadEntry = true
                    guard saveArchive(document) else { return errSecIO }
                }
            case .missing:
                break
            case .unreadable, .unavailable:
                // Bytes this build cannot vouch for may hold the account. Dropping the
                // tier copy now would strand an unremovable sealed shadow behind a
                // "gone" answer. Refuse; quarantine/recovery flows own this state.
                diagnostics.note("delete refused — archive unreadable", account: account)
                return errSecIO
            }
            // Keep the lock until BOTH copies are gone. A reader between the phases could
            // otherwise re-consolidate the tier copy just before this delete removes it.
            let tierStatus = tier.delete(account: account)
            // A surviving tier copy is still the secret. Do not mask a Keychain refusal.
            if tierStatus != errSecSuccess, tierStatus != errSecItemNotFound { return tierStatus }
            if archiveHadEntry || tierStatus == errSecSuccess { return errSecSuccess }
            return errSecItemNotFound
        } ?? errSecIO
    }

    public func accounts() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        var found = Set(tier.accounts())
        // The master key is infrastructure, not a secret anyone stored.
        found.remove(masterAccount)
        if case .entries(let document) = loadArchive() {
            found.formUnion(document.entries.keys)
        }
        return found
    }

    // MARK: Consolidation

    /// Move one just-read value into the archive; the tier copy is dropped only after the
    /// entry is verified to decrypt **from the bytes on disk** (`verifiedOnDisk`), under the
    /// cross-process archive lock held by the caller since BEFORE reading the tier value.
    /// Best-effort: any failure leaves the tier copy untouched. Success proves this value,
    /// rather than inferring migration from an archive entry that might predate the attempt.
    private func consolidateLocked(account: String, value: String) -> Bool {
        var entries: EncryptedSecretArchive.Document
        switch loadArchive() {
        case .entries(let existing): entries = existing
        case .missing: entries = EncryptedSecretArchive.Document()
        case .unreadable:
            guard quarantineUnreadableArchive() else { return false }
            entries = EncryptedSecretArchive.Document()
        case .unavailable: return false
        }
        guard let key = masterKey(createIfNeeded: true),
              keyMatchesArchive(key, document: entries),
              let blob = EncryptedSecretArchive.seal(value, key: key),
              EncryptedSecretArchive.open(blob, key: key) == value else { return false }
        entries.keyFingerprint = EncryptedSecretArchive.keyFingerprint(for: key)
        entries.entries[account] = EncryptedSecretArchive.Entry(
            blob: blob,
            updatedAt: entryRevisionClock()
        )
        guard saveArchive(entries),
              verifiedOnDisk(account: account, expecting: value, key: key) else { return false }
        diagnostics.note("consolidated into archive", account: account)
        _ = tier.delete(account: account)
        return true
    }

    public func consolidateIntoFile() -> SecretConsolidationSummary {
        return withArchiveLock {
            lock.lock(); defer { lock.unlock() }
            return consolidateAllLocked()
        }
            ?? SecretConsolidationSummary(remaining: consolidationCandidates().count)
    }

    private func consolidationCandidates() -> [String] {
        // Snippet secrets only: anything else under the service is not ours to move.
        tier.accounts().sorted().filter {
            $0 != masterAccount && SecretStore.snippetID(forAccount: $0) != nil
        }
    }

    /// The entire batch shares one transaction, including key creation and source enumeration.
    private func consolidateAllLocked() -> SecretConsolidationSummary {
        var summary = SecretConsolidationSummary()
        lastAutomaticConsolidationFailure = nil

        let candidates = consolidationCandidates()
        let currentArchive = loadArchive()
        // Settle the key once, before the loop. Without a usable, matching key every candidate is
        // *deferred*, which is `remaining` by its own definition — a lossless fallback, not a
        // failure, and reporting it as `failed` puts a false alarm at the top of every
        // diagnostic report. Hoisting it also stops each item from re-attempting creation.
        let usableKey: SymmetricKey? = candidates.isEmpty ? nil : masterKey(createIfNeeded: true)
        let keyMatches: Bool
        if let usableKey, case .entries(let document) = currentArchive {
            keyMatches = keyMatchesArchive(usableKey, document: document)
        } else {
            keyMatches = true
        }
        let hasUsableKey = candidates.isEmpty || (usableKey != nil && keyMatches)

        for account in candidates {
            guard hasUsableKey else {
                summary.remaining += 1
                continue
            }
            guard let value = tier.value(account: account) else {
                summary.remaining += 1
                continue
            }
            if consolidateLocked(account: account, value: value) {
                summary.moved += 1
            } else {
                summary.failed += 1
            }
        }
        if summary != SecretConsolidationSummary() {
            diagnostics.note(
                "consolidation: \(summary.moved) moved, \(summary.remaining) remaining, \(summary.failed) failed"
            )
        }
        // Warm the master key into the in-process cache while the keychain is likely unlocked
        // (launch = login). The user's keychain auto-locks — measured mid-session — and with
        // the key cached, copies keep decrypting the archive straight through a locked
        // keychain instead of surfacing the unlock flow.
        if hasUsableKey, masterKey(createIfNeeded: false) != nil {
            diagnostics.note("master key warmed")
        }
        return summary
    }

    private func countLocked(_ archive: Archive) -> Int? {
        switch archive {
        case .entries(let document): return document.entries.count
        case .missing: return 0
        case .unreadable, .unavailable: return nil
        }
    }

    // MARK: Pass-through to the keychain tier

    public func legacyAccountsPendingMigration() -> [String] {
        tier.legacyAccountsPendingMigration()
    }

    public func accountsNeedingAuthorization() -> [String] {
        tier.accountsNeedingAuthorization()
    }

    public func migrateLegacy(allowInteraction: Bool) -> SecretMigrationSummary {
        let summary = tier.migrateLegacy(allowInteraction: allowInteraction)
        // Freshly migrated values are v2 keychain items; sweep them straight into the archive
        // so the migration flow ends with everything in its final home.
        _ = consolidateIntoFile()
        return summary
    }

    public func keychainLocked() -> Bool { tier.keychainLocked() }
    public func requestKeychainUnlock() -> Bool { tier.requestKeychainUnlock() }

    public func storageDescription() -> String {
        lock.lock(); defer { lock.unlock() }
        let archive = loadArchive()
        let sealed = countLocked(archive)
        let keychainResident = tier.accounts().filter {
            $0 != masterAccount && SecretStore.snippetID(forAccount: $0) != nil
        }.count
        let syncedRead = activeKeychainTier == .iCloudDataProtection
            ? syncBacking.readSynchronizableMasterKey(account: masterAccount)
            : nil
        let resolvedKey: SymmetricKey?
        let keyState: String
        if let cachedKey {
            resolvedKey = cachedKey
            keyState = "present"
        } else if let synced = syncedRead, synced.status == errSecSuccess, let stored = synced.value {
            if let decoded = Self.decodeMasterKey(stored) {
                resolvedKey = decoded
                keyState = "present"
            } else {
                resolvedKey = nil
                keyState = "MALFORMED — refusing to replace"
            }
        } else if let stored = tier.value(account: masterAccount) {
            if let decoded = Self.decodeMasterKey(stored) {
                resolvedKey = decoded
                keyState = "present"
            } else {
                resolvedKey = nil
                keyState = "MALFORMED — refusing to replace"
            }
        } else if hasAnyMasterKeyItem() {
            resolvedKey = nil
            // The item exists but this identity cannot read it — the write-only ACL shape the
            // read-back guard protects against. Fallback mode; nothing is lost.
            if let sealed {
                keyState = sealed > 0
                    ? "present but UNREADABLE — sealed secrets unavailable"
                    : "present but UNREADABLE — keychain fallback in use"
            } else {
                keyState = "present but UNREADABLE — archive unavailable"
            }
        } else {
            resolvedKey = nil
            keyState = sealed.map { $0 > 0 ? "MISSING with sealed secrets" : "not yet created" }
                ?? "unavailable — archive count unknown"
        }
        let archiveState = sealed.map { "\($0) sealed" } ?? "unavailable (count unknown)"
        let keyEpoch = evaluateKeyEpochStatus(archive: archive, key: resolvedKey)
        let syncLabel: String
        if !syncBacking.isAvailable {
            syncLabel = "unavailable (unprovisioned)"
        } else if isVaultSyncEnabled {
            syncLabel = "enabled"
        } else {
            syncLabel = "disabled"
        }
        return "archive: \(archiveState), keychain-resident: \(keychainResident), master key: \(keyState), tier: \(activeKeychainTier.rawValue), sync: \(syncLabel), key-fingerprint: \(keyEpoch.diagnosticLabel)"
    }
}

/// In-memory double for tests. Never used by the app.
public final class InMemorySecretBackingStore: SecretBackingStore {
    private var storage: [String: String] = [:]
    private let lock = NSRecursiveLock()
    /// Forced failure for the error paths, which are otherwise unreachable without a keychain.
    public var forcedStatus: OSStatus?

    public init(seed: [String: String] = [:]) { storage = seed }

    public func performExclusiveTransaction(_ body: () -> Void) -> Bool {
        guard lock.lock(before: Date().addingTimeInterval(5)) else { return false }
        defer { lock.unlock() }
        body()
        return true
    }

    public func delete(account: String, if shouldDelete: () -> Bool) -> OSStatus? {
        lock.lock(); defer { lock.unlock() }
        guard shouldDelete() else { return nil }
        return delete(account: account)
    }

    public func set(_ value: String, account: String) -> OSStatus {
        if let forcedStatus { return forcedStatus }
        lock.lock(); defer { lock.unlock() }
        storage[account] = value
        return errSecSuccess
    }

    public func value(account: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return storage[account]
    }

    public func contains(account: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return storage[account] != nil
    }

    public func delete(account: String) -> OSStatus {
        if let forcedStatus { return forcedStatus }
        lock.lock(); defer { lock.unlock() }
        return storage.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
    }

    public func accounts() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(storage.keys)
    }
}

// MARK: - Library filtering

/// Pure library filters used by the copy surfaces.
///
/// In `ExpanderEngine` rather than next to the panel that calls them so they are reachable from
/// tests — the app is an `executableTarget` and cannot be imported.
public enum SecretLibraryFilter {

    /// Groups reduced to their secrets, dropping groups that then hold none.
    ///
    /// Applied *before* ranking rather than after. The palette caps snippet hits, so filtering
    /// afterwards would let ordinary snippets fill the cap and crowd the secrets out of a search
    /// whose entire purpose is finding one.
    public static func secretsOnly(_ groups: [SnippetGroup]) -> [SnippetGroup] {
        groups.compactMap { group in
            let secrets = group.snippets.filter(\.isSecret)
            guard !secrets.isEmpty else { return nil }
            var copy = group
            copy.snippets = secrets
            return copy
        }
    }
}

/// Ordering and cap for the mouse-only *Copy Secret* submenu.
///
/// Most recently updated first, so a secret just added is at the top; capped so a large library
/// still yields a menu that opens instantly, with the search entry above it covering the rest.
public enum SecretMenuEntryPolicy {
    public static func entries(from snippets: [SnippetModel], limit: Int = 20) -> [SnippetModel] {
        snippets
            .filter { $0.isSecret && $0.enabled }
            .sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle) == .orderedAscending
            }
            .prefix(max(0, limit))
            .map { $0 }
    }
}

// MARK: - Preferences

/// User-facing switches for secret handling.
public enum SecretPreferences {
    public static let requireBiometryKey = "devtype.secrets.requireBiometry"
    public static let iCloudVaultSyncKey = "devtype.secrets.iCloudVaultSyncEnabled"

    /// Whether the user has opted into syncing `com.devtype.masterkey` via iCloud Keychain
    /// on provisioned Developer ID builds. Defaults to `false` (explicit opt-in).
    public static func isICloudVaultSyncEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: iCloudVaultSyncKey)
    }

    public static func setICloudVaultSyncEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: iCloudVaultSyncKey)
    }

    /// Ask for Touch ID (or the login password) before revealing a secret.
    ///
    /// Defaults to **on** wherever the machine can evaluate a policy. The failure modes are not
    /// symmetric: the cost of an unwanted prompt is one touch, and the cost of a missing one is
    /// that anyone who walks up to an unlocked Mac can lift a password out of a menu. Someone who
    /// finds the prompt tiresome can turn it off in one click; someone whose password walked out
    /// of the building cannot undo that.
    public static func requireBiometry(
        defaults: UserDefaults = .standard,
        availability: BiometricGate.Availability
    ) -> Bool {
        guard availability.canGate else { return false }
        guard defaults.object(forKey: requireBiometryKey) != nil else { return true }
        return defaults.bool(forKey: requireBiometryKey)
    }

    /// Writes the preference with no authorization of any kind.
    ///
    /// Deliberately not `public`: it is the persistence primitive underneath
    /// ``requestRequireBiometry(_:defaults:gate:reason:completion:)``, and a caller who reaches
    /// past that one reintroduces the hole it closes. Every UI surface goes through the
    /// authenticated entry point.
    static func setRequireBiometry(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: requireBiometryKey)
    }

    /// Does moving from `current` to `requested` weaken the protection, and therefore need the
    /// user to prove who they are first?
    ///
    /// Only one direction does. Turning the requirement **on** adds a check and can never be
    /// worth attacking. Turning it **off** removes the single thing standing between someone at
    /// an unlocked Mac and every stored password — so it has to satisfy the gate it is about to
    /// switch off, or the gate protects the read while nothing protects the gate.
    ///
    /// A machine that cannot evaluate a policy at all is exempt: there is nothing to prove with,
    /// and refusing the change would strand the preference in whatever state it happens to hold.
    public static func downgradeNeedsAuthorization(
        from current: Bool,
        to requested: Bool,
        availability: BiometricGate.Availability
    ) -> Bool {
        guard availability.canGate else { return false }
        return current && !requested
    }

    /// Apply a requested change to the requirement, authenticating the direction that weakens it.
    ///
    /// A cancelled or failed check leaves the requirement exactly as it was. `completion` always
    /// reports the value now **in force** rather than the value requested, so a caller can drive
    /// its switch or menu item straight from the answer instead of assuming the click took
    /// effect. Always called on the main queue.
    public static func requestRequireBiometry(
        _ enabled: Bool,
        defaults: UserDefaults = .standard,
        gate: BiometricGate = .shared,
        reason: String? = nil,
        completion: @escaping (Bool) -> Void
    ) {
        let availability = gate.availability()
        let current = requireBiometry(defaults: defaults, availability: availability)

        func finish() {
            let inForce = requireBiometry(defaults: defaults, availability: gate.availability())
            // A requirement that is now in force has to bite on the next read rather than after
            // the current reuse window drains — including when it stayed on because the user
            // declined to switch it off.
            if inForce {
                gate.invalidate()
            } else {
                gate.notifyStateChanged()
            }
            if Thread.isMainThread {
                completion(inForce)
            } else {
                DispatchQueue.main.async { completion(inForce) }
            }
        }

        guard downgradeNeedsAuthorization(from: current, to: enabled, availability: availability) else {
            setRequireBiometry(enabled, defaults: defaults)
            return finish()
        }

        // Ask now rather than accepting a check from up to 30 seconds ago. That reuse window
        // exists so copying two secrets in a row does not prompt twice; spending it on switching
        // the gate off would hand an attacker the user's own last unlock.
        gate.invalidate()
        gate.authorize(
            reason: reason ?? LocalizationManager.shared.s("secret.auth.disableReason")
        ) { outcome in
            switch outcome {
            case .authorized:
                setRequireBiometry(enabled, defaults: defaults)
            case .cancelled, .failed:
                // The requirement stands. Nothing is written, so a stale completion cannot
                // commit a downgrade the user declined.
                break
            }
            finish()
        }
    }
}
