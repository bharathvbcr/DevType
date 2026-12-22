import AppKit
import ExpanderEngine

final class AISandboxKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Self-contained, always-editable AI Transform Sandbox sheet presented from Home.
///
/// Decouples on-device AI testing from `HomeViewController.scratchField` so users in
/// Limited Mode, Accessibility-only mode, paused state, or active listening state can
/// edit/paste custom text, run transforms via `AITransformFlow.presentFromSandbox`,
/// copy the result, and complete the Getting Started AI milestone with zero macOS
/// permissions required.
final class AISandboxSheet: NSViewController, NSTextViewDelegate {
    typealias SandboxTransformRunner = (
        _ input: String,
        _ aboveWindow: NSWindow?,
        _ onComplete: @escaping (String) -> Void,
        _ onCancel: @escaping () -> Void
    ) -> Void

    static let panelSize = NSSize(width: 600, height: 360)

    private static let presenter = ModalSheetPresenter(context: "AISandbox")
    private weak static var activeController: AISandboxSheet?

    static var isOpen: Bool { presenter.isOpen }
    static var activeControllerForTesting: AISandboxSheet? { activeController }
    var hasActiveTransformSessionForTesting: Bool { hasActiveTransformSession }
    var statusSymbolNameForTesting: String { aiReadiness.statusSymbolName }

    static func present(
        from hostWindow: NSWindow?,
        initialText: String,
        readinessText: String? = nil,
        isAIEnabled: Bool = true,
        aiReadiness: OnboardingReadinessSnapshot.AIReadiness? = nil,
        readinessCoordinator: OnboardingReadinessCoordinator? = nil,
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        clipboardWriter: @escaping (String) -> Bool = {
            PasteboardBroker.shared.writeUserClipboardString($0)
        },
        launchTransform: SandboxTransformRunner? = nil,
        onOpenAIPreferences: (() -> Void)? = nil,
        onTransformCompleted: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        if presenter.isOpen { return }

        var didFinish = false
        let finishOnce = {
            guard !didFinish else { return }
            didFinish = true
            onDismiss?()
        }

        let controller = AISandboxSheet(
            initialText: initialText,
            readinessText: readinessText,
            isAIEnabled: isAIEnabled,
            aiReadiness: aiReadiness,
            readinessCoordinator: readinessCoordinator,
            loc: loc,
            checklistStore: checklistStore,
            clipboardWriter: clipboardWriter,
            launchTransform: launchTransform,
            onOpenAIPreferences: onOpenAIPreferences,
            onTransformCompleted: onTransformCompleted,
            onRequestDismiss: { afterDismiss in
                presenter.dismiss {
                    finishOnce()
                    afterDismiss?()
                }
            }
        )

        let panel = AISandboxKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .form
        DevTypeTheme.styleFloatingPanel(panel)
        if hostWindow != nil {
            // Let AppKit own sheet window layering relative to the parent window so
            // elevated floating AI panels always order cleanly above the sheet.
            panel.level = .normal
        }
        let sheetTitle = loc.s("home.aiSandbox.title")
        panel.title = sheetTitle
        panel.setAccessibilityTitle(sheetTitle)
        panel.setAccessibilityLabel(sheetTitle)

        panel.contentView = controller.view
        panel.dtLockContentSize(panelSize)
        controller.rebuildKeyViewLoop(in: panel)

        panel.submitHandler = { [weak controller] in
            controller?.tryTransformFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            guard !AIActionPanel.isOpen, !AIPreviewPanel.isOpen else { return }
            controller?.doneTapped()
        }

        activeController = controller

        presenter.present(
            window: panel,
            controller: controller,
            from: hostWindow,
            teardown: { [weak controller] in
                controller?.teardown()
                if Self.activeController === controller {
                    Self.activeController = nil
                }
            },
            onExternalClose: finishOnce,
            initialFocus: { [weak controller] in
                controller?.focusEditor()
            }
        )
    }

    static func dismiss() {
        presenter.dismiss()
    }

    // MARK: - Instance state

    private let initialText: String
    private let readinessTextOverride: String?
    private var aiReadiness: OnboardingReadinessSnapshot.AIReadiness
    private let readinessCoordinator: OnboardingReadinessCoordinator?
    private var readinessObserver: UUID?
    private let loc: LocalizationManager
    private let checklistStore: OnboardingChecklistStore
    private let clipboardWriter: (String) -> Bool
    private let launchTransform: SandboxTransformRunner?
    private let onOpenAIPreferences: (() -> Void)?
    private let onTransformCompleted: (() -> Void)?
    private let onRequestDismiss: ((() -> Void)?) -> Void

    private let keyViewLoop = KeyViewLoopCoordinator()
    private var statusResetWorkItem: DispatchWorkItem?
    private var hasActiveTransformSession = false
    private var showingTransformStatus = false
    private var showingTransientStatus = false
    private var lastPreTransformText: String?
    private var lastTransformedText: String?
    /// The editor's own undo stack. Without it NSTextView falls back to the window's undo
    /// manager (the sheet's, or its host's), so the menu-bar "Undo Last AI" path could pop an
    /// unrelated window action instead of the transform it means to revert.
    private let editorUndoManager = UndoManager()

    let editorTextView = FormMultilineTextView()
    private let statusIcon = NSImageView()
    private let statusLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption,
        color: DevTypeTheme.textSecondary
    )
    private let statusRow = NSStackView()
    private var openPreferencesButton: CapsuleButton!
    private var secondaryActionsButton: NSPopUpButton!
    private var resetSampleMenuItem: NSMenuItem?
    private var copyMenuItem: NSMenuItem?
    private var doneButton: CapsuleButton!
    private var tryTransformButton: CapsuleButton!

    private var effectiveReadinessText: String {
        readinessTextOverride ?? aiReadiness.statusText(loc: loc)
    }

    init(
        initialText: String,
        readinessText: String? = nil,
        isAIEnabled: Bool = true,
        aiReadiness: OnboardingReadinessSnapshot.AIReadiness? = nil,
        readinessCoordinator: OnboardingReadinessCoordinator? = nil,
        loc: LocalizationManager = .shared,
        checklistStore: OnboardingChecklistStore = .shared,
        clipboardWriter: @escaping (String) -> Bool = {
            PasteboardBroker.shared.writeUserClipboardString($0)
        },
        launchTransform: SandboxTransformRunner? = nil,
        onOpenAIPreferences: (() -> Void)? = nil,
        onTransformCompleted: (() -> Void)? = nil,
        onRequestDismiss: @escaping ((() -> Void)?) -> Void = { afterDismiss in
            afterDismiss?()
        }
    ) {
        self.initialText = initialText
        self.readinessTextOverride = readinessText
        self.readinessCoordinator = readinessCoordinator
        self.aiReadiness = aiReadiness
            ?? readinessCoordinator?.snapshot.ai
            ?? (isAIEnabled ? .ready : .disabled)
        self.loc = loc
        self.checklistStore = checklistStore
        self.clipboardWriter = clipboardWriter
        self.launchTransform = launchTransform
        self.onOpenAIPreferences = onOpenAIPreferences
        self.onTransformCompleted = onTransformCompleted
        self.onRequestDismiss = onRequestDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        statusResetWorkItem?.cancel()
        if let readinessObserver {
            readinessCoordinator?.removeObserver(readinessObserver)
        }
    }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.08),
            material: .popover
        )
        glass.frame = NSRect(origin: .zero, size: Self.panelSize)
        let root = glass.contentView

        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("home.aiSandbox.title"),
            style: .title3,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("home.aiSandbox.subtitle"),
            style: .callout,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let editorWell = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 12,
            observesDisplayOptions: true
        )
        editorWell.translatesAutoresizingMaskIntoConstraints = false

        let (scrollView, _) = FormMultilineTextView.makeScrollableEditor(
            textView: editorTextView,
            accessibilityLabel: loc.s("home.aiSandbox.editor.axLabel"),
            initialText: initialText,
            fontStyle: .body,
            textContainerInset: NSSize(width: 10, height: 10),
            initialContainerWidth: Self.panelSize.width - 68,
            delegate: self
        )
        editorTextView.importsGraphics = false
        editorTextView.allowsUndo = true
        editorTextView.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.editor")

        editorWell.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: editorWell.topAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: editorWell.leadingAnchor, constant: 4),
            scrollView.trailingAnchor.constraint(equalTo: editorWell.trailingAnchor, constant: -4),
            scrollView.bottomAnchor.constraint(equalTo: editorWell.bottomAnchor, constant: -4)
        ])

        statusIcon.translatesAutoresizingMaskIntoConstraints = false
        statusIcon.dtSetAccessibilityElement(false)
        statusIcon.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.statusIcon")

        statusLabel.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.status")
        statusLabel.stringValue = effectiveReadinessText
        statusLabel.setAccessibilityRole(.staticText)
        statusLabel.setAccessibilityValue(effectiveReadinessText)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let statusLeft = NSStackView(views: [statusIcon, statusLabel])
        statusLeft.orientation = .horizontal
        statusLeft.alignment = .centerY
        statusLeft.spacing = 6
        statusLeft.translatesAutoresizingMaskIntoConstraints = false

        openPreferencesButton = CapsuleButton(
            title: loc.s("home.aiSandbox.action.openPreferences"),
            style: .secondary,
            target: self,
            action: #selector(openPreferencesTapped)
        )
        openPreferencesButton.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.openPreferences")
        openPreferencesButton.controlSize = .small
        openPreferencesButton.isHidden = !aiReadiness.showsPreferencesAction
        openPreferencesButton.setContentHuggingPriority(.required, for: .horizontal)
        openPreferencesButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        let statusSpacer = NSView()
        statusSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = 8
        statusRow.detachesHiddenViews = true
        statusRow.translatesAutoresizingMaskIntoConstraints = false
        statusRow.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.statusRow")
        statusRow.setAccessibilityRole(.group)
        statusRow.addArrangedSubview(statusLeft)
        statusRow.addArrangedSubview(statusSpacer)
        statusRow.addArrangedSubview(openPreferencesButton)

        let footerDivider = DevTypeTheme.makeHairline()

        let moreTitle = loc.s("manager.moreActions")
        let overflowButton = DevTypeTheme.makePopUpButton(pullsDown: true, style: .caption2, weight: .semibold)
        overflowButton.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.moreActions")
        overflowButton.translatesAutoresizingMaskIntoConstraints = false
        overflowButton.controlSize = .small
        overflowButton.bezelStyle = .rounded
        overflowButton.autoenablesItems = false
        overflowButton.setContentHuggingPriority(.required, for: .horizontal)
        overflowButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        overflowButton.addItem(withTitle: moreTitle)
        overflowButton.item(at: 0)?.image = DevTypeTheme.tintedSymbol(
            "ellipsis.circle",
            size: 11,
            weight: .semibold,
            color: DevTypeTheme.textSecondary
        )
        overflowButton.item(at: 0)?.isEnabled = false

        overflowButton.addItem(withTitle: loc.s("home.aiSandbox.action.resetSample"))
        let resetItem = overflowButton.lastItem
        resetItem?.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.reset")
        resetItem?.target = self
        resetItem?.action = #selector(resetSampleTapped)
        resetSampleMenuItem = resetItem

        overflowButton.addItem(withTitle: loc.s("home.aiSandbox.action.copy"))
        let copyItem = overflowButton.lastItem
        copyItem?.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.copy")
        copyItem?.target = self
        copyItem?.action = #selector(copyTapped)
        copyMenuItem = copyItem

        overflowButton.setAccessibilityLabel(moreTitle)
        overflowButton.toolTip = moreTitle
        secondaryActionsButton = overflowButton

        doneButton = CapsuleButton(
            title: loc.s("home.aiSandbox.action.done"),
            style: .secondary,
            target: self,
            action: #selector(doneTapped)
        )
        doneButton.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.done")

        tryTransformButton = CapsuleButton(
            title: loc.s("home.aiSandbox.action.transform"),
            symbol: "sparkles",
            style: .primary,
            target: self,
            action: #selector(tryTransformTapped)
        )
        tryTransformButton.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.transform")

        let rightActions = NSStackView(views: [doneButton, tryTransformButton])
        rightActions.orientation = .horizontal
        rightActions.alignment = .centerY
        rightActions.spacing = 8

        let actionSpacer = NSView()
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let actionBar = NSStackView(views: [secondaryActionsButton, actionSpacer, rightActions])
        actionBar.identifier = NSUserInterfaceItemIdentifier("home.aiSandbox.actionBar")
        actionBar.orientation = .horizontal
        actionBar.alignment = .centerY
        actionBar.spacing = 8
        actionBar.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(titleLabel)
        root.addSubview(subtitleLabel)
        root.addSubview(editorWell)
        root.addSubview(statusRow)
        root.addSubview(footerDivider)
        root.addSubview(actionBar)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 22),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -24),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            subtitleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            subtitleLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),

            editorWell.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 14),
            editorWell.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            editorWell.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            editorWell.bottomAnchor.constraint(equalTo: statusRow.topAnchor, constant: -10),

            statusIcon.widthAnchor.constraint(equalToConstant: 14),
            statusIcon.heightAnchor.constraint(equalToConstant: 14),

            statusRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 26),
            statusRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -26),
            statusRow.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -14),

            footerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            footerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            footerDivider.bottomAnchor.constraint(equalTo: actionBar.topAnchor, constant: -14),

            actionBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 24),
            actionBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -24),
            actionBar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -20)
        ])

        view = glass
        applyAIReadiness()
        if let readinessCoordinator {
            readinessObserver = readinessCoordinator.addObserver { [weak self] snapshot in
                guard let self else { return }
                self.aiReadiness = snapshot.ai
                self.applyAIReadiness()
            }
        }
    }

    func rebuildKeyViewLoop(in panel: FormKeyablePanel) {
        keyViewLoop.update(
            sections: [
                [editorTextView],
                [openPreferencesButton],
                [secondaryActionsButton, doneButton, tryTransformButton]
            ],
            in: panel,
            preferredInitialFirstResponder: editorTextView
        )
    }

    func focusEditor() {
        view.window?.makeFirstResponder(editorTextView)
    }

    func restoreFocusToEditor() {
        guard let window = view.window else { return }
        WindowOrdering.makeKeyAndOrderFront(window, context: "AISandbox")
        window.makeFirstResponder(editorTextView)
    }

    func teardown() {
        cancelPendingStatusReset()
        if let readinessObserver {
            readinessCoordinator?.removeObserver(readinessObserver)
            self.readinessObserver = nil
        }
        AIUndoStore.clearInAppEditorUndo()
        lastPreTransformText = nil
        lastTransformedText = nil
        editorUndoManager.removeAllActions()
        if hasActiveTransformSession {
            hasActiveTransformSession = false
            AIActionPanel.close()
            AIPreviewPanel.close()
        }
    }

    // MARK: - NSTextViewDelegate

    func textDidChange(_ notification: Notification) {
        updateActionStates()
    }

    private func applyAIReadiness() {
        statusIcon.image = DevTypeTheme.tintedSymbol(
            aiReadiness.statusSymbolName,
            size: 13,
            weight: .medium,
            color: aiReadiness.statusIconColor
        ) ?? NSImage()
        if !showingTransformStatus, !showingTransientStatus {
            let text = effectiveReadinessText
            statusLabel.stringValue = text
            statusLabel.setAccessibilityValue(text)
        }
        updateActionStates()
    }

    func updateActionStates() {
        let hasText = !editorTextView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        tryTransformButton?.isEnabled = aiReadiness.canRunTransforms && hasText
        copyMenuItem?.isEnabled = hasText
        openPreferencesButton?.isHidden = !aiReadiness.showsPreferencesAction
        keyViewLoop.apply(
            to: view.window as? FormKeyablePanel,
            preferredInitialFirstResponder: editorTextView
        )
    }

    // MARK: - Actions

    func tryTransformFromKeyboard() {
        guard tryTransformButton.isEnabled else { return }
        tryTransformTapped()
    }

    @objc func tryTransformTapped() {
        guard aiReadiness.canRunTransforms else { return }
        let currentText = editorTextView.string
        guard !currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        hasActiveTransformSession = true

        let handleComplete: (String) -> Void = { [weak self] transformed in
            guard let self else { return }
            self.hasActiveTransformSession = false
            self.lastPreTransformText = currentText
            self.lastTransformedText = transformed
            self.replaceEditorTextWithUndo(transformed)
            let status = self.loc.s("home.aiSandbox.status.transformed")
            self.showingTransformStatus = true
            self.updateActionStates()
            self.checklistStore.markAITransformCompleted()
            self.onTransformCompleted?()
            self.restoreFocusToEditor()
            self.reportStatus(status, transient: false)
        }

        let handleCancel: () -> Void = { [weak self] in
            guard let self else { return }
            self.hasActiveTransformSession = false
            self.restoreFocusToEditor()
        }

        if let launchTransform {
            launchTransform(currentText, view.window, handleComplete, handleCancel)
        } else {
            AITransformFlow.presentFromSandbox(
                input: currentText,
                loc: loc,
                checklistStore: checklistStore,
                aboveWindow: view.window,
                onComplete: handleComplete,
                onCancel: handleCancel,
                onUndo: { [weak self] in
                    self?.undoLastTransformFromMenu()
                }
            )
        }
    }

    private func replaceEditorTextWithUndo(_ replacement: String) {
        let fullRange = NSRange(location: 0, length: (editorTextView.string as NSString).length)
        if editorTextView.shouldChangeText(in: fullRange, replacementString: replacement) {
            editorTextView.replaceCharacters(in: fullRange, with: replacement)
            editorTextView.didChangeText()
        } else {
            editorTextView.string = replacement
        }
    }

    func undoManager(for view: NSTextView) -> UndoManager? {
        view === editorTextView ? editorUndoManager : nil
    }

    func undoLastTransformFromMenu() {
        if let undoManager = editorTextView.undoManager,
           undoManager.canUndo,
           editorTextView.string == lastTransformedText {
            undoManager.undo()
        } else if let previous = lastPreTransformText {
            replaceEditorTextWithUndo(previous)
        }
        lastPreTransformText = nil
        lastTransformedText = nil
        showingTransformStatus = false
        updateActionStates()
        restoreFocusToEditor()
        reportStatus(loc.s("ai.undo.restored"), transient: true)
    }

    @objc func resetSampleTapped() {
        lastPreTransformText = nil
        lastTransformedText = nil
        showingTransformStatus = false
        editorUndoManager.removeAllActions()
        editorTextView.string = loc.s("home.try.aiSample")
        updateActionStates()
        focusEditor()
        reportStatus(loc.s("home.aiSandbox.status.reset"), transient: true)
    }

    @objc func copyTapped() {
        let currentText = editorTextView.string
        guard !currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard clipboardWriter(currentText) else { return }
        reportStatus(loc.s("home.aiSandbox.status.copied"), transient: true, resetDelay: 1.6)
    }

    @objc func openPreferencesTapped() {
        let openPrefs = onOpenAIPreferences ?? {
            (NSApp.delegate as? AppDelegate)?.openPreferences(nil, tab: .ai)
        }
        onRequestDismiss(openPrefs)
    }

    @objc func doneTapped() {
        onRequestDismiss(nil)
    }

    private var restingStatusText: String {
        showingTransformStatus ? loc.s("home.aiSandbox.status.transformed") : effectiveReadinessText
    }

    private func cancelPendingStatusReset() {
        statusResetWorkItem?.cancel()
        statusResetWorkItem = nil
        showingTransientStatus = false
    }

    private func reportStatus(
        _ message: String,
        transient: Bool,
        resetDelay: TimeInterval = 2.0
    ) {
        cancelPendingStatusReset()
        showingTransientStatus = transient
        statusLabel.stringValue = message
        statusLabel.setAccessibilityValue(message)
        DevTypeAccessibility.postNotification(.valueChanged, for: statusLabel)
        DevTypeAccessibility.postNotification(DevTypeAccessibility.liveRegionChangedNotification, for: statusRow)
        DevTypeAccessibility.announce(message)

        guard transient else { return }
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.showingTransientStatus = false
            self.statusResetWorkItem = nil
            let resting = self.restingStatusText
            self.statusLabel.stringValue = resting
            self.statusLabel.setAccessibilityValue(resting)
        }
        statusResetWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + resetDelay, execute: workItem)
    }
}
