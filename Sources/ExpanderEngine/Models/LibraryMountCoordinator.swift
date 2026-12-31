import Foundation

/// Runtime health of a mounted secondary folder, package, or JSON file.
///
/// Failures here are strictly isolated to the mount and never block saves to
/// the primary personal library.
public enum MountHealthStatus: Equatable, Sendable {
    case available
    case disabled
    case unavailable(reason: String)
    case corrupted(reason: String)
    case conflicted(versionCount: Int)

    public var isHealthy: Bool {
        self == .available
    }

    public var hasWarning: Bool {
        switch self {
        case .unavailable, .corrupted, .conflicted:
            return true
        case .available, .disabled:
            return false
        }
    }

    public var statusDetail: String? {
        switch self {
        case .available, .disabled:
            return nil
        case .unavailable(let reason), .corrupted(let reason):
            return reason
        case .conflicted(let versionCount):
            return LocalizationManager.shared.s("mount.status.conflicted", versionCount)
        }
    }
}

/// Snapshot of one mounted secondary library for sidebar badges and Preferences UI.
public struct MountedLibraryState: Equatable, Identifiable {
    public var id: UUID { record.id }
    public let record: MountedLibraryRecord
    public let location: LibraryLocation
    public let status: MountHealthStatus
    public let groupCount: Int
    public let snippetCount: Int

    public init(
        record: MountedLibraryRecord,
        location: LibraryLocation,
        status: MountHealthStatus,
        groupCount: Int,
        snippetCount: Int
    ) {
        self.record = record
        self.location = location
        self.status = status
        self.groupCount = groupCount
        self.snippetCount = snippetCount
    }
}

/// Outcome of publishing a personal group into a shared per-group directory and mounting it.
public struct MountPublishResult: Equatable {
    public let success: Bool
    public let record: MountedLibraryRecord?
    public let backupURL: URL?
    public let omittedSecretCount: Int
    public let message: String?

    public init(
        success: Bool,
        record: MountedLibraryRecord?,
        backupURL: URL?,
        omittedSecretCount: Int = 0,
        message: String? = nil
    ) {
        self.success = success
        self.record = record
        self.backupURL = backupURL
        self.omittedSecretCount = omittedSecretCount
        self.message = message
    }
}

/// Coordinates secondary mounted libraries (`.devtype` packages, per-group directories,
/// and standalone `.json` files) alongside the primary personal `SnippetStore`.
///
/// Each enabled mount owns an isolated, lightweight `SnippetStore` with
/// `secretPurgeEnabled: false` and `isSecondaryMount: true` so personal Keychain secrets
/// and package sidecars remain strictly bound to the primary library.
public final class LibraryMountCoordinator {
    public static let shared = LibraryMountCoordinator()

    private final class MountedInstance {
        var record: MountedLibraryRecord
        var location: LibraryLocation
        var store: SnippetStore?
        var groupListenerToken: UUID?
        var failureListenerToken: UUID?
        var conflictListenerToken: UUID?
        var reconnectWatcher: StoreWatching?

        init(record: MountedLibraryRecord, location: LibraryLocation) {
            self.record = record
            self.location = location
        }

        func teardownStore() {
            if let store {
                if let token = groupListenerToken { store.removeListener(token: token) }
                if let token = failureListenerToken { store.removeListener(token: token) }
                if let token = conflictListenerToken { store.removeListener(token: token) }
            }
            groupListenerToken = nil
            failureListenerToken = nil
            conflictListenerToken = nil
            store = nil
            reconnectWatcher?.stop()
            reconnectWatcher = nil
        }
    }

    private let lock = NSLock()
    public let registry: MountedLibraryRegistry
    private let supportRoot: URL
    private let watcherFactory: (URL) -> StoreWatching?
    private let reconnectQueue = DispatchQueue(label: "devtype.mount.reconnect", qos: .utility)

    private var instances: [UUID: MountedInstance] = [:]
    private var orderedIDs: [UUID] = []
    private var changeListeners: [UUID: () -> Void] = [:]

    public init(
        registry: MountedLibraryRegistry = .shared,
        supportRoot: URL = SupportDirectory.devType,
        watcherFactory: @escaping (URL) -> StoreWatching? = SnippetStore.defaultWatcherFactory
    ) {
        self.registry = registry
        self.supportRoot = supportRoot
        self.watcherFactory = watcherFactory
        bootstrapFromRegistry()
    }

    deinit {
        lock.lock()
        let all = Array(instances.values)
        instances.removeAll()
        orderedIDs.removeAll()
        lock.unlock()
        for instance in all {
            instance.teardownStore()
        }
    }

    // MARK: - Listeners

    @discardableResult
    public func addChangeListener(_ listener: @escaping () -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        changeListeners[token] = listener
        lock.unlock()
        return token
    }

    public func removeChangeListener(token: UUID) {
        lock.lock()
        changeListeners.removeValue(forKey: token)
        lock.unlock()
    }

    private func notifyChangeListeners() {
        lock.lock()
        let callbacks = Array(changeListeners.values)
        lock.unlock()
        for callback in callbacks {
            callback()
        }
    }

    // MARK: - Lifecycle & Registration

    private func bootstrapFromRegistry() {
        let records = registry.records()
        for record in records {
            let instance = buildInstance(for: record)
            lock.lock()
            instances[record.id] = instance
            orderedIDs.append(record.id)
            lock.unlock()
        }
    }

    /// Mounts a local folder, `.devtype` package, or `.json` file.
    @discardableResult
    public func mount(
        url: URL,
        displayName: String? = nil,
        accessMode: MountedLibraryAccessMode = .readOnly
    ) throws -> MountedLibraryRecord {
        let record = MountedLibraryRecord(
            url: url,
            displayName: displayName,
            accessMode: accessMode,
            isEnabled: true
        )
        let (stored, inserted) = try registry.add(record)
        if inserted {
            let instance = buildInstance(for: stored)
            lock.lock()
            instances[stored.id] = instance
            orderedIDs.append(stored.id)
            lock.unlock()
            notifyChangeListeners()
        } else if stored.accessMode != accessMode || !stored.isEnabled {
            var updated = stored
            updated.accessMode = accessMode
            updated.isEnabled = true
            try setRecord(updated)
            return updated
        }
        return stored
    }

    /// Unmounts and removes a secondary library from the device-local registry.
    public func unmount(id: UUID) throws {
        _ = try registry.remove(id: id)
        lock.lock()
        let removed = instances.removeValue(forKey: id)
        orderedIDs.removeAll { $0 == id }
        lock.unlock()
        removed?.teardownStore()
        notifyChangeListeners()
    }

    /// Updates a mount's access mode (`.readOnly` or `.readWrite`).
    public func setAccessMode(_ mode: MountedLibraryAccessMode, for id: UUID) throws {
        guard var record = registry.record(id: id) else { return }
        guard record.accessMode != mode else { return }
        record.accessMode = mode
        try setRecord(record)
    }

    /// Enables or disables a mount without removing it from the registry.
    public func setEnabled(_ enabled: Bool, for id: UUID) throws {
        guard var record = registry.record(id: id) else { return }
        guard record.isEnabled != enabled else { return }
        record.isEnabled = enabled
        try setRecord(record)
    }

    /// Updates a mount's display name.
    public func setDisplayName(_ displayName: String, for id: UUID) throws {
        guard var record = registry.record(id: id) else { return }
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, record.displayName != trimmed else { return }
        record.displayName = trimmed
        try setRecord(record)
    }

    private func setRecord(_ updated: MountedLibraryRecord) throws {
        try registry.update(updated)
        lock.lock()
        let existing = instances[updated.id]
        lock.unlock()
        existing?.teardownStore()

        let replacement = buildInstance(for: updated)
        lock.lock()
        instances[updated.id] = replacement
        if !orderedIDs.contains(updated.id) {
            orderedIDs.append(updated.id)
        }
        lock.unlock()
        notifyChangeListeners()
    }

    /// Forces a disk reload for one mount (re-attaching its store if an offline folder returned).
    public func reloadMount(id: UUID) {
        lock.lock()
        guard let instance = instances[id] else {
            lock.unlock()
            return
        }
        let record = instance.record
        let existingStore = instance.store
        lock.unlock()

        guard record.isEnabled else { return }

        let targetExists = FileManager.default.fileExists(atPath: record.url.path)
        if let existingStore {
            if targetExists {
                _ = existingStore.reloadLibraryFromDisk()
            } else {
                // Path went offline: detach active store and start reconnect watcher.
                let replacement = buildInstance(for: record)
                lock.lock()
                let old = instances[id]
                instances[id] = replacement
                lock.unlock()
                old?.teardownStore()
            }
            notifyChangeListeners()
        } else if targetExists {
            // Offline folder returned: attach a live store and reload automatically.
            let replacement = buildInstance(for: record)
            lock.lock()
            let old = instances[id]
            instances[id] = replacement
            lock.unlock()
            old?.teardownStore()
            notifyChangeListeners()
        }
    }

    /// Reloads all enabled mounts from disk.
    public func reloadAllMounts() {
        lock.lock()
        let ids = orderedIDs
        lock.unlock()
        for id in ids {
            reloadMount(id: id)
        }
    }

    // MARK: - Merged Group & State Projection

    /// Returns all groups from enabled, healthy mounts tagged with runtime `MountOrigin` metadata.
    /// Any `SecretModel` / `isSecret` entries are stripped so secrets never enter from mounts.
    public func mountedGroups() -> [SnippetGroup] {
        let snapshots = activeStoreSnapshots()
        var merged: [SnippetGroup] = []
        for entry in snapshots {
            let status = computeHealthStatus(for: entry.record, store: entry.store)
            guard status.isHealthy, let store = entry.store else { continue }
            let rawGroups = SnippetStore.stripSecrets(from: store.loadGroups())
            let origin = makeOrigin(for: entry.record, location: entry.location)
            merged.append(contentsOf: Self.tagGroups(rawGroups, origin: origin))
        }
        return merged
    }

    /// Returns current status snapshots for all registered mounts (including disabled and unavailable ones).
    public func mountStates() -> [MountedLibraryState] {
        let snapshots = allStoreSnapshots()
        return snapshots.map { entry in
            let status = computeHealthStatus(for: entry.record, store: entry.store)
            let groups: [SnippetGroup]
            if status.isHealthy, let store = entry.store {
                groups = SnippetStore.stripSecrets(from: store.loadGroups())
            } else {
                groups = []
            }
            let snippetCount = groups.reduce(0) { $0 + $1.snippets.count }
            return MountedLibraryState(
                record: entry.record,
                location: entry.location,
                status: status,
                groupCount: groups.count,
                snippetCount: snippetCount
            )
        }
    }

    /// Returns the owning record, location, and live `SnippetStore` for a given mount ID.
    func mountEntry(for id: UUID) -> (record: MountedLibraryRecord, location: LibraryLocation, store: SnippetStore?)? {
        lock.lock()
        defer { lock.unlock() }
        guard let instance = instances[id] else { return nil }
        return (instance.record, instance.location, instance.store)
    }

    /// Returns a map of mount ID -> tagged groups for all enabled healthy mounts.
    func mountedGroupsByMountID() -> [(record: MountedLibraryRecord, location: LibraryLocation, store: SnippetStore, groups: [SnippetGroup])] {
        let snapshots = activeStoreSnapshots()
        var result: [(record: MountedLibraryRecord, location: LibraryLocation, store: SnippetStore, groups: [SnippetGroup])] = []
        for entry in snapshots {
            let status = computeHealthStatus(for: entry.record, store: entry.store)
            guard status.isHealthy, let store = entry.store else { continue }
            let rawGroups = SnippetStore.stripSecrets(from: store.loadGroups())
            let origin = makeOrigin(for: entry.record, location: entry.location)
            let tagged = Self.tagGroups(rawGroups, origin: origin)
            result.append((entry.record, entry.location, store, tagged))
        }
        return result
    }

    /// Returns the `SnippetGroup.MountOrigin` for a given mount ID if registered.
    public func origin(forMountID id: UUID) -> SnippetGroup.MountOrigin? {
        guard let entry = mountEntry(for: id) else { return nil }
        return makeOrigin(for: entry.record, location: entry.location)
    }

    /// Tags groups and all contained snippets with runtime `MountOrigin` metadata.
    public static func tagGroups(
        _ groups: [SnippetGroup],
        origin: SnippetGroup.MountOrigin
    ) -> [SnippetGroup] {
        groups.map { group in
            var copy = group
            copy.mountOrigin = origin
            copy.snippets = copy.snippets.map { snippet in
                var snippetCopy = snippet
                snippetCopy.mountOrigin = origin
                return snippetCopy
            }
            return copy
        }
    }

    // MARK: - Conflict & Backup Recovery

    /// Returns `true` when the mount is enabled and currently backed by a live `SnippetStore`.
    public func hasBackingStore(forMountID id: UUID) -> Bool {
        guard let entry = mountEntry(for: id), entry.record.isEnabled else { return false }
        return entry.store != nil
    }

    /// Returns the local backup directory (`MountedLibraries/<mount-id>/Backups`) for an enabled mount.
    public func backupDirectory(forMountID id: UUID) -> URL? {
        guard let entry = mountEntry(for: id), entry.record.isEnabled else { return nil }
        return entry.store?.libraryBackupDirectory
    }

    /// Returns pending sync conflict versions for the specified enabled mount.
    public func pendingConflicts(forMountID id: UUID) -> [SnippetStore.ConflictVersion] {
        guard let entry = mountEntry(for: id),
              entry.record.isEnabled,
              let store = entry.store else {
            return []
        }
        return store.pendingConflicts()
    }

    /// Computes a three-way (or two-way fallback) merge preview for a conflicted mount.
    /// Safe to call off the main thread.
    public func previewThreeWayConflictMerge(forMountID id: UUID) -> LibraryDiff.ThreeWayMergeResult? {
        guard let entry = mountEntry(for: id),
              entry.record.isEnabled,
              let store = entry.store else {
            return nil
        }
        return store.previewThreeWayConflictMerge()
    }

    /// Computes a snippet-level conflict diff for a conflicted mount.
    /// Safe to call off the main thread.
    public func previewConflictDiff(forMountID id: UUID) -> LibraryDiff? {
        guard let entry = mountEntry(for: id),
              entry.record.isEnabled,
              let store = entry.store else {
            return nil
        }
        return store.previewConflictDiff()
    }

    /// Resolves pending sync conflicts for a mounted folder using `choice`.
    ///
    /// Refuses writes when the mount is disabled, unavailable, or mounted read-only.
    /// Refreshes mount state and notifies change listeners on completion.
    @discardableResult
    public func resolveConflicts(
        forMountID id: UUID,
        keeping choice: SnippetStore.ConflictChoice
    ) -> SnippetStore.ConflictResolutionOutcome {
        guard let entry = mountEntry(for: id),
              entry.record.isEnabled,
              let store = entry.store else {
            let name = mountEntry(for: id)?.record.displayName ?? id.uuidString
            return .adoptionFailed(
                LocalizationManager.shared.s("mount.error.unavailable", name),
                recoveryURL: nil
            )
        }
        guard !entry.record.accessMode.isReadOnly else {
            return .adoptionFailed(
                LocalizationManager.shared.s("mount.error.readOnly", entry.record.displayName),
                recoveryURL: nil
            )
        }
        let outcome = store.resolveConflicts(keeping: choice)
        notifyChangeListeners()
        return outcome
    }

    /// Enumerates restorable backups under `MountedLibraries/<mount-id>/Backups`, newest first.
    /// Decodes each backup file; call off the main thread.
    public func libraryBackups(forMountID id: UUID) -> [SnippetStore.LibraryBackup] {
        guard let entry = mountEntry(for: id),
              entry.record.isEnabled,
              let store = entry.store else {
            return []
        }
        return store.libraryBackups()
    }

    /// Computes a snippet-level diff comparing the mounted library against one of its backup snapshots.
    /// Safe to call off the main thread.
    public func previewBackupRestoreDiff(
        forMountID id: UUID,
        fromBackup url: URL
    ) -> Result<LibraryDiff, Error> {
        guard let entry = mountEntry(for: id),
              entry.record.isEnabled,
              let store = entry.store else {
            return .failure(CocoaError(.fileNoSuchFile))
        }
        return store.previewBackupRestoreDiff(fromBackup: url)
    }

    /// Replaces a mounted library's contents with one of its backup snapshots.
    ///
    /// Refuses writes when the mount is disabled, unavailable, or mounted read-only.
    /// Notifies change listeners on completion so sidebar rows, Preferences, and expansion update.
    @discardableResult
    public func restoreLibrary(
        forMountID id: UUID,
        fromBackup url: URL
    ) -> SnippetStore.RestoreResult {
        guard let entry = mountEntry(for: id),
              entry.record.isEnabled,
              let store = entry.store else {
            let name = mountEntry(for: id)?.record.displayName ?? id.uuidString
            return SnippetStore.RestoreResult(
                outcome: .failed(LocalizationManager.shared.s("mount.error.unavailable", name)),
                preRestoreBackupURL: nil
            )
        }
        guard !entry.record.accessMode.isReadOnly else {
            return SnippetStore.RestoreResult(
                outcome: .failed(LocalizationManager.shared.s("mount.error.readOnly", entry.record.displayName)),
                preRestoreBackupURL: nil
            )
        }
        let result = store.restoreLibrary(fromBackup: url)
        notifyChangeListeners()
        return result
    }

    /// Selectively restores the chosen snippet IDs from a mounted library's backup snapshot.
    ///
    /// Refuses writes when the mount is disabled, unavailable, or mounted read-only.
    /// Notifies change listeners on completion so sidebar rows, Preferences, and expansion update.
    @discardableResult
    public func restoreSnippets(
        forMountID id: UUID,
        fromBackup url: URL,
        snippetIDs: Set<UUID>,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared
    ) -> SnippetStore.RestoreResult {
        guard let entry = mountEntry(for: id),
              entry.record.isEnabled,
              let store = entry.store else {
            let name = mountEntry(for: id)?.record.displayName ?? id.uuidString
            return SnippetStore.RestoreResult(
                outcome: .failed(LocalizationManager.shared.s("mount.error.unavailable", name)),
                preRestoreBackupURL: nil
            )
        }
        guard !entry.record.accessMode.isReadOnly else {
            return SnippetStore.RestoreResult(
                outcome: .failed(LocalizationManager.shared.s("mount.error.readOnly", entry.record.displayName)),
                preRestoreBackupURL: nil
            )
        }
        let result = store.restoreSnippets(
            fromBackup: url,
            snippetIDs: snippetIDs,
            imageStore: imageStore,
            richTextStore: richTextStore
        )
        notifyChangeListeners()
        return result
    }

    // MARK: - Publish Group to Shared Folder

    /// Exports a personal group into `directory` using deterministic per-group directory format
    /// (`LibraryDirectoryFormat`), takes a pre-publish safety backup of `primaryStore`, omits any
    /// secrets, copies referenced image/rich-text attachments, mounts the folder in read-write mode,
    /// and optionally removes the original group from `primaryStore`.
    @discardableResult
    public func publishGroup(
        _ group: SnippetGroup,
        toDirectory directory: URL,
        primaryStore: SnippetStore,
        removeFromPrimary: Bool = true,
        imageStore: ImageAttachmentStore = .shared,
        richTextStore: RichTextDocumentStore = .shared
    ) -> MountPublishResult {
        guard !group.isMounted else {
            return MountPublishResult(
                success: false,
                record: nil,
                backupURL: nil,
                message: LocalizationManager.shared.s("mount.publish.error.alreadyMounted")
            )
        }

        // 1. Always take a pre-publish safety backup of the primary personal library first.
        let backupURL: URL
        do {
            backupURL = try primaryStore.createPrePublishBackup()
        } catch {
            return MountPublishResult(
                success: false,
                record: nil,
                backupURL: nil,
                message: LocalizationManager.shared.s("mount.publish.error.backupFailed", error.localizedDescription)
            )
        }

        // 2. Strip any secrets and clear parentID so the published group is a clean root group.
        let omittedSecretCount = group.snippets.filter(\.isSecret).count
        var sanitizedGroup = group
        sanitizedGroup.snippets.removeAll(where: \.isSecret)
        sanitizedGroup.parentID = nil
        sanitizedGroup.mountOrigin = nil
        sanitizedGroup.snippets = sanitizedGroup.snippets.map { snippet in
            var copy = snippet.unfoldingGroupAffixes
            copy.mountOrigin = nil
            return copy
        }

        // 3. Stage referenced image and rich-text attachments into the destination folder.
        let targetLocation = LibraryLocation.directory(directory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try copyReferencedAttachments(
                for: sanitizedGroup,
                from: primaryStore.activeLibraryLocation,
                to: targetLocation,
                imageStore: imageStore,
                richTextStore: richTextStore
            )
        } catch {
            return MountPublishResult(
                success: false,
                record: nil,
                backupURL: backupURL,
                omittedSecretCount: omittedSecretCount,
                message: LocalizationManager.shared.s("mount.publish.error.writeFailed", error.localizedDescription)
            )
        }

        // 4. Write deterministic per-group files (`manifest.json` + `groups/<slug>-<id>.json`).
        let document = SnippetDocument(groups: [sanitizedGroup], secrets: [])
        do {
            _ = try LibraryDirectoryFormat.writeDirectory(at: directory, document: document)
            guard LibraryDirectoryFormat.verifyDirectory(at: directory, expected: document) else {
                return MountPublishResult(
                    success: false,
                    record: nil,
                    backupURL: backupURL,
                    omittedSecretCount: omittedSecretCount,
                    message: LocalizationManager.shared.s("mount.publish.error.verifyFailed")
                )
            }
        } catch {
            return MountPublishResult(
                success: false,
                record: nil,
                backupURL: backupURL,
                omittedSecretCount: omittedSecretCount,
                message: LocalizationManager.shared.s("mount.publish.error.writeFailed", error.localizedDescription)
            )
        }

        // 5. Remove the published group from primaryStore (before mounting so no duplicate UUIDs appear).
        if removeFromPrimary {
            let groupID = group.id
            let mutationResult = primaryStore.mutatePrimaryGroupsOnly { groups in
                guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return false }
                let promotedParentID = groups[index].parentID
                groups.remove(at: index)
                for gi in groups.indices where groups[gi].parentID == groupID {
                    groups[gi].parentID = promotedParentID
                }
                return true
            }
            if case .refused(let outcome) = mutationResult {
                return MountPublishResult(
                    success: false,
                    record: nil,
                    backupURL: backupURL,
                    omittedSecretCount: omittedSecretCount,
                    message: outcome.diagnosticLabel
                )
            }
        }

        // 6. Mount the newly published shared folder in Read-Write mode.
        do {
            let record = try mount(url: directory, displayName: sanitizedGroup.name, accessMode: .readWrite)
            return MountPublishResult(
                success: true,
                record: record,
                backupURL: backupURL,
                omittedSecretCount: omittedSecretCount,
                message: nil
            )
        } catch {
            return MountPublishResult(
                success: false,
                record: nil,
                backupURL: backupURL,
                omittedSecretCount: omittedSecretCount,
                message: error.localizedDescription
            )
        }
    }

    private func copyReferencedAttachments(
        for group: SnippetGroup,
        from sourceLocation: LibraryLocation,
        to targetLocation: LibraryLocation,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore
    ) throws {
        let fm = FileManager.default
        let sourceImagesDir = sourceLocation.effectiveImagesDirectory
        let targetImagesDir = targetLocation.effectiveImagesDirectory
        let sourceRichTextDir = sourceLocation.effectiveRichTextDirectory
        let targetRichTextDir = targetLocation.effectiveRichTextDirectory

        let imagePaths = Set(group.snippets.map(\.imagePath).filter { !$0.isEmpty })
        if !imagePaths.isEmpty {
            try fm.createDirectory(at: targetImagesDir, withIntermediateDirectories: true)
            for path in imagePaths {
                guard let sourceURL = imageStore.resolvedURL(forImagePath: path, in: sourceImagesDir) else {
                    continue
                }
                let destinationURL = targetImagesDir.appendingPathComponent(sourceURL.lastPathComponent)
                if !fm.fileExists(atPath: destinationURL.path) {
                    try fm.copyItem(at: sourceURL, to: destinationURL)
                }
            }
        }

        let rtfdPaths = Set(group.snippets.map(\.rtfdPath).filter { !$0.isEmpty })
        if !rtfdPaths.isEmpty {
            try fm.createDirectory(at: targetRichTextDir, withIntermediateDirectories: true)
            for path in rtfdPaths {
                guard let sourceURL = richTextStore.resolvedPackageURL(forRTFDPath: path, in: sourceRichTextDir),
                      fm.fileExists(atPath: sourceURL.path) else {
                    continue
                }
                let destinationURL = targetRichTextDir.appendingPathComponent(sourceURL.lastPathComponent)
                if !fm.fileExists(atPath: destinationURL.path) {
                    try fm.copyItem(at: sourceURL, to: destinationURL)
                }
            }
        }
    }

    // MARK: - Internal helpers

    private func makeOrigin(
        for record: MountedLibraryRecord,
        location: LibraryLocation
    ) -> SnippetGroup.MountOrigin {
        SnippetGroup.MountOrigin(
            mountID: record.id,
            isReadOnly: record.accessMode.isReadOnly,
            mountDisplayName: record.displayName,
            imagesDirectory: location.effectiveImagesDirectory,
            richTextDirectory: location.effectiveRichTextDirectory
        )
    }

    private func activeStoreSnapshots() -> [(record: MountedLibraryRecord, location: LibraryLocation, store: SnippetStore?)] {
        allStoreSnapshots().filter { $0.record.isEnabled }
    }

    private func allStoreSnapshots() -> [(record: MountedLibraryRecord, location: LibraryLocation, store: SnippetStore?)] {
        lock.lock()
        let result = orderedIDs.compactMap { id -> (MountedLibraryRecord, LibraryLocation, SnippetStore?)? in
            guard let instance = instances[id] else { return nil }
            return (instance.record, instance.location, instance.store)
        }
        lock.unlock()
        return result
    }

    private func buildInstance(for record: MountedLibraryRecord) -> MountedInstance {
        let resolvedLocation = LibraryLocation.resolve(from: record.url)
        let instance = MountedInstance(record: record, location: resolvedLocation)
        guard record.isEnabled else { return instance }

        let targetExists = FileManager.default.fileExists(atPath: record.url.path)
        guard targetExists else {
            // Folder or volume is currently offline/unavailable. Watch the nearest existing
            // ancestor directory so we automatically reload when the folder returns.
            if let ancestor = nearestExistingAncestor(for: record.url) {
                let watcher = DirectoryWatcher(directoryURL: ancestor)
                watcher.onChange = { [weak self] in
                    self?.scheduleReconnectCheck(mountID: record.id)
                }
                watcher.start()
                instance.reconnectWatcher = watcher
            }
            return instance
        }

        let mountSupportDir = supportRoot
            .appendingPathComponent("MountedLibraries", isDirectory: true)
            .appendingPathComponent(record.id.uuidString, isDirectory: true)

        let store = SnippetStore(
            location: SnippetStore.Location(
                libraryLocation: resolvedLocation,
                expectsExistingLibrary: true
            ),
            localSupportDirectory: mountSupportDir,
            watcherFactory: watcherFactory,
            secretPurgeEnabled: false,
            persistAbsentLibrarySeed: false,
            maintainsSecretCleanupHold: false,
            isSecondaryMount: true
        )
        instance.store = store

        // Skip initial synchronous delivery during registration to avoid re-entrancy while building.
        var didRegisterGroup = false
        instance.groupListenerToken = store.addGroupListener { [weak self] _ in
            guard didRegisterGroup else { return }
            self?.notifyChangeListeners()
        }
        didRegisterGroup = true

        var didRegisterFailure = false
        instance.failureListenerToken = store.addSaveFailureListener { [weak self] _ in
            guard didRegisterFailure else { return }
            self?.notifyChangeListeners()
        }
        didRegisterFailure = true

        var didRegisterConflict = false
        instance.conflictListenerToken = store.addConflictListener { [weak self] _ in
            guard didRegisterConflict else { return }
            self?.notifyChangeListeners()
        }
        didRegisterConflict = true

        return instance
    }

    private func scheduleReconnectCheck(mountID: UUID) {
        reconnectQueue.asyncAfter(deadline: .now() + SnippetStore.externalChangeDebounce) { [weak self] in
            self?.reloadMount(id: mountID)
        }
    }

    private func nearestExistingAncestor(for url: URL) -> URL? {
        let fm = FileManager.default
        var current = url.deletingLastPathComponent()
        while current.path != "/" && !current.path.isEmpty {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: current.path, isDirectory: &isDir), isDir.boolValue {
                return current
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    private func computeHealthStatus(
        for record: MountedLibraryRecord,
        store: SnippetStore?
    ) -> MountHealthStatus {
        guard record.isEnabled else { return .disabled }
        guard FileManager.default.fileExists(atPath: record.url.path), let store else {
            return .unavailable(reason: LocalizationManager.shared.s("mount.status.unavailable"))
        }
        let conflicts = store.pendingConflicts()
        if !conflicts.isEmpty {
            return .conflicted(versionCount: conflicts.count)
        }
        if let hard = store.hardFailure() {
            let reason: String
            if case .failed(let message) = hard {
                reason = message
            } else {
                reason = hard.diagnosticLabel
            }
            return .corrupted(reason: reason)
        }
        if let blocked = store.blockedReason() {
            switch blocked {
            case .blockedByNewerSchema:
                return .corrupted(reason: LocalizationManager.shared.s("mount.status.newerSchema"))
            case .failed(let message):
                if !FileManager.default.fileExists(atPath: store.activeLocationURL.path) {
                    return .unavailable(reason: message)
                }
                return .corrupted(reason: message)
            default:
                return .corrupted(reason: blocked.diagnosticLabel)
            }
        }
        return .available
    }
}
