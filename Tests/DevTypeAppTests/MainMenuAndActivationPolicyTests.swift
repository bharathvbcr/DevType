import AppKit
import Carbon.HIToolbox
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

@MainActor
final class MainMenuAndActivationPolicyTests: XCTestCase {
    private var previousLanguage: AppLanguage?
    private var previousMainMenu: NSMenu?
    private var previousWindowsMenu: NSMenu?

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        previousMainMenu = NSApp.mainMenu
        previousWindowsMenu = NSApp.windowsMenu
    }

    override func tearDown() {
        NSApp.mainMenu = previousMainMenu
        NSApp.windowsMenu = previousWindowsMenu
        if let previousLanguage {
            LocalizationManager.shared.language = previousLanguage
        }
        super.tearDown()
    }

    private func allMenuItems(in menu: NSMenu) -> [NSMenuItem] {
        var result: [NSMenuItem] = []
        for item in menu.items {
            result.append(item)
            if let submenu = item.submenu {
                result.append(contentsOf: allMenuItems(in: submenu))
            }
        }
        return result
    }

    private func makeTestWindow(title: String = "Test") -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 220),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.isReleasedWhenClosed = false
        return window
    }

    // MARK: - Main menu structure and shared command bindings

    func testMainMenuInstallsAppFileEditAndWindowSubmenusWithSharedBindings() throws {
        LocalizationManager.shared.language = .en
        let delegate = AppDelegate()
        delegate.installMainMenu(force: true)
        delegate.rebuildMenuForTesting()

        let mainMenu = try XCTUnwrap(NSApp.mainMenu)
        XCTAssertEqual(mainMenu.items.count, 4, "Main menu must contain App, File, Edit, and Window submenus")

        let appMenu = try XCTUnwrap(mainMenu.items[0].submenu)
        let fileMenu = try XCTUnwrap(mainMenu.items[1].submenu)
        let editMenu = try XCTUnwrap(mainMenu.items[2].submenu)
        let windowMenu = try XCTUnwrap(mainMenu.items[3].submenu)

        XCTAssertTrue(NSApp.windowsMenu === windowMenu, "NSApp.windowsMenu must be assigned to the Window submenu")

        let statusMenu = try XCTUnwrap(delegate.statusMenuForTesting)
        let statusItems = allMenuItems(in: statusMenu)
        let mainItems = allMenuItems(in: mainMenu)

        // Verify shared commands match across NSApp.mainMenu and statusMenu.
        let sharedCommands: [AppMenuCommand] = [
            .preferences,
            .manageSnippets,
            .permissionRecovery,
            .diagnostics,
            .quit
        ]
        for command in sharedCommands {
            let mainItem = try XCTUnwrap(
                mainItems.first { $0.action == command.action },
                "Main menu missing shared command \(command.titleKey)"
            )
            let statusItem = try XCTUnwrap(
                // "Fix Permissions…" opens the same window, from the top of the menu while access is missing.
                statusItems.first {
                    $0.action == command.action && $0 !== delegate.fixPermissionsMenuItemForTesting
                },
                "Status menu missing shared command \(command.titleKey)"
            )
            XCTAssertTrue(mainItem.target === delegate)
            XCTAssertTrue(statusItem.target === delegate)
            // The status menu marks Diagnostics while the engine needs attention, which it does in
            // any test process without Accessibility access. The main menu never carries the mark.
            let mark = statusItem === delegate.diagnosticsMenuItem && statusItem.title.hasSuffix(" ⚠") ? " ⚠" : ""
            XCTAssertEqual(mainItem.title + mark, statusItem.title)
            XCTAssertEqual(mainItem.keyEquivalent, command.keyEquivalent)
            XCTAssertEqual(mainItem.keyEquivalentModifierMask, command.modifierMask)
            XCTAssertEqual(statusItem.keyEquivalent, command.keyEquivalent)
            XCTAssertEqual(statusItem.keyEquivalentModifierMask, command.modifierMask)
        }

        // Verify standard macOS App, File, Edit, and Window actions.
        let hideItem = try XCTUnwrap(appMenu.items.first { $0.action == #selector(NSApplication.hide(_:)) })
        XCTAssertEqual(hideItem.keyEquivalent, "h")
        XCTAssertEqual(hideItem.keyEquivalentModifierMask, [.command])

        let hideOthersItem = try XCTUnwrap(appMenu.items.first { $0.action == #selector(NSApplication.hideOtherApplications(_:)) })
        XCTAssertEqual(hideOthersItem.keyEquivalent, "h")
        XCTAssertEqual(hideOthersItem.keyEquivalentModifierMask, [.command, .option])

        XCTAssertNotNil(appMenu.items.first { $0.action == #selector(NSApplication.unhideAllApplications(_:)) })

        let closeItem = try XCTUnwrap(fileMenu.items.first { $0.action == #selector(NSWindow.performClose(_:)) })
        XCTAssertEqual(closeItem.keyEquivalent, "w")
        XCTAssertEqual(closeItem.keyEquivalentModifierMask, [.command])

        XCTAssertNotNil(editMenu.items.first { $0.action == Selector(("undo:")) && $0.keyEquivalent == "z" })
        XCTAssertNotNil(editMenu.items.first { $0.action == Selector(("redo:")) && $0.keyEquivalent == "Z" })
        XCTAssertNotNil(editMenu.items.first { $0.action == #selector(NSText.cut(_:)) && $0.keyEquivalent == "x" })
        XCTAssertNotNil(editMenu.items.first { $0.action == #selector(NSText.copy(_:)) && $0.keyEquivalent == "c" })
        XCTAssertNotNil(editMenu.items.first { $0.action == #selector(NSText.paste(_:)) && $0.keyEquivalent == "v" })
        XCTAssertNotNil(editMenu.items.first { $0.action == #selector(NSText.delete(_:)) })
        XCTAssertNotNil(editMenu.items.first { $0.action == #selector(NSText.selectAll(_:)) && $0.keyEquivalent == "a" })

        let minimizeItem = try XCTUnwrap(windowMenu.items.first { $0.action == #selector(NSWindow.performMiniaturize(_:)) })
        XCTAssertEqual(minimizeItem.keyEquivalent, "m")
        XCTAssertEqual(minimizeItem.keyEquivalentModifierMask, [.command])
        XCTAssertNotNil(windowMenu.items.first { $0.action == #selector(NSWindow.performZoom(_:)) })
        XCTAssertNotNil(windowMenu.items.first { $0.action == #selector(NSApplication.arrangeInFront(_:)) })
    }

    // MARK: - Localization across en, ja, ko

    func testMainMenuLocalizesAllTitlesAcrossEnglishJapaneseAndKorean() throws {
        let delegate = AppDelegate()
        var snapshots: [AppLanguage: [String]] = [:]

        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            delegate.installMainMenu(force: true)
            let mainMenu = try XCTUnwrap(NSApp.mainMenu)
            let titles = mainMenu.items.compactMap { $0.submenu?.title }
                + allMenuItems(in: mainMenu)
                .filter { !$0.isSeparatorItem && $0.submenu == nil }
                .map(\.title)
            XCTAssertFalse(titles.isEmpty)
            for title in titles {
                XCTAssertFalse(title.isEmpty, "Empty main-menu title for \(language.rawValue)")
            }
            snapshots[language] = titles
        }

        XCTAssertNotEqual(snapshots[.en], snapshots[.ja])
        XCTAssertNotEqual(snapshots[.en], snapshots[.ko])
        XCTAssertNotEqual(snapshots[.ja], snapshots[.ko])

        let requiredKeys = [
            "mainMenu.file",
            "mainMenu.closeWindow",
            "mainMenu.window",
            "mainMenu.minimize",
            "mainMenu.zoom",
            "mainMenu.bringAllToFront",
            "mainMenu.hideApp",
            "mainMenu.hideOthers",
            "mainMenu.showAll",
            "shortcuts.section.appAndWindow"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in requiredKeys {
                XCTAssertNotNil(table[key], "\(language.rawValue) missing \(key)")
                XCTAssertFalse(table[key]?.isEmpty ?? true, "\(language.rawValue) empty value for \(key)")
            }
        }
    }

    // MARK: - Activation policy coordination across windows and PermissionRequester

    func testActivationPolicyTransitionsAcrossMultipleWindowsAndMinimize() {
        let center = NotificationCenter()
        var currentPolicy: NSApplication.ActivationPolicy = .accessory
        var transitions: [NSApplication.ActivationPolicy] = []

        let coordinator = AppActivationPolicyCoordinator(
            currentPolicy: { currentPolicy },
            applyPolicy: { policy in
                currentPolicy = policy
                transitions.append(policy)
                return true
            },
            notificationCenter: center
        )

        let windowA = makeTestWindow(title: "Preferences")
        let windowB = makeTestWindow(title: "Snippets")

        // Opening first titled window promotes to .regular once.
        coordinator.trackWindow(windowA)
        XCTAssertEqual(currentPolicy, .regular)
        XCTAssertEqual(transitions, [.regular])
        XCTAssertEqual(coordinator.trackedWindowCount, 1)

        // Opening second window or re-tracking first window does not issue duplicate calls.
        coordinator.trackWindow(windowB)
        coordinator.trackWindow(windowA)
        XCTAssertEqual(currentPolicy, .regular)
        XCTAssertEqual(transitions, [.regular])
        XCTAssertEqual(coordinator.trackedWindowCount, 2)

        // Minimizing a titled window keeps .regular active until closed.
        center.post(name: NSWindow.willMiniaturizeNotification, object: windowA)
        center.post(name: NSWindow.didMiniaturizeNotification, object: windowA)
        XCTAssertEqual(currentPolicy, .regular)
        XCTAssertEqual(coordinator.trackedWindowCount, 2)

        // Closing one window while another stays open keeps .regular.
        center.post(name: NSWindow.willCloseNotification, object: windowA)
        XCTAssertEqual(currentPolicy, .regular)
        XCTAssertEqual(transitions, [.regular])
        XCTAssertEqual(coordinator.trackedWindowCount, 1)

        // Closing the final titled window restores .accessory.
        center.post(name: NSWindow.willCloseNotification, object: windowB)
        XCTAssertEqual(currentPolicy, .accessory)
        XCTAssertEqual(transitions, [.regular, .accessory])
        XCTAssertEqual(coordinator.trackedWindowCount, 0)

        // Reopening a previously closed window promotes to .regular again.
        coordinator.trackWindow(windowA)
        XCTAssertEqual(currentPolicy, .regular)
        XCTAssertEqual(transitions, [.regular, .accessory, .regular])
    }

    func testFloatingPanelsKeepAccessoryModeWithoutPromotingCoordinator() {
        let center = NotificationCenter()
        var currentPolicy: NSApplication.ActivationPolicy = .accessory
        var transitions: [NSApplication.ActivationPolicy] = []

        let coordinator = AppActivationPolicyCoordinator(
            currentPolicy: { currentPolicy },
            applyPolicy: { policy in
                currentPolicy = policy
                transitions.append(policy)
                return true
            },
            notificationCenter: center
        )

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 140),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.orderFront(nil)
        panel.close()

        XCTAssertEqual(currentPolicy, .accessory)
        XCTAssertTrue(transitions.isEmpty)
        XCTAssertEqual(coordinator.trackedWindowCount, 0)
    }

    func testPermissionRequesterCoordinatesSetupAndPromptHoldsWithTitledWindows() {
        let center = NotificationCenter()
        var currentPolicy: NSApplication.ActivationPolicy = .accessory
        var transitions: [NSApplication.ActivationPolicy] = []

        let coordinator = AppActivationPolicyCoordinator(
            currentPolicy: { currentPolicy },
            applyPolicy: { policy in
                currentPolicy = policy
                transitions.append(policy)
                return true
            },
            notificationCenter: center
        )
        let requester = PermissionRequester(
            activationCoordinator: coordinator,
            notificationCenter: center,
            promptSettleInterval: 10
        )

        let prefsWindow = makeTestWindow(title: "Preferences")

        // 1. Setup ends while Preferences is open -> stays .regular until Preferences closes.
        requester.beginSetupActivation()
        XCTAssertEqual(currentPolicy, .regular)
        coordinator.trackWindow(prefsWindow)
        XCTAssertEqual(transitions, [.regular], "No duplicate .regular call when both Setup and window are active")

        requester.endSetupActivation()
        XCTAssertEqual(currentPolicy, .regular, "Ending Setup must not drop .regular while another titled window is open")

        center.post(name: NSWindow.willCloseNotification, object: prefsWindow)
        XCTAssertEqual(currentPolicy, .accessory)
        XCTAssertEqual(transitions, [.regular, .accessory])

        // 2. Window closes while a TCC prompt hold is still settling -> stays .regular until prompt settles/resigns.
        coordinator.trackWindow(prefsWindow)
        XCTAssertEqual(currentPolicy, .regular)
        let returned = requester.withPromptActivation { 42 }
        XCTAssertEqual(returned, 42)
        XCTAssertEqual(transitions, [.regular, .accessory, .regular])

        center.post(name: NSWindow.willCloseNotification, object: prefsWindow)
        XCTAssertEqual(currentPolicy, .regular, "Closing the last window must wait for active TCC prompt hold")

        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        XCTAssertEqual(currentPolicy, .accessory, "Releasing the prompt hold after all windows closed restores .accessory")
        XCTAssertEqual(transitions, [.regular, .accessory, .regular, .accessory])

        // 3. Prompt settles while a titled window is still open -> keeps .regular.
        coordinator.trackWindow(prefsWindow)
        _ = requester.withPromptActivation { true }
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        XCTAssertEqual(currentPolicy, .regular, "Prompt release must not drop .regular while a titled window remains open")

        center.post(name: NSWindow.willCloseNotification, object: prefsWindow)
        XCTAssertEqual(currentPolicy, .accessory)
    }

    // MARK: - Key-equivalent priority

    func testArmedShortcutRecorderRetainsPriorityOverMainMenu() throws {
        let delegate = AppDelegate()
        delegate.installMainMenu(force: true)

        let window = makeTestWindow(title: "Hotkeys")
        let recorder = ShortcutRecorderView(shortcut: nil, accessibilityLabel: "Test Shortcut")
        window.contentView?.addSubview(recorder)
        window.makeFirstResponder(recorder)

        let spaceEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: UInt16(kVK_Space)
        ))
        recorder.keyDown(with: spaceEvent)
        XCTAssertTrue(recorder.isRecording)

        var captured: DevTypeShortcut?
        recorder.onChange = { captured = $0 }

        let cmdWEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "w",
            charactersIgnoringModifiers: "w",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_W)
        ))

        let handled = window.performKeyEquivalent(with: cmdWEvent)
        XCTAssertTrue(handled, "Armed ShortcutRecorderView must claim ⌘W before NSApp.mainMenu")
        XCTAssertEqual(captured?.keyCode, UInt32(kVK_ANSI_W))
        XCTAssertEqual(captured?.carbonModifiers, UInt32(cmdKey))
    }

    // MARK: - Coverage of all eight titled window sites

    func testAllEightTitledWindowSitesTrackActivationPolicyAndSupportMiniaturize() throws {
        let trackedFiles = [
            "Sources/DevTypeAppCore/PreferencesWindowController.swift",
            "Sources/DevTypeAppCore/AppDelegate+Windows.swift",
            "Sources/DevTypeAppCore/AppDelegate+Secrets.swift",
            "Sources/DevTypeAppCore/ActivityCenterViewController.swift",
            "Sources/DevTypeAppCore/ShortcutReferenceWindowController.swift",
            "Sources/DevTypeAppCore/RecoveredDictationWindowController.swift"
        ]
        for path in trackedFiles {
            let source = try SourceTree.text(path)
            XCTAssertTrue(
                source.contains("AppActivationPolicyCoordinator.shared.trackWindow("),
                "\(path) must track its titled window with AppActivationPolicyCoordinator"
            )
        }

        let shortcutWindowSource = try SourceTree.text("Sources/DevTypeAppCore/ShortcutReferenceWindowController.swift")
        XCTAssertTrue(shortcutWindowSource.contains(".miniaturizable"))

        let recoveredWindowSource = try SourceTree.text("Sources/DevTypeAppCore/RecoveredDictationWindowController.swift")
        XCTAssertTrue(recoveredWindowSource.contains(".miniaturizable"))
    }
}
