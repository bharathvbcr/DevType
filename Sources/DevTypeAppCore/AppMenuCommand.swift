import AppKit
import ExpanderEngine

/// Single source of truth for app-wide menu commands shared between `NSApp.mainMenu`,
/// the status-bar `statusMenu`, and `ShortcutReferenceCatalog`.
enum AppMenuCommand: CaseIterable {
    case preferences
    case manageSnippets
    case permissionRecovery
    case diagnostics
    case quit

    var titleKey: String {
        switch self {
        case .preferences: return "menu.preferences"
        case .manageSnippets: return "menu.manage"
        case .permissionRecovery: return "menu.recovery"
        case .diagnostics: return "menu.diagnostics"
        case .quit: return "menu.quit"
        }
    }

    var symbolName: String {
        switch self {
        case .preferences: return "slider.horizontal.3"
        case .manageSnippets: return "square.stack.3d.up"
        case .permissionRecovery: return "checkmark.shield"
        case .diagnostics: return "waveform.path.ecg"
        case .quit: return "power"
        }
    }

    var action: Selector {
        switch self {
        case .preferences: return #selector(AppDelegate.openPreferences(_:))
        case .manageSnippets: return #selector(AppDelegate.openSnippetManager(_:))
        case .permissionRecovery: return #selector(AppDelegate.openPermissionRecovery(_:))
        case .diagnostics: return #selector(AppDelegate.openDiagnostics(_:))
        case .quit: return #selector(AppDelegate.quitApp(_:))
        }
    }

    var keyEquivalent: String {
        switch self {
        case .preferences: return ","
        case .manageSnippets: return "M"
        case .permissionRecovery: return "P"
        case .diagnostics: return "D"
        case .quit: return "q"
        }
    }

    var modifierMask: NSEvent.ModifierFlags {
        switch self {
        case .preferences, .quit:
            return .command
        case .manageSnippets, .permissionRecovery, .diagnostics:
            return [.command, .shift]
        }
    }

    var keyCaps: [String] {
        switch self {
        case .preferences: return ["⌘", ","]
        case .manageSnippets: return ["⇧", "⌘", "M"]
        case .permissionRecovery: return ["⇧", "⌘", "P"]
        case .diagnostics: return ["⇧", "⌘", "D"]
        case .quit: return ["⌘", "Q"]
        }
    }

    func makeMenuItem(
        target: AnyObject?,
        loc: LocalizationManager,
        includeIcon: Bool
    ) -> NSMenuItem {
        let menuItem = NSMenuItem(
            title: loc.s(titleKey),
            action: action,
            keyEquivalent: keyEquivalent
        )
        menuItem.target = target
        if !keyEquivalent.isEmpty {
            menuItem.keyEquivalentModifierMask = modifierMask
        }
        if includeIcon {
            menuItem.image = DevTypeTheme.menuIcon(symbolName)
        }
        return menuItem
    }
}
