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
final class PermissionDragCompanionController {
    static let panelWidth: CGFloat = 300
    static let minimumPanelHeight: CGFloat = 296
    static let defaultPollInterval: TimeInterval = 1.0
    static let defaultAutoDismissDelay: TimeInterval = 1.2

    private final class CompanionPanel: NSPanel {
        // Never key, never main: System Settings must keep keyboard focus.
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private enum RelocationError: Equatable {
        case destinationAlreadyExists
        case destinationNotWritable
        case copyFailed
        case relaunchFailed
    }

    private let probe: () -> PermissionSnapshot
    private let isPackagedProvider: () -> Bool
    private let bundleURLProvider: () -> URL
    private let isInstalledAtPreferredPathProvider: (URL) -> Bool
    private let revealInFinder: (URL) -> Void
    private let installToApplications: (URL) -> AppBundleInstallResult
    private let pollInterval: TimeInterval
    private let autoDismissDelay: TimeInterval
    private let loc: LocalizationManager

    private var panel: NSPanel?
    private var glassContainer: GlassContainerView?
    private var rootStack: NSStackView?
    private var headerIconBadge: IconBadgeView?
    private var titleLabel: NSTextField?
    private var closeButton: NSButton?
    private var draggableView: DraggableAppBundleView?
    private var locationPill: PillBadgeView?
    private var instructionLabel: NSTextField?
    private var statusPill: PillBadgeView?
    private var relocationErrorLabel: NSTextField?
    private var moveToApplicationsButton: CapsuleButton?
    private var revealButton: CapsuleButton?

    private var targetKind: PermissionKind?
    private var isGranted = false
    private var isPackaged = true
    private var isInstalledAtPreferredPath = true
    private var relocationError: RelocationError?
    private var pollTimer: Timer?
    private var autoDismissWorkItem: DispatchWorkItem?

    init(
        probe: @escaping () -> PermissionSnapshot = { PermissionProbe().snapshot() },
        isPackagedProvider: @escaping () -> Bool = { ProcessIdentity.shared.isPackaged },
        bundleURLProvider: @escaping () -> URL = { Bundle.main.bundleURL },
        isInstalledAtPreferredPathProvider: @escaping (URL) -> Bool = {
            ProcessIdentity.isInstalledAtPreferredPath(bundlePath: $0.path)
        },
        revealInFinder: @escaping (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        installToApplications: @escaping (URL) -> AppBundleInstallResult = {
            AppBundleInstaller.installAndRelaunch(sourceBundleURL: $0)
        },
        pollInterval: TimeInterval = defaultPollInterval,
        autoDismissDelay: TimeInterval = defaultAutoDismissDelay,
        loc: LocalizationManager = .shared
    ) {
        self.probe = probe
        self.isPackagedProvider = isPackagedProvider
        self.bundleURLProvider = bundleURLProvider
        self.isInstalledAtPreferredPathProvider = isInstalledAtPreferredPathProvider
        self.revealInFinder = revealInFinder
        self.installToApplications = installToApplications
        self.pollInterval = pollInterval
        self.autoDismissDelay = autoDismissDelay
        self.loc = loc
    }

    deinit {
        pollTimer?.invalidate()
        autoDismissWorkItem?.cancel()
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
    func show(for kind: PermissionKind) {
        let snapshot = probe()
        guard Self.isEligible(kind: kind, snapshot: snapshot) else {
            dismiss()
            return
        }

        cancelAutoDismiss()
        targetKind = kind
        isGranted = false
        relocationError = nil
        let bundleURL = bundleURLProvider()
        isPackaged = isPackagedProvider()
        isInstalledAtPreferredPath = isPackaged && isInstalledAtPreferredPathProvider(bundleURL)

        let activePanel = ensurePanel()
        draggableView?.isDraggingEnabled = isPackaged && isInstalledAtPreferredPath
        applyCopyAndState()
        resizeAndPosition(activePanel)

        WindowOrdering.logCaught(
            DTOrderFrontRegardlessCatchingException(activePanel),
            context: "PermissionDragCompanion"
        )
        startPolling()

        if let title = titleLabel?.stringValue, !title.isEmpty {
            DevTypeAccessibility.announce(title)
        }
    }

    /// Hides the floating companion and stops live polling without affecting parent windows.
    func dismiss() {
        stopPolling()
        cancelAutoDismiss()
        targetKind = nil
        isGranted = false
        isInstalledAtPreferredPath = true
        relocationError = nil

        guard let activePanel = panel else { return }
        panel = nil
        glassContainer = nil
        rootStack = nil
        headerIconBadge = nil
        titleLabel = nil
        closeButton = nil
        draggableView = nil
        locationPill = nil
        instructionLabel = nil
        statusPill = nil
        relocationErrorLabel = nil
        moveToApplicationsButton = nil
        revealButton = nil
        activePanel.close()
    }

    /// Re-renders visible copy when the app language changes.
    func refreshLocalization() {
        guard let activePanel = panel else { return }
        applyCopyAndState()
        resizeAndPosition(activePanel)
    }

    /// Polls `PermissionProbe` once and transitions to granted + auto-dismiss when allowed.
    func pollPermissionsOnce() {
        guard panel != nil, let kind = targetKind, !isGranted else { return }
        let snapshot = probe()
        guard Self.isGranted(kind: kind, snapshot: snapshot) else { return }

        isGranted = true
        stopPolling()
        applyCopyAndState()
        if let activePanel = panel {
            resizeAndPosition(activePanel)
        }
        DevTypeAccessibility.announce(grantedStatusText(for: kind))
        scheduleAutoDismiss()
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
        created.hidesOnDeactivate = false
        created.isReleasedWhenClosed = false
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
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

        let dragWellStack = NSStackView()
        dragWellStack.orientation = .vertical
        dragWellStack.alignment = .centerX
        dragWellStack.spacing = 8
        dragWellStack.translatesAutoresizingMaskIntoConstraints = false
        dragWell.addSubview(dragWellStack)

        let draggable = DraggableAppBundleView(
            bundleURL: bundleURLProvider(),
            isDraggingEnabled: isPackaged && isInstalledAtPreferredPath
        )
        draggableView = draggable

        let location = PillBadgeView(
            text: "",
            tint: DevTypeTheme.textSecondary,
            showsDot: false,
            style: .caption2,
            weight: .medium,
            family: .monospaced,
            truncates: true
        )
        location.maximumWidth = Self.panelWidth - 64
        location.isHidden = true
        locationPill = location

        dragWellStack.addArrangedSubview(draggable)
        dragWellStack.addArrangedSubview(location)

        NSLayoutConstraint.activate([
            dragWellStack.centerXAnchor.constraint(equalTo: dragWell.centerXAnchor),
            dragWellStack.topAnchor.constraint(equalTo: dragWell.topAnchor, constant: 12),
            dragWellStack.bottomAnchor.constraint(equalTo: dragWell.bottomAnchor, constant: -12),
            dragWellStack.leadingAnchor.constraint(greaterThanOrEqualTo: dragWell.leadingAnchor, constant: 16),
            dragWellStack.trailingAnchor.constraint(lessThanOrEqualTo: dragWell.trailingAnchor, constant: -16)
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

        // 5. Inline Relocation Error Notice (shown only when copy/relaunch fails closed)
        let errorNotice = DevTypeTheme.makeLabel(
            "",
            style: .footnote,
            weight: .medium,
            color: DevTypeTheme.redBright,
            wrapping: true
        )
        errorNotice.translatesAutoresizingMaskIntoConstraints = false
        errorNotice.alignment = .center
        errorNotice.preferredMaxLayoutWidth = Self.panelWidth - 36
        errorNotice.setContentCompressionResistancePriority(.required, for: .vertical)
        errorNotice.isHidden = true
        relocationErrorLabel = errorNotice

        // 6. Primary Move to /Applications & Relaunch Action (packaged outside /Applications only)
        let moveButton = CapsuleButton(
            title: loc.s("permission.dragCompanion.moveToApplications"),
            symbol: "folder.badge.plus",
            style: .primary,
            target: self,
            action: #selector(moveToApplicationsClicked)
        )
        moveButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        moveButton.isHidden = true
        moveToApplicationsButton = moveButton

        // 7. Secondary Reveal in Finder Action
        let reveal = CapsuleButton(
            title: loc.s("permission.dragCompanion.revealInFinder"),
            symbol: "folder",
            style: .secondary,
            target: self,
            action: #selector(revealInFinderClicked)
        )
        revealButton = reveal

        stack.addArrangedSubview(headerRow)
        stack.addArrangedSubview(dragWell)
        stack.addArrangedSubview(helper)
        stack.addArrangedSubview(pill)
        stack.addArrangedSubview(errorNotice)
        stack.addArrangedSubview(moveButton)
        stack.addArrangedSubview(reveal)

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
            errorNotice.widthAnchor.constraint(equalTo: stack.widthAnchor),
            moveButton.widthAnchor.constraint(equalTo: stack.widthAnchor),
            reveal.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
    }

    // MARK: - Copy & State

    private var needsRelocation: Bool {
        isPackaged && !isInstalledAtPreferredPath
    }

    private func applyCopyAndState() {
        let kind = targetKind ?? .accessibility
        let bundleURL = bundleURLProvider()

        panel?.setAccessibilityTitle(loc.s("permission.dragCompanion.ax.panel"))
        titleLabel?.stringValue = titleText(for: kind)

        let closeTitle = loc.s("permission.dragCompanion.close")
        closeButton?.toolTip = closeTitle
        closeButton?.setAccessibilityLabel(closeTitle)

        moveToApplicationsButton?.title = loc.s("permission.dragCompanion.moveToApplications")
        revealButton?.title = loc.s("permission.dragCompanion.revealInFinder")

        let canDrag = isPackaged && isInstalledAtPreferredPath && !isGranted
        let dragHelp: String
        if !isPackaged {
            dragHelp = loc.s("permission.dragCompanion.unpackaged.instruction")
        } else if !isInstalledAtPreferredPath {
            dragHelp = loc.s("permission.dragCompanion.relocate.dragHelp")
        } else {
            dragHelp = loc.s("permission.dragCompanion.dragHelp")
        }
        draggableView?.isDraggingEnabled = canDrag
        draggableView?.updateAccessibility(label: titleText(for: kind), help: dragHelp)

        let showRelocationCard = needsRelocation && !isGranted
        locationPill?.isHidden = !showRelocationCard
        if showRelocationCard {
            locationPill?.update(
                text: AppBundleInstaller.displayPath(for: bundleURL),
                tint: DevTypeTheme.textSecondary
            )
        }
        moveToApplicationsButton?.isHidden = !showRelocationCard

        if let error = relocationError, showRelocationCard {
            relocationErrorLabel?.stringValue = relocationErrorText(for: error)
            relocationErrorLabel?.isHidden = false
        } else {
            relocationErrorLabel?.stringValue = ""
            relocationErrorLabel?.isHidden = true
        }

        if isGranted {
            headerIconBadge?.setSymbol("checkmark", tint: DevTypeTheme.statusGreen)
            instructionLabel?.stringValue = loc.s("permission.dragCompanion.granted.instruction")
            statusPill?.update(text: grantedStatusText(for: kind), tint: DevTypeTheme.statusGreen)
        } else if !isPackaged {
            headerIconBadge?.setSymbol(headerSymbol(for: kind), tint: DevTypeTheme.statusOrange)
            instructionLabel?.stringValue = loc.s("permission.dragCompanion.unpackaged.instruction")
            statusPill?.update(
                text: loc.s("permission.dragCompanion.status.unpackaged"),
                tint: DevTypeTheme.statusOrange
            )
        } else if !isInstalledAtPreferredPath {
            headerIconBadge?.setSymbol(headerSymbol(for: kind), tint: DevTypeTheme.statusOrange)
            instructionLabel?.stringValue = relocationInstructionText(for: kind)
            statusPill?.update(
                text: loc.s("permission.dragCompanion.status.moveToApplications"),
                tint: DevTypeTheme.statusOrange
            )
        } else {
            headerIconBadge?.setSymbol(headerSymbol(for: kind), tint: DevTypeTheme.accent)
            instructionLabel?.stringValue = instructionText(for: kind)
            statusPill?.update(text: waitingStatusText(for: kind), tint: DevTypeTheme.accent)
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

    private func relocationInstructionText(for kind: PermissionKind) -> String {
        switch kind {
        case .inputMonitoring:
            return loc.s("permission.dragCompanion.relocate.instruction.inputMonitoring")
        default:
            return loc.s("permission.dragCompanion.relocate.instruction.accessibility")
        }
    }

    private func relocationErrorText(for error: RelocationError) -> String {
        switch error {
        case .destinationAlreadyExists:
            return loc.s("permission.dragCompanion.relocate.error.alreadyExists")
        case .destinationNotWritable:
            return loc.s("permission.dragCompanion.relocate.error.notWritable")
        case .copyFailed:
            return loc.s("permission.dragCompanion.relocate.error.copyFailed")
        case .relaunchFailed:
            return loc.s("permission.dragCompanion.relocate.error.relaunchFailed")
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

    private func resizeAndPosition(_ activePanel: NSPanel) {
        glassContainer?.layoutSubtreeIfNeeded()
        let contentHeight = rootStack?.fittingSize.height ?? Self.minimumPanelHeight
        let targetHeight = max(Self.minimumPanelHeight, ceil(contentHeight + 32))
        let targetSize = NSSize(width: Self.panelWidth, height: targetHeight)
        glassContainer?.frame = NSRect(origin: .zero, size: targetSize)
        activePanel.setContentSize(targetSize)

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.main
        if let visibleFrame = screen?.visibleFrame {
            let origin = Self.frameOrigin(panelSize: targetSize, visibleFrame: visibleFrame)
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

    private func cancelAutoDismiss() {
        autoDismissWorkItem?.cancel()
        autoDismissWorkItem = nil
    }

    // MARK: - Actions

    @objc private func closeClicked() {
        dismiss()
    }

    @objc private func moveToApplicationsClicked() {
        let bundleURL = bundleURLProvider()
        switch installToApplications(bundleURL) {
        case .installedAndRelaunched, .alreadyAtDestination:
            relocationError = nil
            dismiss()
        case .destinationAlreadyExists:
            presentRelocationFailure(.destinationAlreadyExists, revealURL: bundleURL)
        case .destinationNotWritable:
            presentRelocationFailure(.destinationNotWritable, revealURL: bundleURL)
        case .copyFailed:
            presentRelocationFailure(.copyFailed, revealURL: bundleURL)
        case .relaunchFailed(let destinationURL):
            presentRelocationFailure(.relaunchFailed, revealURL: destinationURL)
        case .notPackagedAppBundle:
            isPackaged = false
            isInstalledAtPreferredPath = false
            relocationError = nil
            applyCopyAndState()
            if let activePanel = panel {
                resizeAndPosition(activePanel)
            }
            revealInFinder(bundleURL)
        }
    }

    private func presentRelocationFailure(_ error: RelocationError, revealURL: URL) {
        relocationError = error
        applyCopyAndState()
        if let activePanel = panel {
            resizeAndPosition(activePanel)
        }
        DevTypeAccessibility.announce(relocationErrorText(for: error))
        revealInFinder(revealURL)
    }

    @objc private func revealInFinderClicked() {
        revealInFinder(bundleURLProvider())
    }

    // MARK: - Testing Hooks

    var panelForTesting: NSPanel? { panel }
    var draggableViewForTesting: DraggableAppBundleView? { draggableView }
    var locationPillForTesting: PillBadgeView? { locationPill }
    var closeButtonForTesting: NSButton? { closeButton }
    var moveToApplicationsButtonForTesting: NSButton? { moveToApplicationsButton }
    var revealButtonForTesting: NSButton? { revealButton }
    var titleTextForTesting: String { titleLabel?.stringValue ?? "" }
    var locationTextForTesting: String { locationPill?.accessibilityValue() as? String ?? "" }
    var instructionTextForTesting: String { instructionLabel?.stringValue ?? "" }
    var statusTextForTesting: String { statusPill?.accessibilityValue() as? String ?? "" }
    var relocationErrorTextForTesting: String { relocationErrorLabel?.stringValue ?? "" }
    var isGrantedForTesting: Bool { isGranted }
}
