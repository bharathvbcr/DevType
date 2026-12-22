import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

/// Glass sheet for creating / editing a snippet — replaces the old NSAlert accessory form.
///
/// Redesigned around a live "Expansion Stage": a hero strip that simulates the
/// expansion as you type — trigger key-chip with a blinking caret, crimson arrow,
/// and the macro-resolved output — so the editor demonstrates the product instead
/// of merely describing it. Behavior options are capsule toggle chips rather
/// than a settings-style switch grid. Validation renders inline (crimson label).
enum SnippetEditorSheet {

    /// First non-blank line of the body, truncated — the fallback when the user leaves the
    /// title empty. Lives here rather than on the private controller because the
    /// typed-repetition offer builds a draft without ever opening one.
    static func derivedTitle(
        from replacement: String,
        aiTransformKind: AITransformKind? = nil,
        localization loc: LocalizationManager = .shared
    ) -> String {
        if let aiTransformKind, aiTransformKind != .custom {
            return loc.s(aiTransformKind.localizationKey)
        }
        let firstLine = replacement
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        if firstLine.isEmpty {
            if let aiTransformKind {
                return loc.s(aiTransformKind.localizationKey)
            }
            return loc.s("editor.untitled")
        }
        return firstLine.count > 40 ? String(firstLine.prefix(40)) + "…" : firstLine
    }
    /// §1 / §3: sized once here so the panel and its glass container can never
    /// disagree. The extra height over the old 500×548 buys the new-snippet
    /// guide strip and a materially taller replacement editor.
    /// Height of the behaviour pill row itself — `ToggleChip.intrinsicContentSize.height` plus a
    /// hair, so a focus ring is not clipped.
    static let chipRowHeight: CGFloat = 26

    /// Strip reserved *below* the pills for the horizontal overlay scroller.
    ///
    /// Overlay scrollers float over their content rather than taking layout space, which is
    /// exactly the problem: while scrolling, the bar was drawn across the bottom of the pills.
    /// Giving it a band of its own is cheaper than hiding it, and hiding it would leave the
    /// overflowing chips with no affordance at all.
    ///
    /// Sized by eye rather than by the scroller's own metrics: `NSScroller.scrollerWidth` reports
    /// the bar alone (~11pt at overlay size), which leaves it touching the pills above and the
    /// error line below. The extra clearance is the difference between "not overlapping" and
    /// "not crowded".
    static let chipScrollerBand: CGFloat = 20

    static let panelWidth: CGFloat = 520
    static let panelHeight: CGFloat = 690

    private static let presenter = ModalSheetPresenter(context: "SnippetEditor")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from hostWindow: NSWindow?,
        existing: SnippetModel?,
        draft: SnippetModel? = nil,
        groups: [SnippetGroup],
        currentGroupID: UUID?,
        loc: LocalizationManager = .shared,
        completion: @escaping (SnippetModel, UUID?) -> SnippetEditorPersistenceReceipt
    ) {
        // Same single-instance contract as MacroPalettePanel.present: a second
        // presentation while one is up would overwrite the statics, and finishing
        // the first would then nil them out from under the second.
        if (existing ?? draft)?.isSecret == true {
            (NSApp.delegate as? AppDelegate)?.openSecretManager(nil)
            return
        }
        if presenter.isOpen { return }
        let panel = EditorKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .form
        DevTypeTheme.styleFloatingPanel(panel)
        let panelTitle = loc.s(existing == nil ? "editor.add" : "editor.edit")
        panel.title = panelTitle
        panel.setAccessibilityTitle(panelTitle)
        panel.setAccessibilityLabel(panelTitle)

        let snippetGroups = SnippetDocument(groups: groups).groups
        let controller = SnippetEditorController(
            existing: existing,
            draft: draft,
            groups: snippetGroups,
            currentGroupID: snippetGroups.contains(where: { $0.id == currentGroupID }) ? currentGroupID : nil,
            loc: loc,
            persist: completion,
            onDismiss: {
                presenter.dismiss()
            }
        )
        controller.onRequestCancel = { [weak controller] in
            presenter.requestCancel(
                loc: loc,
                canDiscard: { controller?.prepareForDiscard() ?? true }
            )
        }
        panel.contentView = controller.view
        // This panel is a fixed-size, non-resizable sheet, and nothing inside it may change that.
        // A window under Auto Layout holds its size only at priority 500, below every label's
        // default compression resistance, so any label fed by typed text — the trigger rule
        // sentence carrying a conflict message, the live preview, a long group name — widened the
        // editor with each keystroke until the buttons left the screen. The min/max clamp that
        // used to sit here never entered the constraint solve. Required constraints do; see
        // `dtLockContentSize`. The individual labels are also bounded at the source below, so
        // they truncate legibly instead of merely losing the contest.
        panel.dtLockContentSize(NSSize(width: panelWidth, height: panelHeight))
        controller.rebuildKeyViewLoop(in: panel)
        // ⌘Return → Save, even while the multi-line replacement editor owns Return.
        panel.saveHandler = { [weak controller] in
            controller?.saveFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelTapped()
        }

        presenter.present(
            window: panel,
            controller: controller,
            from: hostWindow,
            teardown: { [weak controller] in
                // §2: a macro palette or fill-in builder left open would outlive its host sheet.
                MacroPalettePanel.dismiss()
                FillInBuilderSheet.dismiss()
                controller?.dismissPillInspector()
                controller?.stopAuditionSpeechIfNeeded()
                controller?.tearDownMarkdownPreview()
                controller?.clearRichTextSessionSnapshot()
            },
            initialFocus: {
                controller.focusInitialField()
            }
        )
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Controller

final class SnippetEditorController: AccessiblePanelController, NSTextViewDelegate, NSTokenFieldDelegate, ModalSheetDirtyStateChecking, ThemeReactive {
    private struct DraftSnapshot: Equatable {
        let title: String
        let trigger: String
        let triggerAliases: [String]
        let pendingAliasInput: String
        let groupID: UUID?
        let body: String
        let enabled: Bool
        let isCaseSensitive: Bool
        let propagateCase: Bool
        let caseModeOverride: CaseMatchingMode?
        let isRegexTrigger: Bool
        let ignoreGroupAffixes: Bool
        let invocationMode: SnippetModel.InvocationMode
        let isPlainText: Bool
        let isRichText: Bool
        let rtfdData: Data?
        let aiTransform: String
        let delimiterModeOverride: ExpansionDelimiterMode?
        let tags: [String]
        let pendingTagInput: String
        let appScope: SnippetAppScope
        let attachedImagePath: String
        let pickedImageURL: URL?
    }

    let existing: SnippetModel?
    /// Prefill for a new snippet (e.g. Add from Template). Never treated as an edit.
    private let draft: SnippetModel?
    let groups: [SnippetGroup]
    let loc: LocalizationManager
    let persist: (SnippetModel, UUID?) -> SnippetEditorPersistenceReceipt
    let onDismiss: () -> Void
    var onRequestCancel: (() -> Void)?
    let announcement: (String) -> Void
    let speechController: SpeechPlaybackControlling
    let speechSnippetLookup: ((String) -> String?)?
    let richTextStore: RichTextDocumentStore
    let resourceTransaction = SnippetEditTransaction()
    private var initialSnapshot: DraftSnapshot?

    /// Values shown in the form: edit target, or template draft, or blank.
    var seed: SnippetModel? { existing ?? draft }

    let titleField = GlassTextField()
    let triggerField = GlassTextField()
    let groupPopup = DevTypeTheme.makePopUpButton()
    let aiTransformPopup = DevTypeTheme.makePopUpButton()
    let delimiterModePopup = DevTypeTheme.makePopUpButton()
    let delimiterInheritedBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusBlue)
    let caseModePopup = DevTypeTheme.makePopUpButton()
    let caseModeInheritedBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusBlue)
    let scriptStatusBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusOrange, showsDot: true)
    let replacementView = FormMultilineTextView()
    let pillInspectorPresenter = ModalSheetPresenter(context: "FillInPillInspector")
    var fillInTokenBarContainer: NSView!
    var fillInTokenBarTopConstraint: NSLayoutConstraint?
    var fillInTokenBarCollapsedHeightConstraint: NSLayoutConstraint?
    var fillInTokenBarRow: AdaptiveFlowRow?
    var fillInTokenMatches: [FillInTokenCodec.TokenMatch] = []
    var fillInTokenButtons: [CapsuleButton] = []
    let stage = ExpansionStageView()
    var enabledChip: ToggleChip!
    var regexChip: ToggleChip!
    var ignoreGroupAffixesChip: ToggleChip!
    var searchOnlyChip: ToggleChip!
    var switchToSearchOnlyButton: NSButton?
    var plainChip: ToggleChip!
    var richTextChip: ToggleChip!
    /// The replacement text view's scroller, hidden while the secure field or Markdown preview has the slot.
    weak var replacementScroll: NSScrollView?
    /// Slim Markdown helper bar + hairline shown inside `editorContainer` while `plainChip` is off.
    var markdownBar: ComposerToolbarView?
    var markdownBarRule: NSView?
    var markdownBarHeightConstraint: NSLayoutConstraint?
    var markdownFormatButtons: [NSButton] = []
    /// Slim WYSIWYG Rich Text formatting bar + hairline shown inside `editorContainer` while `richTextChip` is on.
    var richTextBar: ComposerToolbarView?
    var richTextBarRule: NSView?
    var richTextBarHeightConstraint: NSLayoutConstraint?
    var richTextStyleControl: NSSegmentedControl?
    var richTextFormatButtons: [NSButton] = []
    /// Inline warning banner shown inside `editorContainer` when an existing `.rtfd` package fails to load.
    var rtfdLoadBanner: NSView?
    let rtfdLoadBannerLabel = DevTypeTheme.makeLabel("", style: .micro, weight: .medium, color: DevTypeTheme.accentBright, wrapping: true)
    weak var rtfdLoadRetryButton: ThemedButton?
    var rtfdLoadBannerHeightConstraint: NSLayoutConstraint?
    var rtfdLoadBannerTopConstraint: NSLayoutConstraint?
    /// Inline stashed-formatting notice shown inside `editorContainer` while outside Rich Text mode.
    var richTextBanner: ThemedSurfaceView?
    var richTextBannerRule: NSView?
    var richTextBannerHeightConstraint: NSLayoutConstraint?
    weak var richTextBannerIconView: NSImageView?
    weak var richTextBannerLabel: NSTextField?
    weak var markdownPreviewToggle: MarkdownPreviewToggleButton?
    let markdownPreviewController = MarkdownPreviewWebController()
    var markdownPreviewView: NSView { markdownPreviewController.containerView }
    var isMarkdownPreviewActive = false
    let errorLabel = DevTypeTheme.makeLabel("", style: .caption2, weight: .medium, color: DevTypeTheme.accentBright, wrapping: true)
    let bodyErrorLabel = DevTypeTheme.makeLabel("", style: .micro, weight: .medium, color: DevTypeTheme.accentBright, wrapping: true)
    let tagErrorLabel = DevTypeTheme.makeLabel("", style: .micro, weight: .medium, color: DevTypeTheme.accentBright, wrapping: true)
    let charCountLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, color: DevTypeTheme.textTertiary)
    weak var replacementCaption: NSTextField?
    var editorContainer: NSView!
    var aiTransformBanner: NSView!
    let aiTransformIconView = NSImageView()
    let aiTransformTitleLabel = DevTypeTheme.makeLabel("", style: .caption, weight: .semibold, color: DevTypeTheme.textPrimary)
    let aiTransformHintLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textSecondary, wrapping: true)
    var bodyErrorStrip: NSView?
    var bodyErrorHeightConstraint: NSLayoutConstraint?
    var bodyErrorTopConstraint: NSLayoutConstraint?
    var tagErrorStrip: NSView?
    var tagErrorHeightConstraint: NSLayoutConstraint?
    var tagErrorTopConstraint: NSLayoutConstraint?
    var scriptTrustCard: NSView?
    var scriptTrustHeightConstraint: NSLayoutConstraint?
    var scriptTrustTopConstraint: NSLayoutConstraint?
    weak var scriptTrustIconView: NSImageView?
    weak var scriptTrustTitleLabel: NSTextField?
    weak var scriptTrustDetailLabel: NSTextField?
    weak var scriptTrustCommandLabel: NSTextField?
    weak var scriptTrustActionButton: CapsuleButton?
    var pendingApprovedScriptHash: String?
    var lastTestedScriptHash: String?
    var lastTestRunOutput: String?
    var isTestRunningScript = false
    var isApprovingScript = false
    typealias ScriptApprovalHandler = (
        _ snippetID: UUID?,
        _ content: String,
        _ snippetTitle: String,
        _ completion: @escaping (Result<String, ScriptApprovalError>) -> Void
    ) -> Void
    /// Production approval: `ScriptTrustLedger` runs the biometric gate before it trusts a hash.
    static let gatedScriptApproval: ScriptApprovalHandler = { snippetID, content, snippetTitle, completion in
        ScriptTrustLedger.shared.approveWithGate(
            snippetID: snippetID,
            content: content,
            snippetTitle: snippetTitle,
            isSecret: false,
            completion: completion
        )
    }
    /// Fixed at construction. A mutable handler would let any module code swap in a closure
    /// that approves a script hash without the biometric gate.
    let scriptApprovalHandler: ScriptApprovalHandler
    /// The option-chip row, held so suggestion chips can be appended to and removed from it.
    weak var chipsRow: NSStackView?
    weak var chipsScrollView: NSScrollView?
    private var chipsRowHeightConstraint: NSLayoutConstraint?
    private var chipsScrollHeightConstraint: NSLayoutConstraint?
    var macroButton: NSButton!
    var fillInButton: NSButton!
    /// The attach-image button, disabled while Secret is on: a snippet cannot be both.
    weak var imageButton: NSButton?
    /// Audio preview pill in the composer toolbar (Listen / Stop).
    weak var listenButton: ComposerPillButton?
    private var auditionHandle: SpeechPlaybackHandle?
    private var auditionHandleObserverToken: UUID?
    var isAuditioningSpeech: Bool { auditionHandle?.isActive ?? false }
    private var speechEnabledObserver: NSObjectProtocol?
    private var undoObservers: [NSObjectProtocol] = []
    private var imageMaterializationObserver: NSObjectProtocol?
    private var rtfdMaterializationObserver: NSObjectProtocol?
    /// RTFD bytes of the document as loaded from `existing.rtfdPath`; an unchanged body reuses
    /// that package instead of writing a copy on every save.
    var loadedRTFDData: Data?
    /// `existing.rtfdPath` could not be loaded (missing, evicted, invalid). The editor then locks
    /// the body to read-only, shows a recovery banner, and saving never replaces the unread package.
    var rtfdLoadFailed = false
    /// Session-scoped rich-text snapshot stashed when leaving Rich Text mode; cleared on dismissal.
    var stashedRichTextSnapshot: NSAttributedString?
    /// Plain-text fallback of `stashedRichTextSnapshot`, used to detect diverged edits.
    var stashedRichTextPlainFallback: String?
    /// Tracks whether the user already confirmed dropping rich formatting on save in this session.
    var didConfirmRTFDFormatConversion = false
    var imagePreviewBar: NSView!
    let imagePreviewView = ThemedImageView(
        border: { DevTypeTheme.hairline },
        borderWidth: 1,
        cornerRadius: 8,
        masksToBounds: true,
        observesDisplayOptions: true
    )
    let imageNameLabel = DevTypeTheme.makeLabel("", style: .caption2, weight: .medium, color: DevTypeTheme.textSecondary)
    weak var removeImageButton: ThemedButton?
    weak var cancelButton: CapsuleButton?
    var saveButton: CapsuleButton?
    var hintStack: NSStackView?
    var savingStatusStack: NSStackView?
    var savingSpinner: NSProgressIndicator?
    var savingStatusLabel: NSTextField?
    /// Inline live-validation readout next to the Trigger caption (✓ / conflict).
    let triggerStatusLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, color: DevTypeTheme.statusGreen)
    /// §1: full-width sentence under the trigger field describing exactly what
    /// will happen with the trigger the user has typed.
    let triggerRuleLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, color: DevTypeTheme.textTertiary)
    /// Unified validation and async save state machine.
    var formState = SnippetEditorFormState()
    /// Computed compatibility properties backed by `formState`.
    var isTriggerValid: Bool { formState.isTriggerValid }
    var isSaving: Bool { formState.isSaving }

    // §1: dismissible new-snippet guide.
    var guideView: SnippetEditorGuideView?
    var guideHeightConstraint: NSLayoutConstraint?
    /// Collapses the footer transaction error to zero height while there is nothing to say.
    var errorHeightConstraint: NSLayoutConstraint?
    var errorBottomConstraint: NSLayoutConstraint?
    var chipsToErrorConstraint: NSLayoutConstraint?
    var helpButton: NSButton?
    var guideVisible: Bool

    // §2: smart-insertion bookkeeping. Placeholder spans arrive as *data* on the
    // macro descriptor and are stored here as absolute ranges, then shifted by
    // the observed length delta on each edit — never recovered by re-parsing.
    var placeholderRanges: [NSRange] = []
    var placeholderCursor = 0
    var lastTextLength = 0

    /// Stored file name of the snippet's existing image ("" = none).
    var attachedImagePath = ""
    /// Newly picked image file — copied into the store on save.
    var pickedImageURL: URL?
    /// Ordinary replacement text survives Secret on/off cycles for this sheet only. It is never
    /// persisted while Secret is enabled and never copied into the secure field.

    // MARK: - On-device tag suggestion (`SnippetTagSuggester`)

    /// What the model offered and what the user has accepted of it. `nil` until a suggestion
    /// arrives. Nothing here reaches the snippet without a chip being switched on.
    var acceptance: TagSuggestionAcceptance?
    /// In-flight suggestion. Cancelled on every keystroke and when the sheet closes, so a
    /// result for a body the user has since rewritten can never land.
    var suggestionTask: Task<Void, Never>?
    typealias PreviewHTMLCompiler = @Sendable (String, [NSRange]) -> MarkdownRichTextCompiler.PreviewHTMLOutput
    typealias PreviewPlainTextCompiler = @Sendable (String) -> String

    /// Pending debounced preview refresh scheduled while typing in `replacementView`.
    /// Cancelled whenever a newer edit arrives, an immediate refresh runs, or the sheet closes.
    var previewRefreshWorkItem: DispatchWorkItem?
    /// Serial background queue for Markdown preview HTML and plain-text compilation so live typing
    /// never blocks `@MainActor`.
    let previewCompilationQueue = DispatchQueue(
        label: "com.devtype.snippet-editor.markdown-preview",
        qos: .userInitiated
    )
    /// In-flight or queued background Markdown preview compilation work item.
    var previewCompilationWorkItem: DispatchWorkItem?
    /// Monotonically increasing revision token invalidated on every edit, clear, mode switch, or close.
    var previewRevision: UInt64 = 0
    /// Injectable compilers so tests can verify off-main execution and stale-edit supersession.
    var compilePreviewHTML: PreviewHTMLCompiler = { markdown, literalRanges in
        MarkdownRichTextCompiler.compilePreviewHTML(markdown, literalRanges: literalRanges)
    }
    var compilePreviewPlainText: PreviewPlainTextCompiler = { markdown in
        MarkdownRichTextCompiler.compilePlainText(markdown)
    }
    /// Optional observer invoked on `@MainActor` after a compiled Markdown preview revision is applied.
    var onMarkdownPreviewApplied: ((UInt64) -> Void)?
    static let previewDebounceInterval: TimeInterval = 0.06
    /// The chips currently offering the suggestion, so a new suggestion can replace them
    /// without disturbing the permanent option chips they sit beside.
    var suggestionChips: [ToggleChip] = []
    /// The chip offering the suggested group, if one was offered.
    weak var groupSuggestionChip: ToggleChip?
    /// Per-app scope, edited in `SnippetAppScopeSheet` and written at save. Seeded from the
    /// snippet so an imported scope survives an edit that never opens the sheet.
    var appScope: SnippetAppScope = .unscoped
    weak var appScopeChip: ActionChip?

    /// Custom tags token field. Lives at the trailing end of the chip row, so it costs no
    /// vertical space in a panel whose height is fixed — the row already scrolls horizontally.
    let tagTokenField = GlassTokenField(style: .caption2, weight: .medium)
    /// Inline trigger aliases token field (ordered, excluding the primary trigger).
    let aliasTokenField = GlassTokenField(style: .caption2, weight: .medium, family: .monospaced)
    var lastKnownAliases: [String] = []
    weak var aliasScrollView: NSScrollView?
    var aliasExpandedHeight: CGFloat = SnippetEditorSheet.chipRowHeight
    var aliasScrollHeightConstraint: NSLayoutConstraint?
    var aliasTopConstraint: NSLayoutConstraint?
    /// The group selected before the group chip was switched on, restored if it is switched
    /// back off — accepting a suggestion and then changing your mind must not strand you on it.
    var groupSelectionBeforeSuggestion: UUID?

    var hasImage: Bool { pickedImageURL != nil || !attachedImagePath.isEmpty }

    init(
        existing: SnippetModel?,
        draft: SnippetModel? = nil,
        groups: [SnippetGroup],
        currentGroupID: UUID?,
        loc: LocalizationManager,
        speechController: SpeechPlaybackControlling = VoiceSpeechController.shared,
        speechSnippetLookup: ((String) -> String?)? = nil,
        richTextStore: RichTextDocumentStore = .shared,
        announcement: @escaping (String) -> Void = DevTypeAccessibility.announce,
        scriptApprovalHandler: @escaping ScriptApprovalHandler = SnippetEditorController.gatedScriptApproval,
        persist: @escaping (SnippetModel, UUID?) -> SnippetEditorPersistenceReceipt,
        onDismiss: @escaping () -> Void
    ) {
        self.existing = existing
        self.draft = draft
        self.groups = groups
        self.loc = loc
        self.speechController = speechController
        self.speechSnippetLookup = speechSnippetLookup
        self.richTextStore = richTextStore
        self.announcement = announcement
        self.scriptApprovalHandler = scriptApprovalHandler
        self.persist = persist
        self.onDismiss = onDismiss
        self.initialGroupID = currentGroupID ?? groups.first?.id
        self.attachedImagePath = (existing ?? draft)?.imagePath ?? ""
        // §1: never shown when editing an existing snippet, and the dismissal is
        // remembered across launches.
        self.guideVisible = (existing == nil) && !SnippetEditorGuideView.isDismissed
        super.init()
        // Undo and redo of a programmatic body edit restore the text without posting
        // `textDidChange`, which would leave the counter and fill-in token bar stale.
        self.undoObservers = [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let self, self.isViewLoaded,
                      (note.object as? UndoManager) === self.replacementView.undoManager else { return }
                self.syncEditorMetadata()
            }
        }
        self.speechEnabledObserver = NotificationCenter.default.addObserver(
            forName: VoicePreferences.speechSynthesisEnabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if !self.speechController.isSpeechSynthesisEnabled {
                // Handle-scoped: stops only this sheet's audition, never live speech that
                // preempted it.
                self.stopAuditionSpeechIfNeeded()
            }
            self.updateListenButtonState()
        }
    }

    let initialGroupID: UUID?

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        pillInspectorPresenter.dismiss()
        if let handle = auditionHandle {
            if let token = auditionHandleObserverToken {
                handle.removeStateObserver(token)
            }
            handle.stop()
        }
        undoObservers.forEach(NotificationCenter.default.removeObserver)
        if let speechEnabledObserver {
            NotificationCenter.default.removeObserver(speechEnabledObserver)
        }
        if let imageMaterializationObserver {
            NotificationCenter.default.removeObserver(imageMaterializationObserver)
        }
        if let rtfdMaterializationObserver {
            NotificationCenter.default.removeObserver(rtfdMaterializationObserver)
        }
        // The task captures `self` weakly, so this is not a leak fix — it stops a model
        // request whose answer nothing will read from holding the adapter warm.
        suggestionTask?.cancel()
        previewRefreshWorkItem?.cancel()
        previewCompilationWorkItem?.cancel()
        stashedRichTextSnapshot = nil
        stashedRichTextPlainFallback = nil
        // Normally Cancel drains this before dismissal. This final best-effort pass covers app
        // teardown after a failed compensation without ever staging anything new.
        _ = resourceTransaction.cancel()
    }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.09),
            material: .popover
        )
        glass.frame = NSRect(
            x: 0,
            y: 0,
            width: SnippetEditorSheet.panelWidth,
            height: SnippetEditorSheet.panelHeight
        )
        let root = glass.contentView

        // Header
        let isNew = existing == nil
        let badge = IconBadgeView(
            symbol: isNew ? "sparkles" : "square.and.pencil",
            tint: DevTypeTheme.accent,
            size: 34,
            pointSize: 15
        )
        let headerLabel = DevTypeTheme.makeLabel(
            loc.s(isNew ? "editor.add" : "editor.edit"),
            style: .headline, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(badge)
        root.addSubview(headerLabel)
        scriptStatusBadge.translatesAutoresizingMaskIntoConstraints = false
        scriptStatusBadge.isHidden = true
        root.addSubview(scriptStatusBadge)

        // §1: the "?" affordance — dismissing the guide is never permanent.
        if isNew {
            let button = SnippetEditorGuideView.makeGhostButton(
                title: loc.s("guide.show"),
                symbol: "questionmark",
                target: self,
                action: #selector(toggleGuide)
            )
            helpButton = button
            root.addSubview(button)
            NSLayoutConstraint.activate([
                button.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
                button.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
                scriptStatusBadge.trailingAnchor.constraint(equalTo: button.leadingAnchor, constant: -8),
                scriptStatusBadge.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
            ])
        } else {
            NSLayoutConstraint.activate([
                scriptStatusBadge.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
                scriptStatusBadge.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
            ])
        }

        // Expansion stage (live simulation hero)
        stage.onTestRun = { [weak self] in self?.runScriptTestFromStage() }
        root.addSubview(stage)

        // §1: new-snippet guide — trigger rule, live, plus one-click starters.
        let guide: SnippetEditorGuideView?
        if isNew {
            let built = SnippetEditorGuideView(
                loc: loc,
                onStarter: { [weak self] starter in self?.applyStarter(starter) },
                onDismiss: { [weak self] in self?.dismissGuide() }
            )
            guide = built
            guideView = built
            root.addSubview(built)
        } else {
            guide = nil
        }

        // Title
        let nameCaption = caption(loc.s("editor.name"))
        titleField.placeholderAttributedString = placeholder(loc.s("editor.name"))
        titleField.stringValue = seed?.title ?? ""
        // §4: the caption is a separate view, so VoiceOver cannot infer it.
        titleField.setAccessibilityLabel(loc.s("editor.name"))
        root.addSubview(nameCaption)
        root.addSubview(titleField)

        // Trigger (left) + Group (right), side by side
        let triggerCaption = caption(loc.s("editor.trigger"))
        triggerField.placeholderAttributedString = placeholder(loc.s("editor.trigger.placeholder"))
        triggerField.dtBindFont(style: .body, weight: .medium, family: .monospaced)
        triggerField.stringValue = seed?.triggerKeyword ?? ""
        triggerField.delegate = self
        triggerField.setAccessibilityLabel(loc.s("editor.trigger"))
        triggerField.setAccessibilityHelp(loc.s("editor.trigger.hint"))
        triggerStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        triggerStatusLabel.lineBreakMode = .byTruncatingTail
        triggerRuleLabel.translatesAutoresizingMaskIntoConstraints = false
        triggerRuleLabel.maximumNumberOfLines = 2
        triggerRuleLabel.lineBreakMode = .byWordWrapping
        triggerRuleLabel.cell?.wraps = true
        triggerRuleLabel.cell?.isScrollable = false
        triggerRuleLabel.preferredMaxLayoutWidth = SnippetEditorSheet.panelWidth - 42
        // Both carry text the user controls — the rule sentence embeds the typed trigger and, on
        // a conflict, the full message naming every shadowed trigger. At the default resistance
        // (750) their intrinsic width beat the window's 500 and pushed the panel wider; at low
        // resistance they stay bounded inside the fixed panel width and wrap up to two lines.
        triggerStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        triggerRuleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        triggerRuleLabel.setAccessibilityLabel(loc.s("ax.editor.triggerStatus"))
        root.addSubview(triggerCaption)
        root.addSubview(triggerStatusLabel)
        let switchButton = DevTypeTheme.makeButton(
            title: loc.s("editor.searchOnly.switchAction"),
            target: self,
            action: #selector(switchToSearchOnlyTapped),
            style: .tiny,
            weight: .semibold
        )
        switchButton.translatesAutoresizingMaskIntoConstraints = false
        switchButton.isBordered = false
        switchButton.bezelStyle = .inline
        switchButton.contentTintColor = DevTypeTheme.accentBright
        switchButton.isHidden = true
        switchButton.setAccessibilityLabel(loc.s("editor.searchOnly.switchAction"))
        switchToSearchOnlyButton = switchButton
        root.addSubview(switchButton)
        root.addSubview(triggerField)
        root.addSubview(triggerRuleLabel)

        let groupCaption = caption(loc.s("editor.group"))
        configureGroupPopup()
        root.addSubview(groupCaption)
        root.addSubview(groupPopup)

        // Inline trigger aliases strip (literal triggers only; collapses on regex/parameterized)
        configureAliasSection()

        let aliasScroll = NSScrollView()
        aliasScroll.translatesAutoresizingMaskIntoConstraints = false
        aliasScroll.hasHorizontalScroller = true
        aliasScroll.hasVerticalScroller = false
        aliasScroll.autohidesScrollers = true
        aliasScroll.scrollerStyle = .overlay
        aliasScroll.borderType = .noBorder
        aliasScroll.drawsBackground = false
        aliasScroll.horizontalScrollElasticity = .allowed
        aliasScroll.verticalScrollElasticity = .none
        aliasScroll.automaticallyAdjustsContentInsets = false
        aliasScroll.documentView = aliasTokenField
        aliasScroll.setAccessibilityLabel(loc.s("ax.editor.aliases"))
        self.aliasScrollView = aliasScroll
        root.addSubview(aliasScroll)

        NSLayoutConstraint.activate([
            aliasTokenField.leadingAnchor.constraint(equalTo: aliasScroll.contentView.leadingAnchor),
            aliasTokenField.topAnchor.constraint(equalTo: aliasScroll.contentView.topAnchor),
            aliasTokenField.widthAnchor.constraint(equalTo: aliasScroll.contentView.widthAnchor),
            aliasTokenField.heightAnchor.constraint(equalTo: aliasScroll.contentView.heightAnchor)
        ])

        // Replacement — the macro palette and image picker live in the
        // composer's own toolbar, so the caption line stays quiet apart from the
        // AI Transform control, which is a property *of* the replacement and now
        // rides on its header row instead of stacking under Group.
        let replacementCaption = caption(loc.s("editor.replacement"))
        replacementCaption.lineBreakMode = .byTruncatingTail
        replacementCaption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.replacementCaption = replacementCaption
        let editorContainer = makeEditorContainer()
        self.editorContainer = editorContainer
        let fillInTokenBar = makeFillInTokenBarContainer()
        self.fillInTokenBarContainer = fillInTokenBar
        let bodyErrorStrip = makeBodyErrorStrip()
        self.bodyErrorStrip = bodyErrorStrip
        let scriptTrustCard = makeScriptTrustCard()
        self.scriptTrustCard = scriptTrustCard
        let imageBar = makeImagePreviewBar()
        self.imagePreviewBar = imageBar
        let aiBanner = makeAITransformBanner()
        self.aiTransformBanner = aiBanner
        root.addSubview(replacementCaption)
        root.addSubview(editorContainer)
        root.addSubview(fillInTokenBar)
        root.addSubview(bodyErrorStrip)
        root.addSubview(scriptTrustCard)
        root.addSubview(imageBar)
        root.addSubview(aiBanner)

        let aiTransformRaw = seed?.aiTransform.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let aiCaption = caption(loc.s("editor.aiTransform"))
        aiCaption.setContentCompressionResistancePriority(.required, for: .horizontal)
        configureAITransformPopup(selectedRaw: aiTransformRaw)
        root.addSubview(aiCaption)
        root.addSubview(aiTransformPopup)

        // Delimiter Mode row (group-inherited policy or explicit per-snippet override)
        let delimiterModeCaption = caption(loc.s("editor.delimiterMode"))
        delimiterModeCaption.setContentCompressionResistancePriority(.required, for: .horizontal)
        configureDelimiterModePopup(selectedOverride: seed?.delimiterModeOverride)
        delimiterInheritedBadge.update(text: loc.s("editor.delimiterMode.inherited"), tint: DevTypeTheme.statusBlue)
        delimiterInheritedBadge.translatesAutoresizingMaskIntoConstraints = false
        delimiterInheritedBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        let delimiterModeRow = NSStackView(views: [delimiterModeCaption, delimiterModePopup, delimiterInheritedBadge])
        delimiterModeRow.orientation = .horizontal
        delimiterModeRow.alignment = .centerY
        delimiterModeRow.spacing = 8
        delimiterModeRow.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(delimiterModeRow)

        // Case Matching row (group-inherited default or explicit per-snippet override)
        let caseModeCaption = caption(loc.s("editor.caseMode"))
        caseModeCaption.setContentCompressionResistancePriority(.required, for: .horizontal)
        configureCaseModePopup(selectedOverride: seed?.caseModeOverride)
        caseModeInheritedBadge.update(text: loc.s("editor.caseMode.inherited"), tint: DevTypeTheme.statusBlue)
        caseModeInheritedBadge.translatesAutoresizingMaskIntoConstraints = false
        caseModeInheritedBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        let caseModeRow = NSStackView(views: [caseModeCaption, caseModePopup, caseModeInheritedBadge])
        caseModeRow.orientation = .horizontal
        caseModeRow.alignment = .centerY
        caseModeRow.spacing = 8
        caseModeRow.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(caseModeRow)

        // Behavior toggle chips
        let behaviorCaption = caption(loc.s("editor.behavior"))
        root.addSubview(behaviorCaption)

        enabledChip = ToggleChip(
            title: loc.s("editor.enabled"), symbol: "power",
            isOn: seed?.enabled ?? true,
            help: loc.s("editor.enabled.help"),
            target: self, action: #selector(chipTapped(_:))
        )
        regexChip = ToggleChip(
            title: loc.s("editor.regex"), symbol: "asterisk",
            isOn: seed?.isRegexTrigger ?? false,
            help: loc.s("editor.regex.help"),
            target: self, action: #selector(chipTapped(_:))
        )
        ignoreGroupAffixesChip = ToggleChip(
            title: loc.s("editor.ignoreGroupAffixes"), symbol: "slash.circle",
            isOn: seed?.ignoreGroupAffixes ?? false,
            help: loc.s("editor.ignoreGroupAffixes.help"),
            target: self, action: #selector(chipTapped(_:))
        )
        searchOnlyChip = ToggleChip(
            title: loc.s("editor.searchOnly"), symbol: "magnifyingglass",
            isOn: seed?.invocationMode == .searchOnly,
            help: loc.s("editor.searchOnly.help"),
            target: self, action: #selector(chipTapped(_:))
        )
        plainChip = ToggleChip(
            title: loc.s("editor.plainText"), symbol: "doc.plaintext",
            // Seeded from the format the snippet actually expands with, so a pre-Markdown snippet
            // saved with isPlainText == false (and no contentFormat) opens as plain text instead
            // of in Markdown mode, where saving would silently convert it to Markdown.
            isOn: seed.map { $0.effectiveContentFormat == .plainText } ?? true,
            help: loc.s("editor.plainText.help"),
            target: self, action: #selector(chipTapped(_:))
        )
        richTextChip = ToggleChip(
            title: loc.s("editor.richText"), symbol: "textformat",
            isOn: seed.map { $0.effectiveContentFormat == .rtfd } ?? false,
            help: loc.s("editor.richText.help"),
            target: self, action: #selector(chipTapped(_:))
        )
        let chipsRow = NSStackView(views: [
            enabledChip, searchOnlyChip, regexChip, ignoreGroupAffixesChip, plainChip, richTextChip
        ])
        // Suggestion chips are appended to this same row rather than given a row of their own:
        // the panel is a fixed 690pt and this one already scrolls horizontally when it overflows.
        self.chipsRow = chipsRow
        appScope = SnippetAppScope(
            includeApps: seed?.includeApps ?? [],
            excludeApps: seed?.excludeApps ?? [],
            includeWindowTitles: seed?.includeWindowTitles ?? [],
            excludeWindowTitles: seed?.excludeWindowTitles ?? [],
            includeURLs: seed?.includeURLs ?? [],
            excludeURLs: seed?.excludeURLs ?? []
        )
        let scopeChip = ActionChip(
            title: SnippetAppScopeSummary.chipTitle(scope: appScope, loc: loc),
            symbol: "macwindow.on.rectangle",
            isActive: appScope.isScoped,
            help: loc.s("appscope.chip.help"),
            target: self,
            action: #selector(appScopeChipTapped)
        )
        appScopeChip = scopeChip
        chipsRow.addArrangedSubview(scopeChip)
        configureTagTokenField()
        chipsRow.addArrangedSubview(tagTokenField)
        chipsRow.orientation = .horizontal
        chipsRow.alignment = .centerY
        chipsRow.spacing = 8
        chipsRow.translatesAutoresizingMaskIntoConstraints = false

        // The row is wider than the panel. `ToggleChip.intrinsicContentSize` says as much in its
        // own comment — "any wider and the four chips stop fitting on one row inside the 480pt
        // content width" — and Secret is the fifth. The row had only a leading constraint, so the
        // overflow simply ran off the edge with no way to reach it.
        //
        // Scrolled rather than wrapped: a second line would have to come out of the composer's
        // height, which is the part of this panel worth the space, and every chip stays on the
        // baseline the caption labels.
        let chipsScroll = NSScrollView()
        chipsScroll.translatesAutoresizingMaskIntoConstraints = false
        chipsScroll.hasHorizontalScroller = true
        chipsScroll.hasVerticalScroller = false
        chipsScroll.autohidesScrollers = true
        chipsScroll.scrollerStyle = .overlay
        chipsScroll.borderType = .noBorder
        chipsScroll.drawsBackground = false
        chipsScroll.horizontalScrollElasticity = .allowed
        chipsScroll.verticalScrollElasticity = .none
        // An overlay scroller draws *on top of* the content it scrolls, so mid-scroll it sat
        // across the bottom of the pills. Reserve a band for it instead: the content inset keeps
        // the document out of the strip the scroller appears in, so the two never share pixels.
        chipsScroll.automaticallyAdjustsContentInsets = false
        chipsScroll.contentInsets = NSEdgeInsets(
            top: 0,
            left: 0,
            bottom: SnippetEditorSheet.chipScrollerBand,
            right: 0
        )
        chipsScroll.documentView = chipsRow
        self.chipsScrollView = chipsScroll
        root.addSubview(chipsScroll)

        let tagErrorStrip = makeTagErrorStrip()
        self.tagErrorStrip = tagErrorStrip
        root.addSubview(tagErrorStrip)

        let chipsRowHeight = chipsRow.heightAnchor.constraint(equalToConstant: SnippetEditorSheet.chipRowHeight)
        chipsRowHeightConstraint = chipsRowHeight

        NSLayoutConstraint.activate([
            // Pin the row inside the clip view so the stack keeps its intrinsic width (that is
            // what there is to scroll) while its height matches the visible strip.
            chipsRow.leadingAnchor.constraint(equalTo: chipsScroll.contentView.leadingAnchor),
            chipsRow.topAnchor.constraint(equalTo: chipsScroll.contentView.topAnchor),
            // Height, not a bottom pin: pinned to the bottom the stack would stretch across the
            // scroller's band and put the pills back under it.
            chipsRowHeight
        ])

        // Inline error
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.isHidden = true
        errorLabel.maximumNumberOfLines = 2
        // Setting `maximumNumberOfLines` resets the wrapping label's break mode,
        // which left long conflict messages clipped mid-word at the panel edge.
        errorLabel.lineBreakMode = .byWordWrapping
        errorLabel.cell?.wraps = true
        errorLabel.cell?.isScrollable = false
        root.addSubview(errorLabel)

        // Buttons
        let hairline = DevTypeTheme.makeHairline()
        root.addSubview(hairline)

        let cancelButton = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancelButton.keyEquivalent = "\u{1b}"
        self.cancelButton = cancelButton
        let saveButton = CapsuleButton(
            title: loc.s("editor.save"),
            symbol: "checkmark",
            style: .primary,
            target: self,
            action: #selector(saveTapped)
        )
        // ⌘Return — see EditorKeyablePanel.performKeyEquivalent for the Return routing.
        saveButton.keyEquivalent = "\r"
        saveButton.keyEquivalentModifierMask = [.command]
        self.saveButton = saveButton
        root.addSubview(cancelButton)
        root.addSubview(saveButton)

        // Visible shortcut hints — a shortcut you can't discover may as well not exist.
        let escHint = KeyCapView("esc")
        let escLabel = DevTypeTheme.makeLabel(
            loc.s("common.cancel"),
            style: .tiny, weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        escLabel.translatesAutoresizingMaskIntoConstraints = false
        let saveHint = KeyCapView("⌘↩")
        let saveHintLabel = DevTypeTheme.makeLabel(
            loc.s("editor.save"),
            style: .tiny, weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        saveHintLabel.translatesAutoresizingMaskIntoConstraints = false
        let hintStack = NSStackView(views: [escHint, escLabel, saveHint, saveHintLabel])
        hintStack.orientation = .horizontal
        hintStack.alignment = .centerY
        hintStack.spacing = 4
        hintStack.setCustomSpacing(12, after: escLabel)
        hintStack.translatesAutoresizingMaskIntoConstraints = false
        self.hintStack = hintStack
        root.addSubview(hintStack)

        // Inline saving indicator swapped in for `hintStack` while an async save is in flight.
        let savingSpinner = NSProgressIndicator()
        savingSpinner.style = .spinning
        savingSpinner.controlSize = .small
        savingSpinner.isIndeterminate = true
        savingSpinner.isDisplayedWhenStopped = false
        savingSpinner.translatesAutoresizingMaskIntoConstraints = false
        self.savingSpinner = savingSpinner

        let savingStatusLabel = DevTypeTheme.makeLabel(
            loc.s("editor.saving"),
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.textSecondary
        )
        savingStatusLabel.translatesAutoresizingMaskIntoConstraints = false
        savingStatusLabel.lineBreakMode = .byTruncatingTail
        savingStatusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        self.savingStatusLabel = savingStatusLabel

        let savingStatusStack = NSStackView(views: [savingSpinner, savingStatusLabel])
        savingStatusStack.orientation = .horizontal
        savingStatusStack.alignment = .centerY
        savingStatusStack.spacing = 6
        savingStatusStack.translatesAutoresizingMaskIntoConstraints = false
        savingStatusStack.isHidden = true
        self.savingStatusStack = savingStatusStack
        root.addSubview(savingStatusStack)

        let columnGap: CGFloat = 12

        // §1 / §3: everything above the composer hangs off the top edge and
        // everything below it hangs off the bottom edge, leaving the replacement
        // editor as the single flexible row. Collapsing the guide — or hiding
        // the inline error — therefore hands its space straight to the editor
        // with no per-state height arithmetic to keep in sync, and no element
        // can ever grow through the footer.
        let guideHeight = guide?.heightAnchor.constraint(
            equalToConstant: guideVisible ? SnippetEditorGuideView.preferredHeight : 0
        )
        guideHeightConstraint = guideHeight

        // Fill-in token bar collapses to zero height and zero top gap when no fill-in macros exist.
        let fillInTokenBarTop = fillInTokenBar.topAnchor.constraint(equalTo: editorContainer.bottomAnchor, constant: 0)
        fillInTokenBarTopConstraint = fillInTokenBarTop
        let fillInTokenBarCollapsedHeight = fillInTokenBar.heightAnchor.constraint(equalToConstant: 0)
        fillInTokenBarCollapsedHeightConstraint = fillInTokenBarCollapsedHeight

        // Body validation strip collapses to zero height and zero top gap until needed.
        let bodyErrorHeight = bodyErrorStrip.heightAnchor.constraint(equalToConstant: 0)
        bodyErrorHeightConstraint = bodyErrorHeight
        let bodyErrorTop = bodyErrorStrip.topAnchor.constraint(equalTo: fillInTokenBar.bottomAnchor, constant: 0)
        bodyErrorTopConstraint = bodyErrorTop

        // Inline Trust Review card collapses to zero height for non-executable snippets.
        let scriptTrustHeight = scriptTrustCard.heightAnchor.constraint(equalToConstant: 0)
        scriptTrustHeightConstraint = scriptTrustHeight
        let scriptTrustTop = scriptTrustCard.topAnchor.constraint(equalTo: bodyErrorStrip.bottomAnchor, constant: 0)
        scriptTrustTopConstraint = scriptTrustTop

        // Tag validation strip collapses to zero height and zero top gap until needed.
        let tagErrorHeight = tagErrorStrip.heightAnchor.constraint(equalToConstant: 0)
        tagErrorHeightConstraint = tagErrorHeight
        let tagErrorTop = tagErrorStrip.topAnchor.constraint(equalTo: chipsScroll.bottomAnchor, constant: 0)
        tagErrorTopConstraint = tagErrorTop

        // The footer transaction error takes no space until there is something to say.
        errorLabel.preferredMaxLayoutWidth = SnippetEditorSheet.panelWidth - 40
        let errorHeight = errorLabel.heightAnchor.constraint(equalToConstant: 0)
        errorHeightConstraint = errorHeight
        let chipsToError = tagErrorStrip.bottomAnchor.constraint(equalTo: errorLabel.topAnchor, constant: -4)
        chipsToErrorConstraint = chipsToError
        let errorBottom = errorLabel.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: 0)
        errorBottomConstraint = errorBottom

        // Floor for the flexible row, below required so a pathological state
        // (very long error, very tall guide) degrades instead of logging a
        // constraint conflict.
        let editorMinHeight = editorContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 88)
        editorMinHeight.priority = NSLayoutConstraint.Priority(999)

        // The inline alias strip sits below BOTH trigger and group columns; this low-priority
        // spring pulls it snug against whichever column ends lower.
        let aliasTopSpring = aliasScroll.topAnchor.constraint(
            equalTo: groupPopup.bottomAnchor,
            constant: 6
        )
        aliasTopSpring.priority = .defaultLow

        let aliasScrollHeight = aliasScroll.heightAnchor.constraint(
            equalToConstant: SnippetEditorSheet.chipRowHeight
        )
        aliasScrollHeightConstraint = aliasScrollHeight

        let ruleToAlias = triggerRuleLabel.topAnchor.constraint(
            equalTo: aliasScroll.bottomAnchor,
            constant: 4
        )
        aliasTopConstraint = ruleToAlias

        var extraConstraints: [NSLayoutConstraint] = []
        if let guide, let guideHeight {
            extraConstraints = [
                guide.topAnchor.constraint(equalTo: stage.bottomAnchor, constant: 8),
                guide.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
                guide.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
                guideHeight
            ]
        }

        // When the guide strip exists (new snippets) the form hangs off its
        // bottom edge; otherwise it hugs the stage. Anchoring the caption to the
        // stage in both cases would put the guide on top of the Title field.
        let nameTopConstraint = nameCaption.topAnchor.constraint(
            equalTo: guide?.bottomAnchor ?? stage.bottomAnchor,
            constant: 8
        )

        let chipsScrollHeight = chipsScroll.heightAnchor.constraint(
            equalToConstant: SnippetEditorSheet.chipRowHeight + SnippetEditorSheet.chipScrollerBand
        )
        chipsScrollHeightConstraint = chipsScrollHeight

        NSLayoutConstraint.activate(extraConstraints)
        NSLayoutConstraint.activate([
            editorMinHeight,
            fillInTokenBarTop,
            fillInTokenBarCollapsedHeight,
            bodyErrorHeight,
            bodyErrorTop,
            tagErrorHeight,
            tagErrorTop,
            scriptTrustHeight,
            scriptTrustTop,
            errorHeight,
            chipsToError,
            errorBottom,
            aliasTopSpring,
            aliasScrollHeight,
            ruleToAlias,
            badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            headerLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            headerLabel.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            stage.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 10),
            stage.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            stage.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            stage.heightAnchor.constraint(greaterThanOrEqualToConstant: 60),

            nameTopConstraint,
            nameCaption.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            titleField.topAnchor.constraint(equalTo: nameCaption.bottomAnchor, constant: 4),
            titleField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            titleField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            triggerCaption.topAnchor.constraint(equalTo: titleField.bottomAnchor, constant: 8),
            triggerCaption.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            triggerStatusLabel.centerYAnchor.constraint(equalTo: triggerCaption.centerYAnchor),
            triggerStatusLabel.leadingAnchor.constraint(equalTo: triggerCaption.trailingAnchor, constant: 8),
            triggerStatusLabel.trailingAnchor.constraint(lessThanOrEqualTo: triggerField.trailingAnchor),
            switchButton.centerYAnchor.constraint(equalTo: triggerCaption.centerYAnchor),
            switchButton.leadingAnchor.constraint(greaterThanOrEqualTo: triggerCaption.trailingAnchor, constant: 8),
            switchButton.trailingAnchor.constraint(equalTo: triggerField.trailingAnchor),
            triggerField.topAnchor.constraint(equalTo: triggerCaption.bottomAnchor, constant: 4),
            triggerField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            triggerField.trailingAnchor.constraint(equalTo: root.centerXAnchor, constant: -columnGap / 2),

            // Inline trigger aliases strip sits below BOTH columns.
            aliasScroll.topAnchor.constraint(greaterThanOrEqualTo: triggerField.bottomAnchor, constant: 6),
            aliasScroll.topAnchor.constraint(greaterThanOrEqualTo: groupPopup.bottomAnchor, constant: 6),
            aliasScroll.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            aliasScroll.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

            // Sits below the alias strip — spans the full width of the sheet.
            triggerRuleLabel.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            triggerRuleLabel.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

            groupCaption.topAnchor.constraint(equalTo: triggerCaption.topAnchor),
            groupCaption.leadingAnchor.constraint(equalTo: root.centerXAnchor, constant: columnGap / 2 + 2),
            groupPopup.topAnchor.constraint(equalTo: groupCaption.bottomAnchor, constant: 4),
            groupPopup.leadingAnchor.constraint(equalTo: root.centerXAnchor, constant: columnGap / 2),
            groupPopup.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

            // Composer header: caption on the left, AI Transform on the right.
            aiTransformPopup.topAnchor.constraint(equalTo: triggerRuleLabel.bottomAnchor, constant: 8),
            aiTransformPopup.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            aiTransformPopup.widthAnchor.constraint(equalToConstant: 136),
            aiCaption.trailingAnchor.constraint(equalTo: aiTransformPopup.leadingAnchor, constant: -8),
            aiCaption.centerYAnchor.constraint(equalTo: aiTransformPopup.centerYAnchor),

            replacementCaption.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            replacementCaption.centerYAnchor.constraint(equalTo: aiTransformPopup.centerYAnchor),
            replacementCaption.trailingAnchor.constraint(lessThanOrEqualTo: aiCaption.leadingAnchor, constant: -10),

            editorContainer.topAnchor.constraint(equalTo: aiTransformPopup.bottomAnchor, constant: 6),
            editorContainer.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            editorContainer.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            imageBar.topAnchor.constraint(equalTo: editorContainer.topAnchor),
            imageBar.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor),
            imageBar.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor),
            imageBar.heightAnchor.constraint(equalTo: editorContainer.heightAnchor),

            aiBanner.topAnchor.constraint(equalTo: editorContainer.topAnchor),
            aiBanner.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor),
            aiBanner.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor),
            aiBanner.heightAnchor.constraint(equalTo: editorContainer.heightAnchor),

            fillInTokenBar.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            fillInTokenBar.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

            bodyErrorStrip.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            bodyErrorStrip.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

            scriptTrustCard.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            scriptTrustCard.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

            // Bottom half, anchored UP from the footer: the composer's bottom
            // edge is whatever is left over.
            scriptTrustCard.bottomAnchor.constraint(equalTo: delimiterModeRow.topAnchor, constant: -8),
            delimiterModeRow.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            delimiterModeRow.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            delimiterModeRow.bottomAnchor.constraint(equalTo: caseModeRow.topAnchor, constant: -6),
            caseModeRow.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            caseModeRow.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            caseModeRow.bottomAnchor.constraint(equalTo: behaviorCaption.topAnchor, constant: -8),
            behaviorCaption.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            behaviorCaption.bottomAnchor.constraint(equalTo: chipsScroll.topAnchor, constant: -6),
            chipsScroll.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            // The trailing edge is the whole point: without it the row had nothing telling it
            // where the panel ends, so it overflowed instead of scrolling.
            chipsScroll.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            chipsScrollHeight,

            tagErrorStrip.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            tagErrorStrip.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

            // §3: anchored UP from the divider rather than DOWN from the chips.
            // Top-anchored, a two-line error grew straight through the hairline
            // and the buttons; from here it grows into the gap above itself.
            errorLabel.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            errorLabel.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

            hairline.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            hairline.bottomAnchor.constraint(equalTo: cancelButton.topAnchor, constant: -10),

            hintStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            hintStack.centerYAnchor.constraint(equalTo: cancelButton.centerYAnchor),

            savingStatusStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            savingStatusStack.centerYAnchor.constraint(equalTo: cancelButton.centerYAnchor),
            savingStatusStack.trailingAnchor.constraint(lessThanOrEqualTo: cancelButton.leadingAnchor, constant: -10),

            cancelButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -10),
            cancelButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            saveButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            saveButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])

        lastTextLength = (replacementView.string as NSString).length
        stage.updateTrigger(triggerField.stringValue)
        applyGuideVisibility()
        updateImageUI()
        updateAITransformUI()
        updateRichTextModeUI()
        loadInitialRTFDIfNeeded()
        updateMarkdownBarVisibility()
        syncFillInTokenBar()
        refreshScriptTrustState()
        rebuildKeyViewLoop()
        view = glass
        ThemeEngine.shared.register(self)
        initialSnapshot = currentSnapshot()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let chipFont = snapshot.font(for: .caption2, weight: .semibold)
        let chipLineHeight = ceil(("Xg" as NSString).size(withAttributes: [.font: chipFont]).height)
        let rowHeight = max(SnippetEditorSheet.chipRowHeight, chipLineHeight + 12)
        chipsRowHeightConstraint?.constant = rowHeight
        chipsScrollHeightConstraint?.constant = rowHeight + SnippetEditorSheet.chipScrollerBand
        aliasExpandedHeight = rowHeight
        if aliasScrollView?.isHidden == false {
            aliasScrollHeightConstraint?.constant = rowHeight
        }
        updateRichTextStyleControlSymbols(for: snapshot)
        if isRTFDBodyLocked {
            rtfdLoadBannerHeightConstraint?.constant = measuredRTFDLoadBannerHeight(snapshot: snapshot)
        }
        if tagErrorStrip?.isHidden == false, !tagErrorLabel.stringValue.isEmpty {
            applyTagError(tagErrorLabel.stringValue)
        }
        if !isRichTextMode && !(plainChip?.isOn ?? true) && isMarkdownPreviewActive {
            markdownPreviewController.updateAppearance(
                isDarkMode: isDarkPreviewAppearance,
                fontSize: snapshot.font(for: .callout).pointSize
            )
        }
        updateRichTextBannerUI()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        tearDownMarkdownPreview()
        clearRichTextSessionSnapshot()
    }

    override var automaticallyFocusesOnAppear: Bool { false }

    override var preferredInitialFocusView: NSView? {
        existing == nil ? titleField : triggerField
    }

    override var keyViewLoopSections: [[NSView]] {
        guard enabledChip != nil else { return [] }
        let headerSection: [NSView] = [helpButton, stage.testRunButton].compactMap { $0 }
        var guideSection: [NSView] = []
        if let guideView {
            guideSection.append(guideView.hideButton)
            guideSection.append(contentsOf: guideView.starterButtons)
        }
        var formTopSection: [NSView] = [titleField, triggerField]
        if let switchToSearchOnlyButton, !switchToSearchOnlyButton.isHidden {
            formTopSection.append(switchToSearchOnlyButton)
        }
        if aliasScrollView?.isHidden == false {
            formTopSection.append(aliasTokenField)
        }
        formTopSection.append(contentsOf: [groupPopup, aiTransformPopup])
        var composerSection: [NSView] = []
        composerSection.append(contentsOf: markdownFormatButtons)
        if let markdownPreviewToggle {
            composerSection.append(markdownPreviewToggle)
        }
        if let richTextStyleControl {
            composerSection.append(richTextStyleControl)
        }
        composerSection.append(contentsOf: richTextFormatButtons)
        if let rtfdLoadRetryButton { composerSection.append(rtfdLoadRetryButton) }
        composerSection.append(replacementView)
        composerSection.append(markdownPreviewView)
        if let macroButton { composerSection.append(macroButton) }
        if let fillInButton { composerSection.append(fillInButton) }
        if let imageButton { composerSection.append(imageButton) }
        if let listenButton { composerSection.append(listenButton) }
        if let removeImageButton { composerSection.append(removeImageButton) }
        composerSection.append(contentsOf: fillInTokenButtons)
        if let scriptTrustActionButton { composerSection.append(scriptTrustActionButton) }

        let delimiterSection: [NSView] = [delimiterModePopup, caseModePopup]
        let chipsSection: [NSView] = chipsRow?.arrangedSubviews ?? [
            enabledChip, searchOnlyChip, regexChip, ignoreGroupAffixesChip, plainChip, richTextChip, tagTokenField
        ].compactMap { $0 }
        let footerSection: [NSView] = [cancelButton, saveButton].compactMap { $0 }

        return [
            headerSection,
            guideSection,
            formTopSection,
            composerSection,
            delimiterSection,
            chipsSection,
            footerSection
        ]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        if imageMaterializationObserver == nil {
            imageMaterializationObserver = NotificationCenter.default.addObserver(
                forName: ImageAttachmentStore.didMaterializeImageNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self,
                      self.pickedImageURL == nil,
                      !self.attachedImagePath.isEmpty,
                      let path = notification.userInfo?["path"] as? String,
                      path == self.attachedImagePath else { return }
                self.updateImageUI()
            }
        }
        if rtfdMaterializationObserver == nil {
            rtfdMaterializationObserver = NotificationCenter.default.addObserver(
                forName: RichTextDocumentStore.didMaterializePackageNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let self,
                      self.isRichTextMode,
                      self.rtfdLoadFailed || !self.hasUnsavedChanges,
                      let expectedPath = self.seed?.rtfdPath,
                      !expectedPath.isEmpty,
                      let path = notification.userInfo?["path"] as? String,
                      path == expectedPath,
                      let loaded = self.richTextStore.loadAttributedString(path: path) else { return }
                self.applyMaterializedRTFDDocument(loaded)
            }
        }
        triggerDidChange()
    }

    /// ⌘Return path from EditorKeyablePanel — mirrors the Save button.
    func saveFromKeyboard() { saveTapped() }

    // MARK: Live preview

    func textDidChange(_ notification: Notification) {
        // The controller also delegates the read-only Markdown preview; only edits to the
        // replacement body drive placeholder tracking, dirty state and preview refresh.
        guard (notification.object as? NSTextView) === replacementView else { return }
        // §2: keep the pending placeholder ranges aligned with the edit that just
        // happened, so typing over one placeholder does not desynchronise the
        // rest of the just-inserted token.
        let newLength = (replacementView.string as NSString).length
        let delta = newLength - lastTextLength
        lastTextLength = newLength
        if delta != 0, !placeholderRanges.isEmpty {
            let caret = replacementView.selectedRange().location
            // An insertion of `delta` characters ended at the caret; a deletion
            // leaves the caret at the edit point.
            let editStart = caret - max(delta, 0)
            for index in placeholderRanges.indices where index >= placeholderCursor {
                if placeholderRanges[index].location >= editStart {
                    placeholderRanges[index].location = max(0, placeholderRanges[index].location + delta)
                }
            }
        }
        syncEditorMetadata()
        if !isRichTextMode, stashedRichTextSnapshot != nil {
            updateRichTextBannerUI()
        }
        schedulePreviewRefresh()
        dispatch(.bodyEdited)
        scheduleTagSuggestion()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard (notification.object as? NSTextView) === replacementView else { return }
        syncRichTextToolbarSelection()
    }

    /// Delegates Tab / Shift-Tab / Option-Tab handling (including `beforeTabTraversal`
    /// placeholder stepping and IME marked-text precedence) to `ModalSheetKeyboardPolicy`.
    /// In `replacementView`, plain Tab hops to the next pending macro placeholder and otherwise
    /// inserts a literal tab (snippet bodies legitimately need one, via
    /// `plainTabInsertsLiteralTab`); Control-Tab and Shift-Tab move focus out of the editor.
    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(commandSelector, in: textView)
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === triggerField {
            triggerDidChange()
            return
        }
        if notification.object as? NSTokenField === aliasTokenField {
            syncAliasTokensChange()
            return
        }
        if notification.object as? NSTokenField === tagTokenField {
            syncTagFieldTextChange()
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if notification.object as? NSTokenField === aliasTokenField {
            syncAliasTokensChange()
        } else if notification.object as? NSTokenField === tagTokenField {
            normalizeCommittedTagTokens()
        }
    }

    func control(_ control: NSControl, textShouldEndEditing fieldEditor: NSText) -> Bool {
        true
    }
    // MARK: Actions

    func renderedAuditionSpeechText() -> String {
        guard !hasImage, !isBuiltInAITransform else { return "" }
        let source = isRichTextMode
            ? RTFDRichTextCompiler.plainTextFallback(from: replacementView.attributedString())
            : replacementView.string
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return ""
        }
        let isMarkdownFormatted = !(plainChip?.isOn ?? true) && !isRichTextMode
        let renderer = SnippetSpeechRenderer(
            macroRenderer: SpeechMacroRenderer(labels: .localized(using: loc))
        )
        let lookup = speechSnippetLookup ?? SnippetSpeechRenderer.sharedStoreLookup()
        return renderer.render(
            content: source,
            isMarkdownFormatted: isMarkdownFormatted,
            snippetLookup: lookup
        )
    }

    @objc func toggleAuditionSpeech(_ sender: Any?) {
        if isAuditioningSpeech {
            stopAuditionSpeechIfNeeded()
            return
        }
        guard speechController.isSpeechSynthesisEnabled else {
            updateListenButtonState()
            return
        }
        let spokenText = renderedAuditionSpeechText()
        guard !spokenText.isEmpty else {
            updateListenButtonState()
            return
        }
        let handle = speechController.speakHandle(spokenText)
        if let previousHandle = auditionHandle, let previousToken = auditionHandleObserverToken {
            previousHandle.removeStateObserver(previousToken)
        }
        auditionHandle = handle
        let observerToken = handle.addStateObserver { [weak self, weak handle] state in
            guard let self, let handle, state.isTerminal else { return }
            guard self.auditionHandle === handle else { return }
            self.auditionHandle = nil
            self.auditionHandleObserverToken = nil
            self.updateListenButtonState()
        }
        if auditionHandle === handle {
            auditionHandleObserverToken = observerToken
        }
        updateListenButtonState()
    }

    func stopAuditionSpeechIfNeeded() {
        guard let handle = detachAuditionHandle() else { return }
        handle.stop()
        updateListenButtonState()
    }

    /// Releases this sheet's audition handle and its observer without stopping it.
    private func detachAuditionHandle() -> SpeechPlaybackHandle? {
        guard let handle = auditionHandle else { return nil }
        if let token = auditionHandleObserverToken {
            handle.removeStateObserver(token)
            auditionHandleObserverToken = nil
        }
        auditionHandle = nil
        return handle
    }

    func updateListenButtonState() {
        let isSpeechEnabled = speechController.isSpeechSynthesisEnabled
        if !isSpeechEnabled, let handle = detachAuditionHandle() {
            handle.stop()
        }
        let hasText = !renderedAuditionSpeechText().isEmpty
        if let listenButton {
            setControlEnabled(listenButton, isEnabled: !isSaving && isSpeechEnabled && (isAuditioningSpeech || hasText))
        }
        listenButton?.update(
            title: loc.s(isAuditioningSpeech ? "editor.listen.stop" : "editor.listen"),
            symbol: isAuditioningSpeech ? "stop.fill" : "speaker.wave.2"
        )
        rebuildKeyViewLoop()
    }

    @objc func chipTapped(_ sender: ToggleChip) {
        let isLeavingRichText = isRichTextMode && (
            (sender === plainChip && !plainChip.isOn) ||
                sender === richTextChip
        )
        if isLeavingRichText, rtfdLoadFailed {
            DevTypeAlert.present(
                title: loc.s("editor.richtext.leaveConfirm.title"),
                message: loc.s("editor.richtext.leaveConfirm.unloadedMessage"),
                style: .warning,
                buttons: [
                    loc.s("editor.richtext.leaveConfirm.confirm"),
                    loc.s("common.cancel")
                ],
                destructiveFirstButton: true,
                window: view.window
            ) { [weak self] buttonIndex in
                guard let self, buttonIndex == 0 else { return }
                self.completeChipToggle(sender)
            }
            return
        }
        completeChipToggle(sender)
    }

    private func completeChipToggle(_ sender: ToggleChip) {
        let wasRichText = isRichTextMode
        sender.isOn.toggle()
        if sender === plainChip {
            if plainChip.isOn, richTextChip?.isOn == true {
                if wasRichText {
                    stashRichTextSessionSnapshotIfNeeded()
                }
                richTextChip.isOn = false
                updateRichTextModeUI()
            }
            updateComposerModeUI()
            updateMarkdownBarVisibility()
            updateRichTextBannerUI()
            refreshPreview()
        }
        if sender === richTextChip {
            if richTextChip.isOn {
                if stashedRichTextSnapshot != nil, isStashedRichTextDiverged {
                    richTextChip.isOn = false
                    promptForDivergedRichTextRestore()
                    return
                }
                plainChip.isOn = false
                didConfirmRTFDFormatConversion = false
                updateRichTextModeUI()
                if stashedRichTextSnapshot != nil {
                    restoreStashedRichTextSnapshot()
                }
            } else {
                if wasRichText {
                    stashRichTextSessionSnapshotIfNeeded()
                }
                plainChip.isOn = true
                updateRichTextModeUI()
            }
            updateComposerModeUI()
            updateMarkdownBarVisibility()
            refreshPreview()
        }
        // Regex mode, group affix opt-out, search-only mode, and enabled state change validation
        // and conflicts — re-run live. Delimiter and case mode popups re-run through their own actions.
        if sender === enabledChip || sender === regexChip
            || sender === ignoreGroupAffixesChip || sender === searchOnlyChip {
            triggerDidChange()
        }
        rebuildKeyViewLoop()
    }

    func updateInitialSnapshotAfterRTFDLoad() {
        guard let previous = initialSnapshot else { return }
        initialSnapshot = DraftSnapshot(
            title: previous.title,
            trigger: previous.trigger,
            triggerAliases: previous.triggerAliases,
            pendingAliasInput: previous.pendingAliasInput,
            groupID: previous.groupID,
            body: replacementView.string,
            enabled: previous.enabled,
            isCaseSensitive: previous.isCaseSensitive,
            propagateCase: previous.propagateCase,
            caseModeOverride: previous.caseModeOverride,
            isRegexTrigger: previous.isRegexTrigger,
            ignoreGroupAffixes: previous.ignoreGroupAffixes,
            invocationMode: previous.invocationMode,
            isPlainText: previous.isPlainText,
            isRichText: previous.isRichText,
            rtfdData: loadedRTFDData,
            aiTransform: previous.aiTransform,
            delimiterModeOverride: previous.delimiterModeOverride,
            tags: previous.tags,
            pendingTagInput: previous.pendingTagInput,
            appScope: previous.appScope,
            attachedImagePath: previous.attachedImagePath,
            pickedImageURL: previous.pickedImageURL
        )
    }

    @objc func switchToSearchOnlyTapped() {
        guard !isSaving, let searchOnlyChip else { return }
        searchOnlyChip.isOn = true
        triggerDidChange()
    }

    func focusInitialField() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let target = self.existing == nil ? self.titleField : self.triggerField
            self.view.window?.makeFirstResponder(target)
        }
    }

    private func currentSnapshot() -> DraftSnapshot {
        let effectiveCaseMode = effectiveCaseModeForDraft()
        return DraftSnapshot(
            title: titleField.stringValue,
            trigger: triggerField.stringValue,
            triggerAliases: currentTriggerAliases,
            pendingAliasInput: aliasTokenField.uncommittedEditorText.trimmingCharacters(in: .whitespacesAndNewlines),
            groupID: selectedGroupID,
            body: replacementView.string,
            enabled: enabledChip.isOn,
            isCaseSensitive: effectiveCaseMode.isCaseSensitive,
            propagateCase: effectiveCaseMode.propagateCase,
            caseModeOverride: selectedCaseModeOverride,
            isRegexTrigger: regexChip.isOn,
            ignoreGroupAffixes: ignoreGroupAffixesChip.isOn,
            invocationMode: currentInvocationMode,
            isPlainText: plainChip.isOn,
            isRichText: isRichTextMode,
            rtfdData: currentRTFDDataForDirtyCheck(),
            aiTransform: selectedAITransform,
            delimiterModeOverride: selectedDelimiterModeOverride,
            tags: SnippetTagAssembly.finalTags(
                kept: keptExistingTags,
                accepted: acceptance?.tagsToApply ?? []
            ),
            pendingTagInput: tagTokenField.uncommittedEditorText.trimmingCharacters(in: .whitespacesAndNewlines),
            appScope: appScope,
            attachedImagePath: attachedImagePath,
            pickedImageURL: pickedImageURL
        )
    }

    var hasUnsavedChanges: Bool {
        guard isViewLoaded, let initialSnapshot else { return false }
        return currentSnapshot() != initialSnapshot
    }

    @objc func cancelTapped() {
        dismissPillInspector()
        guard !isSaving else { return }
        if let onRequestCancel {
            onRequestCancel()
            return
        }
        if prepareForDiscard() {
            onDismiss()
        }
    }

    func prepareForDiscard() -> Bool {
        guard !isSaving else { return false }
        switch resourceTransaction.cancel() {
        case .clean:
            return true
        case .rollbackFailed:
            dispatch(.rollbackFailed(loc.s("editor.transaction.rollbackFailed")))
            return false
        }
    }

    /// Derive a visible name from the first non-blank body line; content-free secret/image
    /// snippets use the localized untitled fallback.
    static func derivedTitle(
        from replacement: String,
        aiTransformKind: AITransformKind? = nil,
        localization loc: LocalizationManager = .shared
    ) -> String {
        SnippetEditorSheet.derivedTitle(
            from: replacement,
            aiTransformKind: aiTransformKind,
            localization: loc
        )
    }
}
