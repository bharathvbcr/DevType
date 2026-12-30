import AppKit
import ExpanderEngine

/// Compact caret-anchored inline rewrite and live word-diff bar for short and medium selections.
///
/// Anchors below or above the active selection caret via `CaretAnchorResolver` (falling back to
/// `FloatingPanelChrome.positionNearTop` when AX bounds are unavailable), streams word-level diffs
/// via `AIPreviewWordDiff`, supports Replace, Copy, Retry, and Cancel, and offers a one-action
/// Expand button that hands off directly to the `660x460` `AIPreviewPanel`, carrying a finished
/// result over and rerunning an unfinished or failed one.
///
/// The bar never becomes key, so its buttons need a pointer. People who work from the keyboard or
/// an assistive technology get the full panel instead (see `shouldUseCompactBar`); for everyone
/// else Escape still cancels, claimed through `ExpansionFeedbackCoordinator.handleEscapeKey`.
///
/// Sizes below are at 1.0x text scale.
enum InlineRewriteBarPanel {
    static let barWidth: CGFloat = 460
    static let minBarHeight: CGFloat = 116
    static let maxBarHeight: CGFloat = 212
    static let minDiffHeight: CGFloat = 44
    static let maxDiffHeight: CGFloat = 112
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

    private static let escapeLock = NSLock()
    /// The generation Escape would cancel, or `nil` while no bar is open. Guarded by `escapeLock`:
    /// the event tap asks off the main thread, where `panel` must not be read.
    private static var escapeToken: UUID?

    static var isOpen: Bool { panel?.isVisible == true }
    static var activePanelForTesting: NSPanel? { panel }
    static var didAnchorToCaretForTesting: Bool { controller?.didAnchorToCaret ?? false }
    static var activeResultTextForTesting: String? { controller?.resultText }
    static var activeStatusTextForTesting: String? { controller?.statusText }
    static var activeButtonBarForTesting: AdaptiveButtonBar? { controller?.actionBar }
    static var activeDiffAccessibilityLabelForTesting: String? { controller?.diffAccessibilityLabel }
    static var activeDiffAttributedStringForTesting: NSAttributedString? {
        controller?.diffAttributedString
    }

    /// Pure routing policy: use the compact caret-anchored bar for short and medium external
    /// selections; keep the full `AIPreviewPanel` for long multi-paragraph edits, in-app sheets,
    /// users who asked for it, and users who need a panel that takes keyboard focus.
    static func shouldUseCompactBar(
        input: String,
        kind _: AITransformKind,
        aboveWindow: NSWindow?,
        style: AIPreviewStyle = AIPreferences.previewStyle,
        prefersKeyboardOperablePanel: Bool = DevTypeAccessibility.prefersKeyboardOperablePanels
    ) -> Bool {
        guard aboveWindow == nil else { return false }
        guard style != .alwaysFullPanel, !prefersKeyboardOperablePanel else { return false }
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

        let snapshot = ThemeEngine.currentSnapshot
        let barPanel = NonActivatingBarPanel(
            contentRect: NSRect(
                origin: .zero,
                size: NSSize(width: snapshot.scaled(barWidth), height: snapshot.scaled(minBarHeight))
            ),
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
                // Expanding before success reruns in the full panel, which has to wait for the
                // request `close()` just abandoned instead of being refused `.busy` by it.
                let abandoned = supersededHandle
                supersededHandle = nil
                AIPreviewPanel.present(
                    input: input,
                    kind: kind,
                    sourceApp: resolvedSourceApp,
                    sourceAppBundleID: resolvedBundleID,
                    customInstructions: customInstructions,
                    restoreOnCancel: savedRestore,
                    modelAvailable: modelAvailable,
                    loc: loc,
                    layoutMode: .expanded,
                    deliveryContext: resolvedContext,
                    clipboardWriter: clipboardWriter,
                    onReplace: onReplace,
                    onCancel: savedOnCancel,
                    generationRunner: generationRunner,
                    initialResult: currentResult.isEmpty ? nil : currentResult,
                    superseding: abandoned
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
        setEscapeToken(token)

        WindowOrdering.orderNonActivatingFront(barPanel, context: "InlineRewriteBar")
        FloatingPanelChrome.animateIn(barPanel)
        barController.startGeneration()

        if installDismissWatchers {
            dismissWatchers.install(
                for: barPanel,
                isStillCurrent: { token == Self.generationToken && Self.panel === barPanel },
                dismiss: { cancelAndRestore(afterOutsideClick: true) }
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

    /// Cancels the open bar because the user pressed Escape, restoring the typed trigger.
    ///
    /// Safe to call from the event-tap thread: returns `false` at once when no bar is open so
    /// Escape passes through, and claims each bar only once so a rapid second press does too.
    static func cancelForEscapeIfOpen() -> Bool {
        let claimed: UUID? = escapeLock.withLock {
            defer { escapeToken = nil }
            return escapeToken
        }
        guard let claimed else { return false }
        DispatchQueue.main.async {
            guard claimed == generationToken, panel != nil else { return }
            cancelAndRestore()
        }
        return true
    }

    private static func setEscapeToken(_ token: UUID?) {
        escapeLock.withLock { escapeToken = token }
    }

    static func close() {
        generationToken = UUID()
        setEscapeToken(nil)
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

    /// How long a click outside the bar gets to bring another app forward.
    private static let outsideClickSettle: TimeInterval = 0.2

    private static func cancelAndRestore(afterOutsideClick: Bool = false) {
        let trigger = pendingRestoreOnCancel
        let app = pendingRestoreSourceApp
        let cancelCallback = pendingOnCancel
        pendingRestoreOnCancel = nil
        pendingRestoreSourceApp = nil
        pendingOnCancel = nil
        close()
        if let trigger, !trigger.isEmpty {
            let restore = {
                EventTapEngine.shared.injectAITransformResult(
                    text: trigger,
                    sourceApp: app,
                    origin: .authoredText,
                    completion: nil
                )
            }
            if afterOutsideClick {
                // The click may be the user moving to another app. Restoring activates the source
                // app, which would pull them back and could type the trigger into the wrong one.
                DispatchQueue.main.asyncAfter(deadline: .now() + outsideClickSettle) {
                    guard EventTapEngine.isInsertTargetFrontmost(
                        sourcePID: app?.processIdentifier,
                        frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
                    ) else { return }
                    restore()
                }
            } else {
                restore()
            }
        }
        cancelCallback?()
    }
}

// MARK: - Controller

private final class InlineRewriteBarController: NSViewController, ThemeReactive {
    private let input: String
    private let kind: AITransformKind
    private let sourceApp: NSRunningApplication?
    private let customInstructions: String?
    private let sourceAppBundleID: String?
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
    /// The running generation has completed, so `resultText` can be replaced or copied and a
    /// late partial can no longer overwrite it.
    private var isFinished = false
    /// The running generation completed with a usable result, the only text Expand may hand
    /// to the full panel as finished.
    private var didSucceed = false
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
    private(set) var actionBar: AdaptiveButtonBar!
    private var widthConstraint: NSLayoutConstraint!
    private var minDiffHeightConstraint: NSLayoutConstraint!
    private var maxDiffHeightConstraint: NSLayoutConstraint!

    var statusText: String? {
        guard let statusLabel, !statusLabel.isHidden else { return nil }
        return statusLabel.stringValue
    }

    var diffAccessibilityLabel: String? { diffTextView?.accessibilityLabel() }

    var diffAttributedString: NSAttributedString {
        diffTextView?.attributedString() ?? NSAttributedString()
    }

    init(
        input: String,
        kind: AITransformKind,
        sourceApp: NSRunningApplication?,
        sourceAppBundleID: String?,
        customInstructions: String?,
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
        let snapshot = ThemeEngine.shared.snapshot
        glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.card,
            tint: DevTypeTheme.accent.withAlphaComponent(0.10),
            material: .popover,
            showsBorder: true
        )
        glass.frame = NSRect(
            origin: .zero,
            size: NSSize(
                width: snapshot.scaled(InlineRewriteBarPanel.barWidth),
                height: snapshot.scaled(InlineRewriteBarPanel.minBarHeight)
            )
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
        diffTextView.setAccessibilityLabel(loc.s("ai.preview.diff.accessibilityLabel"))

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

        // Five titles outgrow one row with larger text or in Korean and Japanese, so the bar wraps
        // onto a second row instead of clipping them.
        actionBar = AdaptiveButtonBar(
            buttons: [replaceButton, copyButton, retryButton, expandButton, cancelButton],
            horizontalSpacing: 6,
            rowSpacing: 6
        )

        root.addSubview(headerStack)
        root.addSubview(diffScrollView)
        root.addSubview(actionBar)

        widthConstraint = glass.widthAnchor.constraint(
            equalToConstant: snapshot.scaled(InlineRewriteBarPanel.barWidth)
        )
        minDiffHeightConstraint = diffScrollView.heightAnchor.constraint(
            greaterThanOrEqualToConstant: snapshot.scaled(InlineRewriteBarPanel.minDiffHeight)
        )
        maxDiffHeightConstraint = diffScrollView.heightAnchor.constraint(
            lessThanOrEqualToConstant: snapshot.scaled(InlineRewriteBarPanel.maxDiffHeight)
        )

        NSLayoutConstraint.activate([
            widthConstraint,

            headerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            headerStack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -12),
            headerStack.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),

            diffScrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            diffScrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            diffScrollView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 6),
            minDiffHeightConstraint,
            maxDiffHeightConstraint,

            actionBar.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            actionBar.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            actionBar.topAnchor.constraint(equalTo: diffScrollView.bottomAnchor, constant: 8),
            actionBar.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])

        setActionButtonsEnabled(false)
        view = glass
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    /// Re-lays out an open bar when the text size or a display option changes.
    func applyTheme(_ snapshot: ThemeSnapshot) {
        widthConstraint.constant = snapshot.scaled(InlineRewriteBarPanel.barWidth)
        minDiffHeightConstraint.constant = snapshot.scaled(InlineRewriteBarPanel.minDiffHeight)
        maxDiffHeightConstraint.constant = snapshot.scaled(InlineRewriteBarPanel.maxDiffHeight)
        // The diff bakes its fonts and colours into the text, so it has to be drawn again.
        if !resultText.isEmpty {
            renderWordDiff(for: resultText)
        }
        guard let panel = view.window as? NSPanel else { return }
        updatePreferredSize(in: panel)
        applyAnchor(lastAnchorRect, in: panel, screens: lastScreens)
    }

    func updatePreferredSize(in panel: NSPanel) {
        let snapshot = ThemeEngine.shared.snapshot
        let width = snapshot.scaled(InlineRewriteBarPanel.barWidth)
        // Width first: how many rows the buttons need, and so the fitting height, depends on it.
        panel.setContentSize(NSSize(width: width, height: glass.frame.height))
        glass.layoutSubtreeIfNeeded()
        let fitted = ceil(glass.fittingSize.height)
        let height = min(
            snapshot.scaled(InlineRewriteBarPanel.maxBarHeight),
            max(snapshot.scaled(InlineRewriteBarPanel.minBarHeight), fitted)
        )
        panel.setContentSize(NSSize(width: width, height: height))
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
        isFinished = false
        didSucceed = false
        clearResult()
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
        guard isCurrent(), !isFinished else { return }
        // Replace and Copy stay disabled until completion: this text is still cut off, and the
        // output guards have not judged it yet.
        resultText = partial
        renderWordDiff(for: partial)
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
        isFinished = true

        switch result {
        case .success(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                clearResult()
                statusLabel.stringValue = AITransformFlow.localizedError(.decodingFailure, loc: loc)
                statusLabel.isHidden = false
                setActionButtonsEnabled(false)
                DevTypeAccessibility.announce(statusLabel.stringValue, priority: .high)
                return
            }
            didSucceed = true
            resultText = text
            renderWordDiff(for: text)
            statusLabel.isHidden = true
            setActionButtonsEnabled(true)
            repositionIfAnchored()
            DevTypeAccessibility.announce(
                loc.s("ai.preview.announce.completed", loc.s(kind.localizationKey)),
                priority: .medium
            )

        case .failure(let error):
            if error.invalidatesPartial {
                // A guard rejected this output, so none of it may stay on screen or insertable.
                clearResult()
            } else if let pendingPartial, !pendingPartial.isEmpty {
                resultText = pendingPartial
                renderWordDiff(for: pendingPartial)
            }
            statusLabel.stringValue = AITransformFlow.localizedError(error, loc: loc)
            statusLabel.isHidden = false
            setActionButtonsEnabled(!resultText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            DevTypeAccessibility.announce(statusLabel.stringValue, priority: .high)
        }
    }

    private func clearResult() {
        resultText = ""
        diffTextView.textStorage?.setAttributedString(NSAttributedString())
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
        guard isFinished else { return }
        let trimmed = resultText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onReplace(resultText, sourceApp)
    }

    @objc func handleCopyAction() {
        guard isFinished else { return }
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
        // A partial or failed result reruns in the full panel, which would show it as ready.
        onExpand(didSucceed ? resultText : "")
    }

    @objc func handleCancelAction() {
        onCancel()
    }
}
