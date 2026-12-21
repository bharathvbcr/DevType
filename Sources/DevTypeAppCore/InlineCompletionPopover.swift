import AppKit
import Carbon
import ExpanderEngine

/// Pure keyboard-navigation and presentation state for `InlineCompletionPopover`.
///
/// Extracted from AppKit views so selection cycling, `Return`/`Tab` confirmation,
/// and `Escape` dismissal are unit-testable without launching a window.
struct InlineCompletionPopoverState: Equatable {
    enum Phase: Equatable {
        case loading
        case ready([String])
        case failed(String)
    }

    private(set) var phase: Phase = .loading
    private(set) var selectedIndex: Int = 0

    var candidates: [String] {
        if case .ready(let items) = phase { return items }
        return []
    }

    var selectedCandidate: String? {
        let items = candidates
        guard selectedIndex >= 0, selectedIndex < items.count else { return nil }
        return items[selectedIndex]
    }

    mutating func applyLoading() {
        phase = .loading
        selectedIndex = 0
    }

    mutating func applyCandidates(_ items: [String]) {
        let bounded = Array(items.prefix(InlineCompletionContext.maxCandidates))
        phase = .ready(bounded)
        selectedIndex = 0
    }

    mutating func applyFailure(_ message: String) {
        phase = .failed(message)
        selectedIndex = 0
    }

    @discardableResult
    mutating func moveSelection(delta: Int) -> Bool {
        let items = candidates
        guard !items.isEmpty else { return false }
        let count = items.count
        let next = ((selectedIndex + delta) % count + count) % count
        if next == selectedIndex { return false }
        selectedIndex = next
        return true
    }

    @discardableResult
    mutating func select(index: Int) -> Bool {
        let items = candidates
        guard index >= 0, index < items.count else { return false }
        selectedIndex = index
        return true
    }
}

/// Compact, keyboard-first floating popover for `.complete` inline continuations.
///
/// Replaces the 660×460 `AIPreviewPanel` for inline completion with a focused ~360pt
/// non-activating popover showing 1–3 grounded continuations. Supports `Up`/`Down`
/// selection, `Return`/`Tab` insert, and `Escape` dismiss without stealing focus from
/// the host app.
final class InlineCompletionPopover {
    private static var panel: FormKeyablePanel?
    private static var controller: InlineCompletionPopoverController?
    private static var activeSessionID: UUID?
    private static var inFlightHandle: AITransformDiscardHandle?
    private static var pendingOnCancel: (() -> Void)?

    static let defaultWidth: CGFloat = 360
    static let defaultHeight: CGFloat = 196

    static var isVisible: Bool {
        panel?.isVisible == true
    }

    static func present(
        caretPrefix: String,
        sourceApp: NSRunningApplication?,
        customInstructions: String?,
        loc: LocalizationManager = .shared,
        onInsert: @escaping (String, NSRunningApplication?) -> Void,
        onCancel: (() -> Void)? = nil
    ) {
        close(resumeMatching: true)
        pendingOnCancel = onCancel

        let title = loc.s("ai.complete.popover.title")
        let panel = InteractiveOverlayCoordinator.shared.makePanel(
            contentRect: NSRect(x: 0, y: 0, width: defaultWidth, height: defaultHeight),
            keyboardPolicy: .aiActionPalette,
            title: title,
            accessibilityLabel: title
        )

        var presentedSessionID: UUID?
        var capturedSourceApp = sourceApp

        let controller = InlineCompletionPopoverController(
            caretPrefix: caretPrefix,
            loc: loc,
            onAccept: { chosen in
                let targetApp = capturedSourceApp
                let sessionID = presentedSessionID ?? activeSessionID
                inFlightHandle?.discard()
                clearLocalState()
                InteractiveOverlayCoordinator.shared.dismissAndRestoreFocus(
                    sessionID: sessionID,
                    kind: .inlineCompletion,
                    mode: .submit,
                    sourceApp: targetApp
                ) { outcome in
                    guard case .restored = outcome else { return }
                    onInsert(chosen, targetApp)
                }
            },
            onCancel: {
                let cancelCallback = pendingOnCancel
                let sessionID = presentedSessionID ?? activeSessionID
                let targetApp = capturedSourceApp
                inFlightHandle?.discard()
                clearLocalState()
                InteractiveOverlayCoordinator.shared.dismissAndRestoreFocus(
                    sessionID: sessionID,
                    kind: .inlineCompletion,
                    mode: .cancel,
                    sourceApp: targetApp
                )
                cancelCallback?()
            }
        )

        panel.contentView = controller.view
        panel.submitHandler = { [weak controller] in
            controller?.acceptSelected()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }
        panel.moveSelectionHandler = { [weak controller] delta in
            controller?.moveSelection(delta: delta) ?? false
        }
        FloatingPanelChrome.positionNearTop(panel)

        self.panel = panel
        self.controller = controller

        let session = InteractiveOverlayCoordinator.shared.present(
            kind: .inlineCompletion,
            panel: panel,
            sourceApp: sourceApp,
            afterOrder: {
                controller.installTabMonitor()
                FloatingPanelChrome.animateIn(panel)
            },
            onOutsideDismiss: {
                dismissFromOutsideInteraction()
            },
            onSuperseded: {
                inFlightHandle?.discard()
                clearLocalState()
            },
            onWindowClosed: {
                inFlightHandle?.discard()
                clearLocalState()
            }
        )
        presentedSessionID = session.id
        capturedSourceApp = session.sourceApp ?? sourceApp
        if self.panel === panel {
            activeSessionID = session.id
        }

        let sessionToken = session.id
        let handle = AITransformRouter.shared.transformStreaming(
            kind: .complete,
            input: caretPrefix,
            customInstructions: customInstructions,
            onPartial: nil,
            completionQueue: .main
        ) { result in
            guard activeSessionID == sessionToken, let activeController = self.controller else {
                return
            }
            switch result {
            case .success(let raw):
                let candidates = InlineCompletionCandidates.parse(
                    raw,
                    caretPrefix: caretPrefix,
                    maxCandidates: InlineCompletionContext.maxCandidates
                )
                if candidates.isEmpty {
                    activeController.showFailure(loc.s("ai.complete.empty"))
                } else {
                    activeController.showCandidates(candidates)
                }
            case .failure(.discarded):
                break
            case .failure(let error):
                activeController.showFailure(loc.s(error.localizationKey))
            }
        }
        inFlightHandle = handle
    }

    static func close(resumeMatching: Bool = true) {
        let sessionID = activeSessionID
        inFlightHandle?.discard()
        clearLocalState()
        InteractiveOverlayCoordinator.shared.dismiss(
            sessionID: sessionID,
            kind: .inlineCompletion,
            resumeMatching: resumeMatching
        )
    }

    private static func dismissFromOutsideInteraction() {
        guard panel != nil else { return }
        let cancelCallback = pendingOnCancel
        close()
        cancelCallback?()
    }

    private static func clearLocalState() {
        controller?.removeTabMonitor()
        inFlightHandle = nil
        pendingOnCancel = nil
        activeSessionID = nil
        panel = nil
        controller = nil
    }
}

private final class InlineCompletionPopoverController: NSViewController {
    private let caretPrefix: String
    private let loc: LocalizationManager
    private let onAccept: (String) -> Void
    private let onCancel: () -> Void

    private var state = InlineCompletionPopoverState()
    private var tabMonitor: Any?

    private let headerLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .semibold,
        color: DevTypeTheme.textSecondary
    )
    private let statusLabel = DevTypeTheme.makeLabel(
        "",
        style: .footnote,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let spinner = NSProgressIndicator()
    private let rowsStack = NSStackView()
    private let footerLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        color: DevTypeTheme.textTertiary
    )

    private var rowViews: [InlineCompletionRowView] = []

    init(
        caretPrefix: String,
        loc: LocalizationManager,
        onAccept: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.caretPrefix = caretPrefix
        self.loc = loc
        self.onAccept = onAccept
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        removeTabMonitor()
    }

    override func loadView() {
        let root = ThemedSurfaceView(
            background: { DevTypeTheme.windowBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 12,
            masksToBounds: true
        )
        root.translatesAutoresizingMaskIntoConstraints = false
        view = root

        headerLabel.stringValue = loc.s("ai.complete.popover.title")
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.stringValue = loc.s("ai.complete.loading")
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        let loadingRow = NSStackView(views: [spinner, statusLabel])
        loadingRow.orientation = .horizontal
        loadingRow.alignment = .centerY
        loadingRow.spacing = 8
        loadingRow.translatesAutoresizingMaskIntoConstraints = false

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 4
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        let divider = HairlineView()
        divider.translatesAutoresizingMaskIntoConstraints = false

        footerLabel.stringValue = loc.s("ai.complete.footer")
        footerLabel.translatesAutoresizingMaskIntoConstraints = false

        let contentStack = NSStackView(views: [headerLabel, loadingRow, rowsStack, divider, footerLabel])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 8
        contentStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(contentStack)
        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            contentStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            contentStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            contentStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            rowsStack.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: contentStack.widthAnchor)
        ])

        renderState()
    }

    func installTabMonitor() {
        removeTabMonitor()
        tabMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == UInt16(kVK_Tab),
               event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
                self.acceptSelected()
                return nil
            }
            return event
        }
    }

    func removeTabMonitor() {
        if let monitor = tabMonitor {
            NSEvent.removeMonitor(monitor)
            tabMonitor = nil
        }
    }

    func showCandidates(_ candidates: [String]) {
        state.applyCandidates(candidates)
        renderState()
    }

    func showFailure(_ message: String) {
        state.applyFailure(message)
        renderState()
    }

    @discardableResult
    func moveSelection(delta: Int) -> Bool {
        guard state.moveSelection(delta: delta) else { return false }
        updateRowSelection()
        return true
    }

    func acceptSelected() {
        guard let chosen = state.selectedCandidate else { return }
        onAccept(chosen)
    }

    func cancelFromKeyboard() {
        onCancel()
    }

    private func renderState() {
        for subview in rowsStack.arrangedSubviews {
            rowsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        rowViews.removeAll()

        switch state.phase {
        case .loading:
            spinner.startAnimation(nil)
            statusLabel.isHidden = false
            statusLabel.textColor = DevTypeTheme.textSecondary
            statusLabel.stringValue = loc.s("ai.complete.loading")
            rowsStack.isHidden = true
        case .failed(let message):
            spinner.stopAnimation(nil)
            statusLabel.isHidden = false
            statusLabel.textColor = DevTypeTheme.accent
            statusLabel.stringValue = message
            rowsStack.isHidden = true
        case .ready(let candidates):
            spinner.stopAnimation(nil)
            statusLabel.isHidden = true
            rowsStack.isHidden = false
            for (index, candidate) in candidates.enumerated() {
                let row = InlineCompletionRowView(
                    index: index,
                    text: candidate,
                    onClick: { [weak self] tappedIndex in
                        guard let self, self.state.select(index: tappedIndex) else { return }
                        self.updateRowSelection()
                        self.acceptSelected()
                    }
                )
                rowsStack.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
                rowViews.append(row)
            }
            updateRowSelection()
        }
    }

    private func updateRowSelection() {
        for (index, row) in rowViews.enumerated() {
            row.setSelected(index == state.selectedIndex)
        }
    }
}

private final class InlineCompletionRowView: NSView {
    private let index: Int
    private let onClick: (Int) -> Void
    private let backgroundSurface: ThemedSurfaceView
    private let numberLabel: NSTextField
    private let textLabel: NSTextField

    init(index: Int, text: String, onClick: @escaping (Int) -> Void) {
        self.index = index
        self.onClick = onClick
        self.backgroundSurface = ThemedSurfaceView(
            background: { DevTypeTheme.subtleControlFill },
            cornerRadius: 7,
            masksToBounds: true
        )
        self.numberLabel = DevTypeTheme.makeLabel(
            "\(index + 1)",
            style: .micro,
            weight: .semibold,
            color: DevTypeTheme.textTertiary
        )
        self.textLabel = DevTypeTheme.makeLabel(
            text,
            style: .footnote,
            color: DevTypeTheme.textPrimary,
            wrapping: true
        )
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        backgroundSurface.translatesAutoresizingMaskIntoConstraints = false
        numberLabel.translatesAutoresizingMaskIntoConstraints = false
        textLabel.translatesAutoresizingMaskIntoConstraints = false
        textLabel.maximumNumberOfLines = 2
        textLabel.lineBreakMode = .byTruncatingTail

        addSubview(backgroundSurface)
        backgroundSurface.addSubview(numberLabel)
        backgroundSurface.addSubview(textLabel)

        NSLayoutConstraint.activate([
            backgroundSurface.topAnchor.constraint(equalTo: topAnchor),
            backgroundSurface.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundSurface.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundSurface.bottomAnchor.constraint(equalTo: bottomAnchor),
            numberLabel.leadingAnchor.constraint(equalTo: backgroundSurface.leadingAnchor, constant: 8),
            numberLabel.topAnchor.constraint(equalTo: backgroundSurface.topAnchor, constant: 7),
            numberLabel.widthAnchor.constraint(equalToConstant: 14),
            textLabel.leadingAnchor.constraint(equalTo: numberLabel.trailingAnchor, constant: 6),
            textLabel.trailingAnchor.constraint(equalTo: backgroundSurface.trailingAnchor, constant: -8),
            textLabel.topAnchor.constraint(equalTo: backgroundSurface.topAnchor, constant: 6),
            textLabel.bottomAnchor.constraint(equalTo: backgroundSurface.bottomAnchor, constant: -6)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSelected(_ selected: Bool) {
        backgroundSurface.backgroundColorProvider = {
            selected ? DevTypeTheme.starterChipSelectedFill : DevTypeTheme.subtleControlFill
        }
        numberLabel.textColor = selected
            ? DevTypeTheme.accent
            : DevTypeTheme.textTertiary
    }

    override func mouseDown(with event: NSEvent) {
        onClick(index)
    }
}
