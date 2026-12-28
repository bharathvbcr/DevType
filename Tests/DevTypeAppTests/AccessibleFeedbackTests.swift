import AppKit
@testable import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// Message timing, message speech, and reaching AI results without a pointer.
@MainActor
final class AccessibleFeedbackTests: XCTestCase {
    private var suiteName = ""

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        suiteName = "AccessibleFeedbackTests.\(UUID().uuidString)"
        if let suite = UserDefaults(suiteName: suiteName) {
            AccessibilityDisplayPreferences.defaults = suite
        }
        DevTypeAccessibility.prefersKeyboardOperablePanelsOverride = false
        ToastPanel.dismiss()
        ToastPanel.resetLastImportantMessageForTesting()
    }

    override func tearDown() {
        InlineRewriteBarPanel.close()
        AIPreviewPanel.close()
        ToastPanel.dismiss()
        ToastPanel.resetLastImportantMessageForTesting()
        ToastPanel.showObserverForTesting = nil
        DevTypeAccessibility.prefersKeyboardOperablePanelsOverride = nil
        DevTypeAccessibility.announcementObserverForTesting = nil
        ThemeEngine.shared.resetSimulation()
        AccessibilityDisplayPreferences.defaults.removePersistentDomain(forName: suiteName)
        AccessibilityDisplayPreferences.defaults = .standard
        super.tearDown()
    }

    // MARK: - Toast timing

    func testScrollingClearsOnlyRoutineToastsAtStandardDuration() {
        for tone in [ToastPanel.Tone.info, .success] {
            XCTAssertTrue(ToastPanel.pointerEventDismisses(isScroll: true, tone: tone, visibleFor: 0, preference: .standard))
        }
        for tone in [ToastPanel.Tone.warning, .error] {
            XCTAssertFalse(ToastPanel.pointerEventDismisses(isScroll: true, tone: tone, visibleFor: 60, preference: .standard))
        }
        for preference in [MessageDurationPreference.longer, .longest] {
            for tone in [ToastPanel.Tone.info, .success, .warning, .error] {
                XCTAssertFalse(
                    ToastPanel.pointerEventDismisses(isScroll: true, tone: tone, visibleFor: 60, preference: preference)
                )
            }
        }
    }

    func testClickClearsAWarningOnlyAfterItCouldBeRead() {
        for tone in [ToastPanel.Tone.warning, .error] {
            XCTAssertFalse(
                ToastPanel.pointerEventDismisses(isScroll: false, tone: tone, visibleFor: 0.1, preference: .standard)
            )
            XCTAssertTrue(
                ToastPanel.pointerEventDismisses(
                    isScroll: false,
                    tone: tone,
                    visibleFor: ToastPanel.minimumDuration,
                    preference: .standard
                )
            )
        }
        XCTAssertTrue(ToastPanel.pointerEventDismisses(isScroll: false, tone: .info, visibleFor: 0, preference: .longest))
    }

    func testDurationPreferenceScalesDisplayTimeButNotTheBaseDuration() {
        let base = ToastPanel.duration(for: "Copied", detail: nil)
        AccessibilityDisplayPreferences.messageDuration = .longest
        XCTAssertEqual(ToastPanel.duration(for: "Copied", detail: nil), base)
        XCTAssertEqual(ToastPanel.displayTime(for: 3), 12, accuracy: 0.001)
        XCTAssertEqual(ToastPanel.displayTime(for: 3, preference: .longer), 6, accuracy: 0.001)
        XCTAssertEqual(ToastPanel.displayTime(for: 3, preference: .standard), 3, accuracy: 0.001)
    }

    // MARK: - Show Last Message

    func testOnlyWarningsAndErrorsAreKeptAndShownAgainAloud() {
        ToastPanel.show("Copied", tone: .success, preempt: true)
        XCTAssertFalse(ToastPanel.hasLastImportantMessage)
        XCTAssertFalse(ToastPanel.showLastImportantMessage())

        ToastPanel.show("Could not save", detail: "Disk is full", tone: .error, preempt: true, announce: false)
        ToastPanel.show("Copied", tone: .success, preempt: true)
        XCTAssertTrue(ToastPanel.hasLastImportantMessage)

        var shown: [String] = []
        ToastPanel.showObserverForTesting = { message, detail, _, announce in
            shown.append("\(message)|\(detail ?? "")|\(announce)")
        }
        XCTAssertTrue(ToastPanel.showLastImportantMessage())
        XCTAssertEqual(shown, ["Could not save|Disk is full|true"])
        XCTAssertTrue(ToastPanel.hasLastImportantMessage, "The message can be read more than once")
    }

    func testAWarningThatNeverLeftTheQueueCanStillBeShown() {
        ToastPanel.show("First", tone: .info, preempt: true)
        ToastPanel.show("Queued warning", tone: .warning)
        ToastPanel.show("Replaces everything", tone: .info, preempt: true)
        XCTAssertTrue(ToastPanel.hasLastImportantMessage)
    }

    func testAFailureSymbolMakesAToastImportantWithoutAnExplicitTone() {
        for symbol in ["exclamationmark.triangle", "exclamationmark.triangle.fill", "exclamationmark.lock.fill"] {
            XCTAssertEqual(ToastPanel.Tone.implied(bySymbol: symbol), .warning, symbol)
        }
        XCTAssertEqual(ToastPanel.Tone.implied(bySymbol: "xmark.circle.fill"), .error)
        for symbol in ["checkmark.circle.fill", "doc.on.doc.fill", "speaker.slash.fill"] {
            XCTAssertEqual(ToastPanel.Tone.implied(bySymbol: symbol), .info, symbol)
        }

        ToastPanel.show("Target app is unavailable", symbol: "exclamationmark.triangle.fill")
        XCTAssertTrue(ToastPanel.hasLastImportantMessage)

        ToastPanel.resetLastImportantMessageForTesting()
        ToastPanel.show("Copied", symbol: "doc.on.doc.fill", preempt: true)
        ToastPanel.show("Named routine", symbol: "xmark.circle.fill", tone: .info, preempt: true)
        XCTAssertFalse(ToastPanel.hasLastImportantMessage)
    }

    func testFailuresFromAppDelegatePresentersAreImportantButAllowlistRemovalIsNot() {
        let delegate = AppDelegate()
        delegate.speakSelectionToastPresenter("Nothing selected", "exclamationmark.triangle.fill")
        XCTAssertTrue(ToastPanel.hasLastImportantMessage)

        ToastPanel.resetLastImportantMessageForTesting()
        delegate.muteToastPresenter("Removed from allowlist", "xmark.circle.fill")
        XCTAssertFalse(ToastPanel.hasLastImportantMessage)
        delegate.muteToastPresenter("Unavailable", "exclamationmark.triangle")
        XCTAssertTrue(ToastPanel.hasLastImportantMessage)
    }

    func testAReplacementLeftOnTheClipboardIsKeptAsAWarning() {
        let pipeline = TextInjectionPipeline.shared
        let refused = pipeline.onSelectionReplaceRefused
        let notLanded = pipeline.onReplaceNotLanded
        let pasteHint = pipeline.onSecureClipboardManualPasteHint
        defer {
            pipeline.onSelectionReplaceRefused = refused
            pipeline.onReplaceNotLanded = notLanded
            pipeline.onSecureClipboardManualPasteHint = pasteHint
        }
        AppDelegate().wireSecureClipboardPasteHint()

        pipeline.onSelectionReplaceRefused?(true)
        XCTAssertTrue(ToastPanel.hasLastImportantMessage)
        ToastPanel.resetLastImportantMessageForTesting()
        pipeline.onReplaceNotLanded?(true)
        XCTAssertTrue(ToastPanel.hasLastImportantMessage)
    }

    func testShowLastMessageMenuItemAppearsWithAMessage() throws {
        let appDelegate = AppDelegate()
        appDelegate.rebuildMenuForTesting()
        let item = try XCTUnwrap(appDelegate.showLastMessageMenuItemForTesting)
        XCTAssertEqual(item.title, LocalizationManager.shared.s("menu.showLastMessage"))
        XCTAssertTrue(item.isHidden)

        ToastPanel.show("Check your settings", tone: .warning, preempt: true, announce: false)
        appDelegate.refreshStatusItemUIForTesting()
        XCTAssertFalse(item.isHidden)
    }

    // MARK: - Message speech

    private final class NotedObserver: ToastAnnouncementObserver {
        var noted: [String] = []
        func shouldSuppressToastAnnouncement(_: String) -> Bool { false }
        func noteToastAnnouncement(_ spoken: String) { noted.append(spoken) }
    }

    func testWarningsAndErrorsOnlySilencesRoutineSpeechWithoutTellingObservers() {
        var spoken: [String] = []
        var preference = MessageSpeechPreference.warningsAndErrors
        let observer = NotedObserver()
        let coordinator = ExpansionFeedbackCoordinator(
            speechPoster: { message, _ in spoken.append(message) },
            messageSpeech: { preference },
            clock: { Date(timeIntervalSince1970: 1_000) }
        )
        func toast(_ message: String, _ tone: ToastPanel.Tone, preempt: Bool = false) {
            coordinator.announceToast(message: message, detail: nil, tone: tone, preempt: preempt, observers: [observer])
        }

        toast("info", .info)
        toast("success", .success)
        coordinator.announceHUDTaskStarted("Running")
        coordinator.announceHUDTaskCompleted("Done")
        XCTAssertEqual(spoken, [])
        XCTAssertEqual(observer.noted, [], "Observers must not yield to speech that never happened")

        // A silenced toast must not open the collision window that holds back HUD completion.
        preference = .all
        coordinator.announceHUDTaskCompleted("Done")
        XCTAssertEqual(spoken, ["Done"])

        spoken = []
        preference = .warningsAndErrors
        toast("warning", .warning)
        toast("error", .error)
        toast("preempting", .info, preempt: true)
        XCTAssertEqual(spoken, ["warning", "error", "preempting"])
        XCTAssertEqual(observer.noted, ["warning", "error", "preempting"])
    }

    func testShortcutHintsCanBeTurnedOff() {
        var spoken: [String] = []
        let coordinator = ExpansionFeedbackCoordinator(
            speechPoster: { message, _ in spoken.append(message) },
            messageSpeech: { .all },
            speaksShortcutHints: { false }
        )
        coordinator.announceHUDTaskStarted("Running Proofread…")
        XCTAssertEqual(spoken, ["Running Proofread…"])
    }

    // MARK: - Inline bar routing

    private func usesBar(style: AIPreviewStyle = .automatic, keyboard: Bool = false) -> Bool {
        InlineRewriteBarPanel.shouldUseCompactBar(
            input: "Fix this short sentence.",
            kind: .rewrite,
            aboveWindow: nil,
            style: style,
            prefersKeyboardOperablePanel: keyboard
        )
    }

    func testFullPanelIsUsedWhenAskedForOrWhenThePointerIsNotTheInput() {
        XCTAssertTrue(usesBar())
        XCTAssertFalse(usesBar(style: .alwaysFullPanel))
        XCTAssertFalse(usesBar(keyboard: true))
        DevTypeAccessibility.prefersKeyboardOperablePanelsOverride = true
        XCTAssertFalse(
            InlineRewriteBarPanel.shouldUseCompactBar(input: "Short", kind: .rewrite, aboveWindow: nil, style: .automatic)
        )
    }

    func testPreviewStylePersistsAndRejectsUnknownValues() {
        let defaults = AccessibilityDisplayPreferences.defaults
        XCTAssertEqual(AIPreferences.previewStyle(defaults: defaults), .automatic)
        AIPreferences.setPreviewStyle(.alwaysFullPanel, defaults: defaults)
        XCTAssertEqual(AIPreferences.previewStyle(defaults: defaults), .alwaysFullPanel)
        defaults.set("sideways", forKey: AIPreferences.previewStyleKey)
        XCTAssertEqual(AIPreferences.previewStyle(defaults: defaults), .automatic)
    }

    // MARK: - Inline bar

    private func presentBar(
        onCancel: (() -> Void)? = nil,
        result: Result<String, AITransformError> = .success("The quick brown fox")
    ) {
        InlineRewriteBarPanel.present(
            input: "The slow brown fox",
            kind: .rewrite,
            sourceApp: nil,
            anchorResolver: { _, completion in completion(.unavailable(.axError(.cannotComplete))) },
            screensProvider: { [] },
            onReplace: { _, _ in XCTFail("Nothing here replaces text") },
            onCancel: onCancel,
            generationRunner: { _, _, _, _, _, _, completion in
                completion(result)
                return AITransformDiscardHandle.unattached()
            },
            installDismissWatchers: false
        )
    }

    private func waitUntil(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { runMainLoop(for: 0.01) }
    }

    func testEscapeCancelsAnOpenBarOnceAndPassesThroughOtherwise() {
        XCTAssertFalse(InlineRewriteBarPanel.cancelForEscapeIfOpen())

        var cancelCount = 0
        presentBar(onCancel: { cancelCount += 1 })
        let coordinator = ExpansionFeedbackCoordinator()
        var claims: [Bool] = []
        let asked = expectation(description: "Escape asked twice")
        // The event tap asks off the main thread.
        DispatchQueue.global().async {
            for _ in 0..<2 {
                claims.append(coordinator.handleEscapeKey(
                    dictationCanceller: { false },
                    speechCanceller: { false }
                ))
            }
            asked.fulfill()
        }
        wait(for: [asked], timeout: 5)
        XCTAssertEqual(claims, [true, false], "A second Escape belongs to the frontmost app")

        waitUntil { !InlineRewriteBarPanel.isOpen }
        XCTAssertFalse(InlineRewriteBarPanel.isOpen)
        XCTAssertEqual(cancelCount, 1)
        XCTAssertFalse(InlineRewriteBarPanel.cancelForEscapeIfOpen())
    }

    func testEscapePrefersVoiceActivitiesOverTheBar() {
        var barAsked = false
        let coordinator = ExpansionFeedbackCoordinator()
        XCTAssertTrue(coordinator.handleEscapeKey(
            dictationCanceller: { false },
            speechCanceller: { true },
            barCanceller: { barAsked = true; return true }
        ))
        XCTAssertFalse(barAsked)
    }

    func testBarAnnouncesReadyAndFailureAndLabelsItsDiff() {
        var spoken: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        DevTypeAccessibility.announcementObserverForTesting = { spoken.append(($0, $1)) }
        let loc = LocalizationManager.shared

        presentBar()
        let ready = loc.s("ai.preview.announce.completed", loc.s(AITransformKind.rewrite.localizationKey))
        waitUntil { spoken.contains { $0.message == ready } }
        XCTAssertEqual(spoken.first { $0.message == ready }?.priority, .medium)
        XCTAssertEqual(
            InlineRewriteBarPanel.activeDiffAccessibilityLabelForTesting,
            loc.s("ai.preview.diff.accessibilityLabel")
        )

        presentBar(result: .failure(.refusal))
        waitUntil { spoken.contains { $0.priority == .high } }
        XCTAssertEqual(
            spoken.first { $0.priority == .high }?.message,
            AITransformFlow.localizedError(.refusal, loc: loc)
        )
        XCTAssertEqual(
            InlineRewriteBarPanel.activeStatusTextForTesting,
            AITransformFlow.localizedError(.refusal, loc: loc)
        )
    }

    /// Text size is settable, so the bar has to grow with it: at 1.5x its buttons used to be
    /// squeezed into a fixed 460-point row.
    func testBarGrowsWithTextSizeAndKeepsEveryButtonInside() throws {
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0, reduceMotion: true))
        presentBar()
        waitUntil { InlineRewriteBarPanel.activeResultTextForTesting == "The quick brown fox" }
        let panel = try XCTUnwrap(InlineRewriteBarPanel.activePanelForTesting)
        XCTAssertEqual(panel.frame.width, InlineRewriteBarPanel.barWidth, accuracy: 1)
        let originalFont = diffFontSize()

        let large = ThemeSnapshot(textScale: 1.5, reduceMotion: true)
        ThemeEngine.shared.applySimulatedSnapshot(large)
        panel.contentView?.layoutSubtreeIfNeeded()

        XCTAssertEqual(panel.frame.width, large.scaled(InlineRewriteBarPanel.barWidth), accuracy: 1)
        XCTAssertLessThanOrEqual(panel.frame.height, large.scaled(InlineRewriteBarPanel.maxBarHeight) + 1)
        XCTAssertGreaterThan(diffFontSize(), originalFont, "An open diff must be redrawn at the new size")

        let bar = try XCTUnwrap(InlineRewriteBarPanel.activeButtonBarForTesting)
        bar.layoutSubtreeIfNeeded()
        XCTAssertEqual(bar.arrangedButtons.count, 5)
        for button in bar.arrangedButtons {
            XCTAssertTrue(bar.bounds.insetBy(dx: -1, dy: -1).contains(button.frame), "\(button.frame) in \(bar.bounds)")
        }
    }

    private func diffFontSize() -> CGFloat {
        guard let diff = InlineRewriteBarPanel.activeDiffAttributedStringForTesting, diff.length > 0,
              let font = diff.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else { return 0 }
        return font.pointSize
    }

    // MARK: - Strings

    func testNewStringsExistInEveryLanguage() {
        let keys = [
            "menu.showLastMessage", "prefs.ai.previewStyle", "prefs.ai.previewStyle.hint"
        ] + AIPreviewStyle.allCases.map(\.localizationKey)
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertFalse(table[key]?.isEmpty ?? true, "Missing \(key) in \(language)")
            }
        }
    }
}
