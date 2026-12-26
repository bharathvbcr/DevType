import AppKit
import ExpanderEngine
import ObjectiveC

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

    // Each flag is the test override, else the macOS setting OR DevType's own preference, so
    // the preference can add an accommodation for DevType but never remove a system-wide one.

    /// Internal test overrides; `nil` in production so the settings govern.
    static var reduceTransparencyOverride: Bool?
    static var increaseContrastOverride: Bool?
    static var reduceMotionOverride: Bool?
    static var differentiateWithoutColorOverride: Bool?
    static var textScaleOverride: CGFloat?

    /// User asked for status to be legible without relying on hue.
    /// Every colour-coded affordance in DevType pairs with a glyph or text when true.
    static var differentiateWithoutColor: Bool {
        differentiateWithoutColorOverride
            ?? (SystemDisplayOptions.current.differentiateWithoutColor
                || AccessibilityDisplayPreferences.differentiateWithoutColor)
    }

    /// User asked for reduced motion — the palette fade/scale is skipped when true.
    static var reduceMotion: Bool {
        reduceMotionOverride
            ?? (SystemDisplayOptions.current.reduceMotion || AccessibilityDisplayPreferences.reduceMotion)
    }

    /// User asked for reduced transparency — glass surfaces fall back to solid fills.
    static var reduceTransparency: Bool {
        reduceTransparencyOverride
            ?? (SystemDisplayOptions.current.reduceTransparency
                || AccessibilityDisplayPreferences.reduceTransparency)
    }

    /// User asked for increased contrast — hairlines and text are strengthened.
    static var increaseContrast: Bool {
        increaseContrastOverride
            ?? (SystemDisplayOptions.current.increaseContrast || AccessibilityDisplayPreferences.increaseContrast)
    }

    /// What macOS itself currently asks for, before any DevType preference or test override.
    struct SystemDisplayOptions: Equatable {
        var increaseContrast = false
        var reduceMotion = false
        var reduceTransparency = false
        var differentiateWithoutColor = false

        static var current: SystemDisplayOptions {
            let workspace = NSWorkspace.shared
            return SystemDisplayOptions(
                increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
                reduceMotion: workspace.accessibilityDisplayShouldReduceMotion,
                reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
                differentiateWithoutColor: workspace.accessibilityDisplayShouldDifferentiateWithoutColor
            )
        }
    }

    // MARK: Dynamic VoiceOver Announcements (§5.1 / §16)

    /// Tracks whether active microphone dictation capture is in progress so non-urgent
    /// background announcements do not speak into the open microphone.
    @MainActor
    static var isVoiceCaptureActive = false

    /// Internal test observer invoked on the main actor before the VoiceOver enabled gate so
    /// headless CI suites can verify emitted announcements routed through `DevTypeAccessibility`.
    @MainActor
    static var announcementObserverForTesting: ((String, NSAccessibilityPriorityLevel) -> Void)?

    /// Internal test observer invoked on the main actor before posting native `NSAccessibility`
    /// element notifications (such as `.selectedRowsChanged`, `.focusedUIElementChanged`,
    /// `.valueChanged`, and `liveRegionChangedNotification`).
    @MainActor
    static var accessibilityNotificationObserverForTesting: ((Any, NSAccessibility.Notification) -> Void)?

    /// AppKit AX notification name for live-region status updates (`kAXLiveRegionChangedNotification`).
    static let liveRegionChangedNotification = NSAccessibility.Notification(rawValue: "AXLiveRegionChanged")

    /// Posts a native AppKit accessibility notification for `element` on the main actor,
    /// notifying `accessibilityNotificationObserverForTesting` first for headless verification.
    static func postNotification(
        _ notification: NSAccessibility.Notification,
        for element: Any
    ) {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                accessibilityNotificationObserverForTesting?(element, notification)
                NSAccessibility.post(element: element, notification: notification)
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    accessibilityNotificationObserverForTesting?(element, notification)
                    NSAccessibility.post(element: element, notification: notification)
                }
            }
        }
    }

    /// Tracks active speech synthesis playback sources so non-urgent background
    /// announcements do not interrupt spoken text-to-speech playback.
    @MainActor
    private static var activeSpeechPlaybackSources: Set<String> = []

    /// True while any registered text-to-speech playback source is actively speaking.
    @MainActor
    static var isSpeechPlaybackActive: Bool {
        !activeSpeechPlaybackSources.isEmpty
    }

    /// Marks a speech playback source active or inactive on the main actor.
    @MainActor
    static func setSpeechPlaybackActive(_ isActive: Bool, source: String) {
        if isActive {
            activeSpeechPlaybackSources.insert(source)
        } else {
            activeSpeechPlaybackSources.remove(source)
        }
    }

    /// Pure guard deciding whether an announcement should be posted given VoiceOver,
    /// voice capture, and speech playback state. Urgent (`.high`) announcements bypass
    /// both capture and playback suppression.
    static func shouldPostAnnouncement(
        _ message: String,
        priority: NSAccessibilityPriorityLevel,
        allowDuringVoiceCapture: Bool = false,
        allowDuringSpeechPlayback: Bool = false,
        isVoiceOverEnabled: Bool,
        isVoiceCaptureActive: Bool,
        isSpeechPlaybackActive: Bool = false
    ) -> Bool {
        guard !message.isEmpty, isVoiceOverEnabled else { return false }
        if isVoiceCaptureActive, !allowDuringVoiceCapture, priority != .high {
            return false
        }
        if isSpeechPlaybackActive, !allowDuringSpeechPlayback, priority != .high {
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
    /// announcements during active voice capture or speech playback unless explicitly allowed
    /// or `priority` is `.high`.
    static func announce(
        _ message: String,
        priority: NSAccessibilityPriorityLevel,
        allowDuringVoiceCapture: Bool = false,
        allowDuringSpeechPlayback: Bool = false
    ) {
        guard !message.isEmpty else { return }
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                postAnnouncement(
                    message,
                    priority: priority,
                    allowDuringVoiceCapture: allowDuringVoiceCapture,
                    allowDuringSpeechPlayback: allowDuringSpeechPlayback
                )
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    postAnnouncement(
                        message,
                        priority: priority,
                        allowDuringVoiceCapture: allowDuringVoiceCapture,
                        allowDuringSpeechPlayback: allowDuringSpeechPlayback
                    )
                }
            }
        }
    }

    @MainActor
    private static func postAnnouncement(
        _ message: String,
        priority: NSAccessibilityPriorityLevel,
        allowDuringVoiceCapture: Bool,
        allowDuringSpeechPlayback: Bool = false
    ) {
        announcementObserverForTesting?(message, priority)
        guard shouldPostAnnouncement(
            message,
            priority: priority,
            allowDuringVoiceCapture: allowDuringVoiceCapture,
            allowDuringSpeechPlayback: allowDuringSpeechPlayback,
            isVoiceOverEnabled: NSWorkspace.shared.isVoiceOverEnabled,
            isVoiceCaptureActive: isVoiceCaptureActive,
            isSpeechPlaybackActive: isSpeechPlaybackActive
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
        if let key = symbolLocalizationKeys[name] {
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
    case muted
    case secure
    case active
}

// MARK: - View labelling helper

private var dtNonInteractiveRowAccessibilityKey: UInt8 = 0

extension NSView {
    /// Marks a view (such as a decorative `NSControl`) as intentionally non-interactive when
    /// collapsed inside a composite row via `RowAccessibilityDescriptor`.
    func dtMarkNonInteractiveForRowAccessibility(_ nonInteractive: Bool = true) {
        objc_setAssociatedObject(
            self,
            &dtNonInteractiveRowAccessibilityKey,
            nonInteractive ? NSNumber(value: true) : nil,
            .OBJC_ASSOCIATION_RETAIN_NONATOMIC
        )
    }

    var dtIsMarkedNonInteractiveForRowAccessibility: Bool {
        (objc_getAssociatedObject(self, &dtNonInteractiveRowAccessibilityKey) as? NSNumber)?.boolValue ?? false
    }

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
        dtSetAccessibilityElement(isElement)
        if let role { setAccessibilityRole(role) }
        if let label { setAccessibilityLabel(label) }
        if let value { setAccessibilityValue(value) }
        if let help { setAccessibilityHelp(help) }
    }

    /// Sets accessibility-element status on the object that carries the semantics. An NSControl is
    /// a proxy for its cell in the accessibility hierarchy, and setting the flag on the control
    /// alone leaves the cell exposed (and an opted-in control's cell hidden), so a control gets the
    /// flag on both.
    func dtSetAccessibilityElement(_ isElement: Bool) {
        setAccessibilityElement(isElement)
        (self as? NSControl)?.cell?.setAccessibilityElement(isElement)
    }

    /// Hides every descendant from AX so the container speaks as a single unit.
    func dtHideSubviewsFromAccessibility() {
        for subview in subviews {
            subview.dtSetAccessibilityElement(false)
            subview.dtHideSubviewsFromAccessibility()
        }
    }

    /// Atomically collapses decorative descendants and applies a `RowAccessibilityDescriptor`.
    func dtApplyRowAccessibility(_ descriptor: RowAccessibilityDescriptor) {
        descriptor.apply(to: self)
    }

    /// Atomically collapses decorative descendants and applies a `RowAccessibilityDescriptor`,
    /// appending any active badge titles to the descriptor's label.
    func dtApplyRowAccessibility(
        _ descriptor: RowAccessibilityDescriptor,
        badgeTitles: [String]
    ) {
        let enriched = RowAccessibilityDescriptor(
            role: descriptor.role,
            label: RowAccessibilityDescriptor.summary(
                descriptor.label,
                appendingBadgeTitles: badgeTitles
            ),
            value: descriptor.value,
            help: descriptor.help,
            isEnabled: descriptor.isEnabled,
            interactiveChildren: descriptor.interactiveChildren,
            allowsHiddenInteractiveControls: descriptor.allowsHiddenInteractiveControls
        )
        dtApplyRowAccessibility(enriched)
    }

    /// Atomically collapses decorative descendants and applies a `RowAccessibilityDescriptor`,
    /// appending titles from any currently visible `PillBadgeView`s to the descriptor's label.
    func dtApplyRowAccessibility(
        _ descriptor: RowAccessibilityDescriptor,
        visibleBadges: [PillBadgeView]
    ) {
        let badgeTitles = visibleBadges
            .filter { !$0.isHidden }
            .map(\.text)
        dtApplyRowAccessibility(descriptor, badgeTitles: badgeTitles)
    }
}

// MARK: - Declarative accessibility contracts

/// Shared contract for non-modal alert banners that expose interactive controls to
/// `WindowFocusManager` and surface a spoken summary for high-priority VoiceOver announcements.
protocol AccessibleAlertBanner: NSView {
    /// Interactive controls inside the banner that should participate in the window's key-view
    /// loop while the banner is visible.
    var focusableBannerControls: [NSView] { get }
    /// Spoken summary announced at `.high` priority when the banner appears or updates, or `nil`
    /// when hidden or empty.
    var bannerAnnouncementText: String? { get }
}

/// Shared contract for custom one-of-many radio controls (such as icon choices and colour swatches).
///
/// Enforces `NSAccessibility.Role.radioButton` and native numeric `0` / `1` `accessibilityValue`
/// updates so VoiceOver announces native radio selection state without duplicating strings.
protocol AccessibleRadioChoiceControl: NSView {
    func configureRadioChoiceAccessibility(label: String, isSelected: Bool)
    func updateRadioChoiceAccessibilitySelection(_ isSelected: Bool)
}

extension AccessibleRadioChoiceControl {
    func configureRadioChoiceAccessibility(label: String, isSelected: Bool = false) {
        dtSetAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(label)
        updateRadioChoiceAccessibilitySelection(isSelected)
    }

    func updateRadioChoiceAccessibilitySelection(_ isSelected: Bool) {
        setAccessibilityRole(.radioButton)
        setAccessibilityValue(isSelected ? 1 : 0)
    }
}

/// Atomic accessibility descriptor for composite table rows and card cells.
///
/// Collapses every decorative descendant via `dtHideSubviewsFromAccessibility()`, configures
/// the container's role/label/value/help/enabled state via `dtApplyAccessibility(...)`, and
/// optionally re-exposes specific interactive child controls (such as `SnippetRowView.enableSwitch`)
/// through `accessibilityChildren`.
struct RowAccessibilityDescriptor {
    let role: NSAccessibility.Role
    let label: String
    let value: String?
    let help: String?
    let isEnabled: Bool?
    let interactiveChildren: [NSView]
    let allowsHiddenInteractiveControls: Bool

    #if DEBUG
    /// Internal test hook invoked instead of `assertionFailure` when set, allowing unit tests
    /// to verify that `apply(to:)` detects omitted interactive `NSControl` descendants.
    static var debugAuditFailureHandlerForTesting: ((String) -> Void)?

    /// Returns enabled interactive `NSControl` descendants of `view` that were collapsed
    /// without being listed in `interactiveChildren` or explicitly marked non-interactive.
    static func auditMissingInteractiveControls(
        in view: NSView,
        interactiveChildren: [NSView]
    ) -> [NSControl] {
        let allowedIDs = Set(interactiveChildren.map(ObjectIdentifier.init))
        var missing: [NSControl] = []

        func visit(_ subviews: [NSView]) {
            for subview in subviews {
                if allowedIDs.contains(ObjectIdentifier(subview)) {
                    continue
                }
                if subview.isHidden || subview.dtIsMarkedNonInteractiveForRowAccessibility {
                    continue
                }
                if let control = subview as? NSControl, isInteractiveControl(control) {
                    missing.append(control)
                    continue
                }
                visit(subview.subviews)
            }
        }

        visit(view.subviews)
        return missing
    }

    private static func isInteractiveControl(_ control: NSControl) -> Bool {
        guard control.isEnabled else { return false }
        if let textField = control as? NSTextField {
            return textField.isEditable
        }
        if let imageView = control as? NSImageView {
            return imageView.isEditable
        }
        return true
    }
    #endif

    /// Builds a VoiceOver row summary by appending any non-empty, non-duplicate active
    /// badge titles to `baseSummary` (comma-separated).
    static func summary(
        _ baseSummary: String,
        appendingBadgeTitles badgeTitles: [String]
    ) -> String {
        let trimmedBase = baseSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen: Set<String> = []
        var activeTitles: [String] = []
        for raw in badgeTitles {
            let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            guard seen.insert(title).inserted else { continue }
            activeTitles.append(title)
        }
        guard !activeTitles.isEmpty else { return trimmedBase }
        guard !trimmedBase.isEmpty else { return activeTitles.joined(separator: ", ") }
        return "\(trimmedBase), \(activeTitles.joined(separator: ", "))"
    }

    /// Extracts non-empty titles from currently visible `PillBadgeView`s and appends them
    /// to `baseSummary`.
    static func summary(
        _ baseSummary: String,
        appendingVisibleBadges badges: [PillBadgeView]
    ) -> String {
        let visibleTitles = badges
            .filter { !$0.isHidden }
            .map(\.text)
        return summary(baseSummary, appendingBadgeTitles: visibleTitles)
    }

    init(
        role: NSAccessibility.Role = .row,
        label: String,
        value: String? = nil,
        help: String? = nil,
        isEnabled: Bool? = nil,
        interactiveChildren: [NSView] = [],
        allowsHiddenInteractiveControls: Bool = false
    ) {
        self.role = role
        self.label = label
        self.value = value
        self.help = help
        self.isEnabled = isEnabled
        self.interactiveChildren = interactiveChildren
        self.allowsHiddenInteractiveControls = allowsHiddenInteractiveControls
    }

    func apply(to view: NSView) {
        view.dtHideSubviewsFromAccessibility()
        view.dtApplyAccessibility(
            role: role,
            label: label,
            value: value,
            help: help,
            isElement: true
        )
        // Clear any stale value or help left on a recycled cell when the new descriptor omits it.
        if value == nil {
            view.setAccessibilityValue(nil)
        }
        if help == nil {
            view.setAccessibilityHelp(nil)
        }
        view.setAccessibilityEnabled(isEnabled ?? true)
        if interactiveChildren.isEmpty {
            view.setAccessibilityChildren(nil)
        } else {
            for child in interactiveChildren {
                child.dtSetAccessibilityElement(true)
            }
            view.setAccessibilityChildren(interactiveChildren)
        }

        #if DEBUG
        if !allowsHiddenInteractiveControls {
            let missing = Self.auditMissingInteractiveControls(
                in: view,
                interactiveChildren: interactiveChildren
            )
            if !missing.isEmpty {
                let controlNames = missing
                    .map { String(describing: type(of: $0)) }
                    .joined(separator: ", ")
                let message = "RowAccessibilityDescriptor hid enabled interactive control(s) [\(controlNames)] inside \(type(of: view)) without listing them in interactiveChildren."
                if let handler = Self.debugAuditFailureHandlerForTesting {
                    handler(message)
                } else {
                    assertionFailure(message)
                }
            }
        }
        #endif
    }
}
