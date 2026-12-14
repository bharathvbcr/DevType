import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class PermissionDragCompanionTests: XCTestCase {
    private var previousLanguageValue: Any?
    private var previousSharedLanguage: AppLanguage = .system

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguageValue = LanguageDefaultsFixture.current()
        previousSharedLanguage = LocalizationManager.shared.language
    }

    override func tearDown() {
        DevTypeFocusRing.fullKeyboardAccessOverride = nil
        DevTypeFocusRing.keyWindowOverride = nil
        LocalizationManager.shared.language = previousSharedLanguage
        LanguageDefaultsFixture.restore(previousLanguageValue)
        super.tearDown()
    }

    private func makeKeyEvent(
        keyCode: Int,
        characters: String = "",
        modifiers: NSEvent.ModifierFlags = []
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    func testEligibilityMatchesMissingAccessibilityAndInputMonitoringOnly() {
        let noneGranted = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let axGrantedOnly = PermissionSnapshot(
            canListenTap: false,
            canUseAX: true,
            canPostEvents: false
        )
        let listenGrantedOnly = PermissionSnapshot(
            canListenTap: true,
            canUseAX: false,
            canPostEvents: false
        )

        XCTAssertTrue(PermissionDragCompanionController.isEligible(kind: .accessibility, snapshot: noneGranted))
        XCTAssertTrue(PermissionDragCompanionController.isEligible(kind: .inputMonitoring, snapshot: noneGranted))
        XCTAssertFalse(PermissionDragCompanionController.isEligible(kind: .postEvent, snapshot: noneGranted))
        XCTAssertFalse(PermissionDragCompanionController.isEligible(kind: .microphone, snapshot: noneGranted))
        XCTAssertFalse(PermissionDragCompanionController.isEligible(kind: .speechRecognition, snapshot: noneGranted))

        XCTAssertFalse(PermissionDragCompanionController.isEligible(kind: .accessibility, snapshot: axGrantedOnly))
        XCTAssertTrue(PermissionDragCompanionController.isEligible(kind: .inputMonitoring, snapshot: axGrantedOnly))

        XCTAssertTrue(PermissionDragCompanionController.isEligible(kind: .accessibility, snapshot: listenGrantedOnly))
        XCTAssertFalse(PermissionDragCompanionController.isEligible(kind: .inputMonitoring, snapshot: listenGrantedOnly))
    }

    func testPanelUsesNonActivatingFloatingFlagsAndOnDemandKeyFocus() {
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertTrue(controller.isVisible)

        guard let panel = controller.panelForTesting else {
            return XCTFail("Expected companion panel to be created when Accessibility is missing")
        }
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertEqual(panel.level, .floating)
        XCTAssertTrue(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertTrue(panel.becomesKeyOnlyIfNeeded)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertFalse(panel.isKeyWindow)
    }

    func testEscapeDismissesPanelViaCancelOperationAndKeyEquivalent() throws {
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let firstPanel = try XCTUnwrap(controller.panelForTesting)
        firstPanel.cancelOperation(nil)
        XCTAssertFalse(controller.isVisible)

        controller.show(for: .accessibility)
        let secondPanel = try XCTUnwrap(controller.panelForTesting)
        let modifiedEscape = try makeKeyEvent(keyCode: kVK_Escape, modifiers: [.command])
        XCTAssertFalse(secondPanel.performKeyEquivalent(with: modifiedEscape))
        XCTAssertTrue(controller.isVisible)

        let escapeWithCapsLock = try makeKeyEvent(keyCode: kVK_Escape, modifiers: [.capsLock, .function])
        XCTAssertTrue(secondPanel.performKeyEquivalent(with: escapeWithCapsLock))
        XCTAssertFalse(controller.isVisible)

        controller.show(for: .accessibility)
        let thirdPanel = try XCTUnwrap(controller.panelForTesting)
        let cmdPeriod = try makeKeyEvent(keyCode: kVK_ANSI_Period, characters: ".", modifiers: [.command])
        XCTAssertTrue(thirdPanel.performKeyEquivalent(with: cmdPeriod))
        XCTAssertFalse(controller.isVisible)
    }

    func testKeyViewLoopConnectsActiveControlsAndUpdatesForUnpackagedAndGrantedStates() throws {
        var currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        var packaged = true

        let controller = PermissionDragCompanionController(
            probe: { currentSnapshot },
            isPackagedProvider: { packaged },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 10
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let panel = try XCTUnwrap(controller.panelForTesting)
        let tile = try XCTUnwrap(controller.draggableViewForTesting)
        let reveal = try XCTUnwrap(controller.revealButtonForTesting)
        let close = try XCTUnwrap(controller.closeButtonForTesting)

        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
        XCTAssertEqual(controller.keyViewLoopForTesting.count, 3)
        XCTAssertTrue(controller.keyViewLoopForTesting[0] === tile)
        XCTAssertTrue(controller.keyViewLoopForTesting[1] === reveal)
        XCTAssertTrue(controller.keyViewLoopForTesting[2] === close)
        XCTAssertTrue(tile.nextKeyView === reveal)
        XCTAssertTrue(reveal.nextKeyView === close)
        XCTAssertTrue(close.nextKeyView === tile)
        XCTAssertTrue(panel.initialFirstResponder === tile)

        // Transitioning to granted disables dragging and removes the tile from the key-view loop.
        currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: true,
            canPostEvents: false
        )
        controller.pollPermissionsOnce()
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.keyViewLoopForTesting.count, 2)
        XCTAssertTrue(controller.keyViewLoopForTesting[0] === reveal)
        XCTAssertTrue(controller.keyViewLoopForTesting[1] === close)
        XCTAssertNil(tile.nextKeyView)
        XCTAssertTrue(reveal.nextKeyView === close)
        XCTAssertTrue(close.nextKeyView === reveal)
        XCTAssertTrue(panel.initialFirstResponder === reveal)

        // Unpackaged state also excludes the disabled tile from the loop.
        controller.dismiss()
        currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        packaged = false
        controller.show(for: .accessibility)
        let unpackagedPanel = try XCTUnwrap(controller.panelForTesting)
        let unpackagedTile = try XCTUnwrap(controller.draggableViewForTesting)
        let unpackagedReveal = try XCTUnwrap(controller.revealButtonForTesting)
        let unpackagedClose = try XCTUnwrap(controller.closeButtonForTesting)
        XCTAssertEqual(controller.keyViewLoopForTesting.count, 2)
        XCTAssertTrue(controller.keyViewLoopForTesting[0] === unpackagedReveal)
        XCTAssertTrue(controller.keyViewLoopForTesting[1] === unpackagedClose)
        XCTAssertNil(unpackagedTile.nextKeyView)
        XCTAssertTrue(unpackagedPanel.initialFirstResponder === unpackagedReveal)
    }

    func testDoesNotShowWhenTargetPermissionAlreadyGrantedOrUnsupportedKind() {
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false)
            },
            isPackagedProvider: { true },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertFalse(controller.isVisible)

        controller.show(for: .inputMonitoring)
        XCTAssertFalse(controller.isVisible)

        controller.show(for: .postEvent)
        XCTAssertFalse(controller.isVisible)
    }

    func testPollingDetectsGrantUpdatesStatusAndAutoDismisses() {
        var currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        let controller = PermissionDragCompanionController(
            probe: { currentSnapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .inputMonitoring)
        XCTAssertTrue(controller.isVisible)
        XCTAssertFalse(controller.isGrantedForTesting)

        // Still missing: panel stays open.
        controller.pollPermissionsOnce()
        XCTAssertTrue(controller.isVisible)
        XCTAssertFalse(controller.isGrantedForTesting)

        // Turning Input Monitoring on triggers auto-dismiss (delay == 0 dismisses synchronously).
        currentSnapshot = PermissionSnapshot(
            canListenTap: true,
            canUseAX: false,
            canPostEvents: false
        )
        controller.pollPermissionsOnce()
        XCTAssertFalse(controller.isVisible)
    }

    func testCloseButtonDismissesPanelCleanly() {
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertTrue(controller.isVisible)

        controller.closeButtonForTesting?.performClick(nil)
        XCTAssertFalse(controller.isVisible)
        XCTAssertNil(controller.panelForTesting)
    }

    func testUnpackagedStateDisablesDraggingShowsGuidanceAndRevealsInFinder() {
        LocalizationManager.shared.language = .en
        let fakeBinaryURL = URL(fileURLWithPath: "/tmp/build/DevType")
        var revealedURLs: [URL] = []

        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { false },
            bundleURLProvider: { fakeBinaryURL },
            revealInFinder: { revealedURLs.append($0) },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.draggableViewForTesting?.isDraggingEnabled, false)
        XCTAssertTrue(
            controller.instructionTextForTesting.contains("/Applications"),
            "Unpackaged guidance should tell the user to install in /Applications"
        )
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.unpackaged")
        )

        controller.revealButtonForTesting?.performClick(nil)
        XCTAssertEqual(revealedURLs, [fakeBinaryURL])
    }

    func testDraggableAppBundleViewCarriesFileURLPasteboardItem() {
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")
        let view = DraggableAppBundleView(bundleURL: bundleURL, isDraggingEnabled: true)

        XCTAssertTrue(view.acceptsFirstMouse(for: nil))
        XCTAssertFalse(view.mouseDownCanMoveWindow)

        let item = view.makeDraggingItem()
        let draggedURL = (item.item as? URL) ?? (item.item as? NSURL).map { $0 as URL }
        XCTAssertEqual(draggedURL, bundleURL)
    }

    func testDraggableAppBundleViewFocusRingKeyboardAndVoiceOverActions() throws {
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")
        var activatedURLs: [URL] = []
        var copiedURLs: [URL] = []

        let view = DraggableAppBundleView(bundleURL: bundleURL, isDraggingEnabled: true)
        view.onActivate = { activatedURLs.append($0) }
        view.onCopyPath = { copiedURLs.append($0) }
        view.updateAccessibility(
            label: "Add DevType to Accessibility",
            help: "Drag or press Space",
            revealActionTitle: "Reveal in Finder",
            copyPathActionTitle: "Copy App Path"
        )

        XCTAssertTrue(view.acceptsFirstResponder)
        XCTAssertEqual(view.accessibilityRole(), .button)

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        defer { panel.close() }
        panel.contentView = view

        DevTypeFocusRing.fullKeyboardAccessOverride = true
        DevTypeFocusRing.keyWindowOverride = true
        XCTAssertTrue(panel.makeFirstResponder(view))
        XCTAssertTrue(view.isShowingFocusRing)

        // Space, Return, and Keypad Enter activate the non-drag action; modified Return does not.
        view.keyDown(with: try makeKeyEvent(keyCode: kVK_Space, characters: " "))
        view.keyDown(with: try makeKeyEvent(keyCode: kVK_Return, characters: "\r"))
        view.keyDown(with: try makeKeyEvent(keyCode: kVK_ANSI_KeypadEnter, characters: "\r", modifiers: [.numericPad]))
        view.keyDown(with: try makeKeyEvent(keyCode: kVK_Return, characters: "\r", modifiers: [.command]))
        XCTAssertEqual(activatedURLs, [bundleURL, bundleURL, bundleURL])

        // VoiceOver press and custom actions trigger Reveal in Finder and Copy App Path.
        XCTAssertTrue(view.accessibilityPerformPress())
        XCTAssertEqual(activatedURLs.count, 4)

        let customActions = try XCTUnwrap(view.accessibilityCustomActions())
        XCTAssertEqual(customActions.map(\.name), ["Reveal in Finder", "Copy App Path"])
        XCTAssertEqual(customActions[0].handler?(), true)
        XCTAssertEqual(customActions[1].handler?(), true)
        XCTAssertEqual(activatedURLs.count, 5)
        XCTAssertEqual(copiedURLs, [bundleURL])

        // Disabling dragging removes first-responder eligibility.
        view.isDraggingEnabled = false
        XCTAssertFalse(view.acceptsFirstResponder)
    }

    func testVoiceOverAnnouncementsRouteThroughCoordinatorAndDeduplicate() {
        LocalizationManager.shared.language = .en
        var announced: [String] = []
        let coordinator = VoiceOverAnnouncementCoordinator(
            coalesceInterval: 0,
            post: { message, _, _ in announced.append(message) }
        )
        var currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )

        let controller = PermissionDragCompanionController(
            probe: { currentSnapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 10,
            announcementCoordinator: coordinator
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertEqual(announced, [LocalizationManager.shared.s("permission.dragCompanion.title.accessibility")])

        // Repeated show with the same title is deduplicated by VoiceOverAnnouncementCoordinator.
        controller.show(for: .accessibility)
        XCTAssertEqual(announced.count, 1)

        // Transitioning to granted announces the granted status.
        currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: true,
            canPostEvents: false
        )
        controller.pollPermissionsOnce()
        XCTAssertEqual(
            announced,
            [
                LocalizationManager.shared.s("permission.dragCompanion.title.accessibility"),
                LocalizationManager.shared.s("permission.dragCompanion.status.granted.accessibility")
            ]
        )

        // Dismiss clears history so a new session announces the title again.
        controller.dismiss()
        currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        controller.show(for: .accessibility)
        XCTAssertEqual(announced.count, 3)
        XCTAssertEqual(announced.last, LocalizationManager.shared.s("permission.dragCompanion.title.accessibility"))
    }

    func testPinnedScreenPersistsAcrossLocalizationRefreshAndPermissionPoll() throws {
        LocalizationManager.shared.language = .en
        let displayA = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let displayB = NSRect(x: 1_440, y: 0, width: 1_920, height: 1_080)
        var pointerDisplay = displayA
        var currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )

        let controller = PermissionDragCompanionController(
            probe: { currentSnapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 10,
            visibleFrameProvider: { pointerDisplay }
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let panel = try XCTUnwrap(controller.panelForTesting)
        XCTAssertEqual(controller.pinnedVisibleFrameForTesting, displayA)
        XCTAssertTrue(displayA.contains(panel.frame))

        // Simulate pointer moving to a second monitor.
        pointerDisplay = displayB

        // Localization refresh resizes the panel but stays pinned to display A.
        LocalizationManager.shared.language = .ja
        controller.refreshLocalization()
        XCTAssertEqual(controller.pinnedVisibleFrameForTesting, displayA)
        XCTAssertTrue(displayA.contains(panel.frame))
        XCTAssertFalse(displayB.contains(panel.frame))

        // Permission grant poll resizes the panel and still stays pinned to display A.
        currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: true,
            canPostEvents: false
        )
        controller.pollPermissionsOnce()
        XCTAssertEqual(controller.pinnedVisibleFrameForTesting, displayA)
        XCTAssertTrue(displayA.contains(panel.frame))
        XCTAssertFalse(displayB.contains(panel.frame))

        // Dismiss clears the pin; a fresh session resolves the new display.
        controller.dismiss()
        XCTAssertNil(controller.pinnedVisibleFrameForTesting)
        currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        controller.show(for: .accessibility)
        let secondPanel = try XCTUnwrap(controller.panelForTesting)
        XCTAssertEqual(controller.pinnedVisibleFrameForTesting, displayB)
        XCTAssertTrue(displayB.contains(secondPanel.frame))
    }

    func testFrameOriginClampsSafelyInsideVisibleFrame() {
        let panelSize = NSSize(width: 300, height: 320)

        let standardFrame = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let standardOrigin = PermissionDragCompanionController.frameOrigin(
            panelSize: panelSize,
            visibleFrame: standardFrame
        )
        let standardRect = NSRect(origin: standardOrigin, size: panelSize)
        XCTAssertTrue(standardFrame.contains(standardRect))

        let compactFrame = NSRect(x: 0, y: 0, width: 340, height: 360)
        let compactOrigin = PermissionDragCompanionController.frameOrigin(
            panelSize: panelSize,
            visibleFrame: compactFrame
        )
        let compactRect = NSRect(origin: compactOrigin, size: panelSize)
        XCTAssertTrue(compactFrame.contains(compactRect))
    }

    func testLocalizationKeysExistAndRefreshLiveAcrossLanguages() {
        let keys = [
            "permission.dragCompanion.title.accessibility",
            "permission.dragCompanion.title.inputMonitoring",
            "permission.dragCompanion.instruction.accessibility",
            "permission.dragCompanion.instruction.inputMonitoring",
            "permission.dragCompanion.unpackaged.instruction",
            "permission.dragCompanion.status.waiting.accessibility",
            "permission.dragCompanion.status.waiting.inputMonitoring",
            "permission.dragCompanion.status.granted.accessibility",
            "permission.dragCompanion.status.granted.inputMonitoring",
            "permission.dragCompanion.status.unpackaged",
            "permission.dragCompanion.granted.instruction",
            "permission.dragCompanion.revealInFinder",
            "permission.dragCompanion.copyAppPath",
            "permission.dragCompanion.close",
            "permission.dragCompanion.dragHelp",
            "permission.dragCompanion.ax.panel"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                let value = table[key]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                XCTAssertFalse(value.isEmpty, "[\(language.rawValue)] missing or empty key \(key)")
            }
        }

        LocalizationManager.shared.language = .en
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let englishTitle = controller.titleTextForTesting
        XCTAssertEqual(
            controller.draggableViewForTesting?.accessibilityCustomActions()?.map(\.name),
            [
                LocalizationManager.shared.s("permission.dragCompanion.revealInFinder"),
                LocalizationManager.shared.s("permission.dragCompanion.copyAppPath")
            ]
        )

        LocalizationManager.shared.language = .ja
        controller.refreshLocalization()
        let japaneseTitle = controller.titleTextForTesting
        XCTAssertNotEqual(japaneseTitle, englishTitle)
        XCTAssertEqual(
            japaneseTitle,
            LocalizationManager.shared.s("permission.dragCompanion.title.accessibility")
        )
        XCTAssertEqual(
            controller.draggableViewForTesting?.accessibilityCustomActions()?.map(\.name),
            [
                LocalizationManager.shared.s("permission.dragCompanion.revealInFinder"),
                LocalizationManager.shared.s("permission.dragCompanion.copyAppPath")
            ]
        )

        LocalizationManager.shared.language = .ko
        controller.refreshLocalization()
        XCTAssertEqual(
            controller.titleTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.title.accessibility")
        )
        XCTAssertEqual(
            controller.draggableViewForTesting?.accessibilityCustomActions()?.map(\.name),
            [
                LocalizationManager.shared.s("permission.dragCompanion.revealInFinder"),
                LocalizationManager.shared.s("permission.dragCompanion.copyAppPath")
            ]
        )
    }

    func testCompanionSourceContractNeverStealsFocusAndIntegratesWithControllers() throws {
        let companion = try SourceTree.text("Sources/DevTypeAppCore/PermissionDragCompanionController.swift")
        XCTAssertTrue(companion.contains("override var canBecomeKey: Bool { true }"))
        XCTAssertTrue(companion.contains("override var canBecomeMain: Bool { false }"))
        XCTAssertTrue(companion.contains("becomesKeyOnlyIfNeeded = true"))
        XCTAssertTrue(companion.contains("ModalSheetKeyboardPolicy"))
        XCTAssertTrue(companion.contains("KeyViewLoopCoordinator"))
        XCTAssertTrue(companion.contains("VoiceOverAnnouncementCoordinator"))
        XCTAssertTrue(companion.contains("DTOrderFrontRegardlessCatchingException"))
        XCTAssertTrue(companion.contains("WindowOrdering.logCaught"))
        XCTAssertFalse(companion.contains("makeKeyAndOrderFront"))
        XCTAssertFalse(companion.contains("NSApp.activate"))

        let onboarding = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
        XCTAssertTrue(onboarding.contains("dragCompanion.show(for: kind, anchorScreen:"))
        XCTAssertTrue(onboarding.contains("dragCompanion.dismiss()"))
        XCTAssertTrue(onboarding.contains("dragCompanion.refreshLocalization()"))

        let recovery = try SourceTree.text("Sources/DevTypeAppCore/PermissionRecoveryController.swift")
        XCTAssertTrue(recovery.contains("dragCompanion.show(for: kind, anchorScreen:"))
        XCTAssertTrue(recovery.contains("dragCompanion.dismiss()"))
        XCTAssertTrue(recovery.contains("dragCompanion.refreshLocalization()"))
    }
}
