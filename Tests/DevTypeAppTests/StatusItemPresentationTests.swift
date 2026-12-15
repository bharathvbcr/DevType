import AppKit
import Carbon.HIToolbox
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

    func testMutedPresentationShowsGrayBadgeAndPreservesHigherPriorityStates() {
        let loc = LocalizationManager()
        loc.language = .en

        let muted = StatusItemPresentation(
            display: .active,
            snapshot: snapshot,
            isSecureInputActive: false,
            isFrontmostAppMuted: true,
            urgentInject: false,
            libraryUnhealthy: false,
            differentiateWithoutColor: false,
            highlighted: false,
            loc: loc
        )
        XCTAssertEqual(muted.statusName, loc.s("status.muted"))
        XCTAssertEqual(muted.toolTip, loc.s("status.tooltip.muted"))
        XCTAssertEqual(muted.statusColor, DevTypeTheme.statusGray)
        XCTAssertEqual(muted.accessibilityValue, loc.s("status.muted"))
        XCTAssertFalse(muted.needsAttention)
        XCTAssertNotNil(muted.image.cgImage(forProposedRect: nil, context: nil, hints: nil))

        // Higher-priority engine states must not be overwritten by muted status.
        for state in [EngineDisplayStatus.secure, .paused, .needsPermissions, .tapFailed] {
            let presentation = StatusItemPresentation(
                display: state,
                snapshot: snapshot,
                isSecureInputActive: state == .secure,
                isFrontmostAppMuted: true,
                urgentInject: false,
                libraryUnhealthy: false,
                differentiateWithoutColor: false,
                highlighted: false,
                loc: loc
            )
            XCTAssertNotEqual(presentation.statusName, loc.s("status.muted"))
            XCTAssertNotEqual(presentation.toolTip, loc.s("status.tooltip.muted"))
        }

        // Urgent injection issues also take precedence over muted status.
        let urgent = StatusItemPresentation(
            display: .active,
            snapshot: snapshot,
            isSecureInputActive: false,
            isFrontmostAppMuted: true,
            urgentInject: true,
            libraryUnhealthy: false,
            differentiateWithoutColor: false,
            highlighted: false,
            loc: loc
        )
        XCTAssertEqual(urgent.statusName, loc.s("status.injectIssue"))
        XCTAssertEqual(urgent.statusColor, DevTypeTheme.statusOrange)
        XCTAssertTrue(urgent.needsAttention)
    }

    @MainActor
    func testTwoWayMuteToggleUpdatesStoreMenuItemAndShowsNonBlockingToast() throws {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-mute-toggle-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = AppMuteStore(fileURL: tempURL)
        let tracker = LastExternalAppTracker(
            notificationCenter: NotificationCenter(),
            ownProcessIdentifier: { 4_242 },
            ownBundleIdentifier: { "com.devtype.DevType" }
        )

        var toasts: [(message: String, symbol: String)] = []
        let delegate = AppDelegate()
        delegate.appMuteStore = store
        delegate.lastExternalAppTracker = tracker
        delegate.ownBundleIDProvider = { "com.devtype.DevType" }
        delegate.frontmostAppBundleIDProvider = { "com.devtype.DevType" }
        delegate.muteToastPresenter = { message, symbol in
            toasts.append((message, symbol))
        }
        delegate.rebuildMenuForTesting()

        // When DevType is frontmost and no external app was tracked, menu item is disabled.
        let muteItem = try XCTUnwrap(delegate.muteFrontmostMenuItemForTesting)
        XCTAssertFalse(muteItem.isEnabled)
        XCTAssertEqual(muteItem.title, loc.s("menu.mute.front"))

        // Once an external app is tracked, DevType frontmost falls back to it.
        tracker.recordActivation(
            bundleIdentifier: "com.microsoft.VSCode",
            localizedName: "Visual Studio Code",
            processIdentifier: 1_001
        )
        delegate.updateDynamicMenuItemsForTesting()
        XCTAssertTrue(muteItem.isEnabled)
        XCTAssertEqual(muteItem.title, loc.s("menu.mute.front.named", "Visual Studio Code"))

        // First toggle mutes and emits a non-blocking toast.
        delegate.muteFrontmostApp(nil)
        XCTAssertTrue(store.isMuted("com.microsoft.VSCode"))
        XCTAssertTrue(delegate.isFrontmostAppMuted)
        XCTAssertEqual(muteItem.title, loc.s("menu.unmute.front.named", "Visual Studio Code"))
        XCTAssertEqual(toasts.last?.message, loc.s("toast.appMuted", "Visual Studio Code"))
        XCTAssertEqual(toasts.last?.symbol, "speaker.slash.fill")

        // Second toggle unmutes and restores menu title.
        delegate.muteFrontmostApp(nil)
        XCTAssertFalse(store.isMuted("com.microsoft.VSCode"))
        XCTAssertFalse(delegate.isFrontmostAppMuted)
        XCTAssertEqual(muteItem.title, loc.s("menu.mute.front.named", "Visual Studio Code"))
        XCTAssertEqual(toasts.last?.message, loc.s("toast.appUnmuted", "Visual Studio Code"))
        XCTAssertEqual(toasts.last?.symbol, "speaker.wave.2.fill")
    }

    func testToggleExpansionAndMuteHotkeysAreUnboundByDefaultAndPersist() {
        let savedExpansion = UserDefaults.standard.object(forKey: HotkeyPreferences.toggleExpansionKey)
        let savedMute = UserDefaults.standard.object(forKey: HotkeyPreferences.toggleMuteFrontmostAppKey)
        defer {
            if let savedExpansion {
                UserDefaults.standard.set(savedExpansion, forKey: HotkeyPreferences.toggleExpansionKey)
            } else {
                UserDefaults.standard.removeObject(forKey: HotkeyPreferences.toggleExpansionKey)
            }
            if let savedMute {
                UserDefaults.standard.set(savedMute, forKey: HotkeyPreferences.toggleMuteFrontmostAppKey)
            } else {
                UserDefaults.standard.removeObject(forKey: HotkeyPreferences.toggleMuteFrontmostAppKey)
            }
        }

        HotkeyPreferences.resetToggleExpansionShortcut()
        HotkeyPreferences.resetToggleMuteFrontmostAppShortcut()

        XCTAssertNil(BuiltInHotkey.toggleExpansion.fallback)
        XCTAssertNil(BuiltInHotkey.toggleMuteFrontmostApp.fallback)
        XCTAssertNil(HotkeyPreferences.toggleExpansionShortcut)
        XCTAssertNil(HotkeyPreferences.toggleMuteFrontmostAppShortcut)

        let manager = HotkeyManager()
        XCTAssertNil(manager.toggleExpansionShortcut)
        XCTAssertNil(manager.toggleMuteFrontmostAppShortcut)
        XCTAssertFalse(manager.isBuiltInRegistered(.toggleExpansion))
        XCTAssertFalse(manager.isBuiltInRegistered(.toggleMuteFrontmostApp))

        let expansionChord = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_E),
            carbonModifiers: UInt32(cmdKey | optionKey | shiftKey)
        )
        let muteChord = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_M),
            carbonModifiers: UInt32(cmdKey | optionKey | shiftKey)
        )
        _ = manager.apply(expansionChord, to: .toggleExpansion)
        _ = manager.apply(muteChord, to: .toggleMuteFrontmostApp)
        XCTAssertEqual(HotkeyPreferences.toggleExpansionShortcut, expansionChord)
        XCTAssertEqual(HotkeyPreferences.toggleMuteFrontmostAppShortcut, muteChord)
        XCTAssertEqual(manager.toggleExpansionShortcut, expansionChord)
        XCTAssertEqual(manager.toggleMuteFrontmostAppShortcut, muteChord)

        manager.clear(.toggleExpansion)
        manager.clear(.toggleMuteFrontmostApp)
        XCTAssertNil(HotkeyPreferences.toggleExpansionShortcut)
        XCTAssertNil(HotkeyPreferences.toggleMuteFrontmostAppShortcut)
    }
}
