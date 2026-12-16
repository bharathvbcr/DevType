import AppKit
import DevTypeSafety
import ExpanderEngine

/// Compact, non-activating floating companion panel shown beside macOS System Settings
/// when the user opens Accessibility or Input Monitoring settings from Setup or Recovery.
///
/// Stays visible above System Settings without stealing keyboard focus, provides a draggable
/// `DevType.app` icon carrying `Bundle.main.bundleURL`, polls live permission status, and
/// auto-dismisses once the target permission turns granted.
@MainActor
final class PermissionDragCompanionController: ThemeReactive {
    static let panelWidth: CGFloat = 300
    static let minimumPanelHeight: CGFloat = 296
    static let defaultPollInterval: TimeInterval = 1.0
    static let defaultAutoDismissDelay: TimeInterval = 1.2

    typealias BundleState = BundleInstallState

    private final class CompanionPanel: NSPanel {
        var cancelHandler: (() -> Void)?

        // On-demand key focus (with `.nonactivatingPanel` + `becomesKeyOnlyIfNeeded = true`):
        // System Settings stays active on initial show and during pointer drags, while keyboard
        // and VoiceOver users can focus controls and dismiss with Escape.
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }

        override func cancelOperation(_ sender: Any?) {
            if let cancelHandler {
                cancelHandler()
                return
            }
            super.cancelOperation(sender)
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if ModalSheetKeyboardPolicy.isCancelKeyEquivalent(event) {
                cancelOperation(self)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    private let probe: () -> PermissionSnapshot
    private let isPackagedProvider: () -> Bool
    private let bundleURLProvider: () -> URL
    private let revealInFinder: (URL) -> Void
    private let copyPath: (URL) -> Void
    private let pollInterval: TimeInterval
    private let autoDismissDelay: TimeInterval
    private let loc: LocalizationManager
    private let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private let visibleFrameProvider: () -> NSRect?
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    var onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)?
    var onDismissed: (() -> Void)?

    private var panel: NSPanel?
    private var glassContainer: GlassContainerView?
    /// Holds the content at the scaled, screen-clamped width. Without it the borderless
    /// panel settles at its content's compressed fitting width (the title yields), not at
    /// the width `resizeAndPosition` asked for.
    private var glassWidthConstraint: NSLayoutConstraint?
    private var rootStack: NSStackView?
    private var headerIconBadge: IconBadgeView?
    private var titleLabel: NSTextField?
    private var closeButton: NSButton?
    private var draggableView: DraggableAppBundleView?
    private var instructionLabel: NSTextField?
    private var statusPill: PillBadgeView?
    private var revealButton: CapsuleButton?
    private var copyPathButton: CapsuleButton?
    private var copyFeedbackWorkItem: DispatchWorkItem?

    private var targetKind: PermissionKind?
    private var isGranted = false
    private var bundleState: BundleState = .installedAtPreferredPath
    private var pinnedScreen: NSScreen?
    private var pinnedVisibleFrame: NSRect?
    private var pollTimer: Timer?
    private var autoDismissWorkItem: DispatchWorkItem?

    private var isDraggingAllowed: Bool {
        bundleState == .installedAtPreferredPath && !isGranted
    }

    /// A user-requested copy of the app's path: it goes through the broker like every other
    /// user-clipboard write, so the write is checked and recoverable rather than a raw
    /// `clearContents` on the general pasteboard.
    private static func defaultCopyPath(_ url: URL) {
        _ = PasteboardBroker.shared.writeUserClipboardString(url.path)
    }

    private static func defaultVisibleFrame() -> NSRect? {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
        return screen?.visibleFrame
    }

    init(
        probe: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        isPackagedProvider: @escaping () -> Bool = { ProcessIdentity.shared.isPackaged },
        bundleURLProvider: @escaping () -> URL = { Bundle.main.bundleURL },
        revealInFinder: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        copyPath: @escaping (URL) -> Void = PermissionDragCompanionController.defaultCopyPath,
        pollInterval: TimeInterval = defaultPollInterval,
        autoDismissDelay: TimeInterval = defaultAutoDismissDelay,
        loc: LocalizationManager = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        visibleFrameProvider: @escaping () -> NSRect? = PermissionDragCompanionController.defaultVisibleFrame,
        onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)? = nil
    ) {
        self.probe = probe
        self.isPackagedProvider = isPackagedProvider
        self.bundleURLProvider = bundleURLProvider
        self.revealInFinder = revealInFinder
        self.copyPath = copyPath
        self.pollInterval = pollInterval
        self.autoDismissDelay = autoDismissDelay
        self.loc = loc
        self.announcementCoordinator = announcementCoordinator
        self.visibleFrameProvider = visibleFrameProvider
        self.onPermissionGranted = onPermissionGranted
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        guard let activePanel = panel else { return }
        resizeAndPosition(activePanel, snapshot: snapshot)
    }

    deinit {
        pollTimer?.invalidate()
        autoDismissWorkItem?.cancel()
        copyFeedbackWorkItem?.cancel()
    }

    /// Classifies the running bundle into an installed `.app` under `/Applications` or
    /// `~/Applications` (including subfolders), a packaged `.app` running from another path
    /// (DMG, Downloads, `.build`, etc.), or an unpackaged binary.
    static func classifyBundleState(isPackaged: Bool, bundlePath: String) -> BundleInstallState {
        ProcessIdentity.classifyBundleInstallState(
            isPackaged: isPackaged,
            bundlePath: bundlePath
        )
    }

    /// True only for Accessibility or Input Monitoring when that permission is still missing.
    static func isEligible(kind: PermissionKind, snapshot: PermissionSnapshot) -> Bool {
        switch kind {
        case .accessibility:
            return !snapshot.canUseAX
        case .inputMonitoring:
            return !snapshot.canListenTap
        case .postEvent, .microphone, .speechRecognition:
            return false
        }
    }

    static func isGranted(kind: PermissionKind, snapshot: PermissionSnapshot) -> Bool {
        switch kind {
        case .accessibility:
            return snapshot.canUseAX
        case .inputMonitoring:
            return snapshot.canListenTap
        case .postEvent:
            return snapshot.canPostEvents
        case .microphone, .speechRecognition:
            return false
        }
    }

    /// Anchors the panel along the right edge of `visibleFrame` while clamping safely
    /// within the screen bounds on compact displays.
    static func frameOrigin(panelSize: NSSize, visibleFrame: NSRect) -> NSPoint {
        let horizontalMargin: CGFloat = 24
        let edgePadding: CGFloat = 12

        let preferredX = visibleFrame.maxX - panelSize.width - horizontalMargin
        let minX = visibleFrame.minX + edgePadding
        let maxX = max(minX, visibleFrame.maxX - panelSize.width - edgePadding)
        let clampedX = min(max(preferredX, minX), maxX)

        let topOffset = min(110, max(24, (visibleFrame.height - panelSize.height) * 0.2))
        let preferredY = visibleFrame.maxY - panelSize.height - topOffset
        let minY = visibleFrame.minY + edgePadding
        let maxY = max(minY, visibleFrame.maxY - panelSize.height - edgePadding)
        let clampedY = min(max(preferredY, minY), maxY)

        return NSPoint(x: clampedX.rounded(), y: clampedY.rounded())
    }

    var isVisible: Bool {
        panel != nil
    }

    /// Presents (or updates) the floating companion for `kind` when eligible.
    func show(for kind: PermissionKind, anchorScreen: NSScreen? = nil) {
        let snapshot = probe()
        guard Self.isEligible(kind: kind, snapshot: snapshot) else {
            dismiss()
            return
        }

        cancelAutoDismiss()
        cancelCopyFeedback()
        targetKind = kind
        isGranted = false
        bundleState = Self.classifyBundleState(
            isPackaged: isPackagedProvider(),
            bundlePath: bundleURLProvider().path
        )
        if let anchorScreen {
            pinnedScreen = anchorScreen
            pinnedVisibleFrame = anchorScreen.visibleFrame
        } else if pinnedScreen == nil, pinnedVisibleFrame == nil {
            pinnedVisibleFrame = visibleFrameProvider()
        }

        let activePanel = ensurePanel()
        draggableView?.isDraggingEnabled = isDraggingAllowed
        applyCopyAndState()
        resizeAndPosition(activePanel)

        WindowOrdering.logCaught(
            DTOrderFrontRegardlessCatchingException(activePanel),
            context: "PermissionDragCompanion"
        )
        startPolling()

        if let title = titleLabel?.stringValue, !title.isEmpty {
            announcementCoordinator.announceImmediate(title)
        }
    }

    /// Hides the floating companion and stops live polling without affecting parent windows.
    func dismiss() {
        stopPolling()
        cancelAutoDismiss()
        cancelCopyFeedback()
        announcementCoordinator.reset(clearHistory: true)
        targetKind = nil
        isGranted = false
        pinnedScreen = nil
        pinnedVisibleFrame = nil

        guard let activePanel = panel else { return }
        panel = nil
        glassContainer = nil
        glassWidthConstraint = nil
        rootStack = nil
        headerIconBadge = nil
        titleLabel = nil
        closeButton = nil
        draggableView = nil
        instructionLabel = nil
        statusPill = nil
        revealButton = nil
        copyPathButton = nil
        activePanel.close()
        onDismissed?()
    }

    /// Re-renders visible copy when the app language changes.
    func refreshLocalization() {
        guard let activePanel = panel else { return }
        applyCopyAndState()
        resizeAndPosition(activePanel)
    }

    /// Transitions an active companion panel to the granted confirmation state and schedules
    /// auto-dismiss without cancelling the green confirmation or VoiceOver announcement.
    @discardableResult
    func completeGrant(
        for kind: PermissionKind,
        snapshot: PermissionSnapshot,
        notifyGrantObserver: Bool = false
    ) -> Bool {
        guard panel != nil, targetKind == kind, !isGranted else { return false }
        guard Self.isGranted(kind: kind, snapshot: snapshot) else { return false }

        isGranted = true
        stopPolling()
        applyCopyAndState()
        if let activePanel = panel {
            resizeAndPosition(activePanel)
        }
        announcementCoordinator.announceImmediate(grantedStatusText(for: kind))
        if notifyGrantObserver {
            onPermissionGranted?(kind, snapshot)
        }
        scheduleAutoDismiss()
        return true
    }

    /// Polls `PermissionProbe` once and transitions to granted + auto-dismiss when allowed.
    func pollPermissionsOnce() {
        guard panel != nil, let kind = targetKind, !isGranted else { return }
        let snapshot = probe()
        _ = completeGrant(for: kind, snapshot: snapshot, notifyGrantObserver: true)
    }

    // MARK: - Panel Construction

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }

        let created = CompanionPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: Self.panelWidth,
                height: Self.minimumPanelHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        DevTypeTheme.styleFloatingPanel(created)
        created.level = .floating
        created.becomesKeyOnlyIfNeeded = true
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        created.cancelHandler = { [weak self] in
            self?.dismiss()
        }
        created.setAccessibilityTitle(loc.s("permission.dragCompanion.ax.panel"))

        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.card,
            tint: DevTypeTheme.accent.withAlphaComponent(0.10),
            material: .popover,
            showsBorder: true
        )
        glass.frame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.minimumPanelHeight)
        buildContent(in: glass.contentView)
        created.contentView = glass
        let widthConstraint = glass.widthAnchor.constraint(equalToConstant: Self.panelWidth)
        widthConstraint.isActive = true
        glassWidthConstraint = widthConstraint

        panel = created
        glassContainer = glass
        return created
    }

    private func buildContent(in container: NSView) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        rootStack = stack

        // 1. Compact Header
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let badge = IconBadgeView(
            symbol: "accessibility",
            tint: DevTypeTheme.accent,
            size: 26,
            pointSize: 12
        )
        headerIconBadge = badge

        let title = DevTypeTheme.makeLabel(
            "",
            style: .subheadline,
            weight: .semibold,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        title.translatesAutoresizingMaskIntoConstraints = false
        title.maximumNumberOfLines = 2
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel = title

        let close = NSButton()
        close.translatesAutoresizingMaskIntoConstraints = false
        close.isBordered = false
        close.bezelStyle = .regularSquare
        close.title = ""
        close.image = DevTypeTheme.tintedSymbol(
            "xmark",
            size: 11,
            weight: .semibold,
            color: DevTypeTheme.textSecondary
        )
        close.imagePosition = .imageOnly
        close.target = self
        close.action = #selector(closeClicked)
        close.wantsLayer = true
        close.layer?.cornerRadius = 12
        close.setAccessibilityRole(.button)
        closeButton = close

        headerRow.addArrangedSubview(badge)
        headerRow.addArrangedSubview(title)
        headerRow.addArrangedSubview(close)

        // 2. Center Interactive Drag Zone
        let dragWell = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 12,
            masksToBounds: true,
            observesDisplayOptions: true
        )
        dragWell.translatesAutoresizingMaskIntoConstraints = false

        let draggable = DraggableAppBundleView(
            bundleURL: bundleURLProvider(),
            isDraggingEnabled: isDraggingAllowed
        )
        draggable.onActivate = { [weak self] url in
            self?.revealInFinder(url)
        }
        draggable.onCopyPath = { [weak self] _ in
            self?.copyAppPathClicked()
        }
        draggableView = draggable
        dragWell.addSubview(draggable)

        NSLayoutConstraint.activate([
            draggable.centerXAnchor.constraint(equalTo: dragWell.centerXAnchor),
            draggable.topAnchor.constraint(equalTo: dragWell.topAnchor, constant: 12),
            draggable.bottomAnchor.constraint(equalTo: dragWell.bottomAnchor, constant: -12),
            draggable.leadingAnchor.constraint(greaterThanOrEqualTo: dragWell.leadingAnchor, constant: 16),
            draggable.trailingAnchor.constraint(lessThanOrEqualTo: dragWell.trailingAnchor, constant: -16)
        ])

        // 3. Helper Copy
        let helper = DevTypeTheme.makeLabel(
            "",
            style: .footnote,
            weight: .regular,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        helper.translatesAutoresizingMaskIntoConstraints = false
        helper.alignment = .center
        helper.preferredMaxLayoutWidth = Self.panelWidth - 36
        helper.setContentCompressionResistancePriority(.required, for: .vertical)
        instructionLabel = helper

        // 4. Live Status Pill
        let pill = PillBadgeView(
            text: "",
            tint: DevTypeTheme.accent,
            showsDot: true,
            style: .caption2,
            weight: .medium,
            truncates: true
        )
        pill.maximumWidth = Self.panelWidth - 32
        statusPill = pill

        // 5. Bottom Reveal in Finder Action
        let reveal = CapsuleButton(
            title: loc.s("permission.dragCompanion.revealInFinder"),
            symbol: "folder",
            style: .secondary,
            target: self,
            action: #selector(revealInFinderClicked)
        )
        revealButton = reveal

        // 6. Copy App Path, for users who paste the path into the System Settings "+" sheet
        // (Shift-Command-G) instead of dragging.
        let copy = CapsuleButton(
            title: loc.s("permission.dragCompanion.copyAppPath"),
            symbol: "doc.on.doc",
            style: .secondary,
            target: self,
            action: #selector(copyAppPathClicked)
        )
        copyPathButton = copy

        stack.addArrangedSubview(headerRow)
        stack.addArrangedSubview(dragWell)
        stack.addArrangedSubview(helper)
        stack.addArrangedSubview(pill)
        stack.addArrangedSubview(reveal)
        stack.addArrangedSubview(copy)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -16),

            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            close.widthAnchor.constraint(equalToConstant: 24),
            close.heightAnchor.constraint(equalToConstant: 24),

            dragWell.widthAnchor.constraint(equalTo: stack.widthAnchor),
            helper.widthAnchor.constraint(equalTo: stack.widthAnchor),
            reveal.widthAnchor.constraint(equalTo: stack.widthAnchor),
            copy.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    // MARK: - Copy & State

    private func applyCopyAndState() {
        let kind = targetKind ?? .accessibility

        panel?.setAccessibilityTitle(loc.s("permission.dragCompanion.ax.panel"))
        titleLabel?.stringValue = titleText(for: kind)

        let closeTitle = loc.s("permission.dragCompanion.close")
        closeButton?.toolTip = closeTitle
        closeButton?.setAccessibilityLabel(closeTitle)

        let revealTitle = loc.s("permission.dragCompanion.revealInFinder")
        let copyPathTitle = loc.s("permission.dragCompanion.copyAppPath")
        revealButton?.title = revealTitle
        if copyFeedbackWorkItem == nil {
            copyPathButton?.title = copyPathTitle
        }

        let dragHelp: String
        switch bundleState {
        case .installedAtPreferredPath:
            dragHelp = loc.s("permission.dragCompanion.dragHelp")
        case .relocatedAppBundle:
            dragHelp = loc.s("permission.dragCompanion.relocated.dragHelp")
        case .unpackaged:
            dragHelp = loc.s("permission.dragCompanion.unpackaged.instruction")
        }
        draggableView?.isDraggingEnabled = isDraggingAllowed
        draggableView?.updateAccessibility(
            label: titleText(for: kind),
            help: dragHelp,
            revealActionTitle: revealTitle,
            copyPathActionTitle: copyPathTitle
        )
        updateKeyViewLoop()

        if isGranted {
            headerIconBadge?.setSymbol("checkmark", tint: DevTypeTheme.statusGreen)
            instructionLabel?.stringValue = loc.s("permission.dragCompanion.granted.instruction")
            statusPill?.update(text: grantedStatusText(for: kind), tint: DevTypeTheme.statusGreen)
        } else {
            switch bundleState {
            case .installedAtPreferredPath:
                headerIconBadge?.setSymbol(headerSymbol(for: kind), tint: DevTypeTheme.accent)
                instructionLabel?.stringValue = instructionText(for: kind)
                statusPill?.update(text: waitingStatusText(for: kind), tint: DevTypeTheme.accent)
            case .relocatedAppBundle:
                headerIconBadge?.setSymbol(headerSymbol(for: kind), tint: DevTypeTheme.statusOrange)
                instructionLabel?.stringValue = loc.s("permission.dragCompanion.relocated.instruction")
                statusPill?.update(
                    text: loc.s("permission.dragCompanion.status.relocated"),
                    tint: DevTypeTheme.statusOrange
                )
            case .unpackaged:
                headerIconBadge?.setSymbol(headerSymbol(for: kind), tint: DevTypeTheme.statusOrange)
                instructionLabel?.stringValue = loc.s("permission.dragCompanion.unpackaged.instruction")
                statusPill?.update(
                    text: loc.s("permission.dragCompanion.status.unpackaged"),
                    tint: DevTypeTheme.statusOrange
                )
            }
        }
    }

    private func headerSymbol(for kind: PermissionKind) -> String {
        switch kind {
        case .inputMonitoring:
            return "keyboard"
        default:
            return "accessibility"
        }
    }

    private func titleText(for kind: PermissionKind) -> String {
        switch kind {
        case .inputMonitoring:
            return loc.s("permission.dragCompanion.title.inputMonitoring")
        default:
            return loc.s("permission.dragCompanion.title.accessibility")
        }
    }

    private func instructionText(for kind: PermissionKind) -> String {
        switch kind {
        case .inputMonitoring:
            return loc.s("permission.dragCompanion.instruction.inputMonitoring")
        default:
            return loc.s("permission.dragCompanion.instruction.accessibility")
        }
    }

    private func waitingStatusText(for kind: PermissionKind) -> String {
        switch kind {
        case .inputMonitoring:
            return loc.s("permission.dragCompanion.status.waiting.inputMonitoring")
        default:
            return loc.s("permission.dragCompanion.status.waiting.accessibility")
        }
    }

    private func grantedStatusText(for kind: PermissionKind) -> String {
        switch kind {
        case .inputMonitoring:
            return loc.s("permission.dragCompanion.status.granted.inputMonitoring")
        default:
            return loc.s("permission.dragCompanion.status.granted.accessibility")
        }
    }

    private func updateKeyViewLoop() {
        let controls: [NSView] = [draggableView, revealButton, copyPathButton, closeButton].compactMap { $0 }
        let preferredInitial: NSView? = isDraggingAllowed
            ? draggableView
            : revealButton
        keyViewLoopCoordinator.update(
            sections: [controls],
            in: panel,
            preferredInitialFirstResponder: preferredInitial
        )
        if let panel,
           let draggableView,
           !draggableView.isDraggingEnabled,
           panel.firstResponder === draggableView {
            panel.makeFirstResponder(revealButton)
        }
    }

    private func resizeAndPosition(
        _ activePanel: NSPanel,
        snapshot explicitSnapshot: ThemeSnapshot? = nil
    ) {
        // A default argument is evaluated in a nonisolated context, so the main-actor
        // ThemeEngine snapshot is resolved here instead of in the parameter default.
        let snapshot = explicitSnapshot ?? ThemeEngine.shared.snapshot
        let visibleFrame: NSRect?
        if let pinnedScreen, NSScreen.screens.contains(where: { $0 === pinnedScreen }) {
            let currentFrame = pinnedScreen.visibleFrame
            pinnedVisibleFrame = currentFrame
            visibleFrame = currentFrame
        } else if let pinnedVisibleFrame {
            visibleFrame = pinnedVisibleFrame
        } else {
            let resolved = visibleFrameProvider()
            pinnedVisibleFrame = resolved
            visibleFrame = resolved
        }

        let scaledWidth = snapshot.scaled(Self.panelWidth)
        let horizontalInset: CGFloat = 24
        let targetWidth: CGFloat
        if let visibleFrame, visibleFrame.width > horizontalInset {
            targetWidth = min(scaledWidth, floor(visibleFrame.width - horizontalInset))
        } else {
            targetWidth = scaledWidth
        }

        glassWidthConstraint?.constant = targetWidth
        instructionLabel?.preferredMaxLayoutWidth = max(120, targetWidth - 36)
        statusPill?.maximumWidth = max(120, targetWidth - 32)
        glassContainer?.frame = NSRect(
            origin: .zero,
            size: NSSize(
                width: targetWidth,
                height: max(Self.minimumPanelHeight, glassContainer?.frame.height ?? Self.minimumPanelHeight)
            )
        )
        glassContainer?.layoutSubtreeIfNeeded()

        let contentHeight = rootStack?.fittingSize.height ?? Self.minimumPanelHeight
        var targetHeight = max(Self.minimumPanelHeight, ceil(contentHeight + 32))
        if let visibleFrame, visibleFrame.height > 24 {
            targetHeight = min(targetHeight, floor(visibleFrame.height - 24))
        }
        let targetSize = NSSize(width: targetWidth, height: targetHeight)
        glassContainer?.frame = NSRect(origin: .zero, size: targetSize)
        activePanel.setContentSize(targetSize)
        // Apply the width constraint now so a live text-size change lands in this pass rather
        // than on the next layout, and position from the size the panel actually settled at.
        activePanel.layoutIfNeeded()

        if let visibleFrame {
            let origin = Self.frameOrigin(panelSize: activePanel.frame.size, visibleFrame: visibleFrame)
            activePanel.setFrameOrigin(origin)
        }
    }

    // MARK: - Polling & Auto-Dismiss

    private func startPolling() {
        stopPolling()
        guard pollInterval > 0 else { return }
        let timer = Timer.scheduledTimer(
            withTimeInterval: pollInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollPermissionsOnce()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func scheduleAutoDismiss() {
        cancelAutoDismiss()
        if autoDismissDelay <= 0 {
            dismiss()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.dismiss()
            }
        }
        autoDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + autoDismissDelay, execute: work)
    }

    private func cancelCopyFeedback() {
        copyFeedbackWorkItem?.cancel()
        copyFeedbackWorkItem = nil
    }

    private func cancelAutoDismiss() {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
    }

    // MARK: - Actions

    @objc private func closeClicked() {
        dismiss()
    }

    @objc private func revealInFinderClicked() {
        revealInFinder(bundleURLProvider())
    }

    /// Copies the app's path, confirms it on the button for two seconds, and announces it, since
    /// the panel never takes focus and a screen-reader user would otherwise hear nothing.
    @objc private func copyAppPathClicked() {
        copyPath(bundleURLProvider())
        let copiedMessage = loc.s("permission.dragCompanion.copiedAppPath")
        copyPathButton?.title = copiedMessage
        announcementCoordinator.announceImmediate(copiedMessage)

        copyFeedbackWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.copyFeedbackWorkItem = nil
                self.copyPathButton?.title = self.loc.s("permission.dragCompanion.copyAppPath")
            }
        }
        copyFeedbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    // MARK: - Testing Hooks

    var panelForTesting: NSPanel? { panel }
    var draggableViewForTesting: DraggableAppBundleView? { draggableView }
    var closeButtonForTesting: NSButton? { closeButton }
    var revealButtonForTesting: NSButton? { revealButton }
    var copyPathButtonForTesting: NSButton? { copyPathButton }
    var titleTextForTesting: String { titleLabel?.stringValue ?? "" }
    var instructionTextForTesting: String { instructionLabel?.stringValue ?? "" }
    var statusTextForTesting: String { statusPill?.accessibilityValue() as? String ?? "" }
    var dragHelpForTesting: String { draggableView?.accessibilityHelp() ?? "" }
    var bundleStateForTesting: BundleState { bundleState }
    var isGrantedForTesting: Bool { isGranted }
    var keyViewLoopForTesting: [NSView] { keyViewLoopCoordinator.activeViews }
    var pinnedVisibleFrameForTesting: NSRect? { pinnedVisibleFrame }
}
