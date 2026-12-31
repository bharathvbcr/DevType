import AppKit
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

final class StatusItemPresentationTests: XCTestCase {
    private let snapshot = PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: true)

    private func presentation(
        display: EngineDisplayStatus = .secure,
        secure: Bool = true,
        speechState: SpeechPlaybackState = .idle,
        highlighted: Bool = false
    ) -> StatusItemPresentation {
        StatusItemPresentation(
            display: display, snapshot: snapshot, isSecureInputActive: secure,
            speechState: speechState,
            urgentInject: false,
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
                    urgentInject: urgent,
                    libraryCondition: unhealthy ? .emptyFile(path: "library") : nil,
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
                    if unhealthy {
                        XCTAssertTrue(button.toolTip?.hasPrefix(enginePresentation.toolTip) == true)
                        XCTAssertTrue(button.toolTip?.contains(LocalizationManager.shared.s("library.empty.title")) == true)
                    } else {
                        XCTAssertEqual(button.toolTip, enginePresentation.toolTip)
                    }
                }
                checked += 1
            }
        }
        XCTAssertEqual(checked, 1024)
    }

    func testReusingButtonClearsSecretTitleAndHelpWhenFocusLeaves() {
        let button = NSButton()
        let pausedHelp = LocalizationManager.shared.s(
            "status.speaking.pausedStopHelp",
            LocalizationManager.shared.s("menu.stopSpeaking")
        )
        for _ in 0..<100 {
            presentation().apply(to: button)
            XCTAssertFalse(button.title.isEmpty)
            presentation(display: .active, secure: false, speechState: .paused).apply(to: button)
            XCTAssertEqual(button.toolTip, pausedHelp)
            presentation(display: .active, secure: false, speechState: .idle).apply(to: button)
            XCTAssertEqual(button.title, "")
            XCTAssertEqual(button.imagePosition, .imageOnly)
            XCTAssertEqual(button.accessibilityRole(), .menuButton)
            XCTAssertEqual(button.accessibilityValue() as? String, LocalizationManager.shared.s("status.active"))
            XCTAssertFalse(button.accessibilityHelp()?.contains("⌘V") == true)
            XCTAssertNotEqual(button.toolTip, pausedHelp)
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
        let pausedStatus = LocalizationManager.shared.s("status.paused")
        let speakingHelp = LocalizationManager.shared.s("status.speaking.stopHelp", stop)
        let pausedHelp = LocalizationManager.shared.s("status.speaking.pausedStopHelp", stop)

        let speakingPresentation = presentation(display: .active, secure: false, speechState: .speaking)
        let pausedPresentation = presentation(display: .active, secure: false, speechState: .paused)
        XCTAssertNotEqual(
            speakingPresentation.image.tiffRepresentation,
            pausedPresentation.image.tiffRepresentation,
            "Paused playback must render a distinct pause.circle symbol instead of speaker.wave.2.fill"
        )

        for secure in [false, true] {
            for speechState in [SpeechPlaybackState.idle, .speaking, .paused] {
                for display in [EngineDisplayStatus.active, .paused, .needsPermissions, .tapFailed, .secure] {
                    let subject = StatusItemPresentation(
                        display: display,
                        snapshot: snapshot,
                        isSecureInputActive: secure,
                        speechState: speechState,
                        urgentInject: false,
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
                    XCTAssertEqual(subject.offersStopSpeaking, !secure && speechState.isActive)
                    XCTAssertEqual(
                        button.accessibilityRole(),
                        (secure || speechState.isActive) ? .button : .menuButton
                    )

                    switch speechState {
                    case .idle:
                        XCTAssertEqual(subject.headerStatusName, subject.statusName)
                        XCTAssertEqual(subject.headerStatusColor, subject.statusColor)
                    case .speaking:
                        XCTAssertEqual(subject.headerStatusName, speakingStatus)
                        XCTAssertEqual(subject.headerStatusColor, DevTypeTheme.statusBlue)
                    case .paused:
                        XCTAssertEqual(subject.headerStatusName, pausedStatus)
                        XCTAssertEqual(subject.headerStatusColor, DevTypeTheme.statusGray)
                    }

                    if secure {
                        XCTAssertEqual(button.title, " \(copy)")
                        XCTAssertEqual(button.accessibilityValue() as? String, copy)
                    } else if speechState.isActive {
                        let expectedHelp = speechState == .paused ? pausedHelp : speakingHelp
                        XCTAssertEqual(button.title, " \(stop)")
                        XCTAssertEqual(button.imagePosition, .imageLeading)
                        XCTAssertTrue(button.image?.isTemplate == true)
                        XCTAssertEqual(button.accessibilityValue() as? String, stop)
                        XCTAssertTrue(button.toolTip?.contains(expectedHelp) == true)
                        XCTAssertTrue(button.accessibilityHelp()?.contains(expectedHelp) == true)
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
            let speaking = presentation(display: .active, secure: false, speechState: .speaking)
            speaking.apply(to: button)
            XCTAssertTrue(speaking.offersStopSpeaking)
            XCTAssertEqual(button.title, " \(stop)")
            XCTAssertEqual(button.imagePosition, .imageLeading)
            XCTAssertEqual(button.accessibilityRole(), .button)
            XCTAssertEqual(button.accessibilityValue() as? String, stop)

            let speechPaused = presentation(display: .active, secure: false, speechState: .paused)
            speechPaused.apply(to: button)
            XCTAssertTrue(speechPaused.offersStopSpeaking)
            XCTAssertEqual(speechPaused.headerStatusName, paused)
            XCTAssertEqual(speechPaused.headerStatusColor, DevTypeTheme.statusGray)
            XCTAssertEqual(button.title, " \(stop)")
            XCTAssertEqual(button.accessibilityRole(), .button)
            XCTAssertEqual(button.toolTip, LocalizationManager.shared.s("status.speaking.pausedStopHelp", stop))

            let restoredActive = presentation(display: .active, secure: false, speechState: .idle)
            restoredActive.apply(to: button)
            XCTAssertFalse(restoredActive.offersStopSpeaking)
            XCTAssertEqual(button.title, "")
            XCTAssertEqual(button.imagePosition, .imageOnly)
            XCTAssertEqual(button.accessibilityRole(), .menuButton)
            XCTAssertEqual(button.accessibilityValue() as? String, active)
            XCTAssertEqual(button.toolTip, LocalizationManager.shared.s("status.tooltip.active"))

            let restoredPaused = presentation(display: .paused, secure: false, speechState: .idle)
            restoredPaused.apply(to: button)
            XCTAssertEqual(button.accessibilityRole(), .menuButton)
            XCTAssertEqual(button.accessibilityValue() as? String, paused)
        }
    }

    func testStatusItemContextSpeakingTransitionsAndSecureInputPrecedence() {
        var context = StatusItemContext()
        for _ in 0..<1_000 {
            context.refresh(secureInputActive: false, speechState: .speaking)
            XCTAssertEqual(context.speechState, .speaking)
            XCTAssertTrue(context.offersStopSpeaking)
            XCTAssertFalse(context.offersCopySecret)

            context.refresh(secureInputActive: false, speechState: .paused)
            XCTAssertEqual(context.speechState, .paused)
            XCTAssertTrue(context.offersStopSpeaking)
            XCTAssertFalse(context.offersCopySecret)

            context.refresh(secureInputActive: true, speechState: .paused)
            XCTAssertEqual(context.speechState, .paused)
            XCTAssertTrue(context.offersCopySecret)
            XCTAssertFalse(context.offersStopSpeaking)

            context.refresh(secureInputActive: true, speechState: .speaking)
            XCTAssertEqual(context.speechState, .speaking)
            XCTAssertTrue(context.offersCopySecret)
            XCTAssertFalse(context.offersStopSpeaking)

            context.refresh(secureInputActive: false, speechState: .speaking)
            XCTAssertEqual(context.speechState, .speaking)
            XCTAssertTrue(context.offersStopSpeaking)
            XCTAssertFalse(context.offersCopySecret)

            context.refresh(secureInputActive: false, speechState: .idle)
            XCTAssertEqual(context.speechState, .idle)
            XCTAssertFalse(context.offersStopSpeaking)
            XCTAssertFalse(context.offersCopySecret)
        }

        context.refresh(secureInputActive: true, speechState: .speaking)
        context.openMenu(secureInputActive: false, speechState: .paused)
        XCTAssertTrue(context.offersCopySecret)
        XCTAssertFalse(context.offersStopSpeaking)
        XCTAssertEqual(context.speechState, .paused)
        context.refresh(secureInputActive: false, speechState: .idle)
        XCTAssertTrue(context.offersCopySecret)
        XCTAssertEqual(context.speechState, .idle)
        XCTAssertFalse(context.offersStopSpeaking)
        context.closeMenu(secureInputActive: false, speechState: .idle)
        XCTAssertFalse(context.offersCopySecret)
        XCTAssertEqual(context.speechState, .idle)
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

    func testSnippetCaptureAndEditLastHotkeysAreUnboundByDefaultPersistClearAndAppearInReference() {
        let keys = [
            HotkeyPreferences.newSnippetFromSelectionKey,
            HotkeyPreferences.newSnippetFromClipboardKey,
            HotkeyPreferences.editLastExpandedSnippetKey
        ]
        let saved = Dictionary(uniqueKeysWithValues: keys.map { ($0, UserDefaults.standard.object(forKey: $0)) })
        defer {
            for (key, value) in saved {
                if let value {
                    UserDefaults.standard.set(value, forKey: key)
                } else {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
        }

        HotkeyPreferences.resetNewSnippetFromSelectionShortcut()
        HotkeyPreferences.resetNewSnippetFromClipboardShortcut()
        HotkeyPreferences.resetEditLastExpandedSnippetShortcut()

        XCTAssertNil(BuiltInHotkey.newSnippetFromSelection.fallback)
        XCTAssertNil(BuiltInHotkey.newSnippetFromClipboard.fallback)
        XCTAssertNil(BuiltInHotkey.editLastExpandedSnippet.fallback)
        XCTAssertNil(HotkeyPreferences.newSnippetFromSelectionShortcut)
        XCTAssertNil(HotkeyPreferences.newSnippetFromClipboardShortcut)
        XCTAssertNil(HotkeyPreferences.editLastExpandedSnippetShortcut)

        let manager = HotkeyManager()
        XCTAssertNil(manager.newSnippetFromSelectionShortcut)
        XCTAssertNil(manager.newSnippetFromClipboardShortcut)
        XCTAssertNil(manager.editLastExpandedSnippetShortcut)
        XCTAssertFalse(manager.isBuiltInRegistered(.newSnippetFromSelection))
        XCTAssertFalse(manager.isBuiltInRegistered(.newSnippetFromClipboard))
        XCTAssertFalse(manager.isBuiltInRegistered(.editLastExpandedSnippet))

        let selectionChord = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_N),
            carbonModifiers: UInt32(cmdKey | optionKey | shiftKey)
        )
        let clipboardChord = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_C),
            carbonModifiers: UInt32(cmdKey | optionKey | shiftKey)
        )
        let editLastChord = DevTypeShortcut(
            keyCode: UInt32(kVK_ANSI_L),
            carbonModifiers: UInt32(cmdKey | optionKey | shiftKey)
        )
        _ = manager.apply(selectionChord, to: .newSnippetFromSelection)
        _ = manager.apply(clipboardChord, to: .newSnippetFromClipboard)
        _ = manager.apply(editLastChord, to: .editLastExpandedSnippet)
        XCTAssertEqual(HotkeyPreferences.newSnippetFromSelectionShortcut, selectionChord)
        XCTAssertEqual(HotkeyPreferences.newSnippetFromClipboardShortcut, clipboardChord)
        XCTAssertEqual(HotkeyPreferences.editLastExpandedSnippetShortcut, editLastChord)
        XCTAssertEqual(manager.newSnippetFromSelectionShortcut, selectionChord)
        XCTAssertEqual(manager.newSnippetFromClipboardShortcut, clipboardChord)
        XCTAssertEqual(manager.editLastExpandedSnippetShortcut, editLastChord)

        let loc = LocalizationManager.shared
        let boundCatalog = ShortcutReferenceCatalog.make(
            loc: loc,
            inlineSearch: nil,
            aiPalette: nil,
            voice: nil,
            speakSelection: nil,
            pauseResumeSpeech: nil,
            toggleExpansion: nil,
            toggleMuteFrontmostApp: nil,
            newSnippetFromSelection: selectionChord,
            newSnippetFromClipboard: clipboardChord,
            editLastExpandedSnippet: editLastChord
        )
        XCTAssertEqual(
            boundCatalog.first(where: { $0.title == loc.s("home.hotkeys.newSnippetFromSelection") })?.keyCaps,
            selectionChord.keyCaps
        )
        XCTAssertEqual(
            boundCatalog.first(where: { $0.title == loc.s("home.hotkeys.newSnippetFromClipboard") })?.keyCaps,
            clipboardChord.keyCaps
        )
        XCTAssertEqual(
            boundCatalog.first(where: { $0.title == loc.s("home.hotkeys.editLastExpandedSnippet") })?.keyCaps,
            editLastChord.keyCaps
        )

        manager.clear(.newSnippetFromSelection)
        manager.clear(.newSnippetFromClipboard)
        manager.clear(.editLastExpandedSnippet)
        XCTAssertNil(HotkeyPreferences.newSnippetFromSelectionShortcut)
        XCTAssertNil(HotkeyPreferences.newSnippetFromClipboardShortcut)
        XCTAssertNil(HotkeyPreferences.editLastExpandedSnippetShortcut)
        XCTAssertNil(manager.newSnippetFromSelectionShortcut)
        XCTAssertNil(manager.newSnippetFromClipboardShortcut)
        XCTAssertNil(manager.editLastExpandedSnippetShortcut)

        let unboundCatalog = ShortcutReferenceCatalog.make(
            loc: loc,
            inlineSearch: nil,
            aiPalette: nil,
            voice: nil,
            speakSelection: nil,
            pauseResumeSpeech: nil,
            toggleExpansion: nil,
            toggleMuteFrontmostApp: nil,
            newSnippetFromSelection: nil,
            newSnippetFromClipboard: nil,
            editLastExpandedSnippet: nil
        )
        let noneCap = [loc.s("shortcut.none")]
        XCTAssertEqual(
            unboundCatalog.first(where: { $0.title == loc.s("home.hotkeys.newSnippetFromSelection") })?.keyCaps,
            noneCap
        )
        XCTAssertEqual(
            unboundCatalog.first(where: { $0.title == loc.s("home.hotkeys.newSnippetFromClipboard") })?.keyCaps,
            noneCap
        )
        XCTAssertEqual(
            unboundCatalog.first(where: { $0.title == loc.s("home.hotkeys.editLastExpandedSnippet") })?.keyCaps,
            noneCap
        )
    }

    /// A password manager's copy (ConcealedType) or a transient payload must never become a
    /// durable snippet: both clipboard entry points go through `readClipboardForSnippetDraft`,
    /// which refuses before the text is even read.
    @MainActor
    func testSnippetFromClipboardRefusesConcealedAndTransientPayloads() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let delegate = AppDelegate()
        var toasts: [String] = []
        var drafts: [SnippetModel] = []
        var textReads = 0
        delegate.snippetCaptureToastPresenter = { message, _ in toasts.append(message) }
        delegate.snippetCaptureDraftPresenter = { drafts.append($0) }
        delegate.snippetCaptureClipboardProvider = {
            textReads += 1
            return "hunter2"
        }

        for markers: ClipboardPrivacyMarkers in [[.concealed], [.transient], [.concealed, .autoGenerated]] {
            delegate.snippetCaptureClipboardMarkersProvider = { markers }
            XCTAssertEqual(delegate.readClipboardForSnippetDraft(), .refusedPrivate)
            delegate.captureSnippetFromClipboard(nil)
            XCTAssertTrue(drafts.isEmpty, "\(markers.diagnosticLabel) clipboard became a snippet draft")
            XCTAssertEqual(toasts.last, loc.s("toast.clipboard.private"))
        }
        XCTAssertEqual(textReads, 0, "a marked payload's text must not be read")

        // An auto-generated marker alone is not private; the draft opens.
        delegate.snippetCaptureClipboardMarkersProvider = { [.autoGenerated] }
        delegate.captureSnippetFromClipboard(nil)
        XCTAssertEqual(drafts.last?.replacementText, "hunter2")
    }

    @MainActor
    func testSnippetFromClipboardReadsRestoredNormalClipboardAndRejectsExternalTransient() throws {
        struct NoLayout: KeyboardLayoutProviding {
            func currentSourceID() -> String? { nil }
            func keyCode(for character: Character) -> CGKeyCode? { nil }
        }

        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let hid = HIDKeyPoster(
            commandEventIO: .init(canPost: { true }, post: { _ in }, pause: {}),
            layout: KeyboardLayoutState(provider: NoLayout())
        )
        var environment = PasteboardBroker.Environment()
        environment.pasteboard = { board }
        environment.canPostEvents = { true }
        environment.secureInputActive = { false }
        environment.targetCurrent = { _, _, _ in true }
        let broker = PasteboardBroker(
            hid: hid,
            verifier: DeliveryVerifier.shared,
            timing: InjectTimingStore(),
            environment: environment
        )

        let delegate = AppDelegate()
        var drafts: [SnippetModel] = []
        var toasts: [String] = []
        delegate.snippetCaptureDraftPresenter = { drafts.append($0) }
        delegate.snippetCaptureToastPresenter = { message, _ in toasts.append(message) }
        delegate.snippetCaptureClipboardMarkersProvider = { broker.userClipboardPrivacyMarkers() }
        delegate.snippetCaptureClipboardProvider = {
            broker.readUserClipboardString(rejectTransient: true)
        }

        // 1. Normal user clipboard restored after an expansion must open a snippet draft.
        board.clearContents()
        board.setString("restored-snippet-body", forType: .string)
        let normalTicket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("EXPANDED-TEXT".utf8))]
        ))
        broker.registerPendingTicket(normalTicket)
        broker.restore(normalTicket)

        XCTAssertEqual(delegate.readClipboardForSnippetDraft(), .text("restored-snippet-body"))
        delegate.captureSnippetFromClipboard(nil)
        XCTAssertEqual(drafts.last?.replacementText, "restored-snippet-body")

        // 2. Externally transient clipboard before expansion must stay refused after restore.
        board.clearContents()
        let transientItem = NSPasteboardItem()
        transientItem.setData(Data(), forType: PasteboardBroker.transientType)
        transientItem.setData(Data("temp-secret".utf8), forType: .string)
        board.writeObjects([transientItem])

        let transientTicket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("EXPANDED-TEXT".utf8))]
        ))
        broker.registerPendingTicket(transientTicket)
        broker.restore(transientTicket)

        XCTAssertEqual(delegate.readClipboardForSnippetDraft(), .refusedPrivate)
        delegate.captureSnippetFromClipboard(nil)
        XCTAssertEqual(toasts.last, LocalizationManager.shared.s("toast.clipboard.private"))
        XCTAssertEqual(drafts.count, 1)

        // 3. External concealed copy after restore must be refused immediately.
        board.clearContents()
        let concealedItem = NSPasteboardItem()
        concealedItem.setData(Data(), forType: PasteboardBroker.concealedType)
        concealedItem.setData(Data("password123".utf8), forType: .string)
        board.writeObjects([concealedItem])

        XCTAssertEqual(delegate.readClipboardForSnippetDraft(), .refusedPrivate)
    }

    /// Inline Search must not substitute a concealed selection into %selection / {{selection}}.
    @MainActor
    func testSearchExpansionRefusesAConcealedSelection() {
        let concealed = SelectionReader.Result(
            text: "s3cr3t", bundleID: "com.apple.Notes", isWeakAX: true,
            clipboardPrivacyMarkers: [.concealed]
        )
        let plain = SelectionReader.Result(text: "hello", bundleID: "com.apple.Notes", isWeakAX: false)

        XCTAssertEqual(
            AppDelegate.searchSelectionRefusal(referencesSelection: true, selection: .selection(concealed)),
            .concealedSelection
        )
        XCTAssertEqual(
            AppDelegate.searchSelectionRefusal(referencesSelection: true, selection: .failure(.concealedSelection)),
            .concealedSelection
        )
        XCTAssertNil(AppDelegate.searchSelectionRefusal(referencesSelection: true, selection: .selection(plain)))
        XCTAssertNil(AppDelegate.searchSelectionRefusal(referencesSelection: true, selection: .failure(.emptySelection)))
        // A snippet that never names the selection is unaffected by what was selected.
        XCTAssertNil(AppDelegate.searchSelectionRefusal(referencesSelection: false, selection: .selection(concealed)))
    }

    @MainActor
    func testSnippetCaptureAndEditLastHandlersHandleEmptyConcealedDeletedAndValidInputs() {
        _ = NSApplication.shared
        let loc = LocalizationManager.shared
        let delegate = AppDelegate()
        var toasts: [(message: String, symbol: String)] = []
        var draftedSnippets: [SnippetModel] = []
        var editedSnippets: [SnippetModel] = []

        delegate.snippetCaptureToastPresenter = { message, symbol in
            toasts.append((message, symbol))
        }
        delegate.snippetCaptureDraftPresenter = { draft in
            draftedSnippets.append(draft)
        }
        delegate.snippetEditPresenter = { snippet in
            editedSnippets.append(snippet)
        }

        // Empty selection failure shows toast and does not open an empty editor.
        delegate.snippetCaptureSelectionReader = { completion in
            completion(.failure(.emptySelection))
        }
        delegate.captureSnippetFromSelection(nil)
        XCTAssertTrue(draftedSnippets.isEmpty)
        XCTAssertEqual(toasts.last?.message, SelectionReader.Failure.emptySelection.message(loc: loc))
        XCTAssertEqual(toasts.last?.symbol, "exclamationmark.triangle.fill")

        // Concealed selection result is refused with concealed failure toast.
        delegate.snippetCaptureSelectionReader = { completion in
            completion(.selection(SelectionReader.Result(
                text: "s3cr3t",
                bundleID: "com.apple.Notes",
                isWeakAX: false,
                clipboardPrivacyMarkers: [.concealed]
            )))
        }
        delegate.captureSnippetFromSelection(nil)
        XCTAssertTrue(draftedSnippets.isEmpty)
        XCTAssertEqual(toasts.last?.message, SelectionReader.Failure.concealedSelection.message(loc: loc))

        // Blank selection text is refused without opening an empty editor.
        delegate.snippetCaptureSelectionReader = { completion in
            completion(.selection(SelectionReader.Result(
                text: "   \n\t ",
                bundleID: "com.apple.Notes",
                isWeakAX: false
            )))
        }
        delegate.captureSnippetFromSelection(nil)
        XCTAssertTrue(draftedSnippets.isEmpty)
        XCTAssertEqual(toasts.last?.message, loc.s("ai.refuse.noSelection"))

        // Valid selection opens a draft with the captured text.
        delegate.snippetCaptureSelectionReader = { completion in
            completion(.selection(SelectionReader.Result(
                text: "Regards,\nTeam",
                bundleID: "com.apple.Notes",
                isWeakAX: false
            )))
        }
        delegate.captureSnippetFromSelection(nil)
        XCTAssertEqual(draftedSnippets.count, 1)
        XCTAssertEqual(draftedSnippets.last?.replacementText, "Regards,\nTeam")

        // Empty or blank clipboard shows palette.tool.clipboard.empty toast.
        delegate.snippetCaptureClipboardMarkersProvider = { [] }
        delegate.snippetCaptureClipboardProvider = { nil }
        delegate.captureSnippetFromClipboard(nil)
        XCTAssertEqual(draftedSnippets.count, 1)
        XCTAssertEqual(toasts.last?.message, loc.s("palette.tool.clipboard.empty"))

        delegate.snippetCaptureClipboardProvider = { "   \n" }
        delegate.captureSnippetFromClipboard(nil)
        XCTAssertEqual(draftedSnippets.count, 1)
        XCTAssertEqual(toasts.last?.message, loc.s("palette.tool.clipboard.empty"))

        // Non-empty clipboard opens a draft with the clipboard text.
        delegate.snippetCaptureClipboardProvider = { "https://example.com/docs" }
        delegate.captureSnippetFromClipboard(nil)
        XCTAssertEqual(draftedSnippets.count, 2)
        XCTAssertEqual(draftedSnippets.last?.replacementText, "https://example.com/docs")

        // Edit last expanded with empty recentSnippetIDs shows informative toast.
        delegate.recentSnippetIDs = []
        delegate.snippetCaptureGroupsProvider = { [] }
        delegate.editLastExpandedSnippet(nil)
        XCTAssertTrue(editedSnippets.isEmpty)
        XCTAssertEqual(toasts.last?.message, loc.s("toast.recentSnippet.none"))

        // Edit last expanded when the snippet was deleted shows unavailable toast and prunes ID.
        let deletedID = UUID()
        delegate.recentSnippetIDs = [deletedID]
        delegate.snippetCaptureGroupsProvider = { [] }
        delegate.editLastExpandedSnippet(nil)
        XCTAssertTrue(editedSnippets.isEmpty)
        XCTAssertTrue(delegate.recentSnippetIDs.isEmpty)
        XCTAssertEqual(toasts.last?.message, loc.s("menu.recent.unavailable"))

        // Edit last expanded when the snippet exists opens it for editing.
        let recent = SnippetModel(title: "Signature", triggerKeyword: ";sig", replacementText: "Best, Alex")
        delegate.recentSnippetIDs = [recent.id]
        delegate.snippetCaptureGroupsProvider = { [SnippetGroup(name: "Work", snippets: [recent])] }
        delegate.editLastExpandedSnippet(nil)
        XCTAssertEqual(editedSnippets.count, 1)
        XCTAssertEqual(editedSnippets.last?.id, recent.id)
    }

    func testSecureAndSpeakingHelpMentionVoiceOverOpenMenuAction() {
        let button = NSButton()
        let openMenuTitle = LocalizationManager.shared.s("ax.status.item.openMenu")

        presentation(display: .secure, secure: true, speechState: .idle).apply(to: button)
        XCTAssertTrue(button.accessibilityHelp()?.contains(openMenuTitle) == true)

        presentation(display: .active, secure: false, speechState: .speaking).apply(to: button)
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

    func testDeferredSetupShowsDistinctSetupIncompleteLabelAndTooltipAcrossLanguages() {
        let saved = LanguageDefaultsFixture.current()
        let savedShared = LocalizationManager.shared.language
        defer {
            LocalizationManager.shared.language = savedShared
            LanguageDefaultsFixture.restore(saved)
        }

        let missingSnapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            let loc = LocalizationManager.shared

            let deferred = StatusItemPresentation(
                display: .needsPermissions,
                snapshot: missingSnapshot,
                isSecureInputActive: false,
                urgentInject: false,
                differentiateWithoutColor: false,
                highlighted: false,
                onboardingPosture: .deferred,
                loc: loc
            )
            XCTAssertEqual(deferred.statusName, loc.s("status.setupIncomplete"))
            XCTAssertEqual(deferred.headerStatusName, loc.s("status.setupIncomplete"))
            XCTAssertEqual(deferred.title, " \(loc.s("status.setupIncomplete"))")
            XCTAssertEqual(deferred.accessibilityValue, loc.s("status.setupIncomplete"))
            XCTAssertTrue(deferred.needsAttention)
            XCTAssertTrue(
                deferred.toolTip.contains(loc.s("menu.completeSetup")),
                "[\(language.rawValue)] deferred tooltip should reference Complete Setup…"
            )

            let completed = StatusItemPresentation(
                display: .needsPermissions,
                snapshot: missingSnapshot,
                isSecureInputActive: false,
                urgentInject: false,
                differentiateWithoutColor: false,
                highlighted: false,
                onboardingPosture: .completedFull,
                loc: loc
            )
            XCTAssertEqual(completed.statusName, loc.s("status.needsPermissions"))
            XCTAssertNotEqual(deferred.statusName, completed.statusName)
            XCTAssertNotEqual(deferred.toolTip, completed.toolTip)
        }
    }

    func testDeferredOnboardingPostureRendersSetupIncompleteState() {
        let loc = LocalizationManager.shared
        let missingSnapshot = PermissionSnapshot(canListenTap: false, canUseAX: false, canPostEvents: false)
        let deferredNeeds = StatusItemPresentation(
            display: .needsPermissions,
            snapshot: missingSnapshot,
            isSecureInputActive: false,
            urgentInject: false,
            differentiateWithoutColor: false,
            highlighted: false,
            onboardingPosture: .deferred,
            loc: loc
        )
        XCTAssertEqual(deferredNeeds.statusName, loc.s("status.setupIncomplete"))
        XCTAssertTrue(deferredNeeds.needsAttention)
        XCTAssertEqual(deferredNeeds.title, " \(loc.s("status.setupIncomplete"))")
        XCTAssertTrue(deferredNeeds.toolTip.contains(loc.s("status.tooltip.setupIncomplete", PermissionCopy.localized(using: loc).missingCapabilitiesSummary(missingSnapshot))))

        // Even after permissions are granted externally, deferred posture still surfaces Setup Incomplete.
        let deferredActive = StatusItemPresentation(
            display: .active,
            snapshot: snapshot,
            isSecureInputActive: false,
            urgentInject: false,
            differentiateWithoutColor: false,
            highlighted: false,
            onboardingPosture: .deferred,
            loc: loc
        )
        XCTAssertEqual(deferredActive.statusName, loc.s("status.setupIncomplete"))
        XCTAssertTrue(deferredActive.needsAttention)
        XCTAssertEqual(deferredActive.title, " \(loc.s("status.setupIncomplete"))")
        XCTAssertEqual(deferredActive.toolTip, loc.s("status.tooltip.setupIncomplete.generic"))

        // Secure Input still prioritizes Copy Secret even when onboarding is deferred.
        let deferredSecure = StatusItemPresentation(
            display: .secure,
            snapshot: missingSnapshot,
            isSecureInputActive: true,
            urgentInject: false,
            differentiateWithoutColor: false,
            highlighted: false,
            onboardingPosture: .deferred,
            loc: loc
        )
        XCTAssertTrue(deferredSecure.offersCopySecret)
        XCTAssertEqual(deferredSecure.title, " \(loc.s("menu.copySecret"))")
    }

    // MARK: - Every warning names itself

    func testLibraryAndVaultProblemsShareTheLabelByUrgency() {
        let loc = LocalizationManager.shared
        let library = loc.s("status.libraryNeedsAttention")
        let locked = VaultCondition.vaultKeyACLMismatch(pendingAuthorizations: 1, quarantinedCount: 0)
        let legacy = VaultCondition.pendingLegacyAccounts(count: 1)
        let blocked = LibraryCondition.emptyFile(path: "library")
        let advisory = LibraryCondition.backupFailed(reason: "disk full")
        let cases: [(LibraryCondition?, VaultCondition?, String)] = [
            (blocked, nil, library),
            (blocked, locked, library),
            (advisory, legacy, library),
            (advisory, locked, loc.s("status.vaultNeedsRepair")),
            (nil, legacy, loc.s("status.vaultNeedsAttention"))
        ]
        for (libraryCondition, vaultCondition, expected) in cases {
            let subject = StatusItemPresentation(
                display: .active, snapshot: snapshot, isSecureInputActive: false,
                urgentInject: false, libraryCondition: libraryCondition, vaultCondition: vaultCondition,
                differentiateWithoutColor: false, highlighted: false
            )
            XCTAssertEqual(subject.title, " \(expected)")
            for detail in [libraryCondition?.bannerText(), vaultCondition?.bannerText()].compactMap({ $0 }) {
                XCTAssertTrue(subject.toolTip.contains(detail), "tooltip must explain: \(detail)")
                XCTAssertTrue(subject.accessibilityHelp.contains(detail), "VoiceOver must explain: \(detail)")
            }
        }
    }

    func testMissingPostPermissionIsNamedInsteadOfActive() {
        let loc = LocalizationManager.shared
        let subject = StatusItemPresentation(
            display: .active,
            snapshot: PermissionSnapshot(canListenTap: true, canUseAX: true, canPostEvents: false),
            isSecureInputActive: false, urgentInject: false,
            differentiateWithoutColor: false, highlighted: false
        )
        XCTAssertEqual(subject.title, " \(loc.s("status.insertionLimited"))")
        XCTAssertEqual(subject.statusName, loc.s("status.insertionLimited"))
        XCTAssertTrue(subject.needsAttention)
    }

    /// Text beside the icon is itself the warning, so it may only say "Active" when the user asked
    /// for text at all times. Vault and library problems stay explained in every state.
    func testNoCombinationShowsAWarningThatSaysActive() {
        let loc = LocalizationManager.shared
        let active = loc.s("status.active")
        let libraries: [LibraryCondition?] = [nil, .emptyFile(path: "library"), .backupFailed(reason: "full")]
        let vaults: [VaultCondition?] = [
            nil,
            .vaultKeyACLMismatch(pendingAuthorizations: 1, quarantinedCount: 0),
            .keyUnusable(.vaultKeyMissing(sealedCount: 1)),
            .pendingLegacyAccounts(count: 1)
        ]
        let displays: [EngineDisplayStatus] = [.active, .paused, .secure, .needsPermissions, .tapFailed]
        let speechStates: [SpeechPlaybackState] = [.idle, .speaking, .paused]
        let postures: [OnboardingPosture] = [.completedFull, .deferred]
        var checked = 0
        for display in displays {
            for library in libraries {
                for vault in vaults {
                    for speech in speechStates {
                        for posture in postures {
                            for flags in 0..<16 {
                                let differentiate = flags & 8 != 0
                                let subject = StatusItemPresentation(
                                    display: display,
                                    snapshot: PermissionSnapshot(
                                        canListenTap: true, canUseAX: true, canPostEvents: flags & 1 == 0
                                    ),
                                    isSecureInputActive: display == .secure,
                                    speechState: speech,
                                    isFrontmostAppMuted: flags & 2 != 0,
                                    urgentInject: flags & 4 != 0,
                                    libraryCondition: library,
                                    vaultCondition: vault,
                                    differentiateWithoutColor: differentiate,
                                    highlighted: false,
                                    onboardingPosture: posture
                                )
                                if !differentiate { XCTAssertNotEqual(subject.title, " \(active)") }
                                if library != nil || vault != nil {
                                    XCTAssertFalse(subject.title.isEmpty)
                                    XCTAssertNotEqual(subject.accessibilityValue, active)
                                }
                                for detail in [library?.bannerText(), vault?.bannerText()].compactMap({ $0 }) {
                                    XCTAssertTrue(subject.toolTip.contains(detail))
                                    XCTAssertTrue(subject.accessibilityHelp.contains(detail))
                                }
                                checked += 1
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(checked, 5 * 3 * 4 * 3 * 2 * 16)
    }
}
