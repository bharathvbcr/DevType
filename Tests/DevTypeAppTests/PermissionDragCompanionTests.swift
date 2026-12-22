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
        let copy = try XCTUnwrap(controller.copyPathButtonForTesting)
        let close = try XCTUnwrap(controller.closeButtonForTesting)

        XCTAssertFalse(panel.autorecalculatesKeyViewLoop)
        XCTAssertEqual(controller.keyViewLoopForTesting.count, 4)
        XCTAssertTrue(controller.keyViewLoopForTesting[0] === tile)
        XCTAssertTrue(controller.keyViewLoopForTesting[1] === reveal)
        XCTAssertTrue(controller.keyViewLoopForTesting[2] === copy)
        XCTAssertTrue(controller.keyViewLoopForTesting[3] === close)
        XCTAssertTrue(tile.nextKeyView === reveal)
        XCTAssertTrue(reveal.nextKeyView === copy)
        XCTAssertTrue(copy.nextKeyView === close)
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
        XCTAssertEqual(controller.keyViewLoopForTesting.count, 3)
        XCTAssertTrue(controller.keyViewLoopForTesting[0] === reveal)
        XCTAssertTrue(controller.keyViewLoopForTesting[1] === copy)
        XCTAssertTrue(controller.keyViewLoopForTesting[2] === close)
        XCTAssertNil(tile.nextKeyView)
        XCTAssertTrue(reveal.nextKeyView === copy)
        XCTAssertTrue(copy.nextKeyView === close)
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
        let unpackagedCopy = try XCTUnwrap(controller.copyPathButtonForTesting)
        let unpackagedClose = try XCTUnwrap(controller.closeButtonForTesting)
        XCTAssertEqual(controller.keyViewLoopForTesting.count, 3)
        XCTAssertTrue(controller.keyViewLoopForTesting[0] === unpackagedReveal)
        XCTAssertTrue(controller.keyViewLoopForTesting[1] === unpackagedCopy)
        XCTAssertTrue(controller.keyViewLoopForTesting[2] === unpackagedClose)
        XCTAssertNil(unpackagedTile.nextKeyView)
        XCTAssertTrue(unpackagedPanel.initialFirstResponder === unpackagedReveal)
    }

    /// Ported from #270 into the floating panel: a visible Copy App Path action that confirms
    /// itself on the button and to VoiceOver, shared with the tile's VoiceOver custom action.
    func testCopyAppPathButtonCopiesConfirmsAndAnnouncesFromTheFloatingPanel() throws {
        LocalizationManager.shared.language = .en
        var copied: [URL] = []
        var announced: [String] = []
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")
        let controller = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { true },
            bundleURLProvider: { bundleURL },
            revealInFinder: { _ in },
            copyPath: { copied.append($0) },
            pollInterval: 0,
            autoDismissDelay: 10,
            announcementCoordinator: VoiceOverAnnouncementCoordinator(
                coalesceInterval: 0,
                post: { message, _, _ in announced.append(message) }
            )
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let panel = try XCTUnwrap(controller.panelForTesting)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel), "The copy action lives in the floating panel, not a host window")
        let copy = try XCTUnwrap(controller.copyPathButtonForTesting)
        XCTAssertEqual(copy.title, LocalizationManager.shared.s("permission.dragCompanion.copyAppPath"))
        XCTAssertTrue(copy.window === panel)

        copy.performClick(nil)
        XCTAssertEqual(copied, [bundleURL])
        let confirmation = LocalizationManager.shared.s("permission.dragCompanion.copiedAppPath")
        XCTAssertEqual(copy.title, confirmation)
        XCTAssertTrue(announced.contains(confirmation))

        // The tile's VoiceOver "Copy App Path" action goes through the same path.
        let tile = try XCTUnwrap(controller.draggableViewForTesting)
        let copyAction = try XCTUnwrap(tile.accessibilityCustomActions()?.last)
        XCTAssertEqual(copyAction.handler?(), true)
        XCTAssertEqual(copied, [bundleURL, bundleURL])

        // Reopening restores the resting title.
        controller.dismiss()
        controller.show(for: .accessibility)
        XCTAssertEqual(
            controller.copyPathButtonForTesting?.title,
            LocalizationManager.shared.s("permission.dragCompanion.copyAppPath")
        )
    }

    func testDefaultCopyAppPathGoesThroughThePasteboardBroker() throws {
        let companion = try SourceTree.text("Sources/DevTypeAppCore/PermissionDragCompanionController.swift")
        XCTAssertTrue(companion.contains("PasteboardBroker.shared.writeUserClipboardString(url.path)"))
        XCTAssertFalse(
            companion.contains("clearContents()"),
            "User-clipboard writes go through PasteboardBroker, never a raw clearContents on .general"
        )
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

        // Turning Input Monitoring on triggers callback and auto-dismiss (delay == 0 dismisses synchronously).
        currentSnapshot = PermissionSnapshot(
            canListenTap: true,
            canUseAX: false,
            canPostEvents: false
        )
        controller.pollPermissionsOnce()
        XCTAssertFalse(controller.isVisible)
    }

    func testPollingInvokesOnPermissionGrantedCallbackWithKindAndSnapshot() {
        var currentSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: false,
            canPostEvents: false
        )
        var grantedEvents: [(PermissionKind, PermissionSnapshot)] = []
        let controller = PermissionDragCompanionController(
            probe: { currentSnapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0,
            onPermissionGranted: { kind, snapshot in
                grantedEvents.append((kind, snapshot))
            }
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        controller.pollPermissionsOnce()
        XCTAssertTrue(grantedEvents.isEmpty)

        let grantedSnapshot = PermissionSnapshot(
            canListenTap: false,
            canUseAX: true,
            canPostEvents: false
        )
        currentSnapshot = grantedSnapshot
        controller.pollPermissionsOnce()

        XCTAssertEqual(grantedEvents.count, 1)
        XCTAssertEqual(grantedEvents.first?.0, .accessibility)
        XCTAssertEqual(grantedEvents.first?.1, grantedSnapshot)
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

    func testRelocatedAppBundlesDisableDraggingShowInstallWarningAndRevealInFinder() {
        LocalizationManager.shared.language = .en
        let relocatedPaths = [
            "/Volumes/DevType/DevType.app",
            "/Users/tester/Downloads/DevType.app",
            "/Users/tester/DevType/.build/DevType.app",
            "/private/var/folders/xx/abc/T/AppTranslocation/12345678-1234-1234-1234-1234567890AB/d/DevType.app",
            "/tmp/DevType.app",
            "/ApplicationsFake/DevType.app"
        ]

        for path in relocatedPaths {
            let relocatedURL = URL(fileURLWithPath: path)
            var revealedURLs: [URL] = []
            let controller = PermissionDragCompanionController(
                probe: {
                    PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
                },
                isPackagedProvider: { true },
                bundleURLProvider: { relocatedURL },
                revealInFinder: { revealedURLs.append($0) },
                pollInterval: 0,
                autoDismissDelay: 0
            )
            defer { controller.dismiss() }

            controller.show(for: .accessibility)
            XCTAssertTrue(controller.isVisible, "Expected helper visible for \(path)")
            XCTAssertEqual(controller.bundleStateForTesting, .relocatedAppBundle)
            XCTAssertEqual(
                controller.draggableViewForTesting?.isDraggingEnabled,
                false,
                "Dragging must be disabled for relocated bundle \(path)"
            )
            XCTAssertEqual(
                controller.instructionTextForTesting,
                LocalizationManager.shared.s("permission.dragCompanion.relocated.instruction")
            )
            XCTAssertEqual(
                controller.statusTextForTesting,
                LocalizationManager.shared.s("permission.dragCompanion.status.relocated")
            )
            XCTAssertEqual(
                controller.dragHelpForTesting,
                LocalizationManager.shared.s("permission.dragCompanion.relocated.dragHelp")
            )

            controller.revealButtonForTesting?.performClick(nil)
            XCTAssertEqual(revealedURLs, [relocatedURL])
        }
    }

    func testPreferredApplicationsInstallEnablesDraggingAndCarriesCanonicalURL() {
        let canonicalURL = URL(fileURLWithPath: "/Applications/DevType.app")
        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            bundleURLProvider: { canonicalURL },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.bundleStateForTesting, .installedAtPreferredPath)
        XCTAssertEqual(controller.draggableViewForTesting?.isDraggingEnabled, true)

        guard let draggable = controller.draggableViewForTesting else {
            return XCTFail("Expected DraggableAppBundleView to exist")
        }
        let item = draggable.makeDraggingItem()
        let draggedURL = (item.item as? URL) ?? (item.item as? NSURL).map { $0 as URL }
        XCTAssertEqual(draggedURL, canonicalURL)
    }

    func testUserAndNestedApplicationsInstallsEnableDraggingAndCarryExactBundleURL() {
        let homeURL = FileManager.default.homeDirectoryForCurrentUser
        let preferredURLs = [
            homeURL.appendingPathComponent("Applications/DevType.app"),
            URL(fileURLWithPath: "/Applications/Utilities/DevType.app"),
            homeURL.appendingPathComponent("Applications/Tools/DevType.app")
        ]

        for bundleURL in preferredURLs {
            let controller = PermissionDragCompanionController(
                probe: {
                    PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
                },
                isPackagedProvider: { true },
                bundleURLProvider: { bundleURL },
                revealInFinder: { _ in },
                pollInterval: 0,
                autoDismissDelay: 0
            )
            defer { controller.dismiss() }

            controller.show(for: .accessibility)
            XCTAssertTrue(controller.isVisible, "Expected helper visible for \(bundleURL.path)")
            XCTAssertEqual(
                controller.bundleStateForTesting,
                .installedAtPreferredPath,
                "Expected installedAtPreferredPath for \(bundleURL.path)"
            )
            XCTAssertEqual(
                controller.draggableViewForTesting?.isDraggingEnabled,
                true,
                "Expected dragging enabled for \(bundleURL.path)"
            )

            guard let draggable = controller.draggableViewForTesting else {
                XCTFail("Expected DraggableAppBundleView to exist for \(bundleURL.path)")
                continue
            }
            let item = draggable.makeDraggingItem()
            let draggedURL = (item.item as? URL) ?? (item.item as? NSURL).map { $0 as URL }
            XCTAssertEqual(draggedURL, bundleURL)
        }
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
            "permission.dragCompanion.relocated.instruction",
            "permission.dragCompanion.status.waiting.accessibility",
            "permission.dragCompanion.status.waiting.inputMonitoring",
            "permission.dragCompanion.status.dragging",
            "permission.dragCompanion.status.dropped",
            "permission.dragCompanion.status.dragCancelled",
            "permission.dragCompanion.status.granted.accessibility",
            "permission.dragCompanion.status.granted.inputMonitoring",
            "permission.dragCompanion.status.unpackaged",
            "permission.dragCompanion.status.relocated",
            "permission.dragCompanion.status.relocateFailed",
            "permission.dragCompanion.granted.instruction",
            "permission.dragCompanion.moveToApplications",
            "permission.dragCompanion.movingToApplications",
            "permission.dragCompanion.revealInFinder",
            "permission.dragCompanion.copyAppPath",
            "permission.dragCompanion.close",
            "permission.dragCompanion.dragHelp",
            "permission.dragCompanion.relocated.dragHelp",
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
            bundleURLProvider: { URL(fileURLWithPath: "/Users/tester/Downloads/DevType.app") },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let englishTitle = controller.titleTextForTesting
        let englishRelocatedInstruction = controller.instructionTextForTesting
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
        XCTAssertNotEqual(controller.instructionTextForTesting, englishRelocatedInstruction)
        XCTAssertEqual(
            controller.instructionTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocated.instruction")
        )
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.relocated")
        )
        XCTAssertEqual(
            controller.dragHelpForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocated.dragHelp")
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
            controller.instructionTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocated.instruction")
        )
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.relocated")
        )
        XCTAssertEqual(
            controller.dragHelpForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocated.dragHelp")
        )
        XCTAssertEqual(
            controller.draggableViewForTesting?.accessibilityCustomActions()?.map(\.name),
            [
                LocalizationManager.shared.s("permission.dragCompanion.revealInFinder"),
                LocalizationManager.shared.s("permission.dragCompanion.copyAppPath")
            ]
        )
    }

    func testOnboardingRequestWaitsForSystemSettingsAndPreservesGrantConfirmation() {
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var requestedKinds: [PermissionKind] = []
        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            settingsDeepLinker: SettingsDeepLinker(openURL: { _ in true }),
            requestPermissionHandler: { requestedKinds.append($0) },
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            requestSettleInterval: 0.02,
            onFinished: { _ in }
        )
        _ = controller.view
        defer { controller.viewDidDisappear() }

        // Step 2: Request starts .awaitingSettings and must NOT open the companion after settle alone.
        controller.setStepForTesting(.inputMonitoring)
        controller.primaryButtonForTesting?.performClick(nil)
        XCTAssertEqual(requestedKinds, [.inputMonitoring])
        XCTAssertTrue(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .awaitingSettings(.inputMonitoring))
        XCTAssertFalse(companion.isVisible)

        let imSettleExpectation = expectation(description: "Input Monitoring settle keeps companion hidden")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            imSettleExpectation.fulfill()
        }
        wait(for: [imSettleExpectation], timeout: 1.0)
        XCTAssertFalse(companion.isVisible)
        XCTAssertTrue(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .awaitingSettings(.inputMonitoring))

        // Activating System Settings opens the companion and keeps observing for suspend/resume.
        controller.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertTrue(companion.isVisible)
        XCTAssertTrue(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .presentingCompanion(.inputMonitoring))

        // Step change calls dismissImmediately(), stopping observation and hiding immediately.
        controller.setStepForTesting(.accessibilityAndPost)
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .idle)

        // Step 3: Clicking Open Settings opens the companion immediately once SettingsDeepLinker succeeds.
        controller.secondaryButtonForTesting?.performClick(nil)
        XCTAssertTrue(companion.isVisible)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .presentingCompanion(.accessibility))

        // Granting Accessibility moves to .confirmingGrant and keeps the green confirmation visible
        // until autoDismissDelay expires, rather than dismissing immediately on render().
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        controller.renderForTesting()
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .confirmingGrant(.accessibility))
        XCTAssertTrue(companion.isVisible)
        XCTAssertTrue(companion.isGrantedForTesting)

        let autoDismissExpectation = expectation(description: "Granted companion auto-dismisses after delay")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            autoDismissExpectation.fulfill()
        }
        wait(for: [autoDismissExpectation], timeout: 1.0)
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .idle)
    }

    func testRecoveryRequestWaitsForSystemSettingsPreservesGrantConfirmationAndCleansUp() {
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var requestedKinds: [PermissionKind] = []
        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        // Recovery renders from coordinator status (#259), so the injected status follows the
        // same snapshot the request seam and companion read.
        let status = {
            PermissionCoordinator.Status(snapshot: snapshot, tapRunning: false, recommendsRelaunchForAX: false)
        }
        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            requestHandler: { requestedKinds.append($0) },
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            requestSettleInterval: 0.02,
            refreshCoordinatorStatus: { _ in status() },
            latestCoordinatorStatusProvider: { status() }
        )
        _ = controller.view
        defer { controller.viewDidDisappear() }

        // Accessibility Request enters .awaitingSettings and must NOT spawn companion on settle alone.
        controller.accessibilityRequestButtonForTesting?.performClick(nil)
        XCTAssertEqual(requestedKinds, [.accessibility])
        XCTAssertTrue(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .awaitingSettings(.accessibility))
        XCTAssertFalse(companion.isVisible)

        let axSettleExpectation = expectation(description: "Recovery Accessibility settle keeps companion hidden")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            axSettleExpectation.fulfill()
        }
        wait(for: [axSettleExpectation], timeout: 1.0)
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .awaitingSettings(.accessibility))

        // Activating System Settings opens companion and keeps observing for suspend/resume.
        controller.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertTrue(companion.isVisible)
        XCTAssertTrue(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .presentingCompanion(.accessibility))

        // Granting Accessibility enters .confirmingGrant and keeps companion visible until autoDismissDelay.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        controller.refreshPermissionsForTesting()
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .confirmingGrant(.accessibility))
        XCTAssertTrue(companion.isVisible)
        XCTAssertTrue(companion.isGrantedForTesting)

        let grantDismissExpectation = expectation(description: "Recovery granted companion auto-dismisses after delay")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            grantDismissExpectation.fulfill()
        }
        wait(for: [grantDismissExpectation], timeout: 1.0)
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .idle)

        // Open Settings succeeding opens companion immediately for Input Monitoring.
        let imURLs = SettingsDeepLinker.settingsURLs(for: .inputMonitoring)
        controller.presentOpenResultForTesting(
            SettingsDeepLinker.OpenResult(
                modernURL: imURLs.modern,
                legacyURL: imURLs.legacy,
                usedModern: true,
                didOpen: true
            ),
            kind: .inputMonitoring
        )
        XCTAssertTrue(companion.isVisible)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .presentingCompanion(.inputMonitoring))

        // Window close (viewDidDisappear) dismisses immediately and stops observing.
        controller.viewDidDisappear()
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .idle)

        // Refresh UI state so Post Events button is enabled again after viewDidDisappear cleared requestInFlight.
        controller.refreshPermissionsForTesting()

        // Post Events remains ineligible for the drag helper.
        controller.postEventRequestButtonForTesting?.performClick(nil)
        XCTAssertEqual(requestedKinds, [.accessibility, .postEvent])
        XCTAssertFalse(controller.isObservingSystemSettingsActivationForTesting)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .idle)

        let postSettleExpectation = expectation(description: "Post Events settle never shows drag helper")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            postSettleExpectation.fulfill()
        }
        wait(for: [postSettleExpectation], timeout: 1.0)
        XCTAssertFalse(companion.isVisible)
    }

    func testPresentationCoordinatorStateMachineTransitionsAndDeduplicatesActivation() {
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let coordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter()
        )
        defer { coordinator.dismissImmediately() }

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)

        // Request enters .awaitingSettings and ignores unrelated app activations.
        coordinator.beginRequest(for: .accessibility)
        XCTAssertEqual(coordinator.state, .awaitingSettings(.accessibility))
        XCTAssertTrue(coordinator.isObservingSystemSettingsActivation)
        XCTAssertFalse(companion.isVisible)

        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.TextEdit")
        XCTAssertEqual(coordinator.state, .awaitingSettings(.accessibility))
        XCTAssertFalse(companion.isVisible)

        // System Settings activation opens companion and keeps observing workspace focus.
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))
        XCTAssertTrue(coordinator.isObservingSystemSettingsActivation)
        XCTAssertTrue(companion.isVisible)

        // User dismissing companion returns coordinator to .idle; later Settings activation stays idle.
        companion.dismiss()
        XCTAssertEqual(coordinator.state, .idle)
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(companion.isVisible)

        // openSettingsSucceeded opens immediately and handlePermissionSnapshot preserves confirmation.
        coordinator.openSettingsSucceeded(for: .accessibility)
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))
        XCTAssertTrue(companion.isVisible)

        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        coordinator.handlePermissionSnapshot(snapshot)
        XCTAssertEqual(coordinator.state, .confirmingGrant(.accessibility))
        XCTAssertTrue(companion.isVisible)
        XCTAssertTrue(companion.isGrantedForTesting)

        // Repeated snapshot updates during confirmation must not cancel the confirmation timer.
        coordinator.handlePermissionSnapshot(snapshot)
        XCTAssertEqual(coordinator.state, .confirmingGrant(.accessibility))
        XCTAssertTrue(companion.isVisible)

        let dismissed = expectation(description: "Coordinator returns to idle after auto-dismiss")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            dismissed.fulfill()
        }
        wait(for: [dismissed], timeout: 1.0)
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(coordinator.state, .idle)
    }

    func testPresentationCoordinatorCompanionPollingAutoAdvancesOnboardingWithoutCancellingConfirmation() {
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let controller = PermissionOnboardingController(
            permissionSnapshotProvider: { snapshot },
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            requestSettleInterval: 0.02,
            onFinished: { _ in }
        )
        _ = controller.view
        defer { controller.viewDidDisappear() }

        controller.setStepForTesting(.inputMonitoring)
        controller.presentationCoordinatorForTesting.openSettingsSucceeded(for: .inputMonitoring)
        XCTAssertTrue(companion.isVisible)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .presentingCompanion(.inputMonitoring))

        // Granting Input Monitoring via companion poll auto-advances Setup immediately while
        // keeping the companion in its green confirmation state until autoDismissDelay elapses.
        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        companion.pollPermissionsOnce()

        XCTAssertEqual(controller.currentStepForTesting, .accessibilityAndPost)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .confirmingGrant(.inputMonitoring))
        XCTAssertTrue(companion.isVisible)
        XCTAssertTrue(companion.isGrantedForTesting)

        let autoDismiss = expectation(description: "Onboarding polling grant auto-dismisses after delay")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            autoDismiss.fulfill()
        }
        wait(for: [autoDismiss], timeout: 1.0)
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(controller.presentationCoordinatorForTesting.state, .idle)
    }

    func testPresentationCoordinatorHandlesGrantWhileAwaitingAndKindSwitching() {
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let coordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter()
        )
        defer { coordinator.dismissImmediately() }

        // Grant arriving while only .awaitingSettings stops observing and returns to .idle.
        coordinator.beginRequest(for: .accessibility)
        XCTAssertTrue(coordinator.isObservingSystemSettingsActivation)
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        coordinator.handlePermissionSnapshot(snapshot)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(companion.isVisible)

        // Switching to a different permission kind dismisses the previous companion immediately.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        coordinator.openSettingsSucceeded(for: .inputMonitoring)
        XCTAssertTrue(companion.isVisible)
        XCTAssertEqual(coordinator.state, .presentingCompanion(.inputMonitoring))

        coordinator.beginRequest(for: .accessibility)
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(coordinator.state, .awaitingSettings(.accessibility))
        XCTAssertTrue(coordinator.isObservingSystemSettingsActivation)

        // Switching to an ineligible kind tears down observation and stays .idle.
        coordinator.beginRequest(for: .postEvent)
        XCTAssertFalse(companion.isVisible)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)
        XCTAssertEqual(coordinator.state, .idle)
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
        XCTAssertTrue(companion.contains("func completeGrant("))
        XCTAssertFalse(companion.contains("makeKeyAndOrderFront"))
        XCTAssertFalse(companion.contains("NSApp.activate"))

        let coordinator = try SourceTree.text("Sources/DevTypeAppCore/PermissionRequestPresentationCoordinator.swift")
        XCTAssertTrue(coordinator.contains("didActivateApplicationNotification"))
        XCTAssertTrue(coordinator.contains("systemSettingsBundleIdentifiers"))
        XCTAssertTrue(coordinator.contains("dragCompanion.show(for: kind, anchorScreen:"))
        XCTAssertTrue(coordinator.contains("dragCompanion.completeGrant(for: kind, snapshot: snapshot)"))
        XCTAssertTrue(coordinator.contains("dragCompanion.dismiss()"))

        let onboarding = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
        XCTAssertTrue(onboarding.contains("presentationCoordinator.beginRequest(for: kind)"))
        XCTAssertTrue(onboarding.contains("presentationCoordinator.scheduleRequestSettle("))
        XCTAssertTrue(onboarding.contains("presentationCoordinator.handleApplicationDidBecomeActive("))
        XCTAssertTrue(onboarding.contains("presentationCoordinator.openSettingsSucceeded("))
        XCTAssertTrue(onboarding.contains("presentationCoordinator.handlePermissionSnapshot(snapshot)"))
        XCTAssertTrue(onboarding.contains("presentationCoordinator.dismissImmediately()"))
        XCTAssertTrue(onboarding.contains("presentationCoordinator.refreshLocalization()"))
        XCTAssertFalse(onboarding.contains("pendingRequestSettle"))
        XCTAssertFalse(onboarding.contains("dragCompanion.show("))
        XCTAssertFalse(onboarding.contains("dragCompanion.dismiss()"))

        let recovery = try SourceTree.text("Sources/DevTypeAppCore/PermissionRecoveryController.swift")
        XCTAssertTrue(recovery.contains("presentationCoordinator.beginRequest(for: kind)"))
        XCTAssertTrue(recovery.contains("presentationCoordinator.scheduleRequestSettle("))
        XCTAssertTrue(recovery.contains("presentationCoordinator.handleApplicationDidBecomeActive("))
        XCTAssertTrue(recovery.contains("presentationCoordinator.openSettingsSucceeded("))
        XCTAssertTrue(recovery.contains("presentationCoordinator.handlePermissionSnapshot("))
        XCTAssertTrue(recovery.contains("presentationCoordinator.dismissImmediately()"))
        XCTAssertTrue(recovery.contains("presentationCoordinator.refreshLocalization()"))
        XCTAssertFalse(recovery.contains("pendingRequestSettle"))
        XCTAssertFalse(recovery.contains("dragCompanion.show("))
        XCTAssertFalse(recovery.contains("dragCompanion.dismiss()"))
    }

    func testPresentationCoordinatorDefersSettleWhileInactiveAndResolvesOnActivation() {
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var snapshot = denied
        var isAppActive = false
        var outcomes: [PermissionRequestPresentationCoordinator.SettleOutcome] = []

        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let coordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            isApplicationActiveProvider: { isAppActive },
            requestSettleInterval: 0.02
        )
        defer { coordinator.dismissImmediately() }

        coordinator.beginRequest(for: .inputMonitoring)
        coordinator.scheduleRequestSettle(
            for: .inputMonitoring,
            snapshotProvider: { snapshot },
            onSettled: { outcomes.append($0) }
        )
        XCTAssertEqual(coordinator.settleState, .settling(.inputMonitoring))
        XCTAssertTrue(coordinator.isRequestInFlight)

        let deferredExpectation = expectation(description: "Settle defers while app is inactive")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            deferredExpectation.fulfill()
        }
        wait(for: [deferredExpectation], timeout: 1.0)

        XCTAssertEqual(coordinator.settleState, .deferredUntilActivation(.inputMonitoring))
        XCTAssertTrue(coordinator.isRequestInFlight)
        XCTAssertTrue(outcomes.isEmpty)

        // Returning while still denied resolves as .stillMissing and clears in-flight state.
        isAppActive = true
        XCTAssertTrue(coordinator.handleApplicationDidBecomeActive(snapshot: snapshot))
        XCTAssertEqual(coordinator.settleState, .idle)
        XCTAssertFalse(coordinator.isRequestInFlight)
        XCTAssertEqual(outcomes, [.stillMissing(.inputMonitoring, denied)])

        // Returning after a grant resolves as .granted without flashing failure state.
        isAppActive = false
        coordinator.beginRequest(for: .accessibility)
        coordinator.scheduleRequestSettle(
            for: .accessibility,
            snapshotProvider: { snapshot },
            onSettled: { outcomes.append($0) }
        )

        let secondDeferred = expectation(description: "Accessibility settle defers while inactive")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            secondDeferred.fulfill()
        }
        wait(for: [secondDeferred], timeout: 1.0)
        XCTAssertEqual(coordinator.settleState, .deferredUntilActivation(.accessibility))

        let grantedAX = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        snapshot = grantedAX
        isAppActive = true
        XCTAssertTrue(coordinator.handleApplicationDidBecomeActive(snapshot: grantedAX))
        XCTAssertEqual(coordinator.settleState, .idle)
        XCTAssertFalse(coordinator.isRequestInFlight)
        XCTAssertEqual(outcomes, [.stillMissing(.inputMonitoring, denied), .granted(.accessibility, grantedAX)])
    }

    func testPresentationCoordinatorDefersWhilePresentingCompanionAndCancelsOnGrantOrDismiss() {
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var snapshot = denied
        var outcomes: [PermissionRequestPresentationCoordinator.SettleOutcome] = []

        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let coordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            isApplicationActiveProvider: { true },
            requestSettleInterval: 0.02
        )
        defer { coordinator.dismissImmediately() }

        // Even when app reports active, .presentingCompanion defers settle escalation.
        coordinator.beginRequest(for: .accessibility)
        coordinator.scheduleRequestSettle(
            for: .accessibility,
            snapshotProvider: { snapshot },
            onSettled: { outcomes.append($0) }
        )
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))

        let companionDeferred = expectation(description: "Settle defers while presenting companion")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            companionDeferred.fulfill()
        }
        wait(for: [companionDeferred], timeout: 1.0)
        XCTAssertEqual(coordinator.settleState, .deferredUntilActivation(.accessibility))
        XCTAssertTrue(outcomes.isEmpty)

        // Granting via the floating drag companion cancels deferred settle without failure copy.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        companion.pollPermissionsOnce()
        XCTAssertEqual(coordinator.settleState, .idle)
        XCTAssertFalse(coordinator.isRequestInFlight)
        XCTAssertEqual(coordinator.state, .confirmingGrant(.accessibility))
        XCTAssertTrue(outcomes.isEmpty)

        // Granting via live snapshot also cancels deferred settle immediately.
        snapshot = denied
        coordinator.dismissImmediately()
        coordinator.beginRequest(for: .inputMonitoring)
        coordinator.scheduleRequestSettle(
            for: .inputMonitoring,
            snapshotProvider: { snapshot },
            onSettled: { outcomes.append($0) }
        )
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        let imDeferred = expectation(description: "Input Monitoring settle defers while presenting companion")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            imDeferred.fulfill()
        }
        wait(for: [imDeferred], timeout: 1.0)
        XCTAssertEqual(coordinator.settleState, .deferredUntilActivation(.inputMonitoring))

        snapshot = PermissionSnapshot(canListenTap: true, canUseAX: false, canPostEvents: false)
        coordinator.handlePermissionSnapshot(snapshot)
        XCTAssertEqual(coordinator.settleState, .idle)
        XCTAssertFalse(coordinator.isRequestInFlight)
        XCTAssertTrue(outcomes.isEmpty)
    }

    func testPresentationCoordinatorSettlesFrontmostSuppressedPromptAndPostEvents() {
        let denied = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var outcomes: [PermissionRequestPresentationCoordinator.SettleOutcome] = []

        let companion = PermissionDragCompanionController(
            probe: { denied },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        let coordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            isApplicationActiveProvider: { true },
            requestSettleInterval: 0.02
        )
        defer { coordinator.dismissImmediately() }

        // Suppressed TCC prompt: app stays active and Settings never activates.
        coordinator.beginRequest(for: .inputMonitoring)
        coordinator.scheduleRequestSettle(
            for: .inputMonitoring,
            snapshotProvider: { denied },
            onSettled: { outcomes.append($0) }
        )
        let imSettled = expectation(description: "Suppressed prompt settles while app stays active")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            imSettled.fulfill()
        }
        wait(for: [imSettled], timeout: 1.0)

        XCTAssertEqual(coordinator.settleState, .idle)
        XCTAssertFalse(coordinator.isRequestInFlight)
        XCTAssertEqual(coordinator.state, .awaitingSettings(.inputMonitoring))
        XCTAssertEqual(outcomes, [.stillMissing(.inputMonitoring, denied)])

        // Post Events has no companion, stays frontmost, and settles normally.
        coordinator.beginRequest(for: .postEvent)
        coordinator.scheduleRequestSettle(
            for: .postEvent,
            snapshotProvider: { denied },
            onSettled: { outcomes.append($0) }
        )
        let postSettled = expectation(description: "Post Events settles while app stays active")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            postSettled.fulfill()
        }
        wait(for: [postSettled], timeout: 1.0)

        XCTAssertEqual(coordinator.settleState, .idle)
        XCTAssertFalse(coordinator.isRequestInFlight)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertEqual(outcomes, [.stillMissing(.inputMonitoring, denied), .stillMissing(.postEvent, denied)])
    }

    func testRecoveryDefersStillMissingAndTapAlertWhileInactiveAndResolvesOnReturn() {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var isAppActive = false
        var requestedKinds: [PermissionKind] = []
        var tapAlertFlags: [Bool] = []

        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let status = {
            PermissionCoordinator.Status(snapshot: snapshot, tapRunning: false, recommendsRelaunchForAX: false)
        }
        let controller = PermissionRecoveryController(
            permissionSnapshotProvider: { snapshot },
            requestHandler: { requestedKinds.append($0) },
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            isApplicationActiveProvider: { isAppActive },
            requestSettleInterval: 0.02,
            refreshCoordinatorStatus: { presentAlert in
                tapAlertFlags.append(presentAlert)
                return status()
            },
            latestCoordinatorStatusProvider: { status() }
        )
        _ = controller.view
        defer { controller.viewDidDisappear() }
        // Loading the view starts two off-main identity lookups, and each re-renders when it lands.
        // Let both land first, so every status refresh counted below comes from the request flow.
        let identityLoaded = expectation(description: "Identity lookups finished")
        identityLoaded.expectedFulfillmentCount = 2
        ProcessIdentity.shared.refreshCDHashAsync { _ in identityLoaded.fulfill() }
        ProcessIdentity.shared.refreshDevelopmentBundlePresenceAsync { _ in identityLoaded.fulfill() }
        wait(for: [identityLoaded], timeout: 30)
        tapAlertFlags.removeAll()

        // Single-flight Request while DevType loses focus to macOS prompt.
        controller.accessibilityRequestButtonForTesting?.performClick(nil)
        controller.accessibilityRequestButtonForTesting?.performClick(nil)
        XCTAssertEqual(requestedKinds, [.accessibility])
        XCTAssertTrue(controller.requestInFlightForTesting)
        XCTAssertEqual(tapAlertFlags, [false])

        let deferredExpectation = expectation(description: "Recovery settle defers while inactive")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            deferredExpectation.fulfill()
        }
        wait(for: [deferredExpectation], timeout: 1.0)

        XCTAssertEqual(
            controller.presentationCoordinatorForTesting.settleState,
            .deferredUntilActivation(.accessibility)
        )
        XCTAssertTrue(controller.requestInFlightForTesting)
        XCTAssertFalse(controller.settingsFallbackLabelForTesting.stringValue.contains(loc.s("recovery.stillMissing")))
        XCTAssertEqual(tapAlertFlags, [false])

        // Returning to DevType while still denied resolves settle, appends stillMissing, and presents tap alert.
        isAppActive = true
        controller.refreshFromAppActivation()
        XCTAssertFalse(controller.requestInFlightForTesting)
        XCTAssertEqual(controller.accessibilityRequestButtonForTesting?.isEnabled, true)
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.stringValue.contains(loc.s("recovery.stillMissing")))
        XCTAssertEqual(tapAlertFlags, [false, true])

        // Returning after a grant clears fallback without appending stillMissing.
        isAppActive = false
        tapAlertFlags.removeAll()
        controller.accessibilityRequestButtonForTesting?.performClick(nil)
        let secondDeferred = expectation(description: "Second recovery settle defers while inactive")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
            secondDeferred.fulfill()
        }
        wait(for: [secondDeferred], timeout: 1.0)

        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        isAppActive = true
        controller.refreshFromAppActivation()
        XCTAssertFalse(controller.requestInFlightForTesting)
        XCTAssertEqual(controller.accessibilityStatusTextForTesting, loc.s("recovery.status.granted"))
        XCTAssertTrue(controller.settingsFallbackLabelForTesting.isHidden)
        XCTAssertEqual(tapAlertFlags, [false, true])
    }

    func testControllersBuildTheDefaultCompanionFromTheInjectedSnapshot() {
        _ = NSApplication.shared
        // Exactly one of the two states disagrees with whatever live TCC reports for the test
        // runner, so a default companion that probes live TCC fails one of these rows.
        for granted in [true, false] {
            let snapshot = PermissionSnapshot(canListenTap: granted, canUseAX: granted, canPostEvents: granted)
            let onboarding = PermissionOnboardingController(
                permissionSnapshotProvider: { snapshot },
                onFinished: { _ in }
            )
            let recovery = PermissionRecoveryController(permissionSnapshotProvider: { snapshot })
            for (name, companion) in [
                ("onboarding", onboarding.dragCompanionForTesting),
                ("recovery", recovery.dragCompanionForTesting)
            ] {
                companion.show(for: .accessibility)
                XCTAssertEqual(
                    companion.isVisible,
                    !granted,
                    "\(name) companion must follow the injected snapshot (granted=\(granted))"
                )
                companion.dismiss()
            }
        }
    }

    func testSuspendAndResumeTracksSystemSettingsFocusAndPausesPolling() throws {
        let displayA = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let displayB = NSRect(x: 1_440, y: 0, width: 1_920, height: 1_080)
        var settingsFrame = NSRect(x: 200, y: 200, width: 700, height: 540)

        let companion = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 60,
            autoDismissDelay: 0.08,
            visibleFrameProvider: { displayA },
            screenVisibleFramesProvider: { [displayA, displayB] },
            systemSettingsWindowFrameProvider: { settingsFrame }
        )
        let coordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            suspensionTimeout: 30
        )
        defer { coordinator.dismissImmediately() }

        coordinator.openSettingsSucceeded(for: .accessibility)
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))
        XCTAssertTrue(companion.isVisible)
        XCTAssertFalse(companion.isSuspendedForTesting)
        XCTAssertTrue(companion.isPollingForTesting)
        let initialPanel = try XCTUnwrap(companion.panelForTesting)
        XCTAssertTrue(displayA.contains(initialPanel.frame))

        // Switching to an unrelated app suspends the companion, hides the panel, and stops pollTimer.
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.Safari")
        XCTAssertEqual(coordinator.state, .suspended(.accessibility))
        XCTAssertFalse(companion.isVisible)
        XCTAssertTrue(companion.isSuspendedForTesting)
        XCTAssertFalse(companion.isPollingForTesting)
        XCTAssertTrue(coordinator.hasActiveSuspensionTimeoutForTesting)
        XCTAssertTrue(coordinator.isObservingSystemSettingsActivation)
        XCTAssertNotNil(companion.panelForTesting, "Suspend must keep session panel intact")

        // Moving System Settings to monitor B and reactivating resumes, repositions, and restarts polling.
        settingsFrame = NSRect(x: 1_640, y: 240, width: 700, height: 540)
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))
        XCTAssertTrue(companion.isVisible)
        XCTAssertFalse(companion.isSuspendedForTesting)
        XCTAssertTrue(companion.isPollingForTesting)
        XCTAssertFalse(coordinator.hasActiveSuspensionTimeoutForTesting)
        XCTAssertTrue(companion.panelForTesting === initialPanel)
        XCTAssertTrue(displayB.contains(initialPanel.frame))
    }

    func testSuspensionTimeoutExpiresCleanlyToIdleAndIgnoresLaterSettingsActivation() {
        let companion = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let coordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            suspensionTimeout: 0.05
        )
        defer { coordinator.dismissImmediately() }

        coordinator.openSettingsSucceeded(for: .inputMonitoring)
        XCTAssertEqual(coordinator.state, .presentingCompanion(.inputMonitoring))

        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.Notes")
        XCTAssertEqual(coordinator.state, .suspended(.inputMonitoring))
        XCTAssertFalse(companion.isVisible)

        let expired = expectation(description: "Suspension timeout expires coordinator to idle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            expired.fulfill()
        }
        wait(for: [expired], timeout: 1.0)

        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(companion.isVisible)
        XCTAssertNil(companion.panelForTesting)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)

        // Later System Settings activations must not reopen the expired helper.
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(companion.isVisible)
    }

    func testSystemSettingsTerminationDismissesPermanentlyFromPresentingAndSuspended() {
        let companion = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let coordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            suspensionTimeout: 30
        )
        defer { coordinator.dismissImmediately() }

        // Terminating while presenting dismisses permanently.
        coordinator.openSettingsSucceeded(for: .accessibility)
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))
        coordinator.handleTerminatedApplication(bundleIdentifier: "com.apple.TextEdit")
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))

        coordinator.handleTerminatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(companion.isVisible)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)

        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(companion.isVisible)

        // Terminating while suspended also dismisses permanently.
        coordinator.openSettingsSucceeded(for: .inputMonitoring)
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.Safari")
        XCTAssertEqual(coordinator.state, .suspended(.inputMonitoring))
        coordinator.handleTerminatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertNil(companion.panelForTesting)
        XCTAssertFalse(coordinator.hasActiveSuspensionTimeoutForTesting)
    }

    func testGrantWhileSuspendedDismissesCleanlyToIdle() {
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let coordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            suspensionTimeout: 30
        )
        defer { coordinator.dismissImmediately() }

        coordinator.openSettingsSucceeded(for: .accessibility)
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.Safari")
        XCTAssertEqual(coordinator.state, .suspended(.accessibility))

        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        coordinator.handlePermissionSnapshot(snapshot)
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertNil(companion.panelForTesting)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)
        XCTAssertFalse(coordinator.hasActiveSuspensionTimeoutForTesting)
    }

    func testDockedFrameOriginPlacesBesideSystemSettingsAndClampsSafely() {
        let panelSize = NSSize(width: 300, height: 320)
        let visibleFrame = NSRect(x: 0, y: 0, width: 1_440, height: 900)

        // Room on the right: dock 12pt to the right of System Settings, top-aligned.
        let centeredSettings = NSRect(x: 200, y: 200, width: 700, height: 560)
        let rightDocked = PermissionDragCompanionController.dockedFrameOrigin(
            panelSize: panelSize,
            settingsFrame: centeredSettings,
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(rightDocked.x, centeredSettings.maxX + 12)
        XCTAssertEqual(rightDocked.y, centeredSettings.maxY - panelSize.height)
        XCTAssertTrue(visibleFrame.contains(NSRect(origin: rightDocked, size: panelSize)))

        // Right edge tight, room on the left: fall back to left side of System Settings.
        let rightEdgeSettings = NSRect(x: 680, y: 200, width: 720, height: 560)
        let leftDocked = PermissionDragCompanionController.dockedFrameOrigin(
            panelSize: panelSize,
            settingsFrame: rightEdgeSettings,
            visibleFrame: visibleFrame
        )
        XCTAssertEqual(leftDocked.x, rightEdgeSettings.minX - 12 - panelSize.width)
        XCTAssertTrue(visibleFrame.contains(NSRect(origin: leftDocked, size: panelSize)))

        // Compact display where neither side fits: clamp cleanly inside visibleFrame.
        let compactVisible = NSRect(x: 0, y: 0, width: 800, height: 500)
        let wideSettings = NSRect(x: 50, y: 40, width: 700, height: 440)
        let clampedOrigin = PermissionDragCompanionController.dockedFrameOrigin(
            panelSize: panelSize,
            settingsFrame: wideSettings,
            visibleFrame: compactVisible
        )
        XCTAssertTrue(compactVisible.contains(NSRect(origin: clampedOrigin, size: panelSize)))

        // Quartz-to-AppKit conversion flips Y relative to primary display height.
        let quartzBounds = CGRect(x: 1_500, y: 120, width: 700, height: 500)
        let appKitRect = PermissionDragCompanionController.appKitFrame(
            fromQuartzBounds: quartzBounds,
            primaryScreenHeight: 900
        )
        XCTAssertEqual(appKitRect, NSRect(x: 1_500, y: 280, width: 700, height: 500))
    }

    func testCompanionDocksBesideSystemSettingsAndFallsBackWithoutBounds() throws {
        let displayA = NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let displayB = NSRect(x: 1_440, y: 0, width: 1_920, height: 1_080)
        var settingsBounds: NSRect? = NSRect(x: 1_640, y: 260, width: 720, height: 560)

        let controller = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 10,
            visibleFrameProvider: { displayA },
            screenVisibleFramesProvider: { [displayA, displayB] },
            systemSettingsWindowFrameProvider: { settingsBounds }
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let panel = try XCTUnwrap(controller.panelForTesting)
        XCTAssertTrue(displayB.contains(panel.frame), "Companion should dock on monitor B beside System Settings")
        XCTAssertEqual(panel.frame.origin.x, (settingsBounds?.maxX ?? 0) + 12)

        // When System Settings bounds are unavailable, fall back to screen-edge anchoring on visibleFrame.
        settingsBounds = nil
        controller.dismiss()
        controller.show(for: .accessibility)
        let fallbackPanel = try XCTUnwrap(controller.panelForTesting)
        let expectedFallback = PermissionDragCompanionController.frameOrigin(
            panelSize: fallbackPanel.frame.size,
            visibleFrame: displayA
        )
        XCTAssertEqual(fallbackPanel.frame.origin, expectedFallback)
    }

    func testPanelOmitsCanJoinAllSpacesAndWindowQueryAvoidsScreenRecordingTitles() throws {
        let controller = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { true },
            bundleURLProvider: { URL(fileURLWithPath: "/Applications/DevType.app") },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let panel = try XCTUnwrap(controller.panelForTesting)
        XCTAssertFalse(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))

        let source = try SourceTree.text("Sources/DevTypeAppCore/PermissionDragCompanionController.swift")
        XCTAssertTrue(source.contains("CGWindowListCopyWindowInfo"))
        XCTAssertTrue(source.contains(".optionOnScreenOnly"))
        XCTAssertFalse(
            source.contains("kCGWindowName"),
            "Querying kCGWindowName would trigger macOS Screen Recording permission prompts"
        )
    }

    func testDraggableAppBundleViewInvokesOnDragEndedCallback() {
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")
        let view = DraggableAppBundleView(bundleURL: bundleURL, isDraggingEnabled: true)
        var endedEvents: [(URL, NSDragOperation)] = []
        view.onDragEnded = { url, op in
            endedEvents.append((url, op))
        }

        view.finishDragSession(operation: .copy)
        view.finishDragSession(operation: [])

        XCTAssertEqual(endedEvents.count, 2)
        XCTAssertEqual(endedEvents[0].0, bundleURL)
        XCTAssertEqual(endedEvents[0].1, .copy)
        XCTAssertEqual(endedEvents[1].0, bundleURL)
        XCTAssertTrue(endedEvents[1].1.isEmpty)
    }

    func testDragStartedAndEndedUpdateStatusPillAnnounceAndPollImmediately() throws {
        LocalizationManager.shared.language = .en
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var probeCount = 0
        var announced: [String] = []
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")

        let controller = PermissionDragCompanionController(
            probe: {
                probeCount += 1
                return snapshot
            },
            isPackagedProvider: { true },
            bundleURLProvider: { bundleURL },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 10,
            announcementCoordinator: VoiceOverAnnouncementCoordinator(
                coalesceInterval: 0,
                post: { message, _, _ in announced.append(message) }
            )
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let tile = try XCTUnwrap(controller.draggableViewForTesting)
        let initialProbes = probeCount

        // Drag start updates statusPill and announces dragging.
        tile.onDragStarted?(bundleURL)
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.dragging")
        )
        XCTAssertEqual(announced.last, LocalizationManager.shared.s("permission.dragCompanion.status.dragging"))

        // Cancelled drag polls immediately, updates statusPill to cancelled, and announces it.
        tile.finishDragSession(operation: [])
        XCTAssertEqual(probeCount, initialProbes + 1)
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.dragCancelled")
        )
        XCTAssertEqual(announced.last, LocalizationManager.shared.s("permission.dragCompanion.status.dragCancelled"))

        // Completed drop without immediate grant polls immediately, updates statusPill to dropped, and announces it.
        tile.finishDragSession(operation: .copy)
        XCTAssertEqual(probeCount, initialProbes + 2)
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.dropped")
        )
        XCTAssertEqual(announced.last, LocalizationManager.shared.s("permission.dragCompanion.status.dropped"))

        // Completed drop when permission is now granted transitions immediately to granted confirmation.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        tile.finishDragSession(operation: .copy)
        XCTAssertEqual(probeCount, initialProbes + 3)
        XCTAssertTrue(controller.isGrantedForTesting)
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.granted.accessibility")
        )
        XCTAssertEqual(
            announced.last,
            LocalizationManager.shared.s("permission.dragCompanion.status.granted.accessibility")
        )
    }

    func testRelocatedBundleExposesMoveToApplicationsHidesCopyPathAndSkipsDevBundle() throws {
        LocalizationManager.shared.language = .en
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-companion-reloc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)

        let downloadsBundle = fakeHome.appendingPathComponent("Downloads/DevType.app", isDirectory: true)
        let contents = downloadsBundle.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try "<plist/>".write(
            to: contents.appendingPathComponent("Info.plist"),
            atomically: true,
            encoding: .utf8
        )

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" }
        )

        var relaunchedURLs: [URL] = []
        let relocationCoordinator = AppBundleRelocationCoordinator(
            bundleRelocator: relocator,
            relocateExecutor: { plan, replaceExisting, completion in
                completion(relocator.relocate(plan: plan, replaceExisting: replaceExisting))
            },
            relaunchURLHandler: { url in
                relaunchedURLs.append(url)
                return true
            }
        )

        let controller = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { true },
            bundleURLProvider: { downloadsBundle },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0,
            relocationCoordinator: relocationCoordinator
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let moveButton = try XCTUnwrap(controller.moveToApplicationsButtonForTesting)
        let copyButton = try XCTUnwrap(controller.copyPathButtonForTesting)
        XCTAssertFalse(moveButton.isHidden, "Eligible relocated bundle should expose Move to Applications & Relaunch")
        XCTAssertTrue(copyButton.isHidden, "Eligible relocated bundle should hide Copy App Path")
        XCTAssertEqual(
            moveButton.title,
            LocalizationManager.shared.s("permission.dragCompanion.moveToApplications")
        )
        XCTAssertTrue(controller.keyViewLoopForTesting.first === moveButton)
        XCTAssertFalse(controller.keyViewLoopForTesting.contains { $0 === copyButton })

        moveButton.performClick(nil)
        XCTAssertEqual(relaunchedURLs.count, 1)
        XCTAssertEqual(relaunchedURLs.first?.path, systemApps.appendingPathComponent("DevType.app").path)

        // Development bundles (.build/DevType.app) must never offer Move to Applications and keep Copy App Path visible.
        let devBundle = tempRoot.appendingPathComponent("Repo/.build/DevType.app", isDirectory: true)
        let devController = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { true },
            bundleURLProvider: { devBundle },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { devController.dismiss() }

        devController.show(for: .accessibility)
        XCTAssertEqual(devController.bundleStateForTesting, .relocatedAppBundle)
        XCTAssertEqual(devController.moveToApplicationsButtonForTesting?.isHidden, true)
        XCTAssertEqual(devController.copyPathButtonForTesting?.isHidden, false)
    }
}
