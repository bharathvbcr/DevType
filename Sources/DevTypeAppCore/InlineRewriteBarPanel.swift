import AppKit
import ExpanderEngine

/// Compact caret-anchored inline rewrite and live word-diff bar for short and medium selections.
///
/// Anchors below or above the active selection caret via `CaretAnchorResolver` (falling back to
/// `FloatingPanelChrome.positionNearTop` when AX bounds are unavailable), streams word-level diffs
/// via `AIPreviewWordDiff`, supports Replace, Copy, Retry, and Cancel, and offers a one-action
/// Expand button that hands off directly to the `660x460` `AIPreviewPanel` without dropping
/// already-generated text.
enum InlineRewriteBarPanel {
    static let barWidth: CGFloat = 460
    static let minBarHeight: CGFloat = 116
    static let maxBarHeight: CGFloat = 212
    /// Selections at or under these thresholds open the compact inline rewrite bar; longer
    /// multi-paragraph selections open the full `660x460` `AIPreviewPanel` directly.
    static let maxCompactSelectionCharacters = 600
    static let maxCompactSelectionLines = 4

    typealias AnchorResolver = (
        _ preferredElement: AXUIElement?,
        _ completion: @escaping (CaretAnchorResolver.Outcome) -> Void
    ) -> Void

    private final class NonActivatingBarPanel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private static var panel: NSPanel?
    private static var controller: InlineRewriteBarController?
    private static var dismissWatchers = PanelDismissWatchers()
    private static var generationToken = UUID()
    private static var supersededHandle: AITransformDiscardHandle?
    private static var pendingRestoreOnCancel: String?
    private static var pendingRestoreSourceApp: NSRunningApplication?
    private static var pendingOnCancel: (() -> Void)?

    static var isOpen: Bool { panel?.isVisible == true }
    static var activePanelForTesting: NSPanel? { panel }
    static var didAnchorToCaretForTesting: Bool { controller?.didAnchorToCaret ?? false }
    static var activeResultTextForTesting: String? { controller?.resultText }
    static var activeDiffAttributedStringForTesting: NSAttributedString? {
        controller?.diffAttributedString
    }

    /// Pure routing policy: use the compact caret-anchored bar for short and medium external
    /// selections; keep the full `AIPreviewPanel` for long multi-paragraph edits and in-app sheets.
    static func shouldUseCompactBar(
        input: String,
        kind _: AITransformKind,
        aboveWindow: NSWindow?
    ) -> Bool {
        guard aboveWindow == nil else { return false }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard trimmed.count <= maxCompactSelectionCharacters else { return false }
        let lineCount = trimmed.components(separatedBy: .newlines).count
        return lineCount <= maxCompactSelectionLines
    }

    static func present(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        sourceAppBundleID: String? = nil,
        customInstructions: String? = nil,
        writingContext: AIWritingContext? = nil,
        intentContext: AppIntentContext? = nil,
        restoreOnCancel: String? = nil,
        modelAvailable: Bool? = nil,
        preferredElement: AXUIElement? = nil,
        loc: LocalizationManager = .shared,
        deliveryContext: AIDeliveryContext? = nil,
        clipboardWriter: @escaping (String) -> Bool = {
            PasteboardBroker.shared.writeUserClipboardString($0)
        },
        anchorResolver: @escaping AnchorResolver = { element, completion in
            CaretAnchorResolver.resolve(preferredElement: element, completion: completion)
        },
        screensProvider: @escaping () -> [CaretAnchorResolver.ScreenDescriptor] = {
            CaretAnchorResolver.ScreenDescriptor.captureCurrentScreens()
        },
        onReplace: @escaping (String, NSRunningApplication?) -> Void,
        onCancel: (() -> Void)? = nil,
        generationRunner: AIPreviewGenerationRunner? = nil,
        router: AITransformRouter = .shared,
        installDismissWatchers: Bool = true
    ) {
        if isOpen { close() }
        PassiveCaretOverlayCoordinator.shared.dismiss(reason: .explicit)

        let resolvedContext = deliveryContext ?? .externalApp(sourceApp)
        let resolvedSourceApp = resolvedContext.externalSourceApp
        // The captured app, not whatever is frontmost by now, decides the per-app AI policy.
        let resolvedBundleID = sourceAppBundleID ?? resolvedSourceApp?.bundleIdentifier
        let token = UUID()
        generationToken = token
        pendingRestoreOnCancel = restoreOnCancel
        pendingRestoreSourceApp = resolvedSourceApp
        pendingOnCancel = onCancel

        let barPanel = NonActivatingBarPanel(
            contentRect: NSRect(origin: .zero, size: NSSize(width: barWidth, height: minBarHeight)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        DevTypeTheme.styleFloatingPanel(barPanel)
        barPanel.level = .floating
        barPanel.ignoresMouseEvents = false
        barPanel.hidesOnDeactivate = false
        barPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        barPanel.setAccessibilityTitle(loc.s(kind.localizationKey))
        barPanel.setAccessibilityLabel(loc.s(kind.localizationKey))

        let inherited = supersededHandle
        supersededHandle = nil

        let barController = InlineRewriteBarController(
            input: input,
            kind: kind,
            sourceApp: resolvedSourceApp,
            sourceAppBundleID: resolvedBundleID,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            router: router,
            superseding: inherited,
            loc: loc,
            isCurrent: { token == Self.generationToken && Self.panel != nil },
            clipboardWriter: clipboardWriter,
            onReplace: { text, app in
                pendingRestoreOnCancel = nil
                pendingRestoreSourceApp = nil
                pendingOnCancel = nil
                switch resolvedContext {
                case .externalApp(let contextApp):
                    AIUndoStore.stash(
                        input,
                        transformedText: text,
                        sourcePID: (app ?? contextApp)?.processIdentifier
                    )
                    ToastPanel.show(loc.s("ai.preview.undoToast"), symbol: "arrow.uturn.backward.circle")
                case .inAppEditor(let undoAction):
                    AIUndoStore.stashInAppEditor(input, undoAction: undoAction)
                    ToastPanel.show(
                        loc.s("ai.preview.undoToast.inApp"),
                        symbol: "arrow.uturn.backward.circle"
                    )
                }
                close()
                onReplace(text, app)
            },
            onExpand: { currentResult in
                let savedRestore = pendingRestoreOnCancel
                let savedOnCancel = pendingOnCancel
                pendingRestoreOnCancel = nil
                pendingRestoreSourceApp = nil
                pendingOnCancel = nil
                close()
                AIPreviewPanel.present(
                    input: input,
                    kind: kind,
                    sourceApp: resolvedSourceApp,
                    sourceAppBundleID: resolvedBundleID,
                    customInstructions: customInstructions,
                    writingContext: writingContext,
                    intentContext: intentContext,
                    restoreOnCancel: savedRestore,
                    modelAvailable: modelAvailable,
                    loc: loc,
                    layoutMode: .expanded,
                    deliveryContext: resolvedContext,
                    clipboardWriter: clipboardWriter,
                    onReplace: onReplace,
                    onCancel: savedOnCancel,
                    generationRunner: generationRunner,
                    initialResult: currentResult.isEmpty ? nil : currentResult
                )
            },
            onCancel: {
                cancelAndRestore()
            },
            generationRunner: generationRunner
        )

        barPanel.contentView = barController.view
        barController.updatePreferredSize(in: barPanel)
        FloatingPanelChrome.positionNearTop(barPanel)

        panel = barPanel
        controller = barController

        WindowOrdering.orderNonActivatingFront(barPanel, context: "InlineRewriteBar")
        FloatingPanelChrome.animateIn(barPanel)
        barController.startGeneration()

        if installDismissWatchers {
            dismissWatchers.install(
                for: barPanel,
                isStillCurrent: { token == Self.generationToken && Self.panel === barPanel },
                dismiss: { cancelAndRestore() }
            )
        }

        // Resolve caret bounds off-main and anchor below/above the selection caret, keeping
        // `FloatingPanelChrome.positionNearTop` whenever AX bounds fail or are off-screen.
        anchorResolver(preferredElement) { outcome in
            let applyPlacement = {
                guard token == Self.generationToken,
                      let activePanel = Self.panel,
                      activePanel === barPanel,
                      let activeController = Self.controller else {
                    return
                }
                activeController.applyAnchor(
                    outcome.anchor?.appKitRect,
                    in: activePanel,
                    screens: screensProvider()
                )
            }
            if Thread.isMainThread {
                applyPlacement()
            } else {
                DispatchQueue.main.async(execute: applyPlacement)
            }
        }
    }

    static func close() {
        generationToken = UUID()
        dismissWatchers.removeAll()
        pendingOnCancel = nil
        if let abandoned = controller?.teardown() {
            supersededHandle = abandoned
        }
        controller = nil
        if let active = panel {
            panel = nil
            active.orderOut(nil)
            active.close()
        }
    }

    // MARK: - Testing triggers

    static func triggerReplaceForTesting() {
        controller?.handleReplaceAction()
    }

    static func triggerCopyForTesting() {
        controller?.handleCopyAction()
    }

    static func triggerRetryForTesting() {
        controller?.handleRetryAction()
    }

    static func triggerExpandForTesting() {
        controller?.handleExpandAction()
    }

    static func triggerCancelForTesting() {
        controller?.handleCancelAction()
    }

    private static func cancelAndRestore() {
        let trigger = pendingRestoreOnCancel
        let app = pendingRestoreSourceApp
        let cancelCallback = pendingOnCancel
        pendingRestoreOnCancel = nil
        pendingRestoreSourceApp = nil
        pendingOnCancel = nil
        close()
        if let trigger, !trigger.isEmpty {
            EventTapEngine.shared.injectAITransformResult(
                text: trigger,
                sourceApp: app,
                origin: .authoredText,
                completion: nil
            )
        }
        cancelCallback?()
    }
}

// MARK: - Controller

private final class InlineRewriteBarController: NSViewController {
    private let input: String
    private let kind: AITransformKind
    private let sourceApp: NSRunningApplication?
    private let customInstructions: String?
    private let sourceAppBundleID: String?
    private let writingContext: AIWritingContext?
    private let intentContext: AppIntentContext?
    private let router: AITransformRouter
    private let loc: LocalizationManager
    private let isCurrent: () -> Bool
    private let clipboardWriter: (String) -> Bool
    private let onReplace: (String, NSRunningApplication?) -> Void
    private let onExpand: (String) -> Void
    private let onCancel: () -> Void
    private let generationRunner: AIPreviewGenerationRunner?

    private var discardHandle: AITransformDiscardHandle?
    private var supersededHandle: AITransformDiscardHandle?
    private var generation: UInt64 = 0
    private(set) var resultText = ""
    private(set) var didAnchorToCaret = false
    private var lastAnchorRect: CGRect?
    private var lastScreens: [CaretAnchorResolver.ScreenDescriptor] = []

    private lazy var partialCoalescer = AIPreviewPartialCoalescer(
        schedule: { work in DispatchQueue.main.async(execute: work) },
        apply: { [weak self] partial in self?.showPartial(partial) }
    )

    private var glass: GlassContainerView!
    private var titleLabel: NSTextField!
    private var statusLabel: NSTextField!
    private var spinner: NSProgressIndicator!
    private var diffScrollView: NSScrollView!
    private var diffTextView: NSTextView!
    private var replaceButton: CapsuleButton!
    private var copyButton: CapsuleButton!
    private var retryButton: CapsuleButton!
    private var expandButton: CapsuleButton!
    private var cancelButton: CapsuleButton!

    var diffAttributedString: NSAttributedString {
        diffTextView?.attributedString() ?? NSAttributedString()
    }

    init(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        sourceAppBundleID: String?,
        customInstructions: String?,
        writingContext: AIWritingContext?,
        intentContext: AppIntentContext?,
        router: AITransformRouter,
        superseding: AITransformDiscardHandle?,
        loc: LocalizationManager,
        isCurrent: @escaping () -> Bool,
        clipboardWriter: @escaping (String) -> Bool,
        onReplace: @escaping (String, NSRunningApplication?) -> Void,
        onExpand: @escaping (String) -> Void,
        onCancel: @escaping () -> Void,
        generationRunner: AIPreviewGenerationRunner?
    ) {
        self.input = input
        self.kind = kind
        self.sourceApp = sourceApp
        self.sourceAppBundleID = sourceAppBundleID
        self.customInstructions = customInstructions
        self.writingContext = writingContext
        self.intentContext = intentContext
        self.router = router
        self.supersededHandle = superseding
        self.loc = loc
        self.isCurrent = isCurrent
        self.clipboardWriter = clipboardWriter
        self.onReplace = onReplace
        self.onExpand = onExpand
        self.onCancel = onCancel
        self.generationRunner = generationRunner
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func teardown() -> AITransformDiscardHandle? {
        generation &+= 1
        partialCoalescer.cancel()
        let abandoned = discardHandle ?? supersededHandle
        discardHandle = nil
        supersededHandle = nil
        abandoned?.discard()
        return abandoned
    }

    override func loadView() {
        glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.card,
            tint: DevTypeTheme.accent.withAlphaComponent(0.10),
            material: .popover,
            showsBorder: true
        )
        glass.frame = NSRect(
            origin: .zero,
            size: NSSize(width: InlineRewriteBarPanel.barWidth, height: InlineRewriteBarPanel.minBarHeight)
        )
        let root = glass.contentView

        titleLabel = DevTypeTheme.makeLabel(
            loc.s(kind.localizationKey),
            style: .caption,
            weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel = DevTypeTheme.makeLabel(
            loc.s("ai.preview.waiting"),
            style: .caption2,
            color: DevTypeTheme.textTertiary
        )
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.lineBreakMode = .byTruncatingTail

        let headerStack = NSStackView(views: [titleLabel, spinner, statusLabel])
        headerStack.orientation = .horizontal
        headerStack.alignment = .centerY
        headerStack.spacing = 6
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        diffTextView = NSTextView(frame: .zero)
        diffTextView.isEditable = false
        diffTextView.isSelectable = true
        diffTextView.drawsBackground = false
        diffTextView.textContainerInset = NSSize(width: 4, height: 4)
        diffTextView.isVerticallyResizable = true
        diffTextView.isHorizontallyResizable = false
        diffTextView.minSize = .zero
        diffTextView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        diffTextView.autoresizingMask = [.width]
        diffTextView.textContainer?.widthTracksTextView = true

        diffScrollView = NSScrollView()
        diffScrollView.documentView = diffTextView
        diffScrollView.drawsBackground = false
        diffScrollView.hasVerticalScroller = true
        diffScrollView.autohidesScrollers = true
        diffScrollView.borderType = .noBorder
        diffScrollView.translatesAutoresizingMaskIntoConstraints = false

        replaceButton = CapsuleButton(
            title: loc.s("ai.preview.replace"),
            symbol: "checkmark",
            style: .primary,
            target: self,
            action: #selector(handleReplaceAction)
        )
        copyButton = CapsuleButton(
            title: loc.s("ai.preview.copy"),
            symbol: "doc.on.doc",
            style: .secondary,
            target: self,
            action: #selector(handleCopyAction)
        )
        retryButton = CapsuleButton(
            title: loc.s("common.retry"),
            symbol: "arrow.clockwise",
            style: .secondary,
            target: self,
            action: #selector(handleRetryAction)
        )
        expandButton = CapsuleButton(
            title: loc.s("ai.inlineBar.expand"),
            symbol: "arrow.up.left.and.arrow.down.right",
            style: .secondary,
            target: self,
            action: #selector(handleExpandAction)
        )
        cancelButton = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(handleCancelAction)
        )

        let buttonStack = NSStackView(views: [
            replaceButton,
            copyButton,
            retryButton,
            expandButton,
            cancelButton
        ])
        buttonStack.orientation = .horizontal
        buttonStack.alignment = .centerY
        buttonStack.spacing = 6
        buttonStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(headerStack)
        root.addSubview(diffScrollView)
        root.addSubview(buttonStack)

        NSLayoutConstraint.activate([
            glass.widthAnchor.constraint(equalToConstant: InlineRewriteBarPanel.barWidth),

            headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            headerStack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -12),
            headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),

            diffScrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            diffScrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            diffScrollView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 6),
            diffScrollView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            diffScrollView.heightAnchor.constraint(lessThanOrEqualToConstant: 112),

            buttonStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            buttonStack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -12),
            buttonStack.topAnchor.constraint(equalTo: diffScrollView.bottomAnchor, constant: 8),
            buttonStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        setActionButtonsEnabled(false)
        view = glass
    }

    func updatePreferredSize(in panel: NSPanel) {
        glass.layoutSubtreeIfNeeded()
        let fitted = ceil(glass.fittingSize.height)
        let height = min(
            InlineRewriteBarPanel.maxBarHeight,
            max(InlineRewriteBarPanel.minBarHeight, fitted)
        )
        panel.setContentSize(NSSize(width: InlineRewriteBarPanel.barWidth, height: height))
    }

    func applyAnchor(
        _ anchorRect: CGRect?,
        in panel: NSPanel,
        screens: [CaretAnchorResolver.ScreenDescriptor]
    ) {
        lastAnchorRect = anchorRect
        lastScreens = screens
        if let anchorRect,
           let placement = CaretAnchorResolver.resolveOverlayOrigin(
               for: panel.frame.size,
               anchorRect: anchorRect,
               screens: screens,
               style: .belowOrAboveCaret
           ) {
            didAnchorToCaret = true
            panel.setFrameOrigin(placement.origin)
            return
        }
        didAnchorToCaret = false
        FloatingPanelChrome.positionNearTop(panel)
    }

    func startGeneration() {
        generation &+= 1
        let activeGeneration = generation
        let superseded = discardHandle ?? supersededHandle
        discardHandle = nil
        supersededHandle = nil
        superseded?.discard()

        partialCoalescer.cancel()
        resultText = ""
        diffTextView.textStorage?.setAttributedString(NSAttributedString())
        statusLabel.stringValue = loc.s("ai.preview.waiting")
        statusLabel.isHidden = false
        if !DevTypeAccessibility.reduceMotion {
            spinner.startAnimation(nil)
        }
        setActionButtonsEnabled(false)

        if let local = AILocalTransform.run(kind: kind, input: input) {
            applyCompletion(local, generation: activeGeneration)
            return
        }

        let publishPartial: @Sendable (String?) -> Void = { [weak self] partial in
            DispatchQueue.main.async {
                guard let self, self.isLive(activeGeneration), let partial else { return }
                self.partialCoalescer.offer(partial)
            }
        }
        let publishCompletion: @Sendable (Result<String, AITransformError>) -> Void = { [weak self] result in
            DispatchQueue.main.async {
                self?.applyCompletion(result, generation: activeGeneration)
            }
        }

        if let generationRunner {
            discardHandle = generationRunner(
                kind,
                input,
                customInstructions,
                superseded,
                publishPartial,
                .main,
                publishCompletion
            )
            return
        }

        discardHandle = router.transformStreaming(
            kind: kind,
            input: input,
            customInstructions: customInstructions,
            writingContext: writingContext,
            intentContext: intentContext,
            bundleID: sourceAppBundleID,
            sourceAppBundleID: sourceAppBundleID,
            after: superseded,
            onPartial: publishPartial,
            completionQueue: .main,
            completion: publishCompletion
        )
    }

    private func isLive(_ generation: UInt64) -> Bool {
        generation == self.generation && isCurrent()
    }

    private func showPartial(_ partial: String) {
        guard isCurrent() else { return }
        resultText = partial
        renderWordDiff(for: partial)
        setActionButtonsEnabled(!partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        repositionIfAnchored()
    }

    private func applyCompletion(
        _ result: Result<String, AITransformError>,
        generation: UInt64
    ) {
        guard isLive(generation) else { return }
        let pendingPartial = partialCoalescer.takePending()
        discardHandle = nil
        spinner.stopAnimation(nil)

        if case .failure(.discarded) = result {
            return
        }

        switch result {
        case .success(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                statusLabel.stringValue = AITransformFlow.localizedError(.decodingFailure, loc: loc)
                statusLabel.isHidden = false
                setActionButtonsEnabled(false)
                return
            }
            resultText = text
            renderWordDiff(for: text)
            statusLabel.isHidden = true
            setActionButtonsEnabled(true)
            repositionIfAnchored()

        case .failure(let error):
            if error != .refusal, let pendingPartial, !pendingPartial.isEmpty {
                resultText = pendingPartial
                renderWordDiff(for: pendingPartial)
            } else if error == .refusal {
                resultText = ""
                diffTextView.textStorage?.setAttributedString(NSAttributedString())
            }
            statusLabel.stringValue = AITransformFlow.localizedError(error, loc: loc)
            statusLabel.isHidden = false
            setActionButtonsEnabled(!resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func renderWordDiff(for updated: String) {
        let attributed = AIPreviewWordDiff.attributed(from: input, to: updated)
        diffTextView.textStorage?.setAttributedString(attributed)
    }

    private func setActionButtonsEnabled(_ enabled: Bool) {
        replaceButton?.isEnabled = enabled
        copyButton?.isEnabled = enabled
        retryButton?.isEnabled = true
        expandButton?.isEnabled = true
        cancelButton?.isEnabled = true
    }

    private func repositionIfAnchored() {
        guard let panel = view.window as? NSPanel else { return }
        updatePreferredSize(in: panel)
        if let lastAnchorRect, !lastScreens.isEmpty {
            applyAnchor(lastAnchorRect, in: panel, screens: lastScreens)
        }
    }

    @objc func handleReplaceAction() {
        let trimmed = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onReplace(resultText, sourceApp)
    }

    @objc func handleCopyAction() {
        let trimmed = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if clipboardWriter(resultText) {
            ToastPanel.show(loc.s("ai.preview.copied"), symbol: "doc.on.doc")
        }
    }

    @objc func handleRetryAction() {
        startGeneration()
    }

    @objc func handleExpandAction() {
        onExpand(resultText)
    }

    @objc func handleCancelAction() {
        onCancel()
    }
}
