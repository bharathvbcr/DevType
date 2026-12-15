import AppKit
import ExpanderEngine

/// Anchored, keyboard-first permission guide drawer hosted inside `PermissionOnboardingController`
/// and `PermissionRecoveryController` when the user opens Accessibility or Input Monitoring
/// settings.
///
/// Replaces the former non-activating floating panel with an inline drawer that participates in
/// the host window's closed key-view loop. Provides focusable Reveal in Finder and Copy App Path
/// actions, a focusable `DraggableAppBundleView` (for both keyboard activation and pointer drag),
/// live permission status polling, and automatic dismissal once the target permission is granted.
@MainActor
final class PermissionDragCompanionController {
    static let defaultPollInterval: TimeInterval = 1.0
    static let defaultAutoDismissDelay: TimeInterval = 1.2

    enum BundleState: Equatable {
        case installedAtPreferredPath
        case relocatedAppBundle
        case unpackaged
    }

    private let probe: () -> PermissionSnapshot
    private let isPackagedProvider: () -> Bool
    private let bundleURLProvider: () -> URL
    private let revealInFinder: (URL) -> Void
    private let copyAppPath: (URL) -> Void
    private let pollInterval: TimeInterval
    private let autoDismissDelay: TimeInterval
    private let loc: LocalizationManager
    private let announcementCoordinator: VoiceOverAnnouncementCoordinator
    var onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)?

    /// Anchored inline container view embedded by the host controller. Starts hidden.
    let drawerView: GlassCardView
    private let headerIconBadge: IconBadgeView
    private let titleLabel: NSTextField
    private let closeButton: NSButton
    private let draggableView: DraggableAppBundleView
    private let instructionLabel: NSTextField
    private let statusPill: PillBadgeView
    private let revealButton: CapsuleButton
    private let copyPathButton: CapsuleButton

    private var targetKind: PermissionKind?
    private var isGranted = false
    private var bundleState: BundleState = .installedAtPreferredPath
    private var pollTimer: Timer?
    private var autoDismissWorkItem: DispatchWorkItem?
    private var copyFeedbackWorkItem: DispatchWorkItem?

    private var isDraggingAllowed: Bool {
        bundleState == .installedAtPreferredPath && !isGranted
    }

    private static func defaultCopyPath(_ url: URL) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url.path, forType: .string)
    }

    init(
        probe: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        isPackagedProvider: @escaping () -> Bool = { ProcessIdentity.shared.isPackaged },
        bundleURLProvider: @escaping () -> URL = { Bundle.main.bundleURL },
        revealInFinder: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        copyAppPath: @escaping (URL) -> Void = PermissionDragCompanionController.defaultCopyPath,
        pollInterval: TimeInterval = defaultPollInterval,
        autoDismissDelay: TimeInterval = defaultAutoDismissDelay,
        loc: LocalizationManager = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        onPermissionGranted: ((PermissionKind, PermissionSnapshot) -> Void)? = nil
    ) {
        self.probe = probe
        self.isPackagedProvider = isPackagedProvider
        self.bundleURLProvider = bundleURLProvider
        self.revealInFinder = revealInFinder
        self.copyAppPath = copyAppPath
        self.pollInterval = pollInterval
        self.autoDismissDelay = autoDismissDelay
        self.loc = loc
        self.announcementCoordinator = announcementCoordinator
        self.onPermissionGranted = onPermissionGranted

        let initialBundleURL = bundleURLProvider()
        let initialBundleState = Self.classifyBundleState(
            isPackaged: isPackagedProvider(),
            bundlePath: initialBundleURL.path
        )
        self.bundleState = initialBundleState

        self.drawerView = GlassCardView(tint: DevTypeTheme.accent.withAlphaComponent(0.08))
        self.headerIconBadge = IconBadgeView(
            symbol: "accessibility",
            tint: DevTypeTheme.accent,
            size: 26,
            pointSize: 12
        )
        self.titleLabel = DevTypeTheme.makeLabel(
            "",
            style: .subheadline,
            weight: .semibold,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        self.closeButton = NSButton()
        self.draggableView = DraggableAppBundleView(
            bundleURL: initialBundleURL,
            isDraggingEnabled: initialBundleState == .installedAtPreferredPath
        )
        self.instructionLabel = DevTypeTheme.makeLabel(
            "",
            style: .footnote,
            weight: .regular,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        self.statusPill = PillBadgeView(
            text: "",
            tint: DevTypeTheme.accent,
            showsDot: true,
            style: .caption2,
            weight: .medium,
            truncates: true
        )
        self.revealButton = CapsuleButton(
            title: loc.s("permission.dragCompanion.revealInFinder"),
            symbol: "folder",
            style: .secondary
        )
        self.copyPathButton = CapsuleButton(
            title: loc.s("permission.dragCompanion.copyAppPath"),
            symbol: "doc.on.doc",
            style: .secondary
        )

        buildDrawer()
    }

    deinit {
        pollTimer?.invalidate()
        autoDismissWorkItem?.cancel()
        copyFeedbackWorkItem?.cancel()
    }

    /// Classifies the running bundle into canonical `/Applications/DevType.app`,
    /// a packaged `.app` running from another path (DMG, Downloads, `.build`, etc.),
    /// or an unpackaged binary.
    static func classifyBundleState(isPackaged: Bool, bundlePath: String) -> BundleState {
        guard isPackaged else { return .unpackaged }
        return ProcessIdentity.isInstalledAtPreferredPath(bundlePath: bundlePath)
            ? .installedAtPreferredPath
            : .relocatedAppBundle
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

    var isVisible: Bool {
        !drawerView.isHidden
    }

    /// Reveals (or updates) the anchored permission guide drawer for `kind` when eligible.
    func show(for kind: PermissionKind, anchorScreen: NSScreen? = nil) {
        _ = anchorScreen
        let snapshot = probe()
        guard Self.isEligible(kind: kind, snapshot: snapshot) else {
            dismiss()
            return
        }

        cancelAutoDismiss()
        copyFeedbackWorkItem?.cancel()
        copyFeedbackWorkItem = nil
        targetKind = kind
        isGranted = false
        bundleState = Self.classifyBundleState(
            isPackaged: isPackagedProvider(),
            bundlePath: bundleURLProvider().path
        )

        applyCopyAndState()
        drawerView.isHidden = false
        startPolling()

        if !titleLabel.stringValue.isEmpty {
            announcementCoordinator.announceImmediate(titleLabel.stringValue)
        }
    }

    /// Collapses the anchored drawer and stops live polling without affecting parent windows.
    func dismiss() {
        stopPolling()
        cancelAutoDismiss()
        copyFeedbackWorkItem?.cancel()
        copyFeedbackWorkItem = nil
        announcementCoordinator.reset(clearHistory: true)
        targetKind = nil
        isGranted = false

        titleLabel.stringValue = ""
        instructionLabel.stringValue = ""
        drawerView.isHidden = true
    }

    /// Re-renders visible copy when the app language changes.
    func refreshLocalization() {
        drawerView.setAccessibilityLabel(loc.s("permission.dragCompanion.ax.panel"))
        guard isVisible else { return }
        applyCopyAndState()
    }

    /// Polls `PermissionProbe` once and transitions to granted + auto-dismiss when allowed.
    func pollPermissionsOnce() {
        guard isVisible, let kind = targetKind, !isGranted else { return }
        let snapshot = probe()
        guard Self.isGranted(kind: kind, snapshot: snapshot) else { return }

        isGranted = true
        stopPolling()
        applyCopyAndState()
        announcementCoordinator.announceImmediate(grantedStatusText(for: kind))
        onPermissionGranted?(kind, snapshot)
        scheduleAutoDismiss()
    }

    // MARK: - Drawer Construction

    private func buildDrawer() {
        drawerView.translatesAutoresizingMaskIntoConstraints = false
        drawerView.isHidden = true
        drawerView.setAccessibilityRole(.group)
        drawerView.setAccessibilityLabel(loc.s("permission.dragCompanion.ax.panel"))

        let container = drawerView.contentView

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        // 1. Header row with icon, title, and focusable close button
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.maximumNumberOfLines = 2
        titleLabel.preferredMaxLayoutWidth = 380
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.isBordered = false
        closeButton.bezelStyle = .regularSquare
        closeButton.title = ""
        closeButton.image = DevTypeTheme.tintedSymbol(
            "xmark",
            size: 11,
            weight: .semibold,
            color: DevTypeTheme.textSecondary
        )
        closeButton.imagePosition = .imageOnly
        closeButton.target = self
        closeButton.action = #selector(closeClicked)
        closeButton.wantsLayer = true
        closeButton.layer?.cornerRadius = 12
        closeButton.setAccessibilityRole(.button)

        let headerRow = NSStackView(views: [headerIconBadge, titleLabel, closeButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // 2. Helper guidance copy + live status pill
        instructionLabel.translatesAutoresizingMaskIntoConstraints = false
        instructionLabel.preferredMaxLayoutWidth = 420
        instructionLabel.setContentCompressionResistancePriority(.required, for: .vertical)

        statusPill.maximumWidth = 420

        // 3. Keyboard-first actions (Reveal in Finder + Copy App Path) beside focusable drag tile
        revealButton.target = self
        revealButton.action = #selector(revealInFinderClicked)
        revealButton.controlSize = .small

        copyPathButton.target = self
        copyPathButton.action = #selector(copyAppPathClicked)
        copyPathButton.controlSize = .small

        let actionsStack = NSStackView(views: [revealButton, copyPathButton])
        actionsStack.orientation = .vertical
        actionsStack.alignment = .leading
        actionsStack.spacing = 8
        actionsStack.translatesAutoresizingMaskIntoConstraints = false

        let dragWell = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 12,
            masksToBounds: true,
            observesDisplayOptions: true
        )
        dragWell.translatesAutoresizingMaskIntoConstraints = false
        draggableView.onActivate = { [weak self] url in
            self?.revealInFinder(url)
        }
        draggableView.onCopyPath = { [weak self] _ in
            self?.copyAppPathClicked()
        }
        dragWell.addSubview(draggableView)

        NSLayoutConstraint.activate([
            draggableView.topAnchor.constraint(equalTo: dragWell.topAnchor, constant: 8),
            draggableView.bottomAnchor.constraint(equalTo: dragWell.bottomAnchor, constant: -8),
            draggableView.leadingAnchor.constraint(equalTo: dragWell.leadingAnchor, constant: 10),
            draggableView.trailingAnchor.constraint(equalTo: dragWell.trailingAnchor, constant: -10)
        ])

        let controlsRow = NSStackView(views: [actionsStack, dragWell])
        controlsRow.orientation = .horizontal
        controlsRow.alignment = .centerY
        controlsRow.spacing = 12
        controlsRow.translatesAutoresizingMaskIntoConstraints = false

        stack.addArrangedSubview(headerRow)
        stack.addArrangedSubview(instructionLabel)
        stack.addArrangedSubview(statusPill)
        stack.addArrangedSubview(controlsRow)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),

            headerRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 24),
            closeButton.heightAnchor.constraint(equalToConstant: 24),

            instructionLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            controlsRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            revealButton.widthAnchor.constraint(equalTo: actionsStack.widthAnchor),
            copyPathButton.widthAnchor.constraint(equalTo: actionsStack.widthAnchor)
        ])
    }

    // MARK: - Copy & State

    private func applyCopyAndState() {
        let kind = targetKind ?? .accessibility

        drawerView.setAccessibilityLabel(loc.s("permission.dragCompanion.ax.panel"))
        titleLabel.stringValue = titleText(for: kind)

        let closeTitle = loc.s("permission.dragCompanion.close")
        closeButton.toolTip = closeTitle
        closeButton.setAccessibilityLabel(closeTitle)

        let revealTitle = loc.s("permission.dragCompanion.revealInFinder")
        let copyPathTitle = loc.s("permission.dragCompanion.copyAppPath")
        revealButton.title = revealTitle
        copyPathButton.title = copyPathTitle

        let dragHelp: String
        switch bundleState {
        case .installedAtPreferredPath:
            dragHelp = loc.s("permission.dragCompanion.dragHelp")
        case .relocatedAppBundle:
            dragHelp = loc.s("permission.dragCompanion.relocated.dragHelp")
        case .unpackaged:
            dragHelp = loc.s("permission.dragCompanion.unpackaged.instruction")
        }
        draggableView.isDraggingEnabled = isDraggingAllowed
        draggableView.updateAccessibility(
            label: titleText(for: kind),
            help: dragHelp,
            revealActionTitle: revealTitle,
            copyPathActionTitle: copyPathTitle
        )

        if isGranted {
            headerIconBadge.setSymbol("checkmark", tint: DevTypeTheme.statusGreen)
            instructionLabel.stringValue = loc.s("permission.dragCompanion.granted.instruction")
            statusPill.update(text: grantedStatusText(for: kind), tint: DevTypeTheme.statusGreen)
        } else {
            switch bundleState {
            case .installedAtPreferredPath:
                headerIconBadge.setSymbol(headerSymbol(for: kind), tint: DevTypeTheme.accent)
                instructionLabel.stringValue = instructionText(for: kind)
                statusPill.update(text: waitingStatusText(for: kind), tint: DevTypeTheme.accent)
            case .relocatedAppBundle:
                headerIconBadge.setSymbol(headerSymbol(for: kind), tint: DevTypeTheme.statusOrange)
                instructionLabel.stringValue = loc.s("permission.dragCompanion.relocated.instruction")
                statusPill.update(
                    text: loc.s("permission.dragCompanion.status.relocated"),
                    tint: DevTypeTheme.statusOrange
                )
            case .unpackaged:
                headerIconBadge.setSymbol(headerSymbol(for: kind), tint: DevTypeTheme.statusOrange)
                instructionLabel.stringValue = loc.s("permission.dragCompanion.unpackaged.instruction")
                statusPill.update(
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

    @objc private func copyAppPathClicked() {
        copyAppPath(bundleURLProvider())
        let copiedMessage = loc.s("permission.dragCompanion.copiedAppPath")
        copyPathButton.title = copiedMessage
        announcementCoordinator.announceImmediate(copiedMessage)

        copyFeedbackWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.copyPathButton.title = self.loc.s("permission.dragCompanion.copyAppPath")
            }
        }
        copyFeedbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    // MARK: - Testing Hooks

    var drawerViewForTesting: NSView { drawerView }
    var draggableViewForTesting: DraggableAppBundleView { draggableView }
    var closeButtonForTesting: NSButton { closeButton }
    var revealButtonForTesting: CapsuleButton { revealButton }
    var copyPathButtonForTesting: CapsuleButton { copyPathButton }
    var titleTextForTesting: String { titleLabel.stringValue }
    var instructionTextForTesting: String { instructionLabel.stringValue }
    var statusTextForTesting: String { statusPill.accessibilityValue() as? String ?? "" }
    var dragHelpForTesting: String { draggableView.accessibilityHelp() ?? "" }
    var bundleStateForTesting: BundleState { bundleState }
    var isGrantedForTesting: Bool { isGranted }
}
