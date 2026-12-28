import AppKit
import DevTypeSafety
import ExpanderEngine

/// A confirmation that goes away on its own.
///
/// This replaces the modal alert that used to follow a copy, which was wrong twice over. It made
/// the user dismiss a dialog to get on with a two-second task — and, worse, an alert activates
/// DevType, which takes focus *away from the password field they were about to paste into*. The
/// panel below never becomes key and never activates the app: it is a floating, non-activating
/// label that the user's next action dismisses.
///
/// Dismissed by whichever comes first: the timer, a click anywhere, a keystroke in DevType, or
/// the next toast replacing it. Scrolling also clears routine toasts, but never a warning or an
/// error; see `pointerEventDismisses`. App activation changes do not dismiss it so focus handoffs back
/// to the source app leave transient feedback readable.
enum ToastPanel {

    enum Tone: Equatable {
        case info
        case success
        case warning
        case error

        /// Something went wrong or needs attention, so the user must get the chance to read it.
        var isImportant: Bool {
            switch self {
            case .warning, .error: return true
            case .info, .success: return false
            }
        }

        /// The tone a toast gets when its caller names none. A warning or failure symbol already
        /// tells a sighted user that something went wrong, so speech, scroll dismissal and Show
        /// Last Message must agree with it rather than treat the toast as routine.
        static func implied(bySymbol symbol: String) -> Tone {
            if symbol.hasPrefix("exclamationmark") { return .warning }
            if symbol.hasPrefix("xmark") { return .error }
            return .info
        }

        var accentColor: NSColor {
            switch self {
            case .info:
                return DevTypeTheme.accent
            case .success:
                return DevTypeTheme.statusGreen
            case .warning:
                return DevTypeTheme.statusOrange
            case .error:
                return DevTypeTheme.accentBright
            }
        }
    }

    /// Vertical gap in points between a visible `ActivityStatusHUDPanel` and a stacked toast.
    static let hudStackSpacing: CGFloat = 8

    /// Longest message the toast will lay out.
    ///
    /// Snippet titles are user text and can be arbitrarily long. A single-line label's *intrinsic*
    /// width counts toward a borderless window's fitting size, so an untruncated title would widen
    /// this panel off the edge of the screen — the same mechanism that was growing the snippet
    /// editor as you typed.
    static let messageLimit = 80

    /// How long a toast stays up when nothing else dismisses it.
    ///
    /// Long enough to read a short line and glance at the timer figure; short enough that it is
    /// gone by the time the user has switched apps and clicked into a field.
    static let defaultDuration: TimeInterval = 4.0

    private final class NonActivatingPanel: NSPanel {
        // Never key, never main: taking focus is the entire failure mode this replaces.
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    /// Floor and ceiling for the length-scaled display time.
    ///
    /// Duration used to be constant regardless of message length, so the longest messages got
    /// the least reading time per word.
    static let minimumDuration: TimeInterval = 2.0
    static let maximumDuration: TimeInterval = 7.0
    /// Roughly 15 characters per second of reading, on top of the default.
    static let secondsPerCharacter: TimeInterval = 1.0 / 15.0

    /// Shortest a toast stays up before the next queued one may replace it.
    static let minimumVisibleBeforeReplacement: TimeInterval = 0.9

    private static var panel: NSPanel?
    private static var sizingBinding: ToastSizingBinding?
    private static var dismissWorkItem: DispatchWorkItem?
    private static var monitors: [Any] = []

    @MainActor
    private final class ToastSizingBinding: ThemeReactive {
        private weak var panel: NSPanel?
        private weak var glass: GlassContainerView?
        private weak var subtitleLabel: NSTextField?
        private let widthConstraint: NSLayoutConstraint
        private let minHeightConstraint: NSLayoutConstraint

        init(
            panel: NSPanel,
            glass: GlassContainerView,
            subtitleLabel: NSTextField?,
            widthConstraint: NSLayoutConstraint,
            minHeightConstraint: NSLayoutConstraint
        ) {
            self.panel = panel
            self.glass = glass
            self.subtitleLabel = subtitleLabel
            self.widthConstraint = widthConstraint
            self.minHeightConstraint = minHeightConstraint
        }

        func applyTheme(_ snapshot: ThemeSnapshot) {
            guard let panel, let glass else { return }
            let width = snapshot.scaled(ToastPanel.baseWidth)
            let minHeight = snapshot.scaled(ToastPanel.baseHeight)
            widthConstraint.constant = width
            minHeightConstraint.constant = minHeight
            subtitleLabel?.preferredMaxLayoutWidth = max(120, width - 16 - 20 - 12 - 16)
            glass.layoutSubtreeIfNeeded()
            let fittingHeight = ceil(glass.fittingSize.height)
            let targetSize = NSSize(width: width, height: max(minHeight, fittingHeight))
            panel.setContentSize(targetSize)
            ToastPanel.position(panel)
        }
    }

    private static let baseWidth: CGFloat = 380
    private static let baseHeight: CGFloat = 64

    private struct Pending {
        let message: String
        let detail: String?
        let symbol: String
        let tone: Tone
        let duration: TimeInterval
        let preempt: Bool
        let announce: Bool
    }

    // MARK: - Last message

    /// The latest warning or error, so a user who missed it can bring it back from the menu.
    /// Held in memory only: a toast can name the user's snippets, so it is never written to disk.
    private static var lastImportantToast: Pending?

    static var hasLastImportantMessage: Bool { lastImportantToast != nil }

    /// Shows the latest warning or error again and speaks it again. Main thread only.
    /// - Returns: `false` when there is nothing to show.
    @discardableResult
    static func showLastImportantMessage() -> Bool {
        assertMainThread()
        guard let last = lastImportantToast else { return false }
        show(
            last.message,
            detail: last.detail,
            symbol: last.symbol,
            tone: last.tone,
            duration: last.duration,
            preempt: true,
            announce: true
        )
        return true
    }

    static func resetLastImportantMessageForTesting() {
        lastImportantToast = nil
    }

    // MARK: - Announcement hook

    /// Weak registry of coordinators that speak their own VoiceOver announcements and must stay
    /// in step with toast speech. The toast layer knows only this protocol, never a feature.
    private final class WeakAnnouncementObserver {
        weak var value: ToastAnnouncementObserver?
        init(_ value: ToastAnnouncementObserver) { self.value = value }
    }

    private static let announcementObserverLock = NSLock()
    private static var announcementObservers: [WeakAnnouncementObserver] = []

    /// Registers `observer` (held weakly; idempotent) for every announced toast.
    static func addAnnouncementObserver(_ observer: ToastAnnouncementObserver) {
        announcementObserverLock.lock()
        defer { announcementObserverLock.unlock() }
        announcementObservers.removeAll { $0.value == nil }
        guard !announcementObservers.contains(where: { $0.value === observer }) else { return }
        announcementObservers.append(WeakAnnouncementObserver(observer))
    }

    static func removeAnnouncementObserver(_ observer: ToastAnnouncementObserver) {
        announcementObserverLock.lock()
        defer { announcementObserverLock.unlock() }
        announcementObservers.removeAll { $0.value == nil || $0.value === observer }
    }

    static func isAnnouncementObserverRegistered(_ observer: ToastAnnouncementObserver) -> Bool {
        announcementObserverLock.lock()
        defer { announcementObserverLock.unlock() }
        return announcementObservers.contains { $0.value === observer }
    }

    /// The spoken form of a toast: the message and optional detail, trimmed and joined.
    static func spokenText(_ message: String, detail: String? = nil) -> String {
        [message, detail]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: ". ")
    }

    /// Returns `.high` priority for error or preemptive toasts so VoiceOver delivers them
    /// immediately during voice capture or speech playback, and `.medium` otherwise.
    static func announcementPriority(tone: Tone, preempt: Bool) -> NSAccessibilityPriorityLevel {
        (tone == .error || preempt) ? .high : .medium
    }

    /// Returns a live snapshot of registered `ToastAnnouncementObserver` instances.
    private static func snapshotAnnouncementObservers() -> [ToastAnnouncementObserver] {
        announcementObserverLock.lock()
        defer { announcementObserverLock.unlock() }
        return announcementObservers.compactMap(\.value)
    }

    /// Toasts waiting for the current one to have been visible long enough.
    ///
    /// `show` used to dismiss any live toast and replace it immediately, so an operation
    /// reporting several outcomes displayed only the last one.
    private static var queue: [Pending] = []
    private static var shownAt: Date?
    private static var drainWorkItem: DispatchWorkItem?
    /// Optional observer invoked on the main thread for every `ToastPanel.show` call (used by unit tests).
    static var showObserverForTesting: (
        (_ message: String, _ detail: String?, _ symbol: String, _ announce: Bool) -> Void
    )?

    /// Display time for a message, scaled by how much there is to read.
    static func duration(for message: String, detail: String?) -> TimeInterval {
        let characters = message.count + (detail?.count ?? 0)
        let scaled = defaultDuration + Double(characters) * secondsPerCharacter
        return min(maximumDuration, max(minimumDuration, scaled))
    }

    /// How long a toast scheduled for `base` seconds really stays up. Kept apart from
    /// `duration(for:detail:)` so callers that pass their own duration are covered too.
    static func displayTime(
        for base: TimeInterval,
        preference: MessageDurationPreference = AccessibilityDisplayPreferences.messageDuration
    ) -> TimeInterval {
        base * preference.multiplier
    }

    /// Whether a pointer event anywhere on screen should clear the toast.
    ///
    /// Scrolling is not a decision to dismiss a message: reading on in the document used to
    /// remove an error within a frame of it appearing. A click still clears a warning or an error,
    /// but only once it has been up long enough to read.
    static func pointerEventDismisses(
        isScroll: Bool,
        tone: Tone,
        visibleFor elapsed: TimeInterval,
        preference: MessageDurationPreference = AccessibilityDisplayPreferences.messageDuration
    ) -> Bool {
        if isScroll {
            return !tone.isImportant && preference == .standard
        }
        return !tone.isImportant || elapsed >= minimumDuration
    }

    /// Show `message` (with an optional quieter second line) near the menu bar.
    ///
    /// Pass `preempt: true` for a terminal failure. A live success toast otherwise keeps the
    /// failure queued for `minimumVisibleBeforeReplacement`, so a replace-and-copy that missed
    /// the clipboard still showed "applied" on CI (no activation notifications to dismiss the
    /// first toast) while the failure waited off-screen.
    ///
    /// Without a `tone`, the symbol decides; see `Tone.implied(bySymbol:)`. Name the tone when a
    /// refusal uses a neutral symbol, or a routine message uses a warning one.
    static func show(
        _ message: String,
        detail: String? = nil,
        symbol: String = "checkmark.circle.fill",
        tone: Tone? = nil,
        duration: TimeInterval? = nil,
        preempt: Bool = false,
        announce: Bool = true
    ) {
        let resolved = duration ?? self.duration(for: message, detail: detail)
        let tone: Tone = tone ?? Tone.implied(bySymbol: symbol)
        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                show(
                    message,
                    detail: detail,
                    symbol: symbol,
                    tone: tone,
                    duration: resolved,
                    preempt: preempt,
                    announce: announce
                )
            }
            return
        }

        showObserverForTesting?(message, detail, symbol, announce)

        let pending = Pending(
            message: message,
            detail: detail,
            symbol: symbol,
            tone: tone,
            duration: resolved,
            preempt: preempt,
            announce: announce
        )

        // Remembered here rather than in `present`, so a warning that a later toast pushes out of
        // the queue before it was ever drawn can still be read.
        if tone.isImportant {
            lastImportantToast = pending
        }

        if preempt {
            queue.removeAll()
            drainWorkItem?.cancel()
            drainWorkItem = nil
            present(pending)
            return
        }

        // A live toast that has not been up long enough to read yields to the next one only
        // after it has. Without this an operation reporting several outcomes showed the last.
        if let shownAt, panel != nil {
            let visible = Date().timeIntervalSince(shownAt)
            if visible < minimumVisibleBeforeReplacement {
                queue.append(pending)
                scheduleDrain(after: minimumVisibleBeforeReplacement - visible)
                return
            }
        }
        present(pending)
    }

    /// Presents `pending` immediately, replacing whatever is on screen.
    private static func present(_ pending: Pending) {
        assertMainThread()
        dismiss(drainingQueue: false)

        let message = pending.message
        let detail = pending.detail
        let symbol = pending.symbol
        let tone = pending.tone

        let snapshot = ThemeEngine.currentSnapshot
        let initialSize = NSSize(
            width: snapshot.scaled(baseWidth),
            height: snapshot.scaled(baseHeight)
        )
        let panel = NonActivatingPanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        DevTypeTheme.styleFloatingPanel(panel)
        // Above ordinary windows so it is visible over the app the user is heading back to, but
        // it never takes the click: `ignoresMouseEvents` keeps it out of the way entirely.
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let panelTitle = LocalizationManager.shared.s("ax.toast.panel.title")
        let spoken = spokenText(message, detail: detail)
        panel.setAccessibilityTitle(panelTitle)
        panel.setAccessibilityLabel(spoken.isEmpty ? panelTitle : spoken)

        let built = makeContent(
            message: message,
            detail: detail,
            symbol: symbol,
            tone: tone,
            snapshot: snapshot
        )
        panel.contentView = built.glass
        MainActor.assumeIsolated {
            let binding = ToastSizingBinding(
                panel: panel,
                glass: built.glass,
                subtitleLabel: built.subtitleLabel,
                widthConstraint: built.widthConstraint,
                minHeightConstraint: built.minHeightConstraint
            )
            self.sizingBinding = binding
            ThemeEngine.shared.register(binding)
        }
        WindowOrdering.logCaught(DTOrderFrontRegardlessCatchingException(panel), context: "Toast")
        // The only animation in the app that ignored Reduce Motion; every other animated
        // surface checks it.
        if DevTypeAccessibility.reduceMotion {
            panel.alphaValue = 1
        } else {
            panel.alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                panel.animator().alphaValue = 1
            }
        }

        self.panel = panel
        shownAt = Date()
        installDismissWatchers(tone: tone)

        // Announce at visual presentation time through `ExpansionFeedbackCoordinator` so queued
        // toasts stay silent until shown and preempted or dismissed queue items never speak.
        if pending.announce {
            ExpansionFeedbackCoordinator.shared.announceToast(
                message: message,
                detail: detail,
                tone: tone,
                preempt: pending.preempt,
                observers: snapshotAnnouncementObservers()
            )
        }

        // Timing out hands over to the next queued toast; only a *user* gesture drops the run.
        let work = DispatchWorkItem {
            dismiss(drainingQueue: false)
            if !queue.isEmpty { present(queue.removeFirst()) }
        }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + displayTime(for: pending.duration), execute: work)
    }

    /// Shows the next queued toast, if the current one has had its minimum time.
    private static func scheduleDrain(after delay: TimeInterval) {
        drainWorkItem?.cancel()
        let work = DispatchWorkItem {
            drainWorkItem = nil
            guard !queue.isEmpty else { return }
            present(queue.removeFirst())
        }
        drainWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay), execute: work)
    }

    static func dismiss() {
        dismiss(drainingQueue: true)
    }

    /// - Parameter drainingQueue: `false` while `present` swaps one toast for another, so the
    ///   queue is not restarted underneath it.
    private static func dismiss(drainingQueue: Bool) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { dismiss(drainingQueue: drainingQueue) }
            return
        }
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        shownAt = nil
        if drainingQueue {
            drainWorkItem?.cancel()
            drainWorkItem = nil
            // A user gesture (click, keystroke) dismisses the whole run rather than
            // stepping through a backlog they did not ask to read.
            queue.removeAll()
        }
        removeDismissWatchers()

        guard let panel else { return }
        self.panel = nil
        self.sizingBinding = nil
        if DevTypeAccessibility.reduceMotion {
            panel.close()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            panel.animator().alphaValue = 0
        } completionHandler: {
            panel.close()
        }
    }

    // MARK: - Content

    private static func makeContent(
        message: String,
        detail: String?,
        symbol: String,
        tone: Tone,
        snapshot: ThemeSnapshot
    ) -> (
        glass: GlassContainerView,
        subtitleLabel: NSTextField?,
        widthConstraint: NSLayoutConstraint,
        minHeightConstraint: NSLayoutConstraint
    ) {
        let toneColor = tone.accentColor
        let width = snapshot.scaled(baseWidth)
        let minHeight = snapshot.scaled(baseHeight)
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.card,
            tint: toneColor.withAlphaComponent(0.10),
            material: .popover,
            showsBorder: true
        )
        glass.frame = NSRect(x: 0, y: 0, width: width, height: minHeight)
        let root = glass.contentView

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.symbol(symbol, size: 18, weight: .semibold, color: toneColor)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.contentTintColor = toneColor
        icon.dtSetAccessibilityElement(false)

        let title = DevTypeTheme.makeLabel(
            clamped(message),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        title.translatesAutoresizingMaskIntoConstraints = false
        title.lineBreakMode = .byTruncatingTail
        // Truncate rather than demand room; see `messageLimit`. `lineBreakMode` alone does not do
        // it — the label still *asks* for its full intrinsic width, and the window grows to give it.
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [title])
        var subtitleLabel: NSTextField?
        if let detail, !detail.isEmpty {
            let subtitle = DevTypeTheme.makeLabel(
                detail,
                style: .caption2,
                color: DevTypeTheme.textSecondary
            )
            subtitle.translatesAutoresizingMaskIntoConstraints = false
            subtitle.lineBreakMode = .byWordWrapping
            subtitle.maximumNumberOfLines = 2
            subtitle.cell?.wraps = true
            subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            subtitle.preferredMaxLayoutWidth = max(120, width - 16 - 20 - 12 - 16)
            stack.addArrangedSubview(subtitle)
            subtitleLabel = subtitle
        }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(icon)
        root.addSubview(stack)
        let widthConstraint = glass.widthAnchor.constraint(equalToConstant: width)
        let minHeightConstraint = glass.heightAnchor.constraint(greaterThanOrEqualToConstant: minHeight)
        NSLayoutConstraint.activate([
            widthConstraint,
            minHeightConstraint,

            icon.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            icon.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),

            stack.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(greaterThanOrEqualTo: root.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -12),
            stack.centerYAnchor.constraint(equalTo: root.centerYAnchor)
        ])
        return (glass, subtitleLabel, widthConstraint, minHeightConstraint)
    }

    /// Character-counted, so a title ending in an emoji cannot be cut through its cluster.
    private static func clamped(_ text: String) -> String {
        text.count > messageLimit ? String(text.prefix(messageLimit)) + "…" : text
    }

    /// Repositions the active toast, if one is visible, so it stays stacked cleanly
    /// below `ActivityStatusHUDPanel` as the HUD appears, resizes, or hides.
    static func repositionIfVisible() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { repositionIfVisible() }
            return
        }
        guard let panel else { return }
        position(panel)
    }

    /// Computes the top-right origin for a toast of `size` inside `visibleFrame`,
    /// stacking `hudStackSpacing` points below `hudFrame` when present and clamping
    /// the Y origin to `visibleFrame.minY + 12`.
    static func targetOrigin(
        for size: NSSize,
        in visibleFrame: NSRect,
        below hudFrame: NSRect?
    ) -> NSPoint {
        let x = visibleFrame.maxX - size.width - 16
        let y: CGFloat
        if let hudFrame {
            y = max(visibleFrame.minY + 12, hudFrame.minY - size.height - hudStackSpacing)
        } else {
            y = visibleFrame.maxY - size.height - 12
        }
        return NSPoint(x: x, y: y)
    }

    /// Pins "the screen with the pointer" in tests, which otherwise depends on where the real
    /// mouse happens to be on a multi-display Mac.
    static var pointerLocationForTesting: NSPoint?

    private static func position(_ panel: NSPanel) {
        // Under the menu bar on the screen with the pointer — the toast follows the click that
        // caused it, which on a multi-display setup is not necessarily the main screen.
        let mouse = pointerLocationForTesting ?? NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else { return }
        let hudFrame: NSRect? = MainActor.assumeIsolated {
            ActivityStatusHUDPanel.visibleFrame(on: screen)
        }
        panel.setFrameOrigin(
            targetOrigin(for: panel.frame.size, in: screen.visibleFrame, below: hudFrame)
        )
    }

    // MARK: - Dismissal

    private static func installDismissWatchers(tone: Tone) {
        // The user doing anything at all is a better dismiss signal than the clock. Global
        // monitors observe without consuming, so the click that dismisses the toast still lands
        // in whatever app it was aimed at.
        //
        // Keyboard events are never delivered to *global* monitors (AppKit contract:
        // keyDown goes only to the app processing the event), so `.keyDown` is armed on
        // the local monitor alone — listing it globally was dead configuration that made
        // the advertised "keystroke anywhere" dismissal quietly untrue for other apps.
        let pointerEvents: NSEvent.EventTypeMask = [
            .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel
        ]
        let localEvents: NSEvent.EventTypeMask = pointerEvents.union(.keyDown)
        // Hopped to the next runloop turn rather than run inline: `dismiss()` removes these
        // very monitors, and tearing down an event monitor from inside its own callback is asking
        // the handler block to be released while it is still executing.
        if let global = NSEvent.addGlobalMonitorForEvents(matching: pointerEvents, handler: { event in
            guard shouldDismiss(for: event, tone: tone) else { return }
            DispatchQueue.main.async { dismiss() }
        }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: localEvents, handler: { event in
            guard shouldDismiss(for: event, tone: tone) else { return event }
            DispatchQueue.main.async { dismiss() }
            return event
        }) {
            monitors.append(local)
        }
    }

    private static func shouldDismiss(for event: NSEvent, tone: Tone) -> Bool {
        if event.type == .keyDown { return true }
        return pointerEventDismisses(
            isScroll: event.type == .scrollWheel,
            tone: tone,
            visibleFor: shownAt.map { Date().timeIntervalSince($0) } ?? 0
        )
    }

    private static func removeDismissWatchers() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors.removeAll()
    }
}

/// A coordinator that speaks its own VoiceOver announcements and must stay coordinated with toast
/// speech: it can veto a toast announcement it has just spoken itself, and it hears about every
/// announced toast so it can suppress or defer its own duplicate. Register it with
/// `ToastPanel.addAnnouncementObserver(_:)`.
protocol ToastAnnouncementObserver: AnyObject {
    func shouldSuppressToastAnnouncement(_ spoken: String) -> Bool
    func noteToastAnnouncement(_ spoken: String)
}
