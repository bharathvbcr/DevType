import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class BulkFindReplaceTests: XCTestCase {
    private func makeStore(groups: [SnippetGroup]) throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BulkFindReplaceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "BulkFindReplaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }
        let store = SnippetStore(
            location: SnippetStore.Location(fileURL: file, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: dir
        )
        let outcome = store.saveGroups(groups)
        XCTAssertTrue(outcome.didSave)
        return store
    }

    private func makeTempRTFDStore() throws -> RichTextDocumentStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("BulkFindReplaceRTFD-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return RichTextDocumentStore(directory: dir)
    }

    private func makePNGData(width: Int = 8, height: Int = 8, color: NSColor = .systemBlue) throws -> Data {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "BulkFindReplaceTests", code: 1)
        }
        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = context
            color.setFill()
            NSRect(x: 0, y: 0, width: width, height: height).fill()
            context.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func waitForCondition(
        timeout: TimeInterval = 5,
        _ predicate: () -> Bool
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return predicate()
    }

    // MARK: - BulkFindReplacePlan

    func testPlanPreviewsPlainMarkdownAndMaterializedRTFDWhileSkippingUnsafeKinds() {
        let plain = SnippetModel(
            title: "Plain",
            triggerKeyword: ";p",
            replacementText: "https://oldcorp.com/docs",
            isPlainText: true
        )
        let markdown = SnippetModel(
            title: "Markdown",
            triggerKeyword: ";m",
            replacementText: "[Docs](https://oldcorp.com/md)",
            isPlainText: false,
            contentFormat: .markdown
        )
        let rtfd = SnippetModel(
            title: "Signature",
            triggerKeyword: ";sig",
            replacementText: "Best from oldcorp.com",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "sig.rtfd"
        )
        let evictedRTFD = SnippetModel(
            title: "Evicted Signature",
            triggerKeyword: ";ev",
            replacementText: "oldcorp.com",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "evicted.rtfd"
        )
        let secret = SnippetModel(
            title: "API Key",
            triggerKeyword: ";sec",
            replacementText: "",
            isSecret: true
        )
        let image = SnippetModel(
            title: "Logo",
            triggerKeyword: ";img",
            replacementText: "",
            imagePath: "logo.png"
        )
        let aiTransform = SnippetModel(
            title: "Proofread",
            triggerKeyword: ";ai",
            replacementText: "oldcorp.com",
            aiTransform: "proofread"
        )

        let rtfdDoc = NSAttributedString(
            string: "Regards, oldcorp.com team",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 14)]
        )
        let plan = BulkFindReplacePlan.make(
            snippets: [plain, markdown, rtfd, evictedRTFD, secret, image, aiTransform],
            query: RTFDBulkReplacer.Query(find: "oldcorp.com", replace: "newcorp.com"),
            rtfdStates: [
                "sig.rtfd": .loaded(rtfdDoc),
                "evicted.rtfd": .evicted
            ]
        )

        XCTAssertTrue(plan.canApply)
        XCTAssertEqual(plan.matchedCount, 3)
        XCTAssertEqual(plan.matchedRTFDCount, 1)
        XCTAssertEqual(plan.totalReplacements, 3)
        XCTAssertEqual(plan.skippedCount, 4)
        XCTAssertEqual(plan.evictedRTFDCount, 1)
        XCTAssertNil(plan.regexError)
        XCTAssertEqual(plan.matchedSnippets.map(\.id), [plain.id, markdown.id, rtfd.id])

        XCTAssertEqual(plan.rows[3].state, .skipped(.evictedRTFD))
        XCTAssertEqual(plan.rows[4].state, .skipped(.secret))
        XCTAssertEqual(plan.rows[5].state, .skipped(.image))
        XCTAssertEqual(plan.rows[6].state, .skipped(.aiTransform))
    }

    func testPlanReportsInvalidRegexAndDisablesApply() {
        let plain = SnippetModel(
            title: "Plain",
            triggerKeyword: ";p",
            replacementText: "oldcorp.com"
        )
        let plan = BulkFindReplacePlan.make(
            snippets: [plain],
            query: RTFDBulkReplacer.Query(find: "([unclosed", replace: "x", useRegex: true),
            rtfdStates: [:]
        )

        XCTAssertFalse(plan.canApply)
        XCTAssertNotNil(plan.regexError)
        XCTAssertEqual(plan.matchedCount, 0)
    }

    // MARK: - BulkFindReplaceController UI & Evicted Prefetch

    func testControllerPrefetchesEvictedRTFDAndTogglesRTFDUndoWarning() throws {
        _ = NSApplication.shared

        let plain = SnippetModel(
            title: "Plain",
            triggerKeyword: ";p",
            replacementText: "Visit oldcorp.com"
        )
        let rtfd = SnippetModel(
            title: "Rich",
            triggerKeyword: ";r",
            replacementText: "Rich oldcorp.com",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "rich.rtfd"
        )
        let evicted = SnippetModel(
            title: "Cloud Rich",
            triggerKeyword: ";c",
            replacementText: "Cloud oldcorp.com",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: "cloud.rtfd"
        )

        var prefetchedPaths: Set<String> = []
        let access = BulkFindReplaceRTFDAccess(
            isPackageEvicted: { $0 == "cloud.rtfd" },
            loadAttributedString: { path in
                guard path == "rich.rtfd" else { return nil }
                return NSAttributedString(string: "Rich oldcorp.com")
            },
            prefetchPackages: { paths in
                prefetchedPaths.formUnion(paths)
            },
            saveAttributedString: { _ in "saved.rtfd" },
            deletePackage: { _ in true }
        )

        let scopeInput = BulkFindReplaceScopeInput(
            selectedSnippets: [plain],
            currentGroupSnippets: [plain, rtfd, evicted],
            allSnippets: [plain, rtfd, evicted],
            currentGroupName: "Work",
            defaultScope: .selectedSnippets
        )

        var confirmed: BulkFindReplaceConfirmedBatch?
        let controller = BulkFindReplaceController(
            scopeInput: scopeInput,
            rtfdAccess: access,
            loc: .shared
        ) { batch in
            confirmed = batch
        }
        _ = controller.view

        // Selected scope only has `plain` -> no RTFD warning when matching.
        controller.findField.stringValue = "oldcorp.com"
        controller.replaceField.stringValue = "newcorp.com"
        controller.refreshPreview(announce: false)
        XCTAssertTrue(controller.currentPlan.canApply)
        XCTAssertTrue(controller.rtfdUndoWarningLabel.isHidden)

        // Switch to Current Group scope -> scans rich.rtfd and prefetches cloud.rtfd.
        controller.scopeControl.selectedSegment = BulkFindReplaceScope.currentGroup.rawValue
        controller.scopeControl.sendAction(controller.scopeControl.action, to: controller.scopeControl.target)

        XCTAssertTrue(waitForCondition {
            prefetchedPaths.contains("cloud.rtfd") && controller.currentPlan.matchedRTFDCount == 1
        })
        XCTAssertEqual(controller.currentPlan.evictedRTFDCount, 1)
        XCTAssertFalse(controller.rtfdUndoWarningLabel.isHidden)
        XCTAssertFalse(controller.footerNoticeLabel.isHidden)

        controller.submitFromKeyboard()
        let batch = try XCTUnwrap(confirmed)
        XCTAssertTrue(batch.includesRTFD)
        XCTAssertEqual(batch.scope, .currentGroup)
        XCTAssertEqual(batch.targetSnippets.map(\.id), [plain.id, rtfd.id])
    }

    // MARK: - BulkFindReplaceExecutor Staging, Commit & Rollback

    func testExecutorCommitsPlainAndMarkdownBatchWithModelOnlyUndo() throws {
        let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
        let commitDate = Date(timeIntervalSince1970: 1_800_000_000)
        let plain = SnippetModel(
            title: "Plain",
            triggerKeyword: ";p",
            replacementText: "oldcorp.com",
            isPlainText: true,
            createdAt: initialDate,
            updatedAt: initialDate
        )
        let markdown = SnippetModel(
            title: "Markdown",
            triggerKeyword: ";m",
            replacementText: "[Site](https://oldcorp.com)",
            isPlainText: false,
            contentFormat: .markdown,
            createdAt: initialDate,
            updatedAt: initialDate
        )
        let store = try makeStore(groups: [SnippetGroup(name: "General", snippets: [plain, markdown])])

        let batch = BulkFindReplaceConfirmedBatch(
            query: RTFDBulkReplacer.Query(find: "oldcorp.com", replace: "newcorp.com"),
            scope: .allSnippets,
            targetSnippets: [plain, markdown],
            includesRTFD: false
        )

        let execution = BulkFindReplaceExecutor.runOnMutationQueue(
            batch: batch,
            in: store,
            now: { commitDate }
        )

        guard case .completed(let mutationResult, let committerOutcome, let hadStagedRTFD) = execution else {
            XCTFail("Expected completed execution")
            return
        }
        XCTAssertFalse(hadStagedRTFD)
        XCTAssertEqual(committerOutcome, .committed(allowsModelOnlyUndo: true, cleanupFailures: 0))
        guard case .saved = mutationResult else {
            XCTFail("Expected .saved result")
            return
        }

        let updated = store.loadGroups().flatMap(\.snippets)
        XCTAssertEqual(updated[0].replacementText, "newcorp.com")
        XCTAssertEqual(updated[0].updatedAt, commitDate)
        XCTAssertEqual(updated[1].replacementText, "[Site](https://newcorp.com)")
        XCTAssertEqual(updated[1].updatedAt, commitDate)
    }

    func testExecutorRewritesRTFDPackageUpdatesFallbackRetainsSupersededPackageAndDisablesModelOnlyUndo() throws {
        let rtfdStore = try makeTempRTFDStore()
        let pngData = try makePNGData()
        let wrapper = FileWrapper(regularFileWithContents: pngData)
        wrapper.preferredFilename = "logo.png"

        let originalDoc = NSMutableAttributedString()
        originalDoc.append(NSAttributedString(
            string: "Hello oldcorp.com ",
            attributes: [.font: NSFont.boldSystemFont(ofSize: 14)]
        ))
        originalDoc.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: wrapper)))
        originalDoc.append(NSAttributedString(string: " footer"))

        let originalPath = try rtfdStore.save(attributedString: originalDoc)
        let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
        let commitDate = Date(timeIntervalSince1970: 1_800_000_000)
        let snippet = SnippetModel(
            title: "Rich Sig",
            triggerKeyword: ";rsig",
            replacementText: RTFDRichTextCompiler.plainTextFallback(from: originalDoc),
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: originalPath,
            createdAt: initialDate,
            updatedAt: initialDate
        )
        let store = try makeStore(groups: [SnippetGroup(name: "General", snippets: [snippet])])

        let batch = BulkFindReplaceConfirmedBatch(
            query: RTFDBulkReplacer.Query(find: "oldcorp.com", replace: "newcorp.com"),
            scope: .allSnippets,
            targetSnippets: [snippet],
            includesRTFD: true
        )

        let execution = BulkFindReplaceExecutor.runOnMutationQueue(
            batch: batch,
            in: store,
            rtfdAccess: .live(store: rtfdStore),
            now: { commitDate }
        )

        guard case .completed(let mutationResult, let committerOutcome, let hadStagedRTFD) = execution else {
            XCTFail("Expected completed execution")
            return
        }
        XCTAssertTrue(hadStagedRTFD)
        XCTAssertEqual(committerOutcome, .committed(allowsModelOnlyUndo: false, cleanupFailures: 0))
        guard case .saved = mutationResult else {
            XCTFail("Expected .saved result")
            return
        }

        let updated = try XCTUnwrap(store.loadGroups().flatMap(\.snippets).first)
        XCTAssertNotEqual(updated.rtfdPath, originalPath)
        XCTAssertEqual(updated.updatedAt, commitDate)

        // Superseded package is intentionally retained on disk for rolling backups.
        XCTAssertTrue(rtfdStore.packageExists(path: originalPath))
        XCTAssertTrue(rtfdStore.packageExists(path: updated.rtfdPath))

        let reloaded = try XCTUnwrap(rtfdStore.loadAttributedString(path: updated.rtfdPath))
        XCTAssertEqual(updated.replacementText, RTFDRichTextCompiler.plainTextFallback(from: reloaded))
        XCTAssertEqual(updated.replacementText, "Hello newcorp.com  footer")
    }

    func testExecutorRollsBackStagedRTFDPackagesWhenMutationIsRejected() throws {
        let rtfdStore = try makeTempRTFDStore()
        let originalPath = try rtfdStore.save(
            attributedString: NSAttributedString(string: "Hello oldcorp.com")
        )
        let snippet = SnippetModel(
            title: "Rich Sig",
            triggerKeyword: ";rsig",
            replacementText: "Hello oldcorp.com",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: originalPath
        )
        let store = try makeStore(groups: [SnippetGroup(name: "General", snippets: [snippet])])

        var stagedPath: String?
        let baseAccess = BulkFindReplaceRTFDAccess.live(store: rtfdStore)
        let racingAccess = BulkFindReplaceRTFDAccess(
            isPackageEvicted: baseAccess.isPackageEvicted,
            loadAttributedString: baseAccess.loadAttributedString,
            prefetchPackages: baseAccess.prefetchPackages,
            saveAttributedString: { attributed in
                let saved = try baseAccess.saveAttributedString(attributed)
                stagedPath = saved
                // Simulate a concurrent edit landing after staging and before mutateGroups.
                _ = store.mutateGroups { groups in
                    groups[0].snippets[0].title = "Concurrently Edited"
                    return true
                }
                return saved
            },
            deletePackage: baseAccess.deletePackage
        )

        let batch = BulkFindReplaceConfirmedBatch(
            query: RTFDBulkReplacer.Query(find: "oldcorp.com", replace: "newcorp.com"),
            scope: .allSnippets,
            targetSnippets: [snippet],
            includesRTFD: true
        )

        let execution = BulkFindReplaceExecutor.runOnMutationQueue(
            batch: batch,
            in: store,
            rtfdAccess: racingAccess
        )

        guard case .completed(let mutationResult, let committerOutcome, let hadStagedRTFD) = execution else {
            XCTFail("Expected completed execution with rejection")
            return
        }
        XCTAssertTrue(hadStagedRTFD)
        XCTAssertEqual(committerOutcome, .stale(cleanupFailures: 0))
        guard case .rejected = mutationResult else {
            XCTFail("Expected .rejected result")
            return
        }

        let createdPath = try XCTUnwrap(stagedPath)
        XCTAssertFalse(rtfdStore.packageExists(path: createdPath), "Staged RTFD package must be deleted on rejection")
        XCTAssertTrue(rtfdStore.packageExists(path: originalPath), "Original RTFD package must remain intact")

        let persisted = try XCTUnwrap(store.loadGroups().flatMap(\.snippets).first)
        XCTAssertEqual(persisted.title, "Concurrently Edited")
        XCTAssertEqual(persisted.rtfdPath, originalPath)
    }

    func testExecutorRollsBackPreviouslyStagedPackagesWhenStagingFailsMidBatch() throws {
        let rtfdStore = try makeTempRTFDStore()
        let firstPath = try rtfdStore.save(attributedString: NSAttributedString(string: "One oldcorp.com"))
        let secondPath = try rtfdStore.save(attributedString: NSAttributedString(string: "Two oldcorp.com"))
        let first = SnippetModel(
            title: "First",
            triggerKeyword: ";one",
            replacementText: "One oldcorp.com",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: firstPath
        )
        let second = SnippetModel(
            title: "Second",
            triggerKeyword: ";two",
            replacementText: "Two oldcorp.com",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: secondPath
        )
        let store = try makeStore(groups: [SnippetGroup(name: "General", snippets: [first, second])])

        let baseAccess = BulkFindReplaceRTFDAccess.live(store: rtfdStore)
        var saveCount = 0
        var firstStagedPath: String?
        let failingAccess = BulkFindReplaceRTFDAccess(
            isPackageEvicted: baseAccess.isPackageEvicted,
            loadAttributedString: baseAccess.loadAttributedString,
            prefetchPackages: baseAccess.prefetchPackages,
            saveAttributedString: { attributed in
                saveCount += 1
                if saveCount == 1 {
                    let saved = try baseAccess.saveAttributedString(attributed)
                    firstStagedPath = saved
                    return saved
                }
                throw RichTextDocumentStore.StoreError.saveFailed("simulated-failure")
            },
            deletePackage: baseAccess.deletePackage
        )

        let batch = BulkFindReplaceConfirmedBatch(
            query: RTFDBulkReplacer.Query(find: "oldcorp.com", replace: "newcorp.com"),
            scope: .allSnippets,
            targetSnippets: [first, second],
            includesRTFD: true
        )

        let execution = BulkFindReplaceExecutor.runOnMutationQueue(
            batch: batch,
            in: store,
            rtfdAccess: failingAccess
        )

        guard case .stagingFailed(_, let cleanupFailures) = execution else {
            XCTFail("Expected .stagingFailed")
            return
        }
        XCTAssertEqual(cleanupFailures, 0)
        let rolledBackPath = try XCTUnwrap(firstStagedPath)
        XCTAssertFalse(rtfdStore.packageExists(path: rolledBackPath))
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets).map(\.rtfdPath), [firstPath, secondPath])
    }

    func testMutationCommitterDeletesStagedRTFDPackagesOnRefusal() {
        var deletedRTFD: [String] = []
        let outcome = SnippetManagerMutationCommitter.finish(
            .refused(.blockedByRemoteChange),
            stagedRTFDPaths: ["staged-1.rtfd", "staged-2.rtfd"],
            deleteImage: { _ in true },
            deleteRTFD: { path in
                deletedRTFD.append(path)
                return true
            }
        )
        XCTAssertEqual(deletedRTFD, ["staged-1.rtfd", "staged-2.rtfd"])
        XCTAssertEqual(outcome, .refused(.blockedByRemoteChange, cleanupFailures: 0))
    }
}
