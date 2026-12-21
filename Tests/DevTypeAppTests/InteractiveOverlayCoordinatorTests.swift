import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

final class InteractiveOverlayCoordinatorTests: XCTestCase {

    private func makeTitledWindow(title: String) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 220),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        return window
    }

    // MARK: - External overlay configuration & non-activating ordering

    func testExternalOverlayConfiguresFullScreenCollectionBehaviorAndNonActivatingOrderInAccessoryAndRegularModes() {
        for initialPolicy in [NSApplication.ActivationPolicy.accessory, .regular] {
            let center = NotificationCenter()
            var currentPolicy = initialPolicy
            var policyTransitions: [NSApplication.ActivationPolicy] = []
            let activationCoordinator = AppActivationPolicyCoordinator(
                currentPolicy: { currentPolicy },
                applyPolicy: { policy in
                    currentPolicy = policy
                    policyTransitions.append(policy)
                    return true
                },
                notificationCenter: center
            )

            let openTitledWindow = initialPolicy == .regular ? makeTitledWindow(title: "Snippets") : nil
            if let openTitledWindow {
                activationCoordinator.trackWindow(openTitledWindow)
                policyTransitions.removeAll()
            }

            var activateAppCalls = 0
            var externalOrders: [(NSWindow, String)] = []
            var inAppOrders: [(NSWindow, String)] = []
            var suspendedReasons: [String] = []

            let coordinator = InteractiveOverlayCoordinator(
                activationCoordinator: activationCoordinator,
                notificationCenter: center,
                sourceAppProvider: { nil },
                suspendMatching: { reason in
                    suspendedReasons.append(reason)
                    return EventTapEngine.shared.suspendMatching(reason: reason)
                },
                activateApp: { activateAppCalls += 1 },
                orderExternalOverlay: { window, context in
                    externalOrders.append((window, context))
                },
                orderInAppOverlay: { window, context in
                    inAppOrders.append((window, context))
                },
                installDismissWatchers: false
            )

            let panel = coordinator.makePanel(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 320),
                keyboardPolicy: .inlineSearchPalette,
                title: "Search"
            )
            let session = coordinator.present(kind: .inlineSearch, panel: panel)

            XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
            XCTAssertEqual(
                panel.collectionBehavior,
                [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            )
            XCTAssertFalse(panel.hidesOnDeactivate)
            XCTAssertFalse(panel.becomesKeyOnlyIfNeeded)
            XCTAssertEqual(activateAppCalls, 0, "External overlay must not call NSApp.activate in \(initialPolicy) mode")
            XCTAssertEqual(externalOrders.count, 1)
            XCTAssertTrue(externalOrders.first?.0 === panel)
            XCTAssertEqual(externalOrders.first?.1, "Palette")
            XCTAssertTrue(inAppOrders.isEmpty)
            XCTAssertEqual(suspendedReasons, ["InlineSearchPanel"])
            XCTAssertTrue(activationCoordinator.hasActiveOverlayHold)
            XCTAssertEqual(currentPolicy, initialPolicy)
            XCTAssertTrue(policyTransitions.isEmpty, "Presenting an external overlay must not cause policy churn")
            if initialPolicy == .regular {
                XCTAssertEqual(activationCoordinator.trackedWindowCount, 1)
            }

            coordinator.dismiss(sessionID: session.id, kind: .inlineSearch)
            XCTAssertFalse(activationCoordinator.hasActiveOverlayHold)
            XCTAssertEqual(currentPolicy, initialPolicy)
            XCTAssertTrue(policyTransitions.isEmpty)
            XCTAssertFalse(EventTapEngine.shared.matchingSuspended)
            openTitledWindow?.close()
        }
    }

    func testInAppAboveWindowOverlayPreservesElevatedModalActivationWithoutOverlayHold() {
        let center = NotificationCenter()
        var currentPolicy: NSApplication.ActivationPolicy = .regular
        let activationCoordinator = AppActivationPolicyCoordinator(
            currentPolicy: { currentPolicy },
            applyPolicy: { policy in
                currentPolicy = policy
                return true
            },
            notificationCenter: center
        )

        let hostWindow = makeTitledWindow(title: "AI Sandbox")
        hostWindow.level = .modalPanel
        defer { hostWindow.close() }

        var activateAppCalls = 0
        var externalOrders = 0
        var inAppOrders = 0
        var focusRestorerCalls = 0

        let coordinator = InteractiveOverlayCoordinator(
            activationCoordinator: activationCoordinator,
            notificationCenter: center,
            sourceAppProvider: { nil },
            activateApp: { activateAppCalls += 1 },
            orderExternalOverlay: { _, _ in externalOrders += 1 },
            orderInAppOverlay: { _, _ in inAppOrders += 1 },
            installDismissWatchers: false,
            focusRestorer: { _, _, _, _, completion in
                focusRestorerCalls += 1
                completion(.restored)
            }
        )

        let panel = coordinator.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 320),
            keyboardPolicy: .aiActionPalette,
            title: "AI Actions",
            aboveWindow: hostWindow
        )
        let session = coordinator.present(
            kind: .aiAction,
            panel: panel,
            aboveWindow: hostWindow
        )

        XCTAssertGreaterThan(panel.level.rawValue, hostWindow.level.rawValue)
        XCTAssertTrue(panel.worksWhenModal)
        XCTAssertEqual(activateAppCalls, 1)
        XCTAssertEqual(inAppOrders, 1)
        XCTAssertEqual(externalOrders, 0)
        XCTAssertFalse(activationCoordinator.hasActiveOverlayHold)

        var handoffResult: InteractiveOverlayCoordinator.FocusHandoffResult?
        coordinator.dismissAndRestoreFocus(sessionID: session.id, kind: .aiAction, mode: .cancel) {
            handoffResult = $0
        }
        XCTAssertEqual(handoffResult, .restored)
        XCTAssertEqual(focusRestorerCalls, 0, "In-app overlay dismiss must not reactivate an external app")
    }

    // MARK: - Single-active-overlay handoff

    func testPresentingNewOverlaySupersedesPreviousSessionAndReleasesResources() {
        let center = NotificationCenter()
        let activationCoordinator = AppActivationPolicyCoordinator(
            currentPolicy: { .accessory },
            applyPolicy: { _ in true },
            notificationCenter: center
        )

        let coordinator = InteractiveOverlayCoordinator(
            activationCoordinator: activationCoordinator,
            notificationCenter: center,
            sourceAppProvider: { nil },
            activateApp: {},
            orderExternalOverlay: { _, _ in },
            orderInAppOverlay: { _, _ in },
            installDismissWatchers: false
        )

        var firstSuperseded = 0
        let firstPanel = coordinator.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 240),
            keyboardPolicy: .form,
            title: "First"
        )
        _ = coordinator.present(
            kind: .fillIn,
            panel: firstPanel,
            onSuperseded: { firstSuperseded += 1 }
        )
        XCTAssertEqual(activationCoordinator.activeOverlayHoldCount, 1)
        XCTAssertTrue(EventTapEngine.shared.matchingSuspended)

        let secondPanel = coordinator.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 460),
            keyboardPolicy: .inlineSearchPalette,
            title: "Second"
        )
        let secondSession = coordinator.present(kind: .inlineSearch, panel: secondPanel)

        XCTAssertEqual(firstSuperseded, 1)
        XCTAssertEqual(coordinator.activeSession?.id, secondSession.id)
        XCTAssertEqual(coordinator.activeSession?.kind, .inlineSearch)
        XCTAssertEqual(activationCoordinator.activeOverlayHoldCount, 1)
        XCTAssertTrue(EventTapEngine.shared.matchingSuspended)

        coordinator.dismiss(sessionID: secondSession.id)
        XCTAssertNil(coordinator.activeSession)
        XCTAssertEqual(activationCoordinator.activeOverlayHoldCount, 0)
        XCTAssertFalse(EventTapEngine.shared.matchingSuspended)
    }

    // MARK: - AppActivationPolicyCoordinator overlay holds

    func testActivationPolicyCoordinatorDefersTransitionsDuringOverlayHoldWithoutLosingTrackedWindows() {
        let center = NotificationCenter()
        var currentPolicy: NSApplication.ActivationPolicy = .accessory
        var transitions: [NSApplication.ActivationPolicy] = []

        let activationCoordinator = AppActivationPolicyCoordinator(
            currentPolicy: { currentPolicy },
            applyPolicy: { policy in
                currentPolicy = policy
                transitions.append(policy)
                return true
            },
            notificationCenter: center
        )

        let snippetsWindow = makeTitledWindow(title: "Snippets")
        let prefsWindow = makeTitledWindow(title: "Preferences")
        defer {
            snippetsWindow.close()
            prefsWindow.close()
        }

        // Start in .regular with Snippets open.
        activationCoordinator.trackWindow(snippetsWindow)
        XCTAssertEqual(currentPolicy, .regular)
        XCTAssertEqual(transitions, [.regular])

        // Acquire an external overlay hold: policy stays .regular, no churn.
        let holdID = activationCoordinator.acquireOverlayHold(reason: "InlineSearchPanel")
        XCTAssertTrue(activationCoordinator.hasActiveOverlayHold)
        XCTAssertEqual(transitions, [.regular])

        // Closing the last titled window while the overlay is open must NOT prematurely drop to .accessory.
        center.post(name: NSWindow.willCloseNotification, object: snippetsWindow)
        XCTAssertEqual(activationCoordinator.trackedWindowCount, 0)
        XCTAssertEqual(activationCoordinator.desiredPolicy, .accessory)
        XCTAssertEqual(currentPolicy, .regular, "Overlay hold must defer background policy transitions")
        XCTAssertEqual(transitions, [.regular])

        // Releasing the overlay hold reconciles to .accessory.
        activationCoordinator.releaseOverlayHold(holdID, reason: "InlineSearchPanel.close")
        XCTAssertFalse(activationCoordinator.hasActiveOverlayHold)
        XCTAssertEqual(currentPolicy, .accessory)
        XCTAssertEqual(transitions, [.regular, .accessory])

        // Double-release is idempotent.
        activationCoordinator.releaseOverlayHold(holdID, reason: "InlineSearchPanel.close")
        XCTAssertEqual(transitions, [.regular, .accessory])

        // Tracking a new titled window while an overlay hold is active must retain the window and
        // promote to .regular once the overlay hold releases.
        let holdA = activationCoordinator.acquireOverlayHold(reason: "AIActionPanel")
        let holdB = activationCoordinator.acquireOverlayHold(reason: "FillInPanel")
        activationCoordinator.trackWindow(prefsWindow)
        XCTAssertEqual(activationCoordinator.trackedWindowCount, 1)
        XCTAssertEqual(currentPolicy, .accessory, "Overlay hold defers promotion while overlay is open")

        activationCoordinator.releaseOverlayHold(holdA, reason: "AIActionPanel.close")
        XCTAssertEqual(currentPolicy, .accessory, "Remaining overlay hold must keep policy deferred")

        activationCoordinator.releaseOverlayHold(holdB, reason: "FillInPanel.close")
        XCTAssertEqual(activationCoordinator.trackedWindowCount, 1)
        XCTAssertEqual(currentPolicy, .regular)
        XCTAssertEqual(transitions, [.regular, .accessory, .regular])
    }

    // MARK: - Unified dismissAndRestoreFocus (submit & cancel)

    func testDismissAndRestoreFocusEnforcesTwoPollAXSettlement1000msBudgetAndFailClosedTimeout() {
        var frontmost: pid_t? = 10
        var activations = 0
        var scheduled: [(TimeInterval, () -> Void)] = []
        var focusSequence: [SelectionReader.AXFocusObservation] = [
            .ownProcess,
            .external(element: 42),
            .external(element: 42)
        ]
        var focusIndex = 0

        let coordinator = InteractiveOverlayCoordinator(
            activationCoordinator: AppActivationPolicyCoordinator(
                currentPolicy: { .accessory },
                applyPolicy: { _ in true }
            ),
            sourceAppProvider: { nil },
            activateApp: {},
            orderExternalOverlay: { _, _ in },
            orderInAppOverlay: { _, _ in },
            installDismissWatchers: false,
            focusRestorer: { _, targetPID, allowInitialThirdApp, maxPolls, completion in
                SourceAppDelivery.perform(
                    sourcePID: targetPID ?? 0,
                    ownPID: 10,
                    allowInitialThirdApp: allowInitialThirdApp,
                    maxPolls: maxPolls,
                    environment: SourceAppDelivery.Environment(
                        frontmostPID: { frontmost },
                        sourceTerminated: { false },
                        activate: { activations += 1 },
                        schedule: { delay, action in scheduled.append((delay, action)) },
                        axFocus: {
                            defer { focusIndex += 1 }
                            return focusSequence[min(focusIndex, focusSequence.count - 1)]
                        }
                    ),
                    onUnavailable: { completion(.unavailable($0)) },
                    operation: { _ in completion(.restored) }
                )
            }
        )

        // Submit path: waits for 2-poll AX settlement after target app returns.
        let submitPanel = coordinator.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 240),
            keyboardPolicy: .form,
            title: "Submit"
        )
        let submitSession = coordinator.present(kind: .fillIn, panel: submitPanel, armedFocusPID: 20)
        var submitResult: InteractiveOverlayCoordinator.FocusHandoffResult?
        coordinator.dismissAndRestoreFocus(sessionID: submitSession.id, mode: .submit) {
            submitResult = $0
        }
        XCTAssertEqual(activations, 1)
        XCTAssertNil(submitResult)

        // Target app becomes frontmost, but first AX poll still sees DevType (.ownProcess).
        frontmost = 20
        scheduled.removeFirst().1()
        XCTAssertNil(submitResult)

        // First external AX observation arrives — still settling (must wait one more poll).
        scheduled.removeFirst().1()
        XCTAssertNil(submitResult)

        // Second consecutive identical external AX observation settles -> .restored.
        scheduled.removeFirst().1()
        XCTAssertEqual(submitResult, .restored)
        XCTAssertTrue(scheduled.isEmpty)

        // Cancel path: fails closed after the full 1000 ms (50-poll) budget when target never returns.
        frontmost = 10
        activations = 0
        focusSequence = [.unfocused]
        focusIndex = 0
        let cancelPanel = coordinator.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 240),
            keyboardPolicy: .inlineSearchPalette,
            title: "Cancel"
        )
        let cancelSession = coordinator.present(kind: .inlineSearch, panel: cancelPanel, armedFocusPID: 20)
        var cancelResult: InteractiveOverlayCoordinator.FocusHandoffResult?
        coordinator.dismissAndRestoreFocus(sessionID: cancelSession.id, mode: .cancel) {
            cancelResult = $0
        }

        var polls = 0
        var totalDelay: TimeInterval = 0
        while !scheduled.isEmpty, polls < 60 {
            let (delay, action) = scheduled.removeFirst()
            totalDelay += delay
            polls += 1
            action()
        }
        XCTAssertEqual(polls, SelectionReader.sourceFocusMaxPolls)
        XCTAssertEqual(polls, 50)
        XCTAssertEqual(totalDelay, 1.0, accuracy: 0.001)
        XCTAssertEqual(cancelResult, .unavailable(.focusNeverReturned))
    }

    // MARK: - Source-contract: zero duplicated overlay plumbing across the four panel controllers

    func testInteractivePanelsDelegateLifecycleToCoordinatorWithoutDuplicatedPlumbing() throws {
        let panelPaths = [
            "Sources/DevTypeAppCore/FillInPanel.swift",
            "Sources/DevTypeAppCore/InlineSearchPanel.swift",
            "Sources/DevTypeAppCore/AIActionPanel.swift",
            "Sources/DevTypeAppCore/AIPreviewPanel.swift",
            "Sources/DevTypeAppCore/TriggerConflictPickerPanel.swift"
        ]
        for path in panelPaths {
            let text = try SourceTree.text(path)
            XCTAssertTrue(
                text.contains("InteractiveOverlayCoordinator.shared"),
                "\(path) must route lifecycle through InteractiveOverlayCoordinator.shared"
            )
            XCTAssertFalse(
                text.contains("PanelDismissWatchers("),
                "\(path) must not own a duplicated PanelDismissWatchers instance"
            )
            XCTAssertFalse(
                text.contains("NSApp.activate("),
                "\(path) must not call NSApp.activate directly"
            )
            XCTAssertFalse(
                text.contains("suspendMatching("),
                "\(path) must delegate matching suspension to InteractiveOverlayCoordinator"
            )
        }
    }
}
