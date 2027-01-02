import AppKit
import Carbon.HIToolbox
import ExpanderEngine

extension SnippetManagerViewController {
    // MARK: - §4.6 Undo
    //
    // Every mutation is computed against the store's latest snapshot under its RMW lock. Undo is
    // conditional on the exact state this action committed, so a newer import/editor action is
    // never erased by an old undo closure. Resource-changing edits deliberately do not enter this
    // model-only undo stack.

    /// Flips the first snippet through `mutate`, the same path a toolbar toggle uses.
    /// A test that only calls `store.mutateGroups` never reaches `finishMutation`.
    func performLibraryToggleForTesting() -> SnippetStore.GroupMutationResult {
        var result: SnippetStore.GroupMutationResult?
        mutate("test-toggle", completion: { result = $0 }, { groups in
            guard !groups.isEmpty, !groups[0].snippets.isEmpty else { return }
            groups[0].snippets[0].enabled.toggle()
        })
        let deadline = Date().addingTimeInterval(5)
        while result == nil && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        return result ?? .refused(.failed("Timed out waiting for async mutation"))
    }

    func mutate(
        _ actionName: String,
        stagedImagePaths: [String] = [],
        announcementKind: SnippetManagerAccessibilityCoordinator.MutationAnnouncementKind? = nil,
        onCommit: (() -> Void)? = nil,
        afterReload: (() -> Void)? = nil,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil,
        _ body: @escaping (inout [SnippetGroup]) -> Void
    ) {
        mutateValidated(
            actionName,
            stagedImagePaths: stagedImagePaths,
            announcementKind: announcementKind,
            onCommit: onCommit,
            afterReload: afterReload,
            completion: completion
        ) { latest in
            body(&latest)
            return true
        }
    }

    func mutateValidated(
        _ actionName: String,
        stagedImagePaths: [String] = [],
        announcementKind: SnippetManagerAccessibilityCoordinator.MutationAnnouncementKind? = nil,
        onCommit: (() -> Void)? = nil,
        afterReload: (() -> Void)? = nil,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil,
        _ body: @escaping (inout [SnippetGroup]) -> Bool
    ) {
        let store = library
        pendingMutationSelectionClamp = true
        store.mutationQueue.async { [weak self] in
            let result = store.mutateGroups(body)
            let cleanupOutcome = SnippetManagerMutationCommitter.finish(
                result,
                stagedImagePaths: stagedImagePaths,
                deleteImage: { path in
                    Self.deleteManagedImage(path, in: store)
                }
            )
            DispatchQueue.main.async {
                self?.applyMutationCompletion(
                    result,
                    completion: cleanupOutcome,
                    actionName: actionName,
                    hadStagedImages: !stagedImagePaths.isEmpty,
                    announcementKind: announcementKind,
                    onCommit: onCommit,
                    afterReload: afterReload
                )
                completion?(result)
            }
        }
    }

    func finishMutation(
        _ result: SnippetStore.GroupMutationResult,
        actionName: String,
        stagedImagePaths: [String] = [],
        onCommit: (() -> Void)? = nil
    ) {
        let store = library
        let completion = SnippetManagerMutationCommitter.finish(
            result,
            stagedImagePaths: stagedImagePaths,
            deleteImage: { path in
                Self.deleteManagedImage(path, in: store)
            }
        )
        applyMutationCompletion(
            result,
            completion: completion,
            actionName: actionName,
            hadStagedImages: !stagedImagePaths.isEmpty,
            onCommit: onCommit
        )
    }

    func applyMutationCompletion(
        _ result: SnippetStore.GroupMutationResult,
        completion: SnippetManagerMutationCommitter.Outcome,
        actionName: String,
        hadStagedImages: Bool = false,
        registerUndoOnCommit: Bool = true,
        announcementKind: SnippetManagerAccessibilityCoordinator.MutationAnnouncementKind? = nil,
        onCommit: (() -> Void)? = nil,
        afterReload: (() -> Void)? = nil
    ) {
        var committedAnnouncement: SnippetManagerAccessibilityCoordinator.MutationAnnouncementKind?
        var didCommit = false
        switch (result, completion) {
        case let (.saved(before, after), .committed(allowsUndo, cleanupFailures)):
            didCommit = true
            if allowsUndo && registerUndoOnCommit {
                registerUndo(restoring: before, expectedCurrent: after, actionName: actionName)
            }
            committedAnnouncement = announcementKind ?? .committed(actionName: actionName)
            onCommit?()
            if cleanupFailures > 0 { presentResourceCleanupFailure(count: cleanupFailures) }

        case let (.refused(outcome), .refused(_, cleanupFailures)):
            DevTypeLog.app.error("[Manager] save refused — surfacing banner")
            if let window = view.window, case .failed(let message) = outcome, !message.isEmpty {
                DevTypeAlert.warn(
                    title: loc.s("library.save.title"),
                    message: message,
                    window: window
                )
            }
            LibraryHealthMonitor.shared.refresh()
            if cleanupFailures > 0 { presentResourceCleanupFailure(count: cleanupFailures) }

        case let (.rejected, .stale(cleanupFailures)):
            DevTypeLog.app.notice("[Manager] stale action refused")
            DevTypeAlert.warn(
                title: loc.s("library.save.title"),
                message: loc.s("manager.action.stale.message"),
                window: view.window
            )
            if cleanupFailures > 0 { presentResourceCleanupFailure(count: cleanupFailures) }

        case let (.unchanged, .unchanged(cleanupFailures)):
            // A staged duplicate becoming a no-op means its target disappeared while the action
            // was in flight. The staged file was compensated; make the stale action visible.
            if hadStagedImages {
                DevTypeAlert.warn(
                    title: loc.s("library.save.title"),
                    message: loc.s("manager.action.stale.message"),
                    window: view.window
                )
            }
            if cleanupFailures > 0 { presentResourceCleanupFailure(count: cleanupFailures) }

        default:
            assertionFailure("Mutation result and cleanup projection diverged")
        }

        reloadGroups(clampSelectionOnRemoval: true)
        pendingMutationSelectionClamp = false
        if didCommit {
            afterReload?()
        }
        if let committedAnnouncement {
            accessibilityCoordinator.announceMutation(committedAnnouncement)
        }
    }

    static func deleteManagedImage(
        _ path: String,
        in store: SnippetStore,
        deleteFile: ((String) -> Bool)? = nil
    ) -> Bool {
        let result = store.deleteImageIfUnreferenced(path) { candidate in
            if let deleteFile { return deleteFile(candidate) }
            if case .success = SnippetEditResourceAccess.live.deleteImage(candidate) { return true }
            return false
        }
        if result == .removed {
            // A path can be reused by a later import; a stale decode must not outlive its file.
            SnippetThumbnailCache.shared.invalidate(path: path)
        }
        return result == .removed || result == .retainedReferenced
    }

    private func presentResourceCleanupFailure(count: Int) {
        DevTypeLog.app.error(
            "[Manager] attachment cleanup incomplete count=\(count, privacy: .public)"
        )
        DevTypeAlert.warn(
            title: loc.s("manager.resources.cleanupFailed.title"),
            message: loc.s("manager.resources.cleanupFailed.message", count),
            window: view.window
        )
    }

    private func registerUndo(
        restoring snapshot: [SnippetGroup],
        expectedCurrent: [SnippetGroup],
        actionName: String
    ) {
        snippetUndoManager.registerUndo(withTarget: snippetUndoTarget) { target in
            guard let owner = target.owner else { return }
            let isRedo = owner.snippetUndoManager.isRedoing
            // Register the inverse action synchronously while UndoManager is still
            // in its undoing/redoing state so it lands on the opposite stack.
            owner.registerUndo(
                restoring: expectedCurrent,
                expectedCurrent: snapshot,
                actionName: actionName
            )
            let store = owner.library
            store.mutationQueue.async { [weak target] in
                let result = store.replaceGroups(
                    ifCurrent: expectedCurrent,
                    with: snapshot
                )
                let completion = SnippetManagerMutationCommitter.finish(
                    result,
                    stagedImagePaths: [],
                    deleteImage: { path in
                        Self.deleteManagedImage(path, in: store)
                    }
                )
                DispatchQueue.main.async {
                    guard let owner = target?.owner else { return }
                    switch result {
                    case .rejected, .refused:
                        owner.snippetUndoManager.removeAllActions(withTarget: owner.snippetUndoTarget)
                    case .saved, .unchanged:
                        break
                    }
                    owner.applyMutationCompletion(
                        result,
                        completion: completion,
                        actionName: actionName,
                        registerUndoOnCommit: false,
                        announcementKind: isRedo
                            ? .redone(actionName: actionName)
                            : .undone(actionName: actionName)
                    )
                }
            }
        }
        snippetUndoManager.setActionName(actionName)
    }

    func groupIndex(for snippetID: UUID) -> (Int, Int)? {
        for gi in groups.indices {
            if let si = groups[gi].snippets.firstIndex(where: { $0.id == snippetID }) {
                return (gi, si)
            }
        }
        return nil
    }

    // MARK: - Selection draft

    /// The captured selection is the only input. Callers must not re-read the
    /// selection after a palette or Services panel has become key.
    enum SelectionSnippetDraft {
        /// `.string` is `public.utf8-plain-text`. Services may send only the legacy
        /// `NSStringPboardType`, which is the other type declared in `NSSendTypes`.
        static func serviceText(from pasteboard: NSPasteboard) -> String? {
            if let text = pasteboard.string(forType: .string) { return text }
            return pasteboard.string(forType: NSPasteboard.PasteboardType("NSStringPboardType"))
        }

        static func make(fromCapturedText capturedText: String?) -> SnippetModel? {
            guard let capturedText, !SelectionReader.isBlankSelection(capturedText) else { return nil }
            let limit = SnippetImporter.SnippetImportLimits.maxReplacementCharacters
            let body = capturedText.count > limit
                ? String(capturedText.prefix(limit))
                : capturedText
            return SnippetModel(
                title: "",
                triggerKeyword: "",
                replacementText: body,
                isCaseSensitive: true,
                isSecret: false
            )
        }
    }

    // MARK: - Snippet actions

    @objc func addSnippet() {
        presentNewSnippetDraft(nil)
    }

    /// Opens the editor on `draft` without saving. `nil` is the blank new-snippet path.
    func presentNewSnippetDraft(_ draft: SnippetModel?) {
        presentEditor(for: nil, draft: draft)
    }

    @objc func addSnippetFromTemplate() {
        SnippetTemplatePanel.present(from: view.window, store: store) { [weak self] template in
            guard let self else { return }
            let draft = template.makeDraft(loc: self.loc)
            self.presentEditor(for: nil, draft: draft)
        }
    }

    @objc func editSelectedSnippet() {
        flushPendingFilter()
        let selectedRow = tableView.selectedRow
        guard selectedRow >= 0 && selectedRow < snippets.count else { return }
        openAdvancedEditorFromInspector(for: snippets[selectedRow])
    }

    func commitInlineInspectorEdit(
        original: SnippetModel,
        updated: SnippetModel,
        pendingRTFDDocument: NSAttributedString? = nil,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil
    ) {
        guard let pendingRTFDDocument else {
            inspectorController.markCommitted(updated)
            mutateValidated(loc.s("manager.undo.edit"), completion: completion) { groups in
                for gi in groups.indices {
                    if let si = groups[gi].snippets.firstIndex(where: { $0.id == original.id }) {
                        guard groups[gi].snippets[si] == original else { return false }
                        groups[gi].snippets[si] = updated
                        return true
                    }
                }
                return false
            }
            return
        }

        let store = library
        let actionName = loc.s("manager.undo.edit")
        let resources = inlineEditResourcesOverride ?? SnippetEditResourceAccess.using(
            secretStore: .shared,
            richTextStore: inspectorController.richTextStore,
            snippetStore: store
        )
        let transaction = SnippetEditTransaction(resources: resources)
        var committedResult: SnippetStore.GroupMutationResult?

        pendingMutationSelectionClamp = true
        transaction.saveAsync(
            on: store.mutationQueue,
            snippet: updated,
            existing: original,
            pickedImageURL: nil,
            pendingRTFDDocument: pendingRTFDDocument,
            secretIntent: .remove,
            groupID: nil,
            persist: { candidate, _ in
                return .mutating(
                    store: store,
                    mutation: { latest in
                        for gi in latest.indices {
                            if let si = latest[gi].snippets.firstIndex(where: { $0.id == original.id }) {
                                guard latest[gi].snippets[si] == original else { return false }
                                latest[gi].snippets[si] = candidate
                                return true
                            }
                        }
                        return false
                    },
                    finalize: { [weak self] before, after in
                        committedResult = .saved(before: before, after: after)
                        guard let self else { return }
                        let committed = after.flatMap(\.snippets).first(where: { $0.id == original.id })
                            ?? candidate
                        if SnippetLibraryEdit.supportsModelOnlyUndo(existing: original, candidate: committed) {
                            self.registerUndo(
                                restoring: before,
                                expectedCurrent: after,
                                actionName: actionName
                            )
                        }
                        self.inspectorController.markCommitted(committed)
                        self.groups = after
                        self.reloadGroups(clampSelectionOnRemoval: true)
                        self.pendingMutationSelectionClamp = false
                        self.accessibilityCoordinator.announceMutation(.committed(actionName: actionName))
                    }
                )
            },
            completion: { [weak self] outcome in
                guard let self else {
                    completion?(committedResult ?? .rejected(current: store.loadGroups()))
                    return
                }
                switch outcome {
                case .committed, .committedWithWarning:
                    completion?(committedResult ?? .saved(before: self.groups, after: self.groups))
                case .failed(let failure):
                    self.pendingMutationSelectionClamp = false
                    let currentGroups = store.loadGroups()
                    let result: SnippetStore.GroupMutationResult
                    switch failure {
                    case .persistence(.blockedByRemoteChange):
                        result = .rejected(current: currentGroups)
                        DevTypeAlert.warn(
                            title: self.loc.s("library.save.title"),
                            message: self.loc.s("manager.action.stale.message"),
                            window: self.view.window
                        )
                    case .persistence(let saveOutcome):
                        result = .refused(saveOutcome)
                        LibraryHealthMonitor.shared.refresh()
                    case .rtfdStaging:
                        result = .refused(.failed(self.loc.s("editor.transaction.rtfdStageFailed")))
                        DevTypeAlert.warn(
                            title: self.loc.s("library.save.title"),
                            message: self.loc.s("editor.transaction.rtfdStageFailed"),
                            window: self.view.window
                        )
                    default:
                        result = .refused(.failed(self.loc.s("editor.transaction.saveFailed")))
                        DevTypeAlert.warn(
                            title: self.loc.s("library.save.title"),
                            message: self.loc.s("editor.transaction.saveFailed"),
                            window: self.view.window
                        )
                    }
                    self.reloadGroups(clampSelectionOnRemoval: true)
                    completion?(result)
                }
            }
        )
    }

    func openAdvancedEditorFromInspector(for snippet: SnippetModel) {
        if inspectorController.hasUnsavedChanges,
           inspectorController.inspectedSnippetID == snippet.id {
            if let commit = inspectorController.pendingValidCommit() {
                commitInlineInspectorEdit(
                    original: commit.original,
                    updated: commit.updated,
                    pendingRTFDDocument: commit.pendingRTFDDocument
                ) { [weak self] result in
                    guard let self else { return }
                    if case .saved(_, let after) = result {
                        let committed = after.flatMap(\.snippets).first(where: { $0.id == commit.original.id })
                            ?? commit.updated
                        self.presentEditor(for: committed, draft: nil)
                    }
                }
                return
            }
            confirmDiscardInvalidInspectorDraft(
                onProceed: { [weak self] in
                    self?.presentEditor(for: snippet, draft: nil)
                },
                onCancel: {}
            )
            return
        }
        presentEditor(for: snippet, draft: nil)
    }

    private func presentEditor(for existing: SnippetModel?, draft: SnippetModel?) {
        let store = library
        let fallbackGroupID = selectedGroupID
        let actionName = loc.s(existing != nil ? "manager.undo.edit" : "manager.undo.add")
        SnippetEditorSheet.present(
            from: view.window,
            existing: existing,
            draft: draft,
            groups: groups,
            currentGroupID: fallbackGroupID,
            completion: { [weak self] snippet, chosenGroupID in
                return .mutating(
                    store: store,
                    mutation: { latest in
                        if let existing {
                            guard latest.flatMap(\.snippets).first(where: { $0.id == existing.id }) == existing else {
                                return false
                            }
                        }
                        guard let after = SnippetLibraryEdit.applying(
                            snippet: snippet,
                            existingID: existing?.id,
                            chosenGroupID: chosenGroupID,
                            fallbackGroupID: fallbackGroupID,
                            to: latest
                        ) else { return false }
                        latest = after
                        return true
                    },
                    finalize: { [weak self] before, after in
                        guard let self else { return }
                        // Undo is registered only after both the library and resources commit,
                        // and only when the model-only undo stack can restore the full prior state.
                        if SnippetLibraryEdit.supportsModelOnlyUndo(existing: existing, candidate: snippet) {
                            self.registerUndo(
                                restoring: before,
                                expectedCurrent: after,
                                actionName: actionName
                            )
                        }
                        self.groups = after
                        self.reloadGroups(clampSelectionOnRemoval: true)
                        self.accessibilityCoordinator.announceMutation(.committed(actionName: actionName))
                        if existing == nil {
                            OnboardingChecklistStore.shared.markCustomSnippetCreated()
                        }
                    }
                )
            }
        )
    }

    @objc func deleteSnippet() {
        flushPendingFilter()
        let selectedRow = tableView.selectedRow
        guard selectedRow >= 0 && selectedRow < snippets.count else { return }
        let snippet = snippets[selectedRow]

        // The secret variant of this warning lives in `SecretManagerViewController`, which owns
        // the only rows that can be secrets.
        DevTypeAlert.confirm(
            title: loc.s("manager.delete.confirm.title"),
            message: loc.s("manager.delete.confirm.message", snippet.displayTitle),
            confirmTitle: loc.s("manager.delete"),
            destructive: true,
            window: view.window
        ) { [weak self] in
            guard let self else { return }
            // §4.6: delete used to be a modal confirm and then gone forever.
            self.mutateValidated(self.loc.s("manager.undo.delete")) { groups in
                for gi in groups.indices {
                    if let si = groups[gi].snippets.firstIndex(where: { $0.id == snippet.id }) {
                        guard groups[gi].snippets[si] == snippet else { return false }
                        groups[gi].snippets.remove(at: si)
                        return true
                    }
                }
                return false
            }
        }
    }

    @objc func duplicateSelectedSnippet() {
        let row = tableView.selectedRow
        guard row >= 0, row < snippets.count else { return }
        duplicateSnippets([snippets[row]], actionName: loc.s("manager.undo.duplicate"))
    }

    /// Runs single and bulk duplication asynchronously on `library.mutationQueue`:
    /// 1. Validates targets and copies image attachments **outside** `rmwLock`.
    /// 2. Re-validates targets and applies pre-staged image paths inside `mutateGroups`.
    /// 3. Cleans up staged files off-main on failure, rejection, or refusal, then updates UI on main.
    func duplicateSnippets(
        _ selectedSnippets: [SnippetModel],
        actionName: String,
        completion: ((SnippetStore.GroupMutationResult?) -> Void)? = nil
    ) {
        let store = library
        let imageDuplicator = duplicateImageOverride
        let stagedImageDeleter = deleteStagedImageOverride
        store.mutationQueue.async { [weak self] in
            let preflightGroups = store.loadGroups()
            guard let preflightTargets = SnippetDuplicationPlanner.validatedTargets(
                for: selectedSnippets,
                in: preflightGroups
            ) else {
                DispatchQueue.main.async {
                    self?.applyMutationCompletion(
                        .rejected(current: preflightGroups),
                        completion: .stale(cleanupFailures: 0),
                        actionName: actionName,
                        hadStagedImages: false
                    )
                    completion?(.rejected(current: preflightGroups))
                }
                return
            }

            var stagedBySnippetID: [UUID: String] = [:]
            var stagedImagePaths: [String] = []
            do {
                for target in preflightTargets where target.snippet.isImageSnippet {
                    let copied = try Self.duplicateImageAttachment(
                        target.snippet.imagePath,
                        override: imageDuplicator
                    )
                    guard !copied.isEmpty else {
                        throw ImageAttachmentStore.StoreError.saveFailed(target.snippet.imagePath)
                    }
                    stagedBySnippetID[target.snippet.id] = copied
                    stagedImagePaths.append(copied)
                }
            } catch {
                let cleanupFailures = stagedImagePaths.reduce(into: 0) { failures, path in
                    if !Self.deleteManagedImage(path, in: store, deleteFile: stagedImageDeleter) { failures += 1 }
                }
                DispatchQueue.main.async {
                    self?.presentFailedDuplication(error, cleanupFailures: cleanupFailures)
                    completion?(nil)
                }
                return
            }

            let result = store.mutateGroups { latest in
                guard let targets = SnippetDuplicationPlanner.validatedTargets(
                    for: selectedSnippets,
                    in: latest
                ) else { return false }

                var planner = SnippetDuplicationPlanner(existing: latest.flatMap(\.snippets))
                var duplicatesByGroupIndex: [Int: [SnippetModel]] = [:]
                do {
                    for target in targets {
                        let duplicate = try planner.duplicate(target.snippet) { _ in
                            guard let preStaged = stagedBySnippetID[target.snippet.id] else {
                                throw ImageAttachmentStore.StoreError.saveFailed(target.snippet.imagePath)
                            }
                            return preStaged
                        }
                        duplicatesByGroupIndex[target.groupIndex, default: []].append(duplicate)
                    }
                    for groupIndex in latest.indices {
                        latest[groupIndex].snippets.append(
                            contentsOf: duplicatesByGroupIndex[groupIndex] ?? []
                        )
                    }
                    return true
                } catch {
                    return false
                }
            }

            let cleanupOutcome = SnippetManagerMutationCommitter.finish(
                result,
                stagedImagePaths: stagedImagePaths,
                deleteImage: { path in
                    Self.deleteManagedImage(path, in: store, deleteFile: stagedImageDeleter)
                }
            )
            DispatchQueue.main.async {
                self?.applyMutationCompletion(
                    result,
                    completion: cleanupOutcome,
                    actionName: actionName,
                    hadStagedImages: !stagedImagePaths.isEmpty
                )
                completion?(result)
            }
        }
    }

    func duplicateImageAttachment(_ path: String, imageStore: ImageAttachmentStore = .shared) throws -> String {
        try Self.duplicateImageAttachment(path, override: duplicateImageOverride, imageStore: imageStore)
    }

    private static func duplicateImageAttachment(
        _ path: String,
        override: ((String) throws -> String)?,
        imageStore: ImageAttachmentStore = .shared
    ) throws -> String {
        if let override {
            return try override(path)
        }
        guard let sourceURL = imageStore.containedURL(forImagePath: path) else {
            throw ImageAttachmentStore.StoreError.unreadableImage(path)
        }
        return try imageStore.importImage(from: sourceURL)
    }

    private func presentDuplicationFailure(_ error: Error) {
        DevTypeAlert.warn(
            title: loc.s("manager.duplicate"),
            message: error.localizedDescription,
            window: view.window
        )
    }

    private func presentFailedDuplication(_ error: Error, cleanupFailures: Int) {
        presentDuplicationFailure(error)
        if cleanupFailures > 0 { presentResourceCleanupFailure(count: cleanupFailures) }
        reloadGroups()
    }

    func finishFailedDuplication(_ error: Error, stagedImagePaths: [String]) {
        let store = library
        let cleanupFailures = stagedImagePaths.reduce(into: 0) { failures, path in
            if !Self.deleteManagedImage(path, in: store) { failures += 1 }
        }
        presentFailedDuplication(error, cleanupFailures: cleanupFailures)
    }

    @objc func moveSelectedSnippetToGroup(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let destID = UUID(uuidString: raw),
              groups.contains(where: { $0.id == destID }) else { return }
        let row = tableView.selectedRow
        guard row >= 0, row < snippets.count else { return }
        let snippetID = snippets[row].id
        mutate(loc.s("manager.undo.move")) { groups in
            guard let sourceGroup = groups.firstIndex(where: {
                $0.snippets.contains(where: { $0.id == snippetID })
            }),
            let sourceSnippet = groups[sourceGroup].snippets.firstIndex(where: { $0.id == snippetID }),
            let destinationGroup = groups.firstIndex(where: { $0.id == destID }),
            sourceGroup != destinationGroup else { return }
            let snippet = groups[sourceGroup].snippets.remove(at: sourceSnippet)
            groups[destinationGroup].snippets.append(snippet)
        }
    }
}
