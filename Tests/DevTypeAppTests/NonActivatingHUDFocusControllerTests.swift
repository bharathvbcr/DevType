import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class NonActivatingHUDFocusControllerTests: XCTestCase {
    private var previousLanguage: AppLanguage?

    override func setUp() {
        super.setUp()
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        DevTypeAccessibility.reduceMotionOverride = nil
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

    private func twoOtherRunningApplications() throws -> (NSRunningApplication, NSRunningApplication) {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let others = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier != ownPID }
        guard others.count >= 2 else {
            throw XCTSkip("Needs two other running applications to model focus restoration and app switches")
        }
        return (others[0], others[1])
    }

    // MARK: - NonActivatingHUDFocusController Core Lifecycle

    func testOptInFocusCapturesPriorAppOrdersFrontMakesKeyAndSetsFirstResponder() throws {
        _ = NSApplication.shared
        let (prior, _) = try twoOtherRunningApplications()
        var events: [String] = []
        var isVisible = false

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let button = NSButton(title: "Action", target: nil, action: nil)
        panel.contentView?.addSubview(button)
        panel.initialFirstResponder = button
        defer { panel.orderOut(nil) }

        let controller = NonActivatingHUDFocusController(
            logContext: "TestHUD",
            frontmostApplicationProvider: { prior },
            appActivator: { _ in },
            orderFrontCaught: { _, context in events.append("orderFront:\(context)") },
            takeKeyCaught: { _, context in events.append("makeKey:\(context)") },
            orderOut: { _ in events.append("orderOut") },
            isKeyWindowProvider: { _ in false },
            isVisibleProvider: { _ in isVisible }
        )

        XCTAssertFalse(controller.focusPanel(panel), "Hidden panel must not take opt-in focus")
        XCTAssertNil(controller.priorFrontmostApplication)
        XCTAssertTrue(events.isEmpty)

        isVisible = true
        XCTAssertTrue(controller.focusPanel(panel))
        XCTAssertEqual(controller.priorFrontmostApplication?.processIdentifier, prior.processIdentifier)
        XCTAssertEqual(events, ["orderFront:TestHUD.focus", "makeKey:TestHUD.focus"])
    }

    func testOrderOutFocusReleaseUsesOrderOutThenOrderFrontAndRestoresPriorAppInNonActivatingMode() throws {
        _ = NSApplication.shared
        let (prior, _) = try twoOtherRunningApplications()
        var events: [String] = []
        var activated: [pid_t] = []
        var isKey = true
        let isVisible = true

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        defer { panel.orderOut(nil) }

        var controllerRef: NonActivatingHUDFocusController?
        let controller = NonActivatingHUDFocusController(
            logContext: "TestHUD",
            frontmostApplicationProvider: { prior },
            appActivator: { activated.append($0.processIdentifier) },
            orderFrontCaught: { _, context in events.append("orderFront:\(context)") },
            takeKeyCaught: { _, context in events.append("makeKey:\(context)") },
            orderOut: { _ in
                events.append("orderOut")
                isKey = false
                // Simulate synchronous AppKit resignKey notification during orderOut(nil).
                controllerRef?.handleResignKey()
            },
            isKeyWindowProvider: { _ in isKey },
            isVisibleProvider: { _ in isVisible }
        )
        controllerRef = controller

        XCTAssertTrue(controller.focusPanel(panel))
        events.removeAll()

        // Non-activating mode: `prior` is still frontmost at the OS level.
        controller.releaseKeyFocusAndRestorePriorApp(from: panel)

        XCTAssertEqual(events, ["orderOut", "orderFront:TestHUD.releaseFocus"])
        XCTAssertEqual(
            activated,
            [prior.processIdentifier],
            "Releasing key focus in non-activating mode must restore the prior frontmost app"
        )
        XCTAssertNil(controller.priorFrontmostApplication)
    }

    func testFocusReleaseDoesNotStealFocusWhenUserSwitchedToAnotherApp() throws {
        _ = NSApplication.shared
        let (prior, chosen) = try twoOtherRunningApplications()
        var frontmost: NSRunningApplication? = prior
        var activated: [pid_t] = []

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 80),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        defer { panel.orderOut(nil) }

        let controller = NonActivatingHUDFocusController(
            logContext: "TestHUD",
            frontmostApplicationProvider: { frontmost },
            appActivator: { activated.append($0.processIdentifier) },
            orderFrontCaught: { _, _ in },
            takeKeyCaught: { _, _ in },
            orderOut: { _ in },
            isKeyWindowProvider: { _ in true },
            isVisibleProvider: { _ in true }
        )

        XCTAssertTrue(controller.focusPanel(panel))
        frontmost = chosen
        controller.releaseKeyFocusAndRestorePriorApp(from: panel)

        XCTAssertTrue(activated.isEmpty, "Must not steal focus back to prior app after user switched to another app")
        XCTAssertNil(controller.priorFrontmostApplication)
    }

    func testSharedFocusControllerNeverCallsResignKeyDirectly() throws {
        let controllerSource = try SourceTree.text("Sources/DevTypeAppCore/NonActivatingHUDFocusController.swift")
        let voiceHUDSource = try SourceTree.text("Sources/DevTypeAppCore/VoiceHUDPanel.swift")
        let activityHUDSource = try SourceTree.text("Sources/DevTypeAppCore/ActivityStatusHUDPanel.swift")

        XCTAssertFalse(
            controllerSource.contains("panel.resignKey()") || controllerSource.contains("window.resignKey()"),
            "NonActivatingHUDFocusController must never call resignKey() directly"
        )
        XCTAssertTrue(
            controllerSource.contains("DTOrderFrontRegardlessCatchingException"),
            "NonActivatingHUDFocusController must use DTOrderFrontRegardlessCatchingException"
        )
        XCTAssertTrue(
            controllerSource.contains("DTMakeKeyCatchingException"),
            "NonActivatingHUDFocusController must use DTMakeKeyCatchingException"
        )
        XCTAssertTrue(
            voiceHUDSource.contains("NonActivatingHUDFocusController"),
            "VoiceHUDPanel must delegate focus lifecycle to NonActivatingHUDFocusController"
        )
        XCTAssertTrue(
            activityHUDSource.contains("NonActivatingHUDFocusController"),
            "ActivityStatusHUDPanel must delegate focus lifecycle to NonActivatingHUDFocusController"
        )
    }

    // MARK: - VoiceHUDPanel Non-Activating Focus & Speaking-Mode Preservation

    func testVoiceHUDEscapeRestoresPriorAppInNonActivatingModeAndPreservesSpeakingStop() throws {
        _ = NSApplication.shared
        DevTypeAccessibility.reduceMotionOverride = true
        let (prior, _) = try twoOtherRunningApplications()
        var activated: [pid_t] = []

        let hud = VoiceHUDPanel(
            clipboardWriter: { _ in true },
            frontmostApplicationProvider: { prior },
            appActivator: { activated.append($0.processIdentifier) }
        )
        defer { hud.hide() }

        // Non-speaking terminal state: Escape releases key focus and restores prior app in non-activating mode.
        hud.updateState(.success(text: "Done"))
        XCTAssertTrue(hud.focusForKeyboardInteraction())
        XCTAssertEqual(hud.priorFrontmostApplicationForTesting?.processIdentifier, prior.processIdentifier)

        hud.cancelOperation(nil)
        XCTAssertEqual(
            activated,
            [prior.processIdentifier],
            "Escape on a non-speaking VoiceHUDPanel must restore the prior app in non-activating mode"
        )
        XCTAssertTrue(hud.isVisible, "Non-speaking Escape releases focus without hiding the HUD")

        // Speaking mode: Escape must still stop speech, hide the HUD, and restore prior app.
        activated.removeAll()
        var stoppedSpeech = false
        hud.onStopSpeaking = { stoppedSpeech = true }
        hud.updateState(.speaking(
            text: "Hello world",
            progress: SpeechSynthesisProgress(utf16Location: 0, utf16Length: 5, totalUTF16Length: 11),
            isPaused: false,
            voiceName: "Samantha"
        ))
        XCTAssertTrue(hud.focusForKeyboardInteraction())
        hud.cancelOperation(nil)

        XCTAssertTrue(stoppedSpeech, "Escape during speaking mode must still stop active speech")
        XCTAssertFalse(hud.isVisible)
        XCTAssertEqual(activated, [prior.processIdentifier])
    }

    // MARK: - ActivityStatusHUDPanel Non-Activating Focus & Escape Guard

    func testActivityStatusHUDRestoresPriorAppInNonActivatingModeAndPreservesEscapeGuard() throws {
        _ = NSApplication.shared
        DevTypeAccessibility.reduceMotionOverride = true
        let (prior, _) = try twoOtherRunningApplications()
        var activated: [pid_t] = []

        let center = AsyncOperationCenter()
        let panel = ActivityStatusHUDPanel(
            operationCenter: center,
            frontmostApplicationProvider: { prior },
            appActivator: { activated.append($0.processIdentifier) }
        )
        defer { panel.close() }

        let opID = try XCTUnwrap(
            center.begin(
                kind: .aiTransform,
                title: "Transforming…",
                showsInFloatingHUD: true,
                onCancel: {}
            )
        )
        defer { center.finish(id: opID) }

        XCTAssertTrue(panel.focusForKeyboardInteraction())
        XCTAssertEqual(panel.priorFrontmostApplicationForTesting?.processIdentifier, prior.processIdentifier)
        XCTAssertTrue(ActivityStatusHUDPanel.mayConsumeEscape(keyWindow: nil))
        XCTAssertTrue(ActivityStatusHUDPanel.mayConsumeEscape(keyWindow: panel))

        let otherWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 160, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        otherWindow.isReleasedWhenClosed = false
        XCTAssertFalse(ActivityStatusHUDPanel.mayConsumeEscape(keyWindow: otherWindow))

        panel.close()
        XCTAssertEqual(
            activated,
            [prior.processIdentifier],
            "Closing a focused ActivityStatusHUDPanel in non-activating mode must restore the prior app"
        )
    }

    // MARK: - Scalable ThemedButton & VoiceHUDPanel Header/Lock Controls

    func testVoiceHUDHeaderAndLockButtonsRescaleAndRefreshContrastOnThemeUpdates() throws {
        _ = NSApplication.shared
        DevTypeAccessibility.reduceMotionOverride = true
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0, increaseContrast: false))

        let hud = VoiceHUDPanel(clipboardWriter: { _ in true })
        defer { hud.hide() }

        hud.updateState(.listening(modelName: "Apple Speech", mode: .hold))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let headerButtons: [ThemedButton] = try [
            hud.pinButtonForTesting,
            hud.compactButtonForTesting,
            hud.copyButtonForTesting,
            hud.pauseButtonForTesting,
            hud.cancelButtonForTesting
        ].map { try XCTUnwrap($0 as? ThemedButton) }
        let lockButton = try XCTUnwrap(hud.lockButtonForTesting as? ThemedButton)

        for button in headerButtons {
            XCTAssertEqual(button.scaledWidthConstraintForTesting?.constant, 22)
            XCTAssertEqual(button.scaledHeightConstraintForTesting?.constant, 22)
            XCTAssertEqual(button.layer?.cornerRadius ?? 0, 11, accuracy: 0.01)
            XCTAssertEqual(button.currentSymbolPointSizeForTesting ?? 0, 11, accuracy: 0.01)
        }
        XCTAssertEqual(lockButton.scaledWidthConstraintForTesting?.constant, 52)
        XCTAssertEqual(lockButton.scaledHeightConstraintForTesting?.constant, 20)
        XCTAssertEqual(lockButton.layer?.cornerRadius ?? 0, 9, accuracy: 0.01)
        XCTAssertEqual(lockButton.currentSymbolPointSizeForTesting ?? 0, 9.5, accuracy: 0.01)
        XCTAssertEqual(lockButton.layer?.borderWidth ?? 0, 0.75, accuracy: 0.01)

        let baseWidth = hud.frame.width
        let baseHeight = hud.frame.height

        // Update ThemeEngine to 1.5x text scale + Increase Contrast.
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5, increaseContrast: true))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        for button in headerButtons {
            XCTAssertEqual(button.scaledWidthConstraintForTesting?.constant, 33)
            XCTAssertEqual(button.scaledHeightConstraintForTesting?.constant, 33)
            XCTAssertEqual(button.layer?.cornerRadius ?? 0, 16.5, accuracy: 0.01)
            XCTAssertEqual(button.currentSymbolPointSizeForTesting ?? 0, 16.5, accuracy: 0.01)
        }

        XCTAssertEqual(lockButton.scaledWidthConstraintForTesting?.constant, 78)
        XCTAssertEqual(lockButton.scaledHeightConstraintForTesting?.constant, 30)
        XCTAssertEqual(lockButton.layer?.cornerRadius ?? 0, 14, accuracy: 0.01)
        XCTAssertEqual(lockButton.currentSymbolPointSizeForTesting ?? 0, 14.5, accuracy: 0.01)
        XCTAssertEqual(lockButton.layer?.borderWidth ?? 0, 0.75 * 1.5, accuracy: 0.01)
        XCTAssertNotNil(lockButton.image)

        // Panel layout expands cleanly at 1.5x text scale. The resize lands on a later main-queue
        // turn, so wait for it: a fixed 50 ms is not enough on a loaded host.
        let deadline = Date().addingTimeInterval(5)
        while hud.frame.width <= baseWidth || hud.frame.height <= baseHeight, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertGreaterThan(hud.frame.width, baseWidth)
        XCTAssertGreaterThan(hud.frame.height, baseHeight)

        // Toggling pin and compact at 1.5x preserves the scaled symbol point size.
        hud.pinButtonForTesting.performClick(nil)
        hud.compactButtonForTesting.performClick(nil)
        let pinButton = try XCTUnwrap(hud.pinButtonForTesting as? ThemedButton)
        let compactButton = try XCTUnwrap(hud.compactButtonForTesting as? ThemedButton)
        XCTAssertEqual(pinButton.currentSymbolPointSizeForTesting ?? 0, 16.5, accuracy: 0.01)
        XCTAssertEqual(compactButton.currentSymbolPointSizeForTesting ?? 0, 16.5, accuracy: 0.01)
    }

    func testThemedButtonRemainsBackwardCompatibleWithoutScalableSymbolBinding() {
        _ = NSApplication.shared
        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.0, increaseContrast: false))

        let button = ThemedButton(
            background: { DevTypeTheme.contrastOverlay(0.08) },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 6
        )
        XCTAssertNil(button.scaledWidthConstraintForTesting)
        XCTAssertNil(button.scaledHeightConstraintForTesting)
        XCTAssertNil(button.currentSymbolPointSizeForTesting)
        XCTAssertEqual(button.layer?.cornerRadius ?? 0, 6, accuracy: 0.01)

        ThemeEngine.shared.applySimulatedSnapshot(ThemeSnapshot(textScale: 1.5, increaseContrast: true))
        XCTAssertNil(button.scaledWidthConstraintForTesting)
        XCTAssertNil(button.scaledHeightConstraintForTesting)
        XCTAssertEqual(button.layer?.cornerRadius ?? 0, 6, accuracy: 0.01)
        XCTAssertEqual(button.layer?.borderWidth ?? 0, 1.5, accuracy: 0.01)
    }
}
