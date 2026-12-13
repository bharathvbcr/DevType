import AppKit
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
        LocalizationManager.shared.language = previousSharedLanguage
        LanguageDefaultsFixture.restore(previousLanguageValue)
        super.tearDown()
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

    func testPanelUsesNonActivatingFloatingFlagsAndNeverTakesFocus() {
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
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)
        XCTAssertFalse(panel.hidesOnDeactivate)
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
        XCTAssertEqual(controller.moveToApplicationsButtonForTesting?.isHidden, true)
        XCTAssertEqual(controller.locationPillForTesting?.isHidden, true)

        controller.revealButtonForTesting?.performClick(nil)
        XCTAssertEqual(revealedURLs, [fakeBinaryURL])
    }

    func testTemporaryPackagedBundleDisablesDraggingAndOffersMoveToApplicationsAndRelaunch() {
        LocalizationManager.shared.language = .en
        let downloadsBundleURL = URL(fileURLWithPath: "/Users/tester/Downloads/DevType.app")
        var installedSources: [URL] = []
        var revealedURLs: [URL] = []

        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            bundleURLProvider: { downloadsBundleURL },
            revealInFinder: { revealedURLs.append($0) },
            installToApplications: { sourceURL in
                installedSources.append(sourceURL)
                return .installedAndRelaunched(destinationURL: URL(fileURLWithPath: "/Applications/DevType.app"))
            },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .accessibility)
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.draggableViewForTesting?.isDraggingEnabled, false)
        XCTAssertEqual(controller.locationPillForTesting?.isHidden, false)
        XCTAssertTrue(controller.locationTextForTesting.contains("Downloads/DevType.app"))
        XCTAssertEqual(
            controller.statusTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.status.moveToApplications")
        )
        XCTAssertEqual(
            controller.instructionTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocate.instruction.accessibility")
        )
        XCTAssertEqual(controller.moveToApplicationsButtonForTesting?.isHidden, false)
        XCTAssertEqual(controller.revealButtonForTesting?.isHidden, false)
        XCTAssertTrue(controller.relocationErrorTextForTesting.isEmpty)

        controller.moveToApplicationsButtonForTesting?.performClick(nil)
        XCTAssertEqual(installedSources, [downloadsBundleURL])
        XCTAssertTrue(revealedURLs.isEmpty)
        XCTAssertFalse(controller.isVisible)
    }

    func testTemporaryPackagedBundleFallbackShowsInlineErrorAndRevealsInFinderWhenBlocked() {
        LocalizationManager.shared.language = .en
        let dmgBundleURL = URL(fileURLWithPath: "/Volumes/DevType/DevType.app")
        var revealedURLs: [URL] = []

        let controller = PermissionDragCompanionController(
            probe: {
                PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
            },
            isPackagedProvider: { true },
            bundleURLProvider: { dmgBundleURL },
            revealInFinder: { revealedURLs.append($0) },
            installToApplications: { _ in
                .destinationNotWritable(destinationDirectory: URL(fileURLWithPath: "/Applications"))
            },
            pollInterval: 0,
            autoDismissDelay: 0
        )
        defer { controller.dismiss() }

        controller.show(for: .inputMonitoring)
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.draggableViewForTesting?.isDraggingEnabled, false)

        controller.moveToApplicationsButtonForTesting?.performClick(nil)
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(revealedURLs, [dmgBundleURL])
        XCTAssertEqual(
            controller.relocationErrorTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocate.error.notWritable")
        )

        LocalizationManager.shared.language = .ja
        controller.refreshLocalization()
        XCTAssertEqual(
            controller.relocationErrorTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.relocate.error.notWritable")
        )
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

    func testFrameOriginClampsSafelyInsideVisibleFrame() {
        let panelSize = NSSize(width: 300, height: 320)

        let standardFrame = NSRect(x: 0, y: 0, width: 1440, height: 900)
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
            "permission.dragCompanion.moveToApplications",
            "permission.dragCompanion.close",
            "permission.dragCompanion.dragHelp",
            "permission.dragCompanion.relocate.dragHelp",
            "permission.dragCompanion.relocate.instruction.accessibility",
            "permission.dragCompanion.relocate.instruction.inputMonitoring",
            "permission.dragCompanion.status.moveToApplications",
            "permission.dragCompanion.relocate.error.alreadyExists",
            "permission.dragCompanion.relocate.error.notWritable",
            "permission.dragCompanion.relocate.error.copyFailed",
            "permission.dragCompanion.relocate.error.relaunchFailed",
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

        LocalizationManager.shared.language = .ja
        controller.refreshLocalization()
        let japaneseTitle = controller.titleTextForTesting
        XCTAssertNotEqual(japaneseTitle, englishTitle)
        XCTAssertEqual(
            japaneseTitle,
            LocalizationManager.shared.s("permission.dragCompanion.title.accessibility")
        )

        LocalizationManager.shared.language = .ko
        controller.refreshLocalization()
        XCTAssertEqual(
            controller.titleTextForTesting,
            LocalizationManager.shared.s("permission.dragCompanion.title.accessibility")
        )
    }

    func testCompanionSourceContractNeverStealsFocusAndIntegratesWithControllers() throws {
        let companion = try SourceTree.text("Sources/DevTypeAppCore/PermissionDragCompanionController.swift")
        XCTAssertTrue(companion.contains("override var canBecomeKey: Bool { false }"))
        XCTAssertTrue(companion.contains("override var canBecomeMain: Bool { false }"))
        XCTAssertTrue(companion.contains("DTOrderFrontRegardlessCatchingException"))
        XCTAssertTrue(companion.contains("WindowOrdering.logCaught"))
        XCTAssertFalse(companion.contains("makeKeyAndOrderFront"))
        XCTAssertFalse(companion.contains("NSApp.activate"))

        let onboarding = try SourceTree.text("Sources/DevTypeAppCore/PermissionOnboardingController.swift")
        XCTAssertTrue(onboarding.contains("dragCompanion.show(for: kind)"))
        XCTAssertTrue(onboarding.contains("if kind == .accessibility || kind == .inputMonitoring {\n            dragCompanion.show(for: kind)"))
        XCTAssertTrue(onboarding.contains("dragCompanion.dismiss()"))
        XCTAssertTrue(onboarding.contains("dragCompanion.refreshLocalization()"))

        let recovery = try SourceTree.text("Sources/DevTypeAppCore/PermissionRecoveryController.swift")
        XCTAssertTrue(recovery.contains("dragCompanion.show(for: kind)"))
        XCTAssertTrue(recovery.contains("if kind == .accessibility || kind == .inputMonitoring {\n            dragCompanion.show(for: kind)"))
        XCTAssertTrue(recovery.contains("dragCompanion.dismiss()"))
        XCTAssertTrue(recovery.contains("dragCompanion.refreshLocalization()"))
    }
}
