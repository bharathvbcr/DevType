import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

@MainActor
final class CoreUXRegressionTests: XCTestCase {
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants(of: $0) }
    }

    private func restore(_ value: Any?, forKey key: String, in defaults: UserDefaults) {
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    func testHomePauseButtonTogglesTheCanonicalEngineState() throws {
        let defaults = UserDefaults.standard
        let canonicalKey = ProcessIdentity.userPausedDefaultsKey
        let legacyKey = "devtype.expansionPaused"
        let oldCanonical = defaults.object(forKey: canonicalKey)
        let oldLegacy = defaults.object(forKey: legacyKey)
        let engine = EventTapEngine()
        defer {
            restore(oldCanonical, forKey: canonicalKey, in: defaults)
            restore(oldLegacy, forKey: legacyKey, in: defaults)
        }

        defaults.removeObject(forKey: legacyKey)
        engine.isEnabled = false
        let controller = HomeViewController(engine: engine, resumeTap: {})
        let buttons = descendants(of: controller.view).compactMap { $0 as? NSButton }
        let pauseButton = try XCTUnwrap(buttons.first {
            $0.action == NSSelectorFromString("statusActionTapped")
        })

        pauseButton.performClick(nil)

        XCTAssertTrue(engine.isEnabled, "Home Resume must change the running engine, not a second defaults key")
        XCTAssertFalse(defaults.bool(forKey: canonicalKey), "The engine owns the persisted inverse pause flag")
        XCTAssertNil(defaults.object(forKey: legacyKey), "Home must retire its disconnected pause key")
    }

    func testHomeUsesThePreferencesHeadingAndPinsItsDocumentToTheViewport() throws {
        _ = NSApplication.shared
        let controller = HomeViewController(engine: EventTapEngine(), resumeTap: {})
        let scroll = try XCTUnwrap(controller.view as? NSScrollView)
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 720, height: 620))
        window.contentView?.layoutSubtreeIfNeeded()
        scroll.layoutSubtreeIfNeeded()

        let labels = descendants(of: scroll).compactMap { $0 as? NSTextField }
        XCTAssertFalse(
            labels.contains { $0.stringValue == LocalizationManager.shared.s("prefs.tab.home") },
            "Preferences already renders the page heading outside the Home scroll view"
        )
        XCTAssertFalse(
            labels.contains { $0.stringValue == LocalizationManager.shared.s("prefs.tab.home.subtitle") },
            "Preferences already renders the page subtitle outside the Home scroll view"
        )

        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(document.frame.width, scroll.contentView.bounds.width, accuracy: 0.5)
    }

    func testSynchronousLocalAIPreviewCompletesBeforePresentationReturns() throws {
        _ = NSApplication.shared
        AIPreviewPanel.close()
        defer { AIPreviewPanel.close() }

        AIPreviewPanel.present(
            input: "**bold**",
            kind: .removeMarkdown,
            sourceApp: nil,
            onReplace: { _, _ in XCTFail("Presenting a preview must not replace automatically") }
        )

        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? NSPanel }.first { panel in
            guard panel.isVisible, let content = panel.contentView else { return false }
            return !self.descendants(of: content).compactMap { $0 as? NSTextView }.isEmpty
        })
        let views = descendants(of: try XCTUnwrap(panel.contentView))
        let result = try XCTUnwrap(views.compactMap { $0 as? NSTextView }.first)
        let spinner = try XCTUnwrap(views.compactMap { $0 as? NSProgressIndicator }.first)
        let replace = try XCTUnwrap(views.compactMap { $0 as? NSButton }.first {
            $0.action == NSSelectorFromString("replaceTapped")
        })

        XCTAssertEqual(result.string, "bold")
        XCTAssertTrue(spinner.isHidden)
        XCTAssertTrue(replace.isEnabled)
    }

    func testVoiceHUDCopyPreservesTheExactCanonicalTranscript() throws {
        _ = NSApplication.shared
        var copied: String?
        let hud = VoiceHUDPanel(clipboardWriter: {
            copied = $0
            return true
        })
        defer {
            ToastPanel.dismiss()
            hud.hide()
        }
        let text = String(repeating: "Long dictation 🧪 ", count: 12) + "\nsecond\tline"
        let segments = [
            TranscriptDiffEngine.Segment(text: "Long", isCut: false),
            TranscriptDiffEngine.Segment(text: "discarded", isCut: true)
        ]
        let copy = try XCTUnwrap(descendants(of: try XCTUnwrap(hud.contentView))
            .compactMap { $0 as? NSButton }
            .first { $0.action == NSSelectorFromString("copyTranscript") })

        hud.updateState(.success(text: text, diffSegments: segments))
        copy.performClick(nil)

        XCTAssertEqual(copied, text, "Copy must preserve length, whitespace, Unicode, and the final text behind a diff")
    }

    func testVoiceHUDCompactButtonExposesItsCurrentActionToAssistiveTechnology() throws {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel()
        defer { hud.hide() }
        let buttons = descendants(of: try XCTUnwrap(hud.contentView))
            .compactMap { $0 as? NSButton }
        let compact = try XCTUnwrap(buttons.first {
            $0.action == NSSelectorFromString("toggleCompact")
        })
        let localization = LocalizationManager.shared

        // The binary header toggles are checkboxes with a stable label and a 0/1 value; every
        // other control stays a button.
        let toggles = VoiceAccessibilityAudit.headerToggleIdentifiers
        for button in buttons {
            let isToggle = toggles.contains(button.identifier?.rawValue ?? "")
            XCTAssertEqual(button.accessibilityRole(), isToggle ? .checkBox : .button)
        }
        XCTAssertEqual(compact.toolTip, localization.s("voice.hud.compact"))
        XCTAssertEqual(compact.accessibilityLabel(), localization.s("voice.hud.compact"))
        XCTAssertEqual(compact.accessibilityValue() as? Int, 0)

        compact.performClick(nil)

        let expandTitle = localization.s("voice.hud.expand")
        XCTAssertNotEqual(expandTitle, "voice.hud.expand", "The inverse compact action must be localized")
        XCTAssertEqual(compact.toolTip, expandTitle)
        XCTAssertEqual(compact.accessibilityLabel(), localization.s("voice.hud.compact"))
        XCTAssertEqual(compact.accessibilityValue() as? Int, 1)
    }

    func testPinningCancelsAnAlreadyScheduledTerminalDismiss() throws {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel()
        defer { hud.hide() }
        let pin = try XCTUnwrap(descendants(of: try XCTUnwrap(hud.contentView))
            .compactMap { $0 as? NSButton }
            .first { $0.action == NSSelectorFromString("togglePin") })

        hud.updateState(.success(text: "complete"))
        pin.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(
            VoiceHUDPresentationTiming.successHoldDuration
                + VoiceHUDPresentationTiming.fadeOutDuration
                + 0.2
        ))

        XCTAssertTrue(hud.isVisible, "Pinning must invalidate a terminal-state dismiss already in flight")
    }

    func testUnpinningAnActiveRecordingDoesNotScheduleATerminalDismiss() throws {
        _ = NSApplication.shared
        let hud = VoiceHUDPanel()
        defer {
            hud.updateState(.success(text: "")) // stops the recording timer
            hud.hide()
        }
        let pin = try XCTUnwrap(descendants(of: try XCTUnwrap(hud.contentView))
            .compactMap { $0 as? NSButton }
            .first { $0.action == NSSelectorFromString("togglePin") })

        pin.performClick(nil)
        hud.updateState(.listening(modelName: "Test Engine"))
        pin.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(
            VoiceHUDPresentationTiming.successHoldDuration
                + VoiceHUDPresentationTiming.fadeOutDuration
                + 0.2
        ))

        XCTAssertTrue(hud.isVisible, "Unpinning while listening must not apply a success-state timeout")
    }

    func testPinningDuringTerminalFadeInvalidatesItsCompletion() throws {
        _ = NSApplication.shared
        VoiceHUDPresentationTiming.successHoldDuration = 0.05
        VoiceHUDPresentationTiming.fadeOutDuration = 2.0
        defer {
            VoiceHUDPresentationTiming.resetToDefaults()
        }

        let hud = VoiceHUDPanel()
        defer { hud.hide() }
        let pin = try XCTUnwrap(descendants(of: try XCTUnwrap(hud.contentView))
            .compactMap { $0 as? NSButton }
            .first { $0.action == NSSelectorFromString("togglePin") })

        hud.updateState(.success(text: "complete"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        pin.performClick(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        XCTAssertTrue(hud.isVisible, "Pinning during the fade must invalidate its pending orderOut")
        XCTAssertEqual(hud.alphaValue, 1, accuracy: 0.001)
    }

    func testVoiceHUDAnnouncesStateTransitionsWithPrioritiesAndDeduplication() {
        _ = NSApplication.shared
        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        let hud = VoiceHUDPanel(announcer: { message, priority in
            announcements.append((message, priority))
        })
        defer { hud.hide() }

        let loc = LocalizationManager.shared

        // Repeated `.listening` phases (preparing -> capturing) announce once at `.low`.
        hud.updateState(.listening(modelName: "Apple Speech"))
        XCTAssertTrue(DevTypeAccessibility.isVoiceCaptureActive)
        hud.updateState(.listening(modelName: "Apple Speech"))
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].message, loc.s("voice.hud.status.listening"))
        XCTAssertEqual(announcements[0].priority, .low)

        // Live streaming partials remain silent and keep voice capture active.
        hud.updateState(.streaming(transcript: "Hello", modelName: "Apple Speech"))
        hud.updateStreamingTranscript("Hello world")
        XCTAssertTrue(DevTypeAccessibility.isVoiceCaptureActive)
        XCTAssertEqual(announcements.count, 1)

        // Repeated `.transcribing` phases clear capture and announce once at `.medium`.
        hud.updateState(.transcribing(modelName: "Apple Speech"))
        XCTAssertFalse(DevTypeAccessibility.isVoiceCaptureActive)
        hud.updateState(.transcribing(modelName: "Apple Speech"))
        hud.updateState(.transcribing(modelName: "Apple Speech"))
        XCTAssertEqual(announcements.count, 2)
        XCTAssertEqual(announcements[1].message, loc.s("voice.hud.status.polishing"))
        XCTAssertEqual(announcements[1].priority, .medium)

        // `.success` announces once with a bounded preview at `.medium`, suppressing diff refinement duplicates.
        let longText = String(repeating: "word ", count: 30)
        hud.updateState(.success(text: longText))
        hud.updateState(.success(text: longText, diffSegments: [
            TranscriptDiffEngine.Segment(text: "word", isCut: false),
            TranscriptDiffEngine.Segment(text: "um", isCut: true)
        ]))
        XCTAssertFalse(DevTypeAccessibility.isVoiceCaptureActive)
        XCTAssertEqual(announcements.count, 3)
        XCTAssertEqual(announcements[2].priority, .medium)
        XCTAssertTrue(announcements[2].message.hasPrefix(loc.s("voice.hud.status.inserted")))
        XCTAssertTrue(announcements[2].message.hasSuffix("…"))
        XCTAssertLessThanOrEqual(
            announcements[2].message.count,
            loc.s("voice.hud.status.inserted").count + 2 + 100
        )

        // `.error` announces at `.high` priority and deduplicates identical consecutive errors.
        let errorMessage = loc.s("voice.error.noSpeech")
        hud.updateState(.error(message: errorMessage))
        hud.updateState(.error(message: errorMessage))
        XCTAssertFalse(DevTypeAccessibility.isVoiceCaptureActive)
        XCTAssertEqual(announcements.count, 4)
        XCTAssertEqual(announcements[3].message, "\(loc.s("voice.hud.status.failed")). \(errorMessage)")
        XCTAssertEqual(announcements[3].priority, .high)
    }

    func testVoiceHUDHideResetsAnnouncementStateAndCaptureFlag() {
        _ = NSApplication.shared
        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel)] = []
        let hud = VoiceHUDPanel(announcer: { message, priority in
            announcements.append((message, priority))
        })
        defer { hud.hide() }

        hud.updateState(.listening(modelName: "Apple Speech"))
        XCTAssertTrue(DevTypeAccessibility.isVoiceCaptureActive)
        XCTAssertEqual(announcements.count, 1)

        hud.hide()
        XCTAssertFalse(DevTypeAccessibility.isVoiceCaptureActive)

        // Starting a new session after `hide()` must announce `.listening` again.
        hud.updateState(.listening(modelName: "Apple Speech"))
        XCTAssertTrue(DevTypeAccessibility.isVoiceCaptureActive)
        XCTAssertEqual(announcements.count, 2)
        XCTAssertEqual(announcements[1].priority, .low)
    }

    func testAccessibilityAnnouncementGuardsRespectVoiceOverAndCaptureState() {
        XCTAssertFalse(
            DevTypeAccessibility.shouldPostAnnouncement(
                "",
                priority: .high,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: false
            )
        )
        XCTAssertFalse(
            DevTypeAccessibility.shouldPostAnnouncement(
                "Listening",
                priority: .high,
                isVoiceOverEnabled: false,
                isVoiceCaptureActive: false
            )
        )
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                "Listening",
                priority: .low,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: false
            )
        )
        XCTAssertFalse(
            DevTypeAccessibility.shouldPostAnnouncement(
                "Copied!",
                priority: .medium,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: true
            )
        )
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                "Copied!",
                priority: .medium,
                allowDuringVoiceCapture: true,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: true
            )
        )
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                "Failed. No speech detected",
                priority: .high,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: true
            )
        )
        XCTAssertFalse(
            DevTypeAccessibility.shouldPostAnnouncement(
                "Copied!",
                priority: .medium,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: false,
                isSpeechPlaybackActive: true
            )
        )
        XCTAssertFalse(
            DevTypeAccessibility.shouldPostAnnouncement(
                "Speaking",
                priority: .low,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: false,
                isSpeechPlaybackActive: true
            )
        )
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                "Speaking",
                priority: .low,
                allowDuringSpeechPlayback: true,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: false,
                isSpeechPlaybackActive: true
            )
        )
        XCTAssertTrue(
            DevTypeAccessibility.shouldPostAnnouncement(
                "Failed. Speech unavailable",
                priority: .high,
                isVoiceOverEnabled: true,
                isVoiceCaptureActive: false,
                isSpeechPlaybackActive: true
            )
        )
    }

    func testAccessibilitySpeechPlaybackTracksIndependentSources() {
        let primarySource = "test.speech.primary"
        let auditionSource = "test.speech.audition"
        defer {
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: primarySource)
            DevTypeAccessibility.setSpeechPlaybackActive(false, source: auditionSource)
        }

        XCTAssertFalse(DevTypeAccessibility.isSpeechPlaybackActive)

        DevTypeAccessibility.setSpeechPlaybackActive(true, source: primarySource)
        DevTypeAccessibility.setSpeechPlaybackActive(true, source: auditionSource)
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        // Stopping one playback source must not clear suppression while another source is still active.
        DevTypeAccessibility.setSpeechPlaybackActive(false, source: auditionSource)
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)

        DevTypeAccessibility.setSpeechPlaybackActive(false, source: primarySource)
        XCTAssertFalse(DevTypeAccessibility.isSpeechPlaybackActive)
    }

    func testVoiceHUDAnnouncesSpeakingAndPausedTransitionsAndClearsFlagOnHide() {
        _ = NSApplication.shared
        var announcements: [(message: String, priority: NSAccessibilityPriorityLevel, allowDuringSpeechPlayback: Bool)] = []
        let hud = VoiceHUDPanel(announcerWithSpeechOverride: { message, priority, allowDuringSpeechPlayback in
            announcements.append((message, priority, allowDuringSpeechPlayback))
        })
        defer { hud.hide() }

        let loc = LocalizationManager.shared
        let text = "Hello offline speech"

        // Word-progress updates while `.speaking` must deduplicate to a single `.low` announcement
        // with `allowDuringSpeechPlayback: true`.
        hud.updateState(.speaking(
            text: text,
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: text.utf16.count),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)
        hud.updateState(.speaking(
            text: text,
            progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: text.utf16.count),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertEqual(announcements.count, 1)
        XCTAssertEqual(announcements[0].message, loc.s("voice.hud.status.speaking"))
        XCTAssertEqual(announcements[0].priority, .low)
        XCTAssertTrue(announcements[0].allowDuringSpeechPlayback)

        // Transitioning to `.paused` clears the HUD playback flag and announces once at `.medium`.
        hud.updateState(.speaking(
            text: text,
            progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: text.utf16.count),
            isPaused: true,
            voiceName: "Samantha"
        ))
        XCTAssertFalse(DevTypeAccessibility.isSpeechPlaybackActive)
        hud.updateState(.speaking(
            text: text,
            progress: SpeechSynthesisProgress(utf16Location: 6, utf16Length: 7, totalUTF16Length: text.utf16.count),
            isPaused: true,
            voiceName: "Samantha"
        ))
        XCTAssertEqual(announcements.count, 2)
        XCTAssertEqual(announcements[1].message, loc.s("voice.hud.status.paused"))
        XCTAssertEqual(announcements[1].priority, .medium)
        XCTAssertFalse(announcements[1].allowDuringSpeechPlayback)

        // Resuming playback re-enables suppression and announces `.speaking` again.
        hud.updateState(.speaking(
            text: text,
            progress: SpeechSynthesisProgress(utf16Location: 14, utf16Length: 6, totalUTF16Length: text.utf16.count),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)
        XCTAssertEqual(announcements.count, 3)
        XCTAssertEqual(announcements[2].message, loc.s("voice.hud.status.speaking"))
        XCTAssertEqual(announcements[2].priority, .low)
        XCTAssertTrue(announcements[2].allowDuringSpeechPlayback)

        // Hiding the HUD clears the speech playback flag and resets deduplication for the next session.
        hud.hide()
        XCTAssertFalse(DevTypeAccessibility.isSpeechPlaybackActive)

        hud.updateState(.speaking(
            text: text,
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: text.utf16.count),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertTrue(DevTypeAccessibility.isSpeechPlaybackActive)
        XCTAssertEqual(announcements.count, 4)
        XCTAssertEqual(announcements[3].message, loc.s("voice.hud.status.speaking"))
        XCTAssertEqual(announcements[3].priority, .low)
        XCTAssertTrue(announcements[3].allowDuringSpeechPlayback)
    }
}
