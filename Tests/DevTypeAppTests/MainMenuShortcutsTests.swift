import AppKit
import Carbon
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

@MainActor
final class MainMenuShortcutsTests: XCTestCase {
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

    // MARK: - Helpers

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

    private func keyEvent(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }

    // MARK: - Main menu structure & responder-chain bindings

    func testInstallMainMenuPopulatesStandardSubmenusAndWindowsMenu() throws {
        LocalizationManager.shared.language = .en
        let delegate = AppDelegate()
        delegate.installMainMenu(force: true)

        let mainMenu = try XCTUnwrap(NSApp.mainMenu)
        XCTAssertEqual(mainMenu.items.count, 4, "Expected App, File, Edit, and Window submenus")

        let appMenu = try XCTUnwrap(mainMenu.items[0].submenu)
        let fileMenu = try XCTUnwrap(mainMenu.items[1].submenu)
        let editMenu = try XCTUnwrap(mainMenu.items[2].submenu)
        let windowMenu = try XCTUnwrap(mainMenu.items[3].submenu)

        XCTAssertEqual(appMenu.title, "DevType")
        XCTAssertTrue(NSApp.windowsMenu === windowMenu, "NSApp.windowsMenu must be assigned to the Window submenu")

        // App menu standard responder-chain items
        let hideItem = try XCTUnwrap(appMenu.items.first { $0.action == #selector(NSApplication.hide(_:)) })
        XCTAssertEqual(hideItem.keyEquivalent, "h")
        XCTAssertEqual(hideItem.keyEquivalentModifierMask, .command)
        XCTAssertNil(hideItem.target)

        let hideOthersItem = try XCTUnwrap(
            appMenu.items.first { $0.action == #selector(NSApplication.hideOtherApplications(_:)) }
        )
        XCTAssertEqual(hideOthersItem.keyEquivalent, "h")
        XCTAssertEqual(hideOthersItem.keyEquivalentModifierMask, [.command, .option])
        XCTAssertNil(hideOthersItem.target)

        let showAllItem = try XCTUnwrap(
            appMenu.items.first { $0.action == #selector(NSApplication.unhideAllApplications(_:)) }
        )
        XCTAssertTrue(showAllItem.keyEquivalent.isEmpty)
        XCTAssertNil(showAllItem.target)

        // File menu: Close (⌘W)
        let closeItem = try XCTUnwrap(fileMenu.items.first { $0.action == #selector(NSWindow.performClose(_:)) })
        XCTAssertEqual(closeItem.keyEquivalent, "w")
        XCTAssertEqual(closeItem.keyEquivalentModifierMask, .command)
        XCTAssertNil(closeItem.target)

        // Edit menu preserves standard text commands
        XCTAssertNotNil(editMenu.items.first { $0.action == Selector(("undo:")) && $0.keyEquivalent == "z" })
        XCTAssertNotNil(editMenu.items.first {
            $0.action == Selector(("redo:"))
                && $0.keyEquivalent == "Z"
                && $0.keyEquivalentModifierMask == [.command, .shift]
        })
        XCTAssertNotNil(editMenu.items.first { $0.action == #selector(NSText.cut(_:)) && $0.keyEquivalent == "x" })
        XCTAssertNotNil(editMenu.items.first { $0.action == #selector(NSText.copy(_:)) && $0.keyEquivalent == "c" })
        XCTAssertNotNil(editMenu.items.first { $0.action == #selector(NSText.paste(_:)) && $0.keyEquivalent == "v" })
        XCTAssertNotNil(editMenu.items.first { $0.action == #selector(NSText.delete(_:)) })
        XCTAssertNotNil(editMenu.items.first { $0.action == #selector(NSText.selectAll(_:)) && $0.keyEquivalent == "a" })

        // Window menu: Minimize (⌘M) and Bring All to Front
        let minimizeItem = try XCTUnwrap(
            windowMenu.items.first { $0.action == #selector(NSWindow.performMiniaturize(_:)) }
        )
        XCTAssertEqual(minimizeItem.keyEquivalent, "m")
        XCTAssertEqual(minimizeItem.keyEquivalentModifierMask, .command)
        XCTAssertNil(minimizeItem.target)

        let bringAllItem = try XCTUnwrap(
            windowMenu.items.first { $0.action == #selector(NSApplication.arrangeInFront(_:)) }
        )
        XCTAssertTrue(bringAllItem.keyEquivalent.isEmpty)
        XCTAssertNil(bringAllItem.target)
    }

    // MARK: - Shared command parity between NSApp.mainMenu and statusMenu

    func testMainMenuAndStatusMenuStaySynchronizedAcrossAllLanguages() throws {
        let delegate = AppDelegate()
        for language in AppLanguage.concreteCases {
            LocalizationManager.shared.language = language
            delegate.installMainMenu(force: true)
            delegate.rebuildMenuForTesting()

            let mainMenu = try XCTUnwrap(NSApp.mainMenu)
            let statusMenu = try XCTUnwrap(delegate.statusMenuForTesting)
            let mainItems = allMenuItems(in: mainMenu)
            let statusItems = allMenuItems(in: statusMenu)

            for command in AppMenuCommand.allCases {
                let mainItem = try XCTUnwrap(
                    mainItems.first { $0.action == command.action },
                    "Missing \(command) in NSApp.mainMenu for \(language.rawValue)"
                )
                let statusItem = try XCTUnwrap(
                    statusItems.first { $0.action == command.action },
                    "Missing \(command) in statusMenu for \(language.rawValue)"
                )

                let expectedTitle = LocalizationManager.shared.s(command.titleKey)
                XCTAssertEqual(mainItem.title, expectedTitle)
                XCTAssertTrue(
                    statusItem.title.hasPrefix(expectedTitle),
                    "statusMenu title '\(statusItem.title)' should start with '\(expectedTitle)'"
                )
                XCTAssertEqual(mainItem.action, statusItem.action)
                XCTAssertEqual(mainItem.keyEquivalent, statusItem.keyEquivalent)
                XCTAssertEqual(mainItem.keyEquivalentModifierMask, statusItem.keyEquivalentModifierMask)
                XCTAssertTrue(mainItem.target === delegate)
                XCTAssertTrue(statusItem.target === delegate)
            }

            // Command-Q must route to AppDelegate.quitApp(_:), never raw NSApplication.terminate(_:).
            XCTAssertNil(
                mainItems.first { $0.action == #selector(NSApplication.terminate(_:)) },
                "NSApp.mainMenu must route ⌘Q through AppDelegate.quitApp(_:) for clean shutdown"
            )
        }
    }

    // MARK: - Localization updates

    func testLanguageChangeUpdatesMainMenuTitlesAcrossAllLocales() throws {
        let delegate = AppDelegate()

        LocalizationManager.shared.language = .en
        delegate.installMainMenu(force: true)
        let enTitles = try XCTUnwrap(NSApp.mainMenu).items.compactMap { $0.submenu?.title }
        let enClose = try XCTUnwrap(
            allMenuItems(in: try XCTUnwrap(NSApp.mainMenu))
                .first { $0.action == #selector(NSWindow.performClose(_:)) }?.title
        )
        let enMinimize = try XCTUnwrap(
            allMenuItems(in: try XCTUnwrap(NSApp.mainMenu))
                .first { $0.action == #selector(NSWindow.performMiniaturize(_:)) }?.title
        )

        LocalizationManager.shared.language = .ja
        delegate.installMainMenu(force: true)
        let jaTitles = try XCTUnwrap(NSApp.mainMenu).items.compactMap { $0.submenu?.title }
        let jaClose = try XCTUnwrap(
            allMenuItems(in: try XCTUnwrap(NSApp.mainMenu))
                .first { $0.action == #selector(NSWindow.performClose(_:)) }?.title
        )
        let jaMinimize = try XCTUnwrap(
            allMenuItems(in: try XCTUnwrap(NSApp.mainMenu))
                .first { $0.action == #selector(NSWindow.performMiniaturize(_:)) }?.title
        )

        LocalizationManager.shared.language = .ko
        delegate.installMainMenu(force: true)
        let koTitles = try XCTUnwrap(NSApp.mainMenu).items.compactMap { $0.submenu?.title }
        let koClose = try XCTUnwrap(
            allMenuItems(in: try XCTUnwrap(NSApp.mainMenu))
                .first { $0.action == #selector(NSWindow.performClose(_:)) }?.title
        )
        let koMinimize = try XCTUnwrap(
            allMenuItems(in: try XCTUnwrap(NSApp.mainMenu))
                .first { $0.action == #selector(NSWindow.performMiniaturize(_:)) }?.title
        )

        // File, Edit, and Window submenu titles must localize distinctly across en / ja / ko.
        XCTAssertNotEqual(Array(enTitles.dropFirst()), Array(jaTitles.dropFirst()))
        XCTAssertNotEqual(Array(enTitles.dropFirst()), Array(koTitles.dropFirst()))
        XCTAssertNotEqual(Array(jaTitles.dropFirst()), Array(koTitles.dropFirst()))
        XCTAssertNotEqual(enClose, jaClose)
        XCTAssertNotEqual(enClose, koClose)
        XCTAssertNotEqual(enMinimize, jaMinimize)
        XCTAssertNotEqual(enMinimize, koMinimize)
    }

    // MARK: - Window validation & responder-chain dispatch

    func testWindowMenuValidationRespectsClosableAndMiniaturizableStyleMasks() throws {
        let delegate = AppDelegate()
        delegate.installMainMenu(force: true)
        let mainMenu = try XCTUnwrap(NSApp.mainMenu)
        let items = allMenuItems(in: mainMenu)
        let closeItem = try XCTUnwrap(items.first { $0.action == #selector(NSWindow.performClose(_:)) })
        let minimizeItem = try XCTUnwrap(items.first { $0.action == #selector(NSWindow.performMiniaturize(_:)) })

        let miniaturizableWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        XCTAssertTrue(miniaturizableWindow.validateMenuItem(closeItem))
        XCTAssertTrue(miniaturizableWindow.validateMenuItem(minimizeItem))

        // Matches ShortcutReferenceWindowController and RecoveredDictationWindowController styleMask.
        let nonMiniaturizableWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        XCTAssertTrue(nonMiniaturizableWindow.validateMenuItem(closeItem))
        XCTAssertFalse(nonMiniaturizableWindow.validateMenuItem(minimizeItem))

        // Verify ShortcutReferenceWindowController itself is closable and non-miniaturizable.
        let shortcutWindow = try XCTUnwrap(ShortcutReferenceWindowController.shared.window)
        XCTAssertTrue(shortcutWindow.validateMenuItem(closeItem))
        XCTAssertFalse(shortcutWindow.validateMenuItem(minimizeItem))
    }

    func testArmedShortcutRecorderInterceptsCommandWAndCommandQBeforeMainMenu() throws {
        let delegate = AppDelegate()
        delegate.installMainMenu(force: true)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        let recorder = ShortcutRecorderView(shortcut: nil, accessibilityLabel: "Test Shortcut")
        window.contentView?.addSubview(recorder)
        XCTAssertTrue(window.makeFirstResponder(recorder))

        // Arm the recorder via Space keyDown.
        let armEvent = try keyEvent(keyCode: UInt16(kVK_Space), characters: " ", windowNumber: window.windowNumber)
        recorder.keyDown(with: armEvent)
        XCTAssertTrue(recorder.isRecording)

        let cmdW = try keyEvent(
            keyCode: UInt16(kVK_ANSI_W),
            characters: "w",
            modifiers: .command,
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(recorder.performKeyEquivalent(with: cmdW))
        XCTAssertEqual(recorder.shortcut?.keyCode, UInt32(kVK_ANSI_W))
        XCTAssertEqual(recorder.shortcut?.carbonModifiers, UInt32(cmdKey))

        // Re-arm and capture Command-Q without triggering quitApp(_:).
        recorder.keyDown(with: armEvent)
        XCTAssertTrue(recorder.isRecording)
        let cmdQ = try keyEvent(
            keyCode: UInt16(kVK_ANSI_Q),
            characters: "q",
            modifiers: .command,
            windowNumber: window.windowNumber
        )
        XCTAssertTrue(recorder.performKeyEquivalent(with: cmdQ))
        XCTAssertEqual(recorder.shortcut?.keyCode, UInt32(kVK_ANSI_Q))
        XCTAssertEqual(recorder.shortcut?.carbonModifiers, UInt32(cmdKey))
    }

    // MARK: - Shortcut Reference Catalog

    func testShortcutReferenceCatalogIncludesStandardAppAndWindowShortcuts() {
        LocalizationManager.shared.language = .en
        let loc = LocalizationManager.shared
        let entries = ShortcutReferenceCatalog.make(
            loc: loc,
            inlineSearch: .inlineSearchDefault,
            aiPalette: .aiPaletteDefault,
            voice: .voiceDefault,
            speakSelection: .speakSelectionDefault
        )

        let appEntries = entries.filter { $0.section == loc.s("shortcuts.section.app") }
        let pairs = appEntries.map { ($0.title, $0.keyCaps) }
        XCTAssertTrue(pairs.contains { $0.0 == loc.s("menu.preferences") && $0.1 == ["⌘", ","] })
        XCTAssertTrue(pairs.contains { $0.0 == loc.s("menu.manage") && $0.1 == ["⇧", "⌘", "M"] })
        XCTAssertTrue(pairs.contains { $0.0 == loc.s("menu.recovery") && $0.1 == ["⇧", "⌘", "P"] })
        XCTAssertTrue(pairs.contains { $0.0 == loc.s("menu.diagnostics") && $0.1 == ["⇧", "⌘", "D"] })
        XCTAssertTrue(pairs.contains { $0.0 == loc.s("menu.file.close") && $0.1 == ["⌘", "W"] })
        XCTAssertTrue(pairs.contains { $0.0 == loc.s("menu.window.minimize") && $0.1 == ["⌘", "M"] })
        XCTAssertTrue(pairs.contains { $0.0 == loc.s("menu.app.hide") && $0.1 == ["⌘", "H"] })
        XCTAssertTrue(pairs.contains { $0.0 == loc.s("menu.app.hideOthers") && $0.1 == ["⌥", "⌘", "H"] })
        XCTAssertTrue(pairs.contains { $0.0 == loc.s("menu.quit") && $0.1 == ["⌘", "Q"] })
    }
}
