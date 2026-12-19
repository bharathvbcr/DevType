import XCTest
@testable import ExpanderEngine

final class SnippetImportPlanTests: XCTestCase {
    private func makeTemporaryDirectory(_ label: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeImportPlan-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeEspanso(
        _ matches: [(trigger: String, replacement: String)],
        named name: String,
        in directory: URL
    ) throws -> URL {
        let entries = matches.map { match in
            """
              - trigger: "\(match.trigger)"
                replace: "\(match.replacement)"
            """
        }.joined(separator: "\n")
        let source = directory.appendingPathComponent("\(name).yml")
        try "matches:\n\(entries)\n".write(to: source, atomically: true, encoding: .utf8)
        return source
    }

    private func makeStore(in directory: URL, name: String) -> SnippetStore {
        SnippetStore(fileURL: directory.appendingPathComponent("\(name)-snippets.json"))
    }

    private func makeIsolatedStore(in directory: URL, name: String) -> SnippetStore {
        SnippetStore(
            location: .init(
                fileURL: directory.appendingPathComponent("\(name)-snippets.json"),
                expectsExistingLibrary: false
            ),
            localSupportDirectory: directory,
            watcherFactory: { _ in nil }
        )
    }

    func testCrossGroupDuplicateTriggerIsNewInPreviewAndMerge() throws {
        let directory = try makeTemporaryDirectory("cross-group")
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try writeEspanso(
            [(trigger: ":same", replacement: "incoming")],
            named: "Imported",
            in: directory
        )
        let plan = try SnippetImporter.prepareImport(from: source)
        let importedGroupName = try XCTUnwrap(plan.groups.first?.name)
        let local = SnippetModel(title: "Local", triggerKeyword: ":same", replacementText: "keep")
        let existing = [SnippetGroup(name: "Local", snippets: [local])]

        let preview = SnippetStore.previewImport(plan, against: existing)
        XCTAssertEqual(plan.snippetCount, preview.items.count)
        XCTAssertEqual(preview.items.map(\.status), [.isNew])
        XCTAssertEqual(preview.newCount, 1)
        XCTAssertEqual(preview.updateCount, 0)
        XCTAssertEqual(preview.conflictCount, 0)

        let store = makeStore(in: directory, name: "cross-group")
        XCTAssertEqual(store.saveGroups(existing), .saved)
        let (_, summary) = store.commitImport(plan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsAdded, 1)
        XCTAssertEqual(store.loadGroups().count, 2)
        XCTAssertEqual(
            store.loadGroups().first(where: { $0.name == "Local" })?.snippets.first?.replacementText,
            "keep"
        )
        XCTAssertEqual(
            store.loadGroups().first(where: { $0.name == importedGroupName })?.snippets.first?.replacementText,
            "incoming"
        )
    }

    func testSameGroupPreviewUsesTheExactMergeCollisionRules() throws {
        let directory = try makeTemporaryDirectory("same-group")
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try writeEspanso(
            [
                (trigger: ":same", replacement: "new exact"),
                (trigger: ":case", replacement: "new folded"),
                (trigger: ":new", replacement: "brand new")
            ],
            named: "General",
            in: directory
        )
        let plan = try SnippetImporter.prepareImport(from: source)
        let importedGroupName = try XCTUnwrap(plan.groups.first?.name)
        let exactID = UUID()
        let foldedID = UUID()
        let existing = [
            SnippetGroup(name: importedGroupName, snippets: [
                SnippetModel(id: exactID, title: "Exact", triggerKeyword: ":same", replacementText: "old exact"),
                SnippetModel(id: foldedID, title: "Folded", triggerKeyword: ":CASE", replacementText: "old folded")
            ])
        ]

        let preview = SnippetStore.previewImport(plan, against: existing)
        XCTAssertEqual(plan.snippetCount, preview.items.count)
        XCTAssertEqual(preview.items.map(\.status), [.isUpdate, .isConflict, .isNew])
        XCTAssertEqual(preview.newCount, 1)
        XCTAssertEqual(preview.updateCount, 1)
        XCTAssertEqual(preview.conflictCount, 1)

        let store = makeStore(in: directory, name: "same-group")
        XCTAssertEqual(store.saveGroups(existing), .saved)
        let (_, summary) = store.commitImport(plan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsAdded, 1)
        XCTAssertEqual(summary.snippetsUpdated, 2)

        let committed = try XCTUnwrap(store.loadGroups().first(where: { $0.name == importedGroupName }))
        XCTAssertEqual(committed.snippets.first(where: { $0.id == exactID })?.replacementText, "new exact")
        XCTAssertEqual(committed.snippets.first(where: { $0.id == foldedID })?.triggerKeyword, ":CASE")
        XCTAssertEqual(committed.snippets.first(where: { $0.id == foldedID })?.replacementText, "new folded")
        XCTAssertEqual(committed.snippets.first(where: { $0.triggerKeyword == ":new" })?.replacementText, "brand new")
    }

    func testPreparedPlanSurvivesSourceMutationAndRemovalWithoutReparsing() throws {
        let directory = try makeTemporaryDirectory("toctou")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(in: directory, name: "toctou")
        XCTAssertEqual(store.saveGroups([]), .saved)

        let mutableSource = try writeEspanso(
            [(trigger: ":original", replacement: "original body")],
            named: "Mutable",
            in: directory
        )
        let mutationPlan = try SnippetImporter.prepareImport(from: mutableSource)
        _ = try writeEspanso(
            [(trigger: ":changed", replacement: "changed body")],
            named: "Mutable",
            in: directory
        )

        let (_, mutationSummary) = store.commitImport(mutationPlan, mode: .merge)
        XCTAssertEqual(mutationSummary.outcome, .saved)
        XCTAssertNotNil(store.loadGroups().flatMap(\.snippets).first { $0.triggerKeyword == ":original" })
        XCTAssertNil(store.loadGroups().flatMap(\.snippets).first { $0.triggerKeyword == ":changed" })

        let removableSource = try writeEspanso(
            [(trigger: ":removed", replacement: "still committed")],
            named: "Removed",
            in: directory
        )
        let removalPlan = try SnippetImporter.prepareImport(from: removableSource)
        try FileManager.default.removeItem(at: removableSource)

        let (_, removalSummary) = store.commitImport(removalPlan, mode: .merge)
        XCTAssertEqual(removalSummary.outcome, .saved)
        XCTAssertEqual(
            store.loadGroups().flatMap(\.snippets).first { $0.triggerKeyword == ":removed" }?.replacementText,
            "still committed"
        )
    }

    func testSamePlanHasDistinctNonDestructiveMergeAndReplaceSemantics() throws {
        let directory = try makeTemporaryDirectory("modes")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try writeEspanso(
            [
                (trigger: ":same", replacement: "imported"),
                (trigger: ":new", replacement: "new")
            ],
            named: "General",
            in: directory
        )
        let plan = try SnippetImporter.prepareImport(from: source)
        let importedGroupName = try XCTUnwrap(plan.groups.first?.name)
        let localCollisionID = UUID()
        let baseline = [
            SnippetGroup(name: importedGroupName, snippets: [
                SnippetModel(title: "Local only", triggerKeyword: ":local", replacementText: "retain"),
                SnippetModel(
                    id: localCollisionID,
                    title: "Collision",
                    triggerKeyword: ":same",
                    replacementText: "old"
                )
            ])
        ]

        let mergeStore = makeStore(in: directory, name: "merge")
        let replaceStore = makeStore(in: directory, name: "replace")
        XCTAssertEqual(mergeStore.saveGroups(baseline), .saved)
        XCTAssertEqual(replaceStore.saveGroups(baseline), .saved)

        let (_, mergeSummary) = mergeStore.commitImport(plan, mode: .merge)
        let (_, replaceSummary) = replaceStore.commitImport(plan, mode: .replaceGroup)
        XCTAssertEqual(mergeSummary.outcome, .saved)
        XCTAssertEqual(replaceSummary.outcome, .saved)

        let merged = try XCTUnwrap(mergeStore.loadGroups().first(where: { $0.name == importedGroupName }))
        XCTAssertEqual(merged.snippets.count, 3)
        XCTAssertNotNil(merged.snippets.first { $0.triggerKeyword == ":local" })
        XCTAssertEqual(merged.snippets.first { $0.triggerKeyword == ":same" }?.id, localCollisionID)

        let replaced = try XCTUnwrap(replaceStore.loadGroups().first(where: { $0.name == importedGroupName }))
        XCTAssertEqual(Set(replaced.snippets.map(\.triggerKeyword)), [":same", ":new"])
        XCTAssertNil(replaced.snippets.first { $0.triggerKeyword == ":local" })
        XCTAssertNotEqual(replaced.snippets.first { $0.triggerKeyword == ":same" }?.id, localCollisionID)
    }

    func testCommitRebasesOntoEditsMadeAfterPreview() throws {
        let directory = try makeTemporaryDirectory("concurrent-edit")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try writeEspanso(
            [(trigger: ":incoming", replacement: "imported")],
            named: "General",
            in: directory
        )
        let plan = try SnippetImporter.prepareImport(from: source)
        let groupName = try XCTUnwrap(plan.groups.first?.name)
        let store = makeStore(in: directory, name: "concurrent-edit")
        let baseline = SnippetModel(title: "Baseline", triggerKeyword: ":base", replacementText: "base")
        XCTAssertEqual(store.saveGroups([SnippetGroup(name: groupName, snippets: [baseline])]), .saved)

        let preview = store.previewImport(plan)
        XCTAssertEqual(preview.items.map(\.status), [.isNew])

        let concurrent = SnippetModel(
            title: "Created while confirming",
            triggerKeyword: ":concurrent",
            replacementText: "must survive"
        )
        XCTAssertEqual(
            store.saveGroups([SnippetGroup(name: groupName, snippets: [baseline, concurrent])]),
            .saved
        )

        let (_, summary) = store.commitImport(plan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        let triggers = Set(store.loadGroups().flatMap(\.snippets).map(\.triggerKeyword))
        XCTAssertEqual(triggers, [":base", ":concurrent", ":incoming"])
    }

    func testEmptyAndInvalidSourcesCannotProduceACommitPlan() throws {
        let directory = try makeTemporaryDirectory("invalid")
        defer { try? FileManager.default.removeItem(at: directory) }

        let empty = directory.appendingPathComponent("empty.yml")
        try "matches: []\n".write(to: empty, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: empty)) { error in
            guard case SnippetImporter.ImportError.noImportableSnippets = error else {
                return XCTFail("expected noImportableSnippets, got \(error)")
            }
        }

        let invalid = directory.appendingPathComponent("invalid.yml")
        try "matches: [\n".write(to: invalid, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try SnippetImporter.prepareImport(from: invalid))
    }

    func testSaveRefusalDoesNotCommitThePreparedPlanOrMutateTheCache() throws {
        let directory = try makeTemporaryDirectory("save-refusal")
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try writeEspanso(
            [(trigger: ":incoming", replacement: "must not land")],
            named: "General",
            in: directory
        )
        let plan = try SnippetImporter.prepareImport(from: source)
        let importedGroupName = try XCTUnwrap(plan.groups.first?.name)
        let baseline = [
            SnippetGroup(name: importedGroupName, snippets: [
                SnippetModel(title: "Protected", triggerKeyword: ":protected", replacementText: "keep")
            ])
        ]
        let storeURL = directory.appendingPathComponent("future-snippets.json")
        let futureDocument = SnippetDocument(
            schemaVersion: SnippetDocument.currentSchemaVersion + 1,
            groups: baseline
        )
        let originalBytes = try JSONEncoder().encode(futureDocument)
        try originalBytes.write(to: storeURL, options: .atomic)
        let store = SnippetStore(fileURL: storeURL)

        let (_, summary) = store.commitImport(plan, mode: .merge)

        XCTAssertEqual(summary.outcome, .blockedByNewerSchema)
        XCTAssertEqual(store.loadGroups(), baseline)
        XCTAssertEqual(try Data(contentsOf: storeURL), originalBytes)
        XCTAssertNil(store.loadGroups().flatMap(\.snippets).first { $0.triggerKeyword == ":incoming" })
    }

    func testThrowingConvenienceRefusesToReportParsedSuccessWhenCommitFails() throws {
        let directory = try makeTemporaryDirectory("throwing-save-refusal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = try writeEspanso(
            [(trigger: ":incoming", replacement: "must not land")],
            named: "General",
            in: directory
        )
        let storeURL = directory.appendingPathComponent("future-snippets.json")
        let futureDocument = SnippetDocument(
            schemaVersion: SnippetDocument.currentSchemaVersion + 1,
            groups: []
        )
        try JSONEncoder().encode(futureDocument).write(to: storeURL, options: .atomic)
        let store = SnippetStore(fileURL: storeURL)

        XCTAssertThrowsError(try store.importSnippets(from: source)) { error in
            XCTAssertEqual(error as? SnippetImporter.ImportError, .libraryCommitFailed)
            XCTAssertFalse(error.localizedDescription.contains(source.path))
        }

        let (_, summary) = try store.importSnippets(from: source, mode: .merge)
        XCTAssertEqual(summary.outcome, .blockedByNewerSchema)
    }

    func testPreviewImportAllModesMatchesCommitImportAcrossAllThreeModes() throws {
        let directory = try makeTemporaryDirectory("all-modes")
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceDir = directory.appendingPathComponent("espanso-src", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        _ = try writeEspanso(
            [
                (trigger: ":same", replacement: "new exact"),
                (trigger: ":case", replacement: "new folded"),
                (trigger: ":fresh", replacement: "brand new")
            ],
            named: "General",
            in: sourceDir
        )
        _ = try writeEspanso(
            [(trigger: ":meet", replacement: "https://meet.example.com")],
            named: "Work",
            in: sourceDir
        )

        let plan = try SnippetImporter.prepareImport(from: sourceDir)
        XCTAssertEqual(plan.groups.count, 2)
        let overlappingGroup = try XCTUnwrap(plan.groups.first { group in
            group.snippets.contains { $0.triggerKeyword == ":same" }
        })
        let newGroup = try XCTUnwrap(plan.groups.first { group in
            group.snippets.contains { $0.triggerKeyword == ":meet" }
        })

        let exactID = UUID()
        let foldedID = UUID()
        let existing = [
            SnippetGroup(name: overlappingGroup.name, snippets: [
                SnippetModel(id: exactID, title: "Exact", triggerKeyword: ":same", replacementText: "old exact"),
                SnippetModel(id: foldedID, title: "Folded", triggerKeyword: ":CASE", replacementText: "old folded")
            ])
        ]

        let previewSet = SnippetStore.previewImportAllModes(plan, against: existing)
        XCTAssertEqual(previewSet.plan, plan)
        XCTAssertEqual(previewSet.preview(for: .merge), previewSet.merge)
        XCTAssertEqual(previewSet.preview(for: .skipConflicts), previewSet.skipConflicts)
        XCTAssertEqual(previewSet.preview(for: .intoNewGroup), previewSet.intoNewGroup)

        // 1. Merge projection vs commitImport(.merge)
        let mergePreview = previewSet.merge
        XCTAssertEqual(mergePreview.mode, .merge)
        XCTAssertEqual(mergePreview.newCount, 2)
        XCTAssertEqual(mergePreview.updateCount, 1)
        XCTAssertEqual(mergePreview.conflictCount, 1)
        XCTAssertEqual(mergePreview.skippedCount, 0)
        XCTAssertEqual(mergePreview.createdGroupNames, [newGroup.name])

        let mergeStore = makeStore(in: directory, name: "all-modes-merge")
        XCTAssertEqual(mergeStore.saveGroups(existing), .saved)
        let (_, mergeSummary) = mergeStore.commitImport(plan, mode: .merge)
        XCTAssertEqual(mergeSummary.outcome, .saved)
        XCTAssertEqual(mergeSummary.snippetsAdded, mergePreview.newCount)
        XCTAssertEqual(mergeSummary.snippetsUpdated, mergePreview.updateCount + mergePreview.conflictCount)
        XCTAssertEqual(mergeSummary.groupsCreated, mergePreview.createdGroupNames)

        // 2. Skip Conflicts projection vs commitImport(.skipConflicts)
        let skipPreview = previewSet.skipConflicts
        XCTAssertEqual(skipPreview.mode, .skipConflicts)
        XCTAssertEqual(skipPreview.newCount, 2)
        XCTAssertEqual(skipPreview.updateCount, 0)
        XCTAssertEqual(skipPreview.conflictCount, 0)
        XCTAssertEqual(skipPreview.skippedCount, 2)
        XCTAssertEqual(skipPreview.createdGroupNames, [newGroup.name])
        let skippedTriggers = Set(skipPreview.items.filter { $0.status == .isSkipped }.map(\.snippet.triggerKeyword))
        XCTAssertEqual(skippedTriggers, [":same", ":case"])

        let skipStore = makeStore(in: directory, name: "all-modes-skip")
        XCTAssertEqual(skipStore.saveGroups(existing), .saved)
        let (_, skipSummary) = skipStore.commitImport(plan, mode: .skipConflicts)
        XCTAssertEqual(skipSummary.outcome, .saved)
        XCTAssertEqual(skipSummary.snippetsAdded, skipPreview.newCount)
        XCTAssertEqual(skipSummary.snippetsUpdated, 0)
        XCTAssertEqual(skipSummary.snippetsUnchanged, skipPreview.skippedCount)
        XCTAssertEqual(skipSummary.groupsCreated, skipPreview.createdGroupNames)
        let skipGroup = try XCTUnwrap(skipStore.loadGroups().first { $0.name == overlappingGroup.name })
        XCTAssertEqual(skipGroup.snippets.first(where: { $0.id == exactID })?.replacementText, "old exact")
        XCTAssertEqual(skipGroup.snippets.first(where: { $0.id == foldedID })?.replacementText, "old folded")

        // 3. Import as Copies (.intoNewGroup) projection vs commitImport(.intoNewGroup)
        let copiesPreview = previewSet.intoNewGroup
        XCTAssertEqual(copiesPreview.mode, .intoNewGroup)
        XCTAssertEqual(copiesPreview.newCount, 4)
        XCTAssertEqual(copiesPreview.updateCount, 0)
        XCTAssertEqual(copiesPreview.conflictCount, 0)
        XCTAssertEqual(copiesPreview.skippedCount, 0)
        XCTAssertTrue(copiesPreview.items.allSatisfy { $0.status == .isNew })
        let expectedCopiedName = "\(overlappingGroup.name) 2"
        XCTAssertEqual(Set(copiesPreview.createdGroupNames), [expectedCopiedName, newGroup.name])
        XCTAssertTrue(copiesPreview.items.contains { $0.snippet.triggerKeyword == ":same" && $0.groupName == expectedCopiedName })

        let copiesStore = makeStore(in: directory, name: "all-modes-copies")
        XCTAssertEqual(copiesStore.saveGroups(existing), .saved)
        let (_, copiesSummary) = copiesStore.commitImport(plan, mode: .intoNewGroup)
        XCTAssertEqual(copiesSummary.outcome, .saved)
        XCTAssertEqual(copiesSummary.snippetsAdded, copiesPreview.newCount)
        XCTAssertEqual(copiesSummary.snippetsUpdated, 0)
        XCTAssertEqual(copiesSummary.groupsCreated, copiesPreview.createdGroupNames)
    }

    func testStorePreviewImportAllModesUsesCurrentLibrarySnapshot() throws {
        let directory = try makeTemporaryDirectory("instance-all-modes")
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = try writeEspanso(
            [
                (trigger: ":same", replacement: "incoming"),
                (trigger: ":new", replacement: "fresh")
            ],
            named: "General",
            in: directory
        )
        let plan = try SnippetImporter.prepareImport(from: source)
        let groupName = try XCTUnwrap(plan.groups.first?.name)
        let store = makeStore(in: directory, name: "instance-all-modes")
        let existing = [
            SnippetGroup(name: groupName, snippets: [
                SnippetModel(title: "Existing", triggerKeyword: ":same", replacementText: "local")
            ])
        ]
        XCTAssertEqual(store.saveGroups(existing), .saved)

        let previewSet = store.previewImportAllModes(plan)
        XCTAssertEqual(previewSet.merge.updateCount, 1)
        XCTAssertEqual(previewSet.merge.newCount, 1)
        XCTAssertEqual(previewSet.skipConflicts.skippedCount, 1)
        XCTAssertEqual(previewSet.skipConflicts.newCount, 1)
        XCTAssertEqual(previewSet.intoNewGroup.newCount, 2)
        XCTAssertEqual(previewSet.intoNewGroup.createdGroupNames, ["\(groupName) 2"])
    }

    func testReimportUpdatingMatchesKeepsLocalAliasesAndAppliesIncomingOnes() throws {
        let directory = try makeTemporaryDirectory("aliases")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeStore(in: directory, name: "aliases")
        let local = SnippetModel(title: "Sig", triggerKeyword: ":sig", triggerAliases: [":signature"], replacementText: "old")
        XCTAssertTrue(store.saveGroups([SnippetGroup(name: "Imported", snippets: [local])]).didSave)

        // A source without aliases updates the body but keeps the local aliases.
        _ = store.importGroups(
            [SnippetGroup(name: "Imported", snippets: [SnippetModel(title: "Sig", triggerKeyword: ":sig", replacementText: "new")])],
            mode: .merge
        )
        var merged = try XCTUnwrap(store.loadSnippetGroups().flatMap(\.snippets).first { $0.triggerKeyword == ":sig" })
        XCTAssertEqual(merged.replacementText, "new")
        XCTAssertEqual(merged.triggerAliases, [":signature"])

        // A source whose only change is its aliases is an update, not "unchanged".
        let summary = store.importGroups(
            [SnippetGroup(name: "Imported", snippets: [
                SnippetModel(title: "Sig", triggerKeyword: ":sig", triggerAliases: [":sg"], replacementText: "new")
            ])],
            mode: .merge
        )
        merged = try XCTUnwrap(store.loadSnippetGroups().flatMap(\.snippets).first { $0.triggerKeyword == ":sig" })
        XCTAssertEqual(merged.triggerAliases, [":sg"])
        XCTAssertEqual(summary.snippetsUpdated, 1)
    }

    func testNativeMergeAppliesIncomingPinAndForwardsTriggerAndAffixFlags() throws {
        let directory = try makeTemporaryDirectory("merge-flags")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeIsolatedStore(in: directory, name: "merge-flags")

        let localGroup = SnippetGroup(name: "Library", snippets: [
            SnippetModel(
                title: "Pinned",
                triggerKeyword: ":pin",
                triggerAliases: [":favorite"],
                replacementText: "old pin",
                isPinned: true
            ),
            SnippetModel(
                title: "Regex",
                triggerKeyword: ":num\\d+",
                replacementText: "old regex",
                isRegexTrigger: true,
                isPinned: true
            ),
            SnippetModel(
                title: "Param",
                triggerKeyword: ":pr{num:digits}",
                replacementText: "old param",
                isParameterizedTrigger: true
            ),
            SnippetModel(
                title: "Affix",
                triggerKeyword: ":raw",
                triggerAliases: [":rawalias"],
                replacementText: "old affix",
                ignoreGroupAffixes: true
            )
        ])
        XCTAssertEqual(store.saveGroups([localGroup]), .saved)

        let incomingGroup = SnippetGroup(name: "Library", snippets: [
            SnippetModel(
                title: "Pinned",
                triggerKeyword: ":pin",
                replacementText: "new pin",
                isPinned: false
            ),
            SnippetModel(
                title: "Regex",
                triggerKeyword: ":num\\d+",
                replacementText: "new regex",
                isRegexTrigger: true,
                isPinned: false
            ),
            SnippetModel(
                title: "Param",
                triggerKeyword: ":pr{num:digits}",
                replacementText: "new param",
                isParameterizedTrigger: true
            ),
            SnippetModel(
                title: "Affix",
                triggerKeyword: ":raw",
                replacementText: "new affix",
                ignoreGroupAffixes: true
            )
        ])

        let summary = store.importGroups([incomingGroup], mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsUpdated, 4)
        XCTAssertEqual(summary.snippetsUnchanged, 0)

        let reloadedStore = makeIsolatedStore(in: directory, name: "merge-flags")
        let snippets = reloadedStore.loadSnippetGroups().flatMap(\.snippets)

        // Direct `importGroups` merges with `.allNative` capabilities (PR #418), so the incoming
        // `isPinned: false` is authoritative; lossy sources keep the local pin (checked below).
        let pinned = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":pin" })
        XCTAssertEqual(pinned.replacementText, "new pin")
        XCTAssertFalse(pinned.isPinned)
        XCTAssertEqual(pinned.triggerAliases, [":favorite"])

        let regex = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":num\\d+" })
        XCTAssertEqual(regex.replacementText, "new regex")
        XCTAssertFalse(regex.isPinned)
        XCTAssertTrue(regex.isRegexTrigger)
        XCTAssertFalse(regex.isParameterizedTrigger)
        XCTAssertTrue(regex.triggerAliases.isEmpty)

        let param = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":pr{num:digits}" })
        XCTAssertEqual(param.replacementText, "new param")
        XCTAssertTrue(param.isParameterizedTrigger)
        XCTAssertFalse(param.isRegexTrigger)
        XCTAssertTrue(param.triggerAliases.isEmpty)

        let affix = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":raw" })
        XCTAssertEqual(affix.replacementText, "new affix")
        XCTAssertTrue(affix.ignoreGroupAffixes)
        XCTAssertEqual(affix.triggerAliases, [":rawalias"])

        // A source that cannot carry pins (CSV) leaves an unpinned incoming row from unpinning
        // the local snippets while still applying the new text.
        let lossy = SnippetStore.mergeSnippets(
            incoming: incomingGroup.snippets,
            into: localGroup.snippets,
            capabilities: SnippetImporter.SourceKind.csv.mergeFieldCapabilities
        )
        XCTAssertEqual(lossy.updated, 4)
        let lossyPinned = try XCTUnwrap(lossy.snippets.first { $0.triggerKeyword == ":pin" })
        XCTAssertEqual(lossyPinned.replacementText, "new pin")
        XCTAssertTrue(lossyPinned.isPinned)
        XCTAssertEqual(lossyPinned.triggerAliases, [":favorite"])
        let lossyRegex = try XCTUnwrap(lossy.snippets.first { $0.triggerKeyword == ":num\\d+" })
        XCTAssertTrue(lossyRegex.isPinned)
        XCTAssertTrue(lossyRegex.isRegexTrigger)
    }

    func testMergeClearsAliasesWhenRegexOrParameterizedTriggerBecomesActive() throws {
        let directory = try makeTemporaryDirectory("merge-alias-invariants")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeIsolatedStore(in: directory, name: "merge-alias-invariants")

        let localGroup = SnippetGroup(name: "Library", snippets: [
            SnippetModel(
                title: "LiteralToRegex",
                triggerKeyword: ":rx",
                triggerAliases: [":r1", ":r2"],
                replacementText: "body"
            ),
            SnippetModel(
                title: "LiteralToParam",
                triggerKeyword: ":pm",
                triggerAliases: [":p1"],
                replacementText: "body"
            )
        ])
        XCTAssertEqual(store.saveGroups([localGroup]), .saved)

        let activateSummary = store.importGroups([
            SnippetGroup(name: "Library", snippets: [
                SnippetModel(
                    title: "LiteralToRegex",
                    triggerKeyword: ":rx",
                    replacementText: "body",
                    isRegexTrigger: true
                ),
                SnippetModel(
                    title: "LiteralToParam",
                    triggerKeyword: ":pm",
                    replacementText: "body",
                    isParameterizedTrigger: true
                )
            ])
        ], mode: .merge)
        XCTAssertEqual(activateSummary.outcome, .saved)
        XCTAssertEqual(activateSummary.snippetsUpdated, 2)

        var snippets = store.loadSnippetGroups().flatMap(\.snippets)
        let rx = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":rx" })
        XCTAssertTrue(rx.isRegexTrigger)
        XCTAssertFalse(rx.isParameterizedTrigger)
        XCTAssertTrue(rx.triggerAliases.isEmpty)

        let pm = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":pm" })
        XCTAssertTrue(pm.isParameterizedTrigger)
        XCTAssertFalse(pm.isRegexTrigger)
        XCTAssertTrue(pm.triggerAliases.isEmpty)

        // Switching back to a literal trigger allows incoming aliases to be applied.
        let restoreSummary = store.importGroups([
            SnippetGroup(name: "Library", snippets: [
                SnippetModel(
                    title: "LiteralToRegex",
                    triggerKeyword: ":rx",
                    triggerAliases: [":restored"],
                    replacementText: "body",
                    isRegexTrigger: false
                )
            ])
        ], mode: .merge)
        XCTAssertEqual(restoreSummary.outcome, .saved)
        XCTAssertEqual(restoreSummary.snippetsUpdated, 1)

        snippets = store.loadSnippetGroups().flatMap(\.snippets)
        let restored = try XCTUnwrap(snippets.first { $0.triggerKeyword == ":rx" })
        XCTAssertFalse(restored.isRegexTrigger)
        XCTAssertEqual(restored.triggerAliases, [":restored"])
    }

    func testMergeDetectsFlagOnlyChangesAndTriggersPreMergeBackup() throws {
        let directory = try makeTemporaryDirectory("merge-flag-only")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeIsolatedStore(in: directory, name: "merge-flag-only")

        let base = SnippetModel(title: "Item", triggerKeyword: ":flag", replacementText: "same body")
        XCTAssertEqual(store.saveGroups([SnippetGroup(name: "Team", snippets: [base])]), .saved)

        // 1. Flag-only isPinned false -> true is detected as an update and triggers preMergeImport.
        let pinSummary = store.importGroups([
            SnippetGroup(name: "Team", snippets: [
                SnippetModel(title: "Item", triggerKeyword: ":flag", replacementText: "same body", isPinned: true)
            ])
        ], mode: .merge)
        XCTAssertEqual(pinSummary.outcome, .saved)
        XCTAssertEqual(pinSummary.snippetsUpdated, 1)
        XCTAssertEqual(pinSummary.snippetsUnchanged, 0)
        XCTAssertEqual(store.backups.entries().first?.kind, .preMergeImport)
        XCTAssertTrue(try XCTUnwrap(store.loadSnippetGroups().flatMap(\.snippets).first).isPinned)

        // 2. Flag-only isPinned true -> false is also detected: direct `importGroups` merges
        // with `.allNative` capabilities (PR #418), which are authoritative for pins.
        let unpinSummary = store.importGroups([
            SnippetGroup(name: "Team", snippets: [
                SnippetModel(title: "Item", triggerKeyword: ":flag", replacementText: "same body", isPinned: false)
            ])
        ], mode: .merge)
        XCTAssertEqual(unpinSummary.outcome, .saved)
        XCTAssertEqual(unpinSummary.snippetsUpdated, 1)
        XCTAssertEqual(unpinSummary.snippetsUnchanged, 0)
        XCTAssertEqual(store.backups.entries().first?.kind, .preMergeImport)
        XCTAssertFalse(try XCTUnwrap(store.loadSnippetGroups().flatMap(\.snippets).first).isPinned)

        // 3. Flag-only isRegexTrigger change.
        let regexSummary = store.importGroups([
            SnippetGroup(name: "Team", snippets: [
                SnippetModel(title: "Item", triggerKeyword: ":flag", replacementText: "same body", isRegexTrigger: true)
            ])
        ], mode: .merge)
        XCTAssertEqual(regexSummary.outcome, .saved)
        XCTAssertEqual(regexSummary.snippetsUpdated, 1)
        XCTAssertEqual(store.backups.entries().first?.kind, .preMergeImport)
        XCTAssertTrue(try XCTUnwrap(store.loadSnippetGroups().flatMap(\.snippets).first).isRegexTrigger)

        // 4. Flag-only switch to isParameterizedTrigger.
        let paramSummary = store.importGroups([
            SnippetGroup(name: "Team", snippets: [
                SnippetModel(
                    title: "Item",
                    triggerKeyword: ":flag",
                    replacementText: "same body",
                    isParameterizedTrigger: true
                )
            ])
        ], mode: .merge)
        XCTAssertEqual(paramSummary.outcome, .saved)
        XCTAssertEqual(paramSummary.snippetsUpdated, 1)
        let afterParam = try XCTUnwrap(store.loadSnippetGroups().flatMap(\.snippets).first)
        XCTAssertTrue(afterParam.isParameterizedTrigger)
        XCTAssertFalse(afterParam.isRegexTrigger)

        // 5. Flag-only ignoreGroupAffixes change.
        let affixSummary = store.importGroups([
            SnippetGroup(name: "Team", snippets: [
                SnippetModel(
                    title: "Item",
                    triggerKeyword: ":flag",
                    replacementText: "same body",
                    isParameterizedTrigger: true,
                    ignoreGroupAffixes: true
                )
            ])
        ], mode: .merge)
        XCTAssertEqual(affixSummary.outcome, .saved)
        XCTAssertEqual(affixSummary.snippetsUpdated, 1)
        let afterAffix = try XCTUnwrap(store.loadSnippetGroups().flatMap(\.snippets).first)
        XCTAssertTrue(afterAffix.ignoreGroupAffixes)
        XCTAssertFalse(afterAffix.isPinned)
    }

    func testMergeProtectsLocalSecretSnippetsFromNonSecretUpdates() throws {
        let directory = try makeTemporaryDirectory("merge-secret")
        defer { try? FileManager.default.removeItem(at: directory) }

        let localSecret = SnippetModel(
            title: "Vault Token",
            triggerKeyword: ":secret",
            replacementText: "",
            isSecret: true,
            isPinned: true
        )
        let incomingNonSecret = SnippetModel(
            title: "Overwritten",
            triggerKeyword: ":secret",
            replacementText: "plaintext-overwrite",
            isPlainText: false,
            contentFormat: .rtfd,
            imagePath: "attack.png",
            rtfdPath: "attack.rtfd",
            aiTransform: "summarize",
            isRegexTrigger: true,
            ignoreGroupAffixes: true
        )

        // PR #418's merge seam still applies metadata (title, and the pin under `.allNative`)
        // to a local secret, but never content, attachments, AI transforms or trigger modes.
        let mergeResult = SnippetStore.mergeSnippets(incoming: [incomingNonSecret], into: [localSecret])
        XCTAssertEqual(mergeResult.updated, 1)
        XCTAssertEqual(mergeResult.unchanged, 0)
        XCTAssertEqual(mergeResult.statuses, [.isUpdate])

        let preserved = try XCTUnwrap(mergeResult.snippets.first)
        XCTAssertEqual(preserved.id, localSecret.id)
        XCTAssertEqual(preserved.title, "Overwritten")
        XCTAssertTrue(preserved.isSecret)
        XCTAssertTrue(preserved.replacementText.isEmpty)
        XCTAssertTrue(preserved.isPlainText)
        XCTAssertNil(preserved.contentFormat)
        XCTAssertTrue(preserved.imagePath.isEmpty)
        XCTAssertTrue(preserved.rtfdPath.isEmpty)
        XCTAssertTrue(preserved.aiTransform.isEmpty)
        XCTAssertFalse(preserved.isRegexTrigger)
        XCTAssertFalse(preserved.ignoreGroupAffixes)
        XCTAssertFalse(preserved.isPinned)

        // Preview uses the same mergeSnippets seam (with the source's capabilities), so its
        // status for the secret match is the one a commit would produce, and no payload lands.
        let source = try writeEspanso(
            [(trigger: ":secret", replacement: "incoming")],
            named: "Vault",
            in: directory
        )
        let plan = try SnippetImporter.prepareImport(from: source)
        let importedGroupName = try XCTUnwrap(plan.groups.first?.name)
        let preview = SnippetStore.previewImport(
            plan,
            against: [SnippetGroup(name: importedGroupName, snippets: [localSecret])],
            mode: .merge
        )
        let seam = SnippetStore.mergeSnippets(
            incoming: try XCTUnwrap(plan.groups.first).snippets,
            into: [localSecret],
            capabilities: plan.mergeCapabilities(forGroupAt: 0)
        )
        XCTAssertEqual(preview.items.map(\.status), seam.statuses)
        let previewedSecret = try XCTUnwrap(seam.snippets.first)
        XCTAssertTrue(previewedSecret.isSecret)
        XCTAssertTrue(previewedSecret.replacementText.isEmpty)
    }

    func testMergeTextUpdateClearsStaleImagePathBeforeAndAfterReload() throws {
        let directory = try makeTemporaryDirectory("merge-clear-image")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeIsolatedStore(in: directory, name: "merge-clear-image")

        let localImage = SnippetModel(
            title: "Logo",
            triggerKeyword: ":logo",
            replacementText: "",
            imagePath: "stale-logo.png"
        )
        XCTAssertTrue(localImage.isImageSnippet)
        XCTAssertEqual(store.saveGroups([SnippetGroup(name: "Brand", snippets: [localImage])]), .saved)

        let incomingText = SnippetModel(
            title: "Logo",
            triggerKeyword: ":logo",
            replacementText: "DevType",
            isPlainText: true,
            imagePath: ""
        )
        let summary = store.importGroups([SnippetGroup(name: "Brand", snippets: [incomingText])], mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsUpdated, 1)
        XCTAssertEqual(store.backups.entries().first?.kind, .preMergeImport)

        let immediate = try XCTUnwrap(store.loadSnippetGroups().flatMap(\.snippets).first { $0.triggerKeyword == ":logo" })
        XCTAssertEqual(immediate.replacementText, "DevType")
        XCTAssertTrue(immediate.imagePath.isEmpty)
        XCTAssertFalse(immediate.isImageSnippet)

        let reloadedStore = makeIsolatedStore(in: directory, name: "merge-clear-image")
        let reloaded = try XCTUnwrap(reloadedStore.loadSnippetGroups().flatMap(\.snippets).first { $0.triggerKeyword == ":logo" })
        XCTAssertEqual(reloaded.replacementText, "DevType")
        XCTAssertTrue(reloaded.imagePath.isEmpty)
        XCTAssertFalse(reloaded.isImageSnippet)
    }

    func testMergeTextMarkdownOrPackagelessRTFDClearsStaleRTFDPathAndAllowsOrphanCollection() throws {
        let directory = try makeTemporaryDirectory("merge-clear-rtfd")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = makeIsolatedStore(in: directory, name: "merge-clear-rtfd")
        let rtfdDir = directory.appendingPathComponent("RichText", isDirectory: true)
        try FileManager.default.createDirectory(at: rtfdDir, withIntermediateDirectories: true)
        let richTextStore = RichTextDocumentStore(directory: rtfdDir)

        let plainTargetPath = try richTextStore.save(attributedString: NSAttributedString(string: "Rich 1"))
        let markdownTargetPath = try richTextStore.save(attributedString: NSAttributedString(string: "Rich 2"))
        let packagelessTargetPath = try richTextStore.save(attributedString: NSAttributedString(string: "Rich 3"))

        let localGroup = SnippetGroup(name: "Docs", snippets: [
            SnippetModel(
                title: "Doc 1",
                triggerKeyword: ":doc1",
                replacementText: "Rich 1",
                isPlainText: false,
                contentFormat: .rtfd,
                rtfdPath: plainTargetPath
            ),
            SnippetModel(
                title: "Doc 2",
                triggerKeyword: ":doc2",
                replacementText: "Rich 2",
                isPlainText: false,
                contentFormat: .rtfd,
                rtfdPath: markdownTargetPath
            ),
            SnippetModel(
                title: "Doc 3",
                triggerKeyword: ":doc3",
                replacementText: "Rich 3",
                isPlainText: false,
                contentFormat: .rtfd,
                rtfdPath: packagelessTargetPath
            )
        ])
        XCTAssertEqual(store.saveGroups([localGroup]), .saved)

        let incomingGroup = SnippetGroup(name: "Docs", snippets: [
            SnippetModel(
                title: "Doc 1",
                triggerKeyword: ":doc1",
                replacementText: "Plain replacement",
                isPlainText: true,
                contentFormat: nil,
                rtfdPath: ""
            ),
            SnippetModel(
                title: "Doc 2",
                triggerKeyword: ":doc2",
                replacementText: "**Markdown replacement**",
                isPlainText: false,
                contentFormat: .markdown,
                rtfdPath: ""
            ),
            SnippetModel(
                title: "Doc 3",
                triggerKeyword: ":doc3",
                replacementText: "Packageless fallback",
                isPlainText: false,
                contentFormat: .rtfd,
                rtfdPath: ""
            )
        ])

        let summary = store.importGroups([incomingGroup], mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsUpdated, 3)
        XCTAssertEqual(store.backups.entries().first?.kind, .preMergeImport)

        // Reload from disk to verify neither encode(to:) nor init(from:) revives stale RTFD state.
        let reloadedStore = makeIsolatedStore(in: directory, name: "merge-clear-rtfd")
        let reloadedSnippets = reloadedStore.loadSnippetGroups().flatMap(\.snippets)

        let doc1 = try XCTUnwrap(reloadedSnippets.first { $0.triggerKeyword == ":doc1" })
        XCTAssertEqual(doc1.replacementText, "Plain replacement")
        XCTAssertTrue(doc1.isPlainText)
        XCTAssertTrue(doc1.rtfdPath.isEmpty)
        XCTAssertFalse(doc1.isRTFDFormatted)

        let doc2 = try XCTUnwrap(reloadedSnippets.first { $0.triggerKeyword == ":doc2" })
        XCTAssertEqual(doc2.replacementText, "**Markdown replacement**")
        XCTAssertEqual(doc2.contentFormat, .markdown)
        XCTAssertTrue(doc2.isMarkdownFormatted)
        XCTAssertTrue(doc2.rtfdPath.isEmpty)
        XCTAssertFalse(doc2.isRTFDFormatted)

        let doc3 = try XCTUnwrap(reloadedSnippets.first { $0.triggerKeyword == ":doc3" })
        XCTAssertEqual(doc3.replacementText, "Packageless fallback")
        XCTAssertNil(doc3.contentFormat)
        XCTAssertTrue(doc3.rtfdPath.isEmpty)
        XCTAssertFalse(doc3.isRTFDFormatted)

        let allOldPaths = Set([plainTargetPath, markdownTargetPath, packagelessTargetPath])

        // While preMergeImport backup exists, none of the old packages are live, and all are protected by backup.
        let whileBackedUp = reloadedStore.collectOrphanedRTFDPackagesChecked(dryRun: true, richTextStore: richTextStore)
        guard case .completed(let backedUpReport) = whileBackedUp else {
            return XCTFail("Expected completed orphan check, got \(whileBackedUp)")
        }
        XCTAssertTrue(backedUpReport.removed.isEmpty)
        XCTAssertEqual(Set(backedUpReport.protectedByBackups), allOldPaths)

        // Once backups expire/are removed, orphan collection treats all three old packages as removable.
        for entry in reloadedStore.backups.entries() {
            try FileManager.default.removeItem(at: entry.url)
        }
        let afterBackupExpiry = reloadedStore.collectOrphanedRTFDPackagesChecked(dryRun: true, richTextStore: richTextStore)
        guard case .completed(let expiredReport) = afterBackupExpiry else {
            return XCTFail("Expected completed orphan check after backup removal, got \(afterBackupExpiry)")
        }
        XCTAssertEqual(Set(expiredReport.removed), allOldPaths)
        XCTAssertTrue(expiredReport.protectedByBackups.isEmpty)
    }
}

