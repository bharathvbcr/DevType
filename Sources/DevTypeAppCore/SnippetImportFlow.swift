import AppKit
import ExpanderEngine

/// Rebases slow, model-generated tag suggestions onto the current library. Suggestions are tied
/// to the exact title/body/secret state and group context the model saw; unrelated changes such as
/// enabled state may coexist, while moved, edited, deleted, already-tagged, or ambiguous duplicate
/// UUID targets are skipped instead of restoring the minutes-old input snapshot.
struct SnippetTagSuggestionMerge {
    struct Summary: Equatable {
        var applied: Int
        var stale: Int
    }

    private struct Candidate {
        let groupID: UUID
        let groupName: String
        let snippetID: UUID
        let title: String
        let replacementText: String
        let isSecret: Bool
        let priorTags: [String]
        let suggestedTags: [String]
    }

    private let candidates: [Candidate]

    init(baseline: [SnippetGroup], tagged: [SnippetGroup]) {
        // Indexed once. The nested `first(where:)` this replaces rescanned the tagged library
        // for every baseline snippet, so tagging a whole library was quadratic in its size.
        var taggedGroupsByID: [UUID: SnippetGroup] = [:]
        for group in tagged where taggedGroupsByID[group.id] == nil {
            taggedGroupsByID[group.id] = group
        }
        var taggedSnippetsByGroup: [UUID: [UUID: SnippetModel]] = [:]
        for (groupID, group) in taggedGroupsByID {
            var byID: [UUID: SnippetModel] = [:]
            // First occurrence wins, matching `first(where:)`.
            for snippet in group.snippets where byID[snippet.id] == nil {
                byID[snippet.id] = snippet
            }
            taggedSnippetsByGroup[groupID] = byID
        }

        var changes: [Candidate] = []
        for baselineGroup in baseline {
            guard taggedGroupsByID[baselineGroup.id] != nil,
                  let taggedSnippets = taggedSnippetsByGroup[baselineGroup.id] else { continue }
            for baselineSnippet in baselineGroup.snippets {
                guard let taggedSnippet = taggedSnippets[baselineSnippet.id],
                      taggedSnippet.tags != baselineSnippet.tags else { continue }
                changes.append(Candidate(
                    groupID: baselineGroup.id,
                    groupName: baselineGroup.name,
                    snippetID: baselineSnippet.id,
                    title: baselineSnippet.title,
                    replacementText: baselineSnippet.replacementText,
                    isSecret: baselineSnippet.isSecret,
                    priorTags: baselineSnippet.tags,
                    suggestedTags: taggedSnippet.tags
                ))
            }
        }
        candidates = changes
    }

    func apply(to groups: inout [SnippetGroup]) -> Summary {
        var summary = Summary(applied: 0, stale: 0)
        // Every occurrence of each snippet ID, found in one pass rather than one full scan of
        // the library per candidate. A duplicate UUID still yields more than one location and
        // is still refused below — this changes the cost, not the rule.
        var locationsByID: [UUID: [(group: Int, snippet: Int)]] = [:]
        for groupIndex in groups.indices {
            for snippetIndex in groups[groupIndex].snippets.indices {
                let id = groups[groupIndex].snippets[snippetIndex].id
                locationsByID[id, default: []].append((groupIndex, snippetIndex))
            }
        }

        for candidate in candidates {
            let locations = locationsByID[candidate.snippetID] ?? []
            guard locations.count == 1, let location = locations.first else {
                summary.stale += 1
                continue
            }
            let group = groups[location.group]
            let snippet = group.snippets[location.snippet]
            guard group.id == candidate.groupID,
                  group.name == candidate.groupName,
                  snippet.title == candidate.title,
                  snippet.replacementText == candidate.replacementText,
                  snippet.isSecret == candidate.isSecret,
                  snippet.tags == candidate.priorTags else {
                summary.stale += 1
                continue
            }

            groups[location.group].snippets[location.snippet].tags = candidate.suggestedTags
            summary.applied += 1
        }
        return summary
    }
}

// MARK: - §4.8 / §1.10 (UI half) — one import flow instead of two

//
// The open panel, the format hint, the "Import Complete" alert, and the failure
// alert were duplicated between `AppDelegate.importSnippets(_:)` (:534-574) and
// `SnippetManagerViewController.importSnippets()` (:868-903), with different
// strings and different sheet behaviour. Both were also hardcoded English.
//
// This also moves the app onto the store's `ImportMode` API: `.merge` never
// removes a local snippet, where the old `importGroups` replaced same-named
// groups wholesale (§1.10) — so importing an Espanso `base.yml` no longer
// obliterates the user's `General` group. The returned `ImportSummary` gives the
// user a real added/updated/unchanged diff instead of a bare count.

enum SnippetImportFlow {

    /// Serializes parse, preview, and commit as one user-visible operation. In particular, the
    /// immutable prepared plan remains owned until the preview is cancelled or that exact plan is
    /// committed; a second entry point can never race it with a second read-modify-write.
    private static let operationGate = SnippetOperationGate()

    private final class ImportSourceMenuTarget: NSObject {
        private let onFileImport: () -> Void
        private let onLiveMacOSImport: () -> Void

        init(
            onFileImport: @escaping () -> Void,
            onLiveMacOSImport: @escaping () -> Void
        ) {
            self.onFileImport = onFileImport
            self.onLiveMacOSImport = onLiveMacOSImport
        }

        @objc func selectFile(_ sender: Any?) {
            onFileImport()
        }

        @objc func selectLiveMacOS(_ sender: Any?) {
            onLiveMacOSImport()
        }
    }

    /// Presents a source menu anchored to `anchorView` offering either the standard file/folder
    /// import panel or direct live import from macOS Text Replacements.
    static func presentImportMenu(
        from anchorView: NSView?,
        window: NSWindow?,
        store: SnippetStore = .shared,
        completion: (() -> Void)? = nil
    ) {
        guard let anchorView else {
            present(from: window, store: store, completion: completion)
            return
        }
        let loc = LocalizationManager.shared
        let target = ImportSourceMenuTarget(
            onFileImport: {
                present(from: window, store: store, completion: completion)
            },
            onLiveMacOSImport: {
                presentLiveMacOSTextReplacements(from: window, store: store, completion: completion)
            }
        )
        let menu = NSMenu()
        let fileItem = NSMenuItem(
            title: loc.s("import.source.file"),
            action: #selector(ImportSourceMenuTarget.selectFile(_:)),
            keyEquivalent: ""
        )
        fileItem.target = target
        let liveMacOSItem = NSMenuItem(
            title: loc.s("import.source.macOSTextReplacements"),
            action: #selector(ImportSourceMenuTarget.selectLiveMacOS(_:)),
            keyEquivalent: ""
        )
        liveMacOSItem.target = target
        menu.addItem(fileItem)
        menu.addItem(liveMacOSItem)
        withExtendedLifetime(target) {
            let location = NSPoint(x: 0, y: anchorView.bounds.height + 4)
            _ = menu.popUp(positioning: nil, at: location, in: anchorView)
        }
    }

    /// Directly imports live macOS Text Replacements from the local KeyboardServices
    /// database (falling back to global preferences) and routes them through the standard
    /// preview sheet and commit flow.
    static func presentLiveMacOSTextReplacements(
        from window: NSWindow?,
        store: SnippetStore = .shared,
        completion: (() -> Void)? = nil
    ) {
        let loc = LocalizationManager.shared
        guard operationGate.begin() else {
            DevTypeAlert.info(
                title: loc.s("alert.import.inprogress.title"),
                message: loc.s("alert.import.inprogress.message"),
                window: window
            )
            return
        }

        perform(store: store, window: window, completion: completion) { existingGroups in
            try SnippetImporter.prepareLiveMacOSTextReplacementImport(existingGroups: existingGroups)
        }
    }

    /// Presents the open panel, imports with `.merge`, and reports the result.
    /// `window` makes both the panel and the result alert sheets.
    static func present(
        from window: NSWindow?,
        store: SnippetStore = .shared,
        completion: (() -> Void)? = nil
    ) {
        let loc = LocalizationManager.shared
        guard operationGate.begin() else {
            DevTypeAlert.info(
                title: loc.s("alert.import.inprogress.title"),
                message: loc.s("alert.import.inprogress.message"),
                window: window
            )
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = loc.s("alert.import.prompt")
        panel.message = loc.s("alert.import.message")

        if let first = SnippetImporter.detectedSources().first {
            panel.directoryURL = (first.kind == .textExpander || first.kind == .macOSTextReplacement)
                ? first.url.deletingLastPathComponent()
                : first.url
        }

        let finish: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, !panel.urls.isEmpty else {
                resetImportState()
                return
            }
            perform(urls: panel.urls, store: store, window: window, completion: completion)
        }

        if let window {
            panel.beginSheetModal(for: window, completionHandler: finish)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            panel.begin(completionHandler: finish)
        }
    }

    private static func perform(
        urls: [URL],
        store: SnippetStore,
        window: NSWindow?,
        completion: (() -> Void)?
    ) {
        perform(store: store, window: window, completion: completion) { existingGroups in
            try SnippetImporter.prepareImport(from: urls, existingGroups: existingGroups)
        }
    }

    private static func perform(
        store: SnippetStore,
        window: NSWindow?,
        completion: (() -> Void)?,
        preparePlan: @escaping ([SnippetGroup]) throws -> SnippetImporter.ImportPlan
    ) {
        let loc = LocalizationManager.shared
        let parsingProgress = DevTypeProgressPresentation.present(
            title: loc.s("alert.import.progress.parsing.title"),
            message: loc.s("alert.import.progress.parsing.message"),
            window: window
        )

        // Parse once, precompute all mode previews against one snapshot, then commit the remediated plan.
        DispatchQueue.global(qos: .userInitiated).async { [store] in
            do {
                let existingGroups = store.loadGroups()
                let plan = try preparePlan(existingGroups)
                let preview = store.previewImportAllModes(plan)
                DispatchQueue.main.async {
                    parsingProgress.dismiss()
                    SnippetImportPreviewSheet.present(
                        from: window,
                        previewSet: preview,
                        recomputePreviewSet: { updatedPlan in
                            SnippetStore.previewImportAllModes(updatedPlan, against: existingGroups)
                        },
                        onConfirmPlan: { mode, remediatedPlan in
                            let committingProgress = DevTypeProgressPresentation.present(
                                title: loc.s("alert.import.progress.committing.title"),
                                message: loc.s("alert.import.progress.committing.message"),
                                window: window
                            )
                            DispatchQueue.global(qos: .userInitiated).async {
                                let outcome: Result<
                                    (result: SnippetImporter.ImportResult, summary: SnippetStore.ImportSummary),
                                    Error
                                >
                                outcome = .success(commitPlan(remediatedPlan, mode: mode, store: store))
                                DispatchQueue.main.async {
                                    committingProgress.dismiss()
                                    operationGate.finish()
                                    report(outcome, window: window, loc: loc, completion: completion)
                                }
                            }
                        },
                        onCancel: {
                            resetImportState()
                        }
                    )
                }
            } catch {
                DispatchQueue.main.async {
                    parsingProgress.dismiss()
                    operationGate.finish()
                    report(.failure(error), window: window, loc: loc, completion: completion)
                }
            }
        }
    }

    /// The single post-commit step of an import. Commits `remediatedPlan` into `store` and,
    /// only if the snippet library save succeeds, applies everything else the user approved in
    /// the preview: the selected package sidecars (`muted-apps.json`, `preferences.json`,
    /// `injection-policies.json`) and the Espanso app rules approved for a global mute. A
    /// refused save changes none of them.
    static func commitPlan(
        _ remediatedPlan: SnippetImporter.ImportPlan,
        mode: SnippetStore.ImportMode,
        store: SnippetStore,
        muteStore: AppMuteStore = .shared,
        preferencesStore: SyncedPreferencesStore = .shared,
        injectionPolicyStore: AppInjectionPolicyStore = .shared,
        appRuleStore: AppRuleStore = .shared
    ) -> (result: SnippetImporter.ImportResult, summary: SnippetStore.ImportSummary) {
        let committed = store.commitImport(remediatedPlan, mode: mode)
        guard committed.summary.outcome.didSave else {
            return committed
        }

        applyApprovedGlobalMutes(from: remediatedPlan, to: muteStore)
        let sidecarNotes = applySelectedSidecars(
            from: remediatedPlan,
            muteStore: muteStore,
            preferencesStore: preferencesStore,
            injectionPolicyStore: injectionPolicyStore,
            appRuleStore: appRuleStore
        )
        guard !sidecarNotes.isEmpty else {
            return committed
        }
        return (
            result: committed.result.appendingNotes(sidecarNotes),
            summary: committed.summary
        )
    }

    private static func applySelectedSidecars(
        from plan: SnippetImporter.ImportPlan,
        muteStore: AppMuteStore,
        preferencesStore: SyncedPreferencesStore,
        injectionPolicyStore: AppInjectionPolicyStore,
        appRuleStore: AppRuleStore
    ) -> [SnippetImporter.ImportNote] {
        var notes: [SnippetImporter.ImportNote] = []
        var skippedAnySidecar = false

        if plan.hasAppRulesSidecar, let appRules = plan.appRules {
            if plan.restoreAppRules {
                appRuleStore.replaceAll(appRules)
                notes.append(.appRulesRestored)
            } else {
                skippedAnySidecar = true
            }
        } else {
            if plan.hasMutedAppsSidecar, let mutedApps = plan.mutedApps {
                if plan.restoreMutedApps {
                    if let filterMode = plan.mutedAppsFilterMode {
                        muteStore.setMode(filterMode)
                    }
                    let mergedCount = muteStore.merge(mutedApps)
                    if mergedCount > 0 {
                        notes.append(.mutedAppsRestored(mergedCount))
                    }
                } else {
                    skippedAnySidecar = true
                }
            }

            if plan.hasInjectionPoliciesSidecar, let injectionPolicies = plan.injectionPolicies {
                if plan.restoreInjectionPolicies {
                    injectionPolicyStore.replaceAll(injectionPolicies)
                    notes.append(.injectionPoliciesRestored)
                } else {
                    skippedAnySidecar = true
                }
            }
        }

        if plan.hasPreferencesSidecar, let preferences = plan.preferences {
            if plan.restorePreferences {
                preferencesStore.applySnapshot(
                    preferences,
                    persistToDisk: preferencesStore.isFollowingLibraryPackage
                )
                notes.append(.preferencesRestored)
            } else {
                skippedAnySidecar = true
            }
        }

        if skippedAnySidecar {
            notes.append(.sidecarsSkipped)
        }

        return notes
    }

    /// Runs `SnippetLibraryTagger` over the library and writes the result back.
    ///
    /// Reloads the groups inside the task rather than capturing them: the batch takes a model
    /// call per snippet, and writing back a snapshot taken minutes earlier would revert
    /// anything the user changed meanwhile.
    private static func tagImportedLibrary(window: NSWindow?, loc: LocalizationManager) {
        guard #available(macOS 26.0, *) else { return }
        #if canImport(FoundationModels)
        Task { @MainActor in
            let groups = SnippetStore.shared.loadGroups()
            let (updated, summary) = await SnippetLibraryTagger.tagLibrary(
                groups,
                engine: SnippetTagSuggester.foundationModelsEngine()
            )
            let merge = SnippetTagSuggestionMerge(baseline: groups, tagged: updated)
            let (mutation, commitSummary) = await withCheckedContinuation { continuation in
                var appliedSummary = SnippetTagSuggestionMerge.Summary(applied: 0, stale: 0)
                SnippetStore.shared.mutateGroupsAsync({ latest in
                    appliedSummary = merge.apply(to: &latest)
                    return true
                }, completion: { result in
                    continuation.resume(returning: (result, appliedSummary))
                })
            }
            let outcome = mutation.saveOutcome ?? .blockedByRemoteChange
            var reportedSummary = summary
            reportedSummary.tagged = outcome.didSave ? commitSummary.applied : 0
            reportedSummary.skipped += commitSummary.stale

            var message = loc.s(
                "alert.import.tagResult",
                reportedSummary.tagged,
                reportedSummary.noSuggestion,
                reportedSummary.skipped
            )
            // Never present a capped or cancelled run as full coverage.
            if !reportedSummary.isComplete {
                message += "\n" + loc.p(
                    "alert.import.tagResult.partial",
                    count: reportedSummary.notAttempted,
                    reportedSummary.notAttempted
                )
            }
            if !outcome.didSave {
                LibraryHealthMonitor.shared.refresh()
                message += "\n\n" + loc.s("library.save.banner")
            }
            DevTypeLog.app.info(
                "[Import] tagged=\(reportedSummary.tagged, privacy: .public) none=\(reportedSummary.noSuggestion, privacy: .public) skipped=\(reportedSummary.skipped, privacy: .public) stale=\(commitSummary.stale, privacy: .public) notAttempted=\(reportedSummary.notAttempted, privacy: .public) saved=\(outcome.didSave, privacy: .public)"
            )
            DevTypeAlert.info(
                title: loc.s("alert.import.tagResult.title"),
                message: message,
                window: window
            )
        }
        #endif
    }

    private static func resetImportState() {
        operationGate.finish()
    }

    /// Commits approved global `AppMuteStore` mutes and `AppRuleStore` context rules from a
    /// remediated import plan. Called only from `commitPlan`, strictly after `SnippetStore.commitImport` succeeds.
    static func applyApprovedGlobalMutes(
        from plan: SnippetImporter.ImportPlan,
        to muteStore: AppMuteStore = .shared,
        ruleStore: AppRuleStore = .shared
    ) {
        for bundleID in plan.approvedGlobalMuteBundleIDs {
            muteStore.mute(bundleID)
        }
        for contextRule in plan.approvedGlobalContextRules {
            ruleStore.upsertContextRule(contextRule)
        }
    }

    typealias ImportOutcome = Result<
        (result: SnippetImporter.ImportResult, summary: SnippetStore.ImportSummary),
        Error
    >

    #if DEBUG
    static var exportReportOverride: ((_ result: SnippetImporter.ImportResult, _ window: NSWindow?, _ loc: LocalizationManager) -> Void)?
    static var tagImportedLibraryOverride: ((_ window: NSWindow?, _ loc: LocalizationManager) -> Void)?
    #endif

    private static func exportMigrationReport(
        for result: SnippetImporter.ImportResult,
        window: NSWindow?,
        loc: LocalizationManager
    ) {
        #if DEBUG
        if let exportReportOverride {
            exportReportOverride(result, window, loc)
            return
        }
        #endif
        SnippetImportPreviewSheet.presentExportReportPanel(for: result, from: window, loc: loc)
    }

    #if DEBUG
    static var addSecretsOverride: (() -> Void)?
    #endif

    private static func addSkippedSecrets() {
        #if DEBUG
        if let addSecretsOverride {
            addSecretsOverride()
            return
        }
        #endif
        (NSApp.delegate as? AppDelegate)?.openSecretManager(beginAdding: true)
    }

    private static func skippedSecrets(in notes: [SnippetImporter.ImportNote]) -> Bool {
        notes.contains { note in
            if case .secretSnippetSkipped(let count) = note { return count > 0 }
            return false
        }
    }

    private static func runTagImportedLibrary(window: NSWindow?, loc: LocalizationManager) {
        #if DEBUG
        if let tagImportedLibraryOverride {
            tagImportedLibraryOverride(window, loc)
            return
        }
        #endif
        tagImportedLibrary(window: window, loc: loc)
    }

    static func report(
        _ outcome: ImportOutcome,
        window: NSWindow?,
        loc: LocalizationManager,
        completion: (() -> Void)?,
        tagSuggesterActive: Bool? = nil,
        eligibleForTagging: Int? = nil
    ) {
        switch outcome {
        case .success(let (result, summary)):
            guard summary.outcome.didSave else {
                ActivityHistoryStore.publish(.importFailed)
                LibraryHealthMonitor.shared.refresh()
                DevTypeLog.app.error(
                    "[Import] commit refused outcome=\(summary.outcome.diagnosticLabel, privacy: .public)"
                )
                DevTypeAlert.warn(
                    title: loc.s("alert.import.saveFailed.title"),
                    message: saveFailureMessage(for: summary.outcome, loc: loc),
                    window: window
                )
                return
            }
            ActivityHistoryStore.publish(
                .importCompleted(
                    added: summary.snippetsAdded,
                    updated: summary.snippetsUpdated,
                    unchanged: summary.snippetsUnchanged,
                    saved: true
                )
            )
            completion?()

            var body = loc.s(
                "alert.import.body",
                result.snippetCount,
                result.groupCount,
                result.kind.rawValue
            )
            body += "\n" + loc.s(
                "alert.import.summary",
                summary.snippetsAdded,
                summary.snippetsUpdated,
                summary.snippetsUnchanged
            )
            if case .savedWithoutBackup = summary.outcome {
                LibraryHealthMonitor.shared.refresh()
                body += "\n\n" + loc.s("alert.import.backupWarning")
            }
            if !result.notes.isEmpty {
                body += "\n\n" + result.notes
                    .map { localizedNote($0, loc: loc) }
                    .joined(separator: "\n")
            }

            DevTypeLog.app.info(
                "[Import] kind=\(result.kind.rawValue, privacy: .public) added=\(summary.snippetsAdded, privacy: .public) updated=\(summary.snippetsUpdated, privacy: .public) saved=true"
            )
            // An import is the one moment a whole library arrives untagged: unless the source
            // carried `search_terms`, none of it is findable by tag or visible to the Tagged
            // filter. Offered rather than done — it spends real model time per snippet.
            let isTagSuggesterActive = tagSuggesterActive ?? SnippetTagSuggester.isActive
            let eligible = eligibleForTagging ?? SnippetStore.shared.loadGroups()
                .flatMap(\.snippets)
                .filter(SnippetLibraryTagger.isEligible)
                .count
            let offerTagging = isTagSuggesterActive && eligible > 0
            let hasDiagnostics = !result.diagnostics.isEmpty

            if skippedSecrets(in: result.notes) {
                // Secrets are never imported, so finishing the move means adding them by hand.
                // Offered next to whatever else this summary offers; the alert allows four.
                var actions: [(title: String, run: () -> Void)] = [
                    (loc.s("import.summary.addSecrets"), addSkippedSecrets)
                ]
                if offerTagging {
                    body += "\n\n" + loc.p("alert.import.tagOffer", count: eligible, eligible)
                    actions.append((
                        loc.s("alert.import.tagOffer.confirm"),
                        { runTagImportedLibrary(window: window, loc: loc) }
                    ))
                }
                if hasDiagnostics {
                    actions.append((
                        loc.s("import.preview.exportReport"),
                        { exportMigrationReport(for: result, window: window, loc: loc) }
                    ))
                }
                DevTypeAlert.present(
                    title: loc.s("alert.import.title"),
                    message: body,
                    style: .informational,
                    buttons: actions.map(\.title) + [loc.s("common.notNow")],
                    window: window
                ) { index in
                    guard actions.indices.contains(index) else { return }
                    actions[index].run()
                }
            } else if offerTagging, hasDiagnostics {
                DevTypeAlert.present(
                    title: loc.s("alert.import.title"),
                    message: body + "\n\n" + loc.p("alert.import.tagOffer", count: eligible, eligible),
                    style: .informational,
                    buttons: [
                        loc.s("alert.import.tagOffer.confirm"),
                        loc.s("import.preview.exportReport"),
                        loc.s("common.notNow")
                    ],
                    window: window
                ) { index in
                    switch index {
                    case 0:
                        runTagImportedLibrary(window: window, loc: loc)
                    case 1:
                        exportMigrationReport(for: result, window: window, loc: loc)
                    default:
                        break
                    }
                }
            } else if offerTagging {
                DevTypeAlert.confirm(
                    title: loc.s("alert.import.title"),
                    message: body + "\n\n" + loc.p("alert.import.tagOffer", count: eligible, eligible),
                    confirmTitle: loc.s("alert.import.tagOffer.confirm"),
                    cancelTitle: loc.s("common.notNow"),
                    style: .informational,
                    window: window
                ) {
                    runTagImportedLibrary(window: window, loc: loc)
                }
            } else if hasDiagnostics {
                DevTypeAlert.present(
                    title: loc.s("alert.import.title"),
                    message: body,
                    style: .informational,
                    buttons: [
                        loc.s("common.ok"),
                        loc.s("import.preview.exportReport")
                    ],
                    window: window
                ) { index in
                    if index == 1 {
                        exportMigrationReport(for: result, window: window, loc: loc)
                    }
                }
            } else {
                DevTypeAlert.info(
                    title: loc.s("alert.import.title"),
                    message: body,
                    window: window
                )
            }
        case .failure(let error):
            ActivityHistoryStore.publish(.importFailed)
            DevTypeLog.app.error(
                "[Import] failed \(DevTypeLog.errorMetadata(error), privacy: .public)"
            )
            DevTypeAlert.warn(
                title: loc.s("alert.import.failed.title"),
                message: failureMessage(for: error, loc: loc),
                window: window
            )
        }
    }

    /// Maps typed importer/framework failures to a finite localized vocabulary. Associated path
    /// and parser-detail strings are deliberately ignored: they may include account names,
    /// private directory structure, or source content.
    static func failureMessage(for error: Error, loc: LocalizationManager) -> String {
        if let importError = error as? SnippetImporter.ImportError {
            switch importError {
            case .pathNotFound: return loc.s("alert.import.failed.unavailable")
            case .unrecognizedSource: return loc.s("alert.import.failed.unsupported")
            case .noImportableSnippets(let source)
                where source == MacOSTextReplacementImporter.liveSourceIdentifier:
                // KeyboardServices TextReplacements.db, global preferences domain, and
                // .GlobalPreferences.plist all had no importable text replacements.
                return loc.s("alert.import.failed.liveMacOSEmpty")
            case .noImportableSnippets: return loc.s("alert.import.failed.empty")
            case .resourceLimitExceeded(.fileCount):
                return loc.s("alert.import.failed.limit.files")
            case .resourceLimitExceeded(.aggregateBytes):
                return loc.s("alert.import.failed.limit.bytes")
            case .resourceLimitExceeded(.snippetCount):
                return loc.s("alert.import.failed.limit.snippets")
            case .unsupportedSchemaVersion:
                return loc.s("alert.import.failed.schema")
            case .malformedSource, .unsafeArchiveEntry:
                return loc.s("alert.import.failed.malformed")
            case .attachmentCommitFailed:
                return loc.s("alert.import.saveFailed.generic")
            case .libraryCommitFailed:
                return loc.s("alert.import.saveFailed.generic")
            }
        }
        if let textExpanderError = error as? TEImporter.ImportError {
            switch textExpanderError {
            case .folderNotFound: return loc.s("alert.import.failed.unavailable")
            case .noGroupFiles: return loc.s("alert.import.failed.empty")
            }
        }
        if let espansoError = error as? EspansoImporter.ImportError {
            switch espansoError {
            case .pathNotFound: return loc.s("alert.import.failed.unavailable")
            case .noMatchFiles: return loc.s("alert.import.failed.empty")
            case .parseFailed: return loc.s("alert.import.failed.malformed")
            }
        }

        let cocoaError = error as NSError
        if cocoaError.domain == NSCocoaErrorDomain {
            switch CocoaError.Code(rawValue: cocoaError.code) {
            case .fileNoSuchFile:
                return loc.s("alert.import.failed.unavailable")
            case .fileReadNoPermission:
                return loc.s("alert.import.failed.access")
            case .fileReadCorruptFile, .fileReadInapplicableStringEncoding:
                return loc.s("alert.import.failed.malformed")
            default:
                break
            }
        }
        return loc.s("alert.import.failed.generic")
    }

    static func localizedNote(
        _ note: SnippetImporter.ImportNote,
        loc: LocalizationManager
    ) -> String {
        note.localizedDescription(using: loc)
    }

    /// A prepared plan is not an imported library until its serialized store commit reaches disk.
    /// The free-form `.failed` detail is intentionally never interpolated into UI.
    static func saveFailureMessage(
        for outcome: SnippetStore.SaveOutcome,
        loc: LocalizationManager
    ) -> String {
        switch outcome {
        case .blockedByRemoteChange:
            return loc.s("alert.import.saveFailed.remote")
        case .blockedByNewerSchema:
            return loc.s("alert.import.saveFailed.schema")
        case .libraryTooLarge(let byteCount, let limit):
            return SnippetStore.SaveOutcome.libraryTooLargeMessage(byteCount: byteCount, limit: limit, loc: loc)
        case .failed, .saved, .savedWithoutBackup:
            return loc.s("alert.import.saveFailed.generic")
        }
    }
}
