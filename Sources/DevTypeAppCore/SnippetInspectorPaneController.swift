import AppKit
import Carbon.HIToolbox
import ExpanderEngine

/// Non-modal alert banner shown inside `SnippetInspectorPaneController` when the inspected
/// snippet changes externally while the user has unsaved inline edits.
final class InspectorConflictBannerView: ThemedSurfaceView, AccessibleAlertBanner {
    private let messageLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .medium,
        color: DevTypeTheme.textPrimary,
        wrapping: true
    )
    let reloadButton = CapsuleButton(title: "", style: .secondary, target: nil, action: nil)

    var focusableBannerControls: [NSView] {
        isHidden ? [] : [reloadButton]
    }

    var bannerAnnouncementText: String? {
        guard !isHidden else { return nil }
        let text = messageLabel.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    init(loc: LocalizationManager) {
        // ThemedSurfaceView's (background:border:...) initializer is a convenience init, which a
        // subclass cannot chain to; set the same providers after the designated init instead.
        super.init(frame: .zero)
        backgroundColorProvider = { DevTypeTheme.statusOrange.withAlphaComponent(0.12) }
        borderColorProvider = { DevTypeTheme.statusOrange.withAlphaComponent(0.38) }
        borderWidthProvider = { 1 * ThemeEngine.currentSnapshot.borderWidth }
        layer?.cornerRadius = 8
        startObservingDisplayOptions()
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true

        let message = loc.s("inspector.externalConflict")
        messageLabel.stringValue = message
        messageLabel.translatesAutoresizingMaskIntoConstraints = false
        // Wrap to the inspector's width rather than holding it at the one-line text width;
        // in the compact popover that width would otherwise become the popover's width.
        messageLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let reloadTitle = loc.s("inspector.reload")
        reloadButton.title = reloadTitle
        reloadButton.controlSize = .small
        reloadButton.setAccessibilityLabel(reloadTitle)

        let conflictStack = NSStackView(views: [messageLabel, reloadButton])
        conflictStack.orientation = .vertical
        conflictStack.alignment = .leading
        conflictStack.spacing = 6
        conflictStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(conflictStack)

        NSLayoutConstraint.activate([
            conflictStack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            conflictStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            conflictStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            conflictStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])

        dtApplyAccessibility(role: .group, label: message, isElement: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Third-column inspector for `SnippetManagerViewController`.
///
/// Displays full multi-line snippet bodies, metadata (group, tags, app scope), and a live
/// `MacroPreview.render` strip. Standard text snippets can be edited inline (title, trigger,
/// replacement text) with validation parity against `SnippetEditorSheet`, while secrets,
/// images, and advanced features stay read-only with a one-click button to open
/// `SnippetEditorSheet`.
final class SnippetInspectorPaneController: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    private static let imagePreviewEdge: CGFloat = 180

    struct Context {
        let snippet: SnippetModel
        let groupName: String
        let groupID: UUID?
    }

    enum SelectionDisplay {
        case empty
        case multiple(Int)
        case single(Context)
    }

    struct PendingCommit {
        let original: SnippetModel
        let updated: SnippetModel
        let pendingRTFDDocument: NSAttributedString?
    }

    var onRequestSave: ((PendingCommit, (() -> Void)?) -> Void)?
    var onRequestAdvancedEditor: ((SnippetModel) -> Void)?
    var onDraftStateChanged: (() -> Void)?
    var onKeyLoopNeedsUpdate: (() -> Void)?
    var onRequestDismissPopover: (() -> Void)?
    var onRequestToggleInspector: (() -> Void)?
    var groupsProvider: (() -> [SnippetGroup])?
    /// Injectable store for loading RTFD packages. Production defaults to `.shared`.
    var richTextStore: RichTextDocumentStore = .shared

    private let loc: LocalizationManager
    private let accessibilityCoordinator: SnippetManagerAccessibilityCoordinator
    let popoverFocusManager = WindowFocusManager()
    var popoverFocusManagerForTesting: WindowFocusManager { popoverFocusManager }
    private(set) var baselineContext: Context?
    private(set) var editability: SnippetInspectorEditability = .editable
    private(set) var hasExternalConflict = false
    private(set) var loadedRTFDData: Data?
    private(set) var rtfdLoadFailed = false
    private var rtfdMaterializationObserver: NSObjectProtocol?
    private var isApplyingModel = false
    private var currentImagePath: String = ""

    // MARK: - Views

    private let emptyContainer = NSView()
    private let emptyIconView = NSImageView()
    let emptyLabel = DevTypeTheme.makeLabel("", style: .callout, weight: .medium, color: DevTypeTheme.textSecondary, wrapping: true)
    private let emptySubLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textTertiary, wrapping: true)

    private let contentScroll = NSScrollView()
    private let contentDoc = FlippedView()

    // Header
    private let headerTitleLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .bold, color: DevTypeTheme.textTertiary)
    let dirtyBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusOrange, style: .micro, weight: .semibold)
    let saveButton = CapsuleButton(title: "", symbol: "checkmark", style: .primary, target: nil, action: nil)
    let revertButton = CapsuleButton(title: "", style: .secondary, target: nil, action: nil)
    let advancedEditorButton = CapsuleButton(title: "", symbol: "slider.horizontal.3", style: .secondary, target: nil, action: nil)
    private(set) lazy var actionRow = AdaptiveFlowRow(
        views: [saveButton, revertButton, advancedEditorButton],
        horizontalSpacing: 6,
        rowSpacing: 6
    )

    // External change banner
    let externalConflictBanner: InspectorConflictBannerView

    // Read-only notice banner
    let readOnlyBanner = ThemedSurfaceView(
        background: { DevTypeTheme.accent.withAlphaComponent(0.08) },
        border: { DevTypeTheme.accent.withAlphaComponent(0.24) },
        borderWidth: 1,
        cornerRadius: 8
    )
    let readOnlyBannerLabel = DevTypeTheme.makeLabel("", style: .micro, weight: .medium, color: DevTypeTheme.textSecondary, wrapping: true)

    // Metadata strip
    private let metadataStack = NSStackView()
    let groupBadge = PillBadgeView(text: "", tint: DevTypeTheme.accent, style: .micro, weight: .semibold, truncates: true)
    let scopeBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusBlue, style: .micro, weight: .medium, truncates: true)
    let tagsLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, color: DevTypeTheme.textTertiary, wrapping: true)

    // Editable fields
    private let titleCaption = DevTypeTheme.makeLabel("", style: .tiny, weight: .bold, color: DevTypeTheme.textTertiary)
    let titleField = GlassTextField(style: .callout, weight: .semibold)
    private let triggerCaption = DevTypeTheme.makeLabel("", style: .tiny, weight: .bold, color: DevTypeTheme.textTertiary)
    let triggerField = GlassTextField(style: .callout, weight: .semibold, family: .monospaced)
    let effectiveTriggerLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .medium,
        family: .monospaced,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    let triggerAliasesLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .medium,
        family: .monospaced,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    let triggerErrorLabel = DevTypeTheme.makeLabel("", style: .micro, weight: .medium, color: DevTypeTheme.accentBright, wrapping: true)
    private lazy var triggerValidationFeedback = InlineValidationFeedback(
        label: triggerErrorLabel,
        coordinator: accessibilityCoordinator.announcementCoordinator
    )

    private let bodyCaption = DevTypeTheme.makeLabel("", style: .tiny, weight: .bold, color: DevTypeTheme.textTertiary)
    private let bodyContainer = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackground },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 8
    )
    let bodyScrollView = NSScrollView()
    let bodyTextView = ThemedTextView(style: .callout, family: .monospaced)
    /// Typing history for `bodyTextView`, owned by the inspector. Without it the text view
    /// resolves its undo manager through the responder chain to the manager's snippet-level
    /// `undoManager`, and clearing typing history on every load wiped committed snippet edits.
    private let bodyUndoManager = UndoManager()
    let bodyErrorLabel = DevTypeTheme.makeLabel("", style: .micro, weight: .medium, color: DevTypeTheme.accentBright, wrapping: true)
    private lazy var bodyValidationFeedback = InlineValidationFeedback(
        label: bodyErrorLabel,
        coordinator: accessibilityCoordinator.announcementCoordinator
    )

    // Secret masked placeholder
    private let secretCard = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackground },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 8
    )
    let secretMaskLabel = DevTypeTheme.makeLabel("", style: .callout, weight: .semibold, family: .monospaced, color: DevTypeTheme.textPrimary)
    private let secretNoticeLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textSecondary, wrapping: true)

    // Image preview card
    private let imageCard = ThemedSurfaceView(
        background: { DevTypeTheme.editorWellBackground },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 8
    )
    let imagePreviewView = NSImageView()
    private let imagePathLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, color: DevTypeTheme.textTertiary)

    // Rendered Macro Preview strip + inline playback bar
    let speechControlBar: InlineSpeechControlBar
    let speechSession: InlineSpeechSessionController
    private let macroPreviewHeaderRow = NSStackView()
    private let macroPreviewCaption = DevTypeTheme.makeLabel("", style: .tiny, weight: .bold, color: DevTypeTheme.textTertiary)
    let followAlongLabel = DevTypeTheme.makeLabel("", style: .micro, weight: .semibold, color: DevTypeTheme.accentBright)
    private let macroPreviewCard = ThemedSurfaceView(
        background: { DevTypeTheme.subtleControlFill },
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 8
    )
    let macroPreviewScrollView = NSScrollView()
    let macroPreviewTextView = ThemedTextView(style: .caption2, family: .system)

    private let formStack = NSStackView()

    // MARK: - Derived State

    var inspectedSnippetID: UUID? { baselineContext?.snippet.id }
    var macroPreviewText: String { macroPreviewTextView.string }
    private var isCurrentSnippetRTFD: Bool { baselineContext?.snippet.isRTFDFormatted == true }

    var currentDraft: SnippetInspectorDraft {
        if let baseline = baselineContext?.snippet, baseline.isRTFDFormatted {
            if rtfdLoadFailed {
                return SnippetInspectorDraft(
                    title: titleField.stringValue,
                    triggerKeyword: triggerField.stringValue,
                    replacementText: baseline.replacementText,
                    attributedDocument: nil,
                    rtfdData: nil
                )
            }
            let snapshot = NSAttributedString(attributedString: bodyTextView.attributedString())
            return SnippetInspectorDraft(
                title: titleField.stringValue,
                triggerKeyword: triggerField.stringValue,
                replacementText: RTFDRichTextCompiler.plainTextFallback(from: snapshot),
                attributedDocument: snapshot,
                rtfdData: SnippetInspectorDraft.rtfdData(from: snapshot)
            )
        }
        return SnippetInspectorDraft(
            title: titleField.stringValue,
            triggerKeyword: triggerField.stringValue,
            replacementText: bodyTextView.string
        )
    }

    var hasUnsavedChanges: Bool {
        guard editability.isEditable, let baseline = baselineContext?.snippet else { return false }
        return currentDraft.hasChanges(
            comparedTo: baseline,
            baselineRTFDData: loadedRTFDData,
            rtfdLoadFailed: rtfdLoadFailed
        )
    }

    func currentRTFDDataForDirtyCheck() -> Data? {
        guard isCurrentSnippetRTFD, !rtfdLoadFailed else { return nil }
        return SnippetInspectorDraft.rtfdData(from: bodyTextView.attributedString())
    }

    var isShowingSecretPlaceholder: Bool { !secretCard.isHidden }
    var isShowingImagePreview: Bool { !imageCard.isHidden }

    var keyLoopControls: [NSView] {
        guard let baseline = baselineContext else { return [] }
        var views: [NSView] = externalConflictBanner.focusableBannerControls
        if editability.isEditable {
            views.append(titleField)
            views.append(triggerField)
            views.append(bodyTextView)
            if !saveButton.isHidden, saveButton.isEnabled { views.append(saveButton) }
            if !revertButton.isHidden { views.append(revertButton) }
        }
        if !baseline.snippet.isSecret, !advancedEditorButton.isHidden {
            views.append(advancedEditorButton)
        }
        views.append(contentsOf: speechControlBar.keyLoopControls)
        return views
    }

    @discardableResult
    func configurePopoverKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return popoverFocusManager.configure(
            window: targetWindow,
            rootView: isViewLoaded ? view : nil,
            preferredInitialFirstResponder: { [weak self] in self?.keyLoopControls.first },
            sectionsProvider: { [weak self] in
                guard let self else { return [] }
                return [self.keyLoopControls]
            }
        )
    }

    func detachPopoverFocusManager() {
        popoverFocusManager.detach()
    }

    init(
        loc: LocalizationManager = .shared,
        speechController: VoiceSpeechController = .shared,
        accessibilityCoordinator: SnippetManagerAccessibilityCoordinator? = nil
    ) {
        self.loc = loc
        // Resolved here: a default argument runs in a nonisolated context and cannot call the
        // coordinator's main-actor initializer.
        self.accessibilityCoordinator = accessibilityCoordinator ?? SnippetManagerAccessibilityCoordinator()
        self.externalConflictBanner = InspectorConflictBannerView(loc: loc)
        self.speechControlBar = InlineSpeechControlBar(
            compact: false,
            loc: loc,
            speechController: speechController
        )
        self.speechSession = InlineSpeechSessionController(
            controlBar: self.speechControlBar,
            speechController: speechController
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let rtfdMaterializationObserver {
            NotificationCenter.default.removeObserver(rtfdMaterializationObserver)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if rtfdMaterializationObserver == nil {
            rtfdMaterializationObserver = NotificationCenter.default.addObserver(
                forName: RichTextDocumentStore.didMaterializePackageNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                self?.handleRTFDMaterialization(notification)
            }
        }
    }

    override func loadView() {
        let root = ThemedSurfaceView(background: { .clear })
        root.translatesAutoresizingMaskIntoConstraints = false
        root.onPerformKeyEquivalent = { [weak self] event in
            guard let self else { return false }
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if flags == [.option, .command],
               event.keyCode == UInt16(kVK_ANSI_I) || event.charactersIgnoringModifiers?.lowercased() == "i" {
                self.onRequestToggleInspector?()
                return true
            }
            if flags == [.command],
               event.keyCode == UInt16(kVK_ANSI_S) || event.charactersIgnoringModifiers?.lowercased() == "s",
               self.hasUnsavedChanges {
                self.saveTapped()
                return true
            }
            return false
        }

        setupEmptyState(in: root)
        setupInspectorContent(in: root)

        self.view = root
        speechSession.attachTextView(macroPreviewTextView)
        speechSession.onPlayRequested = { [weak self] in
            _ = self?.startSpeechPlaybackIfEligible()
        }
        speechSession.onPlaybackStateChanged = { [weak self] state in
            self?.followAlongLabel.isHidden = !state.isActive
            self?.onKeyLoopNeedsUpdate?()
        }
        speechSession.onVisibilityChanged = { [weak self] isVisible in
            if !isVisible {
                self?.followAlongLabel.isHidden = true
            }
            self?.onKeyLoopNeedsUpdate?()
        }
        speechSession.onPresentationChanged = { [weak self] in
            self?.onKeyLoopNeedsUpdate?()
        }
        display(.empty)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopSpeechPlayback()
        detachPopoverFocusManager()
    }

    private func setupEmptyState(in root: NSView) {
        emptyContainer.translatesAutoresizingMaskIntoConstraints = false
        emptyIconView.translatesAutoresizingMaskIntoConstraints = false
        emptyIconView.image = DevTypeTheme.tintedSymbol(
            "sidebar.right",
            size: 26,
            weight: .light,
            color: DevTypeTheme.textTertiary
        )
        emptyIconView.imageScaling = .scaleProportionallyUpOrDown
        emptyIconView.dtSetAccessibilityElement(false)

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptySubLabel.translatesAutoresizingMaskIntoConstraints = false
        emptySubLabel.alignment = .center
        // Wrapping hints must wrap inside the 310pt inspector, docked or in the popover.
        emptyLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        emptySubLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [emptyIconView, emptyLabel, emptySubLabel])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        emptyContainer.addSubview(stack)
        root.addSubview(emptyContainer)

        NSLayoutConstraint.activate([
            emptyContainer.topAnchor.constraint(equalTo: root.topAnchor),
            emptyContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            emptyContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            emptyContainer.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            stack.centerXAnchor.constraint(equalTo: emptyContainer.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: emptyContainer.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyContainer.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: emptyContainer.trailingAnchor, constant: -18),
            emptyIconView.widthAnchor.constraint(equalToConstant: 28),
            emptyIconView.heightAnchor.constraint(equalToConstant: 28)
        ])
    }

    private func setupInspectorContent(in root: NSView) {
        headerTitleLabel.stringValue = loc.s("inspector.title").uppercased()
        headerTitleLabel.translatesAutoresizingMaskIntoConstraints = false

        dirtyBadge.update(text: loc.s("inspector.unsaved"), tint: DevTypeTheme.statusOrange)
        dirtyBadge.isHidden = true

        saveButton.title = loc.s("editor.save")
        saveButton.controlSize = .small
        saveButton.target = self
        saveButton.action = #selector(saveTapped)
        saveButton.isHidden = true
        saveButton.toolTip = loc.s("inspector.save.tooltip")
        saveButton.setAccessibilityLabel(loc.s("editor.save"))
        saveButton.setAccessibilityHelp(loc.s("inspector.save.tooltip"))

        revertButton.title = loc.s("inspector.revert")
        revertButton.controlSize = .small
        revertButton.target = self
        revertButton.action = #selector(revertTapped)
        revertButton.isHidden = true
        revertButton.toolTip = loc.s("inspector.revert.tooltip")
        revertButton.setAccessibilityLabel(loc.s("inspector.revert"))
        revertButton.setAccessibilityHelp(loc.s("inspector.revert.tooltip"))

        advancedEditorButton.title = loc.s("inspector.advancedEditor")
        advancedEditorButton.controlSize = .small
        advancedEditorButton.target = self
        advancedEditorButton.action = #selector(advancedEditorTapped)
        advancedEditorButton.setAccessibilityLabel(loc.s("inspector.advancedEditor"))

        let headerRow = NSStackView(views: [headerTitleLabel, dirtyBadge])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // External conflict banner
        externalConflictBanner.reloadButton.target = self
        externalConflictBanner.reloadButton.action = #selector(reloadExternalTapped)

        // Read-only notice banner
        readOnlyBanner.translatesAutoresizingMaskIntoConstraints = false
        readOnlyBanner.isHidden = true
        readOnlyBannerLabel.translatesAutoresizingMaskIntoConstraints = false
        readOnlyBanner.addSubview(readOnlyBannerLabel)
        NSLayoutConstraint.activate([
            readOnlyBannerLabel.topAnchor.constraint(equalTo: readOnlyBanner.topAnchor, constant: 8),
            readOnlyBannerLabel.leadingAnchor.constraint(equalTo: readOnlyBanner.leadingAnchor, constant: 10),
            readOnlyBannerLabel.trailingAnchor.constraint(equalTo: readOnlyBanner.trailingAnchor, constant: -10),
            readOnlyBannerLabel.bottomAnchor.constraint(equalTo: readOnlyBanner.bottomAnchor, constant: -8)
        ])

        // Metadata
        groupBadge.maximumWidth = 140
        scopeBadge.maximumWidth = 140
        scopeBadge.isHidden = true
        metadataStack.orientation = .horizontal
        metadataStack.alignment = .centerY
        metadataStack.spacing = 6
        metadataStack.translatesAutoresizingMaskIntoConstraints = false
        metadataStack.addArrangedSubview(groupBadge)
        metadataStack.addArrangedSubview(scopeBadge)

        tagsLabel.translatesAutoresizingMaskIntoConstraints = false
        tagsLabel.isHidden = true

        // Title field
        titleCaption.stringValue = loc.s("editor.name").uppercased()
        titleCaption.translatesAutoresizingMaskIntoConstraints = false
        titleField.translatesAutoresizingMaskIntoConstraints = false
        titleField.setThemedPlaceholder(loc.s("editor.untitled"))
        titleField.delegate = self
        titleField.setAccessibilityLabel(loc.s("editor.name"))

        // Trigger field
        triggerCaption.stringValue = loc.s("editor.trigger").uppercased()
        triggerCaption.translatesAutoresizingMaskIntoConstraints = false
        triggerField.translatesAutoresizingMaskIntoConstraints = false
        triggerField.setThemedPlaceholder(loc.s("editor.trigger.placeholder"))
        triggerField.delegate = self
        triggerField.setAccessibilityLabel(loc.s("editor.trigger"))

        effectiveTriggerLabel.translatesAutoresizingMaskIntoConstraints = false
        effectiveTriggerLabel.isHidden = true

        triggerAliasesLabel.translatesAutoresizingMaskIntoConstraints = false
        triggerAliasesLabel.isHidden = true

        triggerErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        triggerErrorLabel.isHidden = true

        // Body text view
        bodyCaption.stringValue = loc.s("editor.replacement").uppercased()
        bodyCaption.translatesAutoresizingMaskIntoConstraints = false

        bodyContainer.translatesAutoresizingMaskIntoConstraints = false
        bodyScrollView.translatesAutoresizingMaskIntoConstraints = false
        bodyScrollView.hasVerticalScroller = true
        bodyScrollView.autohidesScrollers = true
        bodyScrollView.borderType = .noBorder
        bodyScrollView.drawsBackground = false

        bodyTextView.isRichText = false
        bodyTextView.allowsUndo = true
        bodyTextView.isAutomaticQuoteSubstitutionEnabled = false
        bodyTextView.isAutomaticDashSubstitutionEnabled = false
        bodyTextView.isAutomaticTextReplacementEnabled = false
        bodyTextView.drawsBackground = false
        bodyTextView.textColor = DevTypeTheme.textPrimary
        bodyTextView.insertionPointColor = DevTypeTheme.accent
        bodyTextView.textContainerInset = NSSize(width: 6, height: 6)
        bodyTextView.isHorizontallyResizable = false
        bodyTextView.isVerticallyResizable = true
        bodyTextView.autoresizingMask = [.width]
        bodyTextView.textContainer?.widthTracksTextView = true
        bodyTextView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        bodyTextView.delegate = self
        bodyTextView.setAccessibilityLabel(loc.s("editor.replacement"))
        bodyScrollView.documentView = bodyTextView
        bodyContainer.addSubview(bodyScrollView)

        NSLayoutConstraint.activate([
            bodyScrollView.topAnchor.constraint(equalTo: bodyContainer.topAnchor, constant: 2),
            bodyScrollView.leadingAnchor.constraint(equalTo: bodyContainer.leadingAnchor, constant: 2),
            bodyScrollView.trailingAnchor.constraint(equalTo: bodyContainer.trailingAnchor, constant: -2),
            bodyScrollView.bottomAnchor.constraint(equalTo: bodyContainer.bottomAnchor, constant: -2),
            bodyContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 140)
        ])

        bodyErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        bodyErrorLabel.isHidden = true

        // Secret card
        secretCard.translatesAutoresizingMaskIntoConstraints = false
        secretCard.isHidden = true
        let lockIcon = NSImageView()
        lockIcon.translatesAutoresizingMaskIntoConstraints = false
        lockIcon.image = DevTypeTheme.tintedSymbol("lock.shield.fill", size: 22, weight: .medium, color: DevTypeTheme.accent)
        lockIcon.dtSetAccessibilityElement(false)
        secretMaskLabel.translatesAutoresizingMaskIntoConstraints = false
        secretMaskLabel.alignment = .center
        secretNoticeLabel.translatesAutoresizingMaskIntoConstraints = false
        secretNoticeLabel.alignment = .center
        let secretStack = NSStackView(views: [lockIcon, secretMaskLabel, secretNoticeLabel])
        secretStack.orientation = .vertical
        secretStack.alignment = .centerX
        secretStack.spacing = 6
        secretStack.translatesAutoresizingMaskIntoConstraints = false
        secretCard.addSubview(secretStack)
        NSLayoutConstraint.activate([
            lockIcon.widthAnchor.constraint(equalToConstant: 24),
            lockIcon.heightAnchor.constraint(equalToConstant: 24),
            secretStack.topAnchor.constraint(equalTo: secretCard.topAnchor, constant: 16),
            secretStack.leadingAnchor.constraint(equalTo: secretCard.leadingAnchor, constant: 12),
            secretStack.trailingAnchor.constraint(equalTo: secretCard.trailingAnchor, constant: -12),
            secretStack.bottomAnchor.constraint(equalTo: secretCard.bottomAnchor, constant: -16)
        ])

        // Image preview card
        imageCard.translatesAutoresizingMaskIntoConstraints = false
        imageCard.isHidden = true
        imagePreviewView.translatesAutoresizingMaskIntoConstraints = false
        imagePreviewView.imageScaling = .scaleProportionallyDown
        imagePreviewView.wantsLayer = true
        imagePreviewView.layer?.cornerRadius = 6
        imagePreviewView.layer?.masksToBounds = true
        imagePreviewView.dtSetAccessibilityElement(false)
        imagePathLabel.translatesAutoresizingMaskIntoConstraints = false
        imagePathLabel.alignment = .center
        imagePathLabel.lineBreakMode = .byTruncatingMiddle
        let imageStack = NSStackView(views: [imagePreviewView, imagePathLabel])
        imageStack.orientation = .vertical
        imageStack.alignment = .centerX
        imageStack.spacing = 6
        imageStack.translatesAutoresizingMaskIntoConstraints = false
        imageCard.addSubview(imageStack)
        NSLayoutConstraint.activate([
            imagePreviewView.widthAnchor.constraint(lessThanOrEqualToConstant: Self.imagePreviewEdge),
            imagePreviewView.heightAnchor.constraint(lessThanOrEqualToConstant: Self.imagePreviewEdge),
            imageStack.topAnchor.constraint(equalTo: imageCard.topAnchor, constant: 12),
            imageStack.leadingAnchor.constraint(equalTo: imageCard.leadingAnchor, constant: 12),
            imageStack.trailingAnchor.constraint(equalTo: imageCard.trailingAnchor, constant: -12),
            imageStack.bottomAnchor.constraint(equalTo: imageCard.bottomAnchor, constant: -12)
        ])

        // Rendered macro preview strip + inline speech bar
        speechControlBar.translatesAutoresizingMaskIntoConstraints = false
        speechControlBar.isHidden = true

        macroPreviewCaption.stringValue = loc.s("inspector.preview.caption").uppercased()
        macroPreviewCaption.translatesAutoresizingMaskIntoConstraints = false
        followAlongLabel.stringValue = loc.s("voice.inline.followAlong")
        followAlongLabel.translatesAutoresizingMaskIntoConstraints = false
        followAlongLabel.alignment = .right
        followAlongLabel.isHidden = true
        let previewHeaderSpacer = NSView()
        previewHeaderSpacer.translatesAutoresizingMaskIntoConstraints = false
        previewHeaderSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        macroPreviewHeaderRow.orientation = .horizontal
        macroPreviewHeaderRow.alignment = .centerY
        macroPreviewHeaderRow.spacing = 6
        macroPreviewHeaderRow.translatesAutoresizingMaskIntoConstraints = false
        macroPreviewHeaderRow.addArrangedSubview(macroPreviewCaption)
        macroPreviewHeaderRow.addArrangedSubview(previewHeaderSpacer)
        macroPreviewHeaderRow.addArrangedSubview(followAlongLabel)

        macroPreviewCard.translatesAutoresizingMaskIntoConstraints = false
        macroPreviewScrollView.translatesAutoresizingMaskIntoConstraints = false
        macroPreviewScrollView.hasVerticalScroller = true
        macroPreviewScrollView.autohidesScrollers = true
        macroPreviewScrollView.borderType = .noBorder
        macroPreviewScrollView.drawsBackground = false

        macroPreviewTextView.isEditable = false
        macroPreviewTextView.isSelectable = true
        macroPreviewTextView.isRichText = false
        macroPreviewTextView.drawsBackground = false
        macroPreviewTextView.textColor = DevTypeTheme.textSecondary
        macroPreviewTextView.textContainerInset = NSSize(width: 4, height: 4)
        macroPreviewTextView.isHorizontallyResizable = false
        macroPreviewTextView.isVerticallyResizable = true
        macroPreviewTextView.autoresizingMask = [.width]
        macroPreviewTextView.textContainer?.widthTracksTextView = true
        macroPreviewTextView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        macroPreviewTextView.setAccessibilityLabel(loc.s("inspector.preview.caption"))
        macroPreviewScrollView.documentView = macroPreviewTextView
        macroPreviewCard.addSubview(macroPreviewScrollView)
        NSLayoutConstraint.activate([
            macroPreviewScrollView.topAnchor.constraint(equalTo: macroPreviewCard.topAnchor, constant: 4),
            macroPreviewScrollView.leadingAnchor.constraint(equalTo: macroPreviewCard.leadingAnchor, constant: 6),
            macroPreviewScrollView.trailingAnchor.constraint(equalTo: macroPreviewCard.trailingAnchor, constant: -6),
            macroPreviewScrollView.bottomAnchor.constraint(equalTo: macroPreviewCard.bottomAnchor, constant: -4),
            macroPreviewCard.heightAnchor.constraint(greaterThanOrEqualToConstant: 72),
            macroPreviewCard.heightAnchor.constraint(lessThanOrEqualToConstant: 140)
        ])

        // Main vertical stack inside scroll view
        formStack.orientation = .vertical
        formStack.alignment = .leading
        formStack.spacing = 8
        formStack.translatesAutoresizingMaskIntoConstraints = false
        for sub in [
            headerRow,
            actionRow,
            externalConflictBanner,
            readOnlyBanner,
            metadataStack,
            tagsLabel,
            titleCaption,
            titleField,
            triggerCaption,
            triggerField,
            effectiveTriggerLabel,
            triggerAliasesLabel,
            triggerErrorLabel,
            bodyCaption,
            bodyContainer,
            secretCard,
            imageCard,
            bodyErrorLabel,
            speechControlBar,
            macroPreviewHeaderRow,
            macroPreviewCard
        ] {
            formStack.addArrangedSubview(sub)
        }

        contentDoc.translatesAutoresizingMaskIntoConstraints = false
        contentDoc.addSubview(formStack)

        contentScroll.translatesAutoresizingMaskIntoConstraints = false
        contentScroll.hasVerticalScroller = true
        contentScroll.autohidesScrollers = true
        contentScroll.borderType = .noBorder
        contentScroll.drawsBackground = false
        contentScroll.documentView = contentDoc
        root.addSubview(contentScroll)

        NSLayoutConstraint.activate([
            contentScroll.topAnchor.constraint(equalTo: root.topAnchor),
            contentScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            contentDoc.topAnchor.constraint(equalTo: contentScroll.contentView.topAnchor),
            contentDoc.leadingAnchor.constraint(equalTo: contentScroll.contentView.leadingAnchor),
            contentDoc.widthAnchor.constraint(equalTo: contentScroll.widthAnchor),

            formStack.topAnchor.constraint(equalTo: contentDoc.topAnchor, constant: 12),
            formStack.leadingAnchor.constraint(equalTo: contentDoc.leadingAnchor, constant: 12),
            formStack.trailingAnchor.constraint(equalTo: contentDoc.trailingAnchor, constant: -12),
            formStack.bottomAnchor.constraint(equalTo: contentDoc.bottomAnchor, constant: -12),

            actionRow.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            externalConflictBanner.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            readOnlyBanner.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            titleField.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            triggerField.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            effectiveTriggerLabel.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            triggerAliasesLabel.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            triggerErrorLabel.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            bodyContainer.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            secretCard.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            imageCard.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            bodyErrorLabel.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            speechControlBar.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            macroPreviewHeaderRow.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            macroPreviewCard.widthAnchor.constraint(equalTo: formStack.widthAnchor),
            tagsLabel.widthAnchor.constraint(equalTo: formStack.widthAnchor)
        ])
    }

    // MARK: - Public API

    @discardableResult
    func startSpeechPlaybackIfEligible() -> Bool {
        guard let snippet = baselineContext?.snippet,
              !snippet.isSecret,
              !snippet.isImageSnippet,
              !snippet.isAITransformSnippet,
              !speechControlBar.isHidden else {
            return false
        }
        var snippetToSpeak = snippet
        if hasUnsavedChanges {
            snippetToSpeak.replacementText = isCurrentSnippetRTFD
                ? RTFDRichTextCompiler.plainTextFallback(from: bodyTextView.attributedString())
                : bodyTextView.string
        }
        return speechSession.play(snippet: snippetToSpeak) != nil
    }

    func stopSpeechPlayback() {
        speechSession.stop()
        followAlongLabel.isHidden = true
    }

    func display(_ selection: SelectionDisplay) {
        _ = view
        switch selection {
        case .empty:
            stopSpeechPlayback()
            speechSession.setContentEligibility(isVisible: false, isPlayable: false)
            baselineContext = nil
            hasExternalConflict = false
            setExternalConflictBannerVisible(false)
            resetBodyTextViewToPlainText()
            currentImagePath = ""
            effectiveTriggerLabel.stringValue = ""
            effectiveTriggerLabel.isHidden = true
            contentScroll.isHidden = true
            emptyContainer.isHidden = false
            emptyLabel.stringValue = loc.s("inspector.empty.title")
            emptySubLabel.stringValue = loc.s("inspector.empty.subtitle")
        case .multiple(let count):
            stopSpeechPlayback()
            speechSession.setContentEligibility(isVisible: false, isPlayable: false)
            baselineContext = nil
            hasExternalConflict = false
            setExternalConflictBannerVisible(false)
            resetBodyTextViewToPlainText()
            currentImagePath = ""
            effectiveTriggerLabel.stringValue = ""
            effectiveTriggerLabel.isHidden = true
            contentScroll.isHidden = true
            emptyContainer.isHidden = false
            emptyLabel.stringValue = loc.s("manager.bulk.selected", count)
            emptySubLabel.stringValue = loc.s("inspector.multi.subtitle")
        case .single(let context):
            loadContext(context, forceReload: true)
        }
        onKeyLoopNeedsUpdate?()
    }

    /// Reconciles an external `SnippetStore` reload with the currently inspected snippet.
    ///
    /// If the user has unsaved inline edits, the draft is NEVER silently overwritten:
    /// - If the underlying snippet did not change, the draft continues undisturbed.
    /// - If the underlying snippet changed externally, a non-destructive reload banner appears.
    func reconcileExternalUpdate(_ context: Context) {
        _ = view
        defer { onKeyLoopNeedsUpdate?() }
        guard let existing = baselineContext, existing.snippet.id == context.snippet.id else {
            loadContext(context, forceReload: true)
            return
        }
        if hasUnsavedChanges {
            if existing.snippet != context.snippet {
                hasExternalConflict = true
                setExternalConflictBannerVisible(true)
            }
            groupBadge.update(text: context.groupName, tint: DevTypeTheme.accent)
            updateEffectiveTriggerPreview()
            return
        }
        loadContext(context, forceReload: true)
    }

    /// Evaluates the current inline draft against the latest library groups.
    func validateCurrentDraft() -> SnippetInspectorValidationResult? {
        guard editability.isEditable, let context = baselineContext else { return nil }
        return SnippetInspectorValidator.validate(
            draft: currentDraft,
            baseline: context.snippet,
            groupID: context.groupID,
            groups: groupsProvider?() ?? []
        )
    }

    /// Builds the pending commit if the inspector has valid unsaved edits ready to commit.
    func pendingValidCommit() -> PendingCommit? {
        guard hasUnsavedChanges,
              let baseline = baselineContext?.snippet,
              let validation = validateCurrentDraft(),
              validation.isValid else {
            return nil
        }
        let draft = currentDraft
        if baseline.isRTFDFormatted {
            let plan = SnippetEditorController.rtfdSavePlan(
                existingRTFDPath: baseline.rtfdPath,
                loadFailed: rtfdLoadFailed,
                loadedData: loadedRTFDData,
                currentData: draft.rtfdData
            )
            let updated = draft.applying(
                to: baseline,
                rtfdPlan: plan,
                rtfdLoadFailed: rtfdLoadFailed,
                loc: loc
            )
            let pendingDoc: NSAttributedString? = (plan == .stageNew) ? draft.attributedDocument : nil
            return PendingCommit(
                original: baseline,
                updated: updated,
                pendingRTFDDocument: pendingDoc
            )
        }
        let updated = draft.applying(to: baseline, loc: loc)
        return PendingCommit(
            original: baseline,
            updated: updated,
            pendingRTFDDocument: nil
        )
    }

    /// Clears dirty state immediately after handing off a committed edit to the manager.
    func markCommitted(_ updated: SnippetModel) {
        guard let existing = baselineContext, existing.snippet.id == updated.id else { return }
        baselineContext = Context(snippet: updated, groupName: existing.groupName, groupID: existing.groupID)
        if updated.isRTFDFormatted, !rtfdLoadFailed {
            loadedRTFDData = currentRTFDDataForDirtyCheck()
        }
        hasExternalConflict = false
        setExternalConflictBannerVisible(false)
        updateDirtyAndValidationUI()
    }

    /// Discards any unsaved inline edits and restores the baseline snippet values.
    func discardChanges() {
        guard let baselineContext else { return }
        loadContext(baselineContext, forceReload: true)
    }

    private func loadContext(_ context: Context, forceReload: Bool) {
        guard forceReload || baselineContext?.snippet != context.snippet else { return }
        if baselineContext?.snippet.id != context.snippet.id {
            stopSpeechPlayback()
        }
        isApplyingModel = true
        defer { isApplyingModel = false }

        baselineContext = context
        hasExternalConflict = false
        setExternalConflictBannerVisible(false)

        let snippet = context.snippet
        editability = SnippetInspectorPolicy.editability(for: snippet)

        emptyContainer.isHidden = true
        contentScroll.isHidden = false

        // Metadata
        groupBadge.update(text: context.groupName, tint: DevTypeTheme.accent)
        let scope = SnippetAppScope(
            includeApps: snippet.includeApps,
            excludeApps: snippet.excludeApps,
            includeWindowTitles: snippet.includeWindowTitles,
            excludeWindowTitles: snippet.excludeWindowTitles,
            includeURLs: snippet.includeURLs,
            excludeURLs: snippet.excludeURLs
        )
        if scope.isScoped {
            scopeBadge.update(text: SnippetAppScopeSummary.chipTitle(scope: scope, loc: loc), tint: DevTypeTheme.statusBlue)
            scopeBadge.isHidden = false
        } else {
            scopeBadge.isHidden = true
        }

        let cleanedTags = snippet.tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanedTags.isEmpty {
            tagsLabel.stringValue = cleanedTags.map { "#\($0)" }.joined(separator: "  ")
            tagsLabel.isHidden = false
        } else {
            tagsLabel.stringValue = ""
            tagsLabel.isHidden = true
        }

        // Read-only notice & Advanced Editor button
        let advancedWasHidden = advancedEditorButton.isHidden
        advancedEditorButton.isHidden = snippet.isSecret
        if advancedWasHidden != advancedEditorButton.isHidden {
            actionRow.invalidateLayout()
        }
        updateReadOnlyBannerForEditability()

        // Fields
        titleField.stringValue = snippet.title
        triggerField.stringValue = snippet.triggerKeyword
        if let fieldEditor = titleField.currentEditor() {
            fieldEditor.string = snippet.title
        }
        if let fieldEditor = triggerField.currentEditor() {
            fieldEditor.string = snippet.triggerKeyword
        }
        titleField.isEditable = editability.isEditable
        triggerField.isEditable = editability.isEditable
        titleField.isEnabled = editability.isEditable
        triggerField.isEnabled = editability.isEditable
        updateEffectiveTriggerPreview()

        if snippet.isSecret {
            stopSpeechPlayback()
            speechSession.setContentEligibility(isVisible: false, isPlayable: false)
            resetBodyTextViewToPlainText()
            currentImagePath = ""
            bodyContainer.isHidden = true
            imageCard.isHidden = true
            secretCard.isHidden = false
            macroPreviewHeaderRow.isHidden = true
            macroPreviewCard.isHidden = true
            macroPreviewTextView.string = ""
            bodyTextView.string = ""
            bodyTextView.isEditable = false
            secretMaskLabel.stringValue = snippet.maskedReplacement
            secretNoticeLabel.stringValue = loc.s("search.preview.secretNotice")
        } else if snippet.isImageSnippet {
            stopSpeechPlayback()
            speechSession.setContentEligibility(isVisible: false, isPlayable: false)
            resetBodyTextViewToPlainText()
            bodyContainer.isHidden = true
            secretCard.isHidden = true
            imageCard.isHidden = false
            macroPreviewHeaderRow.isHidden = true
            macroPreviewCard.isHidden = true
            macroPreviewTextView.string = ""
            bodyTextView.string = ""
            bodyTextView.isEditable = false
            loadImagePreview(for: snippet.imagePath, in: snippet.mountOrigin?.imagesDirectory)
        } else if snippet.isRTFDFormatted {
            currentImagePath = ""
            secretCard.isHidden = true
            imageCard.isHidden = true
            bodyContainer.isHidden = false
            macroPreviewHeaderRow.isHidden = false
            macroPreviewCard.isHidden = false
            configureBodyTextViewForRTFD(snippet: snippet)
            bodyUndoManager.removeAllActions()
        } else {
            currentImagePath = ""
            secretCard.isHidden = true
            imageCard.isHidden = true
            bodyContainer.isHidden = false
            macroPreviewHeaderRow.isHidden = false
            macroPreviewCard.isHidden = false
            resetBodyTextViewToPlainText()
            bodyTextView.string = snippet.replacementText
            bodyTextView.isEditable = editability.isEditable
            bodyUndoManager.removeAllActions()
            updateMacroPreview(for: snippet.replacementText)
        }

        updateDirtyAndValidationUI()
    }

    private func loadImagePreview(for path: String, in directory: URL? = nil) {
        currentImagePath = path
        imagePathLabel.stringValue = (path as NSString).lastPathComponent
        if let cached = SnippetThumbnailCache.shared.thumbnail(
            for: path,
            in: directory,
            edge: Self.imagePreviewEdge,
            completion: { [weak self] image in
                guard let self, self.currentImagePath == path else { return }
                self.imagePreviewView.image = image
            }
        ) {
            imagePreviewView.image = cached
        } else {
            imagePreviewView.image = DevTypeTheme.symbol(
                "photo",
                size: 32,
                weight: .regular,
                color: DevTypeTheme.textTertiary
            )
        }
    }

    private func updateEffectiveTriggerPreview() {
        guard let context = baselineContext else {
            effectiveTriggerLabel.stringValue = ""
            effectiveTriggerLabel.isHidden = true
            triggerAliasesLabel.stringValue = ""
            triggerAliasesLabel.isHidden = true
            return
        }

        let groups = groupsProvider?() ?? []
        let tree = SnippetGroupTree(groups: groups)

        // Effective primary trigger preview (shown only when group affixes compose onto the trigger).
        let rawTrigger = triggerField.stringValue.trimmingCharacters(in: .whitespaces)
        if let groupID = context.groupID,
           !context.snippet.isSecret,
           !context.snippet.isRegexTrigger,
           !context.snippet.ignoreGroupAffixes,
           !rawTrigger.isEmpty {
            let affixes = tree.resolvedAffixes(for: groupID)
            if !affixes.prefix.isEmpty || !affixes.suffix.isEmpty {
                var draftSnippet = context.snippet
                draftSnippet.triggerKeyword = rawTrigger
                let effective = tree.effectiveTrigger(for: draftSnippet, in: groupID)
                effectiveTriggerLabel.stringValue = loc.s("groupeditor.affixes.effectivePreview", effective)
                effectiveTriggerLabel.isHidden = false
            } else {
                effectiveTriggerLabel.stringValue = ""
                effectiveTriggerLabel.isHidden = true
            }
        } else {
            effectiveTriggerLabel.stringValue = ""
            effectiveTriggerLabel.isHidden = true
        }

        // Read-only trigger aliases (resolved through group affixes from baseline snippet so
        // inline edits that collide with an alias still reveal the conflicting alias).
        let snippet = context.snippet
        guard !snippet.triggerKeyword.isEmpty,
              !snippet.triggerAliases.isEmpty,
              !snippet.isSecret,
              snippet.isLiteralTrigger else {
            triggerAliasesLabel.stringValue = ""
            triggerAliasesLabel.isHidden = true
            return
        }

        let resolvedTriggers: [String]
        let primaryTrigger: String
        if let groupID = context.groupID {
            resolvedTriggers = tree.effectiveTriggers(for: snippet, in: groupID)
            primaryTrigger = tree.effectiveTrigger(for: snippet, in: groupID)
        } else {
            resolvedTriggers = snippet.allTriggers
            primaryTrigger = snippet.triggerKeyword
        }

        var seen: Set<String> = [primaryTrigger]
        var resolvedAliases: [String] = []
        for trigger in resolvedTriggers {
            let trimmed = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            resolvedAliases.append(trimmed)
        }

        if resolvedAliases.isEmpty {
            triggerAliasesLabel.stringValue = ""
            triggerAliasesLabel.isHidden = true
        } else {
            triggerAliasesLabel.stringValue = "\(loc.s("ax.editor.aliases")): \(resolvedAliases.joined(separator: ", "))"
            triggerAliasesLabel.isHidden = false
        }
    }

    private func updateMacroPreview(for text: String) {
        let rendered = MacroPreview.render(text)
        let displayText = rendered.isEmpty ? loc.s("inspector.preview.empty") : rendered
        if macroPreviewTextView.string != displayText {
            speechSession.clearHighlight()
            macroPreviewTextView.string = displayText
            macroPreviewTextView.scrollToBeginningOfDocument(nil)
        }
        let isEligibleSnippet = baselineContext.map {
            !$0.snippet.isSecret && !$0.snippet.isImageSnippet && !$0.snippet.isAITransformSnippet
        } ?? false
        let hasSpeakableText = !rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canSpeak = isEligibleSnippet && hasSpeakableText
        speechSession.setContentEligibility(isVisible: canSpeak, isPlayable: canSpeak)
    }

    private func setExternalConflictBannerVisible(_ visible: Bool) {
        let wasHidden = externalConflictBanner.isHidden
        externalConflictBanner.isHidden = !visible
        externalConflictBanner.dtSetAccessibilityElement(visible)
        accessibilityCoordinator.syncAlertBanner(externalConflictBanner)
        if wasHidden != externalConflictBanner.isHidden {
            onDraftStateChanged?()
        }
    }

    private func updateReadOnlyBannerForEditability() {
        if let reason = editability.readOnlyReason {
            readOnlyBannerLabel.stringValue = loc.s(reason.localizationKey)
            readOnlyBanner.isHidden = false
        } else {
            readOnlyBannerLabel.stringValue = ""
            readOnlyBanner.isHidden = true
        }
    }

    private func updateDirtyAndValidationUI() {
        let dirty = hasUnsavedChanges
        let actionVisibilityChanged = saveButton.isHidden != !dirty || revertButton.isHidden != !dirty
        dirtyBadge.isHidden = !dirty
        saveButton.isHidden = !dirty
        revertButton.isHidden = !dirty
        if actionVisibilityChanged {
            actionRow.invalidateLayout()
        }

        guard editability.isEditable, dirty, let validation = validateCurrentDraft() else {
            triggerValidationFeedback.clear()
            bodyValidationFeedback.clear()
            bodyContainer.borderColorProvider = { DevTypeTheme.hairline }
            saveButton.isEnabled = false
            return
        }

        let triggerError = validation.triggerErrorMessage(loc: loc)
        if let triggerError {
            triggerValidationFeedback.showError(
                triggerError,
                textColor: DevTypeTheme.accentBright,
                announce: false
            )
        } else if !triggerErrorLabel.isHidden || !triggerErrorLabel.stringValue.isEmpty {
            triggerValidationFeedback.clear()
        }

        let bodyError = validation.bodyErrorMessage(loc: loc)
        if let bodyError {
            bodyValidationFeedback.showError(
                bodyError,
                textColor: DevTypeTheme.accentBright,
                announce: false
            )
            bodyContainer.borderColorProvider = { DevTypeTheme.accentBright.withAlphaComponent(0.70) }
        } else {
            if !bodyErrorLabel.isHidden || !bodyErrorLabel.stringValue.isEmpty {
                bodyValidationFeedback.clear()
            }
            bodyContainer.borderColorProvider = { DevTypeTheme.hairline }
        }

        if let firstError = triggerError ?? bodyError {
            accessibilityCoordinator.announcementCoordinator.announceCoalesced(
                firstError,
                priority: .high,
                deduplicate: true
            )
        } else {
            accessibilityCoordinator.announcementCoordinator.reset(clearHistory: true)
        }

        saveButton.isEnabled = validation.isValid
    }

    // MARK: - Actions

    @objc func saveTapped() {
        guard let commit = pendingValidCommit() else {
            updateDirtyAndValidationUI()
            announceAndFocusFirstValidationFailure()
            return
        }
        onRequestSave?(commit, nil)
    }

    private func announceAndFocusFirstValidationFailure() {
        guard editability.isEditable, hasUnsavedChanges, let validation = validateCurrentDraft() else {
            return
        }
        if let triggerError = validation.triggerErrorMessage(loc: loc) {
            accessibilityCoordinator.announceValidationError(triggerError)
            view.window?.makeFirstResponder(triggerField)
            return
        }
        if let bodyError = validation.bodyErrorMessage(loc: loc) {
            accessibilityCoordinator.announceValidationError(bodyError)
            view.window?.makeFirstResponder(bodyTextView)
        }
    }

    @objc private func revertTapped() {
        discardChanges()
        onDraftStateChanged?()
    }

    @objc private func reloadExternalTapped() {
        guard let id = inspectedSnippetID,
              let groups = groupsProvider?() else { return }
        for group in groups {
            if let fresh = group.snippets.first(where: { $0.id == id }) {
                loadContext(Context(snippet: fresh, groupName: group.name, groupID: group.id), forceReload: true)
                onDraftStateChanged?()
                return
            }
        }
    }

    @objc private func advancedEditorTapped() {
        guard let snippet = baselineContext?.snippet, !snippet.isSecret else { return }
        onRequestAdvancedEditor?(snippet)
    }

    override func cancelOperation(_ sender: Any?) {
        _ = handleEscapeCommand()
    }

    @discardableResult
    func handleEscapeCommand() -> Bool {
        if hasUnsavedChanges {
            revertTapped()
            return true
        }
        if let onRequestDismissPopover {
            onRequestDismissPopover()
            return true
        }
        return false
    }

    // MARK: - Delegates

    func controlTextDidChange(_ obj: Notification) {
        guard !isApplyingModel else { return }
        updateEffectiveTriggerPreview()
        updateDirtyAndValidationUI()
        onDraftStateChanged?()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            return handleEscapeCommand()
        }
        return false
    }

    func undoManager(for view: NSTextView) -> UndoManager? {
        view === bodyTextView ? bodyUndoManager : nil
    }

    func textDidChange(_ notification: Notification) {
        guard !isApplyingModel else { return }
        if speechSession.isActive {
            stopSpeechPlayback()
        }
        let previewSource = isCurrentSnippetRTFD
            ? RTFDRichTextCompiler.plainTextFallback(from: bodyTextView.attributedString())
            : bodyTextView.string
        updateMacroPreview(for: previewSource)
        updateDirtyAndValidationUI()
        onDraftStateChanged?()
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            return handleEscapeCommand()
        }
        return ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(commandSelector, in: textView)
    }

    // MARK: - Inline RTFD Support

    private func resetBodyTextViewToPlainText() {
        loadedRTFDData = nil
        rtfdLoadFailed = false
        bodyTextView.onValidatedRichTextPaste = nil
        bodyTextView.isRichText = false
        bodyTextView.importsGraphics = false
        bodyTextView.usesFontPanel = false
        bodyTextView.preservesAttributedFonts = false
        bodyTextView.font = DevTypeTheme.mono(.callout)
        bodyTextView.textColor = DevTypeTheme.textPrimary
        bodyTextView.typingAttributes = [
            .font: DevTypeTheme.mono(.callout),
            .foregroundColor: DevTypeTheme.textPrimary
        ]
    }

    private func defaultRichTextTypingAttributes() -> [NSAttributedString.Key: Any] {
        [
            .font: DevTypeTheme.font(.body),
            .foregroundColor: DevTypeTheme.textPrimary
        ]
    }

    private func configureBodyTextViewForRTFD(snippet: SnippetModel) {
        bodyTextView.preservesAttributedFonts = true
        bodyTextView.isRichText = true
        bodyTextView.importsGraphics = true
        bodyTextView.allowsUndo = true

        if let loaded = richTextStore.loadAttributedString(
            path: snippet.rtfdPath,
            in: snippet.mountOrigin?.richTextDirectory
        ) {
            bodyTextView.textStorage?.setAttributedString(loaded)
            if bodyTextView.attributedString().length == 0 {
                bodyTextView.typingAttributes = defaultRichTextTypingAttributes()
            }
            rtfdLoadFailed = false
            loadedRTFDData = currentRTFDDataForDirtyCheck()
            bodyTextView.isEditable = editability.isEditable
            bodyTextView.usesFontPanel = editability.isEditable
            wireValidatedRichTextPaste(enabled: editability.isEditable)
            updateMacroPreview(for: RTFDRichTextCompiler.plainTextFallback(from: bodyTextView.attributedString()))
        } else {
            rtfdLoadFailed = true
            loadedRTFDData = nil
            bodyTextView.usesFontPanel = false
            bodyTextView.onValidatedRichTextPaste = nil
            bodyTextView.typingAttributes = defaultRichTextTypingAttributes()
            bodyTextView.string = snippet.replacementText
            bodyTextView.isEditable = false
            let message = loc.s("inspector.readonly.rtfdLoadFailed")
            readOnlyBannerLabel.stringValue = message
            readOnlyBanner.isHidden = false
            accessibilityCoordinator.announcementCoordinator.announceImmediate(
                message,
                priority: .high,
                deduplicate: false
            )
            updateMacroPreview(for: snippet.replacementText)
        }
    }

    private func wireValidatedRichTextPaste(enabled: Bool) {
        if enabled {
            bodyTextView.onValidatedRichTextPaste = { [weak self] pasteboard, range in
                self?.handleRichTextPaste(from: pasteboard, at: range) ?? false
            }
        } else {
            bodyTextView.onValidatedRichTextPaste = nil
        }
    }

    private func handleRTFDMaterialization(_ notification: Notification) {
        guard let snippet = baselineContext?.snippet,
              snippet.isRTFDFormatted,
              !snippet.rtfdPath.isEmpty,
              rtfdLoadFailed || !hasUnsavedChanges,
              let path = notification.userInfo?["path"] as? String,
              path == snippet.rtfdPath,
              let loaded = richTextStore.loadAttributedString(path: path) else {
            return
        }
        isApplyingModel = true
        bodyTextView.preservesAttributedFonts = true
        bodyTextView.isRichText = true
        bodyTextView.importsGraphics = true
        bodyTextView.textStorage?.setAttributedString(loaded)
        if bodyTextView.attributedString().length == 0 {
            bodyTextView.typingAttributes = defaultRichTextTypingAttributes()
        }
        rtfdLoadFailed = false
        loadedRTFDData = currentRTFDDataForDirtyCheck()
        bodyTextView.isEditable = editability.isEditable
        bodyTextView.usesFontPanel = editability.isEditable
        wireValidatedRichTextPaste(enabled: editability.isEditable)
        updateReadOnlyBannerForEditability()
        bodyUndoManager.removeAllActions()
        isApplyingModel = false

        updateMacroPreview(for: RTFDRichTextCompiler.plainTextFallback(from: bodyTextView.attributedString()))
        updateDirtyAndValidationUI()
        onDraftStateChanged?()
    }

    func handleRichTextPaste(from pasteboard: NSPasteboard, at range: NSRange) -> Bool {
        guard isCurrentSnippetRTFD, bodyTextView.isRichText, bodyTextView.isEditable, !rtfdLoadFailed else {
            return false
        }

        // 1. Pasted RTFD payload: validate all embedded attachments before inserting.
        if let rtfdData = pasteboard.data(forType: .rtfd) {
            guard let attributed = NSAttributedString(rtfd: rtfdData, documentAttributes: nil) else {
                reportRejectedRichTextAttachment()
                return true
            }
            guard (try? RichTextDocumentStore.prepareDocument(from: attributed)) != nil else {
                reportRejectedRichTextAttachment()
                return true
            }
            let combinedCount = attachmentCount(in: bodyTextView.attributedString()) + attachmentCount(in: attributed)
            guard combinedCount <= RichTextDocumentStore.maximumAttachmentCount else {
                reportRejectedRichTextAttachment()
                return true
            }
            return insertValidatedAttributedString(attributed, at: range)
        }

        // 2. Dropped or copied image file URLs.
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            let imageURLs = urls.filter { url in
                ImageAttachmentStore.supportedExtensions.contains(url.pathExtension.lowercased())
            }
            if !imageURLs.isEmpty {
                var insertRange = range
                for url in imageURLs where embedValidatedImageFile(at: url, replacing: insertRange) {
                    insertRange = NSRange(location: insertRange.location + 1, length: 0)
                }
                return true
            }
            // Non-image files must never be embedded as arbitrary file wrappers in RTFD.
            reportRejectedRichTextAttachment()
            return true
        }

        // 3. Direct image data on the pasteboard (screenshots, copied images).
        if let pngData = pasteboard.data(forType: .png) {
            embedValidatedImageData(pngData, filename: "Attachment.png", replacing: range)
            return true
        }
        if let tiffData = pasteboard.data(forType: .tiff),
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            embedValidatedImageData(pngData, filename: "Attachment.png", replacing: range)
            return true
        }
        return false
    }

    @discardableResult
    private func embedValidatedImageFile(at url: URL, replacing range: NSRange) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard ImageAttachmentStore.supportedExtensions.contains(ext) else {
            reportRejectedRichTextAttachment()
            return false
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              !data.isEmpty else {
            reportRejectedRichTextAttachment()
            return false
        }
        let filename = url.lastPathComponent.isEmpty ? "Attachment.\(ext)" : url.lastPathComponent
        return embedValidatedImageData(data, filename: filename, replacing: range)
    }

    @discardableResult
    private func embedValidatedImageData(_ data: Data, filename: String, replacing range: NSRange) -> Bool {
        guard RichTextDocumentStore.validateAttachmentImageData(data) else {
            reportRejectedRichTextAttachment()
            return false
        }
        guard attachmentCount(in: bodyTextView.attributedString()) < RichTextDocumentStore.maximumAttachmentCount else {
            reportRejectedRichTextAttachment()
            return false
        }
        let wrapper = FileWrapper(regularFileWithContents: data)
        wrapper.preferredFilename = filename
        let attachment = RichTextDocumentStore.attachmentWithDisplayImage(NSTextAttachment(fileWrapper: wrapper))
        let attachmentString = NSAttributedString(attachment: attachment)
        return insertValidatedAttributedString(attachmentString, at: range)
    }

    @discardableResult
    private func insertValidatedAttributedString(
        _ attributed: NSAttributedString,
        at range: NSRange
    ) -> Bool {
        guard let storage = bodyTextView.textStorage else { return false }
        let safeLocation = min(max(range.location, 0), storage.length)
        let safeLength = min(max(range.length, 0), storage.length - safeLocation)
        let safeRange = NSRange(location: safeLocation, length: safeLength)
        storage.beginEditing()
        storage.replaceCharacters(in: safeRange, with: attributed)
        storage.endEditing()
        bodyTextView.setSelectedRange(NSRange(location: safeLocation + attributed.length, length: 0))
        bodyTextView.didChangeText()
        return true
    }

    private func attachmentCount(in attributed: NSAttributedString) -> Int {
        var count = 0
        attributed.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: attributed.length),
            options: []
        ) { value, _, _ in
            if value is NSTextAttachment {
                count += 1
            }
        }
        return count
    }

    private func reportRejectedRichTextAttachment() {
        let message = loc.s("editor.richtext.imageRejected")
        bodyValidationFeedback.showError(
            message,
            textColor: DevTypeTheme.accentBright,
            announce: true
        )
        bodyContainer.borderColorProvider = { DevTypeTheme.accentBright.withAlphaComponent(0.70) }
    }
}
