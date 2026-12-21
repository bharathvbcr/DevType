import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class ExpansionAccessibilityAnnouncerTests: XCTestCase {

    private struct PostedAnnouncement: Equatable {
        let message: String
        let priority: NSAccessibilityPriorityLevel
        let allowDuringVoiceCapture: Bool
    }

    private final class ManualScheduler {
        private var pending: [() -> Void] = []

        func schedule(_ delay: TimeInterval, block: @escaping () -> Void) -> () -> Void {
            let index = pending.count
            var cancelled = false
            pending.append {
                if !cancelled {
                    block()
                }
            }
            return {
                cancelled = true
                _ = index
            }
        }

        func flushAll() {
            let blocks = pending
            pending.removeAll()
            for block in blocks {
                block()
            }
        }
    }

    private var savedLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        savedLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        if let savedLanguage {
            LocalizationManager.shared.language = savedLanguage
        }
        super.tearDown()
    }

    private func makeAnnouncer(
        verbosity: @escaping () -> VoiceOverFeedbackVerbosity = { .all },
        refusalCooldown: TimeInterval = 1.0,
        now: @escaping () -> Date = Date.init
    ) -> (ExpansionAccessibilityAnnouncer, ManualScheduler, () -> [PostedAnnouncement]) {
        let scheduler = ManualScheduler()
        var posted: [PostedAnnouncement] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0.25,
            post: { message, priority, allowDuringVoiceCapture in
                posted.append(
                    PostedAnnouncement(
                        message: message,
                        priority: priority,
                        allowDuringVoiceCapture: allowDuringVoiceCapture
                    )
                )
            },
            schedule: { delay, block in
                scheduler.schedule(delay, block: block)
            }
        )
        let announcer = ExpansionAccessibilityAnnouncer(
            coordinator: coordinator,
            localization: .shared,
            verbosityProvider: verbosity,
            refusalCooldown: refusalCooldown,
            now: now
        )
        return (announcer, scheduler, { posted })
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    // MARK: - Secret redaction & bounded titles

    func testSecretSnippetNeverLeaksTitleTriggerOrPayload() {
        let secret = SnippetModel(
            title: "Production DB Password",
            label: "Prod DB Secret",
            triggerKeyword: ";dbpass",
            replacementText: "s3cr3t-v4lu3-do-not-speak",
            isSecret: true
        )
        let (announcer, _, posted) = makeAnnouncer()
        announcer.announceExpansionSucceeded(secret)

        XCTAssertEqual(posted().count, 1)
        let message = posted()[0].message
        XCTAssertEqual(message, LocalizationManager.shared.s("ax.announce.expansion.secretSucceeded"))
        XCTAssertFalse(message.contains("Production DB Password"))
        XCTAssertFalse(message.contains("Prod DB Secret"))
        XCTAssertFalse(message.contains(";dbpass"))
        XCTAssertFalse(message.contains("s3cr3t"))
        XCTAssertEqual(posted()[0].priority, .medium)
    }

    func testNonSecretSnippetUsesBoundedTitleAndNeverLeaksTriggerOrBody() {
        let (announcer, _, posted) = makeAnnouncer()

        let titled = SnippetModel(
            title: "Email Sign-off",
            triggerKeyword: ";sig",
            replacementText: "Very long confidential email signature body"
        )
        announcer.announceExpansionSucceeded(titled)
        XCTAssertEqual(posted().last?.message, "Expanded Email Sign-off")
        XCTAssertFalse(posted().last?.message.contains(";sig") ?? true)
        XCTAssertFalse(posted().last?.message.contains("confidential") ?? true)

        let untitled = SnippetModel(
            title: "   ",
            label: "",
            triggerKeyword: ";hidden-trigger",
            replacementText: "Expanded body text"
        )
        announcer.announceExpansionSucceeded(untitled)
        XCTAssertEqual(posted().last?.message, LocalizationManager.shared.s("ax.announce.expansion.succeeded"))
        XCTAssertFalse(posted().last?.message.contains(";hidden-trigger") ?? true)
        XCTAssertFalse(posted().last?.message.contains("Expanded body text") ?? true)

        let longTitle = String(repeating: "A", count: 120)
        let longSnippet = SnippetModel(
            title: longTitle,
            triggerKeyword: ";long",
            replacementText: "body"
        )
        let bounded = ExpansionAccessibilityAnnouncer.boundedDisplayTitle(for: longSnippet)
        XCTAssertEqual(bounded?.count, ExpansionAccessibilityAnnouncer.maxAnnouncedTitleLength)
        XCTAssertTrue(bounded?.hasSuffix("…") == true)
    }

    // MARK: - Refusals & cooldown rate-limiting

    func testRefusalsAnnounceHighPriorityAndRateLimitRepeatedIdenticalReasons() {
        var clock = Date(timeIntervalSince1970: 1_000)
        let (announcer, _, posted) = makeAnnouncer(refusalCooldown: 1.0, now: { clock })

        for reason in ExpansionRefusalReason.allCases {
            let message = ExpansionAccessibilityAnnouncer.expansionRefusedMessage(for: reason)
            XCTAssertFalse(message.isEmpty, "Missing message for \(reason)")
        }

        announcer.announceExpansionRefused(.secureInputLive)
        XCTAssertEqual(posted().count, 1)
        XCTAssertEqual(posted()[0].priority, .high)
        XCTAssertEqual(
            posted()[0].message,
            LocalizationManager.shared.s("ax.announce.expansion.refused.secureInput")
        )

        // Rapid identical refusal within cooldown is suppressed.
        clock = clock.addingTimeInterval(0.2)
        announcer.announceExpansionRefused(.secureInputLive)
        XCTAssertEqual(posted().count, 1)

        // Different refusal reason announces immediately.
        announcer.announceExpansionRefused(.focusMoved)
        XCTAssertEqual(posted().count, 2)
        XCTAssertEqual(posted()[1].priority, .high)

        // Same reason again after cooldown expires announces again.
        clock = clock.addingTimeInterval(1.5)
        announcer.announceExpansionRefused(.focusMoved)
        XCTAssertEqual(posted().count, 3)

        // Pipeline refusal and silent failure announce distinct localized messages at high priority.
        announcer.announceExpansionRefused(.pipelineRefused)
        XCTAssertEqual(posted().count, 4)
        XCTAssertEqual(posted()[3].priority, .high)
        XCTAssertEqual(
            posted()[3].message,
            LocalizationManager.shared.s("ax.announce.expansion.refused.pipelineRefused")
        )

        announcer.announceExpansionRefused(.pipelineFailedSilent)
        XCTAssertEqual(posted().count, 5)
        XCTAssertEqual(posted()[4].priority, .high)
        XCTAssertEqual(
            posted()[4].message,
            LocalizationManager.shared.s("ax.announce.expansion.refused.pipelineFailedSilent")
        )
    }

    func testSearchAndAIInjectOutcomeHandlersAnnounceFailuresAndConfirmedSuccess() {
        let delegate = AppDelegate()
        let (announcer, _, posted) = makeAnnouncer(refusalCooldown: 0)

        let secretSnippet = SnippetModel(
            title: "Vault Secret Title",
            label: "Vault Secret Label",
            triggerKeyword: ";vault",
            replacementText: "top-secret-payload-123",
            isSecret: true
        )

        delegate.handleSearchExpansionInjectOutcome(.refused("target changed"), snippet: secretSnippet, announcer: announcer)
        XCTAssertEqual(posted().count, 1)
        XCTAssertEqual(posted()[0].priority, .high)
        XCTAssertEqual(
            posted()[0].message,
            LocalizationManager.shared.s("ax.announce.expansion.refused.pipelineRefused")
        )
        XCTAssertFalse(posted()[0].message.contains("top-secret-payload-123"))
        XCTAssertFalse(posted()[0].message.contains("Vault Secret"))

        delegate.handleSearchExpansionInjectOutcome(.failedSilent, snippet: secretSnippet, announcer: announcer)
        XCTAssertEqual(posted().count, 2)
        XCTAssertEqual(posted()[1].priority, .high)
        XCTAssertEqual(
            posted()[1].message,
            LocalizationManager.shared.s("ax.announce.expansion.refused.pipelineFailedSilent")
        )

        // `.postedUnverified` announces secret-safe unverified delivery rather than confirmed success or failure.
        delegate.handleSearchExpansionInjectOutcome(.postedUnverified, snippet: secretSnippet, announcer: announcer)
        XCTAssertEqual(posted().count, 3)
        XCTAssertEqual(posted()[2].priority, .medium)
        XCTAssertEqual(
            posted()[2].message,
            LocalizationManager.shared.s("ax.announce.expansion.secretPostedUnverified")
        )
        XCTAssertFalse(posted()[2].message.contains("top-secret-payload-123"))
        XCTAssertFalse(posted()[2].message.contains("Vault Secret"))

        let aiSnippet = SnippetModel(
            title: "AI Transform",
            triggerKeyword: "",
            replacementText: "Sensitive rewritten paragraph body"
        )

        delegate.handleAIReplacementInjectOutcome(.succeeded, snippet: aiSnippet, announcer: announcer)
        XCTAssertEqual(posted().count, 4)
        XCTAssertEqual(posted()[3].priority, .medium)
        XCTAssertEqual(
            posted()[3].message,
            LocalizationManager.shared.s("ax.announce.expansion.succeededWithTitle", "AI Transform")
        )
        XCTAssertFalse(posted()[3].message.contains("Sensitive rewritten"))

        delegate.handleAIReplacementInjectOutcome(.refused("focus changed"), snippet: aiSnippet, announcer: announcer)
        XCTAssertEqual(posted().count, 5)
        XCTAssertEqual(posted()[4].priority, .high)
        XCTAssertEqual(
            posted()[4].message,
            LocalizationManager.shared.s("ax.announce.expansion.refused.pipelineRefused")
        )

        delegate.handleAIReplacementInjectOutcome(.failedSilent, snippet: aiSnippet, announcer: announcer)
        XCTAssertEqual(posted().count, 6)
        XCTAssertEqual(posted()[5].priority, .high)
        XCTAssertEqual(
            posted()[5].message,
            LocalizationManager.shared.s("ax.announce.expansion.refused.pipelineFailedSilent")
        )

        delegate.handleAIReplacementInjectOutcome(.postedUnverified, snippet: aiSnippet, announcer: announcer)
        XCTAssertEqual(posted().count, 7)
        XCTAssertEqual(posted()[6].priority, .medium)
        XCTAssertEqual(
            posted()[6].message,
            LocalizationManager.shared.s("ax.announce.expansion.postedUnverifiedWithTitle", "AI Transform")
        )
        XCTAssertFalse(posted()[6].message.contains("Sensitive rewritten"))
    }

    func testDeliveryPathsWireInjectOutcomeHandlers() throws {
        let deliverySource = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Delivery.swift")
        XCTAssertTrue(deliverySource.contains("self?.handleAIReplacementInjectOutcome(outcome, snippet: snippet)"))
        XCTAssertTrue(deliverySource.contains("self?.handleSearchExpansionInjectOutcome(outcome, snippet: snippet)"))

        let engineSource = try SourceTree.text("Sources/ExpanderEngine/Engine/EventTapEngine+Expansion.swift")
        let deferredStart = try XCTUnwrap(engineSource.range(of: "func finishDeferredInject("))
        let scriptStart = try XCTUnwrap(engineSource.range(of: "private func completeScriptMacroInject("))
        let deferredBlock = String(engineSource[deferredStart.lowerBound..<scriptStart.lowerBound])
        let scriptBlock = String(engineSource[scriptStart.lowerBound..<engineSource.endIndex])
        XCTAssertTrue(deferredBlock.contains("self?.handlePipelineInjectOutcome(outcome, snippet: snippet)"))
        XCTAssertTrue(scriptBlock.contains("self?.handlePipelineInjectOutcome(outcome, snippet: snippet)"))
    }

    // MARK: - Undo announcements

    func testUndoAnnouncementsUseAppropriateMessagesAndPriorities() {
        let (announcer, _, posted) = makeAnnouncer()
        announcer.announceUndoCompleted(succeeded: true)
        announcer.announceUndoCompleted(succeeded: false)

        XCTAssertEqual(posted().count, 2)
        XCTAssertEqual(posted()[0].message, "Expansion undone")
        XCTAssertEqual(posted()[0].priority, .medium)
        XCTAssertEqual(posted()[1].message, "Could not undo expansion")
        XCTAssertEqual(posted()[1].priority, .high)
    }

    // MARK: - Coalesced Secure Input and muted-app transitions

    func testRapidSecureInputAndMutedAppTransitionsCoalesceToSettledState() {
        let (announcer, scheduler, posted) = makeAnnouncer()

        announcer.announceMutedContextChanged(isMuted: true)
        announcer.announceMutedContextChanged(isMuted: false)
        announcer.announceMutedContextChanged(isMuted: true)
        XCTAssertTrue(posted().isEmpty, "Coalesced transitions must wait for the coalesce window")

        scheduler.flushAll()
        XCTAssertEqual(posted().count, 1)
        XCTAssertEqual(
            posted()[0].message,
            LocalizationManager.shared.s("ax.announce.expansion.mutedAppPaused")
        )

        // Duplicate settled state is deduplicated.
        announcer.announceMutedContextChanged(isMuted: true)
        scheduler.flushAll()
        XCTAssertEqual(posted().count, 1)

        // Transitioning to Secure Input active announces after coalescing.
        announcer.announceSecureInputChanged(active: true)
        scheduler.flushAll()
        XCTAssertEqual(posted().count, 2)
        XCTAssertEqual(
            posted()[1].message,
            LocalizationManager.shared.s("ax.announce.expansion.secureInputPaused")
        )
    }

    // MARK: - Verbosity preference & filtering

    func testVerbosityPreferenceDefaultsToAllAndPersists() throws {
        let suite = "ExpansionAccessibilityAnnouncerTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(VoiceOverFeedbackPreferences.verbosity(defaults: defaults), .all)

        VoiceOverFeedbackPreferences.setVerbosity(.errorsAndUndoOnly, defaults: defaults)
        XCTAssertEqual(VoiceOverFeedbackPreferences.verbosity(defaults: defaults), .errorsAndUndoOnly)

        VoiceOverFeedbackPreferences.setVerbosity(.off, defaults: defaults)
        XCTAssertEqual(VoiceOverFeedbackPreferences.verbosity(defaults: defaults), .off)

        defaults.set("invalid-value", forKey: VoiceOverFeedbackPreferences.verbosityDefaultsKey)
        XCTAssertEqual(VoiceOverFeedbackPreferences.verbosity(defaults: defaults), .all)
    }

    func testVerbosityFilteringInErrorsAndUndoOnlyAndOffModes() {
        var mode: VoiceOverFeedbackVerbosity = .errorsAndUndoOnly
        let (announcer, scheduler, posted) = makeAnnouncer(verbosity: { mode })
        let snippet = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello")

        // Routine confirmation and status transitions are filtered in errorsAndUndoOnly.
        announcer.announceExpansionSucceeded(snippet)
        announcer.announceSecureInputChanged(active: true)
        announcer.announceMutedContextChanged(isMuted: true)
        scheduler.flushAll()
        XCTAssertTrue(posted().isEmpty)

        // Refusals and undo outcomes remain active in errorsAndUndoOnly.
        announcer.announceExpansionRefused(.plannerRefused)
        announcer.announceUndoCompleted(succeeded: true)
        announcer.announceUndoCompleted(succeeded: false)
        XCTAssertEqual(posted().count, 3)

        // Off mode suppresses everything.
        mode = .off
        announcer.announceExpansionSucceeded(snippet)
        announcer.announceExpansionRefused(.gateRefused)
        announcer.announceUndoCompleted(succeeded: true)
        announcer.announceSecureInputChanged(active: false)
        announcer.announceMutedContextChanged(isMuted: false)
        scheduler.flushAll()
        XCTAssertEqual(posted().count, 3)
    }

    // MARK: - General Preferences UI & manual-paste ToastPanel wiring

    func testGeneralPreferencesVoiceOverFeedbackPopupPersistsAndReloads() throws {
        let key = VoiceOverFeedbackPreferences.verbosityDefaultsKey
        let original = UserDefaults.standard.object(forKey: key)
        defer {
            if let original {
                UserDefaults.standard.set(original, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        VoiceOverFeedbackPreferences.verbosity = .all

        let controller = PreferencesViewController(hotkeyManager: nil)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 760),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 980, height: 760))
        defer {
            controller.viewWillDisappear()
            window.close()
        }

        controller.select(.general)
        controller.view.layoutSubtreeIfNeeded()

        let expectedLabel = LocalizationManager.shared.s("prefs.general.voiceOverFeedback")
        let popup = try XCTUnwrap(
            descendants(controller.view)
                .compactMap { $0 as? NSPopUpButton }
                .first { $0.accessibilityLabel() == expectedLabel }
        )
        XCTAssertEqual(popup.numberOfItems, VoiceOverFeedbackVerbosity.allCases.count)
        XCTAssertEqual(popup.selectedItem?.representedObject as? String, VoiceOverFeedbackVerbosity.all.rawValue)

        let action = try XCTUnwrap(popup.action)
        popup.selectItem(at: 1)
        XCTAssertTrue(NSApp.sendAction(action, to: popup.target, from: popup))
        XCTAssertEqual(VoiceOverFeedbackPreferences.verbosity, .errorsAndUndoOnly)

        controller.select(.home)
        controller.select(.general)
        XCTAssertEqual(
            popup.selectedItem?.representedObject as? String,
            VoiceOverFeedbackVerbosity.errorsAndUndoOnly.rawValue
        )
    }

    func testSecureClipboardPasteHintUsesPreemptiveToastPanel() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/AppDelegate+Startup.swift")
        let start = try XCTUnwrap(source.range(of: "func wireSecureClipboardPasteHint()"))
        let end = try XCTUnwrap(
            source.range(
                of: "TextInjectionPipeline.shared.onSelectionReplaceRefused",
                range: start.upperBound..<source.endIndex
            )
        )
        let block = String(source[start.lowerBound..<end.lowerBound])
        XCTAssertTrue(block.contains("ToastPanel.show("))
        XCTAssertTrue(block.contains("preempt: true"))
        XCTAssertTrue(block.contains("refreshStatusItemUI()"))
        XCTAssertFalse(block.contains("toolTip"))
    }

    func testAllNewVoiceOverKeysExistInEverySupportedLanguage() {
        let keys = [
            "ax.announce.expansion.succeeded",
            "ax.announce.expansion.succeededWithTitle",
            "ax.announce.expansion.secretSucceeded",
            "ax.announce.expansion.postedUnverified",
            "ax.announce.expansion.postedUnverifiedWithTitle",
            "ax.announce.expansion.secretPostedUnverified",
            "ax.announce.expansion.refused.secureInput",
            "ax.announce.expansion.refused.gate",
            "ax.announce.expansion.refused.focusMoved",
            "ax.announce.expansion.refused.renderFailed",
            "ax.announce.expansion.refused.permissions",
            "ax.announce.expansion.refused.aiTransform",
            "ax.announce.expansion.refused.inlineKey",
            "ax.announce.expansion.refused.userInput",
            "ax.announce.expansion.refused.fillInAborted",
            "ax.announce.expansion.refused.pipelineRefused",
            "ax.announce.expansion.refused.pipelineFailedSilent",
            "ax.announce.expansion.undoSucceeded",
            "ax.announce.expansion.undoFailed",
            "ax.announce.expansion.secureInputPaused",
            "ax.announce.expansion.secureInputResumed",
            "ax.announce.expansion.mutedAppPaused",
            "ax.announce.expansion.mutedAppResumed",
            "prefs.general.voiceOverFeedback",
            "prefs.general.voiceOverFeedback.hint",
            "prefs.general.voiceOverFeedback.all",
            "prefs.general.voiceOverFeedback.errorsAndUndoOnly",
            "prefs.general.voiceOverFeedback.off"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertFalse(table[key]?.isEmpty ?? true, "Missing \(key) in \(language)")
            }
        }
    }
}
