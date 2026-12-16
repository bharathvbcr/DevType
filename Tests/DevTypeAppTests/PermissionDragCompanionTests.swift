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
        XCTAssertFalse(panel.collectionBehavior.contains(.canJoinAllSpaces))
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
            "permission.dragCompanion.status.checking",
            "permission.dragCompanion.status.retry",
            "permission.dragCompanion.status.granted.accessibility",
            "permission.dragCompanion.status.granted.inputMonitoring",
            "permission.dragCompanion.status.unpackaged",
            "permission.dragCompanion.status.relocated",
            "permission.dragCompanion.status.relocating",
            "permission.dragCompanion.status.relocateCancelled",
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

        // Activating System Settings opens the companion once and keeps workspace observation active
        // while presenting so leaving System Settings dismisses the helper.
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

        // Activating System Settings opens companion once and keeps workspace observation active.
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

        // System Settings activation opens companion once and keeps workspace observation active.
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))
        XCTAssertTrue(coordinator.isObservingSystemSettingsActivation)
        XCTAssertTrue(companion.isVisible)

        // User dismissing companion stops observation and returns coordinator to .idle; later Settings activation stays idle.
        companion.dismiss()
        XCTAssertEqual(coordinator.state, .idle)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)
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
        XCTAssertTrue(companion.contains("AppBundleRelocationCoordinator"))
        XCTAssertFalse(companion.contains(".canJoinAllSpaces"))
        XCTAssertFalse(companion.contains("makeKeyAndOrderFront"))
        XCTAssertFalse(companion.contains("NSApp.activate"))

        let coordinator = try SourceTree.text("Sources/DevTypeAppCore/PermissionRequestPresentationCoordinator.swift")
        XCTAssertTrue(coordinator.contains("didActivateApplicationNotification"))
        XCTAssertTrue(coordinator.contains("didTerminateApplicationNotification"))
        XCTAssertTrue(coordinator.contains("didHideApplicationNotification"))
        XCTAssertTrue(coordinator.contains("systemSettingsBundleIdentifiers"))
        XCTAssertTrue(coordinator.contains("dragCompanion.show(for: kind, anchorScreen:"))
        XCTAssertTrue(coordinator.contains("dragCompanion.completeGrant(for: kind, snapshot: snapshot)"))
        XCTAssertTrue(coordinator.contains("dragCompanion.dismiss()"))

        let onboarding = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
        XCTAssertTrue(onboarding.contains("presentationCoordinator.beginRequest(for: kind)"))
        XCTAssertTrue(onboarding.contains("presentationCoordinator.openSettingsSucceeded("))
        XCTAssertTrue(onboarding.contains("presentationCoordinator.handlePermissionSnapshot(snapshot)"))
        XCTAssertTrue(onboarding.contains("presentationCoordinator.dismissImmediately()"))
        XCTAssertTrue(onboarding.contains("presentationCoordinator.refreshLocalization()"))
        XCTAssertFalse(onboarding.contains("dragCompanion.show("))
        XCTAssertFalse(onboarding.contains("dragCompanion.dismiss()"))

        let recovery = try SourceTree.text("Sources/DevTypeAppCore/PermissionRecoveryController.swift")
        XCTAssertTrue(recovery.contains("presentationCoordinator.beginRequest(for: kind)"))
        XCTAssertTrue(recovery.contains("presentationCoordinator.openSettingsSucceeded("))
        XCTAssertTrue(recovery.contains("presentationCoordinator.handlePermissionSnapshot("))
        XCTAssertTrue(recovery.contains("presentationCoordinator.dismissImmediately()"))
        XCTAssertTrue(recovery.contains("presentationCoordinator.refreshLocalization()"))
        XCTAssertFalse(recovery.contains("dragCompanion.show("))
        XCTAssertFalse(recovery.contains("dragCompanion.dismiss()"))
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

    func testWorkspaceLifecycleDismissesOnUnrelatedAppTerminateAndHide() {
        let snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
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
            ownBundleIdentifierProvider: { "com.devtype.app" }
        )
        defer { coordinator.dismissImmediately() }

        // Activating an unrelated app while presenting dismisses and returns to .idle.
        coordinator.openSettingsSucceeded(for: .accessibility)
        XCTAssertTrue(companion.isVisible)
        XCTAssertTrue(coordinator.isObservingSystemSettingsActivation)
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))

        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.Safari")
        XCTAssertFalse(companion.isVisible)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)
        XCTAssertEqual(coordinator.state, .idle)

        // Terminating System Settings dismisses the helper.
        coordinator.openSettingsSucceeded(for: .inputMonitoring)
        XCTAssertTrue(companion.isVisible)
        coordinator.handleTerminatedApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertFalse(companion.isVisible)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)
        XCTAssertEqual(coordinator.state, .idle)

        // Hiding System Settings dismisses the helper; hiding an unrelated app does not.
        coordinator.openSettingsSucceeded(for: .accessibility)
        XCTAssertTrue(companion.isVisible)
        coordinator.handleHiddenApplication(bundleIdentifier: "com.apple.Safari")
        XCTAssertTrue(companion.isVisible)
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))

        coordinator.handleHiddenApplication(bundleIdentifier: "com.apple.Preferences")
        XCTAssertFalse(companion.isVisible)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)
        XCTAssertEqual(coordinator.state, .idle)
    }

    func testWorkspaceLifecycleAllowsSecurityAgentOwnAppAndRevealInFinderGraceWindow() {
        let snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var currentTime = Date(timeIntervalSince1970: 1_000)
        var revealedURLs: [URL] = []
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")
        let companion = PermissionDragCompanionController(
            probe: { snapshot },
            isPackagedProvider: { true },
            bundleURLProvider: { bundleURL },
            revealInFinder: { revealedURLs.append($0) },
            pollInterval: 0,
            autoDismissDelay: 0.08
        )
        let coordinator = PermissionRequestPresentationCoordinator(
            dragCompanion: companion,
            workspaceNotificationCenter: NotificationCenter(),
            ownBundleIdentifierProvider: { "com.devtype.app" },
            finderGraceInterval: 5.0,
            nowProvider: { currentTime }
        )
        defer { coordinator.dismissImmediately() }

        coordinator.openSettingsSucceeded(for: .accessibility)
        XCTAssertTrue(companion.isVisible)

        // Allowlisted apps keep the helper open.
        for allowed in [
            "com.apple.systempreferences",
            "com.apple.Preferences",
            "com.devtype.app",
            "com.apple.SecurityAgent"
        ] {
            coordinator.handleActivatedApplication(bundleIdentifier: allowed)
            XCTAssertTrue(companion.isVisible, "Expected helper to remain open for \(allowed)")
            XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))
        }

        // Clicking Reveal in Finder opens a brief grace window for com.apple.finder.
        companion.revealButtonForTesting?.performClick(nil)
        XCTAssertEqual(revealedURLs, [bundleURL])
        currentTime = currentTime.addingTimeInterval(2.0)
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.finder")
        XCTAssertTrue(companion.isVisible)
        XCTAssertEqual(coordinator.state, .presentingCompanion(.accessibility))

        // After the grace window expires, activating Finder dismisses the helper.
        currentTime = currentTime.addingTimeInterval(4.0)
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.finder")
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(coordinator.state, .idle)
    }

    func testWorkspaceEventsDoNotCancelConfirmingGrantTimer() {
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
            ownBundleIdentifierProvider: { "com.devtype.app" }
        )
        defer { coordinator.dismissImmediately() }

        coordinator.openSettingsSucceeded(for: .accessibility)
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        coordinator.handlePermissionSnapshot(snapshot)
        XCTAssertEqual(coordinator.state, .confirmingGrant(.accessibility))
        XCTAssertTrue(companion.isVisible)
        XCTAssertFalse(coordinator.isObservingSystemSettingsActivation)

        // Unrelated app activation, Settings termination, and Settings hide must not cancel confirmation.
        coordinator.handleActivatedApplication(bundleIdentifier: "com.apple.Safari")
        coordinator.handleTerminatedApplication(bundleIdentifier: "com.apple.systempreferences")
        coordinator.handleHiddenApplication(bundleIdentifier: "com.apple.systempreferences")
        XCTAssertEqual(coordinator.state, .confirmingGrant(.accessibility))
        XCTAssertTrue(companion.isVisible)
        XCTAssertTrue(companion.isGrantedForTesting)

        let autoDismiss = expectation(description: "Confirming grant still auto-dismisses on schedule")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            autoDismiss.fulfill()
        }
        wait(for: [autoDismiss], timeout: 1.0)
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(coordinator.state, .idle)
    }

    func testDraggableAppBundleViewDragCallbacksImmediatePollSettleRecheckAndVoiceOver() throws {
        LocalizationManager.shared.language = .en
        let bundleURL = URL(fileURLWithPath: "/Applications/DevType.app")
        var snapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        var probeCount = 0
        var announced: [String] = []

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
            dragSettleRecheckDelay: 0.03,
            announcementCoordinator: VoiceOverAnnouncementCoordinator(
                coalesceInterval: 0,
                post: { message, _, _ in announced.append(message) }
            )
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let draggable = try XCTUnwrap(controller.draggableViewForTesting)
        XCTAssertEqual(probeCount, 1)

        // Drag start updates statusPill and announces dragging guidance.
        draggable.onDragStarted?(bundleURL)
        let draggingText = LocalizationManager.shared.s("permission.dragCompanion.status.dragging")
        XCTAssertEqual(controller.statusTextForTesting, draggingText)
        XCTAssertEqual(announced.last, draggingText)

        // Ending drag with empty operation polls immediately, shows retry hint, and announces it.
        draggable.finishDragSession(operation: [])
        XCTAssertEqual(probeCount, 2)
        let retryText = LocalizationManager.shared.s("permission.dragCompanion.status.retry")
        XCTAssertEqual(controller.statusTextForTesting, retryText)
        XCTAssertEqual(announced.last, retryText)

        // Ending drag with an accepted operation polls immediately, shows checking, and schedules a settle re-check.
        draggable.finishDragSession(operation: .copy)
        XCTAssertEqual(probeCount, 3)
        let checkingText = LocalizationManager.shared.s("permission.dragCompanion.status.checking")
        XCTAssertEqual(controller.statusTextForTesting, checkingText)
        XCTAssertEqual(announced.last, checkingText)

        // Permission flips right before the settle re-check fires.
        snapshot = PermissionSnapshot(canListenTap: false, canUseAX: true, canPostEvents: false)
        let settleExpectation = expectation(description: "Post-drop settle re-check detects grant")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            settleExpectation.fulfill()
        }
        wait(for: [settleExpectation], timeout: 1.0)
        XCTAssertGreaterThanOrEqual(probeCount, 4)
        XCTAssertTrue(controller.isGrantedForTesting)
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.granted.accessibility")
        )
    }

    func testRelocatedBundleShowsMoveButtonHidesCopyPathAndExecutesSharedRelocator() throws {
        LocalizationManager.shared.language = .en
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-companion-reloc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let fakeHome = tempRoot.appendingPathComponent("Home", isDirectory: true)
        let systemApps = tempRoot.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: systemApps, withIntermediateDirectories: true)

        func makeFakeBundle(at url: URL) throws -> URL {
            let contents = url.appendingPathComponent("Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try "<plist/>".write(
                to: contents.appendingPathComponent("Info.plist"),
                atomically: true,
                encoding: .utf8
            )
            return url
        }

        let source = try makeFakeBundle(at: fakeHome.appendingPathComponent("Downloads/DevType.app", isDirectory: true))
        let existing = try makeFakeBundle(at: systemApps.appendingPathComponent("DevType.app", isDirectory: true))

        let relocator = AppBundleRelocator(
            homeDirectory: fakeHome.path,
            systemApplicationsDirectory: systemApps,
            runningBundlePathsProvider: { [] },
            isVolumeReadOnlyProvider: { _ in false },
            volumeIdentifierProvider: { _ in "VOL-MAIN" },
            trashItemProvider: { url in
                let trashed = tempRoot.appendingPathComponent("Trash-\(UUID().uuidString).app", isDirectory: true)
                try FileManager.default.moveItem(at: url, to: trashed)
                return trashed
            }
        )

        var promptCount = 0
        var confirmResponse: NSApplication.ModalResponse = .alertSecondButtonReturn
        var relaunchedURLs: [URL] = []
        var announced: [String] = []

        let relocationCoordinator = AppBundleRelocationCoordinator(
            bundleRelocator: relocator,
            relocateExecutor: { plan, replaceExisting, completion in
                completion(relocator.relocate(plan: plan, replaceExisting: replaceExisting))
            },
            relaunchURLHandler: { url in
                relaunchedURLs.append(url)
                return true
            },
            replaceConfirmationPresenter: { _, _, respond in
                promptCount += 1
                respond(confirmResponse)
            }
        )

        let controller = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { true },
            bundleURLProvider: { source },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 10,
            announcementCoordinator: VoiceOverAnnouncementCoordinator(
                coalesceInterval: 0,
                post: { message, _, _ in announced.append(message) }
            ),
            relocationCoordinator: relocationCoordinator
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        let moveButton = try XCTUnwrap(controller.moveToApplicationsButtonForTesting)
        let revealButton = try XCTUnwrap(controller.revealButtonForTesting)
        let copyButton = try XCTUnwrap(controller.copyPathButtonForTesting)
        let closeButton = try XCTUnwrap(controller.closeButtonForTesting)

        XCTAssertFalse(moveButton.isHidden)
        XCTAssertTrue(moveButton.isEnabled)
        XCTAssertEqual(moveButton.title, LocalizationManager.shared.s("permission.dragCompanion.moveToApplications"))
        XCTAssertTrue(copyButton.isHidden)
        XCTAssertFalse(revealButton.isHidden)

        // Key-view loop includes Move, Reveal, Close (excluding hidden Copy and disabled drag tile).
        XCTAssertEqual(controller.keyViewLoopForTesting.count, 3)
        XCTAssertTrue(controller.keyViewLoopForTesting[0] === moveButton)
        XCTAssertTrue(controller.keyViewLoopForTesting[1] === revealButton)
        XCTAssertTrue(controller.keyViewLoopForTesting[2] === closeButton)

        // Cancelling the replace confirmation keeps the existing copy and reports cancelled state.
        moveButton.performClick(nil)
        XCTAssertEqual(promptCount, 1)
        XCTAssertTrue(relaunchedURLs.isEmpty)
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.relocateCancelled")
        )
        XCTAssertTrue(announced.contains(LocalizationManager.shared.s("onboarding.welcome.relocateCancelled")))

        // Confirming replacement moves the bundle and relaunches from the installed destination.
        confirmResponse = .alertFirstButtonReturn
        moveButton.performClick(nil)
        XCTAssertEqual(promptCount, 2)
        XCTAssertEqual(relaunchedURLs, [existing])
    }

    func testDevelopmentAndUnpackagedBuildsOmitMoveButtonAndKeepRevealInFinder() {
        LocalizationManager.shared.language = .en
        let devBundleURL = URL(fileURLWithPath: "/Users/tester/DevType/.build/DevType.app")
        let devController = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { true },
            bundleURLProvider: { devBundleURL },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 10
        )
        defer { devController.dismiss() }

        devController.show(for: .accessibility)
        XCTAssertEqual(devController.bundleStateForTesting, .relocatedAppBundle)
        XCTAssertEqual(devController.moveToApplicationsButtonForTesting?.isHidden, true)
        XCTAssertEqual(devController.revealButtonForTesting?.isHidden, false)

        let unpackagedController = PermissionDragCompanionController(
            probe: { PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false) },
            isPackagedProvider: { false },
            bundleURLProvider: { URL(fileURLWithPath: "/tmp/build/DevType") },
            revealInFinder: { _ in },
            pollInterval: 0,
            autoDismissDelay: 10
        )
        defer { unpackagedController.dismiss() }

        unpackagedController.show(for: .accessibility)
        XCTAssertEqual(unpackagedController.bundleStateForTesting, .unpackaged)
        XCTAssertEqual(unpackagedController.moveToApplicationsButtonForTesting?.isHidden, true)
        XCTAssertEqual(unpackagedController.revealButtonForTesting?.isHidden, false)
    }
}
