import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class VoiceOverlayAccessibilityCoordinatorTests: XCTestCase {
    override func tearDown() {
        ThemeEngine.shared.resetSimulation()
        DevTypeAccessibility.differentiateWithoutColorOverride = nil
        super.tearDown()
    }

    // MARK: - Focus State Machine Transitions

    func testInitialStateIsInactive() {
        let coordinator = VoiceOverlayAccessibilityCoordinator()
        XCTAssertEqual(coordinator.focusState, .inactive)
        XCTAssertFalse(coordinator.isExplicitFocusActive)
        XCTAssertFalse(coordinator.isPopoverPresented)
    }

    func testHUDFocusAndResignKeyWithoutPopoverClearsFocusAndSchedulesAutoDismiss() {
        let coordinator = VoiceOverlayAccessibilityCoordinator()

        XCTAssertEqual(coordinator.hudDidFocusForKeyboardInteraction(), .hudFocused)
        XCTAssertTrue(coordinator.isExplicitFocusActive)
        XCTAssertFalse(
            coordinator.shouldScheduleAutoDismiss(
                isPinned: false,
                isVisible: true,
                isHUDKeyWindow: false,
                isPopoverShown: false
            )
        )

        let resignDecision = coordinator.hudDidResignKey(
            isPopoverShown: false,
            isPinned: false,
            isVisible: true,
            terminalDismissDelay: 8.0
        )
        XCTAssertEqual(coordinator.focusState, .inactive)
        XCTAssertTrue(resignDecision.shouldClearPriorFrontmostAppIfSwitched)
        XCTAssertEqual(resignDecision.autoDismissDelay, 8.0)
    }

    func testPopoverPresentedFromFocusedHUDPreservesReturnFocusAcrossResignKeyAndReturnsFocusOnDismiss() {
        let coordinator = VoiceOverlayAccessibilityCoordinator()
        coordinator.hudDidFocusForKeyboardInteraction()

        // Opening the popover transitions to popoverPresented(returnFocusToHUD: true).
        let presentedState = coordinator.popoverWillPresent(isHUDKeyWindow: false)
        XCTAssertEqual(presentedState, .popoverPresented(returnFocusToHUD: true))
        XCTAssertTrue(coordinator.isPopoverPresented)
        XCTAssertFalse(coordinator.isExplicitFocusActive)

        // AppKit calls resignKey() on the HUD as the popover takes focus; state and prior app stay intact.
        let resignDecision = coordinator.hudDidResignKey(
            isPopoverShown: true,
            isPinned: false,
            isVisible: true,
            terminalDismissDelay: 8.0
        )
        XCTAssertEqual(coordinator.focusState, .popoverPresented(returnFocusToHUD: true))
        XCTAssertFalse(resignDecision.shouldClearPriorFrontmostAppIfSwitched)
        XCTAssertNil(resignDecision.autoDismissDelay)

        // Dismissing via Escape or Close returns focus to the HUD and keeps auto-dismiss paused.
        let closeDecision = coordinator.popoverDidClose(
            reason: .dismissed,
            isHUDVisible: true,
            isPinned: false,
            isHUDKeyWindow: false,
            terminalDismissDelay: 8.0
        )
        XCTAssertEqual(closeDecision, .returnFocusToHUD)
        XCTAssertEqual(coordinator.focusState, .hudFocused)
        XCTAssertTrue(coordinator.isExplicitFocusActive)
        XCTAssertFalse(
            coordinator.shouldScheduleAutoDismiss(
                isPinned: false,
                isVisible: true,
                isHUDKeyWindow: false,
                isPopoverShown: false
            )
        )
    }

    func testPopoverPresentedFromKeyHUDCapturesReturnFocusEvenWithoutPriorExplicitFocus() {
        let coordinator = VoiceOverlayAccessibilityCoordinator()

        let presentedState = coordinator.popoverWillPresent(isHUDKeyWindow: true)
        XCTAssertEqual(presentedState, .popoverPresented(returnFocusToHUD: true))

        let closeDecision = coordinator.popoverDidClose(
            reason: .dismissed,
            isHUDVisible: true,
            isPinned: false,
            isHUDKeyWindow: false,
            terminalDismissDelay: 8.0
        )
        XCTAssertEqual(closeDecision, .returnFocusToHUD)
        XCTAssertEqual(coordinator.focusState, .hudFocused)
    }

    func testPopoverPresentedFromUnfocusedHUDResumesAutoDismissOnCloseWithoutReturningFocus() {
        let coordinator = VoiceOverlayAccessibilityCoordinator()

        let presentedState = coordinator.popoverWillPresent(isHUDKeyWindow: false)
        XCTAssertEqual(presentedState, .popoverPresented(returnFocusToHUD: false))

        let closeDecision = coordinator.popoverDidClose(
            reason: .dismissed,
            isHUDVisible: true,
            isPinned: false,
            isHUDKeyWindow: false,
            terminalDismissDelay: 8.0
        )
        XCTAssertEqual(closeDecision, .scheduleAutoDismiss(8.0))
        XCTAssertEqual(coordinator.focusState, .inactive)
    }

    func testPopoverCloseOnDiscardInsertRetryOrProgrammaticSuppressesFocusReturn() {
        let reasons: [VoiceOverlayAccessibilityCoordinator.PopoverCloseReason] = [
            .discarded,
            .inserted,
            .retried,
            .programmatic
        ]

        for reason in reasons {
            let coordinator = VoiceOverlayAccessibilityCoordinator()
            coordinator.hudDidFocusForKeyboardInteraction()
            coordinator.popoverWillPresent(isHUDKeyWindow: true)

            let decision = coordinator.popoverDidClose(
                reason: reason,
                isHUDVisible: true,
                isPinned: false,
                isHUDKeyWindow: false,
                terminalDismissDelay: 8.0
            )
            XCTAssertEqual(decision, .none, "Focus return must be suppressed for close reason \(reason)")
            XCTAssertEqual(coordinator.focusState, .inactive)
        }
    }

    func testReleaseFocusAndDismissTransitions() {
        let coordinator = VoiceOverlayAccessibilityCoordinator()
        coordinator.hudDidFocusForKeyboardInteraction()

        let pinnedDelay = coordinator.hudDidReleaseFocus(
            isPinned: true,
            isVisible: true,
            isPopoverShown: false,
            terminalDismissDelay: 2.0
        )
        XCTAssertNil(pinnedDelay)
        XCTAssertEqual(coordinator.focusState, .inactive)

        coordinator.hudDidFocusForKeyboardInteraction()
        let unpinnedDelay = coordinator.hudDidReleaseFocus(
            isPinned: false,
            isVisible: true,
            isPopoverShown: false,
            terminalDismissDelay: 2.0
        )
        XCTAssertEqual(unpinnedDelay, 2.0)
        XCTAssertEqual(coordinator.focusState, .inactive)

        coordinator.hudDidFocusForKeyboardInteraction()
        coordinator.hudDidDismiss()
        XCTAssertEqual(coordinator.focusState, .inactive)
    }

    // MARK: - ThemeReactive Integration on HUD & Popover

    func testVoiceHUDClearsStreamingMemoryAndUpdatesMetricsOnTextScaleChange() {
        _ = NSApplication.shared
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))
        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        let longTranscript = String(repeating: "streaming dictation words ", count: 80)
        hud.updateState(.streaming(transcript: longTranscript, modelName: "Apple Speech", mode: .handsFree))
        XCTAssertTrue(hud.hasStreamingMemoryForTesting, "A full streaming transcript should populate hudStreamingMemory")
        let baselineWidth = hud.layoutMetricsForTesting.hudMaxSize.width

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))
        XCTAssertFalse(hud.hasStreamingMemoryForTesting, "Changing textScale must clear hudStreamingMemory")
        XCTAssertGreaterThan(hud.layoutMetricsForTesting.hudMaxSize.width, baselineWidth)
    }

    func testRecoveryPopoverViewControllerUpdatesConstraintsOnThemeChange() throws {
        _ = NSApplication.shared
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0))

        let vc = VoiceRecoveryPopoverViewController(
            content: .aiFailure(title: "AI Failed", message: "Rate limited", canRetry: true),
            onCopy: { _ in },
            onInsert: { _, _ in },
            onDiscard: { _ in },
            onRetry: {},
            onClose: {}
        )
        _ = vc.view

        let initialWidth = try XCTUnwrap(vc.rootWidthConstraintForTesting?.constant)
        let initialScrollHeight = try XCTUnwrap(vc.scrollHeightConstraintForTesting?.constant)
        let initialContainerWidth = try XCTUnwrap(vc.transcriptTextViewForTesting?.textContainer?.containerSize.width)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5))

        let scaledWidth = try XCTUnwrap(vc.rootWidthConstraintForTesting?.constant)
        let scaledScrollHeight = try XCTUnwrap(vc.scrollHeightConstraintForTesting?.constant)
        let scaledContainerWidth = try XCTUnwrap(vc.transcriptTextViewForTesting?.textContainer?.containerSize.width)

        XCTAssertGreaterThan(scaledWidth, initialWidth)
        XCTAssertGreaterThan(scaledScrollHeight, initialScrollHeight)
        XCTAssertGreaterThan(scaledContainerWidth, initialContainerWidth)
        XCTAssertEqual(scaledWidth, vc.layoutMetricsForTesting.popoverWidth)
        XCTAssertEqual(scaledScrollHeight, vc.layoutMetricsForTesting.popoverAIFailureScrollHeight)
        XCTAssertEqual(scaledContainerWidth, vc.layoutMetricsForTesting.popoverTextContainerWidth)
    }
}
