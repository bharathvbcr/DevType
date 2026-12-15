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

    /// Re-queries the file system rather than using the cached snapshot.
    public func unresolvedConflicts() -> [ConflictVersion] {
        Self.unresolvedConflicts(at: fileURL)
    }

    public enum ConflictChoice { case local, remote, merge }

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

    /// Computes a snippet-level diff between the active local library and the first unresolved
    /// remote conflict candidate (iCloud version, provider conflict copy, or Git conflict
    /// theirs-side). Safe to call off the main thread.
    public func previewConflictDiff() -> LibraryDiff? {
        let conflicts = unresolvedConflicts()
        guard let first = conflicts.first else { return nil }
        let localGroups = loadGroups()
        guard let remoteDocument = decodeConflictCandidateDocument(for: first, baseline: localGroups) else {
            return nil
        }
        return LibraryDiff.compute(from: localGroups, to: remoteDocument.transactionGroups)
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
        let detected = Self.unresolvedConflicts(at: fileURL)
        let isDirectory = LibraryDirectoryFormat.isDirectoryLibrary(at: fileURL)
        let hasOnlyMonolithicICloud = !isDirectory
            && !detected.isEmpty
            && detected.allSatisfy { $0.source == .iCloud }

        if !hasOnlyMonolithicICloud && !detected.isEmpty {
            return resolveExtendedConflictsSerialized(detected, keeping: choice)
        }

        let localDocument = SnippetDocument(groups: Self.sanitizeGroups(loadGroups()))
        let local: Data?
        do {
            switch choice {
            case .local:
                local = try Self.encodeLibrary(localDocument.transactionGroups)
            case .remote:
                local = nil
            case .merge:
                if let first = detected.first,
                   let remoteDoc = decodeConflictCandidateDocument(for: first, baseline: localDocument.transactionGroups) {
                    let merged = LibraryDiff.merge(local: localDocument, remote: remoteDoc)
                    local = try Self.encodeLibrary(merged.transactionGroups)
                } else {
                    local = try Self.encodeLibrary(localDocument.transactionGroups)
                }
            }
        } catch { return .adoptionFailed(error.localizedDescription, recoveryURL: nil) }
        // Keeping the local or merged version writes these exact bytes outside `coordinatedReplace`;
        // fingerprint them first so the cleanup hold knows the file as DevType's own.
        if let local { noteOwnLibraryWrite(local, at: fileURL) }
        var result: LibraryConflictRecovery.Outcome?
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: fileURL, options: [.forReplacing], error: &coordinationError) { url in
            let versions = (NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? []).map { version in
                LibraryConflictRecovery.Version(url: version.url, remove: { try version.remove() })
            }
            result = LibraryConflictRecovery.resolve(
                fileURL: url, recoveryRoot: conflictRecoveryRoot,
                localCandidate: local, versions: versions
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
            let remaining = Self.unresolvedConflicts(at: fileURL)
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
        let localGroups = Self.sanitizeGroups(loadGroups())
        let localDoc = SnippetDocument(groups: localGroups)

        // Build target document based on user's choice.
        var targetDoc = localDoc
        for conflict in conflicts {
            guard let remoteDoc = decodeConflictCandidateDocument(for: conflict, baseline: targetDoc.transactionGroups) else {
                if choice == .remote || choice == .merge {
                    return .adoptionFailed(
                        "Could not decode conflict candidate at \(conflict.url.lastPathComponent).",
                        recoveryURL: nil
                    )
                }
                continue
            }
            switch choice {
            case .local:
                break
            case .remote:
                targetDoc = remoteDoc
            case .merge:
                targetDoc = LibraryDiff.merge(local: targetDoc, remote: remoteDoc)
            }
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
            if LibraryDirectoryFormat.isDirectoryLibrary(at: fileURL) {
                let writeResult = try LibraryDirectoryFormat.writeDirectory(at: fileURL, document: targetDoc)
                setLastKnownDigest(writeResult.compositeDigest)
                setLastKnownFileDigests(writeResult.fileDigests)
                if case .sha(let hex) = writeResult.compositeDigest {
                    noteOwnLibraryDigest(hex, at: fileURL)
                }
            } else {
                let encoded = try Self.encodeLibrary(targetDoc.transactionGroups)
                noteOwnLibraryWrite(encoded, at: fileURL)
                try encoded.write(to: fileURL, options: .atomic)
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
                for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: target) ?? []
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

        let remaining = Self.unresolvedConflicts(at: fileURL)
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

        if let pendingMessage {
            return .adoptedCleanupPending(pendingMessage, recoveryURL: recoveryFolder)
        }
        return .adopted(recoveryURL: recoveryFolder)
    }

    private func decodeConflictCandidateDocument(
        for conflict: ConflictVersion,
        baseline: [SnippetGroup]
    ) -> SnippetDocument? {
        guard let raw = try? LibraryConflictRecovery.boundedRead(conflict.url) else { return nil }
        let payload: Data
        if conflict.source == .git,
           let text = String(data: raw, encoding: .utf8),
           let parsed = Self.extractGitConflictSides(from: text) {
            payload = Data(parsed.theirs.utf8)
        } else {
            payload = raw
        }

        if let document = try? Self.decodeDocument(from: payload),
           document.schemaVersion <= SnippetDocument.currentSchemaVersion {
            return document
        }

        // Per-group conflict file: splice the remote group into a copy of the baseline document.
        if let remoteGroup = try? JSONDecoder().decode(SnippetGroup.self, from: payload) {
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
        return nil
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
    static func unresolvedConflicts(at url: URL) -> [ConflictVersion] {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }

        if isDirectory.boolValue {
            return unresolvedDirectoryConflicts(at: url)
        }

        var results: [ConflictVersion] = []
        if let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: url), !versions.isEmpty {
            results.append(contentsOf: versions.map {
                ConflictVersion(
                    url: $0.url,
                    modificationDate: $0.modificationDate,
                    deviceName: $0.localizedNameOfSavingComputer,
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
                let modDate = (try? copyURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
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
            let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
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

    private static func unresolvedDirectoryConflicts(at root: URL) -> [ConflictVersion] {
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
                    let modDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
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

        // Also check provider conflict copies for manifest.json / secrets.json in root.
        if let rootEntries = try? fm.contentsOfDirectory(atPath: root.path) {
            for name in rootEntries.sorted() {
                guard name.hasSuffix(".json"),
                      let source = LibraryDirectoryFormat.detectConflictSource(inFileName: name) else { continue }
                let copyURL = root.appendingPathComponent(name)
                let modDate = (try? copyURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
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
            if let versions = NSFileVersion.unresolvedConflictVersionsOfItem(at: item.url), !versions.isEmpty {
                results.append(contentsOf: versions.map {
                    ConflictVersion(
                        url: $0.url,
                        modificationDate: $0.modificationDate,
                        deviceName: $0.localizedNameOfSavingComputer,
                        source: .iCloud,
                        groupName: item.groupName,
                        targetFileURL: item.url
                    )
                })
            }
            if hasGitConflictMarkers(at: item.url) {
                let modDate = (try? item.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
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
