import Foundation

extension SnippetStore {
    // MARK: - Store location switching

    /// Writes the library into `directory` and switches to it. A library already there — often
    /// another Mac's, in a shared folder — is kept as a `pre-save-as` backup first; if it cannot
    /// be kept, it is not replaced and the store stays where it was.
    ///
    /// When `asPackage` is `true`, writes a coordinated `.snippetslibrary` bundle containing
    /// `DevType-snippets.json`, `Images/`, and `manifest.json`. When `false` (default), writes
    /// the legacy loose `DevType-snippets.json` file for cross-Mac interoperability with older
    /// DevType versions.
    @discardableResult
    public func saveSnippetsAs(toDirectory directory: URL, asPackage: Bool = false) -> RelocationResult {
        withRMWLock {
            if let blockedMessage = relocationSourcePreconditionFailure() {
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: blockedMessage,
                        activeLocation: fileURL
                    ),
                    nil
                )
            }

            let payload: RelocationPayload
            switch prepareRelocationPayload() {
            case .failure(let error):
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: error.message,
                        activeLocation: fileURL
                    ),
                    nil
                )
            case .success(let prepared):
                payload = prepared
            }

            if asPackage {
                let targetPackage = directory.appendingPathComponent(
                    SnippetLibraryPackage.defaultPackageName,
                    isDirectory: true
                )
                let targetFile = SnippetLibraryPackage.snippetsFileURL(for: targetPackage)
                let packageWrite = SnippetLibraryPackage.writePackage(
                    at: targetPackage,
                    snippetsData: payload.data,
                    schemaVersion: payload.schemaVersion,
                    sourcePackageURL: activePackageURL,
                    sourceImagesDirectory: SnippetLibraryPackage.imagesDirectoryURL(for: fileURL),
                    backups: backups,
                    backupKind: .preSaveAs,
                    onOwnWrite: { data, url in
                        self.noteOwnLibraryWrite(data, at: url)
                    }
                )
                switch packageWrite {
                case .backupFailed(let message), .failed(let message):
                    return (
                        RelocationResult(
                            success: false,
                            backupURL: nil,
                            message: message,
                            activeLocation: fileURL
                        ),
                        nil
                    )
                case .imageCopyFailed(let imageError):
                    return (
                        RelocationResult(
                            success: false,
                            backupURL: nil,
                            message: imageError,
                            activeLocation: fileURL,
                            preservedNewerSchema: false,
                            imageError: imageError
                        ),
                        nil
                    )
                case .written(let backup):
                    deviceDefaults.set(targetPackage.path, forKey: DeviceStateKey.storeLocationPath)
                    return relocateSerialized(
                        to: Location(fileURL: targetFile, expectsExistingLibrary: true),
                        backupURL: backup,
                        preservedNewerSchema: payload.preservedNewerSchema,
                        migrateImages: false
                    )
                }
            }

            let target = directory.appendingPathComponent(Self.syncedFileName)
            switch replaceForRelocation(at: target, with: payload.data, kind: .preSaveAs) {
            case .failure(let message):
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: message,
                        activeLocation: fileURL
                    ),
                    nil
                )
            case .success(let backup):
                deviceDefaults.set(target.path, forKey: DeviceStateKey.storeLocationPath)
                return relocateSerialized(
                    to: Location(fileURL: target, expectsExistingLibrary: true),
                    backupURL: backup,
                    preservedNewerSchema: payload.preservedNewerSchema,
                    migrateImages: true
                )
            }
        }
    }

    /// Adopts the library at `target` (either a `.snippetslibrary` package or a legacy loose
    /// `.json` file). Nothing is overwritten — the local file stays where it is —
    /// but what was on screen is kept as a `local-before-link` backup. If that copy cannot be
    /// written the link still proceeds, and `message` says so rather than leaving it unsaid.
    ///
    /// Fails closed without modifying the current store when `target` is unmaterialized in
    /// iCloud, unreadable/corrupted, or has unresolved conflict versions.
    @discardableResult
    public func linkToSnippets(at target: URL) -> RelocationResult {
        withRMWLock {
            let targetIsPackage = SnippetLibraryPackage.isPackageURL(target)
            let targetFile = SnippetLibraryPackage.snippetsFileURL(for: target)

            if Self.isPotentiallyMaterializing(targetFile) {
                Self.materializeIfNeeded(targetFile)
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "The selected library is in iCloud and has not finished downloading yet. Download has been requested; try linking again once it is available.",
                        activeLocation: fileURL
                    ),
                    nil
                )
            }

            let probeLocation = Location(fileURL: targetFile, expectsExistingLibrary: true)
            let probe: Loaded
            if targetIsPackage {
                probe = (try? SnippetLibraryPackage.coordinatedRead(packageAt: target) { _ in
                    Self.loadFrom(probeLocation, backups: self.backups)
                }) ?? Self.loadFrom(probeLocation, backups: backups)
            } else {
                probe = Self.loadFrom(probeLocation, backups: backups)
            }

            if !probe.fileWasPresent {
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "The selected library could not be found at \(target.path).",
                        activeLocation: fileURL
                    ),
                    nil
                )
            }
            if let hard = probe.hardFailure {
                let reason: String
                if case .failed(let detail) = hard {
                    reason = detail
                } else {
                    reason = "The selected library could not be read."
                }
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: reason,
                        activeLocation: fileURL
                    ),
                    nil
                )
            }
            if !probe.conflicts.isEmpty {
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: "The selected library has unresolved iCloud conflict versions. Resolve conflicts before linking.",
                        activeLocation: fileURL
                    ),
                    nil
                )
            }

            var localBackup: URL?
            var message: String?
            if hardFailure() == nil && !Self.isPotentiallyMaterializing(fileURL) {
                do {
                    let backupBytes: Data
                    if blockedReason() == .blockedByNewerSchema {
                        backupBytes = try Self.coordinatedRead(at: fileURL)
                    } else {
                        backupBytes = try Self.encodeLibrary(currentGroupsUnlocked())
                    }
                    localBackup = try backups.backUp(backupBytes, kind: .localBeforeLink).url
                } catch {
                    DevTypeLog.store.error(
                        "[Store] No local backup before linking \(DevTypeLog.errorMetadata(error), privacy: .public)"
                    )
                    message = "The library on this Mac could not be backed up before linking: \(error.localizedDescription)"
                }
            }

            let persistedPath = targetIsPackage ? target.path : targetFile.path
            deviceDefaults.set(persistedPath, forKey: DeviceStateKey.storeLocationPath)
            return relocateSerialized(
                to: probeLocation,
                preloaded: probe,
                backupURL: localBackup,
                message: message,
                preservedNewerSchema: probe.blocked == .blockedByNewerSchema,
                migrateImages: true
            )
        }
    }

    /// Copies the library back to the local default file and switches to it. A local library
    /// already there is kept as a `pre-stop-sync` backup first, or it is not replaced.
    @discardableResult
    public func stopSyncing() -> RelocationResult {
        withRMWLock {
            if let blockedMessage = relocationSourcePreconditionFailure() {
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: blockedMessage,
                        activeLocation: fileURL
                    ),
                    nil
                )
            }

            let payloadResult: Result<RelocationPayload, RelocationPayloadError>
            if let sourcePackage = activePackageURL {
                do {
                    payloadResult = try SnippetLibraryPackage.coordinatedRead(packageAt: sourcePackage) { _ in
                        self.prepareRelocationPayload()
                    }
                } catch {
                    return (
                        RelocationResult(
                            success: false,
                            backupURL: nil,
                            message: "Could not coordinate reading the library package: \(error.localizedDescription)",
                            activeLocation: fileURL
                        ),
                        nil
                    )
                }
            } else {
                payloadResult = prepareRelocationPayload()
            }

            let payload: RelocationPayload
            switch payloadResult {
            case .failure(let error):
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: error.message,
                        activeLocation: fileURL
                    ),
                    nil
                )
            case .success(let prepared):
                payload = prepared
            }

            switch replaceForRelocation(at: localDefaultURL, with: payload.data, kind: .preStopSync) {
            case .failure(let message):
                return (
                    RelocationResult(
                        success: false,
                        backupURL: nil,
                        message: message,
                        activeLocation: fileURL
                    ),
                    nil
                )
            case .success(let backup):
                deviceDefaults.removeObject(forKey: DeviceStateKey.storeLocationPath)
                return relocateSerialized(
                    to: Location(fileURL: localDefaultURL, expectsExistingLibrary: false),
                    backupURL: backup,
                    preservedNewerSchema: payload.preservedNewerSchema,
                    migrateImages: true
                )
            }
        }
    }

    private struct RelocationPayload {
        let data: Data
        let schemaVersion: Int
        let preservedNewerSchema: Bool
    }

    private struct RelocationPayloadError: Error {
        let message: String
    }

    private enum RelocationWrite {
        case success(backupURL: URL?)
        case failure(String)
    }

    /// Fails closed before any outgoing relocation when the active library is unreadable,
    /// has unresolved iCloud conflicts, or has not materialized from iCloud yet.
    private func relocationSourcePreconditionFailure() -> String? {
        if let hard = hardFailure() {
            if case .failed(let reason) = hard {
                return "Cannot relocate an unreadable library: \(reason)"
            }
            return "Cannot relocate an unreadable library. Resolve the read failure first."
        }
        if !pendingConflicts().isEmpty || !Self.unresolvedConflicts(at: fileURL).isEmpty {
            return "Cannot relocate the library while unresolved iCloud conflict versions exist. Resolve conflicts first."
        }
        if Self.isPotentiallyMaterializing(fileURL) {
            Self.materializeIfNeeded(fileURL)
            return "Cannot relocate the library while it is still downloading from iCloud. Wait for the download to finish and try again."
        }
        return nil
    }

    private func currentGroupsUnlocked() -> [SnippetGroup] {
        lock.lock()
        let groups = _cachedGroups ?? loadGroupsUnlocked()
        lock.unlock()
        return groups
    }

    /// Produces the bytes to write at the relocation target.
    ///
    /// When the active library is latched `.blockedByNewerSchema`, reads and verifies the
    /// original raw bytes via `coordinatedRead(at:)` instead of re-encoding through
    /// `encodeLibrary(_:)` (which would downgrade the schema version and strip unknown fields).
    private func prepareRelocationPayload() -> Result<RelocationPayload, RelocationPayloadError> {
        if blockedReason() == .blockedByNewerSchema {
            do {
                let raw = try Self.coordinatedRead(at: fileURL)
                let document = try Self.decodeDocument(from: raw)
                guard document.schemaVersion > SnippetDocument.currentSchemaVersion else {
                    return .failure(RelocationPayloadError(
                        message: "Library schema state changed unexpectedly before relocation."
                    ))
                }
                return .success(RelocationPayload(
                    data: raw,
                    schemaVersion: document.schemaVersion,
                    preservedNewerSchema: true
                ))
            } catch {
                DevTypeLog.store.error(
                    "[Store] Could not read newer-schema library bytes for relocation \(DevTypeLog.errorMetadata(error), privacy: .public)"
                )
                return .failure(RelocationPayloadError(
                    message: "Could not read the newer-schema library for lossless relocation: \(error.localizedDescription)"
                ))
            }
        }

        do {
            let raw = try Self.encodeLibrary(currentGroupsUnlocked())
            return .success(RelocationPayload(
                data: raw,
                schemaVersion: SnippetDocument.currentSchemaVersion,
                preservedNewerSchema: false
            ))
        } catch {
            DevTypeLog.store.error(
                "[Store] Could not encode the library for relocation \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            return .failure(RelocationPayloadError(message: "Could not encode library."))
        }
    }

    /// Writes `raw` over `target` through the canonical coordinated replace, with
    /// a required safety copy of anything non-empty or unreadable already there.
    private func replaceForRelocation(
        at target: URL,
        with raw: Data,
        kind: LibraryBackupStore.Kind
    ) -> RelocationWrite {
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

    private func relocateSerialized(
        to location: Location,
        preloaded: Loaded? = nil,
        backupURL: URL?,
        message: String? = nil,
        preservedNewerSchema: Bool = false,
        migrateImages: Bool = true
    ) -> (RelocationResult, (() -> Void)?) {
        watcher?.stop()
        let previousImagesDirectory = SnippetLibraryPackage.imagesDirectoryURL(for: fileURL)
        let previousFile = fileURL
        fileURL = location.fileURL
        expectsExistingLibrary = location.expectsExistingLibrary
        // The hold follows the library. The load below then decides it: DevType's own Save As /
        // Stop Syncing write keeps it; linking to a library DevType did not write lifts it.
        moveCleanupHoldRecord(from: previousFile)
        Self.setActiveLibraryDirectory(fileURL.deletingLastPathComponent())

        let loaded = preloaded ?? Self.loadFrom(location, backups: backups)
        lock.lock()
        recordLoadedDigest(loaded)
        storePendingConflicts(loaded.conflicts)
        _lastLoadIssue = loaded.loadIssue
        _cachedGroups = loaded.hardFailure == nil ? loaded.groups : nil
        lock.unlock()

        // Never clear `_hardFailure` or `_saveBlocked` blindly: derive both from
        // the validated target load so `.blockedByNewerSchema` (or any target failure)
        // stays accurately latched.
        saveBlockLock.lock()
        _hardFailure = loaded.hardFailure
        _saveBlocked = loaded.hardFailure ?? loaded.blocked
        saveBlockLock.unlock()

        // §3.7: images live beside the library (or inside the `.snippetslibrary` package).
        // Move/copy them so image snippets keep working after the library moves to (or off) iCloud.
        let imageReport = ImageAttachmentStore.shared.adoptLibraryLocation(
            fileURL,
            migratingFrom: previousImagesDirectory,
            migrateImages: migrateImages
        )

        watcher = watcherFactory(fileURL)
        startWatching()

        let groups = loaded.groups
        let flat = groups.flatMap(\.snippets)
        lock.lock()
        let snippetListeners = listeners
        let groupListenersCopy = groupListeners
        lock.unlock()

        let notify: () -> Void = {
            for listener in snippetListeners.values { listener(flat) }
            for listener in groupListenersCopy.values { listener(groups) }
        }
        let result = RelocationResult(
            success: loaded.hardFailure == nil,
            backupURL: backupURL,
            message: message,
            activeLocation: fileURL,
            preservedNewerSchema: preservedNewerSchema || loaded.blocked == .blockedByNewerSchema,
            imageError: imageReport.errorMessage
        )
        return (result, notify)
    }
}
