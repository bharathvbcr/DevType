import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class VoiceHUDAccessibilityTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        DevTypeAccessibility.isVoiceCaptureActive = false
        DevTypeAccessibility.differentiateWithoutColorOverride = nil
        DevTypeAccessibility.reduceMotionOverride = nil
        DevTypeFocusRing.fullKeyboardAccessOverride = nil
        DevTypeFocusRing.keyWindowOverride = nil
        ThemeEngine.shared.resetSimulation()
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

    // MARK: - Requirement 1: State-gated canBecomeKey & focus lifecycle

    func testVoiceHUDPanelGatesCanBecomeKeyByStateAndExplicitFocus() {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        XCTAssertTrue(hud.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(hud.canBecomeMain)
        XCTAssertFalse(hud.canBecomeKey)

        // Automatic live states stay non-key.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .hold))
        XCTAssertFalse(hud.canBecomeKey)
        XCTAssertFalse(hud.canBecomeMain)

        hud.updateState(.streaming(transcript: "Hello", modelName: "Apple Speech", mode: .hold))
        XCTAssertFalse(hud.canBecomeKey)

        hud.updateState(.transcribing(modelName: "Apple Speech"))
        XCTAssertFalse(hud.canBecomeKey)

        var stoppedSpeech = false
        hud.onStopSpeaking = { stoppedSpeech = true }
        hud.updateState(.speaking(
            text: "Hello world",
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: 11),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertFalse(hud.canBecomeKey)

        // Explicit focus enables key focus during speaking, and Escape stops speech and clears focus.
        XCTAssertTrue(hud.focusForKeyboardInteraction())
        XCTAssertTrue(hud.canBecomeKey)
        XCTAssertFalse(hud.canBecomeMain)

        hud.cancelOperation(nil)
        XCTAssertTrue(stoppedSpeech, "Escape while focused in speaking mode must stop active speech")
        XCTAssertFalse(hud.canBecomeKey)
        XCTAssertFalse(hud.isVisible)

        // Terminal states allow keyboard interaction and cancel auto-dismiss when focused.
        hud.updateState(.success(text: "Done"))
        XCTAssertTrue(hud.canBecomeKey)
        XCTAssertFalse(hud.canBecomeMain)
        XCTAssertTrue(hud.hasScheduledAutoDismissForTesting)

        XCTAssertTrue(hud.focusForKeyboardInteraction())
        XCTAssertFalse(hud.hasScheduledAutoDismissForTesting, "Explicitly focusing the HUD must cancel pending auto-dismiss")

        hud.cancelOperation(nil)
        XCTAssertTrue(hud.hasScheduledAutoDismissForTesting, "Releasing focus on an unpinned terminal HUD reschedules auto-dismiss")

        hud.updateState(.error(
            message: "Delivery failed",
            action: .recoverTranscript(sessionID: VoiceSessionID(), characterCount: 12, recordedAt: Date())
        ))
        XCTAssertTrue(hud.canBecomeKey)
        XCTAssertFalse(hud.canBecomeMain)

        hud.hide()
        XCTAssertFalse(hud.canBecomeKey)
    }

    // MARK: - Prior-app restore must not steal focus

    private func twoOtherRunningApplications() throws -> (NSRunningApplication, NSRunningApplication) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let others = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier != ownPID }
        guard others.count >= 2 else {
            throw XCTSkip("Needs two other running applications to model an app switch")
        }
        return (others[0], others[1])
    }

    func testHideRestoresThePriorAppOnlyWhileDevTypeIsStillFrontmost() throws {
        _ = NSApplication.shared
        let (prior, _) = try twoOtherRunningApplications()
        var frontmost: NSRunningApplication? = prior
        var activated: [pid_t] = []
        let hud = VoiceHUDPanel(
            clipboardWriter: { _ in true },
            frontmostApplicationProvider: { frontmost },
            appActivator: { activated.append($0.processIdentifier) }
        )
        defer { hud.hide() }

        hud.updateState(.success(text: "Done"))
        XCTAssertTrue(hud.focusForKeyboardInteraction())
        XCTAssertEqual(hud.priorFrontmostApplicationForTesting?.processIdentifier, prior.processIdentifier)

        frontmost = NSRunningApplication.current
        hud.hide()
        XCTAssertEqual(activated, [prior.processIdentifier], "With DevType frontmost, hide hands focus back to the prior app")
    }

    func testHideDoesNotStealFocusAfterTheUserSwitchedToAnotherApp() throws {
        _ = NSApplication.shared
        let (prior, chosen) = try twoOtherRunningApplications()
        var frontmost: NSRunningApplication? = prior
        var activated: [pid_t] = []
        let hud = VoiceHUDPanel(
            clipboardWriter: { _ in true },
            frontmostApplicationProvider: { frontmost },
            appActivator: { activated.append($0.processIdentifier) }
        )
        defer { hud.hide() }

        // Switch away while the HUD still holds key: hide() must not re-activate the old app.
        hud.updateState(.success(text: "Done"))
        XCTAssertTrue(hud.focusForKeyboardInteraction())
        frontmost = chosen
        hud.hide()
        XCTAssertEqual(activated, [], "hide() must not pull the user out of the app they switched to")

        // Switch away and the HUD resigns key: the stale capture is forgotten, so close() is inert too.
        hud.updateState(.success(text: "Done again"))
        frontmost = prior
        XCTAssertTrue(hud.focusForKeyboardInteraction())
        frontmost = chosen
        hud.resignKey()
        XCTAssertNil(hud.priorFrontmostApplicationForTesting, "resignKey after an app switch must clear the captured app")
        frontmost = NSRunningApplication.current
        hud.close()
        XCTAssertEqual(activated, [], "A capture cleared on resignKey must not be restored later")
    }

    func testFocusVoiceHUDMenuItemIsShownOnlyWhileTheHUDIsVisibleAndFocusesIt() throws {
        var visible = false
        var focusRequests = 0
        let delegate = AppDelegate()
        delegate.voiceHUDIsVisible = { visible }
        delegate.voiceHUDKeyboardFocuser = {
            focusRequests += 1
            return true
        }
        delegate.rebuildMenuForTesting()

        let item = try XCTUnwrap(delegate.focusVoiceHUDMenuItemForTesting)
        XCTAssertEqual(item.title, LocalizationManager.shared.s("menu.focusVoiceHUD"))
        XCTAssertTrue(item.isHidden, "No HUD on screen: nothing to focus")
        XCTAssertEqual(item.action, #selector(AppDelegate.focusVoiceHUD(_:)))
        XCTAssertTrue(item.target === delegate)

        visible = true
        delegate.refreshStatusItemUIForTesting()
        XCTAssertFalse(item.isHidden, "A visible HUD must be reachable from the status menu")

        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: item.target, from: item))
        XCTAssertEqual(focusRequests, 1)

        visible = false
        delegate.refreshStatusItemUIForTesting()
        XCTAssertTrue(item.isHidden)
    }

    // MARK: - Requirement 2: KeyViewLoopCoordinator in VoiceHUDPanel

    func testVoiceHUDKeyViewLoopUpdatesAcrossVisibilityAndEnablementChanges() {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        XCTAssertFalse(hud.autorecalculatesKeyViewLoop)

        // Hold listening: lockBtn visible, recoverBtn hidden, copyBtn disabled.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .hold))
        XCTAssertEqual(
            hud.keyViewLoopCoordinatorForTesting.activeViews,
            [
                hud.lockButtonForTesting,
                hud.compactButtonForTesting,
                hud.pinButtonForTesting,
                hud.cancelButtonForTesting
            ]
        )
        XCTAssertTrue(hud.initialFirstResponder === hud.lockButtonForTesting)
        XCTAssertTrue(hud.cancelButtonForTesting.nextKeyView === hud.lockButtonForTesting)
        XCTAssertNil(hud.recoverButtonForTesting.nextKeyView)
        XCTAssertNil(hud.copyButtonForTesting.nextKeyView)

        // Locking into Hands-Free removes lockBtn from the loop.
        hud.updateDictationMode(.handsFree)
        XCTAssertEqual(
            hud.keyViewLoopCoordinatorForTesting.activeViews,
            [
                hud.compactButtonForTesting,
                hud.pinButtonForTesting,
                hud.cancelButtonForTesting
            ]
        )
        XCTAssertNil(hud.lockButtonForTesting.nextKeyView)

        // Streaming with transcript enables copyBtn.
        hud.updateState(.streaming(transcript: "Testing loop", modelName: "Apple Speech", mode: .handsFree))
        XCTAssertEqual(
            hud.keyViewLoopCoordinatorForTesting.activeViews,
            [
                hud.copyButtonForTesting,
                hud.compactButtonForTesting,
                hud.pinButtonForTesting,
                hud.cancelButtonForTesting
            ]
        )

        // Recoverable error shows recoverBtn and makes it initialFirstResponder.
        hud.updateState(.error(
            message: "Target changed",
            action: .recoverTranscript(sessionID: VoiceSessionID(), characterCount: 24, recordedAt: Date())
        ))
        let activeErrorLoop = hud.keyViewLoopCoordinatorForTesting.activeViews
        XCTAssertTrue(activeErrorLoop.first === hud.recoverButtonForTesting)
        XCTAssertTrue(hud.initialFirstResponder === hud.recoverButtonForTesting)
        XCTAssertTrue(hud.cancelButtonForTesting.nextKeyView === hud.recoverButtonForTesting)

        // Speaking text view is non-focusable and excluded from KeyViewLoopCoordinator.
        hud.updateState(.speaking(
            text: "Speaking passage for key loop verification",
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 8, totalUTF16Length: 42),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertFalse(hud.speakingTextViewForTesting.acceptsFirstResponder)
        XCTAssertFalse(hud.speakingTextViewForTesting.isEditable)
        XCTAssertFalse(hud.speakingTextViewForTesting.isSelectable)
        XCTAssertFalse(
            hud.keyViewLoopCoordinatorForTesting.activeViews.contains { $0 === hud.speakingTextViewForTesting },
            "Speaking NSTextView must stay excluded from KeyViewLoopCoordinator"
        )
    }

    func testErrorStateClearsCanonicalTranscriptAfterSpeakingAndSuccess() throws {
        _ = NSApplication.shared
        var copiedTexts: [String] = []
        let hud = VoiceHUDPanel(clipboardWriter: { text in
            copiedTexts.append(text)
            return true
        })
        defer { hud.hide() }

        hud.updateState(.speaking(
            text: "Earlier spoken passage",
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 7, totalUTF16Length: 22),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertTrue(hud.copyButtonForTesting.isEnabled)
        XCTAssertTrue(
            hud.keyViewLoopCoordinatorForTesting.activeViews.contains { $0 === hud.copyButtonForTesting }
        )

        // Direct speech failure enters .error without hiding the HUD.
        hud.updateState(.error(message: "Audio route unavailable"))
        XCTAssertFalse(hud.copyButtonForTesting.isEnabled)
        XCTAssertFalse(
            hud.keyViewLoopCoordinatorForTesting.activeViews.contains { $0 === hud.copyButtonForTesting }
        )
        XCTAssertNil(hud.copyButtonForTesting.nextKeyView)

        hud.copyButtonForTesting.performClick(nil)
        let copyAction = try XCTUnwrap(hud.copyButtonForTesting.action)
        XCTAssertTrue(
            NSApplication.shared.sendAction(
                copyAction,
                to: hud.copyButtonForTesting.target,
                from: hud.copyButtonForTesting
            )
        )
        XCTAssertTrue(copiedTexts.isEmpty, "Entering .error after .speaking must not allow copying stale text")

        // Transitioning directly from .success into .error without hide() must also clear canonicalTranscript.
        hud.updateState(.success(text: "Inserted dictation text"))
        XCTAssertTrue(hud.copyButtonForTesting.isEnabled)

        hud.updateState(.error(message: "Speech synthesis failed"))
        XCTAssertFalse(hud.copyButtonForTesting.isEnabled)
        XCTAssertFalse(
            hud.keyViewLoopCoordinatorForTesting.activeViews.contains { $0 === hud.copyButtonForTesting }
        )
        XCTAssertNil(hud.copyButtonForTesting.nextKeyView)

        hud.copyButtonForTesting.performClick(nil)
        XCTAssertTrue(
            NSApplication.shared.sendAction(
                copyAction,
                to: hud.copyButtonForTesting.target,
                from: hud.copyButtonForTesting
            )
        )
        XCTAssertTrue(copiedTexts.isEmpty, "Entering .error after .success must not allow copying stale text")

        // A later .speaking state re-enables Copy with the new text.
        hud.updateState(.speaking(
            text: "Fresh spoken passage",
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: 20),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertTrue(hud.copyButtonForTesting.isEnabled)
        XCTAssertTrue(
            hud.keyViewLoopCoordinatorForTesting.activeViews.contains { $0 === hud.copyButtonForTesting }
        )
        hud.copyButtonForTesting.performClick(nil)
        XCTAssertEqual(copiedTexts, ["Fresh spoken passage"])
    }

    func testRecoverableErrorClearsCanonicalTranscriptWhileKeepingRecoverButtonFocused() throws {
        _ = NSApplication.shared
        var copiedTexts: [String] = []
        let hud = VoiceHUDPanel(clipboardWriter: { text in
            copiedTexts.append(text)
            return true
        })
        defer { hud.hide() }

        hud.updateState(.streaming(
            transcript: "Partial live transcript",
            modelName: "Apple Speech",
            mode: .handsFree
        ))
        XCTAssertTrue(hud.copyButtonForTesting.isEnabled)
        XCTAssertTrue(
            hud.keyViewLoopCoordinatorForTesting.activeViews.contains { $0 === hud.copyButtonForTesting }
        )

        hud.updateState(.error(
            message: "Target changed",
            action: .recoverTranscript(sessionID: VoiceSessionID(), characterCount: 23, recordedAt: Date())
        ))
        XCTAssertFalse(hud.copyButtonForTesting.isEnabled)
        XCTAssertFalse(
            hud.keyViewLoopCoordinatorForTesting.activeViews.contains { $0 === hud.copyButtonForTesting }
        )
        XCTAssertNil(hud.copyButtonForTesting.nextKeyView)
        XCTAssertFalse(hud.recoverButtonForTesting.isHidden)
        XCTAssertTrue(hud.keyViewLoopCoordinatorForTesting.activeViews.first === hud.recoverButtonForTesting)
        XCTAssertTrue(hud.initialFirstResponder === hud.recoverButtonForTesting)

        hud.copyButtonForTesting.performClick(nil)
        let copyAction = try XCTUnwrap(hud.copyButtonForTesting.action)
        XCTAssertTrue(
            NSApplication.shared.sendAction(
                copyAction,
                to: hud.copyButtonForTesting.target,
                from: hud.copyButtonForTesting
            )
        )
        XCTAssertTrue(copiedTexts.isEmpty, "Entering recoverable .error after .streaming must not allow copying stale text")

        // A later .streaming state re-enables Copy with the new transcript.
        hud.updateState(.streaming(
            transcript: "New live transcript",
            modelName: "Apple Speech",
            mode: .handsFree
        ))
        XCTAssertTrue(hud.copyButtonForTesting.isEnabled)
        XCTAssertTrue(
            hud.keyViewLoopCoordinatorForTesting.activeViews.contains { $0 === hud.copyButtonForTesting }
        )
        hud.copyButtonForTesting.performClick(nil)
        XCTAssertEqual(copiedTexts, ["New live transcript"])
    }

    func testSpeakingEscHintReflectsEventTapAvailabilityAndKeyFocus() {
        _ = NSApplication.shared
        var isTapAvailable = false
        var stoppedSpeech = false
        let hud = VoiceHUDPanel(
            clipboardWriter: { _ in true },
            isEscapeTapAvailableProvider: { isTapAvailable }
        )
        hud.onStopSpeaking = { stoppedSpeech = true }
        defer { hud.hide() }

        hud.updateState(.speaking(
            text: "Testing escape hint gating during speech",
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 7, totalUTF16Length: 40),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertTrue(
            hud.escHintBadgeForTesting.isHidden,
            "escHintBadge must be hidden while unfocused when global Escape tap is unavailable"
        )

        // Focusing the HUD reveals escHintBadge because local cancelOperation stops speech.
        XCTAssertTrue(hud.focusForKeyboardInteraction())
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)

        // Resigning key hides escHintBadge again while tap remains unavailable.
        hud.resignKey()
        XCTAssertTrue(hud.escHintBadgeForTesting.isHidden)

        // When global Escape tap is available, escHintBadge is visible even unfocused.
        isTapAvailable = true
        hud.updateState(.speaking(
            text: "Testing escape hint gating during speech",
            progress: SpeechSynthesisProgress(utf16Location: 8, utf16Length: 6, totalUTF16Length: 40),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)

        // Focused Escape stops speech and clears canBecomeKey.
        isTapAvailable = false
        XCTAssertTrue(hud.focusForKeyboardInteraction())
        XCTAssertFalse(hud.escHintBadgeForTesting.isHidden)
        hud.cancelOperation(nil)
        XCTAssertTrue(stoppedSpeech)
        XCTAssertFalse(hud.canBecomeKey)
    }

    // MARK: - Requirement 3: 22x22 pt ThemedButton header controls & DevTypeFocusRing

    func testVoiceHUDHeaderButtonsUse22ptThemedButtonsWithImageOnly() {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        let toggleButtons = [
            hud.pinButtonForTesting,
            hud.compactButtonForTesting
        ]
        let actionButtons = [
            hud.copyButtonForTesting,
            hud.cancelButtonForTesting
        ]

        for button in toggleButtons {
            XCTAssertTrue(button is ThemedButton, "Header toggle buttons must use ThemedButton for shared focus rings")
            XCTAssertEqual(button.imagePosition, .imageOnly)
            XCTAssertEqual(button.accessibilityRole(), .checkBox)
            let fitting = button.fittingSize
            XCTAssertGreaterThanOrEqual(fitting.width, 22)
            XCTAssertGreaterThanOrEqual(fitting.height, 22)
        }

        for button in actionButtons {
            XCTAssertTrue(button is ThemedButton, "Header buttons must use ThemedButton for shared focus rings")
            XCTAssertEqual(button.imagePosition, .imageOnly)
            XCTAssertEqual(button.accessibilityRole(), .button)
            let fitting = button.fittingSize
            XCTAssertGreaterThanOrEqual(fitting.width, 22)
            XCTAssertGreaterThanOrEqual(fitting.height, 22)
        }
    }

    // MARK: - Requirement 4: togglePin & toggleCompact accessibilityValue & capture-safe announcements

    func testTogglePinAndCompactExposeAccessibilityValueAndAllowAnnouncementDuringCapture() {
        _ = NSApplication.shared
        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel, allowDuringCapture: Bool)] = []
        let hud = VoiceHUDPanel(
            clipboardWriter: { _ in true },
            fullAnnouncer: { message, priority, allowDuringCapture in
                announcements.append((message, priority, allowDuringCapture))
            }
        )
        defer { hud.hide() }
        let loc = LocalizationManager.shared

        hud.updateState(.listening(modelName: "Apple Speech", mode: .handsFree))
        XCTAssertTrue(DevTypeAccessibility.isVoiceCaptureActive)
        XCTAssertEqual(hud.pinButtonForTesting.accessibilityRole(), .checkBox)
        XCTAssertEqual(hud.pinButtonForTesting.accessibilityLabel(), loc.s("voice.hud.pin"))
        XCTAssertEqual(hud.pinButtonForTesting.accessibilityValue() as? Int, 0)
        XCTAssertEqual(hud.compactButtonForTesting.accessibilityRole(), .checkBox)
        XCTAssertEqual(hud.compactButtonForTesting.accessibilityLabel(), loc.s("voice.hud.compact"))
        XCTAssertEqual(hud.compactButtonForTesting.accessibilityValue() as? Int, 0)

        announcements.removeAll()
        hud.pinButtonForTesting.performClick(nil)
        XCTAssertEqual(hud.pinButtonForTesting.accessibilityRole(), .checkBox)
        XCTAssertEqual(hud.pinButtonForTesting.accessibilityLabel(), loc.s("voice.hud.pin"))
        XCTAssertEqual(hud.pinButtonForTesting.accessibilityValue() as? Int, 1)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertTrue(announcements[0].allowDuringCapture)
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                announcements[0].message,
                priority: announcements[0].priority,
                allowDuringVoiceCapture: announcements[0].allowDuringCapture,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: true
            )
        )

        hud.compactButtonForTesting.performClick(nil)
        XCTAssertEqual(hud.compactButtonForTesting.accessibilityRole(), .checkBox)
        XCTAssertEqual(hud.compactButtonForTesting.accessibilityLabel(), loc.s("voice.hud.compact"))
        XCTAssertEqual(hud.compactButtonForTesting.accessibilityValue() as? Int, 1)
        XCTAssertEqual(announcements.count, 2)
        XCTAssertTrue(announcements[1].allowDuringCapture)
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                announcements[1].message,
                priority: announcements[1].priority,
                allowDuringVoiceCapture: announcements[1].allowDuringCapture,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: true
            )
        )
    }

    func testCompactModeTemporarilyExpandsForErrorMessagesAndRestoresCompactOnNextState() {
        _ = NSApplication.shared
        DevTypeAccessibility.reduceMotionOverride = true
        defer { DevTypeAccessibility.reduceMotionOverride = nil }

        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        // Enable Compact mode while listening.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .handsFree))
        hud.compactButtonForTesting.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(hud.compactButtonForTesting.accessibilityValue() as? Int, 1)
        XCTAssertTrue(hud.transcriptLabelForTesting.isHidden)
        let compactHeight = hud.frame.height

        // A non-empty multi-line error temporarily reveals transcriptLabel and expands above compact height
        // while preserving the user's Compact mode preference.
        let errorMessage = "Speech synthesis could not start because the selected voice is unavailable on this Mac. Open Settings to choose another voice, or download the voice pack in System Settings before trying again."
        hud.updateState(.error(message: errorMessage))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(hud.transcriptLabelForTesting.isHidden, "Non-empty error must reveal transcriptLabel even in Compact mode")
        XCTAssertEqual(hud.transcriptLabelForTesting.stringValue, errorMessage)
        XCTAssertEqual(hud.compactButtonForTesting.accessibilityValue() as? Int, 1, "Temporary error expansion must preserve Compact mode preference")
        XCTAssertGreaterThan(hud.frame.height, compactHeight, "Compact HUD must expand above baseHeight to fit a multi-line error message")

        // Transitioning to .listening restores hidden compact presentation and compact height.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .handsFree))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(hud.compactButtonForTesting.accessibilityValue() as? Int, 1)
        XCTAssertTrue(hud.transcriptLabelForTesting.isHidden)
        XCTAssertEqual(hud.frame.height, compactHeight, accuracy: 0.5)

        // Transitioning from an expanded compact error into .speaking also restores compact presentation.
        hud.updateState(.error(message: errorMessage))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(hud.transcriptLabelForTesting.isHidden)

        let spokenText = "Speaking passage that should stay hidden when Compact mode is restored."
        hud.updateState(.speaking(
            text: spokenText,
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 8, totalUTF16Length: spokenText.utf16.count),
            isPaused: false,
            voiceName: "Samantha"
        ))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertEqual(hud.compactButtonForTesting.accessibilityValue() as? Int, 1)
        XCTAssertTrue(hud.transcriptLabelForTesting.isHidden)
        XCTAssertTrue(hud.speakingScrollViewForTesting.isHidden)
        XCTAssertEqual(hud.frame.height, compactHeight, accuracy: 0.5)
    }

    func testCompactModeKeepsWhitespaceOnlyErrorCollapsedAndHonorsManualCompactToggleDuringError() {
        _ = NSApplication.shared
        DevTypeAccessibility.reduceMotionOverride = true
        defer { DevTypeAccessibility.reduceMotionOverride = nil }

        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        hud.updateState(.listening(modelName: "Apple Speech", mode: .handsFree))
        hud.compactButtonForTesting.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let compactHeight = hud.frame.height

        // Whitespace-only error must not expand a blank body row in Compact mode.
        hud.updateState(.error(message: "   \n\t  "))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(hud.transcriptLabelForTesting.isHidden)
        XCTAssertEqual(hud.frame.height, compactHeight, accuracy: 0.5)

        // Non-empty error temporarily expands in Compact mode.
        let errorMessage = "Speech synthesis could not start because the selected voice is unavailable on this Mac. Open Settings to choose another voice, or download the voice pack in System Settings before trying again."
        hud.updateState(.error(message: errorMessage))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(hud.transcriptLabelForTesting.isHidden)
        XCTAssertGreaterThan(hud.frame.height, compactHeight)

        // Clicking compactBtn toggles out of Compact mode (stays expanded), and clicking again collapses the error body.
        hud.compactButtonForTesting.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(hud.compactButtonForTesting.accessibilityValue() as? Int, 0)
        XCTAssertFalse(hud.transcriptLabelForTesting.isHidden)
        XCTAssertGreaterThan(hud.frame.height, compactHeight)

        hud.compactButtonForTesting.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(hud.compactButtonForTesting.accessibilityValue() as? Int, 1)
        XCTAssertTrue(hud.transcriptLabelForTesting.isHidden, "Manual compact toggle during an active error must hide transcriptLabel")
        XCTAssertEqual(hud.frame.height, compactHeight, accuracy: 0.5)
    }

    // MARK: - Requirement 5: Speaking, lock, cancel, and recoverable error announcements

    func testVoiceHUDAnnouncesSpeakingTransitionsLockCancelAndRecoverableErrors() {
        _ = NSApplication.shared
        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel, allowDuringCapture: Bool)] = []
        let hud = VoiceHUDPanel(
            clipboardWriter: { _ in true },
            fullAnnouncer: { message, priority, allowDuringCapture in
                announcements.append((message, priority, allowDuringCapture))
            }
        )
        defer { hud.hide() }
        let loc = LocalizationManager.shared

        // Hold -> Hands-Free lock announcement passes during active capture.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .hold))
        announcements.removeAll()
        hud.updateDictationMode(.handsFree)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].message, loc.s("voice.hud.announced.lockedHandsFree"))
        XCTAssertTrue(announcements[0].allowDuringCapture)

        // Dictation cancel announcement.
        var cancelledDictation = false
        hud.onCancelDictation = { cancelledDictation = true }
        announcements.removeAll()
        hud.cancelButtonForTesting.performClick(nil)
        XCTAssertTrue(cancelledDictation)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].message, loc.s("voice.hud.announced.dictationCancelled"))

        // Speaking start, deduplicated progress tick, pause, resume, and stop.
        announcements.removeAll()
        hud.updateState(.speaking(
            text: "Hello world",
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: 11),
            isPaused: false,
            voiceName: "Samantha"
        ))
        hud.updateState(.speaking(
            text: "Hello world",
            progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 5, totalUTF16Length: 11),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].message, loc.s("voice.hud.status.speaking"))

        hud.updateState(.speaking(
            text: "Hello world",
            progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 5, totalUTF16Length: 11),
            isPaused: true,
            voiceName: "Samantha"
        ))
        XCTAssertEqual(announcements.count, 2)
        XCTAssertEqual(announcements[1].message, loc.s("voice.hud.status.paused"))

        hud.updateState(.speaking(
            text: "Hello world",
            progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 5, totalUTF16Length: 11),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertEqual(announcements.count, 3)
        XCTAssertEqual(announcements[2].message, loc.s("voice.hud.status.speaking"))

        var stoppedSpeech = false
        hud.onStopSpeaking = { stoppedSpeech = true }
        hud.cancelButtonForTesting.performClick(nil)
        XCTAssertTrue(stoppedSpeech)
        XCTAssertEqual(announcements.count, 4)
        XCTAssertEqual(announcements[3].message, loc.s("voice.hud.announced.speechStopped"))

        // Recoverable error announces action availability.
        announcements.removeAll()
        let errorMessage = loc.s("voice.error.targetChanged")
        hud.updateState(.error(
            message: errorMessage,
            action: .recoverTranscript(sessionID: VoiceSessionID(), characterCount: 40, recordedAt: Date())
        ))
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].priority, .high)
        XCTAssertTrue(announcements[0].message.contains(errorMessage))
        XCTAssertTrue(
            announcements[0].message.contains(
                loc.s("voice.hud.announced.actionAvailable", loc.s("voice.hud.recover"))
            )
        )
    }

    func testTogglePinCompactAndCancelAllowAnnouncementsDuringSpeechPlayback() {
        _ = NSApplication.shared
        struct RecordedAnnouncement {
            let message: String
            let priority: NSAccessibilityPriorityLevel
            let allowDuringVoiceCapture: Bool
            let allowDuringSpeechPlayback: Bool
        }

        var announcements: [RecordedAnnouncement] = []
        let hud = VoiceHUDPanel(
            clipboardWriter: { _ in true },
            announcer: { message, priority, allowDuringVoiceCapture, allowDuringSpeechPlayback in
                announcements.append(
                    RecordedAnnouncement(
                        message: message,
                        priority: priority,
                        allowDuringVoiceCapture: allowDuringVoiceCapture,
                        allowDuringSpeechPlayback: allowDuringSpeechPlayback
                    )
                )
            }
        )
        defer { hud.hide() }
        let loc = LocalizationManager.shared

        hud.updateState(.speaking(
            text: "Hello world",
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: 11),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        announcements.removeAll()
        hud.pinButtonForTesting.performClick(nil)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].message, loc.s("voice.hud.unpin"))
        XCTAssertEqual(announcements[0].priority, .medium)
        XCTAssertTrue(announcements[0].allowDuringVoiceCapture)
        XCTAssertTrue(announcements[0].allowDuringSpeechPlayback)
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                announcements[0].message,
                priority: announcements[0].priority,
                allowDuringVoiceCapture: announcements[0].allowDuringVoiceCapture,
                allowDuringSpeechPlayback: announcements[0].allowDuringSpeechPlayback,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: false,
                isSpeechPlaybackActive: true
            )
        )

        hud.compactButtonForTesting.performClick(nil)
        XCTAssertEqual(announcements.count, 2)
        XCTAssertEqual(announcements[1].message, loc.s("voice.hud.expand"))
        XCTAssertEqual(announcements[1].priority, .medium)
        XCTAssertTrue(announcements[1].allowDuringVoiceCapture)
        XCTAssertTrue(announcements[1].allowDuringSpeechPlayback)
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                announcements[1].message,
                priority: announcements[1].priority,
                allowDuringVoiceCapture: announcements[1].allowDuringVoiceCapture,
                allowDuringSpeechPlayback: announcements[1].allowDuringSpeechPlayback,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: false,
                isSpeechPlaybackActive: true
            )
        )

        var stoppedSpeech = false
        hud.onStopSpeaking = { stoppedSpeech = true }
        hud.cancelButtonForTesting.performClick(nil)
        XCTAssertTrue(stoppedSpeech)
        XCTAssertEqual(announcements.count, 3)
        XCTAssertEqual(announcements[2].message, loc.s("voice.hud.announced.speechStopped"))
        XCTAssertEqual(announcements[2].priority, .medium)
        XCTAssertTrue(announcements[2].allowDuringVoiceCapture)
        XCTAssertTrue(announcements[2].allowDuringSpeechPlayback)
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                announcements[2].message,
                priority: announcements[2].priority,
                allowDuringVoiceCapture: announcements[2].allowDuringVoiceCapture,
                allowDuringSpeechPlayback: announcements[2].allowDuringSpeechPlayback,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: false,
                isSpeechPlaybackActive: true
            )
        )
    }

    func testVoiceSpeechControllerStopClearsPlaybackSourceSynchronouslyOnMainThread() async throws {
        _ = NSApplication.shared
        DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController")
        defer { DevTypeAccessibility.setSpeechPlaybackActive(false, source: "voiceSpeechController") }

        let backend = HUDAccessibilityTestSpeechBackend()
        let coordinator = SpeechSynthesisCoordinator(
            backend: backend,
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            isEnabledProvider: { true },
            preferredLanguageProvider: { "en-US" }
        )
        let speechController = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { nil }
        )

        await speechController.speak("Verify synchronous stop clears playback flag").value
        let deadline = Date().addingTimeInterval(2)
        while !DevTypeAccessibility.isSpeechPlaybackActive && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        speechController.stop()
        XCTAssertFalse(
            DevTypeAccessibility.isSpeechPlaybackActive,
            "VoiceSpeechController.stop() must clear voiceSpeechController synchronously on the main thread"
        )
        await coordinator.stop()
    }

    // MARK: - Requirement 6: Decorative waveform & diff accessible value

    func testFluidWaveIsHiddenFromAccessibilityAndSuccessDiffExposesCanonicalTranscript() {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        XCTAssertFalse(hud.fluidWaveViewForTesting.isAccessibilityElement())

        let canonical = "Ship the release checklist"
        let segments = [
            TranscriptDiffEngine.Segment(text: "um", isCut: true),
            TranscriptDiffEngine.Segment(text: "Ship the release checklist", isCut: false)
        ]
        hud.updateState(.success(text: canonical, diffSegments: segments))

        XCTAssertEqual(
            hud.transcriptLabelForTesting.accessibilityValue() as? String,
            canonical
        )
        XCTAssertEqual(
            hud.transcriptLabelForTesting.cell?.accessibilityValue() as? String,
            canonical
        )

        // Transitioning to .listening clears both label and cell overrides so VoiceOver reads the placeholder.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .handsFree))
        let placeholder = LocalizationManager.shared.s("voice.hud.placeholder")
        XCTAssertEqual(hud.transcriptLabelForTesting.cell?.accessibilityValue() as? String, placeholder)
        XCTAssertNotEqual(hud.transcriptLabelForTesting.cell?.accessibilityValue() as? String, canonical)

        // Re-apply diff success, then transition to .error and verify cell override clears.
        hud.updateState(.success(text: canonical, diffSegments: segments))
        XCTAssertEqual(hud.transcriptLabelForTesting.cell?.accessibilityValue() as? String, canonical)
        hud.updateState(.error(message: "Delivery failed"))
        XCTAssertEqual(hud.transcriptLabelForTesting.cell?.accessibilityValue() as? String, "Delivery failed")
        XCTAssertNotEqual(hud.transcriptLabelForTesting.cell?.accessibilityValue() as? String, canonical)

        // Re-apply diff success, then hide() and verify cell value clears completely.
        hud.updateState(.success(text: canonical, diffSegments: segments))
        XCTAssertEqual(hud.transcriptLabelForTesting.cell?.accessibilityValue() as? String, canonical)
        hud.hide()
        let hiddenCellValue = hud.transcriptLabelForTesting.cell?.accessibilityValue() as? String ?? ""
        XCTAssertTrue(hiddenCellValue.isEmpty, "hide() must clear transcriptLabel.cell accessibility value")
    }

    func testSpeakingTextViewExposesLocalizedAccessibilityLabelAcrossLanguages() {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            hud.updateState(.speaking(
                text: "Testing localized speaking label",
                progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 7, totalUTF16Length: 32),
                isPaused: false,
                voiceName: "Samantha"
            ))
            let expected = LocalizationManager.shared.s("voice.hud.ax.speakingText")
            XCTAssertFalse(expected.isEmpty)
            XCTAssertEqual(
                hud.speakingTextViewForTesting.accessibilityLabel(),
                expected,
                "speakingTextView must expose localized label in \(language.rawValue)"
            )
        }
    }

    func testSpeakingHighlightAttributesAddUnderlineUnderDifferentiateWithoutColorAndRefreshLive() throws {
        _ = NSApplication.shared
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(differentiateWithoutColor: false))

        let standardAttrs = VoiceHUDPanel.speakingHighlightAttributes()
        XCTAssertNil(standardAttrs[.underlineStyle])
        XCTAssertNil(standardAttrs[.underlineColor])

        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        let passage = "Hello accessible world"
        hud.updateState(.speaking(
            text: passage,
            progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 10, totalUTF16Length: passage.utf16.count),
            isPaused: false,
            voiceName: "Samantha"
        ))
        let storage = try XCTUnwrap(hud.speakingTextViewForTesting.textStorage)
        XCTAssertNil(storage.attribute(.underlineStyle, at: 6, effectiveRange: nil))

        // Enabling Differentiate Without Color adds underline attributes both on the helper and live textStorage.
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(differentiateWithoutColor: true))
        let dwoAttrs = VoiceHUDPanel.speakingHighlightAttributes()
        XCTAssertEqual(dwoAttrs[.underlineStyle] as? Int, NSUnderlineStyle.single.rawValue)
        XCTAssertEqual(dwoAttrs[.underlineColor] as? NSColor, DevTypeTheme.accent)

        XCTAssertEqual(
            storage.attribute(.underlineStyle, at: 6, effectiveRange: nil) as? Int,
            NSUnderlineStyle.single.rawValue
        )
        XCTAssertEqual(
            storage.attribute(.underlineColor, at: 6, effectiveRange: nil) as? NSColor,
            DevTypeTheme.accent
        )
        XCTAssertNil(storage.attribute(.underlineStyle, at: 0, effectiveRange: nil))

        // Disabling Differentiate Without Color removes the underline from the active spoken word.
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(differentiateWithoutColor: false))
        XCTAssertNil(storage.attribute(.underlineStyle, at: 6, effectiveRange: nil))
    }

    func testKeyboardRoundTripThroughRecoveryPopoverReturnsFocusToRecoverButton() {
        _ = NSApplication.shared
        DevTypeAccessibility.reduceMotionOverride = true
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        hud.updateState(.error(
            message: "Rate limited",
            action: .aiErrorDetails(title: "AI Failed", message: "Rate limited", canRetry: true)
        ))
        XCTAssertTrue(hud.focusForKeyboardInteraction())
        XCTAssertEqual(hud.accessibilityCoordinatorForTesting.focusState, .hudFocused)
        XCTAssertFalse(hud.hasScheduledAutoDismissForTesting)

        // Open the recovery popover from keyboard focus; resignKey during presentation must not drop return-focus intent.
        hud.recoverButtonForTesting.performClick(nil)
        XCTAssertEqual(
            hud.accessibilityCoordinatorForTesting.focusState,
            .popoverPresented(returnFocusToHUD: true)
        )
        hud.resignKey()
        XCTAssertEqual(
            hud.accessibilityCoordinatorForTesting.focusState,
            .popoverPresented(returnFocusToHUD: true)
        )
        XCTAssertFalse(hud.hasScheduledAutoDismissForTesting)

        // Escape dismisses the popover, transitions back to hudFocused, focuses recoverBtn, and keeps auto-dismiss paused.
        hud.cancelOperation(nil)
        XCTAssertEqual(hud.accessibilityCoordinatorForTesting.focusState, .hudFocused)
        XCTAssertTrue(hud.initialFirstResponder === hud.recoverButtonForTesting)
        XCTAssertFalse(hud.hasScheduledAutoDismissForTesting)
    }

    func testTextScaleChangeDuringCompactErrorKeepsTheHUDSizedForTheMessage() {
        _ = NSApplication.shared
        DevTypeAccessibility.reduceMotionOverride = true
        defer { DevTypeAccessibility.reduceMotionOverride = nil }

        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        hud.updateState(.listening(modelName: "Apple Speech", mode: .handsFree))
        hud.compactButtonForTesting.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let compactHeight = hud.frame.height

        let errorMessage = "Speech synthesis could not start because the selected voice is unavailable on this Mac. Open Settings to choose another voice, or download the voice pack in System Settings before trying again."
        hud.updateState(.error(message: errorMessage))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertGreaterThan(hud.frame.height, compactHeight)
        XCTAssertTrue(hud.isVisible, "applyTheme only resizes a visible HUD")

        // A text-scale change while the compact-mode error is showing must size for the message,
        // exactly as the error state itself does at the new scale.
        hud.applyTheme(ThemeSnapshot(textScale: 0.9))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(hud.transcriptLabelForTesting.isHidden)
        let heightAfterThemeChange = hud.frame.height

        hud.updateState(.error(message: errorMessage))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(
            heightAfterThemeChange,
            hud.frame.height,
            accuracy: 0.5,
            "A text-scale change during a compact-mode error must keep the HUD sized for the visible message"
        )
    }

    func testProgrammaticPopoverCloseOnStateChangeLetsLaterTerminalStateAutoDismiss() {
        _ = NSApplication.shared
        DevTypeAccessibility.reduceMotionOverride = true
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        hud.updateState(.error(
            message: "Rate limited",
            action: .aiErrorDetails(title: "AI Failed", message: "Rate limited", canRetry: true)
        ))
        hud.recoverButtonForTesting.performClick(nil)
        guard case .popoverPresented = hud.accessibilityCoordinatorForTesting.focusState else {
            return XCTFail("Expected the recovery popover to be presented")
        }

        // A new session closes the popover programmatically; focus ownership must reset right away,
        // not only when (or if) the animated close reaches the popover delegate.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .hold))
        XCTAssertEqual(hud.accessibilityCoordinatorForTesting.focusState, .inactive)

        hud.updateState(.success(text: "Done"))
        XCTAssertTrue(
            hud.hasScheduledAutoDismissForTesting,
            "A terminal state after a programmatically closed popover must schedule auto-dismiss"
        )
    }

    // MARK: - Visualizer animation gating

    func testVoiceHUDGatesVisualizerAnimationsByPlaybackAndTerminalState() {
        _ = NSApplication.shared
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: false))
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        func assertVisualizersEnabled(_ expected: Bool, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertEqual(hud.shouldAnimateVisualizersForTesting, expected, file: file, line: line)
            XCTAssertEqual(hud.isBlobAnimationEnabledForTesting, expected, file: file, line: line)
            XCTAssertEqual(hud.isWaveAnimationEnabledForTesting, expected, file: file, line: line)
            XCTAssertEqual(hud.hasActiveBlobDisplayLinkForTesting, expected, file: file, line: line)
            XCTAssertEqual(hud.hasActiveWaveDisplayLinkForTesting, expected, file: file, line: line)
        }

        // Initial state before presentation is disabled.
        assertVisualizersEnabled(false)

        // Active capture and transcription states enable both visualizers.
        hud.updateState(.listening(modelName: "Apple Speech", mode: .handsFree))
        assertVisualizersEnabled(true)

        hud.updateState(.streaming(transcript: "Hello", modelName: "Apple Speech", mode: .handsFree))
        assertVisualizersEnabled(true)

        hud.updateState(.transcribing(modelName: "Apple Speech"))
        assertVisualizersEnabled(true)

        // Unpaused speech enables both visualizers.
        let progress = SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: 11)
        hud.updateState(.speaking(
            text: "Hello world",
            progress: progress,
            isPaused: false,
            voiceName: "Samantha"
        ))
        assertVisualizersEnabled(true)

        // Paused speech stops both display links and stays still across theme updates.
        hud.updateState(.speaking(
            text: "Hello world",
            progress: progress,
            isPaused: true,
            voiceName: "Samantha"
        ))
        assertVisualizersEnabled(false)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(increaseContrast: true, reduceMotion: false))
        assertVisualizersEnabled(false)

        // Resuming speech re-enables both visualizers.
        hud.updateState(.speaking(
            text: "Hello world",
            progress: progress,
            isPaused: false,
            voiceName: "Samantha"
        ))
        assertVisualizersEnabled(true)

        // Terminal states disable both visualizers.
        hud.updateState(.success(text: "Done"))
        assertVisualizersEnabled(false)

        hud.updateState(.listening(modelName: "Apple Speech", mode: .handsFree))
        assertVisualizersEnabled(true)

        hud.updateState(.error(message: "Delivery failed"))
        assertVisualizersEnabled(false)

        // Pinning a static terminal HUD preserves the disabled state.
        hud.pinButtonForTesting.performClick(nil)
        assertVisualizersEnabled(false)

        // Unpinning, hiding, and re-pinning a hidden HUD must not restart display links.
        hud.pinButtonForTesting.performClick(nil)
        hud.hide()
        assertVisualizersEnabled(false)
        XCTAssertFalse(hud.isVisible)

        hud.pinButtonForTesting.performClick(nil)
        assertVisualizersEnabled(false)
    }

    func testVoiceHUDReduceMotionSuppressesDisplayLinksEvenInActiveStates() {
        _ = NSApplication.shared
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(reduceMotion: true))
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        hud.updateState(.listening(modelName: "Apple Speech", mode: .handsFree))
        XCTAssertTrue(hud.shouldAnimateVisualizersForTesting)
        XCTAssertTrue(hud.isBlobAnimationEnabledForTesting)
        XCTAssertTrue(hud.isWaveAnimationEnabledForTesting)
        XCTAssertFalse(hud.hasActiveBlobDisplayLinkForTesting)
        XCTAssertFalse(hud.hasActiveWaveDisplayLinkForTesting)

        let progress = SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: 11)
        hud.updateState(.speaking(
            text: "Hello world",
            progress: progress,
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertTrue(hud.shouldAnimateVisualizersForTesting)
        XCTAssertFalse(hud.hasActiveBlobDisplayLinkForTesting)
        XCTAssertFalse(hud.hasActiveWaveDisplayLinkForTesting)

        hud.updateState(.speaking(
            text: "Hello world",
            progress: progress,
            isPaused: true,
            voiceName: "Samantha"
        ))
        XCTAssertFalse(hud.shouldAnimateVisualizersForTesting)
        XCTAssertFalse(hud.isBlobAnimationEnabledForTesting)
        XCTAssertFalse(hud.isWaveAnimationEnabledForTesting)
        XCTAssertFalse(hud.hasActiveBlobDisplayLinkForTesting)
        XCTAssertFalse(hud.hasActiveWaveDisplayLinkForTesting)
    }

    // MARK: - Requirement 7: Recovery popover & recovered window key loops and announcements

    func testVoiceRecoveryPopoverWiresKeyViewLoopInitialFirstResponderAndDiscardAnnouncement() throws {
        _ = NSApplication.shared
        let transcript = "Recovered transcript text"
        let session = makeRecoverableSession(text: transcript)
        let loc = LocalizationManager.shared

        let vc = VoiceRecoveryPopoverViewController(
            content: .recoveredTranscript(session: session, text: transcript),
            onCopy: { _ in },
            onInsert: { _, _ in },
            onDiscard: { _ in },
            onRetry: {},
            onClose: {}
        )
        let window = NSWindow(contentViewController: vc)
        vc.configureKeyViewLoop(in: window)

        let views = descendants(of: vc.view)
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let buttons = views.compactMap { $0 as? NSButton }
        let discardBtn = try XCTUnwrap(buttons.first { $0.title == loc.s("voice.recovery.discard") })
        let copyBtn = try XCTUnwrap(buttons.first { $0.title == loc.s("common.copy") })
        let insertBtn = try XCTUnwrap(buttons.first { $0.title == loc.s("voice.recovery.insertHere") })

        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === textView)
        XCTAssertEqual(
            vc.keyViewLoopCoordinator.activeViews,
            [textView, discardBtn, copyBtn, insertBtn]
        )
        XCTAssertTrue(textView.nextKeyView === discardBtn)
        XCTAssertTrue(discardBtn.nextKeyView === copyBtn)
        XCTAssertTrue(copyBtn.nextKeyView === insertBtn)
        XCTAssertTrue(insertBtn.nextKeyView === textView)

        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        let controller = VoiceRecoveryPopoverController(
            announcer: { message, priority in
                announcements.append((message, priority))
            },
            onDiscard: { _ in true }
        )
        controller.handleDiscard(session: session)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].message, loc.s("voice.recovery.announced.discarded"))
        XCTAssertEqual(announcements[0].priority, .medium)
    }

    func testRecoveredDictationWindowWiresKeyViewLoopInitialFirstResponderAndDeleteAnnouncement() throws {
        _ = NSApplication.shared
        let session = makeRecoverableSession(text: "Retained dictation transcript")
        let loc = LocalizationManager.shared
        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        var removedEventID: UUID?
        let eventID = UUID()

        let controller = RecoveredDictationWindowController(
            session: session,
            activityEventID: eventID,
            announcer: { message, priority in
                announcements.append((message, priority))
            },
            discardHandler: { _ in true },
            removeActivityEventHandler: { removedEventID = $0 }
        )
        let window = try XCTUnwrap(controller.window)
        let root = try XCTUnwrap(window.contentView)
        let views = descendants(of: root)
        let textView = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let buttons = views.compactMap { $0 as? NSButton }
        let deleteBtn = try XCTUnwrap(buttons.first { $0.title == loc.s("common.delete") })
        let closeBtn = try XCTUnwrap(buttons.first { $0.title == loc.s("common.close") })
        let insertBtn = try XCTUnwrap(buttons.first { $0.title == loc.s("activity.recovery.insertPreviousApp") })
        let copyBtn = try XCTUnwrap(buttons.first { $0.title == loc.s("common.copy") })

        XCTAssertFalse(window.autorecalculatesKeyViewLoop)
        XCTAssertTrue(window.initialFirstResponder === textView)
        XCTAssertEqual(
            controller.keyViewLoopCoordinatorForTesting.activeViews,
            [textView, deleteBtn, closeBtn, insertBtn, copyBtn]
        )
        XCTAssertTrue(textView.nextKeyView === deleteBtn)
        XCTAssertTrue(deleteBtn.nextKeyView === closeBtn)
        XCTAssertTrue(closeBtn.nextKeyView === insertBtn)
        XCTAssertTrue(insertBtn.nextKeyView === copyBtn)
        XCTAssertTrue(copyBtn.nextKeyView === textView)

        XCTAssertTrue(controller.performConfirmedDeletion())
        XCTAssertEqual(removedEventID, eventID)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].message, loc.s("activity.recovery.announced.deleted"))
        XCTAssertEqual(announcements[0].priority, .medium)
    }

    func testVoiceHUDAccessibilityLocalizationKeysExistInAllLanguages() {
        let keys = [
            "voice.hud.ax.speakingText",
            "voice.hud.announced.lockedHandsFree",
            "voice.hud.announced.dictationCancelled",
            "voice.hud.announced.speechStopped",
            "voice.hud.announced.actionAvailable",
            "voice.recovery.announced.discarded",
            "activity.recovery.announced.deleted"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "Missing \(key) in \(language.rawValue)")
            }
            if let format = table["voice.hud.announced.actionAvailable"] {
                XCTAssertTrue(
                    format.contains("%@"),
                    "voice.hud.announced.actionAvailable in \(language.rawValue) must include %@"
                )
            }
        }
    }
}

private final class HUDAccessibilityTestSpeechBackend: SpeechSynthesizingBackend, @unchecked Sendable {
    func setEventHandler(_ handler: (@Sendable (SessionGeneration, UInt64, SpeechSynthesisDelegateEvent) -> Void)?) {}

    func availableVoices() -> [SynthesisVoiceCandidate] {
        [
            SynthesisVoiceCandidate(
                identifier: "com.apple.voice.compact.en-US.Samantha",
                name: "Samantha",
                language: "en-US"
            )
        ]
    }

    func speak(
        text: String,
        voiceIdentifier: String,
        rate: Float,
        pitchMultiplier: Float,
        volume: Float,
        generation: SessionGeneration
    ) -> Bool {
        true
    }

    func pause() -> Bool {
        true
    }

    func resume() -> Bool {
        true
    }

    @discardableResult
    func stopImmediately() -> Bool {
        true
    }
}
