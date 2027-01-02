import Foundation
import ExpanderEngine
import XCTest
import SourceTreeTestSupport
@testable import DevTypeAppCore

final class SnippetImportFlowPlanTests: XCTestCase {
    func testConfirmationCommitsThePreparedPlanWithoutReReadingTheSourceURL() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SnippetImportFlow.swift")

        XCTAssertTrue(source.contains("panel.allowsMultipleSelection = true"))
        // Both entry points (file/folder panel and live macOS Text Replacements) parse against
        // the library snapshot so nested {{snippet:…}} references are validated the same way.
        XCTAssertTrue(source.contains("SnippetImporter.prepareImport(from: urls, existingGroups: existingGroups)"))
        XCTAssertTrue(source.contains("SnippetImporter.prepareLiveMacOSTextReplacementImport(existingGroups: existingGroups)"))
        XCTAssertTrue(source.contains("let plan = try preparePlan(existingGroups)"))
        XCTAssertTrue(source.contains("store.previewImportAllModes(plan)"))
        XCTAssertTrue(source.contains("store.commitImport(remediatedPlan, mode: mode)"))
        XCTAssertFalse(
            source.contains("store.importSnippets(from: url, mode: mode)"),
            "The confirmation callback must commit the already-previewed value plan, never re-read its URL."
        )
    }

    func testSwitchingImportModeAnnouncesTheNewModeSummaryOnce() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePreviewAnnounce-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let yaml = """
        matches:
          - trigger: ":same"
            replace: "updated"
          - trigger: ":new"
            replace: "fresh"
        """
        let source = directory.appendingPathComponent("General.yml")
        try yaml.write(to: source, atomically: true, encoding: .utf8)
        let plan = try SnippetImporter.prepareImport(from: source)
        let groupName = try XCTUnwrap(plan.groups.first?.name)
        let existing = [
            SnippetGroup(name: groupName, snippets: [
                SnippetModel(title: "Exact", triggerKeyword: ":same", replacementText: "old")
            ])
        ]
        let previewSet = SnippetStore.previewImportAllModes(plan, against: existing)

        let sheet = SnippetImportPreviewSheet(previewSet: previewSet, onConfirm: { _ in }, onCancel: nil)
        var announcements: [String] = []
        sheet.announceModeChange = { announcements.append($0) }
        _ = sheet.view
        XCTAssertTrue(announcements.isEmpty, "Building the sheet must not announce a mode change")

        sheet.selectMode(.skipConflicts)
        XCTAssertEqual(
            announcements,
            [SnippetImportPreviewSheet.modeAnnouncement(for: previewSet.skipConflicts)]
        )
        XCTAssertTrue(announcements[0].contains(SnippetImportPreviewSheet.modeTitle(for: .skipConflicts)))
        XCTAssertTrue(announcements[0].contains(SnippetImportPreviewSheet.modeSummary(for: previewSet.skipConflicts)))

        sheet.selectMode(.skipConflicts)
        XCTAssertEqual(announcements.count, 1, "Reselecting the current mode must not announce again")

        sheet.selectMode(.intoNewGroup)
        XCTAssertEqual(
            announcements.last,
            SnippetImportPreviewSheet.modeAnnouncement(for: previewSet.intoNewGroup)
        )
    }

    func testSlowImportPhasesAreVisibleAndFailuresAreNotRawFrameworkProse() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SnippetImportFlow.swift")

        XCTAssertTrue(source.contains("DevTypeProgressPresentation.present("))
        XCTAssertTrue(source.contains("alert.import.progress.parsing.title"))
        XCTAssertTrue(source.contains("alert.import.progress.committing.title"))
        XCTAssertFalse(
            source.contains("message: error.localizedDescription"),
            "Importer errors may contain a selected path, parser payload, or other private detail."
        )
        XCTAssertFalse(
            source.contains("body += \"\\n\" + result.sourcePath"),
            "The result alert should not echo an absolute user-selected path."
        )
    }

    func testARefusedImportSaveCannotUseTheSuccessPresentation() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SnippetImportFlow.swift")

        XCTAssertTrue(source.contains("guard summary.outcome.didSave else"))
        XCTAssertTrue(source.contains("alert.import.saveFailed.title"))
        XCTAssertTrue(source.contains("ActivityHistoryStore.publish(.importFailed)"))
    }

    func testImportFailureMessagesDiscardPathsAndParserPayloads() {
        let loc = LocalizationManager()
        let privateDetail = "/Users/private/Library/token-secret malformed: bearer-value"
        let failures: [Error] = [
            SnippetImporter.ImportError.pathNotFound(privateDetail),
            SnippetImporter.ImportError.unrecognizedSource(privateDetail),
            SnippetImporter.ImportError.noImportableSnippets(privateDetail),
            SnippetImporter.ImportError.resourceLimitExceeded(.fileCount),
            SnippetImporter.ImportError.resourceLimitExceeded(.aggregateBytes),
            SnippetImporter.ImportError.resourceLimitExceeded(.snippetCount),
            SnippetImporter.ImportError.unsupportedSchemaVersion(99),
            SnippetImporter.ImportError.malformedSource(privateDetail),
            SnippetImporter.ImportError.unsupportedATextSQLiteStore,
            SnippetImporter.ImportError.unsafeArchiveEntry,
            SnippetImporter.ImportError.attachmentCommitFailed,
            SnippetImporter.ImportError.libraryCommitFailed,
            TEImporter.ImportError.folderNotFound(privateDetail),
            TEImporter.ImportError.noGroupFiles(privateDetail),
            EspansoImporter.ImportError.pathNotFound(privateDetail),
            EspansoImporter.ImportError.noMatchFiles(privateDetail),
            EspansoImporter.ImportError.parseFailed(privateDetail, privateDetail),
            CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: privateDetail])
        ]

        for failure in failures {
            let message = SnippetImportFlow.failureMessage(for: failure, loc: loc)
            XCTAssertFalse(message.contains(privateDetail), "Private import detail leaked: \(message)")
            XCTAssertFalse(message.contains("/Users/private"), "Private import path leaked: \(message)")
            XCTAssertNotEqual(message, failure.localizedDescription)
            XCTAssertGreaterThan(message.count, 20, "Failure guidance should remain actionable.")
        }
    }

    func testImportSaveFailureMessagesDiscardStoreFailureProse() {
        let loc = LocalizationManager()
        let privateDetail = "/Users/private/snippets.json token-secret"
        let message = SnippetImportFlow.saveFailureMessage(
            for: .failed(privateDetail),
            loc: loc
        )

        XCTAssertFalse(message.contains(privateDetail))
        XCTAssertFalse(message.contains("/Users/private"))
        XCTAssertGreaterThan(message.count, 20)
    }

    func testStructuredImportDetailsAreLocalizedForDowngradesImagesSkipsAndScoping() {
        let savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        defer {
            if let savedLanguage {
                UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
            }
        }

        let notes: [SnippetImporter.ImportNote] = [
            .richTextDowngraded(2),
            .scriptImportedLiterally(3),
            .imageMatchImported(4),
            .imageMatchSkipped(5),
            .appScopePreserved(6),
            .unsupportedMatchSkipped(7),
            .secretSnippetSkipped(8),
            .externalImageCleared(9),
            .dynamicPlaceholderNotAdapted(10),
            .executableSnippetsRequireApproval(11)
        ]
        var renderedByLanguage: [AppLanguage: [String]] = [:]

        for language in AppLanguage.concreteCases {
            let loc = LocalizationManager()
            loc.language = language
            let rendered = notes.map { SnippetImportFlow.localizedNote($0, loc: loc) }
            renderedByLanguage[language] = rendered

            XCTAssertEqual(rendered.count, notes.count)
            XCTAssertTrue(rendered[0].contains("2"))
            XCTAssertTrue(rendered[1].contains("3"))
            XCTAssertTrue(rendered[2].contains("4"))
            XCTAssertTrue(rendered[3].contains("5"))
            XCTAssertTrue(rendered[4].contains("6"))
            XCTAssertTrue(rendered[5].contains("7"))
            XCTAssertTrue(rendered[6].contains("8"))
            XCTAssertTrue(rendered[7].contains("9"))
            XCTAssertTrue(rendered[8].contains("10"))
            XCTAssertTrue(rendered[9].contains("11"))
            XCTAssertFalse(rendered.joined().contains("alert.import.note"))
        }

        XCTAssertNotEqual(renderedByLanguage[.en], renderedByLanguage[.ko])
        XCTAssertNotEqual(renderedByLanguage[.en], renderedByLanguage[.ja])
        XCTAssertNotEqual(renderedByLanguage[.ko], renderedByLanguage[.ja])
    }

    func testPreviewSheetRendersCountsAndRowsFromTheSamePreparedPlanProjection() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SnippetImportPreviewSheet.swift")

        XCTAssertTrue(source.contains("previewSet: SnippetStore.ImportPreviewSet"))
        XCTAssertTrue(source.contains("preview.plan.snippetCount"))
        XCTAssertTrue(source.contains("preview.plan.kind.rawValue"))
        XCTAssertTrue(source.contains("preview.plan.notes"))
        XCTAssertTrue(source.contains("import.preview.detected"))
        XCTAssertTrue(source.contains("preview.items"))
        XCTAssertTrue(source.contains("preview.diagnostics"))
        XCTAssertTrue(source.contains("NSSegmentedControl"))
        XCTAssertTrue(source.contains("NSSavePanel"))
        XCTAssertTrue(source.contains("SnippetImporter.formatMigrationReport"))
        XCTAssertTrue(source.contains("ImportModeCardView"))
        XCTAssertFalse(
            source.contains("private func buildPreviewItems()"),
            "The UI must not maintain a second trigger-collision implementation."
        )
    }

    func testPreviewSheetModeSummariesAndConfirmLabelsAreLocalizedAcrossAllLanguages() throws {
        let savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        defer {
            if let savedLanguage {
                UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
            }
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePreviewSheet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let yaml = """
        matches:
          - trigger: ":same"
            replace: "updated"
          - trigger: ":case"
            replace: "folded"
          - trigger: ":new"
            replace: "fresh"
        """
        let source = directory.appendingPathComponent("General.yml")
        try yaml.write(to: source, atomically: true, encoding: .utf8)
        let plan = try SnippetImporter.prepareImport(from: source)
        let groupName = try XCTUnwrap(plan.groups.first?.name)
        let existing = [
            SnippetGroup(name: groupName, snippets: [
                SnippetModel(title: "Exact", triggerKeyword: ":same", replacementText: "old"),
                SnippetModel(title: "Folded", triggerKeyword: ":CASE", replacementText: "old")
            ])
        ]
        let previewSet = SnippetStore.previewImportAllModes(plan, against: existing)

        for language in AppLanguage.concreteCases {
            let loc = LocalizationManager()
            loc.language = language

            let mergeSummary = SnippetImportPreviewSheet.modeSummary(for: previewSet.merge, loc: loc)
            let skipSummary = SnippetImportPreviewSheet.modeSummary(for: previewSet.skipConflicts, loc: loc)
            let copiesSummary = SnippetImportPreviewSheet.modeSummary(for: previewSet.intoNewGroup, loc: loc)

            XCTAssertFalse(mergeSummary.contains("import.preview."))
            XCTAssertFalse(skipSummary.contains("import.preview."))
            XCTAssertFalse(copiesSummary.contains("import.preview."))
            XCTAssertTrue(mergeSummary.contains("1"))
            XCTAssertTrue(skipSummary.contains("2"))
            XCTAssertTrue(copiesSummary.contains("3"))

            let mergeConfirm = SnippetImportPreviewSheet.confirmButtonTitle(for: previewSet.merge, loc: loc)
            let skipConfirm = SnippetImportPreviewSheet.confirmButtonTitle(for: previewSet.skipConflicts, loc: loc)
            let copiesConfirm = SnippetImportPreviewSheet.confirmButtonTitle(for: previewSet.intoNewGroup, loc: loc)

            XCTAssertFalse(mergeConfirm.contains("import.preview."))
            XCTAssertFalse(skipConfirm.contains("import.preview."))
            XCTAssertFalse(copiesConfirm.contains("import.preview."))
            XCTAssertTrue(mergeConfirm.contains("3"))
            XCTAssertTrue(skipConfirm.contains("1"))
            XCTAssertTrue(copiesConfirm.contains("3"))
        }

        let enLoc = LocalizationManager()
        enLoc.language = .en
        XCTAssertEqual(
            SnippetImportPreviewSheet.modeSummary(for: previewSet.merge, loc: enLoc),
            "1 new · 1 updated · 1 conflict"
        )
        XCTAssertEqual(
            SnippetImportPreviewSheet.modeSummary(for: previewSet.skipConflicts, loc: enLoc),
            "1 new · 2 skipped"
        )
        XCTAssertEqual(
            SnippetImportPreviewSheet.modeSummary(for: previewSet.intoNewGroup, loc: enLoc),
            "3 new · 1 new group"
        )
        XCTAssertEqual(
            SnippetImportPreviewSheet.confirmButtonTitle(for: previewSet.merge, loc: enLoc),
            "Import 3 Snippets"
        )
        XCTAssertEqual(
            SnippetImportPreviewSheet.confirmButtonTitle(for: previewSet.skipConflicts, loc: enLoc),
            "Import 1 New Snippet"
        )
        XCTAssertEqual(
            SnippetImportPreviewSheet.confirmButtonTitle(for: previewSet.intoNewGroup, loc: enLoc),
            "Import 3 Copies"
        )
    }

    func testDiagnosticReasonsAreLocalizedAcrossAllConcreteLanguages() {
        let savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        defer {
            if let savedLanguage {
                UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
            }
        }

        let reasons: [SnippetImporter.ImportDiagnosticReason] = [
            .shellVariable,
            .scriptVariable,
            .unsupportedVariable,
            .circularVariableReference,
            .regexTrigger,
            .htmlMatch,
            .missingTrigger,
            .imageMissingOrUnsupported,
            .oversizedItem,
            .unsafeImportPath,
            .malformedImportFile,
            .unsupportedMatch,
            .richTextDowngraded,
            .scriptImportedLiterally,
            .markdownImportedLiterally,
            .uppercaseStyleNotAdapted,
            .inlineKeyMacro,
            .unsupportedKeyMacro,
            .formTranslated,
            .variableTranslated,
            .matchReferenceTranslated,
            .caseAdaptationPreserved,
            .regexTriggerTranslated,
            .executableRequiresApproval,
            .placeholderTranslated,
            .placeholderApproximate,
            .unsupportedPlaceholder,
            .brokenSnippetReference,
            .secretSnippetSkipped,
            .externalImageCleared,
            .dynamicPlaceholderNotAdapted,
            .triggerAliasesDropped
        ]
        var renderedByLanguage: [AppLanguage: [String]] = [:]

        for language in AppLanguage.concreteCases {
            let loc = LocalizationManager()
            loc.language = language
            let rendered = reasons.map { $0.localizedDescription(using: loc) }
            renderedByLanguage[language] = rendered
            XCTAssertEqual(rendered.count, reasons.count)
            XCTAssertFalse(rendered.joined().contains("import.diagnostic.reason."))
        }

        XCTAssertNotEqual(renderedByLanguage[.en], renderedByLanguage[.ko])
        XCTAssertNotEqual(renderedByLanguage[.en], renderedByLanguage[.ja])
        XCTAssertNotEqual(renderedByLanguage[.ko], renderedByLanguage[.ja])
    }

    func testTagSuggestionsMergeOntoLatestLibraryWithoutRevertingConcurrentEdits() {
        let targetID = UUID()
        let groupID = UUID()
        let target = SnippetModel(
            id: targetID,
            title: "Deployment guide",
            triggerKeyword: ":deploy",
            replacementText: String(repeating: "deployment body ", count: 8)
        )
        let baseline = [SnippetGroup(id: groupID, name: "Work", snippets: [target])]
        var tagged = baseline
        tagged[0].snippets[0].tags = ["deployment", "guide"]
        let merge = SnippetTagSuggestionMerge(baseline: baseline, tagged: tagged)

        var latest = baseline
        latest[0].snippets[0].enabled = false
        latest[0].snippets.append(SnippetModel(
            title: "Concurrent",
            triggerKeyword: ":concurrent",
            replacementText: "must survive"
        ))
        let summary = merge.apply(to: &latest)

        XCTAssertEqual(summary, .init(applied: 1, stale: 0))
        XCTAssertFalse(latest[0].snippets[0].enabled)
        XCTAssertEqual(latest[0].snippets[0].tags, ["deployment", "guide"])
        XCTAssertNotNil(latest[0].snippets.first(where: { $0.triggerKeyword == ":concurrent" }))
    }

    func testTagSuggestionsRefuseChangedMovedDeletedAndDuplicateTargets() {
        let targetID = UUID()
        let originalGroupID = UUID()
        let target = SnippetModel(
            id: targetID,
            title: "Deployment guide",
            triggerKeyword: ":deploy",
            replacementText: String(repeating: "deployment body ", count: 8)
        )
        let baseline = [SnippetGroup(id: originalGroupID, name: "Work", snippets: [target])]
        var tagged = baseline
        tagged[0].snippets[0].tags = ["deployment"]
        let merge = SnippetTagSuggestionMerge(baseline: baseline, tagged: tagged)

        var changedBody = baseline
        changedBody[0].snippets[0].replacementText = "new body"
        XCTAssertEqual(merge.apply(to: &changedBody), .init(applied: 0, stale: 1))
        XCTAssertTrue(changedBody[0].snippets[0].tags.isEmpty)

        var moved = [SnippetGroup(id: UUID(), name: "Other", snippets: [target])]
        XCTAssertEqual(merge.apply(to: &moved), .init(applied: 0, stale: 1))

        var deleted = [SnippetGroup(id: originalGroupID, name: "Work")]
        XCTAssertEqual(merge.apply(to: &deleted), .init(applied: 0, stale: 1))

        var duplicated = baseline
        duplicated[0].snippets.append(target)
        XCTAssertEqual(merge.apply(to: &duplicated), .init(applied: 0, stale: 1))
        XCTAssertTrue(duplicated[0].snippets.allSatisfy(\.tags.isEmpty))
    }

    @MainActor
    func testPreviewSheetRemediationsProduceFreshImmutablePlanSnapshotOnConfirm() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePreviewRemediate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let payload = """
        [
          {
            "name": "Script Snippet",
            "text": "Run {applescript}",
            "keyword": ":sel"
          },
          {
            "name": "Second Snippet",
            "text": "Plain text",
            "keyword": ":plain"
          }
        ]
        """
        let source = directory.appendingPathComponent("Raycast.json")
        try payload.write(to: source, atomically: true, encoding: .utf8)

        let plan = try SnippetImporter.prepareImport(from: source)
        let previewSet = SnippetStore.previewImportAllModes(plan, against: [])

        var committedMode: SnippetStore.ImportMode?
        var committedPlan: SnippetImporter.ImportPlan?

        let sheet = SnippetImportPreviewSheet(
            previewSet: previewSet,
            recomputePreviewSet: { updatedPlan in
                SnippetStore.previewImportAllModes(updatedPlan, against: [])
            },
            onConfirmPlan: { mode, finalPlan in
                committedMode = mode
                committedPlan = finalPlan
            },
            onCancel: nil
        )
        _ = sheet.view

        let snippets = plan.groups.flatMap(\.snippets)
        let selSnippet = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":sel" })
        let plainSnippet = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":plain" })

        sheet.applyRemediation(.convertToFillText(fieldName: "script"), for: selSnippet.id, token: "{applescript}")
        sheet.toggleExcludeSnippet(plainSnippet.id)

        XCTAssertEqual(sheet.currentPlan.snippetCount, 1)
        let updatedSel = try XCTUnwrap(sheet.currentPlan.groups.flatMap(\.snippets).first)
        XCTAssertEqual(updatedSel.replacementText, "Run \(FillInBuilder.fillText(name: "script", defaultValue: ""))")

        sheet.restoreExcludedSnippets()
        XCTAssertEqual(sheet.currentPlan.snippetCount, 2)

        // Re-exclude before verifying derived snapshot stays independent of the original plan.
        sheet.toggleExcludeSnippet(plainSnippet.id)
        XCTAssertEqual(plan.snippetCount, 2, "Original ImportPlan must remain immutable")
        XCTAssertEqual(sheet.currentPlan.snippetCount, 1)
        XCTAssertNil(committedMode)
        XCTAssertNil(committedPlan)
    }

    func testPostCommitReportOffersExportReportWhenDiagnosticsExist() throws {
        let savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        defer {
            if let savedLanguage {
                UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
            }
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePostCommitReport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let loc = LocalizationManager()
        loc.language = .en

        let sourceWithDiagnostics = dir.appendingPathComponent("raycast-private-export.json")
        try #"[{"name":"Due","text":"Due {date +1d}","keyword":":due"},{"name":"Skip","text":"SecretValue123","keyword":""}]"#
            .write(to: sourceWithDiagnostics, atomically: true, encoding: .utf8)
        let planWithDiagnostics = try SnippetImporter.prepareImport(from: sourceWithDiagnostics)
        let store = SnippetStore(fileURL: dir.appendingPathComponent("store.json"))
        let (resultWithDiagnostics, summaryWithDiagnostics) = store.commitImport(planWithDiagnostics, mode: .merge)
        XCTAssertFalse(resultWithDiagnostics.diagnostics.isEmpty)

        defer {
            DevTypeAlert.presenterOverride = nil
            SnippetImportFlow.exportReportOverride = nil
            SnippetImportFlow.tagImportedLibraryOverride = nil
        }

        // Case 1: Diagnostics present, tag suggester inactive -> [OK, Export Report…]
        var presentedButtons: [String] = []
        var presentedMessage = ""
        var exportedResults: [SnippetImporter.ImportResult] = []
        var tagCalls = 0
        SnippetImportFlow.exportReportOverride = { result, _, _ in
            exportedResults.append(result)
        }
        SnippetImportFlow.tagImportedLibraryOverride = { _, _ in
            tagCalls += 1
        }
        DevTypeAlert.presenterOverride = { _, message, _, buttons, _, handler in
            presentedMessage = message
            presentedButtons = buttons
            handler?(1)
        }

        SnippetImportFlow.report(
            .success((result: resultWithDiagnostics, summary: summaryWithDiagnostics)),
            window: nil,
            loc: loc,
            completion: nil,
            tagSuggesterActive: false,
            eligibleForTagging: 0
        )

        XCTAssertEqual(presentedButtons, [loc.s("common.ok"), loc.s("import.preview.exportReport")])
        XCTAssertFalse(presentedMessage.contains(dir.path))
        XCTAssertFalse(presentedMessage.contains("SecretValue123"))
        XCTAssertEqual(exportedResults, [resultWithDiagnostics])
        XCTAssertEqual(tagCalls, 0)

        let exportedText = SnippetImporter.formatMigrationReport(for: try XCTUnwrap(exportedResults.first), loc: loc)
        XCTAssertTrue(exportedText.contains(":due"))
        XCTAssertFalse(exportedText.contains(dir.path))
        XCTAssertFalse(exportedText.contains("SecretValue123"))

        // Case 2: Diagnostics present, tag suggester active -> [Tag Confirm, Export Report…, Not Now]
        exportedResults.removeAll()
        tagCalls = 0
        var tapIndex = 0
        DevTypeAlert.presenterOverride = { _, _, _, buttons, _, handler in
            presentedButtons = buttons
            handler?(tapIndex)
        }

        tapIndex = 0
        SnippetImportFlow.report(
            .success((result: resultWithDiagnostics, summary: summaryWithDiagnostics)),
            window: nil,
            loc: loc,
            completion: nil,
            tagSuggesterActive: true,
            eligibleForTagging: 2
        )
        XCTAssertEqual(
            presentedButtons,
            [
                loc.s("alert.import.tagOffer.confirm"),
                loc.s("import.preview.exportReport"),
                loc.s("common.notNow")
            ]
        )
        XCTAssertEqual(tagCalls, 1)
        XCTAssertTrue(exportedResults.isEmpty)

        tapIndex = 1
        SnippetImportFlow.report(
            .success((result: resultWithDiagnostics, summary: summaryWithDiagnostics)),
            window: nil,
            loc: loc,
            completion: nil,
            tagSuggesterActive: true,
            eligibleForTagging: 2
        )
        XCTAssertEqual(tagCalls, 1)
        XCTAssertEqual(exportedResults, [resultWithDiagnostics])

        tapIndex = 2
        SnippetImportFlow.report(
            .success((result: resultWithDiagnostics, summary: summaryWithDiagnostics)),
            window: nil,
            loc: loc,
            completion: nil,
            tagSuggesterActive: true,
            eligibleForTagging: 2
        )
        XCTAssertEqual(tagCalls, 1)
        XCTAssertEqual(exportedResults.count, 1)

        // Case 3: No diagnostics -> no Export Report button
        let cleanSource = dir.appendingPathComponent("clean.json")
        try #"[{"name":"Clean","text":"Plain text","keyword":":clean"}]"#
            .write(to: cleanSource, atomically: true, encoding: .utf8)
        let cleanPlan = try SnippetImporter.prepareImport(from: cleanSource)
        let (cleanResult, cleanSummary) = store.commitImport(cleanPlan, mode: .merge)
        XCTAssertTrue(cleanResult.diagnostics.isEmpty)

        DevTypeAlert.presenterOverride = { _, _, _, buttons, _, handler in
            presentedButtons = buttons
            handler?(0)
        }
        SnippetImportFlow.report(
            .success((result: cleanResult, summary: cleanSummary)),
            window: nil,
            loc: loc,
            completion: nil,
            tagSuggesterActive: false,
            eligibleForTagging: 0
        )
        XCTAssertEqual(presentedButtons, [loc.s("common.ok")])
    }
}

final class SnippetOperationGateTests: XCTestCase {
    func testGateAdmitsExactlyOneConcurrentOperationAndReopensAfterFinish() {
        let gate = SnippetOperationGate()
        let resultLock = NSLock()
        var admitted = 0

        DispatchQueue.concurrentPerform(iterations: 32) { _ in
            if gate.begin() {
                resultLock.lock()
                admitted += 1
                resultLock.unlock()
            }
        }

        XCTAssertEqual(admitted, 1)
        XCTAssertTrue(gate.isActive)
        gate.finish()
        XCTAssertFalse(gate.isActive)
        XCTAssertTrue(gate.begin())
        gate.finish()
    }
}

@MainActor
final class SnippetOperationProgressPresentationTests: XCTestCase {
    func testProgressPresentationIsVisibleUntilExplicitlyDismissed() {
        _ = NSApplication.shared
        let presentation = DevTypeProgressPresentation.present(
            title: "Preparing Import",
            message: "Reading and checking the selected snippet library.",
            window: nil
        )

        XCTAssertTrue(presentation.isVisible)
        presentation.dismiss()
        XCTAssertFalse(presentation.isVisible)
    }

    func testProgressPresentationUsesAndReleasesTheProvidedSheetHost() {
        _ = NSApplication.shared
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let presentation = DevTypeProgressPresentation.present(
            title: "Exporting Snippets",
            message: "Preparing and saving DevType JSON.",
            window: host
        )

        XCTAssertNotNil(host.attachedSheet)
        XCTAssertTrue(presentation.isVisible)
        presentation.dismiss()
        XCTAssertNil(host.attachedSheet)
        XCTAssertFalse(presentation.isVisible)
    }

    func testEmptyLiveMacOSImportPointsToExportingAPlist() {
        let loc = LocalizationManager()
        loc.language = .en
        let live = SnippetImportFlow.failureMessage(
            for: SnippetImporter.ImportError.noImportableSnippets(MacOSTextReplacementImporter.liveSourceIdentifier),
            loc: loc
        )
        XCTAssertEqual(live, loc.s("alert.import.failed.liveMacOSEmpty"))
        XCTAssertTrue(live.contains(".plist"))
        let generic = SnippetImportFlow.failureMessage(
            for: SnippetImporter.ImportError.noImportableSnippets("/tmp/whatever.json"),
            loc: loc
        )
        XCTAssertEqual(generic, loc.s("alert.import.failed.empty"))
    }

    func testUnsupportedATextSQLiteStorePointsToExportingAnATextFile() {
        let loc = LocalizationManager()
        loc.language = .en
        let message = SnippetImportFlow.failureMessage(
            for: SnippetImporter.ImportError.unsupportedATextSQLiteStore,
            loc: loc
        )
        XCTAssertEqual(message, loc.s("alert.import.failed.aTextSQLiteUnsupported"))
        XCTAssertTrue(message.contains(".atext"))
    }

    @MainActor
    func testExportReportWritesTheRemediatedPlanNotTheParsedOne() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypePreviewExport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let payload = """
        [
          { "name": "Script Snippet", "text": "Run {applescript}", "keyword": ":sel" },
          { "name": "Second Snippet", "text": "Plain text", "keyword": ":plain" }
        ]
        """
        let source = directory.appendingPathComponent("Raycast.json")
        try payload.write(to: source, atomically: true, encoding: .utf8)
        let plan = try SnippetImporter.prepareImport(from: source)
        let previewSet = SnippetStore.previewImportAllModes(plan, against: [])
        let sheet = SnippetImportPreviewSheet(
            previewSet: previewSet,
            recomputePreviewSet: { SnippetStore.previewImportAllModes($0, against: []) },
            onConfirmPlan: { _, _ in },
            onCancel: nil
        )
        _ = sheet.view

        let snippets = plan.groups.flatMap(\.snippets)
        let sel = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":sel" })
        let plain = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":plain" })
        sheet.applyRemediation(.stripToken, for: sel.id, token: "{applescript}")
        sheet.toggleExcludeSnippet(plain.id)

        let exported = sheet.exportReportResult
        XCTAssertEqual(exported, sheet.currentPlan.result)
        XCTAssertEqual(exported.snippetCount, 1, "An excluded snippet must not appear in the exported report")
        XCTAssertFalse(exported.diagnostics.contains { $0.sourceToken == "{applescript}" },
                       "A remediated token is no longer a finding in the exported report")
        XCTAssertNotEqual(exported, plan.result)
    }

    @MainActor
    func testPreviewSheetSidecarControlsDefaultsTogglesAndKeyViewLoop() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeSidecarPreview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let group = SnippetGroup(name: "Backup", snippets: [
            SnippetModel(title: "Hello", triggerKeyword: ":hello", replacementText: "World")
        ])
        let pkgA = directory.appendingPathComponent("One.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(
            from: [group],
            to: pkgA,
            mutedApps: ["com.example.One", "com.example.Two"],
            preferences: SyncedPreferencesSnapshot(expansionUndoEnabled: false)
        )

        // Single-package import: strip visible, both checkboxes checked by default in .merge mode.
        let singlePlan = try SnippetImporter.prepareImport(from: pkgA)
        let singlePreviewSet = SnippetStore.previewImportAllModes(singlePlan, against: [])
        let singleSheet = SnippetImportPreviewSheet(
            previewSet: singlePreviewSet,
            recomputePreviewSet: { SnippetStore.previewImportAllModes($0, against: []) },
            onConfirmPlan: { _, _ in },
            onCancel: nil
        )
        _ = singleSheet.view

        XCTAssertNotNil(singleSheet.sidecarStrip)
        XCTAssertEqual(singleSheet.restoreMutedAppsCheckbox?.state, .on)
        XCTAssertEqual(singleSheet.restorePreferencesCheckbox?.state, .on)
        XCTAssertTrue(singleSheet.currentPlan.restoreMutedApps)
        XCTAssertTrue(singleSheet.currentPlan.restorePreferences)

        let visibleLoop = singleSheet.rebuildKeyViewLoop()
        if let mutedBox = singleSheet.restoreMutedAppsCheckbox,
           let prefsBox = singleSheet.restorePreferencesCheckbox {
            XCTAssertTrue(visibleLoop.contains(mutedBox))
            XCTAssertTrue(visibleLoop.contains(prefsBox))
        } else {
            XCTFail("Expected both sidecar checkboxes to be created")
        }

        // Switching to .skipConflicts or .intoNewGroup unchecks uncustomized sidecar checkboxes.
        singleSheet.selectMode(.skipConflicts)
        XCTAssertFalse(singleSheet.restoreMutedApps)
        XCTAssertFalse(singleSheet.restorePreferences)
        XCTAssertEqual(singleSheet.restoreMutedAppsCheckbox?.state, .off)
        XCTAssertEqual(singleSheet.restorePreferencesCheckbox?.state, .off)

        singleSheet.selectMode(.intoNewGroup)
        XCTAssertFalse(singleSheet.restoreMutedApps)
        XCTAssertFalse(singleSheet.restorePreferences)

        // Switching back to .merge re-checks them until the user explicitly toggles one.
        singleSheet.selectMode(.merge)
        XCTAssertTrue(singleSheet.restoreMutedApps)
        XCTAssertTrue(singleSheet.restorePreferences)

        // Explicit user opt-out sticks across mode changes and propagates to currentPlan.
        singleSheet.setRestoreMutedApps(false)
        singleSheet.setRestorePreferences(false)
        XCTAssertFalse(singleSheet.currentPlan.restoreMutedApps)
        XCTAssertFalse(singleSheet.currentPlan.restorePreferences)
        singleSheet.selectMode(.skipConflicts)
        singleSheet.selectMode(.merge)
        XCTAssertFalse(singleSheet.restoreMutedApps)
        XCTAssertFalse(singleSheet.restorePreferences)

        // Multi-package batch import: defaults to unchecked even in .merge mode.
        let pkgB = directory.appendingPathComponent("Two.devtype.zip")
        try SnippetExporter.devTypePackageZipData(
            from: [SnippetGroup(name: "Extra", snippets: [
                SnippetModel(title: "Two", triggerKeyword: ":two", replacementText: "2")
            ])],
            mutedApps: ["com.example.Three"],
            preferences: SyncedPreferencesSnapshot(voiceSoundFeedback: true)
        ).write(to: pkgB, options: .atomic)
        let batchPlan = try SnippetImporter.prepareImport(from: [pkgA, pkgB])
        let batchSheet = SnippetImportPreviewSheet(
            previewSet: SnippetStore.previewImportAllModes(batchPlan, against: []),
            onConfirmPlan: { _, _ in },
            onCancel: nil
        )
        _ = batchSheet.view
        XCTAssertNotNil(batchSheet.sidecarStrip)
        XCTAssertFalse(batchSheet.restoreMutedApps)
        XCTAssertFalse(batchSheet.restorePreferences)
        XCTAssertEqual(batchSheet.restoreMutedAppsCheckbox?.state, .off)
        XCTAssertEqual(batchSheet.restorePreferencesCheckbox?.state, .off)

        // Non-package source without sidecars: strip hidden and key view loop stays valid.
        let jsonURL = directory.appendingPathComponent("plain.json")
        try #"[{"name":"Plain","text":"Body","keyword":":plain"}]"#.write(to: jsonURL, atomically: true, encoding: .utf8)
        let plainPlan = try SnippetImporter.prepareImport(from: jsonURL)
        let plainSheet = SnippetImportPreviewSheet(
            previewSet: SnippetStore.previewImportAllModes(plainPlan, against: []),
            onConfirmPlan: { _, _ in },
            onCancel: nil
        )
        _ = plainSheet.view
        XCTAssertNil(plainSheet.sidecarStrip)
        XCTAssertNil(plainSheet.restoreMutedAppsCheckbox)
        XCTAssertNil(plainSheet.restorePreferencesCheckbox)
        XCTAssertFalse(plainSheet.rebuildKeyViewLoop().isEmpty)
    }

    func testCommitPlanRestoresSelectedSidecarsSkipsUncheckedAndNeverWritesOnSaveFailure() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeSidecarCommit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let suite = "devtype.sidecar.commit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Seed device-local keys that must never be touched during package import.
        defaults.set("/local/library/snippets.json", forKey: SnippetStore.DeviceStateKey.storeLocationPath)
        defaults.set(true, forKey: ScriptMacroPreferences.requireBiometryKey)
        defaults.set(true, forKey: ScriptMacroPreferences.enabledKey)

        let pkgURL = directory.appendingPathComponent("Backup.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(
            from: [SnippetGroup(name: "Imported", snippets: [
                SnippetModel(title: "Greet", triggerKeyword: ":hi", replacementText: "Hello")
            ])],
            to: pkgURL,
            mutedApps: ["com.example.ImportedApp"],
            preferences: SyncedPreferencesSnapshot(
                expansionUndoEnabled: false,
                voiceSoundFeedback: true
            ),
            encryptedSyncVault: Data("vault".utf8)
        )
        let basePlan = try SnippetImporter.prepareImport(from: pkgURL)

        let localDir = directory.appendingPathComponent("local-support", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        let muteStore = AppMuteStore(fileURL: localDir.appendingPathComponent("muted-apps.json"))
        muteStore.mute("com.example.LocalApp")
        let prefsStore = SyncedPreferencesStore(defaults: defaults, localDirectory: localDir)
        let store = SnippetStore(
            location: .init(fileURL: localDir.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: localDir,
            watcherFactory: { _ in nil }
        )

        // Case 1: Both unchecked -> local stores remain unchanged and skipped note is emitted.
        let uncheckedPlan = basePlan.withSidecarRestoration(mutedApps: false, preferences: false)
        let skippedCommit = SnippetImportFlow.commitPlan(
            uncheckedPlan,
            mode: .merge,
            store: store,
            muteStore: muteStore,
            preferencesStore: prefsStore
        )
        XCTAssertTrue(skippedCommit.summary.outcome.didSave)
        XCTAssertEqual(muteStore.allMuted(), ["com.example.LocalApp"])
        XCTAssertNil(defaults.object(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey))
        XCTAssertNil(defaults.object(forKey: VoicePreferences.soundFeedbackKey))
        XCTAssertTrue(skippedCommit.result.notes.contains(.sidecarsSkipped))
        XCTAssertTrue(skippedCommit.result.notes.contains(.encryptedSyncVaultNotRestored))

        // Case 2: Both checked -> muted apps merged (not replaced), allowlisted prefs applied,
        // device-local keys untouched, and restore notes emitted.
        let checkedPlan = basePlan.withSidecarRestoration(mutedApps: true, preferences: true)
        let restoredCommit = SnippetImportFlow.commitPlan(
            checkedPlan,
            mode: .merge,
            store: store,
            muteStore: muteStore,
            preferencesStore: prefsStore
        )
        XCTAssertTrue(restoredCommit.summary.outcome.didSave)
        XCTAssertEqual(muteStore.allMuted(), ["com.example.ImportedApp", "com.example.LocalApp"])
        XCTAssertEqual(defaults.object(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: VoicePreferences.soundFeedbackKey) as? Bool, true)
        XCTAssertEqual(defaults.string(forKey: SnippetStore.DeviceStateKey.storeLocationPath), "/local/library/snippets.json")
        XCTAssertTrue(defaults.bool(forKey: ScriptMacroPreferences.requireBiometryKey))
        XCTAssertTrue(defaults.bool(forKey: ScriptMacroPreferences.enabledKey))
        XCTAssertTrue(restoredCommit.result.notes.contains(.mutedAppsRestored(1)))
        XCTAssertTrue(restoredCommit.result.notes.contains(.preferencesRestored))
        XCTAssertFalse(restoredCommit.result.notes.contains(.sidecarsSkipped))
        XCTAssertTrue(restoredCommit.result.notes.contains(.encryptedSyncVaultNotRestored))

        // Case 3: Refused save -> zero changes written to AppMuteStore or SyncedPreferencesStore.
        let failDir = directory.appendingPathComponent("fail-support", isDirectory: true)
        try FileManager.default.createDirectory(at: failDir, withIntermediateDirectories: true)
        let corruptSnippets = failDir.appendingPathComponent("snippets.json")
        try Data("{not-json".utf8).write(to: corruptSnippets)
        let failSuite = "devtype.sidecar.fail.\(UUID().uuidString)"
        let failDefaults = try XCTUnwrap(UserDefaults(suiteName: failSuite))
        defer { failDefaults.removePersistentDomain(forName: failSuite) }
        let failMuteStore = AppMuteStore(fileURL: failDir.appendingPathComponent("muted-apps.json"))
        let failPrefsStore = SyncedPreferencesStore(defaults: failDefaults, localDirectory: failDir)
        let failStore = SnippetStore(
            location: .init(fileURL: corruptSnippets, expectsExistingLibrary: true),
            deviceDefaults: failDefaults,
            localSupportDirectory: failDir,
            watcherFactory: { _ in nil }
        )

        let failedCommit = SnippetImportFlow.commitPlan(
            checkedPlan,
            mode: .merge,
            store: failStore,
            muteStore: failMuteStore,
            preferencesStore: failPrefsStore
        )
        XCTAssertFalse(failedCommit.summary.outcome.didSave)
        XCTAssertTrue(failMuteStore.allMuted().isEmpty)
        XCTAssertNil(failDefaults.object(forKey: TextInjectionPipeline.expansionUndoEnabledDefaultsKey))
        XCTAssertNil(failDefaults.object(forKey: VoicePreferences.soundFeedbackKey))
    }

    func testLocalizedImportPromptsAndSidecarNotesAcrossAllLanguages() {
        let savedLanguage = UserDefaults.standard.string(forKey: LocalizationManager.deviceKey)
        defer {
            if let savedLanguage {
                UserDefaults.standard.set(savedLanguage, forKey: LocalizationManager.deviceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LocalizationManager.deviceKey)
            }
        }

        let sidecarNotes: [SnippetImporter.ImportNote] = [
            .mutedAppsRestored(3),
            .preferencesRestored,
            .sidecarsSkipped,
            .encryptedSyncVaultNotRestored,
            .injectionPoliciesRestored,
            .injectionPoliciesUnreadable
        ]

        for language in AppLanguage.concreteCases {
            let loc = LocalizationManager()
            loc.language = language

            let promptMessage = loc.s("alert.import.message")
            let unsupportedMessage = loc.s("alert.import.failed.unsupported")
            XCTAssertTrue(promptMessage.contains(".devtype"), "\(language.rawValue) prompt missing .devtype")
            XCTAssertTrue(promptMessage.contains(".devtype.zip"), "\(language.rawValue) prompt missing .devtype.zip")
            XCTAssertTrue(promptMessage.contains(".textexpander"), "\(language.rawValue) prompt missing .textexpander")
            XCTAssertTrue(unsupportedMessage.contains(".devtype"), "\(language.rawValue) unsupported missing .devtype")
            XCTAssertTrue(unsupportedMessage.contains(".devtype.zip"), "\(language.rawValue) unsupported missing .devtype.zip")
            XCTAssertTrue(unsupportedMessage.contains(".textexpander"), "\(language.rawValue) unsupported missing .textexpander")

            let rendered = sidecarNotes.map { SnippetImportFlow.localizedNote($0, loc: loc) }
            XCTAssertTrue(rendered[0].contains("3"))
            XCTAssertTrue(rendered[3].contains("secrets.syncvault"))
            XCTAssertTrue(rendered[5].contains("injection-policies.json"))
            XCTAssertFalse(rendered.joined().contains("alert.import.note"))
        }
    }

    /// #319 parses a package's `injection-policies.json`; #333 made package sidecars opt-in.
    /// Delivery rules are the third sidecar: never pre-selected, in the key-view loop, and
    /// replaced only by `commitPlan` after the snippet save succeeds.
    func testInjectionPoliciesSidecarIsOptInAndAppliedOnlyAfterASuccessfulSave() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeInjectionSidecar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "devtype.sidecar.policies.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let imported = AppInjectionPolicySnapshot(
            globalPolicy: AppInjectionPolicy(backend: .unicode),
            appPolicies: ["com.example.Imported": AppInjectionPolicy(backend: .clipboard)]
        )
        let pkgURL = directory.appendingPathComponent("Rules.devtype", isDirectory: true)
        try SnippetExporter.writeDevTypePackage(
            from: [SnippetGroup(name: "Imported", snippets: [
                SnippetModel(title: "Greet", triggerKeyword: ":hi", replacementText: "Hello")
            ])],
            to: pkgURL,
            injectionPolicies: imported
        )
        let basePlan = try SnippetImporter.prepareImport(from: pkgURL)
        XCTAssertTrue(basePlan.hasInjectionPoliciesSidecar)
        XCTAssertTrue(basePlan.hasRestorableSidecars)
        XCTAssertFalse(basePlan.restoreInjectionPolicies)
        XCTAssertEqual(basePlan.injectionPolicies?.appPolicies["com.example.Imported"]?.backend, .clipboard)

        let sheet = SnippetImportPreviewSheet(
            previewSet: SnippetStore.previewImportAllModes(basePlan, against: []),
            onConfirmPlan: { _, _ in },
            onCancel: nil
        )
        _ = sheet.view
        let checkbox = try XCTUnwrap(sheet.restoreInjectionPoliciesCheckbox)
        XCTAssertEqual(checkbox.state, .off)
        XCTAssertFalse(sheet.currentPlan.restoreInjectionPolicies)
        XCTAssertTrue(sheet.rebuildKeyViewLoop().contains(where: { $0 === checkbox }))
        sheet.setRestoreInjectionPolicies(true)
        XCTAssertEqual(checkbox.state, .on)
        XCTAssertTrue(sheet.currentPlan.restoreInjectionPolicies)

        let localDir = directory.appendingPathComponent("local-support", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        let muteStore = AppMuteStore(fileURL: localDir.appendingPathComponent("muted-apps.json"))
        let prefsStore = SyncedPreferencesStore(defaults: defaults, localDirectory: localDir)
        let policyStore = AppInjectionPolicyStore(
            fileURL: localDir.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        )
        policyStore.setPolicy(AppInjectionPolicy(backend: .unicode), for: "com.example.Local")
        let store = SnippetStore(
            location: .init(fileURL: localDir.appendingPathComponent("snippets.json"), expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: localDir,
            watcherFactory: { _ in nil }
        )

        // Unchecked (the default): local rules untouched and the skip is reported.
        let skipped = SnippetImportFlow.commitPlan(
            basePlan,
            mode: .merge,
            store: store,
            muteStore: muteStore,
            preferencesStore: prefsStore,
            injectionPolicyStore: policyStore
        )
        XCTAssertTrue(skipped.summary.outcome.didSave)
        XCTAssertEqual(policyStore.policy(for: "com.example.Local")?.backend, .unicode)
        XCTAssertNil(policyStore.policy(for: "com.example.Imported"))
        XCTAssertTrue(skipped.result.notes.contains(.sidecarsSkipped))
        XCTAssertFalse(skipped.result.notes.contains(.injectionPoliciesRestored))

        let checkedPlan = basePlan.withSidecarRestoration(mutedApps: false, preferences: false, injectionPolicies: true)
        XCTAssertTrue(checkedPlan.restoreInjectionPolicies)

        // Checked but the snippet save is refused: the rules are not touched.
        let failDir = directory.appendingPathComponent("fail-support", isDirectory: true)
        try FileManager.default.createDirectory(at: failDir, withIntermediateDirectories: true)
        let corruptSnippets = failDir.appendingPathComponent("snippets.json")
        try Data("{not-json".utf8).write(to: corruptSnippets)
        let failPolicyStore = AppInjectionPolicyStore(
            fileURL: failDir.appendingPathComponent(LibraryPackage.injectionPoliciesFileName)
        )
        let failStore = SnippetStore(
            location: .init(fileURL: corruptSnippets, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: failDir,
            watcherFactory: { _ in nil }
        )
        let failed = SnippetImportFlow.commitPlan(
            checkedPlan,
            mode: .merge,
            store: failStore,
            muteStore: AppMuteStore(fileURL: failDir.appendingPathComponent("muted-apps.json")),
            preferencesStore: SyncedPreferencesStore(defaults: defaults, localDirectory: failDir),
            injectionPolicyStore: failPolicyStore
        )
        XCTAssertFalse(failed.summary.outcome.didSave)
        XCTAssertEqual(failPolicyStore.currentSnapshot(), AppInjectionPolicySnapshot())

        // Checked and saved: the package's rules replace the local ones.
        let restored = SnippetImportFlow.commitPlan(
            checkedPlan,
            mode: .merge,
            store: store,
            muteStore: muteStore,
            preferencesStore: prefsStore,
            injectionPolicyStore: policyStore
        )
        XCTAssertTrue(restored.summary.outcome.didSave)
        XCTAssertEqual(policyStore.policy(for: "com.example.Imported")?.backend, .clipboard)
        XCTAssertNil(policyStore.policy(for: "com.example.Local"))
        XCTAssertEqual(policyStore.globalPolicy().backend, .unicode)
        XCTAssertTrue(restored.result.notes.contains(.injectionPoliciesRestored))
        XCTAssertFalse(restored.result.notes.contains(.sidecarsSkipped))
    }
}
