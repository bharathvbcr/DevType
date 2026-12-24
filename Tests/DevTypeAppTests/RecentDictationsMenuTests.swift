import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class RecentDictationsMenuTests: XCTestCase {
    private var previousLanguage: AppLanguage?
    private var tempDirectories: [URL] = []

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        ToastPanel.dismiss()
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        }
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTempBaseDirectory(named name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RecentDictationsTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirectories.append(dir)
        return dir
    }

    @discardableResult
    private func writeSession(
        in base: URL,
        directoryName: String,
        createdAt: Date,
        text: String,
        delivered: Bool
    ) throws -> VoiceSessionID {
        let sessionID = VoiceSessionID()
        let directory = base.appendingPathComponent(directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        let target = TargetLease(
            bundleIdentifier: "com.example.notes",
            processIdentifier: 77,
            acquiredAt: createdAt
        )
        let snapshot = VoiceSessionSnapshot(
            sessionID: sessionID,
            generation: SessionGeneration(rawValue: 1),
            createdAt: createdAt,
            speechProvider: SpeechProviderDescriptor(
                id: "test.speech",
                displayName: "Test Speech",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: "test.correction",
                displayName: "Test Correction",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            privacyRoute: .onDeviceOnly,
            targetLease: target
        )
        let raw = RawTranscript(
            text: text,
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )
        let final = FinalTranscript(
            text: text,
            rawTranscript: raw,
            validationOutcome: .notApplicable,
            timestamp: createdAt
        )
        try JSONEncoder().encode(snapshot).write(to: directory.appendingPathComponent("manifest.json"))
        try JSONEncoder().encode(raw).write(to: directory.appendingPathComponent("raw-transcript.json"))
        try JSONEncoder().encode(final).write(to: directory.appendingPathComponent("final-transcript.json"))
        if delivered {
            let receipt = DeliveryReceipt(
                sessionID: sessionID,
                generation: SessionGeneration(rawValue: 1),
                targetLease: target,
                deliveredTextLength: text.count,
                evidenceQuality: .verifiedDirectAX,
                deliveredAt: createdAt,
                latencyMs: 1
            )
            try JSONEncoder().encode(receipt)
                .write(to: directory.appendingPathComponent("delivery-receipt.json"))
        }
        try FileManager.default.setAttributes(
            [.modificationDate: createdAt],
            ofItemAtPath: directory.path
        )
        return sessionID
    }

    private func makeSessionModel(text: String, delivered: Bool) -> RecoverableVoiceSession {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let sessionID = VoiceSessionID()
        let target = TargetLease(bundleIdentifier: "com.example.target", processIdentifier: 42)
        let snapshot = VoiceSessionSnapshot(
            sessionID: sessionID,
            generation: SessionGeneration(rawValue: 1),
            createdAt: now,
            speechProvider: SpeechProviderDescriptor(
                id: "test.speech",
                displayName: "Test Speech",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: "test.correction",
                displayName: "Test Correction",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            privacyRoute: .onDeviceOnly,
            targetLease: target
        )
        let raw = RawTranscript(
            text: text,
            localeIdentifier: "en_US",
            providerID: "test.speech",
            modelVersion: "1"
        )
        let final = FinalTranscript(
            text: text,
            rawTranscript: raw,
            validationOutcome: .notApplicable,
            timestamp: now
        )
        let receipt: DeliveryReceipt? = delivered ? DeliveryReceipt(
            sessionID: sessionID,
            generation: SessionGeneration(rawValue: 1),
            targetLease: target,
            deliveredTextLength: text.count,
            evidenceQuality: .verifiedDirectAX,
            deliveredAt: now,
            latencyMs: 1
        ) : nil
        return RecoverableVoiceSession(
            snapshot: snapshot,
            directoryURL: FileManager.default.temporaryDirectory,
            audioFileURL: nil,
            rawTranscript: raw,
            finalTranscript: final,
            receipt: receipt,
            isDelivered: delivered
        )
    }

    // MARK: - Formatter tests

    func testFormatterTruncatesLongMultilineTextAndSupportsCharacterCountMode() {
        let loc = LocalizationManager.shared
        let longText = "First line\n\n   second line with many words that should definitely be truncated safely"
        let delivered = makeSessionModel(text: longText, delivered: true)
        let undelivered = makeSessionModel(text: "Short note", delivered: false)

        let previewTitle = RecentDictationMenuFormatter.title(
            for: delivered,
            now: delivered.snapshot.createdAt,
            localization: loc,
            showsTranscriptPreview: true,
            maxPreviewLength: 24
        )
        XCTAssertTrue(previewTitle.contains(loc.s("menu.recentDictations.state.delivered")))
        XCTAssertTrue(previewTitle.contains("…"))
        XCTAssertFalse(previewTitle.contains("\n"))

        let privacyTitle = RecentDictationMenuFormatter.title(
            for: delivered,
            now: delivered.snapshot.createdAt,
            localization: loc,
            showsTranscriptPreview: false
        )
        XCTAssertTrue(privacyTitle.contains(loc.s("voice.recovery.characters", longText.count)))
        XCTAssertFalse(privacyTitle.contains("First line"))

        let reviewTitle = RecentDictationMenuFormatter.reviewTitle(
            for: undelivered,
            now: undelivered.snapshot.createdAt,
            localization: loc
        )
        XCTAssertTrue(reviewTitle.hasPrefix(loc.s("menu.recentDictations.review")))
        XCTAssertTrue(reviewTitle.contains(loc.s("menu.recentDictations.state.undelivered")))
        XCTAssertTrue(reviewTitle.contains("Short note"))
    }

    // MARK: - Menu controller tests

    func testMenuPopulatesLazilyOnMenuWillOpenAndHandlesCopyReviewAndClear() throws {
        _ = NSApplication.shared
        let base = try makeTempBaseDirectory(named: "lazy-menu")
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        let deliveredID = try writeSession(
            in: base,
            directoryName: "s1-delivered",
            createdAt: now,
            text: "Delivered transcript text",
            delivered: true
        )
        let undeliveredID = try writeSession(
            in: base,
            directoryName: "s2-undelivered",
            createdAt: now.addingTimeInterval(-60),
            text: "Undelivered transcript text",
            delivered: false
        )

        var copiedTexts: [String] = []
        var reviewedIDs: [String] = []
        var toastMessages: [String] = []
        var simulatedModifiers: NSEvent.ModifierFlags = []

        let controller = RecentDictationsMenuController(
            recoveryService: VoiceRecoveryService(),
            baseDirectory: base,
            limit: 15,
            clipboardWriter: { text in
                copiedTexts.append(text)
                return true
            },
            openReviewWindow: { referenceID in
                reviewedIDs.append(referenceID)
            },
            showToast: { message, _, _ in
                toastMessages.append(message)
            },
            localization: .shared,
            currentModifierFlags: { simulatedModifiers }
        )

        let menu = NSMenu()
        menu.delegate = controller
        XCTAssertTrue(menu.items.isEmpty, "Submenu must remain empty until menuWillOpen runs")

        controller.menuWillOpen(menu)

        let primaryItems = menu.items.filter { !$0.isAlternate && $0.action == #selector(RecentDictationsMenuController.handlePrimaryClick(_:)) }
        let reviewItems = menu.items.filter { $0.isAlternate && $0.action == #selector(RecentDictationsMenuController.handleReviewClick(_:)) }
        XCTAssertEqual(primaryItems.count, 2)
        XCTAssertEqual(reviewItems.count, 2)
        XCTAssertEqual(primaryItems[0].representedObject as? String, deliveredID.description)
        XCTAssertEqual(primaryItems[1].representedObject as? String, undeliveredID.description)
        XCTAssertEqual(reviewItems[0].keyEquivalentModifierMask, [.option])

        // Primary click copies transcript and shows confirmation toast.
        controller.handlePrimaryClick(primaryItems[0])
        XCTAssertEqual(copiedTexts, ["Delivered transcript text"])
        XCTAssertEqual(toastMessages.last, LocalizationManager.shared.s("menu.recentDictations.copied"))

        // Option-click on primary item or clicking alternate item opens review window.
        simulatedModifiers = [.option]
        controller.handlePrimaryClick(primaryItems[0])
        simulatedModifiers = []
        controller.handleReviewClick(reviewItems[1])
        XCTAssertEqual(reviewedIDs, [deliveredID.description, undeliveredID.description])

        // Clear Recent Dictations removes only delivered directories.
        let clearItem = try XCTUnwrap(menu.items.first {
            $0.action == #selector(RecentDictationsMenuController.handleClearDelivered(_:))
        })
        XCTAssertTrue(clearItem.isEnabled)
        var alertTitles: [String] = []
        var confirmChoice = 1 // Cancel first: nothing may be deleted without confirmation.
        DevTypeAlert.presenterOverride = { title, _, _, _, _, handler in
            alertTitles.append(title)
            handler?(confirmChoice)
        }
        defer { DevTypeAlert.presenterOverride = nil }
        let toastsBeforeClear = toastMessages.count
        controller.handleClearDelivered(clearItem)
        XCTAssertEqual(alertTitles, [LocalizationManager.shared.s("menu.recentDictations.clear.confirm.title")])
        XCTAssertEqual(toastMessages.count, toastsBeforeClear, "Cancel must not clear anything")
        controller.menuWillOpen(menu)
        XCTAssertEqual(
            menu.items.filter { !$0.isAlternate && $0.action == #selector(RecentDictationsMenuController.handlePrimaryClick(_:)) }.count,
            2,
            "Cancel must keep the delivered session"
        )
        let clearAgain = try XCTUnwrap(menu.items.first {
            $0.action == #selector(RecentDictationsMenuController.handleClearDelivered(_:))
        })

        confirmChoice = 0
        let historyChanged = expectation(forNotification: .devTypeDictationHistoryDidChange, object: nil)
        controller.handleClearDelivered(clearAgain)
        wait(for: [historyChanged], timeout: 10)
        XCTAssertEqual(toastMessages.last, LocalizationManager.shared.s("menu.recentDictations.cleared"))

        // Re-opening shows only the undelivered session and disables Clear.
        controller.menuWillOpen(menu)
        let remainingPrimary = menu.items.filter { !$0.isAlternate && $0.action == #selector(RecentDictationsMenuController.handlePrimaryClick(_:)) }
        XCTAssertEqual(remainingPrimary.count, 1)
        XCTAssertEqual(remainingPrimary[0].representedObject as? String, undeliveredID.description)
        let updatedClear = try XCTUnwrap(menu.items.first {
            $0.action == #selector(RecentDictationsMenuController.handleClearDelivered(_:))
        })
        XCTAssertFalse(updatedClear.isEnabled)
    }

    func testEmptySubmenuShowsDisabledEmptyItem() throws {
        _ = NSApplication.shared
        let base = try makeTempBaseDirectory(named: "empty")
        let controller = RecentDictationsMenuController(
            recoveryService: VoiceRecoveryService(),
            baseDirectory: base
        )
        let menu = NSMenu()
        controller.menuWillOpen(menu)

        XCTAssertEqual(menu.items.count, 1)
        XCTAssertEqual(menu.items[0].title, LocalizationManager.shared.s("menu.recentDictations.empty"))
        XCTAssertFalse(menu.items[0].isEnabled)
    }

    // MARK: - AppDelegate menu wiring

    func testStatusMenuIncludesRecentDictationsSubmenuWithLazyDelegate() throws {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let appDelegate = AppDelegate()
        appDelegate.rebuildMenuForTesting()

        let menu = try XCTUnwrap(appDelegate.statusMenuForTesting)
        let recentIndex = try XCTUnwrap(menu.items.firstIndex { $0.title == loc.s("menu.recent") })
        let dictationsIndex = try XCTUnwrap(menu.items.firstIndex { $0.title == loc.s("menu.recentDictations") })
        XCTAssertEqual(dictationsIndex, recentIndex + 1)

        let submenu = try XCTUnwrap(appDelegate.recentDictationsSubmenuForTesting)
        XCTAssertTrue(submenu === menu.items[dictationsIndex].submenu)
        XCTAssertTrue(submenu.delegate === appDelegate.recentDictationsMenuControllerForTesting)
        XCTAssertTrue(submenu.items.isEmpty, "Recent Dictations submenu should populate lazily in menuWillOpen")
    }

    // MARK: - RecoveredDictationWindowController extended behavior

    func testReviewWindowOpensDeliveredSessionAndEnforcesInsertPreflight() throws {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let delivered = makeSessionModel(text: "Full delivered dictation transcript", delivered: true)

        var preflightResult: VoiceRecoveryInsertPreflight = .accessibilityDenied
        var insertedPayloads: [(VoiceSessionID, String)] = []

        let controller = RecoveredDictationWindowController(
            session: delivered,
            activityEventID: nil,
            preflightEvaluator: { preflightResult },
            onInsert: { session, text in
                insertedPayloads.append((session.id, text))
            }
        )
        defer { controller.close() }

        let contentView = try XCTUnwrap(controller.window?.contentView)
        let textView = try XCTUnwrap(allViews(in: contentView).compactMap { $0 as? NSTextView }.first)
        XCTAssertEqual(textView.string, "Full delivered dictation transcript")

        let buttons = allViews(in: contentView).compactMap { $0 as? NSButton }
        let insertButton = try XCTUnwrap(buttons.first { $0.title == loc.s("activity.recovery.insertPreviousApp") })
        let copyButton = try XCTUnwrap(buttons.first { $0.title == loc.s("common.copy") })
        let closeButton = try XCTUnwrap(buttons.first { $0.title == loc.s("common.close") })
        XCTAssertEqual(copyButton.keyEquivalent, "\r")
        XCTAssertEqual(closeButton.keyEquivalent, "\u{1b}")

        // Refused when Accessibility is denied.
        preflightResult = .accessibilityDenied
        insertButton.performClick(nil)
        XCTAssertTrue(insertedPayloads.isEmpty)

        // Refused when Secure Input is active.
        preflightResult = .secureInputActive
        insertButton.performClick(nil)
        XCTAssertTrue(insertedPayloads.isEmpty)

        // Allowed proceeds to insert.
        preflightResult = .allowed
        insertButton.performClick(nil)
        XCTAssertEqual(insertedPayloads.count, 1)
        XCTAssertEqual(insertedPayloads[0].0, delivered.id)
        XCTAssertEqual(insertedPayloads[0].1, "Full delivered dictation transcript")
    }

    // MARK: - Localization coverage

    func testRecentDictationsLocalizationKeysExistInAllLanguages() {
        let keys = [
            "menu.recentDictations",
            "menu.recentDictations.empty",
            "menu.recentDictations.clear",
            "menu.recentDictations.cleared",
            "menu.recentDictations.copied",
            "menu.recentDictations.unavailable",
            "menu.recentDictations.review",
            "menu.recentDictations.state.delivered",
            "menu.recentDictations.state.undelivered",
            "menu.recentDictations.itemTooltip",
            "activity.recovery.subtitle.delivered",
            "activity.recovery.insertPreviousApp",
            "activity.recovery.inserted",
            "activity.recovery.noPreviousApp"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "\(language.rawValue) is missing \(key)")
                XCTAssertFalse(table[key]?.isEmpty ?? true, "\(language.rawValue) has empty value for \(key)")
            }
        }
    }

    private func allViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allViews(in: $0) }
    }
}
