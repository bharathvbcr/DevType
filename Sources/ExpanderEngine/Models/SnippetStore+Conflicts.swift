import CryptoKit
import Foundation

extension SnippetStore {
    // MARK: - Conflicts (§1.13)

    /// §1.13: iCloud conflict versions detected by the last load. Non-empty means
    /// the cache was deliberately *not* replaced from disk.
    public func pendingConflicts() -> [ConflictVersion] {
        saveBlockLock.lock()
        defer { saveBlockLock.unlock() }
        return _pendingConflicts
    }

    /// Snapshot of an unresolved `NSFileVersion` conflict captured for folding and removal.
    struct CapturedICloudVersion {
        let url: URL
        let modificationDate: Date?
        let deviceName: String?
        let remove: () throws -> Void
    }

    enum ConflictFoldError: LocalizedError, Equatable {
        case unreadable(fileName: String)
        case unsupportedSchemaVersion(fileName: String, version: Int, maxSupported: Int)
        case invalidFormat(fileName: String)

        var errorDescription: String? {
            switch self {
            case .unreadable(let fileName):
                return "Could not read conflict version at \(fileName)."
            case .unsupportedSchemaVersion(let fileName, let version, let maxSupported):
                return "Conflict version at \(fileName) uses newer schema version \(version) (maximum supported is \(maxSupported))."
            case .invalidFormat(let fileName):
                return "Could not decode conflict version at \(fileName)."
            }
        }
    }

    static func defaultICloudConflictVersions(at url: URL) -> [CapturedICloudVersion] {
        (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).map { version in
            CapturedICloudVersion(
                url: version.url,
                modificationDate: version.modificationDate,
                deviceName: version.localizedNameOfSavingComputer,
                remove: { try version.remove() }
            )
        }
    }

    /// Re-queries the file system rather than using the cached snapshot.
    public func unresolvedConflicts() -> [ConflictVersion] {
        Self.unresolvedConflicts(at: fileURL, iCloudVersions: iCloudConflictVersionsProvider)
    }

    public enum ConflictChoice: Equatable {
        case local
        case remote
        case merge
        case selective([UUID: LibraryDiff.ConflictResolutionChoice])
    }

    public enum ConflictResolutionOutcome: Equatable {
        case adoptionFailed(String, recoveryURL: URL?)
        case adopted(recoveryURL: URL)
        case adoptedCleanupPending(String, recoveryURL: URL)

        public var didAdopt: Bool {
            if case .adoptionFailed = self { return false }
            return true
        }
    }

    /// Compatibility adapters. UI callers use the typed result to surface pending cleanup.
    @discardableResult
    public func resolveConflictsKeepingLocal() -> SaveOutcome {
        switch resolveConflicts(keeping: .local) {
        case .adoptionFailed(let message, _): return .failed(message)
        case .adopted, .adoptedCleanupPending: return .saved
        }
    }

    @discardableResult
    public func resolveConflictsKeepingRemote() -> Bool {
        resolveConflicts(keeping: .remote).didAdopt
    }

    /// Computes a snippet-level diff between the active local library and the chronological fold
    /// of all unresolved remote conflict candidates (iCloud versions, provider conflict copies,
    /// or Git conflict theirs-sides). Returns `nil` if there are no unresolved conflicts or if
    /// any conflict version fails to decode or exceeds `SnippetDocument.currentSchemaVersion`, so
    /// callers fall back to an alert rather than presenting a partial diff. Safe to call off the
    /// main thread.
    public func previewConflictDiff() -> LibraryDiff? {
        let conflicts = unresolvedConflicts()
        guard !conflicts.isEmpty else { return nil }
        let localGroups = loadPrimaryGroups()
        guard let remoteDocument = try? foldConflictVersions(
            conflicts,
            initial: nil,
            baseline: localGroups
        ) else {
            return nil
        }
        return LibraryDiff.compute(from: localGroups, to: remoteDocument.transactionGroups)
    }

    /// Computes a three-way merge preview against the device-local base snapshot (when usable),
    /// or falls back to a two-way conflict review (`hasBaseSnapshot == false`) so every differing
    /// snippet can still be resolved per item with Local, Remote, or Keep Both.
    ///
    /// Returns `nil` if there are no unresolved conflicts or if any conflict version fails to
    /// decode or exceeds `SnippetDocument.currentSchemaVersion`. Safe to call off the main thread.
    public func previewThreeWayConflictMerge() -> LibraryDiff.ThreeWayMergeResult? {
        let conflicts = unresolvedConflicts()
        guard !conflicts.isEmpty else { return nil }
        let localGroups = Self.sanitizeGroups(loadPrimaryGroups())
        let localDoc = SnippetDocument(groups: localGroups)
        guard let remoteDoc = try? foldConflictVersions(
            conflicts,
            initial: nil,
            baseline: localGroups
        ) else {
            return nil
        }
        if let baseDoc = commonAncestor(local: localDoc, remote: remoteDoc) {
            return LibraryDiff.mergeThreeWay(base: baseDoc, local: localDoc, remote: remoteDoc)
        }
        return LibraryDiff.twoWayConflictReview(local: localDoc, remote: remoteDoc)
    }

    /// The base snapshot, or `nil` when it is absent or cannot be the ancestor of both sides.
    /// Every load and save on this Mac refreshes the snapshot, so it often holds just the latest
    /// local version. Merging against that would take every remote edit over the local one.
    private func commonAncestor(local: SnippetDocument, remote: SnippetDocument) -> SnippetDocument? {
        guard let base = baseSnapshots.load(for: fileURL),
              LibraryDiff.bothSidesDiverged(from: base, local: local, remote: remote) else {
            return nil
        }
        return base
    }

    /// Capture, recovery copies, verified adoption, and version cleanup share the same mutation
    /// lock and coordinated write. Observers are dispatched after releasing those boundaries.
    @discardableResult
    public func resolveConflicts(keeping choice: ConflictChoice) -> ConflictResolutionOutcome {
        rmwLock.lock()
        let result = resolveConflictsSerialized(keeping: choice)
        rmwLock.unlock()
        // A verified adoption is the moment a new recovery folder lands; bound them now, off the
        // mutation lock. A failed adoption leaves nothing new worth pruning around.
        switch result {
        case .adopted, .adoptedCleanupPending: scheduleConflictRecoveryPrune(completion: nil)
        case .adoptionFailed: break
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.notifyConflictListeners()
            if case .adoptionFailed(let message, _) = result {
                self.publishSaveFailure(.failed(message))
            } else {
                self.publishSaveFailure(nil)
                let groups = self.loadGroups()
                let observers = self.lock.withLock { (self.listeners, self.groupListeners) }
                let flat = Self.expandableSnippets(in: groups)
                for listener in observers.0.values { listener(flat) }
                self.notifyGroupListeners(observers.1, groups: groups, origin: .conflictResolution)
            }
        }
        return result
    }

    private func resolveConflictsSerialized(keeping choice: ConflictChoice) -> ConflictResolutionOutcome {
        let detected = unresolvedConflicts()
        let isDirectory = libraryLocation.isDirectory || LibraryDirectoryFormat.isDirectoryLibrary(at: fileURL)
        let hasOnlyMonolithicICloud = !isDirectory
            && !detected.isEmpty
            && detected.allSatisfy { $0.source == .iCloud }

        if !hasOnlyMonolithicICloud && !detected.isEmpty {
            return resolveExtendedConflictsSerialized(detected, keeping: choice)
        }

        let localDocument = SnippetDocument(groups: Self.sanitizeGroups(loadPrimaryGroups()))
        var result: LibraryConflictRecovery.Outcome?
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: fileURL, options: [.forReplacing], error: &coordinationError) { url in
            let capturedVersions = iCloudConflictVersionsProvider(url)
            let conflictVersions = capturedVersions.map { version in
                ConflictVersion(
                    url: version.url,
                    modificationDate: version.modificationDate,
                    deviceName: version.deviceName,
                    source: .iCloud,
                    groupName: nil,
                    targetFileURL: url
                )
            }
            let localCandidate: Data?
            do {
                switch choice {
                case .local:
                    localCandidate = try Self.encodeLibrary(localDocument.transactionGroups)
                case .remote:
                    if conflictVersions.isEmpty {
                        localCandidate = nil
                    } else if let folded = try foldConflictVersions(
                        conflictVersions,
                        initial: nil,
                        baseline: localDocument.transactionGroups
                    ) {
                        localCandidate = try Self.encodeLibrary(folded.transactionGroups)
                    } else {
                        localCandidate = nil
                    }
                case .merge:
                    if conflictVersions.isEmpty {
                        localCandidate = try Self.encodeLibrary(localDocument.transactionGroups)
                    } else if let remoteDoc = try foldConflictVersions(
                        conflictVersions,
                        initial: nil,
                        baseline: localDocument.transactionGroups
                    ), let baseDoc = commonAncestor(local: localDocument, remote: remoteDoc) {
                        let merged = LibraryDiff.mergeThreeWay(
                            base: baseDoc,
                            local: localDocument,
                            remote: remoteDoc
                        ).mergedDocument
                        localCandidate = try Self.encodeLibrary(merged.transactionGroups)
                    } else if let folded = try foldConflictVersions(
                        conflictVersions,
                        initial: localDocument,
                        baseline: localDocument.transactionGroups
                    ) {
                        localCandidate = try Self.encodeLibrary(folded.transactionGroups)
                    } else {
                        localCandidate = try Self.encodeLibrary(localDocument.transactionGroups)
                    }
                case .selective(let choices):
                    if conflictVersions.isEmpty {
                        localCandidate = try Self.encodeLibrary(localDocument.transactionGroups)
                    } else if let remoteDoc = try foldConflictVersions(
                        conflictVersions,
                        initial: nil,
                        baseline: localDocument.transactionGroups
                    ) {
                        let resolved: SnippetDocument
                        if let baseDoc = commonAncestor(local: localDocument, remote: remoteDoc) {
                            resolved = LibraryDiff.mergeThreeWay(
                                base: baseDoc,
                                local: localDocument,
                                remote: remoteDoc
                            ).applying(choices: choices)
                        } else {
                            resolved = LibraryDiff.twoWayConflictReview(
                                local: localDocument,
                                remote: remoteDoc
                            ).applying(choices: choices)
                        }
                        localCandidate = try Self.encodeLibrary(resolved.transactionGroups)
                    } else {
                        localCandidate = try Self.encodeLibrary(localDocument.transactionGroups)
                    }
                }
            } catch {
                result = .adoptionFailed(error.localizedDescription, recoveryURL: nil)
                return
            }
            // Keeping the local, merged, or folded-remote version writes these exact bytes outside
            // `coordinatedReplace`; fingerprint them first so the cleanup hold knows the file as DevType's own.
            if let localCandidate { noteOwnLibraryWrite(localCandidate, at: url) }
            let versions = capturedVersions.map { version in
                LibraryConflictRecovery.Version(url: version.url, remove: version.remove)
            }
            result = LibraryConflictRecovery.resolve(
                fileURL: url, recoveryRoot: conflictRecoveryRoot,
                localCandidate: localCandidate, versions: versions
            ) { data in
                let document = try Self.decodeDocument(from: data)
                guard document.schemaVersion <= SnippetDocument.currentSchemaVersion else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        }
        guard let result else {
            return .adoptionFailed(coordinationError?.localizedDescription ?? "File coordination did not run", recoveryURL: nil)
        }
        switch result {
        case .adoptionFailed(let reason, let recoveryURL):
            return .adoptionFailed(reason, recoveryURL: recoveryURL)
        case .adopted(let data, let recoveryURL, let cleanupPending):
            // Validation above guarantees decoding; still fail visibly if that contract changes.
            let document: SnippetDocument
            do { document = try Self.decodeDocument(from: data) }
            catch { return .adoptionFailed(error.localizedDescription, recoveryURL: recoveryURL) }
            let remaining = unresolvedConflicts()
            storePendingConflicts(remaining)
            let pending = cleanupPending ?? coordinationError?.localizedDescription
                ?? (remaining.isEmpty ? nil : "Library adopted; additional conflict versions require review")
            setLastKnownDigest(.sha(Self.sha256(of: data)))
            saveBlockLock.lock()
            _hardFailure = nil
            _saveBlocked = pending == nil ? nil : .blockedByRemoteChange
            saveBlockLock.unlock()
            lock.lock()
            _cachedGroups = document.transactionGroups
            _lastLoadIssue = remaining.isEmpty ? nil : .conflicted(path: fileURL.path, versionCount: remaining.count)
            lock.unlock()
            if remaining.isEmpty {
                baseSnapshots.save(document, for: fileURL)
            }
            if let pending { return .adoptedCleanupPending(pending, recoveryURL: recoveryURL) }
            return .adopted(recoveryURL: recoveryURL)
        }
    }

    /// Resolves Dropbox, Syncthing, OneDrive, Git merge-marker, and per-group directory
    /// conflicts while writing verified recovery copies into `conflictRecoveryRoot` before
    /// replacing live files or removing conflict copies.
    private func resolveExtendedConflictsSerialized(
        _ conflicts: [ConflictVersion],
        keeping choice: ConflictChoice
    ) -> ConflictResolutionOutcome {
        let fm = FileManager.default
        let localGroups = Self.sanitizeGroups(loadPrimaryGroups())
        let localDoc = SnippetDocument(groups: localGroups)

        // Build target document based on user's choice with strict decode validation.
        let targetDoc: SnippetDocument
        switch choice {
        case .local:
            targetDoc = localDoc
        case .remote:
            do {
                guard let folded = try foldConflictVersions(
                    conflicts,
                    initial: nil,
                    baseline: localDoc.transactionGroups
                ) else {
                    return .adoptionFailed("No conflict versions available to adopt.", recoveryURL: nil)
                }
                targetDoc = folded
            } catch {
                return .adoptionFailed(error.localizedDescription, recoveryURL: nil)
            }
        case .merge:
            do {
                if let remoteDoc = try foldConflictVersions(
                    conflicts,
                    initial: nil,
                    baseline: localDoc.transactionGroups
                ), let baseDoc = commonAncestor(local: localDoc, remote: remoteDoc) {
                    targetDoc = LibraryDiff.mergeThreeWay(
                        base: baseDoc,
                        local: localDoc,
                        remote: remoteDoc
                    ).mergedDocument
                } else {
                    targetDoc = try foldConflictVersions(
                        conflicts,
                        initial: localDoc,
                        baseline: localDoc.transactionGroups
                    ) ?? localDoc
                }
            } catch {
                return .adoptionFailed(error.localizedDescription, recoveryURL: nil)
            }
        case .selective(let choices):
            do {
                if let remoteDoc = try foldConflictVersions(
                    conflicts,
                    initial: nil,
                    baseline: localDoc.transactionGroups
                ) {
                    if let baseDoc = commonAncestor(local: localDoc, remote: remoteDoc) {
                        targetDoc = LibraryDiff.mergeThreeWay(
                            base: baseDoc,
                            local: localDoc,
                            remote: remoteDoc
                        ).applying(choices: choices)
                    } else {
                        targetDoc = LibraryDiff.twoWayConflictReview(
                            local: localDoc,
                            remote: remoteDoc
                        ).applying(choices: choices)
                    }
                } else {
                    targetDoc = localDoc
                }
            } catch {
                return .adoptionFailed(error.localizedDescription, recoveryURL: nil)
            }
        }

        // Two versions under the read bound can merge into a library over it. Refuse that before
        // the recovery copies or the live files are written, with the same per-layout bound the
        // ordinary save path enforces; the conflict stays open and nothing changes on disk.
        do {
            if libraryLocation.isDirectory || LibraryDirectoryFormat.isDirectoryLibrary(at: fileURL) {
                _ = try LibraryDirectoryFormat.encodedFiles(for: targetDoc)
            } else {
                try Self.requireWithinReadBound(Self.encodeLibrary(targetDoc.transactionGroups))
            }
        } catch {
            return .adoptionFailed(error.localizedDescription, recoveryURL: nil)
        }

        // Write verified recovery copies before touching live files.
        let recoveryFolder = conflictRecoveryRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try fm.createDirectory(at: recoveryFolder, withIntermediateDirectories: true)
            let selectedData = try Self.encodeLibrary(targetDoc.transactionGroups)
            let selectedURL = recoveryFolder.appendingPathComponent("selected.json")
            try selectedData.write(to: selectedURL, options: .atomic)
            for (index, conflict) in conflicts.enumerated() {
                if let raw = try? LibraryConflictRecovery.boundedRead(conflict.url) {
                    let altURL = recoveryFolder.appendingPathComponent("alternative-\(index)-\(conflict.url.lastPathComponent)")
                    try raw.write(to: altURL, options: .atomic)
                }
            }
            let journal = LibraryConflictRecovery.Journal(
                libraryPath: fileURL.path,
                versionCount: conflicts.count,
                selectedLocal: choice == .local,
                phase: "prepared"
            )
            try JSONEncoder().encode(journal).write(
                to: recoveryFolder.appendingPathComponent("recovery.json"),
                options: .atomic
            )
        } catch {
            return .adoptionFailed("Could not write conflict recovery copies: \(error.localizedDescription)", recoveryURL: recoveryFolder)
        }

        // Persist the chosen/merged document.
        do {
            if libraryLocation.isDirectory || LibraryDirectoryFormat.isDirectoryLibrary(at: fileURL) {
                let writeResult = try LibraryDirectoryFormat.writeDirectory(at: fileURL, document: targetDoc)
                setLastKnownDigest(writeResult.compositeDigest)
                setLastKnownFileDigests(writeResult.fileDigests)
                if case .sha(let hex) = writeResult.compositeDigest {
                    noteOwnLibraryDigest(hex, at: fileURL)
                }
            } else {
                let encoded = try Self.encodeLibrary(targetDoc.transactionGroups)
                noteOwnLibraryWrite(encoded, at: fileURL)
                var writeError: Error?
                var coordinationError: NSError?
                var didRun = false
                let coordinator = NSFileCoordinator(filePresenter: nil)
                coordinator.coordinate(
                    writingItemAt: fileURL,
                    options: [.forReplacing],
                    error: &coordinationError
                ) { coordinatedURL in
                    didRun = true
                    do {
                        try encoded.write(to: coordinatedURL, options: .atomic)
                        guard try LibraryConflictRecovery.boundedRead(coordinatedURL) == encoded else {
                            throw LibraryConflictRecovery.Failure.adoptionMismatch
                        }
                    } catch {
                        writeError = error
                    }
                }
                if let writeError { throw writeError }
                if let coordinationError { throw coordinationError }
                guard didRun else { throw CocoaError(.fileWriteUnknown) }
                setLastKnownDigest(.sha(Self.sha256(of: encoded)))
            }
        } catch {
            return .adoptionFailed("Could not write resolved library: \(error.localizedDescription)", recoveryURL: recoveryFolder)
        }

        // Clean up resolved conflict copies / NSFileVersions after the live library is safely written.
        var cleanupErrors: [String] = []
        for conflict in conflicts {
            switch conflict.source {
            case .iCloud:
                let target = conflict.targetFileURL ?? fileURL
                for version in iCloudConflictVersionsProvider(target)
                where version.url == conflict.url {
                    do { try version.remove() }
                    catch { cleanupErrors.append(error.localizedDescription) }
                }
            case .dropbox, .syncthing, .oneDrive:
                if fm.fileExists(atPath: conflict.url.path) {
                    do { try fm.removeItem(at: conflict.url) }
                    catch { cleanupErrors.append(error.localizedDescription) }
                }
            case .git:
                // The conflicted live file was already rewritten with clean JSON above.
                break
            }
        }

        let completeJournal = LibraryConflictRecovery.Journal(
            libraryPath: fileURL.path,
            versionCount: conflicts.count,
            selectedLocal: choice == .local,
            phase: cleanupErrors.isEmpty ? "complete" : "adopted"
        )
        try? JSONEncoder().encode(completeJournal).write(
            to: recoveryFolder.appendingPathComponent("recovery.json"),
            options: .atomic
        )

        let remaining = unresolvedConflicts()
        storePendingConflicts(remaining)
        let pendingMessage: String? = !cleanupErrors.isEmpty
            ? "Library adopted; conflict copy cleanup is pending: \(cleanupErrors.joined(separator: "; "))"
            : (remaining.isEmpty ? nil : "Library adopted; additional conflict versions require review")

        saveBlockLock.lock()
        _hardFailure = nil
        _saveBlocked = pendingMessage == nil ? nil : .blockedByRemoteChange
        saveBlockLock.unlock()

        lock.lock()
        _cachedGroups = targetDoc.transactionGroups
        _lastLoadIssue = remaining.isEmpty ? nil : .conflicted(path: fileURL.path, versionCount: remaining.count)
        lock.unlock()
        if remaining.isEmpty {
            baseSnapshots.save(targetDoc, for: fileURL)
        }

        if let pendingMessage {
            return .adoptedCleanupPending(pendingMessage, recoveryURL: recoveryFolder)
        }
        return .adopted(recoveryURL: recoveryFolder)
    }

    /// The order conflict versions are folded in: oldest modification date first, a version with
    /// no date before every dated one. Equal dates are ordered by the version's file path, then by
    /// source and device name, so the order is total and never depends on the order a directory
    /// listing, `NSFileVersion` or discovery returned them in.
    static func chronologicalOrder(_ versions: [ConflictVersion]) -> [ConflictVersion] {
        versions.sorted { lhs, rhs in
            let lhsDate = lhs.modificationDate ?? .distantPast
            let rhsDate = rhs.modificationDate ?? .distantPast
            if lhsDate != rhsDate { return lhsDate < rhsDate }
            if lhs.url.path != rhs.url.path { return lhs.url.path < rhs.url.path }
            if lhs.source != rhs.source { return lhs.source.rawValue < rhs.source.rawValue }
            return (lhs.deviceName ?? "") < (rhs.deviceName ?? "")
        }
    }

    /// Orders conflict versions with `chronologicalOrder`, strictly decodes every version
    /// (rejecting unreadable, corrupt, or future-schema files), and folds them chronologically via
    /// `LibraryDiff.merge`.
    func foldConflictVersions(
        _ conflicts: [ConflictVersion],
        initial: SnippetDocument?,
        baseline: [SnippetGroup]
    ) throws -> SnippetDocument? {
        var folded = initial
        for conflict in Self.chronologicalOrder(conflicts) {
            let spliceBaseline = folded?.transactionGroups ?? baseline
            let remoteDoc = try decodeConflictCandidateDocumentStrict(
                for: conflict,
                baseline: spliceBaseline
            )
            if let current = folded {
                folded = LibraryDiff.merge(local: current, remote: remoteDoc)
            } else {
                folded = remoteDoc
            }
        }
        return folded
    }

    private func decodeConflictCandidateDocumentStrict(
        for conflict: ConflictVersion,
        baseline: [SnippetGroup]
    ) throws -> SnippetDocument {
        let fileName = conflict.url.lastPathComponent
        let raw: Data
        do {
            raw = try LibraryConflictRecovery.boundedRead(conflict.url)
        } catch {
            throw ConflictFoldError.unreadable(fileName: fileName)
        }
        let payload: Data
        if conflict.source == .git,
           let text = String(data: raw, encoding: .utf8),
           let parsed = Self.extractGitConflictSides(from: text) {
            payload = Data(parsed.theirs.utf8)
        } else {
            payload = raw
        }

        // A conflict version of a per-group file (discovery sets `groupName` only for files in a
        // directory library's groups folder) holds one `SnippetGroup`, never a whole library. It
        // must not reach `decodeDocument`: a group's `{id, name, snippets}` object also decodes as
        // a legacy schema-1 flat library, which yields a single "General" group holding only this
        // group's snippets. Folded as the remote side, that reads as every other group deleted
        // remotely, so Merge, Remote and per-item resolution dropped or regrouped the library.
        if conflict.groupName != nil,
           libraryLocation.isDirectory || LibraryDirectoryFormat.isDirectoryLibrary(at: fileURL) {
            guard let remoteGroup = try? JSONDecoder().decode(SnippetGroup.self, from: payload) else {
                throw ConflictFoldError.invalidFormat(fileName: fileName)
            }
            return Self.splice(remoteGroup, into: baseline)
        }

        if let document = try? Self.decodeDocument(from: payload) {
            guard document.schemaVersion <= SnippetDocument.currentSchemaVersion else {
                throw ConflictFoldError.unsupportedSchemaVersion(
                    fileName: fileName,
                    version: document.schemaVersion,
                    maxSupported: SnippetDocument.currentSchemaVersion
                )
            }
            return document
        }

        // A bare group object outside a groups folder: splice it into a copy of the baseline.
        if let remoteGroup = try? JSONDecoder().decode(SnippetGroup.self, from: payload) {
            return Self.splice(remoteGroup, into: baseline)
        }
        throw ConflictFoldError.invalidFormat(fileName: fileName)
    }

    /// The baseline document with `remoteGroup` replacing the group it matches by ID, then by
    /// name, or appended when neither matches. Every other baseline group is kept as it is.
    private static func splice(_ remoteGroup: SnippetGroup, into baseline: [SnippetGroup]) -> SnippetDocument {
        let baseDoc = SnippetDocument(groups: baseline)
        var groups = baseDoc.groups
        if let idx = groups.firstIndex(where: { $0.id == remoteGroup.id })
            ?? groups.firstIndex(where: { $0.name == remoteGroup.name }) {
            groups[idx] = remoteGroup
        } else {
            groups.append(remoteGroup)
        }
        return SnippetDocument(groups: groups, secrets: baseDoc.secrets)
    }

    /// Launch-time housekeeping for everything the store keeps for recovery: rolling library
    /// backups and conflict-recovery folders. Both run on utility queues; a failure is logged and
    /// retried by the next trigger.
    public func scheduleRecoveryMaintenance() {
        backups.schedulePrune()
        scheduleConflictRecoveryPrune(completion: nil)
    }

    /// Conflict-recovery folders still on disk after the last prune pass, or `nil` before any
    /// pass has completed (or when the folder could not be listed) — never a guessed zero.
    public var conflictRecoveryRetainedFolderCount: Int? {
        conflictRecoveryPruneLock.lock()
        defer { conflictRecoveryPruneLock.unlock() }
        guard let report = _lastConflictRecoveryPrune, report.enumerationComplete else { return nil }
        return report.retained
    }

    func scheduleConflictRecoveryPrune(completion: ((LibraryConflictRecovery.PruneReport) -> Void)?) {
        let root = conflictRecoveryRoot
        conflictRecoveryPruneQueue.async { [weak self] in
            let report = LibraryConflictRecovery.prune(recoveryRoot: root)
            if let self {
                self.conflictRecoveryPruneLock.lock()
                self._lastConflictRecoveryPrune = report
                self.conflictRecoveryPruneLock.unlock()
            }
            completion?(report)
        }
    }

    /// Stores the snapshot without notifying. Safe to call while `lock` is held
    /// (`loadGroupsUnlocked` does) — it only touches `saveBlockLock`.
    @discardableResult
    func storePendingConflicts(_ conflicts: [ConflictVersion]) -> Bool {
        saveBlockLock.lock()
        let changed = _pendingConflicts != conflicts
        _pendingConflicts = conflicts
        saveBlockLock.unlock()
        return changed
    }

    /// Detects unresolved conflicts across iCloud (`NSFileVersion`), Dropbox (`conflicted copy`),
    /// Syncthing (`.sync-conflict-`), OneDrive (`-Copy` / ` - Copy`), and Git merge conflict
    /// markers (`<<<<<<<` / `=======` / `>>>>>>>`) for both monolithic files and per-group
    /// directory libraries.
    static func unresolvedConflicts(
        at url: URL,
        iCloudVersions: (URL) -> [CapturedICloudVersion] = defaultICloudConflictVersions(at:)
    ) -> [ConflictVersion] {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }

        if isDirectory.boolValue {
            return unresolvedDirectoryConflicts(at: url, iCloudVersions: iCloudVersions)
        }

        var results: [ConflictVersion] = []
        let versions = iCloudVersions(url)
        if !versions.isEmpty {
            results.append(contentsOf: versions.map {
                ConflictVersion(
                    url: $0.url,
                    modificationDate: $0.modificationDate,
                    deviceName: $0.deviceName,
                    source: .iCloud,
                    groupName: nil,
                    targetFileURL: url
                )
            })
        }

        // Scan sibling provider conflict copies matching this file's stem.
        let parent = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        if let siblings = try? fm.contentsOfDirectory(atPath: parent.path) {
            for name in siblings.sorted() {
                guard name != url.lastPathComponent,
                      name.lowercased().hasPrefix(stem),
                      let source = LibraryDirectoryFormat.detectConflictSource(inFileName: name) else {
                    continue
                }
                let copyURL = parent.appendingPathComponent(name)
                let modDate = currentModificationDate(at: copyURL)
                results.append(ConflictVersion(
                    url: copyURL,
                    modificationDate: modDate,
                    deviceName: source.rawValue,
                    source: source,
                    groupName: nil,
                    targetFileURL: url
                ))
            }
        }

        // Check for Git conflict markers inside the file.
        if hasGitConflictMarkers(at: url) {
            let modDate = currentModificationDate(at: url)
            results.append(ConflictVersion(
                url: url,
                modificationDate: modDate,
                deviceName: "Git",
                source: .git,
                groupName: nil,
                targetFileURL: url
            ))
        }

        return results
    }

    private static func unresolvedDirectoryConflicts(
        at root: URL,
        iCloudVersions: (URL) -> [CapturedICloudVersion]
    ) -> [ConflictVersion] {
        let fm = FileManager.default
        var results: [ConflictVersion] = []

        var filesToInspect: [(url: URL, groupName: String?)] = [
            (LibraryDirectoryFormat.manifestURL(in: root), nil),
            (LibraryDirectoryFormat.secretsURL(in: root), nil)
        ]

        let groupsDir = LibraryDirectoryFormat.groupsDirectoryURL(in: root)
        if let groupEntries = try? fm.contentsOfDirectory(atPath: groupsDir.path) {
            for name in groupEntries.sorted() {
                guard name.hasSuffix(".json") else { continue }
                let fileURL = groupsDir.appendingPathComponent(name)
                if let source = LibraryDirectoryFormat.detectConflictSource(inFileName: name) {
                    let modDate = currentModificationDate(at: fileURL)
                    let inferredGroup = inferredGroupName(from: fileURL)
                    results.append(ConflictVersion(
                        url: fileURL,
                        modificationDate: modDate,
                        deviceName: source.rawValue,
                        source: source,
                        groupName: inferredGroup,
                        targetFileURL: fileURL
                    ))
                } else {
                    filesToInspect.append((fileURL, inferredGroupName(from: fileURL)))
                }
            }
        }

        // Also check provider conflict copies for manifest.json / secrets.json in root
        // (ignoring package sidecars such as muted-apps.json, preferences.json, injection-policies.json).
        if let rootEntries = try? fm.contentsOfDirectory(atPath: root.path) {
            let manifestStem = (LibraryDirectoryFormat.manifestFileName as NSString).deletingPathExtension.lowercased()
            let secretsStem = (LibraryDirectoryFormat.secretsFileName as NSString).deletingPathExtension.lowercased()
            for name in rootEntries.sorted() {
                let lowered = name.lowercased()
                guard name.hasSuffix(".json"),
                      lowered.hasPrefix(manifestStem) || lowered.hasPrefix(secretsStem),
                      let source = LibraryDirectoryFormat.detectConflictSource(inFileName: name) else { continue }
                let copyURL = root.appendingPathComponent(name)
                let modDate = currentModificationDate(at: copyURL)
                results.append(ConflictVersion(
                    url: copyURL,
                    modificationDate: modDate,
                    deviceName: source.rawValue,
                    source: source,
                    groupName: nil,
                    targetFileURL: copyURL
                ))
            }
        }

        for item in filesToInspect {
            guard fm.fileExists(atPath: item.url.path) else { continue }
            let versions = iCloudVersions(item.url)
            if !versions.isEmpty {
                results.append(contentsOf: versions.map {
                    ConflictVersion(
                        url: $0.url,
                        modificationDate: $0.modificationDate,
                        deviceName: $0.deviceName,
                        source: .iCloud,
                        groupName: item.groupName,
                        targetFileURL: item.url
                    )
                })
            }
            if hasGitConflictMarkers(at: item.url) {
                let modDate = currentModificationDate(at: item.url)
                results.append(ConflictVersion(
                    url: item.url,
                    modificationDate: modDate,
                    deviceName: "Git",
                    source: .git,
                    groupName: item.groupName,
                    targetFileURL: item.url
                ))
            }
        }

        return results
    }

    private static func inferredGroupName(from fileURL: URL) -> String {
        if let data = try? LibraryConflictRecovery.boundedRead(fileURL),
           let group = try? JSONDecoder().decode(SnippetGroup.self, from: data) {
            return group.name
        }
        return fileURL.deletingPathExtension().lastPathComponent
    }

    static func hasGitConflictMarkers(at url: URL) -> Bool {
        guard let data = try? LibraryConflictRecovery.boundedRead(url),
              let text = String(data: data, encoding: .utf8) else { return false }
        return extractGitConflictSides(from: text) != nil
    }

    /// Extracts `(ours, theirs)` from a file containing standard Git conflict markers
    /// (`<<<<<<<`, `=======`, `>>>>>>>`). Returns `nil` when no complete conflict block exists.
    static func extractGitConflictSides(from text: String) -> (ours: String, theirs: String)? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var ours: [String] = []
        var theirs: [String] = []
        enum State { case normal, inOurs, inTheirs }
        var state = State.normal
        var foundConflict = false

        for line in lines {
            if line.hasPrefix("<<<<<<<") {
                state = .inOurs
            } else if line.hasPrefix("======="), state == .inOurs {
                state = .inTheirs
            } else if line.hasPrefix(">>>>>>>"), state == .inTheirs {
                state = .normal
                foundConflict = true
            } else {
                switch state {
                case .normal:
                    ours.append(line)
                    theirs.append(line)
                case .inOurs:
                    ours.append(line)
                case .inTheirs:
                    theirs.append(line)
                }
            }
        }

        guard foundConflict, state == .normal else { return nil }
        return (ours.joined(separator: "\n"), theirs.joined(separator: "\n"))
    }
}
