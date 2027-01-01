import CryptoKit
import Foundation

/// On-disk envelope for snippets. Versioned so future fields can migrate without wiping user data.
public struct SnippetDocument: Codable, Equatable {
    public static let currentSchemaVersion = 3
    public static let defaultGroupName = "General"

    public var schemaVersion: Int
    public var groups: [SnippetGroup]
    public var secrets: [SecretModel]

    // Internal projection into the established whole-library transaction owner. The reserved
    // group is never encoded or offered as a user snippet group.
    static let secretGroupID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    public var transactionGroups: [SnippetGroup] {
        guard !secrets.isEmpty else { return groups }
        return groups + [SnippetGroup(id: Self.secretGroupID, name: "Secrets", symbol: "key.fill",
                                      snippets: secrets.map(\.snippetAdapter))]
    }

    /// Flattened snippets for engine / legacy callers.
    public var snippets: [SnippetModel] {
        transactionGroups.flatMap(\.snippets)
    }

    public init(schemaVersion: Int = SnippetDocument.currentSchemaVersion, groups: [SnippetGroup], secrets: [SecretModel] = []) {
        self.schemaVersion = schemaVersion
        self.secrets = secrets + SnippetStore.expandableSnippets(in: groups)
            .filter(\.isSecret).map(SecretModel.init(migrating:))
        // A reserved-ID group holding real snippets is user data that must not be dropped — but it
        // must not keep the reserved identity either. Retaining it produced a `transactionGroups`
        // projection with two groups sharing one ID, and every mutation that walks that projection
        // resolves a group by `firstIndex(where: { $0.id == ... })`. `encode` already refused such a
        // document, so this could never reach disk; the damage was to the in-memory projection
        // handed to mutations before that refusal. Re-home the snippets under a fresh ID so the
        // reserved ID belongs exclusively to the projection below.
        self.groups = groups.compactMap { group in
            var copy = group
            copy.snippets.removeAll(where: \.isSecret)
            // A matcher copy from `SnippetStore.expandableSnippets` carries composed group
            // affixes in `triggerKeyword`; the document holds the stored trigger.
            copy.snippets = copy.snippets.map(\.unfoldingGroupAffixes)
            guard group.id == Self.secretGroupID else { return copy }
            // Nothing but secrets: this is the projection round-tripping back in, not user data.
            guard !copy.snippets.isEmpty else { return nil }
            copy.id = UUID()
            return copy
        }
    }

    /// Convenience: wrap a flat snippet list in the default group (v1 migration shape).
    public init(schemaVersion: Int = SnippetDocument.currentSchemaVersion, snippets: [SnippetModel]) {
        self.init(schemaVersion: schemaVersion, groups: [SnippetGroup(name: Self.defaultGroupName, snippets: snippets)])
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, groups, snippets, secrets
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        guard version > 0, !(container.contains(.groups) && container.contains(.snippets)) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Invalid or ambiguous library envelope."))
        }
        let decodedGroups: [SnippetGroup]
        if container.contains(.groups) {
            decodedGroups = try container.decode([SnippetGroup].self, forKey: .groups)
        } else if container.contains(.snippets), version < 3 {
            let flat = try container.decode([SnippetModel].self, forKey: .snippets)
            decodedGroups = [SnippetGroup(name: Self.defaultGroupName, snippets: flat)]
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "The library collection is missing."))
        }
        guard !decodedGroups.contains(where: { $0.id == Self.secretGroupID }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "A snippet group uses the reserved secret collection identifier."))
        }
        let decodedSecrets = version == 3 || container.contains(.secrets)
            ? try container.decode([SecretModel].self, forKey: .secrets) : []
        self.init(schemaVersion: version, groups: decodedGroups, secrets: decodedSecrets)
        guard hasUniqueSecretIDs else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                debugDescription: "Secret identifiers must be unique and distinct from snippet identifiers."))
        }
    }

    var hasUniqueSecretIDs: Bool {
        let ids = Set(secrets.map(\.id))
        return ids.count == secrets.count && ids.isDisjoint(with: groups.flatMap(\.snippets).map(\.id))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let normalized = SnippetDocument(schemaVersion: schemaVersion, groups: groups, secrets: secrets)
        guard normalized.hasUniqueSecretIDs,
              !normalized.groups.contains(where: { $0.id == Self.secretGroupID }) else {
            throw EncodingError.invalidValue("secret identifiers", .init(codingPath: encoder.codingPath,
                debugDescription: "Secret identifiers must be unique and distinct from snippet identifiers."))
        }
        try container.encode(max(schemaVersion, Self.currentSchemaVersion), forKey: .schemaVersion)
        try container.encode(normalized.groups, forKey: .groups)
        try container.encode(normalized.secrets, forKey: .secrets)
    }
}

public final class SnippetStore {
    /// Revisions are local to this instance, including when two stores read the same file.
    public let searchCacheIdentity = UUID()
    /// The one store that owns the whole library, and therefore the only one allowed to decide a
    /// keychain secret is orphaned.
    public static let shared: SnippetStore = {
        let store = SnippetStore(
            location: SnippetStore.resolveLocation(defaults: .standard),
            watcherFactory: SnippetStore.defaultWatcherFactory,
            secretPurgeEnabled: true
        )
        store.attachMountCoordinator(.shared)
        store.attachRemoteSubscriptionManager(.shared)
        return store
    }()

    public let secretStore: SecretStore
    /// The mute list, portable preferences, and delivery rules that travel inside a `.devtype`
    /// package. Injected so a relocation moves this store's own sidecars (tests pass private
    /// instances, never `.shared`).
    let muteStore: AppMuteStore
    let preferencesStore: SyncedPreferencesStore
    let injectionPolicyStore: AppInjectionPolicyStore
    let appRuleStore: AppRuleStore?
    /// See `purgeOrphanSecrets`: off for partial / scratch stores, on for `shared`.
    let secretPurgeEnabled: Bool
    /// True for stores owned by `LibraryMountCoordinator`. Secondary mounts never overwrite
    /// `activeLibraryDirectory`, never touch global package sidecars, and never load or store secrets.
    let isSecondaryMount: Bool
    var _mountCoordinator: LibraryMountCoordinator?
    private var mountCoordinatorListenerToken: UUID?
    var _remoteSubscriptionManager: RemoteSubscriptionManager?
    private var remoteSubscriptionListenerToken: UUID?

    public var mountCoordinator: LibraryMountCoordinator? {
        lock.lock()
        defer { lock.unlock() }
        return _mountCoordinator
    }

    public var remoteSubscriptionManager: RemoteSubscriptionManager? {
        lock.lock()
        defer { lock.unlock() }
        return _remoteSubscriptionManager
    }

    /// Attaches (or detaches) a `LibraryMountCoordinator` to merge secondary mounted groups
    /// into this store's read/listener/mutation surface. Ignored on secondary mount stores.
    public func attachMountCoordinator(_ coordinator: LibraryMountCoordinator?) {
        guard !isSecondaryMount else { return }
        lock.lock()
        let previousCoordinator = _mountCoordinator
        let previousToken = mountCoordinatorListenerToken
        _mountCoordinator = coordinator
        mountCoordinatorListenerToken = nil
        _libraryRevision &+= 1
        lock.unlock()

        if let previousCoordinator, let previousToken {
            previousCoordinator.removeChangeListener(token: previousToken)
        }
        if let coordinator {
            let token = coordinator.addChangeListener { [weak self] in
                self?.handleMountedLibrariesChanged()
            }
            lock.lock()
            if _mountCoordinator === coordinator {
                mountCoordinatorListenerToken = token
            } else {
                lock.unlock()
                coordinator.removeChangeListener(token: token)
                return
            }
            lock.unlock()
        }
        handleMountedLibrariesChanged()
    }

    /// Attaches (or detaches) a `RemoteSubscriptionManager` to project read-only remote
    /// subscription groups alongside mounted libraries. Ignored on secondary mount stores.
    public func attachRemoteSubscriptionManager(_ manager: RemoteSubscriptionManager?) {
        guard !isSecondaryMount else { return }
        lock.lock()
        let previousManager = _remoteSubscriptionManager
        let previousToken = remoteSubscriptionListenerToken
        _remoteSubscriptionManager = manager
        remoteSubscriptionListenerToken = nil
        _libraryRevision &+= 1
        lock.unlock()

        if let previousManager, let previousToken {
            previousManager.removeChangeListener(token: previousToken)
        }
        if let manager {
            let token = manager.addChangeListener { [weak self] in
                self?.handleMountedLibrariesChanged()
            }
            lock.lock()
            if _remoteSubscriptionManager === manager {
                remoteSubscriptionListenerToken = token
            } else {
                lock.unlock()
                manager.removeChangeListener(token: token)
                return
            }
            lock.unlock()
        }
        handleMountedLibrariesChanged()
    }

    static func secondaryGroups(
        mountCoordinator: LibraryMountCoordinator?,
        subscriptionManager: RemoteSubscriptionManager?
    ) -> [SnippetGroup] {
        var result: [SnippetGroup] = []
        if let mountCoordinator {
            result.append(contentsOf: mountCoordinator.mountedGroups())
        }
        if let subscriptionManager {
            result.append(contentsOf: subscriptionManager.subscribedGroups())
        }
        return result
    }

    func handleMountedLibrariesChanged() {
        lock.lock()
        _libraryRevision &+= 1
        let primary = _cachedGroups ?? loadGroupsUnlocked()
        let coordinator = _mountCoordinator
        let subscriptionManager = _remoteSubscriptionManager
        let snippetListeners = listeners
        let groupListenersCopy = groupListeners
        lock.unlock()

        let merged = primary + Self.secondaryGroups(
            mountCoordinator: coordinator,
            subscriptionManager: subscriptionManager
        )
        let flat = Self.expandableSnippets(in: merged)
        deliverListenersOnMain { [weak self] in
            for listener in snippetListeners.values { listener(flat) }
            if let self {
                self.notifyGroupListeners(groupListenersCopy, groups: merged, origin: .externalReload)
            } else {
                for listener in groupListenersCopy.values { listener(merged) }
            }
        }
    }

    /// Removes all `SecretModel` / `isSecret` entries and reserved secret groups from `groups`.
    public static func stripSecrets(from groups: [SnippetGroup]) -> [SnippetGroup] {
        groups.compactMap { group in
            guard group.id != SnippetDocument.secretGroupID else { return nil }
            var copy = group
            copy.snippets.removeAll(where: \.isSecret)
            return copy
        }
    }

    /// Takes a safety backup of the current primary library before publishing a group to a shared folder.
    func createPrePublishBackup() throws -> URL {
        lock.lock()
        let current = _cachedGroups ?? loadGroupsUnlocked()
        lock.unlock()
        let encoded = try Self.encodeLibrary(Self.sanitizeGroups(current))
        return try backups.backUp(encoded, kind: .preSaveAs).url
    }

    public enum LoadIssue: Equatable {
        case corrupted(backupURL: URL)
        /// §0.3: the file exists but could not be read at all (I/O error, or an
        /// iCloud item that never materialized). Distinct from `corrupted`: we
        /// have no bytes, so there is nothing to back up.
        case unreadable(path: String, reason: String)
        /// §0.3: the file is present but empty. Surfaced so the UI can warn
        /// before the user saves emptiness over a real library.
        case emptyFile(path: String)
        /// §1.13: iCloud reports unresolved conflict versions for the library.
        case conflicted(path: String, versionCount: Int)
    }

    public enum SaveOutcome: Equatable {
        case saved
        /// The library was written, but the rolling backup of the bytes it replaced was not.
        /// A backup is a safety net for the save, not a precondition of it; the reason is kept
        /// so the caller can say so, and the store has already logged the error.
        case savedWithoutBackup(String)
        case blockedByNewerSchema
        case blockedByRemoteChange
        case failed(String)
        /// Refused before anything touched disk: the library (or one of its per-group files)
        /// would be `byteCount` bytes, over the `limit` every library read enforces, so DevType
        /// could not read it back. The library in memory and on disk is unchanged.
        case libraryTooLarge(byteCount: Int, limit: Int)

        public var didSave: Bool {
            switch self {
            case .saved, .savedWithoutBackup: return true
            case .blockedByNewerSchema, .blockedByRemoteChange, .failed, .libraryTooLarge: return false
            }
        }

        /// The user-facing explanation of a `.libraryTooLarge` refusal.
        public static func libraryTooLargeMessage(
            byteCount: Int,
            limit: Int,
            loc: LocalizationManager = .shared
        ) -> String {
            loc.s(
                "library.save.tooLarge",
                ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file),
                ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)
            )
        }

        /// Stable, content-free label for public diagnostics. The associated failure prose is
        /// retained for user-facing recovery, but can contain a library path or an OS/provider
        /// description and must never be mirrored into a support report.
        public var diagnosticLabel: String {
            switch self {
            case .saved: return "saved"
            case .savedWithoutBackup: return "savedWithoutBackup"
            case .blockedByNewerSchema: return "blockedByNewerSchema"
            case .blockedByRemoteChange: return "blockedByRemoteChange"
            case .failed: return "failed"
            case .libraryTooLarge: return "libraryTooLarge"
            }
        }
    }

    /// Result of `forceOverwriteLibrary(with:)`: whether the replacement landed, and where the
    /// bytes it replaced were kept. `backupURL` is `nil` only when there was nothing to keep — no
    /// file, or one whose bytes were read and were empty. An unreadable file is linked first even
    /// when it is zero length; a missing backup then means nothing was written.
    public struct OverwriteResult: Equatable {
        public let outcome: SaveOutcome
        public let backupURL: URL?
        public var didSave: Bool { outcome.didSave }
    }

    /// Result of `restoreLibrary(fromBackup:)`. `preRestoreBackupURL` holds the library the
    /// restore replaced (`nil` when there was none on disk). `omittedMissingSecretCount` reports
    /// how many secrets in the backup were omitted because their stored values were previously
    /// purged or permanently erased.
    public struct RestoreResult: Equatable {
        public let outcome: SaveOutcome
        public let preRestoreBackupURL: URL?
        /// Secrets in the backup left out because their stored values are gone (purged or
        /// deleted since the backup was taken). Non-zero only when the restore saved.
        public let omittedMissingSecretCount: Int
        /// Trigger conflicts (duplicate, case or prefix shadow, alias collisions included) that a
        /// selective restore created between restored snippets and the library it merged into.
        public let introducedTriggerConflictCount: Int
        public var didRestore: Bool { outcome.didSave }

        public init(
            outcome: SaveOutcome,
            preRestoreBackupURL: URL?,
            omittedMissingSecretCount: Int = 0,
            introducedTriggerConflictCount: Int = 0
        ) {
            self.outcome = outcome
            self.preRestoreBackupURL = preRestoreBackupURL
            self.omittedMissingSecretCount = omittedMissingSecretCount
            self.introducedTriggerConflictCount = introducedTriggerConflictCount
        }
    }

    /// One restorable backup, as "Restore from Backup…" lists it. `snippetCount` comes from the
    /// same versioned decoder a load uses; `nil` means the file does not decode as a library this
    /// version can open, and restoring it is refused.
    public struct LibraryBackup: Equatable {
        public let url: URL
        public let createdAt: Date
        public let kind: LibraryBackupStore.Kind
        public let snippetCount: Int?
    }

    /// Result of a store-owned whole-library read-modify-write.
    ///
    /// `saved` includes the exact current state that was read under `rmwLock` and the exact
    /// candidate committed from it. `rejected` means the caller's precondition no longer held;
    /// no write was attempted. `unchanged` likewise performs no write. Keeping these distinct
    /// prevents stale UI actions and stale undo snapshots from masquerading as successful saves.
    public enum GroupMutationResult: Equatable {
        case saved(before: [SnippetGroup], after: [SnippetGroup])
        case unchanged(current: [SnippetGroup])
        case rejected(current: [SnippetGroup])
        case refused(SaveOutcome)

        public var saveOutcome: SaveOutcome? {
            switch self {
            case .saved, .unchanged: return .saved
            case .rejected: return nil
            case .refused(let outcome): return outcome
            }
        }
    }

    /// Result of deleting one attachment through the library owner.
    ///
    /// Deletion is conditional because a path removed by one edit can be referenced again by a
    /// later edit before post-commit cleanup runs. Callers treat `retainedReferenced` as a
    /// successful cleanup decision, while deferred and failed operations remain retryable.
    public enum ImageCleanupResult: Equatable {
        case removed
        case retainedReferenced
        case deferredRemoteChange
        case failed
    }

    /// Result of an orphan-image sweep gated on verified library authority.
    public enum OrphanImageCleanupResult: Equatable {
        /// The sweep ran (or, for a dry run, was computed) against a verified library.
        case completed(ImageAttachmentStore.OrphanCollectionReport)
        /// The on-disk library changed since it was last read; a reload has been scheduled.
        case deferredRemoteChange
        /// The library is unreadable, blank, conflicted, held, or otherwise not authoritative.
        case refusedUnhealthy
        /// A retained backup could not be scanned for references, so nothing was deleted.
        case refusedUnreadableBackup
        /// A retained backup was written by a newer DevType or exceeds the bounded read, so its
        /// references cannot be vouched for and nothing was deleted.
        case refusedUnsupportedBackup
    }

    /// Deterministic synchronization points for concurrency regression tests. Production leaves
    /// this unset, so the persistence path pays only a lock-and-nil-check at each boundary.
    struct ConcurrencyProbe {
        var mutationDidRead: (() -> Void)?
        var externalReloadWillAcquireMutationLock: (() -> Void)?
        var externalReloadDidAdopt: (() -> Void)?
        var attachmentCleanupWillAcquireMutationLock: (() -> Void)?
        var secretCleanupRetryDidBeginPass: (() -> Void)?

        init(
            mutationDidRead: (() -> Void)? = nil,
            externalReloadWillAcquireMutationLock: (() -> Void)? = nil,
            externalReloadDidAdopt: (() -> Void)? = nil,
            attachmentCleanupWillAcquireMutationLock: (() -> Void)? = nil,
            secretCleanupRetryDidBeginPass: (() -> Void)? = nil
        ) {
            self.mutationDidRead = mutationDidRead
            self.externalReloadWillAcquireMutationLock = externalReloadWillAcquireMutationLock
            self.externalReloadDidAdopt = externalReloadDidAdopt
            self.attachmentCleanupWillAcquireMutationLock = attachmentCleanupWillAcquireMutationLock
            self.secretCleanupRetryDidBeginPass = secretCleanupRetryDidBeginPass
        }
    }

    /// Identifies which trigger slot of a snippet participates in a conflict or is being edited.
    public enum TriggerSlot: Equatable, Hashable {
        case primary
        case alias(raw: String)
    }

    /// A conflict-row action, expressed as an idempotent domain mutation rather than a UI
    /// toggle. The resolver can be stale by the time the user clicks; `disable` still converges
    /// on the requested state if another surface already disabled the snippet.
    public enum TriggerConflictResolutionAction: Equatable {
        case disable
        case delete
        case rename(slot: TriggerSlot, to: String)
        case removeAlias(String)

        /// Compatibility wrapper that forwards primary-trigger renames to `.rename(slot: .primary, to:)`.
        public static func renameTrigger(_ newTrigger: String) -> TriggerConflictResolutionAction {
            .rename(slot: .primary, to: newTrigger)
        }
    }

    /// Stable identity for one rendered occurrence in a malformed library that may contain
    /// duplicate snippet UUIDs. `occurrence` is the zero-based ordinal among snippets with the
    /// same UUID in the same group; the full rendered value is retained as a content fingerprint,
    /// so a reordered, moved, or edited stale row is rejected instead of mutating another entry.
    public struct TriggerConflictTarget: Equatable {
        public let groupID: UUID
        public let snippetID: UUID
        public let occurrence: Int
        let renderedSnippet: SnippetModel

        public init(groupID: UUID, snippet: SnippetModel, occurrence: Int) {
            self.groupID = groupID
            self.snippetID = snippet.id
            self.occurrence = occurrence
            self.renderedSnippet = snippet
        }
    }

    /// The exact persistence result of a trigger-conflict action.
    public enum TriggerConflictResolutionOutcome: Equatable {
        case persisted
        /// The resolver's snapshot was stale, missing, or ambiguous.
        case targetUnavailable
        /// The candidate mutation was not committed. Carries the store's typed reason so the UI
        /// cannot present a refused or failed write as a successful resolution.
        case refused(SaveOutcome)
    }

    /// Storage layout for the active library.
    public enum LibraryLayoutMode: Equatable {
        case monolithicFile
        case directory
    }

    /// Result of migrating a monolithic `snippets.json` into a per-group plain-text directory.
    public struct DirectoryMigrationResult: Equatable {
        public let success: Bool
        public let directoryURL: URL?
        public let preMigrationBackupURL: URL?
        public let message: String?

        public init(
            success: Bool,
            directoryURL: URL?,
            preMigrationBackupURL: URL?,
            message: String?
        ) {
            self.success = success
            self.directoryURL = directoryURL
            self.preMigrationBackupURL = preMigrationBackupURL
            self.message = message
        }
    }

    /// Result of `reloadLibraryFromDisk()`, which always reads directly from disk under `rmwLock`
    /// and validates all group files before clearing any failure latches.
    public enum ReloadResult: Equatable {
        case reloaded(groups: [SnippetGroup])
        case conflicted(versions: [ConflictVersion])
        case empty
        case failed(reason: String, failedFiles: [String])

        public var succeeded: Bool {
            if case .reloaded = self { return true }
            return false
        }
    }

    /// §1.13: one unresolved sync conflict version (iCloud, Dropbox, Syncthing, OneDrive, or Git),
    /// surfaced instead of being silently overwritten.
    public struct ConflictVersion: Equatable {
        public enum Source: String, Codable, Equatable, CaseIterable {
            case iCloud
            case dropbox
            case syncthing
            case oneDrive
            case git
        }

        public let url: URL
        public let modificationDate: Date?
        public let deviceName: String?
        public let source: Source
        public let groupName: String?
        public let targetFileURL: URL?

        public init(
            url: URL,
            modificationDate: Date?,
            deviceName: String?,
            source: Source = .iCloud,
            groupName: String? = nil,
            targetFileURL: URL? = nil
        ) {
            self.url = url
            self.modificationDate = modificationDate
            self.deviceName = deviceName
            self.source = source
            self.groupName = groupName
            self.targetFileURL = targetFileURL
        }
    }

    /// §1.9: a trigger that the matcher will silently shadow, or an unusable trigger.
    /// Reported instead of deleting the snippet.
    public struct TriggerConflict: Equatable {
        public enum Kind: Equatable {
            /// Trigger is empty — the snippet can never fire.
            case emptyTrigger
            /// Two or more snippets resolve to the same matcher key; the first wins.
            case duplicateTrigger
            /// A case-sensitive and a case-insensitive snippet fold to the same key.
            case caseShadow
            /// A shorter trigger that fires without a terminator is a prefix of a longer one,
            /// so the longer trigger can never be typed — the short one always fires first.
            ///
            /// `trigger` holds the shadowing (shorter) trigger; `snippetIDs` / `groupNames`
            /// start with it, followed by every trigger it makes unreachable.
            case prefixShadow
        }

        public let kind: Kind
        /// The matcher key involved (case-folded for case-insensitive snippets).
        public let trigger: String
        public let snippetIDs: [UUID]
        public let groupNames: [String]
        /// `prefixShadow` only: the triggers `trigger` makes unreachable. Naming them is what
        /// makes the warning actionable — a group name does not tell you which trigger is dead.
        public let blockedTriggers: [String]
        /// Parallel to `snippetIDs`: the trigger slot (`.primary` or `.alias(raw:)`) through which
        /// each participant enters this conflict.
        public let triggerSlots: [TriggerSlot]

        public init(
            kind: Kind,
            trigger: String,
            snippetIDs: [UUID],
            groupNames: [String],
            blockedTriggers: [String] = [],
            triggerSlots: [TriggerSlot]? = nil
        ) {
            self.kind = kind
            self.trigger = trigger
            self.snippetIDs = snippetIDs
            self.groupNames = groupNames
            self.blockedTriggers = blockedTriggers
            self.triggerSlots = triggerSlots ?? Array(repeating: .primary, count: snippetIDs.count)
        }

        /// Comma-joined `blockedTriggers`, or `nil` when there are none.
        public var blockedTriggerSummary: String? {
            blockedTriggers.isEmpty ? nil : blockedTriggers.joined(separator: ", ")
        }
    }

    /// §1.10: how an import folds into the existing library.
    public enum ImportMode: Equatable {
        /// Match by trigger inside a same-named group, update in place, append the
        /// rest. Never removes a local snippet. Default.
        case merge
        /// Legacy behaviour: same-named groups are replaced wholesale. Destructive.
        case replaceGroup
        /// Keep local matches unchanged and append only incoming snippets that do not conflict.
        case skipConflicts
        /// Always land in a freshly named group, leaving existing groups untouched.
        case intoNewGroup
    }

    /// §1.10: what an import actually did, so the UI can show a diff.
    public struct ImportSummary: Equatable {
        public let mode: ImportMode
        public let groupsCreated: [String]
        public let groupsUpdated: [String]
        public let snippetsAdded: Int
        public let snippetsUpdated: Int
        public let snippetsUnchanged: Int
        public let outcome: SaveOutcome

        public init(
            mode: ImportMode,
            groupsCreated: [String],
            groupsUpdated: [String],
            snippetsAdded: Int,
            snippetsUpdated: Int,
            snippetsUnchanged: Int,
            outcome: SaveOutcome
        ) {
            self.mode = mode
            self.groupsCreated = groupsCreated
            self.groupsUpdated = groupsUpdated
            self.snippetsAdded = snippetsAdded
            self.snippetsUpdated = snippetsUpdated
            self.snippetsUnchanged = snippetsUnchanged
            self.outcome = outcome
        }
    }

    /// Read-only projection used by import confirmation UI. It is produced by
    /// the same merge implementation that commit uses, so collision scope and
    /// case-folding cannot drift into a second UI-only interpretation.
    public struct ImportPreview: Equatable {
        public enum Status: Equatable {
            case isNew
            case isUpdate
            case isConflict
            case isSkipped
        }

        public struct Item: Equatable {
            public let snippet: SnippetModel
            public let groupName: String
            public let status: Status
        }

        /// The exact parsed payload these rows describe and confirmation commits.
        public let plan: SnippetImporter.ImportPlan
        public let mode: ImportMode
        public let items: [Item]
        public let createdGroupNames: [String]
        /// Per-item diagnostics (skipped, downgraded, translated) carried by the prepared plan.
        public var diagnostics: [SnippetImporter.ImportDiagnostic] { plan.diagnostics }
        public var newCount: Int { items.filter { $0.status == .isNew }.count }
        public var updateCount: Int { items.filter { $0.status == .isUpdate }.count }
        public var conflictCount: Int { items.filter { $0.status == .isConflict }.count }
        public var skippedCount: Int { items.filter { $0.status == .isSkipped }.count }
        public var skippedDiagnosticCount: Int { diagnostics.filter { $0.severity == .skipped }.count }
        public var downgradedDiagnosticCount: Int { diagnostics.filter { $0.severity == .downgraded }.count }
        public var translatedDiagnosticCount: Int { diagnostics.filter { $0.severity == .translated }.count }
        public var needsReviewDiagnosticCount: Int { diagnostics.filter { $0.severity == .needsReview }.count }

        init(
            plan: SnippetImporter.ImportPlan,
            mode: ImportMode = .merge,
            items: [Item],
            createdGroupNames: [String] = []
        ) {
            self.plan = plan
            self.mode = mode
            self.items = items
            self.createdGroupNames = createdGroupNames
        }
    }

    /// Precomputed previews for all three selectable import modes against one
    /// library snapshot so the preview sheet can switch modes in constant time
    /// without re-running collision detection on the main thread.
    public struct ImportPreviewSet: Equatable {
        public let merge: ImportPreview
        public let skipConflicts: ImportPreview
        public let intoNewGroup: ImportPreview

        public var plan: SnippetImporter.ImportPlan { merge.plan }

        public init(
            merge: ImportPreview,
            skipConflicts: ImportPreview,
            intoNewGroup: ImportPreview
        ) {
            self.merge = merge
            self.skipConflicts = skipConflicts
            self.intoNewGroup = intoNewGroup
        }

        public func preview(for mode: ImportMode) -> ImportPreview {
            switch mode {
            case .merge: return merge
            case .skipConflicts: return skipConflicts
            case .intoNewGroup: return intoNewGroup
            case .replaceGroup: return merge
            }
        }
    }

    public struct Location: Equatable {
        public let libraryLocation: LibraryLocation
        public var fileURL: URL { libraryLocation.storageURL }
        /// User explicitly chose this path (iCloud sync folder, Link, Save As).
        public let expectsExistingLibrary: Bool

        public init(libraryLocation: LibraryLocation, expectsExistingLibrary: Bool) {
            self.libraryLocation = libraryLocation
            self.expectsExistingLibrary = expectsExistingLibrary
        }

        public init(fileURL: URL, expectsExistingLibrary: Bool) {
            self.libraryLocation = LibraryLocation.resolve(from: fileURL)
            self.expectsExistingLibrary = expectsExistingLibrary
        }
    }

    /// Progress stage reported by asynchronous library relocations.
    public enum RelocationStage: Equatable {
        case preflight
        case materializing(pendingCount: Int, totalCount: Int)
        case stagingImages(copiedCount: Int, totalCount: Int)
        case committing
    }

    /// Typed reason a library relocation aborted before committing.
    public enum RelocationFailureKind: Equatable {
        case healthBlocked
        case newerSchema
        case unresolvedConflicts
        case materializationTimedOut(pendingFiles: [String])
        case cancelled
        case imageMigrationFailed(ImageAttachmentStore.ImageMigrationResult)
        case concurrentModification
        case writeFailed
        case targetUnreadable
    }

    /// Thread-safe cancellation token for asynchronous library relocation.
    public final class RelocationCancellationToken {
        private let lock = NSLock()
        private var cancelled = false

        public init() {}

        public func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        public var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }
    }

    /// A relocation that was rolled back could not put the destination's secret sync vault back
    /// the way it was. The destination is locked, and `backupURL`, when the destination had a
    /// vault before the move, is the device-local copy of it that was kept.
    public struct SecretSyncVaultRestoreFailure: Equatable {
        /// The destination `secrets.syncvault` that is not in its pre-move state.
        public let vaultURL: URL
        /// The kept backup of the destination's previous vault; `nil` when it had none.
        public let backupURL: URL?

        public init(vaultURL: URL, backupURL: URL?) {
            self.vaultURL = vaultURL
            self.backupURL = backupURL
        }
    }

    /// `message` explains a failure, or — on success — something the user should still know,
    /// such as a local backup that could not be written before a link.
    public struct RelocationResult: Equatable {
        public let success: Bool
        public let backupURL: URL?
        public let message: String?
        public let activeLocation: URL
        public let failureKind: RelocationFailureKind?
        public let imageMigration: ImageAttachmentStore.ImageMigrationResult?
        public let hasLockedSecretSyncVault: Bool
        public let secretSyncVaultRemainedUnlocked: Bool
        public let secretSyncVaultMigrated: Bool
        /// Set when the failed relocation's rollback could not restore the destination's vault.
        public let secretSyncVaultRestoreFailure: SecretSyncVaultRestoreFailure?

        public init(
            success: Bool,
            backupURL: URL?,
            message: String?,
            activeLocation: URL,
            failureKind: RelocationFailureKind? = nil,
            imageMigration: ImageAttachmentStore.ImageMigrationResult? = nil,
            hasLockedSecretSyncVault: Bool = false,
            secretSyncVaultRemainedUnlocked: Bool = false,
            secretSyncVaultMigrated: Bool = false,
            secretSyncVaultRestoreFailure: SecretSyncVaultRestoreFailure? = nil
        ) {
            self.success = success
            self.backupURL = backupURL
            self.message = message
            self.activeLocation = activeLocation
            self.failureKind = failureKind
            self.imageMigration = imageMigration
            self.hasLockedSecretSyncVault = hasLockedSecretSyncVault
            self.secretSyncVaultRemainedUnlocked = secretSyncVaultRemainedUnlocked
            self.secretSyncVaultMigrated = secretSyncVaultMigrated
            self.secretSyncVaultRestoreFailure = secretSyncVaultRestoreFailure
        }
    }

    public enum DeviceStateKey {
        public static let storeLocationPath = "devtype.storeFileURL"
    }

    public static let storeDirEnvKey = "DEVTYPE_STORE_DIR"
    public static let syncedFileName = "DevType-snippets.json"
    public static let syncedPackageName = LibraryPackage.defaultPackageName

    /// §2.5: watcher events are coalesced over this window before any disk work happens.
    public static let externalChangeDebounce: TimeInterval = 0.25

    /// §0.3: bounded wait for `startDownloadingUbiquitousItem` to materialize the file.
    public static let ubiquitousDownloadTimeout: TimeInterval = 2.0

    /// Bounded wait for iCloud materialization during user-initiated library relocation.
    public static let relocationMaterializationTimeout: TimeInterval = 30.0

    enum FileDigest: Equatable {
        case absent
        case unreadable
        case sha(String)
    }

    let lock = NSLock()
    /// Dedicated lock for `_saveBlocked` — NSLock is not re-entrant, so we
    /// cannot reuse `lock` here: `loadGroupsUnlocked` holds `lock` and calls
    /// `writeGroupsToDisk`, which also needs to touch `_saveBlocked`.
    /// Lock ordering rule: `lock` may be held while acquiring `saveBlockLock`,
    /// but never the reverse.
    let saveBlockLock = NSLock()
    /// Origin of a `groupListeners` notification so observers such as `SecretSyncCoordinator` can
    /// distinguish verified local user mutations from package relocations, external reloads,
    /// iCloud conflict adoptions, and remote secret-sync reconciliation writes.
    public enum GroupChangeOrigin: Equatable {
        case initial
        case localMutation
        case externalReload
        case conflictResolution
        case relocation
        case remoteSyncApply
    }

    private let groupNotificationOriginLock = NSLock()
    private var _currentGroupNotificationOrigin: GroupChangeOrigin = .initial

    /// Origin of the `groupListeners` delivery currently executing, or `.initial` outside delivery.
    public var currentGroupNotificationOrigin: GroupChangeOrigin {
        groupNotificationOriginLock.lock()
        defer { groupNotificationOriginLock.unlock() }
        return _currentGroupNotificationOrigin
    }

    func notifyGroupListeners(
        _ listeners: [UUID: ([SnippetGroup]) -> Void],
        groups: [SnippetGroup],
        origin: GroupChangeOrigin
    ) {
        groupNotificationOriginLock.lock()
        let previous = _currentGroupNotificationOrigin
        _currentGroupNotificationOrigin = origin
        groupNotificationOriginLock.unlock()
        defer {
            groupNotificationOriginLock.lock()
            _currentGroupNotificationOrigin = previous
            groupNotificationOriginLock.unlock()
        }
        for listener in listeners.values {
            listener(groups)
        }
    }

    var listeners: [UUID: ([SnippetModel]) -> Void] = [:]
    var groupListeners: [UUID: ([SnippetGroup]) -> Void] = [:]
    /// §1.4: lets the UI surface a save that never landed.
    var saveFailureListeners: [UUID: (SaveOutcome?) -> Void] = [:]
    /// Advisory listener for rolling backup failures on saves that did land (`.savedWithoutBackup`).
    var backupWarningListeners: [UUID: (String?) -> Void] = [:]
    /// §1.13: lets the UI surface an iCloud conflict instead of losing a side.
    var conflictListeners: [UUID: ([ConflictVersion]) -> Void] = [:]
    /// Bumps `_libraryRevision` on every assignment, including the ones a future caller
    /// adds. Search's index cache keys on that counter instead of hashing every group and
    /// snippet to discover nothing changed — which it did on every keystroke in the command
    /// palette, at 627 µs per keystroke on a 2,000-snippet library.
    var _cachedGroups: [SnippetGroup]? {
        didSet { _libraryRevision &+= 1 }
    }
    /// Monotonic, in-process only. Never persisted: it answers "is this the same library I
    /// indexed a moment ago", which is a question about this process's memory.
    var _libraryRevision: UInt64 = 0
    var _lastLoadIssue: LoadIssue?
    var _saveBlocked: SaveOutcome?
    /// §0.3: latched when the library on disk could not be read/decoded. Blocks
    /// every save (including forced ones) until a clean reload or an explicit
    /// `clearLibraryReadFailure()` / `forceOverwriteLibrary(...)`.
    var _hardFailure: SaveOutcome?
    var _lastSaveFailure: SaveOutcome?
    var _lastBackupWarning: String?
    var _pendingConflicts: [ConflictVersion] = []
    /// Count only: account identifiers and values never cross the SecretStore boundary.
    var _pendingSecretCleanupCount = 0

    var libraryLocation: LibraryLocation
    var fileURL: URL { libraryLocation.storageURL }
    var expectsExistingLibrary: Bool
    /// Absent-library examples are written in `loadGroupsUnlocked` only when this is true.
    /// A caller that may reject its first mutation sets this false so the examples stay
    /// in memory until a save commits.
    let persistAbsentLibrarySeed: Bool
    let deviceDefaults: UserDefaults
    private let localSupportDirectory: URL
    var localDefaultURL: URL { localSupportDirectory.appendingPathComponent("snippets.json") }
    /// Every copy this store keeps of a library file it is about to replace: rolling copies from
    /// saves, and the one-off safety copies taken before an overwrite, restore or relocation.
    let backups: LibraryBackupStore
    /// Device-local last-synced base snapshots for three-way conflict merges (never synced).
    let baseSnapshots: SyncBaseSnapshotStore
    var conflictRecoveryRoot: URL {
        localSupportDirectory.appendingPathComponent("ConflictRecovery", isDirectory: true)
    }
    let conflictRecoveryPruneQueue = DispatchQueue(
        label: "devtype.store.conflict-recovery-prune",
        qos: .utility
    )
    let conflictRecoveryPruneLock = NSLock()
    var _lastConflictRecoveryPrune: LibraryConflictRecovery.PruneReport?
    /// Test seam for injecting synthetic `NSFileVersion` conflict snapshots in unit tests.
    var iCloudConflictVersionsProvider: (URL) -> [CapturedICloudVersion] = SnippetStore.defaultICloudConflictVersions(at:)

    let watcherFactory: (URL) -> StoreWatching?
    var watcher: StoreWatching?
    let digestLock = NSLock()
    var savedDigest: FileDigest = .absent
    /// Per-file SHA-256 digests keyed by relative path for directory-backed libraries.
    /// Guarded by `digestLock`.
    var savedFileDigests: [String: FileDigest] = [:]
    /// The orphan-secret cleanup hold (`SnippetStore+SecretCleanupHold.swift`). Guarded by
    /// `digestLock`; changed only through `updateCleanupHold`.
    var cleanupHold = SecretCleanupHold()
    /// Where the hold's record survives relaunch. Nil for stores that do not own the library:
    /// importer scratch stores, and stores that opt out.
    let secretCleanupHoldDirectory: URL?
    /// Serializes record writes so the file always ends at the latest in-memory state.
    let cleanupHoldRecordLock = NSLock()

    /// Serializes read-modify-write mutations (`importGroups`, `saveSnippets`) and
    /// the sanitize→write→cache-commit tail of every direct `saveGroups`.
    /// The per-call `lock` cannot span an RMW — `loadGroups()` and `saveGroups()`
    /// acquire it internally and unfair locks are not reentrant — so two
    /// overlapping merges both computed against the same cached baseline and the
    /// later write silently dropped the earlier one's groups. The on-disk digest
    /// guard does not catch this either: it defends against *external* writers,
    /// and every successful in-process write refreshes the digest that the check
    /// compares against.
    ///
    /// `saveGroups` is included so a direct save computed from a stale snapshot cannot
    /// interleave its file/cache commit with a logical mutation. Secret cleanup is deliberately
    /// excluded: securityd can stall indefinitely, so cleanup runs single-flight on its own queue
    /// and re-reads this store's canonical committed live-ID projection before each deletion.
    ///
    /// Listener notifications are captured under `rmwLock` and delivered only after
    /// `rmwLock` is released (always on the main thread when mutated from a background
    /// queue), avoiding lock contention and reentrant deadlocks.
    let rmwLock = NSLock()

    /// Dedicated serial utility queue for asynchronous UI mutations (`mutateGroupsAsync`,
    /// `replaceGroupsAsync`, `resolveTriggerConflictAsync`, `resetToDefaultsAsync`, and
    /// background image staging). Keeps full-library JSON encoding, SHA-256 hashing,
    /// rolling backups, and `NSFileCoordinator` off the main thread while preserving
    /// FIFO ordering of user actions.
    public let mutationQueue = DispatchQueue(
        label: "devtype.store.mutation",
        qos: .utility
    )

    private let concurrencyProbeLock = NSLock()
    private var concurrencyProbe: ConcurrencyProbe?
    let secretCleanupRetryStateLock = NSLock()
    /// Covers the destructive sweep itself, including direct test/maintenance calls. The request
    /// queue is serial, but this also prevents a synchronous retry from racing that worker.
    let secretCleanupExecutionLock = NSLock()
    var secretCleanupRetryRunning = false
    var secretCleanupRetryNeedsTrailingPass = false
    var secretCleanupRetryCompletions: [(SecretStore.PurgeSummary) -> Void] = []
    let secretCleanupRetryQueue = DispatchQueue(
        label: "devtype.store.secret-cleanup",
        qos: .utility
    )

    /// §2.5: reentrancy guard. Set for the duration of an external-state apply so a
    /// watcher event produced by that apply cannot recurse back into `reloadFromDisk`.
    let externalStateLock = NSLock()
    var _isApplyingExternalState = false
    var externalChangeGeneration: UInt64 = 0
    /// §2.5: digest work (full-file read + SHA256) runs here, never on main.
    let coalesceQueue = DispatchQueue(label: "devtype.store.external", qos: .utility)

    /// §1.5: usage counters live in a coalesced sidecar, not in the library file.
    /// Assignable so tests can point at a temp file.
    public var usageStatsStore: UsageStatsStore = .shared

    // MARK: - Active location registry (§3.7)

    private static let activeDirectoryLock = NSLock()
    private static var _activeLibraryDirectory: URL?

    /// §3.7: directory holding the most recently initialized/relocated library.
    /// `ImageAttachmentStore` follows this so image attachments travel with the
    /// library instead of being frozen at first access.
    public static var activeLibraryDirectory: URL? {
        activeDirectoryLock.lock()
        defer { activeDirectoryLock.unlock() }
        return _activeLibraryDirectory
    }

    static func setActiveLibraryDirectory(_ url: URL?) {
        activeDirectoryLock.lock()
        _activeLibraryDirectory = url
        activeDirectoryLock.unlock()
    }

    /// Set when the last disk load recovered from corrupt JSON. Cleared after UI consumes it.
    public var lastLoadIssue: LoadIssue? {
        lock.lock()
        defer { lock.unlock() }
        return _lastLoadIssue
    }

    /// The directory where device-local three-way sync base snapshots are stored.
    public var syncBaseSnapshotDirectory: URL { baseSnapshots.directory }

    /// Loads the stored base snapshot for the active library path, if present.
    public func currentBaseSnapshot() -> SnippetDocument? {
        baseSnapshots.load(for: fileURL)
    }

    public var activeLibraryLocation: LibraryLocation { libraryLocation }

    public var activeLocationURL: URL { fileURL }

    public var layoutMode: LibraryLayoutMode {
        libraryLocation.isDirectory || LibraryDirectoryFormat.isDirectoryLibrary(at: fileURL)
            ? .directory
            : .monolithicFile
    }

    /// The active `.devtype` package directory when the store is backed by a package bundle,
    /// or `nil` for local default and legacy loose-file locations.
    public var activePackageURL: URL? { libraryLocation.packageURL }

    /// User-facing location URL: the `.devtype` package bundle when synced as a package,
    /// otherwise the raw `snippets.json` / legacy `.json` file URL.
    public var activeDisplayLocationURL: URL { libraryLocation.displayURL }

    /// True when the store is currently linked to a legacy loose `snippets.json` / `DevType-snippets.json`
    /// sync file outside a `.devtype` package bundle and can be migrated.
    public var isUsingLegacyLooseSyncLocation: Bool {
        expectsExistingLibrary && libraryLocation.isLegacyLooseSnippetsLocation
    }

    public var isUsingConfiguredLocation: Bool { expectsExistingLibrary }

    public var allSnippets: [SnippetModel] {
        loadSnippets()
    }

    /// Kept as the name most of the engine already reaches for; `SupportDirectory` owns
    /// the resolution.
    public static var defaultLocalSupportDirectory: URL { SupportDirectory.devType }

    public static func resolveLocation(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> Location {
        if let dir = environment[storeDirEnvKey], !dir.isEmpty {
            let fileURL = URL(fileURLWithPath: dir, isDirectory: true)
                .appendingPathComponent("snippets.json")
            return Location(
                libraryLocation: .monolithicFile(fileURL),
                expectsExistingLibrary: false
            )
        }
        if let path = defaults.string(forKey: DeviceStateKey.storeLocationPath), !path.isEmpty {
            let resolved = LibraryLocation.resolve(from: URL(fileURLWithPath: path))
            return Location(libraryLocation: resolved, expectsExistingLibrary: true)
        }
        return Location(
            libraryLocation: .monolithicFile(
                defaultLocalSupportDirectory.appendingPathComponent("snippets.json")
            ),
            expectsExistingLibrary: false
        )
    }

    public static func defaultWatcherFactory(_ fileURL: URL) -> StoreWatching? {
        let location = LibraryLocation.resolve(from: fileURL)
        if location.isDirectory {
            let rootWatcher = DirectoryWatcher(directoryURL: location.rootDirectory)
            let groupsWatcher = DirectoryWatcher(
                directoryURL: LibraryDirectoryFormat.groupsDirectoryURL(in: location.rootDirectory)
            )
            var watchers: [StoreWatching] = [rootWatcher, groupsWatcher]
            if isUbiquitousLocation(location.storageURL) {
                watchers.append(MetadataQueryWatcher(fileURL: location.storageURL))
            }
            return CompositeWatcher(watchers)
        }
        let directoryWatcher = DirectoryWatcher(directoryURL: location.rootDirectory)
        guard isUbiquitousLocation(location.storageURL) else { return directoryWatcher }
        return CompositeWatcher([directoryWatcher, MetadataQueryWatcher(fileURL: location.storageURL)])
    }

    static func isUbiquitousLocation(_ fileURL: URL) -> Bool {
        if let values = try? fileURL.resourceValues(forKeys: [.isUbiquitousItemKey]),
           values.isUbiquitousItem == true {
            return true
        }
        let directory = fileURL.deletingLastPathComponent()
        if let values = try? directory.resourceValues(forKeys: [.isUbiquitousItemKey]),
           values.isUbiquitousItem == true {
            return true
        }
        let path = fileURL.path
        return path.contains("com~apple~CloudDocs") || path.contains("/Mobile Documents/")
    }

    public convenience init() {
        self.init(fileURL: nil)
    }

    /// Tests and harnesses: pass a temp-file URL; omit for default Application Support location.
    public convenience init(fileURL: URL? = nil, deviceDefaults: UserDefaults = .standard) {
        if let fileURL {
            let resolved = LibraryLocation.resolve(from: fileURL)
            try? FileManager.default.createDirectory(at: resolved.rootDirectory, withIntermediateDirectories: true)
            self.init(
                location: Location(libraryLocation: resolved, expectsExistingLibrary: false),
                deviceDefaults: deviceDefaults,
                watcherFactory: { _ in nil }
            )
        } else {
            self.init(
                location: SnippetStore.resolveLocation(defaults: deviceDefaults),
                deviceDefaults: deviceDefaults,
                watcherFactory: SnippetStore.defaultWatcherFactory
            )
        }
    }

    public init(
        location: Location,
        deviceDefaults: UserDefaults = .standard,
        localSupportDirectory: URL = SnippetStore.defaultLocalSupportDirectory,
        watcherFactory: @escaping (URL) -> StoreWatching? = { _ in nil },
        secretStore: SecretStore = .shared,
        secretPurgeEnabled: Bool = false,
        persistAbsentLibrarySeed: Bool = true,
        maintainsSecretCleanupHold: Bool? = nil,
        secretCleanupHoldDirectory: URL = SnippetStore.defaultSecretCleanupHoldDirectory,
        muteStore: AppMuteStore = .shared,
        preferencesStore: SyncedPreferencesStore = .shared,
        injectionPolicyStore: AppInjectionPolicyStore = .shared,
        appRuleStore: AppRuleStore? = nil,
        isSecondaryMount: Bool = false
    ) {
        self.secretStore = secretStore
        self.muteStore = muteStore
        self.preferencesStore = preferencesStore
        self.injectionPolicyStore = injectionPolicyStore
        // The process-wide rule store backs the process-wide mute and delivery stores, so it
        // follows only a library that uses one of those. A store given its own sidecar stores
        // must not move the rules everything else reads.
        self.appRuleStore = appRuleStore
            ?? (muteStore === AppMuteStore.shared || injectionPolicyStore === AppInjectionPolicyStore.shared
                ? .shared : nil)
        self.isSecondaryMount = isSecondaryMount
        self.secretPurgeEnabled = isSecondaryMount ? false : secretPurgeEnabled
        // Every store that owns the user's library keeps the record, whether or not it purges:
        // the CLI writes the library too, and the app must still see the hold afterwards.
        self.secretCleanupHoldDirectory = (!isSecondaryMount && (maintainsSecretCleanupHold ?? secretPurgeEnabled))
            ? secretCleanupHoldDirectory : nil
        self.libraryLocation = location.libraryLocation
        self.expectsExistingLibrary = location.expectsExistingLibrary
        self.persistAbsentLibrarySeed = persistAbsentLibrarySeed
        self.deviceDefaults = deviceDefaults
        self.localSupportDirectory = localSupportDirectory
        self.watcherFactory = watcherFactory
        let backups = LibraryBackupStore(
            directory: localSupportDirectory.appendingPathComponent("Backups", isDirectory: true)
        )
        self.backups = backups
        self.baseSnapshots = SyncBaseSnapshotStore(
            directory: localSupportDirectory.appendingPathComponent("SyncBaseSnapshots", isDirectory: true)
        )

        // Before the first load: a hold from an earlier launch must decide that load.
        restoreCleanupHoldFromRecord()
        let loaded = Self.loadFrom(location, backups: backups)
        // `loaded.groups` is the default `[]` when decoding never produced a library.
        // Publishing that makes `committedLiveSecretIDs()` an empty set, so a later
        // purge treats every keychain account as an orphan. Leave the cache nil —
        // distinct from a decoded empty library — for every hard failure, not only
        // a blank file. The latch, digest, and load issue are still recorded.
        if loaded.decodeSucceeded {
            let adoptedGroups = isSecondaryMount ? Self.stripSecrets(from: loaded.groups) : loaded.groups
            _cachedGroups = adoptedGroups
            if loaded.conflicts.isEmpty && loaded.hardFailure == nil && loaded.blocked == nil {
                baseSnapshots.save(groups: adoptedGroups, for: location.fileURL)
            }
        }
        _lastLoadIssue = loaded.loadIssue
        _pendingConflicts = loaded.conflicts
        saveBlockLock.lock()
        _saveBlocked = loaded.hardFailure ?? loaded.blocked
        _hardFailure = loaded.hardFailure
        if loaded.hardFailure == nil && loaded.blocked == .blockedByNewerSchema {
            _lastSaveFailure = .blockedByNewerSchema
        }
        saveBlockLock.unlock()
        recordLoadedDigest(loaded)

        // §0.3: only re-enter the load path to seed a genuinely absent local
        // library. A hard failure or blank file must not be re-read (a hard
        // failure would take a second backup) and must never be "recovered" by
        // writing demo snippets.
        if !loaded.fileWasPresent && !expectsExistingLibrary && loaded.hardFailure == nil {
            _cachedGroups = loadGroupsUnlocked()
        }

        self.watcher = watcherFactory(fileURL)
        startWatching()
        if !isSecondaryMount {
            Self.setActiveLibraryDirectory(libraryLocation.rootDirectory)
        }
        if loaded.decodeSucceeded, libraryLocation.packageURL != nil {
            if isSecondaryMount {
                ImageAttachmentStore(directory: libraryLocation.effectiveImagesDirectory)
                    .prefetchReferencedImages(in: _cachedGroups ?? [])
                RichTextDocumentStore(directory: libraryLocation.effectiveRichTextDirectory)
                    .prefetchReferencedPackages(in: _cachedGroups ?? [])
            } else {
                ImageAttachmentStore.shared.prefetchReferencedImages(in: loaded.groups)
                RichTextDocumentStore.shared.prefetchReferencedPackages(in: loaded.groups)
            }
        }
        // Deferred, backup-aware image, RTFD, and secret GC: once pruning drops the last backup that
        // references an attachment or deleted secret, the orphaned asset is collected — through
        // the same health and hold gates as manual cleanup.
        backups.onDidPrune = { [weak self] _ in
            guard let self else { return }
            _ = self.collectDeferredOrphanedImages()
            _ = self.collectDeferredOrphanedRTFDPackages()
            if self.secretPurgeEnabled {
                self.requestOrphanSecretCleanupRetry()
            }
        }

        // §0.3: an evicted iCloud library materializes in the background; pick it
        // up and announce it when it lands instead of having blocked init for it.
        if Self.isPotentiallyMaterializing(fileURL) {
            scheduleMaterializationReload()
        }
    }

    deinit {
        watcher?.stop()
        if let coordinator = _mountCoordinator, let token = mountCoordinatorListenerToken {
            coordinator.removeChangeListener(token: token)
        }
        if let manager = _remoteSubscriptionManager, let token = remoteSubscriptionListenerToken {
            manager.removeChangeListener(token: token)
        }
    }

    func installConcurrencyProbeForTesting(_ probe: ConcurrencyProbe?) {
        concurrencyProbeLock.lock()
        concurrencyProbe = probe
        concurrencyProbeLock.unlock()
    }

    func invokeConcurrencyProbe(_ keyPath: KeyPath<ConcurrencyProbe, (() -> Void)?>) {
        concurrencyProbeLock.lock()
        let callback = concurrencyProbe?[keyPath: keyPath]
        concurrencyProbeLock.unlock()
        callback?()
    }

    // MARK: Background materialization wait (§0.3)

    /// Serial utility queue for the post-launch iCloud wait. Deliberately separate
    /// from `coalesceQueue`: a pending download parks here for up to
    /// `ubiquitousDownloadTimeout` and must not delay external-change coalescing.
    let materializeQueue = DispatchQueue(label: "devtype.store.materialize", qos: .utility)
    /// Dedicated queue for user-initiated asynchronous library relocations.
    let relocationQueue = DispatchQueue(label: "devtype.store.relocation", qos: .userInitiated)
    let materializationLock = NSLock()
    /// Monotonic token so overlapping schedules collapse into one live poll.
    var materializationGeneration: UInt64 = 0
}
