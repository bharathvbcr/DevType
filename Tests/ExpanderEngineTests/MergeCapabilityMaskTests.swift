import Foundation
import XCTest
@testable import ExpanderEngine

final class MergeCapabilityMaskTests: XCTestCase {

    // MARK: - Helpers

    private func makeTempDir(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeMergeMask-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeStore(in directory: URL, name: String) -> SnippetStore {
        SnippetStore(fileURL: directory.appendingPathComponent("\(name)-snippets.json"))
    }

    private func writeDevTypePackage(
        groups: [SnippetGroup],
        named name: String,
        in directory: URL
    ) throws -> URL {
        let packageURL = directory.appendingPathComponent("\(name).devtype", isDirectory: true)
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(SnippetDocument(groups: groups))
        try data.write(to: LibraryPackage.snippetsFileURL(in: packageURL), options: .atomic)
        return packageURL
    }

    private func writeDevTypeArchive(
        groups: [SnippetGroup],
        named name: String,
        in directory: URL
    ) throws -> URL {
        let imageStore = ImageAttachmentStore(
            directory: directory.appendingPathComponent("\(name)-export-images", isDirectory: true)
        )
        let archiveData = try SnippetExporter.devTypeArchiveData(
            from: groups,
            options: SnippetExporter.Options(imageStore: imageStore)
        )
        let archiveURL = directory.appendingPathComponent("\(name).devtypelib")
        try archiveData.write(to: archiveURL, options: .atomic)
        return archiveURL
    }

    private func writeDevTypeJSON(
        groups: [SnippetGroup],
        named name: String,
        in directory: URL
    ) throws -> URL {
        let jsonURL = directory.appendingPathComponent("\(name).json")
        let data = try JSONEncoder().encode(SnippetDocument(groups: groups))
        try data.write(to: jsonURL, options: .atomic)
        return jsonURL
    }

    private func writeCSV(
        rows: [(group: String, title: String, trigger: String, replacement: String)],
        named name: String,
        in directory: URL
    ) throws -> URL {
        var lines = ["group,title,trigger,replacement"]
        for row in rows {
            lines.append("\(row.group),\(row.title),\(row.trigger),\(row.replacement)")
        }
        let csvURL = directory.appendingPathComponent("\(name).csv")
        try (lines.joined(separator: "\n") + "\n").write(to: csvURL, atomically: true, encoding: .utf8)
        return csvURL
    }

    // MARK: - Capability Mapping

    func testSourceKindCapabilityMasksMatchFormatAuthoritativeness() {
        XCTAssertEqual(SnippetImporter.SourceKind.devTypePackage.mergeFieldCapabilities, .allNative)
        XCTAssertEqual(
            SnippetImporter.SourceKind.devTypeArchive.mergeFieldCapabilities,
            [.pinned, .regexTrigger, .parameterizedTrigger, .ignoreGroupAffixes, .imageAttachments]
        )
        XCTAssertEqual(
            SnippetImporter.SourceKind.devTypeJSON.mergeFieldCapabilities,
            [.regexTrigger, .parameterizedTrigger]
        )
        XCTAssertEqual(
            SnippetImporter.SourceKind.espanso.mergeFieldCapabilities,
            [.regexTrigger, .parameterizedTrigger, .imageAttachments]
        )
        XCTAssertEqual(
            SnippetImporter.SourceKind.textExpander.mergeFieldCapabilities,
            [.imageAttachments, .rtfdAttachments]
        )
        XCTAssertEqual(
            SnippetImporter.SourceKind.aText.mergeFieldCapabilities,
            [.imageAttachments, .rtfdAttachments]
        )
        XCTAssertEqual(SnippetImporter.SourceKind.typinator.mergeFieldCapabilities, [])
        XCTAssertEqual(SnippetImporter.SourceKind.raycastJSON.mergeFieldCapabilities, [])
        XCTAssertEqual(SnippetImporter.SourceKind.csv.mergeFieldCapabilities, [])
        XCTAssertEqual(SnippetImporter.SourceKind.alfred.mergeFieldCapabilities, [])
        XCTAssertEqual(SnippetImporter.SourceKind.macOSTextReplacement.mergeFieldCapabilities, [])
        XCTAssertEqual(SnippetImporter.SourceKind.batch.mergeFieldCapabilities, [])
    }

    // MARK: - Native DevType Package & Archive Flag Updates

    func testDevTypePackageMergeAppliesFlagUpdatesInBothDirectionsAndCountsFlagOnlyChanges() throws {
        let dir = try makeTempDir("package-flags")
        defer { try? FileManager.default.removeItem(at: dir) }

        let baselineSnippets = [
            SnippetModel(
                title: "Pin Toggle",
                triggerKeyword: ":pin",
                replacementText: "body",
                isPinned: false,
                ignoreGroupAffixes: false
            ),
            SnippetModel(
                title: "Regex Toggle",
                triggerKeyword: ":rx([0-9]+)",
                replacementText: "rx body",
                isRegexTrigger: false
            ),
            SnippetModel(
                title: "Param Toggle",
                triggerKeyword: ":pr{num:digits}",
                replacementText: "pr body",
                isParameterizedTrigger: false
            )
        ]
        let existing = [SnippetGroup(name: "Native", snippets: baselineSnippets)]
        let store = makeStore(in: dir, name: "package-flags")
        XCTAssertEqual(store.saveGroups(existing), .saved)

        // 1. False -> True flag-only update via DevType package
        let enableSnippets = [
            SnippetModel(
                title: "Pin Toggle",
                triggerKeyword: ":pin",
                replacementText: "body",
                isPinned: true,
                ignoreGroupAffixes: true
            ),
            SnippetModel(
                title: "Regex Toggle",
                triggerKeyword: ":rx([0-9]+)",
                replacementText: "rx body",
                isRegexTrigger: true
            ),
            SnippetModel(
                title: "Param Toggle",
                triggerKeyword: ":pr{num:digits}",
                replacementText: "pr body",
                isParameterizedTrigger: true
            )
        ]
        let enablePkg = try writeDevTypePackage(
            groups: [SnippetGroup(name: "Native", snippets: enableSnippets)],
            named: "enable",
            in: dir
        )
        let enablePlan = try SnippetImporter.prepareImport(from: enablePkg)
        XCTAssertEqual(enablePlan.kind, .devTypePackage)
        XCTAssertEqual(enablePlan.groupCapabilities, [.allNative])

        let enablePreview = store.previewImport(enablePlan, mode: .merge)
        XCTAssertEqual(enablePreview.updateCount, 3)
        XCTAssertEqual(enablePreview.skippedCount, 0)

        let (_, enableSummary) = store.commitImport(enablePlan, mode: .merge)
        XCTAssertEqual(enableSummary.outcome, .saved)
        XCTAssertEqual(enableSummary.snippetsUpdated, 3)
        XCTAssertEqual(enableSummary.snippetsUnchanged, 0)

        let afterEnable = Dictionary(
            uniqueKeysWithValues: store.loadGroups().flatMap(\.snippets).map { ($0.triggerKeyword, $0) }
        )
        XCTAssertEqual(afterEnable[":pin"]?.isPinned, true)
        XCTAssertEqual(afterEnable[":pin"]?.ignoreGroupAffixes, true)
        XCTAssertEqual(afterEnable[":rx([0-9]+)"]?.isRegexTrigger, true)
        XCTAssertEqual(afterEnable[":pr{num:digits}"]?.isParameterizedTrigger, true)

        // 2. True -> False flag-only update via DevType package
        let disablePkg = try writeDevTypePackage(
            groups: [SnippetGroup(name: "Native", snippets: baselineSnippets)],
            named: "disable",
            in: dir
        )
        let disablePlan = try SnippetImporter.prepareImport(from: disablePkg)
        let disablePreview = store.previewImport(disablePlan, mode: .merge)
        XCTAssertEqual(disablePreview.updateCount, 3)
        XCTAssertEqual(disablePreview.skippedCount, 0)

        let (_, disableSummary) = store.commitImport(disablePlan, mode: .merge)
        XCTAssertEqual(disableSummary.outcome, .saved)
        XCTAssertEqual(disableSummary.snippetsUpdated, 3)
        XCTAssertEqual(disableSummary.snippetsUnchanged, 0)

        let afterDisable = Dictionary(
            uniqueKeysWithValues: store.loadGroups().flatMap(\.snippets).map { ($0.triggerKeyword, $0) }
        )
        XCTAssertEqual(afterDisable[":pin"]?.isPinned, false)
        XCTAssertEqual(afterDisable[":pin"]?.ignoreGroupAffixes, false)
        XCTAssertEqual(afterDisable[":rx([0-9]+)"]?.isRegexTrigger, false)
        XCTAssertEqual(afterDisable[":pr{num:digits}"]?.isParameterizedTrigger, false)
    }

    func testDevTypeArchiveMergeAppliesFlagUpdatesInBothDirections() throws {
        let dir = try makeTempDir("archive-flags")
        defer { try? FileManager.default.removeItem(at: dir) }

        let local = SnippetModel(
            title: "Pinned Regex",
            triggerKeyword: ":arx([a-z]+)",
            replacementText: "same body",
            isRegexTrigger: true,
            isPinned: true,
            ignoreGroupAffixes: true
        )
        let store = makeStore(in: dir, name: "archive-flags")
        XCTAssertEqual(store.saveGroups([SnippetGroup(name: "ArchiveGroup", snippets: [local])]), .saved)

        let incoming = SnippetModel(
            title: "Pinned Regex",
            triggerKeyword: ":arx([a-z]+)",
            replacementText: "same body",
            isRegexTrigger: false,
            isParameterizedTrigger: true,
            isPinned: false,
            ignoreGroupAffixes: false
        )
        let archiveURL = try writeDevTypeArchive(
            groups: [SnippetGroup(name: "ArchiveGroup", snippets: [incoming])],
            named: "flags",
            in: dir
        )
        let plan = try SnippetImporter.prepareImport(from: archiveURL)
        XCTAssertEqual(plan.kind, .devTypeArchive)

        let preview = store.previewImport(plan, mode: .merge)
        XCTAssertEqual(preview.updateCount, 1)
        XCTAssertEqual(preview.skippedCount, 0)

        let (_, summary) = store.commitImport(plan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsUpdated, 1)

        let merged = try XCTUnwrap(store.loadGroups().flatMap(\.snippets).first)
        XCTAssertFalse(merged.isPinned)
        XCTAssertFalse(merged.isRegexTrigger)
        XCTAssertTrue(merged.isParameterizedTrigger)
        XCTAssertFalse(merged.ignoreGroupAffixes)
    }

    // MARK: - Lossy Format Preservation

    func testCSVAndLooseJSONMergePreservesLocalPinnedAndIgnoreGroupAffixes() throws {
        let dir = try makeTempDir("lossy-flags")
        defer { try? FileManager.default.removeItem(at: dir) }

        let local = SnippetModel(
            title: "Custom",
            triggerKeyword: ":cust",
            replacementText: "old text",
            isPinned: true,
            ignoreGroupAffixes: true
        )
        let store = makeStore(in: dir, name: "lossy-flags")
        XCTAssertEqual(store.saveGroups([SnippetGroup(name: "Shared", snippets: [local])]), .saved)

        // 1. CSV update: updates replacementText while preserving local isPinned and ignoreGroupAffixes
        let csvURL = try writeCSV(
            rows: [(group: "Shared", title: "Custom", trigger: ":cust", replacement: "csv text")],
            named: "update",
            in: dir
        )
        let csvPlan = try SnippetImporter.prepareImport(from: csvURL)
        XCTAssertEqual(csvPlan.kind, .csv)

        let csvPreview = store.previewImport(csvPlan, mode: .merge)
        XCTAssertEqual(csvPreview.updateCount, 1)
        let (_, csvSummary) = store.commitImport(csvPlan, mode: .merge)
        XCTAssertEqual(csvSummary.outcome, .saved)
        XCTAssertEqual(csvSummary.snippetsUpdated, 1)

        let afterCSV = try XCTUnwrap(store.loadGroups().flatMap(\.snippets).first)
        XCTAssertEqual(afterCSV.replacementText, "csv text")
        XCTAssertTrue(afterCSV.isPinned)
        XCTAssertTrue(afterCSV.ignoreGroupAffixes)

        // 2. Identical CSV re-import is unchanged in both preview and commit
        let repeatPreview = store.previewImport(csvPlan, mode: .merge)
        XCTAssertEqual(repeatPreview.updateCount, 0)
        XCTAssertEqual(repeatPreview.skippedCount, 1)
        let (_, repeatSummary) = store.commitImport(csvPlan, mode: .merge)
        XCTAssertEqual(repeatSummary.snippetsUpdated, 0)
        XCTAssertEqual(repeatSummary.snippetsUnchanged, 1)

        // 3. Loose DevType JSON update: updates replacementText while preserving local isPinned and ignoreGroupAffixes
        let jsonIncoming = SnippetModel(
            title: "Custom",
            triggerKeyword: ":cust",
            replacementText: "json text",
            isPinned: false,
            ignoreGroupAffixes: false
        )
        let jsonURL = try writeDevTypeJSON(
            groups: [SnippetGroup(name: "Shared", snippets: [jsonIncoming])],
            named: "loose",
            in: dir
        )
        let jsonPlan = try SnippetImporter.prepareImport(from: jsonURL)
        XCTAssertEqual(jsonPlan.kind, .devTypeJSON)

        let (_, jsonSummary) = store.commitImport(jsonPlan, mode: .merge)
        XCTAssertEqual(jsonSummary.outcome, .saved)
        XCTAssertEqual(jsonSummary.snippetsUpdated, 1)

        let afterJSON = try XCTUnwrap(store.loadGroups().flatMap(\.snippets).first)
        XCTAssertEqual(afterJSON.replacementText, "json text")
        XCTAssertTrue(afterJSON.isPinned)
        XCTAssertTrue(afterJSON.ignoreGroupAffixes)
    }

    // MARK: - Stale Attachment Clearing & Orphan RTFD Cleanup

    func testTextUpdateFromAnyFormatClearsStaleImagePathAndRTFDPathAndAllowsOrphanRTFDCleanup() throws {
        let dir = try makeTempDir("clear-attachments")
        defer { try? FileManager.default.removeItem(at: dir) }

        let rtfdStore = RichTextDocumentStore(
            directory: dir.appendingPathComponent("RichText", isDirectory: true)
        )
        let attributed = NSAttributedString(string: "Rich body")
        let savedRTFDPath = try rtfdStore.save(attributedString: attributed)
        XCTAssertTrue(rtfdStore.packageExists(path: savedRTFDPath))

        let localImage = SnippetModel(
            title: "Image Snippet",
            triggerKeyword: ":img",
            replacementText: "",
            imagePath: "stale-image.png",
            isPinned: true
        )
        let localRTFD = SnippetModel(
            title: "RTFD Snippet",
            triggerKeyword: ":rich",
            replacementText: "Rich body",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: savedRTFDPath,
            ignoreGroupAffixes: true
        )
        let store = makeStore(in: dir, name: "clear-attachments")
        XCTAssertEqual(
            store.saveGroups([SnippetGroup(name: "Media", snippets: [localImage, localRTFD])]),
            .saved
        )

        // Merge plain-text updates from a lossy CSV
        let csvURL = try writeCSV(
            rows: [
                (group: "Media", title: "Image Snippet", trigger: ":img", replacement: "now plain text"),
                (group: "Media", title: "RTFD Snippet", trigger: ":rich", replacement: "updated plain text")
            ],
            named: "text-updates",
            in: dir
        )
        let plan = try SnippetImporter.prepareImport(from: csvURL)
        let (_, summary) = store.commitImport(plan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsUpdated, 2)

        let mergedByTrigger = Dictionary(
            uniqueKeysWithValues: store.loadGroups().flatMap(\.snippets).map { ($0.triggerKeyword, $0) }
        )
        let updatedImage = try XCTUnwrap(mergedByTrigger[":img"])
        XCTAssertEqual(updatedImage.replacementText, "now plain text")
        XCTAssertEqual(updatedImage.imagePath, "")
        XCTAssertFalse(updatedImage.isImageSnippet)
        XCTAssertTrue(updatedImage.isPinned)

        let updatedRTFD = try XCTUnwrap(mergedByTrigger[":rich"])
        XCTAssertEqual(updatedRTFD.replacementText, "updated plain text")
        XCTAssertEqual(updatedRTFD.rtfdPath, "")
        XCTAssertNotEqual(updatedRTFD.contentFormat, .rtfd)
        XCTAssertFalse(updatedRTFD.isRTFDFormatted)
        XCTAssertTrue(updatedRTFD.ignoreGroupAffixes)

        // Re-encoding and decoding must not re-promote the snippet to `.rtfd`.
        let roundTripped = try JSONDecoder().decode(SnippetModel.self, from: JSONEncoder().encode(updatedRTFD))
        XCTAssertEqual(roundTripped.rtfdPath, "")
        XCTAssertNotEqual(roundTripped.contentFormat, .rtfd)

        // Simulate backup expiration so orphan RTFD cleanup sees the replaced package as unreferenced.
        if FileManager.default.fileExists(atPath: store.backups.directory.path) {
            try FileManager.default.removeItem(at: store.backups.directory)
        }
        let cleanup = store.collectOrphanedRTFDPackagesChecked(dryRun: false, richTextStore: rtfdStore)
        guard case .completed(let report) = cleanup else {
            return XCTFail("Expected completed orphan RTFD cleanup, got \(cleanup)")
        }
        XCTAssertEqual(report.removed, [savedRTFDPath])
        XCTAssertFalse(rtfdStore.packageExists(path: savedRTFDPath))
    }

    // MARK: - Batch Import Per-Group Provenance

    func testBatchImportCombiningDevTypePackageAndCSVAppliesPerGroupCapabilitiesInPreviewAndCommit() throws {
        let dir = try makeTempDir("batch-capabilities")
        defer { try? FileManager.default.removeItem(at: dir) }

        let existing = [
            SnippetGroup(name: "NativeGroup", snippets: [
                SnippetModel(
                    title: "Native Item",
                    triggerKeyword: ":nat",
                    replacementText: "same",
                    isPinned: true,
                    ignoreGroupAffixes: true
                )
            ]),
            SnippetGroup(name: "CSVGroup", snippets: [
                SnippetModel(
                    title: "CSV Item",
                    triggerKeyword: ":csv",
                    replacementText: "same",
                    isPinned: true,
                    ignoreGroupAffixes: true
                )
            ])
        ]
        let store = makeStore(in: dir, name: "batch-capabilities")
        XCTAssertEqual(store.saveGroups(existing), .saved)

        let packageURL = try writeDevTypePackage(
            groups: [
                SnippetGroup(name: "NativeGroup", snippets: [
                    SnippetModel(
                        title: "Native Item",
                        triggerKeyword: ":nat",
                        replacementText: "same",
                        isPinned: false,
                        ignoreGroupAffixes: false
                    )
                ])
            ],
            named: "native-part",
            in: dir
        )
        let csvURL = try writeCSV(
            rows: [
                (group: "CSVGroup", title: "CSV Item", trigger: ":csv", replacement: "same")
            ],
            named: "csv-part",
            in: dir
        )

        let batchPlan = try SnippetImporter.prepareImport(from: [packageURL, csvURL])
        XCTAssertEqual(batchPlan.kind, .batch)
        XCTAssertEqual(batchPlan.groupCapabilities, [.allNative, []])

        // Preview and commit must agree: NativeGroup updates flags (1 update),
        // while CSVGroup preserves local flags with identical text (1 skipped/unchanged).
        let preview = store.previewImport(batchPlan, mode: .merge)
        XCTAssertEqual(preview.updateCount, 1)
        XCTAssertEqual(preview.skippedCount, 1)
        XCTAssertEqual(preview.items.first(where: { $0.groupName == "NativeGroup" })?.status, .isUpdate)
        XCTAssertEqual(preview.items.first(where: { $0.groupName == "CSVGroup" })?.status, .isSkipped)

        let (_, summary) = store.commitImport(batchPlan, mode: .merge)
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsUpdated, 1)
        XCTAssertEqual(summary.snippetsUnchanged, 1)

        let committed = Dictionary(
            uniqueKeysWithValues: store.loadGroups().flatMap(\.snippets).map { ($0.triggerKeyword, $0) }
        )
        XCTAssertEqual(committed[":nat"]?.isPinned, false)
        XCTAssertEqual(committed[":nat"]?.ignoreGroupAffixes, false)
        XCTAssertEqual(committed[":csv"]?.isPinned, true)
        XCTAssertEqual(committed[":csv"]?.ignoreGroupAffixes, true)

        // Excluding the first group via applyingRemediations must keep CSVGroup's empty capability mask aligned.
        let nativeSnippetID = try XCTUnwrap(batchPlan.groups.first?.snippets.first?.id)
        let remediated = batchPlan.applyingRemediations(excludedSnippetIDs: [nativeSnippetID])
        XCTAssertEqual(remediated.groups.map(\.name), ["CSVGroup"])
        XCTAssertEqual(remediated.groupCapabilities, [[]])
    }

    // MARK: - Direct importGroups Default Capabilities & Secret Preservation

    func testDirectImportGroupsDefaultsToAllNativeAndPreservesLocalSecret() throws {
        let dir = try makeTempDir("direct-import")
        defer { try? FileManager.default.removeItem(at: dir) }

        let localNormal = SnippetModel(
            title: "Normal",
            triggerKeyword: ":norm",
            replacementText: "body",
            isPinned: false,
            ignoreGroupAffixes: false
        )
        let localSecret = SnippetModel(
            title: "API Key",
            triggerKeyword: ":secret",
            replacementText: "",
            isSecret: true,
            isPinned: false
        )
        // A saved secret moves out of its group into the store's secret projection, so a store
        // round trip can never put one in front of the merge; the secret half of this test drives
        // the same `mergeSnippets` seam with the `.allNative` default `importGroups` uses.
        let store = makeStore(in: dir, name: "direct-import")
        XCTAssertEqual(
            store.saveGroups([SnippetGroup(name: "Direct", snippets: [localNormal])]),
            .saved
        )

        let incomingNormal = SnippetModel(
            title: "Normal",
            triggerKeyword: ":norm",
            replacementText: "body",
            isPinned: true,
            ignoreGroupAffixes: true
        )
        let incomingOverSecret = SnippetModel(
            title: "API Key",
            triggerKeyword: ":secret",
            replacementText: "should-never-overwrite-secret",
            imagePath: "evil.png",
            isRegexTrigger: true,
            isSecret: false,
            isPinned: true,
            ignoreGroupAffixes: true
        )

        let summary = store.importGroups(
            [SnippetGroup(name: "Direct", snippets: [incomingNormal])],
            mode: .merge
        )
        XCTAssertEqual(summary.outcome, .saved)
        XCTAssertEqual(summary.snippetsUpdated, 1)

        let byTrigger = Dictionary(
            uniqueKeysWithValues: store.loadGroups().flatMap(\.snippets).map { ($0.triggerKeyword, $0) }
        )
        XCTAssertEqual(byTrigger[":norm"]?.isPinned, true)
        XCTAssertEqual(byTrigger[":norm"]?.ignoreGroupAffixes, true)

        let secretMerge = SnippetStore.mergeSnippets(incoming: [incomingOverSecret], into: [localSecret])
        XCTAssertEqual(secretMerge.updated, 1)
        let secret = try XCTUnwrap(secretMerge.snippets.first)
        XCTAssertTrue(secret.isSecret)
        XCTAssertEqual(secret.replacementText, "")
        XCTAssertEqual(secret.imagePath, "")
        XCTAssertFalse(secret.isRegexTrigger)
        XCTAssertFalse(secret.ignoreGroupAffixes)
        XCTAssertTrue(secret.isPinned)
    }
}
