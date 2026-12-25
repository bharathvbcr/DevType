import AppKit
import Foundation

/// System Settings panes DevType points at that are not privacy permissions.
///
/// Kept apart from `PermissionKind`: none of these can be granted, probed, or observed. They are
/// places where the user changes something about the Mac itself.
public enum SystemSettingsPane: CaseIterable, Sendable {
    /// Touch ID & Password (Login Password on a Mac without a sensor).
    case touchID
    case sound
    /// The Accessibility pane with display and speech options, not Privacy > Accessibility.
    case accessibilityOptions

    /// The pane's own URL first, then the closest pane that also holds the setting.
    public var urls: [URL] {
        let identifiers: [String]
        switch self {
        case .touchID:
            identifiers = [
                "com.apple.Touch-ID-Settings.extension",
                "com.apple.Users-Groups-Settings.extension"
            ]
        case .sound:
            identifiers = ["com.apple.Sound-Settings.extension", "com.apple.preference.sound"]
        case .accessibilityOptions:
            identifiers = [
                "com.apple.Accessibility-Settings.extension",
                "com.apple.preference.universalaccess"
            ]
        }
        return identifiers.compactMap { URL(string: "x-apple.systempreferences:\($0)") }
    }
}

/// Opens a `SystemSettingsPane`, trying the modern URL and then the fallback.
///
/// A successful open says only that System Settings accepted the URL, not which pane appeared, so
/// callers also name the pane in their own copy.
public struct SystemSettingsPaneOpener {
    public static let shared = SystemSettingsPaneOpener()

    private let openURL: (URL) -> Bool

    public init(openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.openURL = openURL
    }

    @discardableResult
    public func open(_ pane: SystemSettingsPane) -> Bool {
        pane.urls.contains { openURL($0) }
    }
}
