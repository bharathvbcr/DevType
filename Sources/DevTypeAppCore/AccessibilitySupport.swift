import AppKit
import ExpanderEngine

// MARK: - §5.1 / §5.2 — DevType's own accessibility surface
//
// DevType requires the Accessibility permission and reads other apps' AX trees,
// yet before this file the app exposed *nothing* over AX itself: bare
// `NSTextField`s in plain `NSView` rows, an unlabeled `NSStatusItem`, and status
// conveyed only by the colour of an 8×8 dot.
//
// This file is the shared vocabulary the rest of the UI uses:
//   • `DevTypeAccessibility` — the four `NSWorkspace` display flags nothing in
//     `Sources/` previously consulted (differentiate-without-colour, reduce
//     motion, reduce transparency, increase contrast) plus a change observer.
//   • `NSView.dtApplyAccessibility(...)` — one call to label a custom view.
//   • `DevTypeAccessibility.symbolDescription(_:)` — a real
//     `accessibilityDescription` for every SF Symbol the app renders, replacing
//     the blanket `accessibilityDescription: nil` at DevTypeTheme.swift:111,117.

enum DevTypeAccessibility {

    // MARK: System display preferences (§5.2)

    /// User asked for status to be legible without relying on hue.
    /// Every colour-coded affordance in DevType pairs with a glyph or text when true.
    static var differentiateWithoutColor: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor
    }

    /// User asked for reduced motion — the palette fade/scale is skipped when true.
    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Internal test overrides; `nil` in production so system preferences govern.
    static var reduceTransparencyOverride: Bool?
    static var increaseContrastOverride: Bool?

    /// User asked for reduced transparency — glass surfaces fall back to solid fills.
    static var reduceTransparency: Bool {
        reduceTransparencyOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    }

    /// User asked for increased contrast — hairlines and text are strengthened.
    static var increaseContrast: Bool {
        increaseContrastOverride ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    /// Observes `accessibilityDisplayOptionsDidChangeNotification` on the main queue.
    /// Callers keep the returned token alive for as long as they want updates, and
    /// release it via `removeDisplayOptionsObserver(_:)` on deallocation.
    @discardableResult
    static func observeDisplayOptions(_ handler: @escaping () -> Void) -> NSObjectProtocol {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in handler() }
    }

    /// Removes a token returned by `observeDisplayOptions(_:)`.
    static func removeDisplayOptionsObserver(_ observer: NSObjectProtocol) {
        NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }

    // MARK: Dynamic VoiceOver Announcements (§5.1 / §16)

    /// Tracks whether active microphone dictation capture is in progress so non-urgent
    /// background announcements do not speak into the open microphone.
    @MainActor
    static var isVoiceCaptureActive = false

    #if DEBUG
    /// Test hook invoked whenever `announce(_:priority:allowDuringVoiceCapture:)` runs on the
    /// main actor with a non-empty message, regardless of whether system VoiceOver is running.
    @MainActor
    static var announcementObserver: ((String, NSAccessibilityPriorityLevel) -> Void)?
    #endif

    /// Pure guard deciding whether an announcement should be posted given VoiceOver and
    /// voice capture state. Urgent (`.high`) announcements bypass the capture suppression.
    static func shouldPostAnnouncement(
        _ message: String,
        priority: NSAccessibilityPriorityLevel,
        allowDuringVoiceCapture: Bool = false,
        isVoiceOverEnabled: Bool,
        isVoiceCaptureActive: Bool
    ) -> Bool {
        guard !message.isEmpty, isVoiceOverEnabled else { return false }
        if isVoiceCaptureActive, !allowDuringVoiceCapture, priority != .high {
            return false
        }
        return true
    }

    /// Posts an accessibility announcement for VoiceOver users at medium priority.
    static func announce(_ message: String) {
        announce(message, priority: .medium)
    }

    /// Posts a priority-aware accessibility announcement for VoiceOver users.
    ///
    /// Checks `NSWorkspace.shared.isVoiceOverEnabled` before posting and skips non-urgent
    /// announcements during active voice capture unless `allowDuringVoiceCapture` is `true`
    /// or `priority` is `.high`.
    static func announce(
        _ message: String,
        priority: NSAccessibilityPriorityLevel,
        allowDuringVoiceCapture: Bool = false
    ) {
        guard !message.isEmpty else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                postAnnouncement(
                    message,
                    priority: priority,
                    allowDuringVoiceCapture: allowDuringVoiceCapture
                )
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    postAnnouncement(
                        message,
                        priority: priority,
                        allowDuringVoiceCapture: allowDuringVoiceCapture
                    )
                }
            }
        }
    }

    @MainActor
    private static func postAnnouncement(
        _ message: String,
        priority: NSAccessibilityPriorityLevel,
        allowDuringVoiceCapture: Bool
    ) {
        #if DEBUG
        announcementObserver?(message, priority)
        #endif
        guard shouldPostAnnouncement(
            message,
            priority: priority,
            allowDuringVoiceCapture: allowDuringVoiceCapture,
            isVoiceOverEnabled: NSWorkspace.shared.isVoiceOverEnabled,
            isVoiceCaptureActive: isVoiceCaptureActive
        ) else { return }
        guard let app = NSApp else { return }
        NSAccessibility.post(
            element: app,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: priority.rawValue
            ]
        )
    }

    // MARK: Symbol descriptions (§5.1)

    /// Human-readable description for an SF Symbol name.
    ///
    /// Known symbols get a curated, localized label; anything else is humanized
    /// from the symbol name (`"square.and.arrow.down"` → `"square and arrow down"`)
    /// so no image in the app is ever announced as an unlabeled element.
    static func symbolDescription(_ name: String) -> String {
        if let key = Self.symbolLocalizationKeys[name] {
            return LocalizationManager.shared.s(key)
        }
        return humanize(name)
    }

    /// `"chevron.down.circle.fill"` → `"chevron down circle"`.
    static func humanize(_ symbolName: String) -> String {
        let cosmetic: Set<String> = ["fill", "circle", "square", "badge"]
        let parts = symbolName
            .split(separator: ".")
            .map(String.init)
        let meaningful = parts.filter { !cosmetic.contains($0) }
        let words = meaningful.isEmpty ? parts : meaningful
        return words.joined(separator: " ")
    }

    /// Curated labels for the symbols that carry meaning in DevType's chrome.
    /// Everything else falls through to `humanize(_:)`.
    private static let symbolLocalizationKeys: [String: String] = [
        "square.stack.3d.up": "ax.symbol.manage",
        "square.stack.3d.up.fill": "ax.symbol.allSnippets",
        "magnifyingglass": "ax.symbol.search",
        "text.magnifyingglass": "ax.symbol.search",
        "square.and.arrow.down": "ax.symbol.import",
        "square.and.arrow.up": "ax.symbol.export",
        "clock.arrow.circlepath": "ax.symbol.recent",
        "pause.circle": "ax.symbol.pause",
        "play.circle": "ax.symbol.resume",
        "sunrise": "ax.symbol.openAtLogin",
        "globe": "ax.symbol.language",
        "checkmark.shield": "ax.symbol.permissionRecovery",
        "lock.shield": "ax.symbol.secureInput",
        "speaker.slash": "ax.symbol.mute",
        "speaker.slash.fill": "ax.symbol.mutedApps",
        "power": "ax.symbol.quit",
        "gearshape": "ax.symbol.settings",
        "sparkles": "ax.symbol.ai",
        "slider.horizontal.3": "ax.symbol.preferences",
        "plus": "ax.symbol.add",
        "pencil": "ax.symbol.edit",
        "trash": "ax.symbol.delete",
        "folder": "ax.symbol.group",
        "folder.badge.plus": "ax.symbol.newGroup",
        "plus.square.on.square": "ax.symbol.duplicate",
        "arrow.counterclockwise": "ax.symbol.reset",
        "arrow.clockwise": "ax.symbol.relaunch",
        "arrow.triangle.2.circlepath": "ax.symbol.refresh",
        "bolt.fill": "ax.symbol.testExpansion",
        "hand.raised": "ax.symbol.request",
        "checkmark": "ax.symbol.granted",
        "doc.on.doc": "ax.symbol.copy",
        "doc.text.magnifyingglass": "ax.symbol.diagnostics",
        "number.square": "ax.symbol.binaryIdentity",
        "accessibility": "ax.symbol.accessibility",
        "keyboard": "ax.symbol.inputMonitoring",
        "cursorarrow.rays": "ax.symbol.postEvents",
        "text.insert": "ax.symbol.expand",
        "text.badge.plus": "ax.symbol.newSnippet",
        "chart.bar": "ax.symbol.statistics",
        "chevron.down": "ax.symbol.disclosureClosed",
        "chevron.up": "ax.symbol.disclosureOpen",
        "exclamationmark.triangle.fill": "ax.symbol.warning",
        "xmark": "ax.symbol.close"
    ]

}

/// Local mirror of `EngineDisplayStatus` so this file does not need to import
/// `ExpanderEngine` just to switch on five cases. `AppDelegate` maps across.
enum EngineDisplayStatusKind {
    case needsPermissions
    case tapFailed
    case paused
    case secure
    case active
}

// MARK: - View labelling helper

extension NSView {
    /// §5.1: labels a custom composite view for VoiceOver in one call.
    ///
    /// Custom row views (`SearchHitCellView`, `SnippetRowView`, `GroupRowView`) are
    /// plain `NSView`s holding bare `NSTextField`s. Without an explicit role +
    /// label VoiceOver announces "row 1" and nothing else. Marking the container
    /// as *the* accessibility element and hiding the children collapses the row
    /// into one meaningful utterance.
    func dtApplyAccessibility(
        role: NSAccessibility.Role? = nil,
        label: String? = nil,
        value: String? = nil,
        help: String? = nil,
        isElement: Bool = true
    ) {
        setAccessibilityElement(isElement)
        if let role { setAccessibilityRole(role) }
        if let label { setAccessibilityLabel(label) }
        if let value { setAccessibilityValue(value) }
        if let help { setAccessibilityHelp(help) }
    }

    /// Hides every descendant from AX so the container speaks as a single unit.
    func dtHideSubviewsFromAccessibility() {
        for subview in subviews {
            subview.setAccessibilityElement(false)
            subview.dtHideSubviewsFromAccessibility()
        }
    }
}
