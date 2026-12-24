import AppKit
import Foundation
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class SnippetEditorRTFDTests: XCTestCase {
    private final class RTFDResources {
        var events: [String] = []
        var rtfdPackages: Set<String> = []
        var stagedPath = "staged-rich.rtfd"
        var failRTFDStage = false
        var rtfdDeleteFailuresRemaining = 0
        var failImageDelete = false

        func access() -> SnippetEditResourceAccess {
            SnippetEditResourceAccess(
                importImage: { _ in .failure(.unavailable) },
                deleteImage: { [self] path in
                    events.append("image.delete:\(path)")
                    return failImageDelete ? .failure(.unavailable) : .success(())
                },
                readSecret: { _ in .missing },
                storeSecret: { _, _ in .success(()) },
                removeSecret: { _ in .success(()) },
                protectSecretFromOrphanPurge: { _ in nil },
                saveRTFD: { [self] _ in
                    events.append("rtfd.save")
                    guard !failRTFDStage else { return .failure(.unavailable) }
                    rtfdPackages.insert(stagedPath)
                    return .success(stagedPath)
                },
                deleteRTFD: { [self] path in
                    events.append("rtfd.delete:\(path)")
                    if rtfdDeleteFailuresRemaining > 0 {
                        rtfdDeleteFailuresRemaining -= 1
                        return .failure(.unavailable)
                    }
                    rtfdPackages.remove(path)
                    return .success(())
                }
            )
        }
    }

    private func makeRTFDSnippet(
        id: UUID = UUID(),
        rtfdPath: String = "",
        replacement: String = "Rich body"
    ) -> SnippetModel {
        SnippetModel(
            id: id,
            title: "Rich Example",
            triggerKeyword: ";rich",
            replacementText: replacement,
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: rtfdPath
        )
    }

    private func receipt(
        _ resources: RTFDResources,
        outcome: SnippetStore.SaveOutcome = .saved,
        rollbackOutcome: SnippetStore.SaveOutcome = .saved,
        captured: ((SnippetModel) -> Void)? = nil
    ) -> (SnippetModel, UUID?) -> SnippetEditorPersistenceReceipt {
        { candidate, _ in
            resources.events.append("library.persist")
            captured?(candidate)
            return SnippetEditorPersistenceReceipt(
                outcome: outcome,
                rollback: {
                    resources.events.append("library.rollback")
                    return rollbackOutcome
                },
                finalize: { resources.events.append("library.finalize") }
            )
        }
    }

    func testNewRTFDStagesBeforePersistenceAndCommits() {
        let resources = RTFDResources()
        let transaction = SnippetEditTransaction(resources: resources.access())
        var persisted: SnippetModel?
        let doc = NSAttributedString(string: "Styled text")

        let outcome = transaction.save(
            snippet: makeRTFDSnippet(),
            existing: nil,
            pickedImageURL: nil,
            pendingRTFDDocument: doc,
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources, captured: { persisted = $0 })
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(persisted?.rtfdPath, "staged-rich.rtfd")
        XCTAssertEqual(resources.rtfdPackages, ["staged-rich.rtfd"])
        XCTAssertEqual(resources.events, ["rtfd.save", "library.persist", "library.finalize"])
    }

    /// Contract change (integration of #415): the superseded package is kept. Rolling backups
    /// still name it, so deleting it on save made restoring a backup lose its rich text; the
    /// backup-aware orphan collector removes it once nothing references it.
    func testRTFDUpdateKeepsSupersededPackageForBackupAwareOrphanCleanup() {
        let resources = RTFDResources()
        resources.rtfdPackages = ["old-rich.rtfd"]
        resources.stagedPath = "new-rich.rtfd"
        let old = makeRTFDSnippet(rtfdPath: "old-rich.rtfd")
        let updated = makeRTFDSnippet(id: old.id, rtfdPath: "old-rich.rtfd")
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: updated,
            existing: old,
            pickedImageURL: nil,
            pendingRTFDDocument: NSAttributedString(string: "Updated"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(resources.rtfdPackages, ["old-rich.rtfd", "new-rich.rtfd"])
        XCTAssertEqual(resources.events, ["rtfd.save", "library.persist", "library.finalize"])
    }

    func testPersistenceFailureRollsBackNewlyStagedRTFDPackage() {
        let resources = RTFDResources()
        resources.rtfdPackages = ["old-rich.rtfd"]
        resources.stagedPath = "new-rich.rtfd"
        let old = makeRTFDSnippet(rtfdPath: "old-rich.rtfd")
        let updated = makeRTFDSnippet(id: old.id, rtfdPath: "old-rich.rtfd")
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: updated,
            existing: old,
            pickedImageURL: nil,
            pendingRTFDDocument: NSAttributedString(string: "Will fail persist"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources, outcome: .failed("disk refused"))
        )

        XCTAssertEqual(outcome, .failed(.persistence(.failed("disk refused"))))
        XCTAssertEqual(resources.rtfdPackages, ["old-rich.rtfd"])
        XCTAssertEqual(
            resources.events,
            ["rtfd.save", "library.persist", "rtfd.delete:new-rich.rtfd"]
        )
    }

    /// Cleanup now fails only on the resources the transaction still deletes (an old image); the
    /// rollback must still remove the newly staged package. (Before #415's integration this was
    /// driven by a failed delete of the superseded RTFD package, which is no longer deleted.)
    func testCleanupFailureRollsBackLibraryAndRemovesNewRTFDPackage() {
        let resources = RTFDResources()
        resources.rtfdPackages = []
        resources.stagedPath = "new-rich.rtfd"
        resources.failImageDelete = true
        var old = makeRTFDSnippet()
        old.contentFormat = .plainText
        old.imagePath = "old-image.png"
        let updated = makeRTFDSnippet(id: old.id)
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: updated,
            existing: old,
            pickedImageURL: nil,
            pendingRTFDDocument: NSAttributedString(string: "Will fail cleanup"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .failed(.commitCleanup))
        XCTAssertEqual(resources.rtfdPackages, [])
        XCTAssertEqual(
            resources.events,
            [
                "rtfd.save",
                "library.persist",
                "image.delete:old-image.png",
                "library.rollback",
                "rtfd.delete:new-rich.rtfd"
            ]
        )
    }

    func testRTFDStagingFailureAbortsBeforeLibraryPersistence() {
        let resources = RTFDResources()
        resources.failRTFDStage = true
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: makeRTFDSnippet(),
            existing: nil,
            pickedImageURL: nil,
            pendingRTFDDocument: NSAttributedString(string: "Blocked"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .failed(.rtfdStaging))
        XCTAssertEqual(resources.events, ["rtfd.save"])
    }

    /// Contract change (integration of #415): the old package outlives the switch so a rolling
    /// backup that names it can still restore the rich text; orphan collection removes it later.
    func testSwitchingFromRTFDToPlainTextLeavesOldPackageForOrphanCleanup() {
        let resources = RTFDResources()
        resources.rtfdPackages = ["old-rich.rtfd"]
        let old = makeRTFDSnippet(rtfdPath: "old-rich.rtfd")
        let plain = SnippetModel(
            id: old.id,
            title: old.title,
            triggerKeyword: old.triggerKeyword,
            replacementText: "Plain now",
            isPlainText: true,
            contentFormat: .plainText,
            rtfdPath: ""
        )
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: plain,
            existing: old,
            pickedImageURL: nil,
            pendingRTFDDocument: nil,
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(resources.rtfdPackages, ["old-rich.rtfd"])
        XCTAssertEqual(resources.events, ["library.persist", "library.finalize"])
    }

    func testSupportsModelOnlyUndoReturnsFalseForRTFDChanges() {
        let old = makeRTFDSnippet(rtfdPath: "a.rtfd")
        let updated = makeRTFDSnippet(id: old.id, rtfdPath: "b.rtfd")
        XCTAssertFalse(SnippetLibraryEdit.supportsModelOnlyUndo(existing: old, candidate: updated))
        XCTAssertFalse(SnippetLibraryEdit.supportsModelOnlyUndo(existing: nil, candidate: old))
    }

    func testEditorReusesAnUnchangedOrUnloadedRTFDPackageInsteadOfStagingACopy() {
        let bytes = Data("same".utf8)
        XCTAssertEqual(
            SnippetEditorController.rtfdSavePlan(
                existingRTFDPath: "a.rtfd", loadFailed: false, loadedData: bytes, currentData: bytes
            ),
            .reuseExisting(path: "a.rtfd")
        )
        // A package that failed to load is never replaced by the editor's stand-in text.
        XCTAssertEqual(
            SnippetEditorController.rtfdSavePlan(
                existingRTFDPath: "a.rtfd", loadFailed: true, loadedData: nil, currentData: Data("x".utf8)
            ),
            .reuseExisting(path: "a.rtfd")
        )
        XCTAssertEqual(
            SnippetEditorController.rtfdSavePlan(
                existingRTFDPath: "a.rtfd", loadFailed: false, loadedData: bytes, currentData: Data("edited".utf8)
            ),
            .stageNew
        )
        XCTAssertEqual(
            SnippetEditorController.rtfdSavePlan(
                existingRTFDPath: "", loadFailed: false, loadedData: nil, currentData: bytes
            ),
            .stageNew
        )
    }

    // MARK: - Read-only load banner, strip confirmation, and stateful toolbar

    private func makeTempRTFDDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-rtfd-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    func testUnloadedRTFDSnippetLocksBodyShowsBannerAndIncludesRetryInKeyViewLoop() throws {
        _ = NSApplication.shared
        let tempDir = try makeTempRTFDDir("load-fail-lock")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = RichTextDocumentStore(directory: tempDir)
        let snippet = makeRTFDSnippet(rtfdPath: "missing-package.rtfd", replacement: "Stand-in fallback")

        let controller = SnippetEditorController(
            existing: snippet,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [snippet])],
            currentGroupID: nil,
            loc: .shared,
            richTextStore: store,
            persist: { _, _ in .refused(.failed("unused")) },
            onDismiss: {}
        )
        _ = controller.view

        XCTAssertTrue(controller.rtfdLoadFailed)
        XCTAssertTrue(controller.isRTFDBodyLocked)
        XCTAssertFalse(controller.replacementView.isEditable)
        XCTAssertEqual(controller.rtfdLoadBanner?.isHidden, false)
        XCTAssertGreaterThan(controller.rtfdLoadBannerHeightConstraint?.constant ?? 0, 0)
        XCTAssertEqual(controller.rtfdLoadRetryButton?.isEnabled, true)
        XCTAssertEqual(controller.richTextStyleControl?.isEnabled, false)
        for button in controller.richTextFormatButtons {
            XCTAssertFalse(button.isEnabled)
        }
        XCTAssertFalse(controller.macroButton.isEnabled)
        XCTAssertFalse(controller.fillInButton.isEnabled)

        let retryButton = try XCTUnwrap(controller.rtfdLoadRetryButton)
        let flatLoop = controller.keyViewLoopSections.flatMap { $0 }
        XCTAssertTrue(flatLoop.contains { $0 === retryButton })
    }

    @MainActor
    func testSavingMetadataOnUnloadedRTFDSnippetPreservesExistingPackageAndFallback() throws {
        _ = NSApplication.shared
        let tempDir = try makeTempRTFDDir("metadata-save")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = RichTextDocumentStore(directory: tempDir)
        let snippet = makeRTFDSnippet(rtfdPath: "evicted.rtfd", replacement: "Original fallback")

        var persisted: SnippetModel?
        let dismissedExpectation = expectation(description: "sheet dismissed after metadata save")
        let controller = SnippetEditorController(
            existing: snippet,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [snippet])],
            currentGroupID: nil,
            loc: .shared,
            richTextStore: store,
            persist: { candidate, _ in
                persisted = candidate
                return SnippetEditorPersistenceReceipt(
                    outcome: .saved,
                    rollback: { .saved },
                    finalize: {}
                )
            },
            onDismiss: {
                dismissedExpectation.fulfill()
            }
        )
        _ = controller.view

        XCTAssertTrue(controller.rtfdLoadFailed)
        XCTAssertFalse(controller.replacementView.isEditable)

        controller.titleField.stringValue = "Updated Title"
        controller.triggerField.stringValue = ";rich2"
        controller.triggerDidChange()
        controller.saveTapped()

        wait(for: [dismissedExpectation], timeout: 3.0)
        XCTAssertEqual(persisted?.title, "Updated Title")
        XCTAssertEqual(persisted?.triggerKeyword, ";rich2")
        XCTAssertEqual(persisted?.rtfdPath, "evicted.rtfd")
        XCTAssertEqual(persisted?.replacementText, "Original fallback")
        XCTAssertEqual(persisted?.contentFormat, .rtfd)
    }

    @MainActor
    func testRetryAndLateMaterializationUnlockBodyEvenAfterMetadataEdits() throws {
        _ = NSApplication.shared
        let tempDir = try makeTempRTFDDir("materialize-recover")
        let stagingDir = try makeTempRTFDDir("materialize-stage")
        defer {
            try? FileManager.default.removeItem(at: tempDir)
            try? FileManager.default.removeItem(at: stagingDir)
        }

        let stagingStore = RichTextDocumentStore(directory: stagingDir)
        let boldFont = NSFontManager.shared.convert(DevTypeTheme.font(.body), toHaveTrait: .boldFontMask)
        let richDoc = NSAttributedString(
            string: "Materialized rich body",
            attributes: [.font: boldFont, .foregroundColor: DevTypeTheme.textPrimary]
        )
        let packagePath = try stagingStore.save(attributedString: richDoc)
        let stagedPackageURL = stagingDir.appendingPathComponent(packagePath)
        let livePackageURL = tempDir.appendingPathComponent(packagePath)

        // 1. Late iCloud materialization recovers even after the user edited metadata fields.
        let store = RichTextDocumentStore(directory: tempDir)
        let snippet = makeRTFDSnippet(rtfdPath: packagePath, replacement: "Fallback")
        let controller = SnippetEditorController(
            existing: snippet,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [snippet])],
            currentGroupID: nil,
            loc: .shared,
            richTextStore: store,
            persist: { _, _ in .refused(.failed("unused")) },
            onDismiss: {}
        )
        _ = controller.view

        XCTAssertTrue(controller.rtfdLoadFailed)
        controller.titleField.stringValue = "Edited Before Materialize"
        XCTAssertTrue(controller.hasUnsavedChanges)

        try FileManager.default.copyItem(at: stagedPackageURL, to: livePackageURL)
        NotificationCenter.default.post(
            name: RichTextDocumentStore.didMaterializePackageNotification,
            object: nil,
            userInfo: ["path": packagePath, "url": livePackageURL]
        )
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(controller.rtfdLoadFailed)
        XCTAssertFalse(controller.isRTFDBodyLocked)
        XCTAssertTrue(controller.replacementView.isEditable)
        XCTAssertEqual(controller.rtfdLoadBanner?.isHidden, true)
        XCTAssertEqual(controller.replacementView.string, "Materialized rich body")
        XCTAssertTrue(controller.hasUnsavedChanges, "Metadata edit must remain tracked as unsaved")
        XCTAssertTrue(controller.macroButton.isEnabled)
        XCTAssertEqual(controller.richTextStyleControl?.isEnabled, true)
        for button in controller.richTextFormatButtons {
            XCTAssertTrue(button.isEnabled)
        }

        // 2. Clicking Retry also recovers when the package becomes readable.
        try FileManager.default.removeItem(at: livePackageURL)
        let retryController = SnippetEditorController(
            existing: snippet,
            draft: nil,
            groups: [SnippetGroup(name: "General", snippets: [snippet])],
            currentGroupID: nil,
            loc: .shared,
            richTextStore: store,
            persist: { _, _ in .refused(.failed("unused")) },
            onDismiss: {}
        )
        _ = retryController.view
        XCTAssertTrue(retryController.rtfdLoadFailed)
        XCTAssertFalse(retryController.replacementView.isEditable)

        try FileManager.default.copyItem(at: stagedPackageURL, to: livePackageURL)
        retryController.retryRTFDLoad(nil)

        XCTAssertFalse(retryController.rtfdLoadFailed)
        XCTAssertTrue(retryController.replacementView.isEditable)
        XCTAssertEqual(retryController.rtfdLoadBanner?.isHidden, true)
        XCTAssertEqual(retryController.replacementView.string, "Materialized rich body")
    }

    @MainActor
    func testLeavingRichTextModeConfirmsOnlyWhenFormattingAttachmentsOrLoadFailurePresent() {
        _ = NSApplication.shared
        let baseFont = DevTypeTheme.font(.body)
        let boldFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)

        XCTAssertFalse(SnippetEditorController.hasRichFormattingOrAttachments(in: NSAttributedString(string: "")))
        XCTAssertFalse(
            SnippetEditorController.hasRichFormattingOrAttachments(
                in: NSAttributedString(
                    string: "Plain unstyled",
                    attributes: [.font: baseFont, .foregroundColor: DevTypeTheme.textPrimary]
                )
            )
        )
        XCTAssertTrue(
            SnippetEditorController.hasRichFormattingOrAttachments(
                in: NSAttributedString(
                    string: "Bold text",
                    attributes: [.font: boldFont, .foregroundColor: DevTypeTheme.textPrimary]
                )
            )
        )
        XCTAssertTrue(
            SnippetEditorController.hasRichFormattingOrAttachments(
                in: NSAttributedString(
                    string: "Underlined",
                    attributes: [
                        .font: baseFont,
                        .foregroundColor: DevTypeTheme.textPrimary,
                        .underlineStyle: NSUnderlineStyle.single.rawValue
                    ]
                )
            )
        )
        XCTAssertTrue(
            SnippetEditorController.hasRichFormattingOrAttachments(
                in: NSAttributedString(attachment: NSTextAttachment())
            )
        )

        #if DEBUG
        let previousOverride = DevTypeAlert.presenterOverride
        defer { DevTypeAlert.presenterOverride = previousOverride }

        var alertCount = 0
        var nextButtonIndex = 1 // Cancel by default
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            alertCount += 1
            handler?(nextButtonIndex)
        }

        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            persist: { _, _ in .refused(.failed("unused")) },
            onDismiss: {}
        )
        _ = controller.view

        // Switch into Rich Text mode with empty body, then leave: no alert should appear.
        controller.chipTapped(controller.richTextChip)
        XCTAssertTrue(controller.isRichTextMode)
        controller.chipTapped(controller.plainChip)
        XCTAssertEqual(alertCount, 0)
        XCTAssertFalse(controller.isRichTextMode)
        XCTAssertTrue(controller.plainChip.isOn)

        // Enter Rich Text mode again and add bold formatting.
        controller.chipTapped(controller.richTextChip)
        XCTAssertTrue(controller.isRichTextMode)
        let styled = NSAttributedString(
            string: "Important",
            attributes: [.font: boldFont, .foregroundColor: DevTypeTheme.textPrimary]
        )
        controller.replacementView.textStorage?.setAttributedString(styled)

        // Loaded rich text stashes seamlessly without a modal prompt on exploratory switch.
        controller.chipTapped(controller.plainChip)
        XCTAssertEqual(alertCount, 0)
        XCTAssertFalse(controller.isRichTextMode)
        XCTAssertTrue(controller.plainChip.isOn)
        XCTAssertNotNil(controller.stashedRichTextSnapshot)

        // Switching back restores rich text; an unloaded package requires confirmation before leaving.
        controller.chipTapped(controller.richTextChip)
        XCTAssertTrue(controller.isRichTextMode)
        controller.rtfdLoadFailed = true

        nextButtonIndex = 1
        controller.chipTapped(controller.plainChip)
        XCTAssertEqual(alertCount, 1)
        XCTAssertTrue(controller.isRichTextMode)
        XCTAssertFalse(controller.plainChip.isOn)

        nextButtonIndex = 0
        controller.chipTapped(controller.richTextChip)
        XCTAssertEqual(alertCount, 2)
        XCTAssertFalse(controller.isRichTextMode)
        XCTAssertTrue(controller.plainChip.isOn)
        XCTAssertEqual(controller.replacementView.string, "Important")
        #endif
    }

    @MainActor
    func testRichTextToolbarButtonsSyncActiveTraitsAndDisplayOptions() throws {
        _ = NSApplication.shared
        let controller = SnippetEditorController(
            existing: nil,
            draft: nil,
            groups: [SnippetGroup(name: "General")],
            currentGroupID: nil,
            loc: .shared,
            persist: { _, _ in .refused(.failed("unused")) },
            onDismiss: {}
        )
        _ = controller.view

        controller.chipTapped(controller.richTextChip)
        XCTAssertTrue(controller.isRichTextMode)

        // Bold, Italic and Underline are the segments of the native style control (#431).
        let styleControl = try XCTUnwrap(controller.richTextStyleControl)
        func isOn(_ segment: RichTextStyleSegment) -> Bool {
            styleControl.isSelected(forSegment: segment.rawValue)
        }

        let baseFont = DevTypeTheme.font(.body)
        let boldFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
        let italicFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
        let doc = NSMutableAttributedString()
        doc.append(NSAttributedString(string: "Bold", attributes: [.font: boldFont]))
        doc.append(NSAttributedString(string: "Ital", attributes: [.font: italicFont]))
        doc.append(
            NSAttributedString(
                string: "Undr",
                attributes: [.font: baseFont, .underlineStyle: NSUnderlineStyle.single.rawValue]
            )
        )
        controller.replacementView.textStorage?.setAttributedString(doc)

        // Select Bold run.
        controller.replacementView.setSelectedRange(NSRange(location: 0, length: 4))
        controller.textViewDidChangeSelection(
            Notification(name: NSTextView.didChangeSelectionNotification, object: controller.replacementView)
        )
        XCTAssertTrue(isOn(.bold))
        XCTAssertFalse(isOn(.italic))
        XCTAssertFalse(isOn(.underline))

        // Select Italic run.
        controller.replacementView.setSelectedRange(NSRange(location: 4, length: 4))
        controller.textViewDidChangeSelection(
            Notification(name: NSTextView.didChangeSelectionNotification, object: controller.replacementView)
        )
        XCTAssertFalse(isOn(.bold))
        XCTAssertTrue(isOn(.italic))
        XCTAssertFalse(isOn(.underline))

        // Select Underlined run and toggle underline off via button action.
        controller.replacementView.setSelectedRange(NSRange(location: 8, length: 4))
        controller.textViewDidChangeSelection(
            Notification(name: NSTextView.didChangeSelectionNotification, object: controller.replacementView)
        )
        XCTAssertTrue(isOn(.underline))

        controller.applyRichTextUnderline(nil)
        XCTAssertFalse(isOn(.underline))

        // A locked (unloaded) RTFD body shows no active traits and refuses trait toggles.
        controller.replacementView.setSelectedRange(NSRange(location: 0, length: 4))
        controller.rtfdLoadFailed = true
        controller.updateRTFDLoadStateUI()
        XCTAssertFalse(isOn(.bold))
        XCTAssertFalse(styleControl.isEnabled)
        styleControl.selectedSegment = RichTextStyleSegment.italic.rawValue
        controller.richTextStyleSegmentChanged(styleControl)
        XCTAssertFalse(isOn(.italic), "A refused toggle must resync the segment, not leave it selected")
        let lockedFont = try XCTUnwrap(
            controller.replacementView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        )
        XCTAssertFalse(NSFontManager.shared.traits(of: lockedFont).contains(.italicFontMask))
    }
}

@MainActor
final class SnippetEditorRichTextSessionTests: XCTestCase {
    private var previousRichTextDir: URL!
    private var tempDir: URL!
    private var guideWasDismissed = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        guideWasDismissed = SnippetEditorGuideView.isDismissed
        SnippetEditorGuideView.isDismissed = true
        previousRichTextDir = RichTextDocumentStore.shared.richTextDirectory
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-rtfd-editor-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        RichTextDocumentStore.shared.adoptRichTextDirectory(tempDir, migrate: false)
    }

    override func tearDownWithError() throws {
        DevTypeAlert.presenterOverride = nil
        SnippetEditorGuideView.isDismissed = guideWasDismissed
        if let previousRichTextDir {
            RichTextDocumentStore.shared.adoptRichTextDirectory(previousRichTextDir, migrate: false)
        }
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func makeTinyPNGData() throws -> Data {
        let rep = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: 2,
                pixelsHigh: 2,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .calibratedRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func makeStyledDocumentWithAttachment() throws -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseFont = DevTypeTheme.font(.body)
        let boldFont = NSFontManager.shared.convert(baseFont, toHaveTrait: .boldFontMask)
        let boldItalicFont = NSFontManager.shared.convert(boldFont, toHaveTrait: .italicFontMask)
        result.append(
            NSAttributedString(
                string: "Hello ",
                attributes: [
                    .font: boldItalicFont,
                    .foregroundColor: NSColor.systemRed
                ]
            )
        )
        let pngData = try makeTinyPNGData()
        let wrapper = FileWrapper(regularFileWithContents: pngData)
        wrapper.preferredFilename = "dot.png"
        let attachment = NSTextAttachment(fileWrapper: wrapper)
        attachment.image = NSImage(data: pngData)
        result.append(NSAttributedString(attachment: attachment))
        result.append(
            NSAttributedString(
                string: " world",
                attributes: [.font: baseFont]
            )
        )
        return result
    }

    private func makeController(
        existing: SnippetModel?,
        announcement: @escaping (String) -> Void = { _ in },
        persist: @escaping (SnippetModel, UUID?) -> SnippetEditorPersistenceReceipt = { _, _ in
            .refused(.failed("test host"))
        },
        onDismiss: @escaping () -> Void = {}
    ) -> SnippetEditorController {
        let group = SnippetGroup(name: "General")
        let controller = SnippetEditorController(
            existing: existing,
            draft: nil,
            groups: [group],
            currentGroupID: group.id,
            loc: .shared,
            announcement: announcement,
            persist: persist,
            onDismiss: onDismiss
        )
        _ = controller.view
        return controller
    }

    func testRichTextToggleRoundTripPreservesStylesImagesAndCleanDraftState() throws {
        let styledDoc = try makeStyledDocumentWithAttachment()
        let savedPath = try RichTextDocumentStore.shared.save(attributedString: styledDoc)
        let existing = SnippetModel(
            title: "Styled",
            triggerKeyword: ";styled",
            replacementText: "Hello  world",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: savedPath
        )

        var alertCount = 0
        DevTypeAlert.presenterOverride = { _, _, _, _, _, _ in
            alertCount += 1
        }

        let controller = makeController(existing: existing)
        XCTAssertTrue(controller.isRichTextMode)
        XCTAssertFalse(controller.hasUnsavedChanges)

        // Toggle to Plain Text — stashes rich snapshot and shows inline notice with zero prompts.
        controller.chipTapped(controller.plainChip)
        XCTAssertFalse(controller.isRichTextMode)
        XCTAssertTrue(controller.plainChip.isOn)
        XCTAssertNotNil(controller.stashedRichTextSnapshot)
        XCTAssertEqual(controller.richTextBanner?.isHidden, false)
        XCTAssertEqual(controller.rtfdLoadBanner?.isHidden, true)
        XCTAssertEqual(controller.replacementView.string, "Hello  world")
        XCTAssertTrue(controller.hasUnsavedChanges)
        XCTAssertEqual(alertCount, 0)

        // Toggle back to Rich Text without edits — restores styles + attachment with zero prompts.
        controller.chipTapped(controller.richTextChip)
        XCTAssertTrue(controller.isRichTextMode)
        XCTAssertNil(controller.stashedRichTextSnapshot)
        XCTAssertEqual(controller.richTextBanner?.isHidden, true)
        XCTAssertEqual(alertCount, 0)

        let restored = controller.replacementView.attributedString()
        let restoredFont = restored.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        let traits = restoredFont.map { NSFontManager.shared.traits(of: $0) } ?? []
        XCTAssertTrue(traits.contains(.boldFontMask))
        XCTAssertTrue(traits.contains(.italicFontMask))

        var attachmentCount = 0
        restored.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: restored.length),
            options: []
        ) { value, _, _ in
            if value is NSTextAttachment { attachmentCount += 1 }
        }
        XCTAssertEqual(attachmentCount, 1)
        XCTAssertFalse(controller.hasUnsavedChanges)
    }

    /// AppKit stamps the attachments of a flattened `.rtfd` with the current second, so comparing
    /// that form called an untouched snippet with an image edited once a second had passed.
    func testUntouchedSnippetWithImageStaysCleanAsTimePasses() throws {
        let savedPath = try RichTextDocumentStore.shared.save(attributedString: makeStyledDocumentWithAttachment())
        let controller = makeController(existing: SnippetModel(
            title: "Styled",
            triggerKeyword: ";styled",
            replacementText: "Hello  world",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: savedPath
        ))
        XCTAssertTrue(controller.isRichTextMode)
        XCTAssertFalse(controller.hasUnsavedChanges)

        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertFalse(controller.hasUnsavedChanges)

        controller.replacementView.textStorage?.addAttribute(
            .underlineStyle,
            value: NSUnderlineStyle.single.rawValue,
            range: NSRange(location: 0, length: 5)
        )
        XCTAssertTrue(controller.hasUnsavedChanges, "a formatting-only edit must still count")
    }

    func testRichTextComparisonSeesImageBytesNamesAndText() throws {
        func document(image: Data, named name: String, text: String = "Hi ") -> NSAttributedString {
            let wrapper = FileWrapper(regularFileWithContents: image)
            wrapper.preferredFilename = name
            let result = NSMutableAttributedString(string: text)
            result.append(NSAttributedString(attachment: NSTextAttachment(fileWrapper: wrapper)))
            return result
        }
        let png = try makeTinyPNGData()
        let base = try XCTUnwrap(SnippetInspectorDraft.rtfdData(from: document(image: png, named: "a.png")))

        XCTAssertEqual(base, SnippetInspectorDraft.rtfdData(from: document(image: png, named: "a.png")))
        XCTAssertNotEqual(base, SnippetInspectorDraft.rtfdData(from: document(image: png + [0], named: "a.png")))
        XCTAssertNotEqual(base, SnippetInspectorDraft.rtfdData(from: document(image: png, named: "b.png")))
        XCTAssertNotEqual(base, SnippetInspectorDraft.rtfdData(from: document(image: png, named: "a.png", text: "Ho ")))
        XCTAssertNotEqual(base, SnippetInspectorDraft.rtfdData(from: NSAttributedString(string: "Hi ")))
    }

    func testDivergedPlainTextEditPromptsToRestoreOrKeepEditedText() throws {
        let styledDoc = try makeStyledDocumentWithAttachment()
        let savedPath = try RichTextDocumentStore.shared.save(attributedString: styledDoc)
        let existing = SnippetModel(
            title: "Styled",
            triggerKeyword: ";styled",
            replacementText: "Hello  world",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: savedPath
        )

        let controller = makeController(existing: existing)

        // Leave Rich Text and edit plain text.
        controller.chipTapped(controller.plainChip)
        controller.replacementView.string = "Edited plain text"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        XCTAssertTrue(controller.isStashedRichTextDiverged)

        // Prompt -> choose index 0 (Restore Rich Text).
        var promptButtons: [String] = []
        DevTypeAlert.presenterOverride = { _, _, _, buttons, _, handler in
            promptButtons = buttons
            handler?(0)
        }
        controller.chipTapped(controller.richTextChip)
        XCTAssertEqual(promptButtons.count, 3)
        XCTAssertTrue(controller.isRichTextMode)
        XCTAssertNil(controller.stashedRichTextSnapshot)
        let restored = controller.replacementView.attributedString()
        let restoredFont = restored.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        XCTAssertTrue(restoredFont.map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } ?? false)

        // Leave Rich Text again, edit plain text, and choose index 1 (Keep Edited Text).
        controller.chipTapped(controller.richTextChip)
        controller.replacementView.string = "Keep this text"
        controller.textDidChange(Notification(name: NSText.didChangeNotification, object: controller.replacementView))
        XCTAssertTrue(controller.isStashedRichTextDiverged)

        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            handler?(1)
        }
        controller.chipTapped(controller.richTextChip)
        XCTAssertTrue(controller.isRichTextMode)
        XCTAssertNil(controller.stashedRichTextSnapshot)
        XCTAssertEqual(controller.replacementView.string, "Keep this text")
    }

    func testSavingExistingRTFDSnippetAsPlainTextConfirmsOnceBeforeCommitting() throws {
        let styledDoc = try makeStyledDocumentWithAttachment()
        let savedPath = try RichTextDocumentStore.shared.save(attributedString: styledDoc)
        let existing = SnippetModel(
            title: "Styled",
            triggerKeyword: ";styled",
            replacementText: "Hello  world",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: savedPath
        )

        var persistedSnippet: SnippetModel?
        let saveExpectation = expectation(description: "converted snippet saved")
        let controller = makeController(
            existing: existing,
            persist: { candidate, _ in
                persistedSnippet = candidate
                return SnippetEditorPersistenceReceipt(
                    outcome: .saved,
                    rollback: { .saved },
                    finalize: { saveExpectation.fulfill() }
                )
            }
        )

        controller.chipTapped(controller.plainChip)
        XCTAssertFalse(controller.isRichTextMode)

        // Cancel confirmation -> does not commit.
        var alertCount = 0
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            alertCount += 1
            handler?(1)
        }
        controller.saveTapped()
        XCTAssertEqual(alertCount, 1)
        XCTAssertNil(persistedSnippet)
        XCTAssertFalse(controller.didConfirmRTFDFormatConversion)

        // Confirm conversion -> commits and clears rtfdPath.
        DevTypeAlert.presenterOverride = { _, _, _, _, _, handler in
            alertCount += 1
            handler?(0)
        }
        controller.saveTapped()
        wait(for: [saveExpectation], timeout: 2.0)
        XCTAssertEqual(alertCount, 2)
        XCTAssertEqual(persistedSnippet?.rtfdPath, "")
        XCTAssertEqual(persistedSnippet?.isPlainText, true)
    }

    func testUnloadedRTFDLocksEditorShowsRecoveryBannerAndUnlocksOnMaterializationAfterMetadataEdit() throws {
        let missingPath = "evicted-\(UUID().uuidString).rtfd"
        let existing = SnippetModel(
            title: "Evicted Rich",
            triggerKeyword: ";evicted",
            replacementText: "Stand-in text",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: missingPath
        )

        let controller = makeController(existing: existing)
        XCTAssertTrue(controller.rtfdLoadFailed)
        XCTAssertTrue(controller.isRTFDBodyLocked)
        XCTAssertFalse(controller.replacementView.isEditable)
        XCTAssertEqual(controller.rtfdLoadBanner?.isHidden, false)
        XCTAssertEqual(controller.rtfdLoadRetryButton?.isEnabled, true)
        for button in controller.richTextFormatButtons {
            XCTAssertFalse(button.isEnabled)
        }
        let flattenedKeyLoop = controller.keyViewLoopSections.flatMap { $0 }
        XCTAssertTrue(flattenedKeyLoop.contains(where: { $0 === controller.rtfdLoadRetryButton }))

        // Edit metadata while body is locked.
        controller.titleField.stringValue = "Renamed Rich"
        XCTAssertTrue(controller.hasUnsavedChanges)

        // Materialize the package on disk and post the notification.
        let doc = NSAttributedString(
            string: "Materialized rich text",
            attributes: [.font: NSFontManager.shared.convert(DevTypeTheme.font(.body), toHaveTrait: .boldFontMask)]
        )
        let savedName = try RichTextDocumentStore.shared.save(attributedString: doc)
        let savedURL = tempDir.appendingPathComponent(savedName)
        let targetURL = tempDir.appendingPathComponent(missingPath)
        try FileManager.default.moveItem(at: savedURL, to: targetURL)

        NotificationCenter.default.post(
            name: RichTextDocumentStore.didMaterializePackageNotification,
            object: nil,
            userInfo: ["path": missingPath, "url": targetURL]
        )

        XCTAssertFalse(controller.rtfdLoadFailed)
        XCTAssertFalse(controller.isRTFDBodyLocked)
        XCTAssertTrue(controller.replacementView.isEditable)
        XCTAssertEqual(controller.rtfdLoadBanner?.isHidden, true)
        XCTAssertEqual(controller.replacementView.string, "Materialized rich text")
        for button in controller.richTextFormatButtons {
            XCTAssertTrue(button.isEnabled)
        }
        XCTAssertTrue(controller.hasUnsavedChanges)
    }

    func testUnloadedRTFDRetryButtonReloadsAndUnlocks() throws {
        let missingPath = "retry-\(UUID().uuidString).rtfd"
        let existing = SnippetModel(
            title: "Retry Rich",
            triggerKeyword: ";retry",
            replacementText: "Stand-in",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: missingPath
        )

        var announcements: [String] = []
        let controller = makeController(existing: existing, announcement: { announcements.append($0) })
        XCTAssertTrue(controller.rtfdLoadFailed)

        controller.retryRTFDLoad(nil)
        XCTAssertTrue(controller.rtfdLoadFailed)
        XCTAssertFalse(announcements.isEmpty)

        let doc = NSAttributedString(string: "Recovered via retry")
        let savedName = try RichTextDocumentStore.shared.save(attributedString: doc)
        try FileManager.default.moveItem(
            at: tempDir.appendingPathComponent(savedName),
            to: tempDir.appendingPathComponent(missingPath)
        )

        controller.retryRTFDLoad(nil)
        XCTAssertFalse(controller.rtfdLoadFailed)
        XCTAssertTrue(controller.replacementView.isEditable)
        XCTAssertEqual(controller.rtfdLoadBanner?.isHidden, true)
        XCTAssertEqual(controller.replacementView.string, "Recovered via retry")
    }

    func testRichTextSessionSnapshotClearsOnViewWillDisappear() throws {
        let styledDoc = try makeStyledDocumentWithAttachment()
        let savedPath = try RichTextDocumentStore.shared.save(attributedString: styledDoc)
        let existing = SnippetModel(
            title: "Styled",
            triggerKeyword: ";styled",
            replacementText: "Hello  world",
            isPlainText: false,
            contentFormat: .rtfd,
            rtfdPath: savedPath
        )

        let controller = makeController(existing: existing)
        controller.chipTapped(controller.plainChip)
        XCTAssertNotNil(controller.stashedRichTextSnapshot)

        controller.viewWillDisappear()
        XCTAssertNil(controller.stashedRichTextSnapshot)
        XCTAssertNil(controller.stashedRichTextPlainFallback)
    }

    func testRichTextFormattingKeyEquivalentsSyncStyleControl() throws {
        let controller = makeController(existing: nil)
        controller.chipTapped(controller.richTextChip)
        XCTAssertTrue(controller.isRichTextMode)

        let styleControl = try XCTUnwrap(controller.richTextStyleControl)
        func isOn(_ segment: RichTextStyleSegment) -> Bool {
            styleControl.isSelected(forSegment: segment.rawValue)
        }

        let baseFont = DevTypeTheme.font(.body)
        controller.replacementView.textStorage?.setAttributedString(
            NSAttributedString(string: "Plain", attributes: [.font: baseFont])
        )
        controller.replacementView.setSelectedRange(NSRange(location: 0, length: 5))
        controller.textViewDidChangeSelection(
            Notification(name: NSTextView.didChangeSelectionNotification, object: controller.replacementView)
        )
        XCTAssertFalse(isOn(.bold))
        XCTAssertFalse(isOn(.italic))
        XCTAssertFalse(isOn(.underline))

        // Formatting key equivalents (⌘B, ⌘I, ⌘U) toggle traits and sync the style control.
        let cmdB = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "b",
                charactersIgnoringModifiers: "b",
                isARepeat: false,
                keyCode: 11
            )
        )
        XCTAssertTrue(controller.replacementView.performKeyEquivalent(with: cmdB))
        XCTAssertTrue(isOn(.bold))

        let cmdI = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "i",
                charactersIgnoringModifiers: "i",
                isARepeat: false,
                keyCode: 34
            )
        )
        XCTAssertTrue(controller.replacementView.performKeyEquivalent(with: cmdI))
        XCTAssertTrue(isOn(.italic))

        let cmdU = try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: .command,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "u",
                charactersIgnoringModifiers: "u",
                isARepeat: false,
                keyCode: 32
            )
        )
        XCTAssertTrue(controller.replacementView.performKeyEquivalent(with: cmdU))
        XCTAssertTrue(isOn(.underline))
    }
}
