import CryptoKit
import Foundation

extension SnippetStore {
    // MARK: - Store location switching

    /// Writes the library into `directory` and switches to it. A library already there — often
    /// another Mac's, in a shared folder — is kept as a `pre-save-as` backup first; if it cannot
    /// be kept, it is not replaced and the store stays where it was.
    @discardableResult
    public func saveSnippetsAs(toDirectory directory: URL) -> RelocationResult {
        withRMWLock {
            let target = directory.appendingPathComponent(Self.syncedFileName)
            switch replaceForRelocation(at: target, kind: .preSaveAs) {
            case .failure(let message):
                return (
                    RelocationResult(success: false, backupURL: nil, message: message, activeLocation: fileURL),
                    nil
                )
            case .success(let backup):
                deviceDefaults.set(target.path, forKey: DeviceStateKey.storeLocationPath)
                return relocateSerialized(
                    to: Location(fileURL: target, expectsExistingLibrary: true),
                    backupURL: backup
                )
            }
        }
    }

    /// Adopts the library at `target`. Nothing is overwritten — the local file stays where it is —
    /// but what was on screen is kept as a `local-before-link` backup. If that copy cannot be
    /// written the link still proceeds, and `message` says so rather than leaving it unsaid.
    @discardableResult
    public func linkToSnippets(at target: URL) -> RelocationResult {
        withRMWLock {
            var localBackup: URL?
            var message: String?
            do {
                localBackup = try backups.backUp(Self.encodeLibrary(loadGroups()), kind: .localBeforeLink).url
            } catch {
                DevTypeLog.store.error(
                    "[Store] No local backup before linking \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                message = "The library on this Mac could not be backed up before linking: \(error.localizedDescription)"
            }
            deviceDefaults.set(target.path, forKey: DeviceStateKey.storeLocationPath)
            return relocateSerialized(
                to: Location(fileURL: target, expectsExistingLibrary: true),
                backupURL: localBackup,
                message: message
            )
        }
    }

    /// Copies the library back to the local default file and switches to it. A local library
    /// already there is kept as a `pre-stop-sync` backup first, or it is not replaced.
    @discardableResult
    public func stopSyncing() -> RelocationResult {
        withRMWLock {
            switch replaceForRelocation(at: localDefaultURL, kind: .preStopSync) {
            case .failure(let message):
                return (
                    RelocationResult(success: false, backupURL: nil, message: message, activeLocation: fileURL),
                    nil
                )
            case .success(let backup):
                deviceDefaults.removeObject(forKey: DeviceStateKey.storeLocationPath)
                return relocateSerialized(
                    to: Location(fileURL: localDefaultURL, expectsExistingLibrary: false),
                    backupURL: backup
                )
            }
        }
    }

    private enum RelocationWrite {
        case success(backupURL: URL?)
        case failure(String)
    }

    /// Returns a localized refusal message when the current library cannot safely be copied
    /// over a relocation target. Caller owns `rmwLock`.
    private func relocationBlockMessage() -> String? {
        let loc = LocalizationManager.shared
        if hardFailure() != nil {
            return loc.s("prefs.snippets.library.blocked.unreadable")
        }
        if Self.isPotentiallyMaterializing(fileURL) {
            return loc.s("prefs.snippets.library.blocked.materializing")
        }
        if !pendingConflicts().isEmpty {
            return loc.s("prefs.snippets.library.blocked.conflicts")
        }
        if let blocked = blockedReason(), !blocked.didSave {
            switch blocked {
            case .blockedByNewerSchema:
                return loc.s("prefs.snippets.library.blocked.newerSchema")
            case .blockedByRemoteChange:
                return loc.s("prefs.snippets.library.blocked.remoteChange")
            case .failed(let reason):
                return loc.s("prefs.snippets.library.blocked.saveFailed", reason)
            case .saved, .savedWithoutBackup:
                return nil
            }
        }
        return nil
    }

    /// Writes the current library over `target` through the canonical coordinated replace, with
    /// a required safety copy of anything non-empty or unreadable already there.
    private func replaceForRelocation(at target: URL, kind: LibraryBackupStore.Kind) -> RelocationWrite {
        if let blockedMessage = relocationBlockMessage() {
            DevTypeLog.store.error(
                "[Store] Refused relocation write while source library is unhealthy or unmaterialized"
            )
            return .failure(blockedMessage)
        }
        let raw: Data
        do {
            raw = try Self.encodeLibrary(loadGroups())
        } catch {
            DevTypeLog.store.error(
                "[Store] Could not encode the library for relocation \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return .failure("Could not encode library.")
        }
        switch coordinatedReplace(at: target, with: raw, expecting: nil, backup: .required(kind)) {
        case .written(let backupURL, _):
            return .success(backupURL: backupURL)
        case .unchanged:
            return .success(backupURL: nil)
        case .backupFailed(let message), .failed(let message):
            return .failure(message)
        case .raceDetected:
            // Unreachable without an expected digest; refuse rather than assume.
            return .failure("The destination changed while it was being written.")
        }
    }

    /// Caller owns `rmwLock`. Returns the result and a listener-notification closure to invoke
    /// after `rmwLock` is released.
    private func relocateSerialized(
        to location: Location,
        backupURL: URL?,
        message: String? = nil
    ) -> (RelocationResult, (() -> Void)?) {
        watcher?.stop()
        let previousDirectory = fileURL.deletingLastPathComponent()
        let previousFile = fileURL
        fileURL = location.fileURL
        expectsExistingLibrary = location.expectsExistingLibrary
        // The hold follows the library. The load below then decides it: DevType's own Save As /
        // Stop Syncing write keeps it; linking to a library DevType did not write lifts it.
        moveCleanupHoldRecord(from: previousFile)
        Self.setActiveLibraryDirectory(fileURL.deletingLastPathComponent())
        lock.lock()
        _cachedGroups = nil
        _lastLoadIssue = nil
        lock.unlock()
        // §0.3: a relocation is a fresh start; do not carry a previous file's
        // read failure over to the new location. Any failure on the *new* location
        // will be latched by `loadGroups()` below and preserved in `loadState`.
        saveBlockLock.lock()
        _hardFailure = nil
        _saveBlocked = nil
        _pendingConflicts = []
        saveBlockLock.unlock()
        let groups = loadGroups()

        let loadState = currentRelocationLoadState()
        let postLoadFailure = hardFailure() ?? blockedReason()
        let failureNotify = recordSaveFailureNotification(
            postLoadFailure?.didSave == false ? postLoadFailure : nil
        )

        // §3.7: images live beside the library. Copy them so image snippets keep
        // working after the library moves to (or off) iCloud.
        let imageMigration = ImageAttachmentStore.shared.adoptLibraryLocation(
            fileURL,
            migratingFrom: previousDirectory.appendingPathComponent("Images", isDirectory: true)
        )

        watcher = watcherFactory(fileURL)
        startWatching()
        let flat = groups.flatMap(\.snippets)
        let currentConflicts = pendingConflicts()
        lock.lock()
        let snippetListeners = listeners
        let groupListenersCopy = groupListeners
        let conflictListenersCopy = conflictListeners
        lock.unlock()

        let notify: () -> Void = {
            failureNotify?()
            for listener in conflictListenersCopy.values { listener(currentConflicts) }
            for listener in snippetListeners.values { listener(flat) }
            for listener in groupListenersCopy.values { listener(groups) }
        }
        let result = RelocationResult(
            success: true,
            backupURL: backupURL,
            message: message,
            activeLocation: fileURL,
            imageMigration: imageMigration,
            loadState: loadState
        )
        return (result, notify)
    }

    private func currentRelocationLoadState() -> RelocationLoadState {
        if let hard = hardFailure() {
            if case .failed(let reason) = hard {
                return .unreadable(reason)
            }
            return .blocked(hard)
        }
        if Self.isPotentiallyMaterializing(fileURL) {
            return .materializing
        }
        let conflicts = pendingConflicts()
        if !conflicts.isEmpty {
            return .conflicted(conflicts.count)
        }
        if let blocked = blockedReason(), !blocked.didSave {
            if blocked == .blockedByNewerSchema {
                return .newerSchema
            }
            return .blocked(blocked)
        }
        return .healthy
    }
}
