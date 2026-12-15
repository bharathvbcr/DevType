import AppKit
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class StatusItemPresentationTests: XCTestCase {
    private let snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)

    private func presentation(
        display: EngineDisplayStatus = .secure,
        secure: Bool = true,
        speaking: Bool = false,
        highlighted: Bool = false
    ) -> StatusItemPresentation {
        StatusItemPresentation(
            display: display, snapshot: snapshot, isSecureInputActive: secure,
            isSpeaking: speaking,
            urgentInject: false, libraryUnhealthy: false,
            differentiateWithoutColor: false, highlighted: highlighted
        )
    }

    func testAll1024CombinationsKeepCopyAvailableWithoutChangingEngineDiagnosis() {
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        let copy = LocalizationManager.shared.s("menu.copySecret")
        var checked = 0
        for input in 0..<64 {
            let snapshot = PermissionSnapshot(
                canListenTap: input & 1 != 0, canUseAX: input & 2 != 0,
                canPostEvents: input & 4 != 0
            )
            let secure = input & 8 != 0
            let display = EngineDisplayStatus.resolve(
                snapshot: snapshot, isTapRunning: input & 16 != 0,
                isEnabled: input & 32 != 0, isSecureInputActive: secure
            )
            for options in 0..<16 {
                let urgent = options & 1 != 0
                let unhealthy = options & 2 != 0
                let differentiate = options & 4 != 0
                let subject = StatusItemPresentation(
                    display: display, snapshot: snapshot, isSecureInputActive: secure,
                    urgentInject: urgent, libraryUnhealthy: unhealthy,
                    differentiateWithoutColor: differentiate, highlighted: options & 8 != 0
                )
                let enginePresentation = EngineDisplayPresentation(
                    display: display,
                    snapshot: snapshot,
                    urgentInject: urgent
                )
                subject.apply(to: button)
                XCTAssertEqual(subject.offersCopySecret, secure)
                XCTAssertEqual(button.accessibilityRole(), secure ? .button : .menuButton)
                XCTAssertEqual(subject.needsAttention, display.requiresAction || urgent || snapshot.isDegradedInject)
                if secure {
                    XCTAssertEqual(button.title, " \(copy)")
                    XCTAssertEqual(button.imagePosition, .imageLeading)
                    XCTAssertEqual(button.accessibilityValue() as? String, copy)
                    XCTAssertTrue(button.image?.isTemplate == true)
                    XCTAssertTrue(button.toolTip?.contains("⌘V") == true)
                    XCTAssertFalse(button.toolTip?.contains("⌘/") == true)
                    XCTAssertTrue(button.accessibilityHelp()?.contains(copy) == true)
                    if display.requiresAction {
                        XCTAssertTrue(button.accessibilityHelp()?.contains(subject.statusName) == true)
                        XCTAssertTrue(button.toolTip?.contains(enginePresentation.toolTip) == true)
                    }
                } else {
                    XCTAssertNotEqual(button.accessibilityValue() as? String, copy)
                    let textRequired = differentiate || unhealthy || subject.needsAttention
                    XCTAssertEqual(button.title.isEmpty, !textRequired)
                    XCTAssertEqual(button.imagePosition, textRequired ? .imageLeading : .imageOnly)
                    XCTAssertEqual(button.toolTip, enginePresentation.toolTip)
                }
                checked += 1
            }
        }
        XCTAssertEqual(checked, 1024)
    }

    func testReusingButtonClearsSecretTitleAndHelpWhenFocusLeaves() {
        let button = NSButton()
        for _ in 0..<100 {
            presentation().apply(to: button)
            XCTAssertFalse(button.title.isEmpty)
            presentation(display: .active, secure: false).apply(to: button)
            XCTAssertEqual(button.title, "")
            XCTAssertEqual(button.imagePosition, .imageOnly)
            XCTAssertEqual(button.accessibilityValue() as? String, LocalizationManager.shared.s("status.active"))
            XCTAssertFalse(button.accessibilityHelp()?.contains("⌘V") == true)
            presentation(display: .paused, secure: false).apply(to: button)
            XCTAssertEqual(button.accessibilityValue() as? String, LocalizationManager.shared.s("status.paused"))
        }
    }

    func testMenuFocusChangesKeepTheClickedActionUntilClose() {
        var context = StatusItemContext()
        context.refresh(secureInputActive: true)
        context.openMenu(secureInputActive: false)
        for _ in 0..<10_000 {
            context.refresh(secureInputActive: false)
            XCTAssertTrue(context.offersCopySecret)
        }
        context.closeMenu(secureInputActive: false)
        XCTAssertFalse(context.offersCopySecret)
        XCTAssertFalse(context.menuIsOpen)
        context.openMenu(secureInputActive: false)
        XCTAssertFalse(context.offersCopySecret)
        context.refresh(secureInputActive: true)
        context.refresh(secureInputActive: false)
        XCTAssertTrue(context.offersCopySecret)
        context.closeMenu(secureInputActive: true)
        XCTAssertTrue(context.offersCopySecret)
        context.refresh(secureInputActive: false)
        XCTAssertFalse(context.offersCopySecret)
    }

    func testRapidClosedMenuTransitionsNeverKeepAStaleCopyPrompt() {
        var context = StatusItemContext()
        for _ in 0..<10_000 {
            context.refresh(secureInputActive: true)
            XCTAssertTrue(context.offersCopySecret)
            context.refresh(secureInputActive: false)
            XCTAssertFalse(context.offersCopySecret)
        }
    }

    func testIconsRenderInLightDarkAndHighlightedAppearances() throws {
        for appearanceName in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
            let appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
            for highlighted in [false, true] {
                for secure in [false, true] {
                    let subject = presentation(display: secure ? .secure : .paused, secure: secure, highlighted: highlighted)
                    appearance.performAsCurrentDrawingAppearance {
                        XCTAssertNotNil(subject.image.cgImage(forProposedRect: nil, context: nil, hints: nil))
                    }
                }
            }
        }
    }

    func testSpeakingPresentationShowsStopControlAndPreservesSecureInputPrecedence() {
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        let copy = LocalizationManager.shared.s("menu.copySecret")
        let stop = LocalizationManager.shared.s("menu.stopSpeaking")
        let speakingStatus = LocalizationManager.shared.s("status.speaking")

        for secure in [false, true] {
            for speaking in [false, true] {
                for display in [EngineDisplayStatus.active, .paused, .needsPermissions, .tapFailed, .secure] {
                    let subject = StatusItemPresentation(
                        display: display,
                        snapshot: snapshot,
                        isSecureInputActive: secure,
                        isSpeaking: speaking,
                        urgentInject: false,
                        libraryUnhealthy: false,
                        differentiateWithoutColor: false,
                        highlighted: false
                    )
                    let enginePresentation = EngineDisplayPresentation(
                        display: display,
                        snapshot: snapshot,
                        urgentInject: false
                    )
                    subject.apply(to: button)

                    XCTAssertEqual(subject.offersCopySecret, secure)
                    XCTAssertEqual(subject.offersStopSpeaking, !secure && speaking)
                    XCTAssertEqual(
                        button.accessibilityRole(),
                        (secure || speaking) ? .button : .menuButton
                    )
                    XCTAssertEqual(subject.headerStatusName, speaking ? speakingStatus : subject.statusName)
                    XCTAssertEqual(subject.headerStatusColor, speaking ? DevTypeTheme.statusBlue : subject.statusColor)

                    if secure {
                        XCTAssertEqual(button.title, " \(copy)")
                        XCTAssertEqual(button.accessibilityValue() as? String, copy)
                    } else if speaking {
                        XCTAssertEqual(button.title, " \(stop)")
                        XCTAssertEqual(button.imagePosition, .imageLeading)
                        XCTAssertTrue(button.image?.isTemplate == true)
                        XCTAssertEqual(button.accessibilityValue() as? String, stop)
                        XCTAssertTrue(button.toolTip?.contains(stop) == true)
                        XCTAssertTrue(button.accessibilityHelp()?.contains(stop) == true)
                        if display.requiresAction {
                            XCTAssertTrue(button.accessibilityHelp()?.contains(subject.statusName) == true)
                            XCTAssertTrue(button.toolTip?.contains(enginePresentation.toolTip) == true)
                        }
                    } else {
                        XCTAssertNotEqual(button.accessibilityValue() as? String, stop)
                        XCTAssertEqual(button.toolTip, enginePresentation.toolTip)
                    }
                }
            }
        }
    }

    func testRapidSpeakingStartStopCyclesRestorePriorEnginePresentation() {
        let button = NSButton()
        let stop = LocalizationManager.shared.s("menu.stopSpeaking")
        let active = LocalizationManager.shared.s("status.active")
        let paused = LocalizationManager.shared.s("status.paused")
        for _ in 0..<100 {
            let speaking = presentation(display: .active, secure: false, speaking: true)
            speaking.apply(to: button)
            XCTAssertTrue(speaking.offersStopSpeaking)
            XCTAssertEqual(button.title, " \(stop)")
            XCTAssertEqual(button.imagePosition, .imageLeading)
            XCTAssertEqual(button.accessibilityRole(), .button)
            XCTAssertEqual(button.accessibilityValue() as? String, stop)

            let restoredActive = presentation(display: .active, secure: false, speaking: false)
            restoredActive.apply(to: button)
            XCTAssertFalse(restoredActive.offersStopSpeaking)
            XCTAssertEqual(button.title, "")
            XCTAssertEqual(button.imagePosition, .imageOnly)
            XCTAssertEqual(button.accessibilityRole(), .menuButton)
            XCTAssertEqual(button.accessibilityValue() as? String, active)
            XCTAssertEqual(button.toolTip, LocalizationManager.shared.s("status.tooltip.active"))

            let restoredPaused = presentation(display: .paused, secure: false, speaking: false)
            restoredPaused.apply(to: button)
            XCTAssertEqual(button.accessibilityRole(), .menuButton)
            XCTAssertEqual(button.accessibilityValue() as? String, paused)
        }
    }

    func testStatusItemContextSpeakingTransitionsAndSecureInputPrecedence() {
        var context = StatusItemContext()
        for _ in 0..<1_000 {
            context.refresh(secureInputActive: false, isSpeaking: true)
            XCTAssertTrue(context.isSpeaking)
            XCTAssertTrue(context.offersStopSpeaking)
            XCTAssertFalse(context.offersCopySecret)

            context.refresh(secureInputActive: true, isSpeaking: true)
            XCTAssertTrue(context.isSpeaking)
            XCTAssertTrue(context.offersCopySecret)
            XCTAssertFalse(context.offersStopSpeaking)

            context.refresh(secureInputActive: false, isSpeaking: true)
            XCTAssertTrue(context.isSpeaking)
            XCTAssertTrue(context.offersStopSpeaking)
            XCTAssertFalse(context.offersCopySecret)

            context.refresh(secureInputActive: false, isSpeaking: false)
            XCTAssertFalse(context.isSpeaking)
            XCTAssertFalse(context.offersStopSpeaking)
            XCTAssertFalse(context.offersCopySecret)
        }

        context.refresh(secureInputActive: true, isSpeaking: true)
        context.openMenu(secureInputActive: false, isSpeaking: true)
        XCTAssertTrue(context.offersCopySecret)
        XCTAssertFalse(context.offersStopSpeaking)
        XCTAssertTrue(context.isSpeaking)
        context.refresh(secureInputActive: false, isSpeaking: false)
        XCTAssertTrue(context.offersCopySecret)
        XCTAssertFalse(context.isSpeaking)
        XCTAssertFalse(context.offersStopSpeaking)
        context.closeMenu(secureInputActive: false, isSpeaking: false)
        XCTAssertFalse(context.offersCopySecret)
        XCTAssertFalse(context.isSpeaking)
        XCTAssertFalse(context.offersStopSpeaking)
    }

    func testSecureAndSpeakingHelpMentionVoiceOverOpenMenuAction() {
        let button = NSButton()
        let openMenuTitle = LocalizationManager.shared.s("ax.status.item.openMenu")

        presentation(display: .secure, secure: true, speaking: false).apply(to: button)
        XCTAssertTrue(button.accessibilityHelp()?.contains(openMenuTitle) == true)

        presentation(display: .active, secure: false, speaking: true).apply(to: button)
        XCTAssertTrue(button.accessibilityHelp()?.contains(openMenuTitle) == true)
    }

    @MainActor
    func testMenuBarOperationRowViewExposesAccessibilityMetadataAndClearsStaleState() throws {
        _ = NSApplication.shared
        let center = AsyncOperationCenter()
        var cancelled = false
        _ = try XCTUnwrap(
            center.begin(
                kind: .whisperModelDownload,
                title: "Local Whisper model",
                detail: "Downloading… 42%",
                progress: .determinate(0.42),
                onCancel: { cancelled = true }
            )
        )
        let operation = try XCTUnwrap(center.operation(ofKind: .whisperModelDownload))
        let row = MenuBarOperationRowView(operation: operation, loc: .shared, operationCenter: center)

        let expectedCancelLabel = LocalizationManager.shared.s("ax.activity.cancel", "Local Whisper model")
        XCTAssertTrue(row.isAccessibilityElement())
        XCTAssertEqual(row.accessibilityRole(), .group)
        XCTAssertEqual(row.accessibilityLabel(), "Local Whisper model, Downloading… 42%")
        XCTAssertEqual(row.accessibilityValue() as? String, "42%")
        XCTAssertEqual(row.accessibilityChildren() as? [NSView], [row.cancelButtonForTesting])
        XCTAssertTrue(row.cancelButtonForTesting.isAccessibilityElement())
        XCTAssertEqual(row.cancelButtonForTesting.accessibilityLabel(), expectedCancelLabel)

        let actions = try XCTUnwrap(row.accessibilityCustomActions())
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions[0].name, expectedCancelLabel)
        XCTAssertEqual(actions[0].handler?(), true)
        XCTAssertTrue(cancelled)
        XCTAssertFalse(center.isRunning(.whisperModelDownload))

        // Updating with an indeterminate, non-cancellable operation clears stale progress and cancel metadata.
        let nonCancellable = AsyncOperation(
            id: operation.id,
            kind: .updateCheck,
            title: "Checking for Updates…",
            detail: nil,
            progress: .indeterminate,
            showsInFloatingHUD: false,
            isCancellable: false,
            blocksPreferencesLocalization: false
        )
        row.update(with: nonCancellable)

        XCTAssertEqual(row.accessibilityRole(), .group)
        XCTAssertEqual(row.accessibilityLabel(), "Checking for Updates…")
        XCTAssertNil(row.accessibilityValue())
        XCTAssertNil(row.accessibilityChildren())
        XCTAssertFalse(row.cancelButtonForTesting.isAccessibilityElement())
        XCTAssertNil(row.accessibilityCustomActions())
    }
}
