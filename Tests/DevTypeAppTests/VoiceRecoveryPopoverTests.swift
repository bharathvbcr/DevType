import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class VoiceRecoveryPopoverTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        VoiceHUDPresentationTiming.resetToDefaults()
        ToastPanel.dismiss()
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        } else {
            LocalizationManager.shared.language = .system
        }
        super.tearDown()
    }

    private func descendants(of root: NSView) -> [NSView] {
        var result: [NSView] = []
        var stack = root.subviews
        while let view = stack.popLast() {
            result.append(view)
            stack.append(contentsOf: view.subviews)
        }
        return result
    }

    private func makeRecoverableSession(text: String) -> RecoverableVoiceSession {
        let snapshot = VoiceSessionSnapshot(
            generation: SessionGeneration(rawValue: 1),
            speechProvider: SpeechProviderDescriptor(
                id: VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy,
                displayName: "Apple Speech",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            correctionProvider: CorrectionProviderDescriptor(
                id: VoiceSessionSnapshotFactory.ProviderID.deterministicCorrector,
                displayName: "Built-in",
                modelVersion: "1",
                privacyRoute: .onDeviceOnly
            ),
            privacyRoute: .onDeviceOnly,
            targetLease: TargetLease(bundleIdentifier: "com.example.editor", processIdentifier: 1_234)
        )
        let raw = RawTranscript(
            text: text,
            localeIdentifier: "en_US",
            providerID: VoiceSessionSnapshotFactory.ProviderID.appleSpeechLegacy,
            modelVersion: "1"
        )
        let final = FinalTranscript(
            text: text,
            rawTranscript: raw,
            correctionCandidate: nil,
            validationOutcome: .notApplicable
        )
        return RecoverableVoiceSession(
            snapshot: snapshot,
            directoryURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            audioFileURL: nil,
            rawTranscript: raw,
            finalTranscript: final,
            receipt: nil,
            isDelivered: false
        )
    }

    func testRecoverableErrorHoldDurationDefaultsToEightSecondsAndResets() {
        XCTAssertEqual(VoiceHUDPresentationTiming.defaultErrorHoldDuration, 2.0, accuracy: 0.001)
        XCTAssertEqual(VoiceHUDPresentationTiming.defaultRecoverableErrorHoldDuration, 8.0, accuracy: 0.001)
        XCTAssertEqual(VoiceHUDPresentationTiming.errorHoldDuration(isRecoverable: false), 2.0, accuracy: 0.001)
        XCTAssertEqual(VoiceHUDPresentationTiming.errorHoldDuration(isRecoverable: true), 8.0, accuracy: 0.001)

        VoiceHUDPresentationTiming.recoverableErrorHoldDuration = 12.0
        XCTAssertEqual(VoiceHUDPresentationTiming.errorHoldDuration(isRecoverable: true), 12.0, accuracy: 0.001)

        VoiceHUDPresentationTiming.resetToDefaults()
        XCTAssertEqual(VoiceHUDPresentationTiming.errorHoldDuration(isRecoverable: true), 8.0, accuracy: 0.001)
    }

    func testVoiceHUDShowsRecoverAndDetailsHeaderButtonOnlyForActionableErrors() throws {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel()
        defer { hud.hide() }

        let loc = LocalizationManager.shared
        let buttons = descendants(of: try XCTUnwrap(hud.contentView)).compactMap { $0 as? NSButton }
        let recoverBtn = try XCTUnwrap(buttons.first {
            $0.action == NSSelectorFromString("openRecoveryPopover")
        })

        let toggleIDs = Set([
            ObjectIdentifier(hud.pinButtonForTesting),
            ObjectIdentifier(hud.compactButtonForTesting)
        ])
        XCTAssertTrue(buttons.allSatisfy { button in
            let expected: NSAccessibility.Role = toggleIDs.contains(ObjectIdentifier(button)) ? .checkBox : .button
            return button.accessibilityRole() == expected
        })
        XCTAssertTrue(recoverBtn.isHidden)

        hud.updateState(.error(
            message: loc.s("voice.error.targetChanged"),
            action: .recoverTranscript(sessionID: VoiceSessionID(), characterCount: 88, recordedAt: Date())
        ))
        XCTAssertFalse(recoverBtn.isHidden)
        XCTAssertEqual(recoverBtn.title, loc.s("voice.hud.recover"))
        XCTAssertEqual(recoverBtn.accessibilityLabel(), loc.s("voice.hud.recover"))

        hud.updateState(.error(
            message: loc.s("ai.error.rateLimited"),
            action: .aiErrorDetails(
                title: loc.s("ai.alert.failed.title"),
                message: loc.s("ai.error.rateLimited"),
                canRetry: true
            )
        ))
        XCTAssertFalse(recoverBtn.isHidden)
        XCTAssertEqual(recoverBtn.title, loc.s("voice.hud.details"))
        XCTAssertEqual(recoverBtn.accessibilityLabel(), loc.s("voice.hud.details"))

        hud.updateState(.error(message: loc.s("voice.error.noSpeech")))
        XCTAssertTrue(recoverBtn.isHidden)

        hud.updateState(.listening(modelName: "Apple Speech"))
        XCTAssertTrue(recoverBtn.isHidden)
    }

    func testVoiceHUDSetupActionNamesItsDestinationAndOpensItInsteadOfAPopover() {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel()
        defer { hud.hide() }
        let loc = LocalizationManager.shared
        var opened: [VoiceSetupDestination] = []
        hud.openSetupDestination = { opened.append($0) }

        hud.updateState(.error(
            message: loc.s("voice.error.microphoneDenied"),
            action: .setup(.systemSettings(.microphone))
        ))
        let button = hud.recoverButtonForTesting
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.title, loc.s("voice.hud.openSettings"))
        XCTAssertEqual(
            button.accessibilityLabel(),
            loc.s("voice.hud.openSettings.ax", loc.s("permission.cap.microphone"))
        )

        button.performClick(nil)
        XCTAssertEqual(opened, [.systemSettings(.microphone)])
        XCTAssertTrue(button.isHidden, "Opening the fix must dismiss the HUD.")

        hud.updateState(.error(
            message: loc.s("voice.error.geminiKeyMissing"),
            action: .setup(.voicePreferences)
        ))
        XCTAssertEqual(button.title, loc.s("voice.hud.voicePreferences"))
        XCTAssertEqual(button.accessibilityLabel(), loc.s("voice.hud.voicePreferences"))

        button.performClick(nil)
        XCTAssertEqual(opened, [.systemSettings(.microphone), .voicePreferences])

        hud.updateState(.error(
            message: loc.s("voice.error.noMicrophone"),
            action: .setup(.soundSettings)
        ))
        XCTAssertEqual(button.title, loc.s("prefs.voice.mic.openSound"))
        XCTAssertEqual(button.accessibilityLabel(), loc.s("prefs.voice.mic.openSound"))

        button.performClick(nil)
        XCTAssertEqual(opened, [.systemSettings(.microphone), .voicePreferences, .soundSettings])

        hud.updateState(.error(
            message: loc.s("voice.error.synthesisDisabled"),
            action: .setup(.voicePreferencesSection(.speechOutput))
        ))
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.title, loc.s("voice.hud.voicePreferences"))
        XCTAssertEqual(button.accessibilityLabel(), loc.s("voice.hud.voicePreferences"))

        button.performClick(nil)
        XCTAssertEqual(
            opened,
            [
                .systemSettings(.microphone),
                .voicePreferences,
                .soundSettings,
                .voicePreferencesSection(.speechOutput)
            ]
        )

        hud.updateState(.error(
            message: loc.s("voice.error.localTTSUnavailable"),
            action: .setup(.voicePreferencesSection(.localTTS))
        ))
        XCTAssertFalse(button.isHidden)
        XCTAssertEqual(button.title, loc.s("voice.hud.voicePreferences"))
        XCTAssertEqual(button.accessibilityLabel(), loc.s("voice.hud.voicePreferences"))

        button.performClick(nil)
        XCTAssertEqual(
            opened,
            [
                .systemSettings(.microphone),
                .voicePreferences,
                .soundSettings,
                .voicePreferencesSection(.speechOutput),
                .voicePreferencesSection(.localTTS)
            ]
        )
    }

    func testOpeningVoicePreferencesWithSectionScrollsToTargetCardOnFirstAndRepeatOpens() throws {
        _ = NSApplication.shared
        let controller = PreferencesWindowController()
        defer { controller.window?.close() }

        // First presentation with an explicit Speech Output section must bypass the top reset.
        controller.show(tab: .voice, voiceSection: .speechOutput, hotkeyManager: nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        let prefs = try XCTUnwrap(controller.window?.contentViewController as? PreferencesViewController)
        let voicePane = prefs.voicePaneForTesting
        let scroll = try XCTUnwrap(voicePane.view as? NSScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let speechOutputCard = try XCTUnwrap(voicePane.speechOutputCard)
        let localTTSCard = try XCTUnwrap(voicePane.localTTSCard)

        XCTAssertEqual(prefs.selectedTab, .voice)
        XCTAssertGreaterThan(
            scroll.contentView.bounds.origin.y,
            0,
            "First open to Speech Output must scroll past the top of the Voice pane"
        )
        let speechRect = speechOutputCard.convert(speechOutputCard.bounds, to: document)
        XCTAssertTrue(
            scroll.contentView.documentVisibleRect.intersects(speechRect),
            "Speech Output card must be visible after opening .speechOutput"
        )

        // Repeat open directly to Local Neural Speech after scrolling back to the top.
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        controller.show(tab: .voice, voiceSection: .localTTS, hotkeyManager: nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertEqual(prefs.selectedTab, .voice)
        XCTAssertGreaterThan(
            scroll.contentView.bounds.origin.y,
            0,
            "Repeat open to Local Neural Speech must scroll past the top of the Voice pane"
        )
        let localTTSRect = localTTSCard.convert(localTTSCard.bounds, to: document)
        XCTAssertTrue(
            scroll.contentView.documentVisibleRect.intersects(localTTSRect),
            "Local Neural Speech card must be visible after opening .localTTS"
        )

        // Switching away and reopening to Speech Output scrolls back to Speech Output.
        controller.show(tab: .general, hotkeyManager: nil)
        controller.show(tab: .voice, voiceSection: .speechOutput, hotkeyManager: nil)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))

        XCTAssertEqual(prefs.selectedTab, .voice)
        let refreshedSpeechRect = speechOutputCard.convert(speechOutputCard.bounds, to: document)
        XCTAssertTrue(
            scroll.contentView.documentVisibleRect.intersects(refreshedSpeechRect),
            "Speech Output card must be visible on repeat open from another tab"
        )
    }

    func testVoiceHUDNamesTheEngineThatTookOverUntilTheNextRecording() {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel()
        defer { hud.hide() }
        let loc = LocalizationManager.shared

        hud.updateState(.transcribing(modelName: "Local Whisper"))
        XCTAssertEqual(hud.stateLabelForTesting.stringValue, loc.s("voice.hud.status.polishing"))

        hud.showFallbackEngine("Apple Speech")
        let named = loc.s("voice.hud.status.polishingWith", "Apple Speech")
        XCTAssertEqual(hud.stateLabelForTesting.stringValue, named)

        hud.updateState(.transcribing(modelName: "Apple Speech"))
        XCTAssertEqual(hud.stateLabelForTesting.stringValue, named)

        hud.updateState(.listening(modelName: "Apple Speech"))
        hud.updateState(.transcribing(modelName: "Apple Speech"))
        XCTAssertEqual(hud.stateLabelForTesting.stringValue, loc.s("voice.hud.status.polishing"))

        hud.updateState(.error(message: "Failed"))
        hud.showFallbackEngine("Apple Speech")
        XCTAssertEqual(
            hud.stateLabelForTesting.stringValue,
            loc.s("voice.hud.status.failed"),
            "A late fallback notice must not replace the result."
        )
    }

    func testInsertPreflightEnforcesAccessibilityAndSecureInputGates() {
        let loc = LocalizationManager.shared
        XCTAssertEqual(
            VoiceRecoveryInsertPreflight.evaluate(canUseAX: false, isSecureInputActive: false),
            .accessibilityDenied
        )
        XCTAssertEqual(
            VoiceRecoveryInsertPreflight.accessibilityDenied.refusalMessage(localization: loc),
            loc.s("voice.error.accessibilityDenied")
        )

        XCTAssertEqual(
            VoiceRecoveryInsertPreflight.evaluate(canUseAX: true, isSecureInputActive: true),
            .secureInputActive
        )
        XCTAssertEqual(
            VoiceRecoveryInsertPreflight.secureInputActive.refusalMessage(localization: loc),
            loc.s("voice.error.secureInput")
        )

        XCTAssertEqual(
            VoiceRecoveryInsertPreflight.evaluate(canUseAX: true, isSecureInputActive: false),
            .allowed
        )
        XCTAssertNil(VoiceRecoveryInsertPreflight.allowed.refusalMessage(localization: loc))
    }

    func testRecoveredTranscriptPopoverRendersPreviewAndWiresCopyInsertDiscardAndEscape() throws {
        let transcript = "Please update the release checklist and send the summary to the design team before five."
        let session = makeRecoverableSession(text: transcript)
        var copiedText: String?
        var insertedText: String?
        var discardedID: VoiceSessionID?
        var closedCount = 0

        let vc = VoiceRecoveryPopoverViewController(
            content: .recoveredTranscript(session: session, text: transcript),
            onCopy: { copiedText = $0 },
            onInsert: { _, text in insertedText = text },
            onDiscard: { discardedID = $0.id },
            onRetry: {},
            onClose: { closedCount += 1 }
        )
        let root = vc.view
        let views = descendants(of: root)
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        XCTAssertEqual(textView.string, transcript)

        let buttons = views.compactMap { $0 as? NSButton }
        let loc = LocalizationManager.shared
        let copyBtn = try XCTUnwrap(buttons.first { $0.title == loc.s("common.copy") })
        let insertBtn = try XCTUnwrap(buttons.first { $0.title == loc.s("voice.recovery.insertHere") })
        let discardBtn = try XCTUnwrap(buttons.first { $0.title == loc.s("voice.recovery.discard") })

        copyBtn.performClick(nil)
        XCTAssertEqual(copiedText, transcript)

        insertBtn.performClick(nil)
        XCTAssertEqual(insertedText, transcript)

        discardBtn.performClick(nil)
        XCTAssertEqual(discardedID, session.id)

        vc.cancelOperation(nil)
        XCTAssertEqual(closedCount, 1)
    }

    func testAIFailurePopoverExposesRetryOnlyWhenRetryable() throws {
        let loc = LocalizationManager.shared
        var retried = false
        let retryableVC = VoiceRecoveryPopoverViewController(
            content: .aiFailure(
                title: loc.s("ai.alert.failed.title"),
                message: loc.s("ai.error.rateLimited"),
                canRetry: true
            ),
            onCopy: { _ in },
            onInsert: { _, _ in },
            onDiscard: { _ in },
            onRetry: { retried = true },
            onClose: {}
        )
        let retryButtons = descendants(of: retryableVC.view).compactMap { $0 as? NSButton }
        let retryBtn = try XCTUnwrap(retryButtons.first { $0.title == loc.s("common.retry") })
        retryBtn.performClick(nil)
        XCTAssertTrue(retried)

        let nonRetryableVC = VoiceRecoveryPopoverViewController(
            content: .aiFailure(
                title: loc.s("ai.alert.failed.title"),
                message: loc.s("ai.error.guardrail"),
                canRetry: false
            ),
            onCopy: { _ in },
            onInsert: { _, _ in },
            onDiscard: { _ in },
            onRetry: {},
            onClose: {}
        )
        let nonRetryButtons = descendants(of: nonRetryableVC.view).compactMap { $0 as? NSButton }
        XCTAssertNil(nonRetryButtons.first { $0.title == loc.s("common.retry") })
    }

    func testRecoveryPopoverLocalizationKeysExistInAllLanguages() {
        let keys = [
            "voice.hud.recover",
            "voice.hud.details",
            "voice.recovery.insertHere",
            "voice.recovery.discard",
            "voice.recovery.characters",
            "voice.recovery.savedAt",
            "voice.recovery.insertFailed",
            "voice.ai.popover.subtitle"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "Missing \(key) in \(language.rawValue)")
            }
        }
    }
}
