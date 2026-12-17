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

        // Cancel leaves Rich Text mode and content intact.
        nextButtonIndex = 1
        controller.chipTapped(controller.plainChip)
        XCTAssertEqual(alertCount, 1)
        XCTAssertTrue(controller.isRichTextMode)
        XCTAssertFalse(controller.plainChip.isOn)
        XCTAssertTrue(
            SnippetEditorController.hasRichFormattingOrAttachments(in: controller.replacementView.attributedString())
        )

        // Confirm converts to plain text and leaves Rich Text mode.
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

        let boldBtn = try XCTUnwrap(controller.richTextBoldButton)
        let italicBtn = try XCTUnwrap(controller.richTextItalicButton)
        let underlineBtn = try XCTUnwrap(controller.richTextUnderlineButton)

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
        XCTAssertTrue(boldBtn.isOn)
        XCTAssertEqual(boldBtn.accessibilityValue() as? Int, 1)
        XCTAssertFalse(italicBtn.isOn)
        XCTAssertEqual(italicBtn.accessibilityValue() as? Int, 0)
        XCTAssertFalse(underlineBtn.isOn)

        // Select Italic run.
        controller.replacementView.setSelectedRange(NSRange(location: 4, length: 4))
        controller.textViewDidChangeSelection(
            Notification(name: NSTextView.didChangeSelectionNotification, object: controller.replacementView)
        )
        XCTAssertFalse(boldBtn.isOn)
        XCTAssertTrue(italicBtn.isOn)
        XCTAssertEqual(italicBtn.accessibilityValue() as? Int, 1)
        XCTAssertFalse(underlineBtn.isOn)

        // Select Underlined run and toggle underline off via button action.
        controller.replacementView.setSelectedRange(NSRange(location: 8, length: 4))
        controller.textViewDidChangeSelection(
            Notification(name: NSTextView.didChangeSelectionNotification, object: controller.replacementView)
        )
        XCTAssertTrue(underlineBtn.isOn)
        XCTAssertEqual(underlineBtn.accessibilityValue() as? Int, 1)

        controller.applyRichTextUnderline(nil)
        XCTAssertFalse(underlineBtn.isOn)
        XCTAssertEqual(underlineBtn.accessibilityValue() as? Int, 0)

        // Verify Increase Contrast and Differentiate Without Color display options on active button.
        boldBtn.isOn = true
        let standardSnapshot = ThemeSnapshot(
            textScale: 1.0,
            increaseContrast: false,
            differentiateWithoutColor: false
        )
        let accessibleSnapshot = ThemeSnapshot(
            textScale: 1.0,
            increaseContrast: true,
            differentiateWithoutColor: true
        )
        boldBtn.applyTheme(standardSnapshot)
        let standardBorder = boldBtn.activeBorderWidth
        XCTAssertFalse(boldBtn.isShowingNonColorIndicator)

        boldBtn.applyTheme(accessibleSnapshot)
        XCTAssertTrue(boldBtn.isShowingNonColorIndicator)
        XCTAssertGreaterThan(boldBtn.activeBorderWidth, standardBorder)
    }
}
