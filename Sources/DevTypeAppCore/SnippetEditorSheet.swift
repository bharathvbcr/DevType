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
    ///
    /// This is the height at 1.0× on a screen that has room. The form scrolls inside it, so an
    /// error strip, a second row of chips or larger text never squeezes the fields out.
    static let panelWidth: CGFloat = 520
    static let panelHeight: CGFloat = 690
    /// Shortest useful replacement editor, toolbar included. Below this the form scrolls.
    static let composerMinimumHeight: CGFloat = 100
    /// Room the tag field asks for while it is empty; it widens to a full row as tags are added.
    static let tagFieldMinimumWidth: CGFloat = 96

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
    /// The option-chip rows, held so suggestion chips can be inserted and removed.
    weak var chipsRow: AdaptiveFlowRow?
    /// Scrolls the form above the pinned footer when it outgrows the panel.
    weak var sheetScroll: ThemedSheetScrollContainer?
    private var composerMinimumHeightConstraint: NSLayoutConstraint?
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
    let triggerRuleLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, color: DevTypeTheme.textTertiary, wrapping: true)
    /// Unified validation and async save state machine.
    var formState = SnippetEditorFormState()
    /// Computed compatibility properties backed by `formState`.
    var isTriggerValid: Bool { formState.isTriggerValid }
    var isSaving: Bool { formState.isSaving }

    // §1: dismissible new-snippet guide.
    var guideView: SnippetEditorGuideView?
    /// Active only while the guide is hidden; otherwise the guide is as tall as its content.
    var guideCollapsedHeightConstraint: NSLayoutConstraint?
    /// Collapses the footer transaction error to zero height while there is nothing to say.
    var errorHeightConstraint: NSLayoutConstraint?
    var errorBottomConstraint: NSLayoutConstraint?
    var errorTopConstraint: NSLayoutConstraint?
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

    /// Custom tags token field, last in the chip rows. It fills what is left of a row while it is
    /// empty and takes a row of its own once its tags need one.
    let tagTokenField = GlassTokenField(style: .caption2, weight: .medium)
    /// Inline trigger aliases token field (ordered, excluding the primary trigger).
    let aliasTokenField = GlassTokenField(style: .caption2, weight: .medium, family: .monospaced)
    var lastKnownAliases: [String] = []
    /// Active only while the alias field is hidden; otherwise it is as tall as its tokens need.
    var aliasCollapsedHeightConstraint: NSLayoutConstraint?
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
        // The form scrolls and the footer does not. Every row here has a size it cannot usefully
        // go below, and their sum can exceed the panel (guide + error + large text). Without a
        // scroller Auto Layout made up the difference by flattening captions to zero height.
        let sheetScroll = ThemedSheetScrollContainer()
        glass.contentView.addSubview(sheetScroll)
        self.sheetScroll = sheetScroll
        let root = sheetScroll.bodyView
        let footer = sheetScroll.footerView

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
        // A stack, so hiding either item closes the gap it would leave.
        let headerAccessories = NSStackView(views: [scriptStatusBadge])
        headerAccessories.orientation = .horizontal
        headerAccessories.alignment = .centerY
        headerAccessories.spacing = 8
        headerAccessories.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(headerAccessories)

        // §1: the "?" affordance — dismissing the guide is never permanent.
        if isNew {
            let button = SnippetEditorGuideView.makeGhostButton(
                title: loc.s("guide.show"),
                symbol: "questionmark",
                target: self,
                action: #selector(toggleGuide)
            )
            helpButton = button
            headerAccessories.addArrangedSubview(button)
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
        triggerRuleLabel.maximumNumberOfLines = 3
        // A conflict can name dozens of triggers. End in an ellipsis; the tooltip has the rest.
        triggerRuleLabel.cell?.truncatesLastVisibleLine = true
        triggerRuleLabel.preferredMaxLayoutWidth = SnippetEditorSheet.panelWidth - 42
        // Both carry text the user controls — the rule sentence embeds the typed trigger and, on
        // a conflict, the full message naming every shadowed trigger. At the default resistance
        // (750) their intrinsic width beat the window's 500 and pushed the panel wider; at low
        // resistance they stay bounded inside the fixed panel width, and the rule wraps.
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

        aliasTokenField.isHidden = true
        root.addSubview(aliasTokenField)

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
        configureTagTokenField()

        // Wrapped, not scrolled. These rows used to be one line in a horizontal scroller whose
        // overlay bar hides itself, so half the options and the tag field sat past the panel edge
        // with nothing to say so and, without a trackpad, no way to get there.
        let chipsRow = AdaptiveFlowRow(
            views: [
                enabledChip, searchOnlyChip, regexChip, ignoreGroupAffixesChip,
                plainChip, richTextChip, scopeChip, tagTokenField
            ],
            horizontalSpacing: 8,
            rowSpacing: 8
        )
        self.chipsRow = chipsRow
        root.addSubview(chipsRow)

        let tagErrorStrip = makeTagErrorStrip()
        self.tagErrorStrip = tagErrorStrip
        root.addSubview(tagErrorStrip)

        // Inline error
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.isHidden = true
        errorLabel.maximumNumberOfLines = 2
        // Setting `maximumNumberOfLines` resets the wrapping label's break mode,
        // which left long conflict messages clipped mid-word at the panel edge.
        errorLabel.lineBreakMode = .byWordWrapping
        errorLabel.cell?.wraps = true
        errorLabel.cell?.isScrollable = false
        footer.addSubview(errorLabel)

        // Buttons
        let hairline = DevTypeTheme.makeHairline()
        footer.addSubview(hairline)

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
        footer.addSubview(cancelButton)
        footer.addSubview(saveButton)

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
        footer.addSubview(hintStack)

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
        footer.addSubview(savingStatusStack)

        let columnGap: CGFloat = 12

        // §1 / §3: everything above the composer hangs off the top edge and
        // everything below it hangs off the bottom edge, leaving the replacement
        // editor as the single flexible row. Collapsing the guide — or hiding
        // the inline error — therefore hands its space straight to the editor
        // with no per-state height arithmetic to keep in sync. The form is at least
        // as tall as its viewport; once the editor is at its minimum, the form
        // outgrows the viewport and scrolls, and the footer never moves.
        guideCollapsedHeightConstraint = guide?.heightAnchor.constraint(equalToConstant: 0)
        let bodyFillsViewport = root.heightAnchor.constraint(
            greaterThanOrEqualTo: sheetScroll.scrollView.contentView.heightAnchor
        )
        let bodyHugsViewport = root.heightAnchor.constraint(
            equalTo: sheetScroll.scrollView.contentView.heightAnchor
        )
        // Weaker than any row's own height, so rows push the form taller instead of being squeezed.
        bodyHugsViewport.priority = NSLayoutConstraint.Priority(200)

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
        let tagErrorTop = tagErrorStrip.topAnchor.constraint(equalTo: chipsRow.bottomAnchor, constant: 0)
        tagErrorTopConstraint = tagErrorTop

        // The footer transaction error takes no space until there is something to say.
        errorLabel.preferredMaxLayoutWidth = SnippetEditorSheet.panelWidth - 40
        let errorHeight = errorLabel.heightAnchor.constraint(equalToConstant: 0)
        errorHeightConstraint = errorHeight
        let errorTop = errorLabel.topAnchor.constraint(equalTo: footer.topAnchor, constant: 0)
        errorTopConstraint = errorTop
        let errorBottom = errorLabel.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: 0)
        errorBottomConstraint = errorBottom

        // Floor for the flexible row. The form scrolls, so nothing has to give way to it.
        let editorMinHeight = editorContainer.heightAnchor.constraint(
            greaterThanOrEqualToConstant: ThemeEngine.shared.snapshot.scaled(SnippetEditorSheet.composerMinimumHeight)
        )
        composerMinimumHeightConstraint = editorMinHeight

        // The inline alias strip sits below BOTH trigger and group columns; this low-priority
        // spring pulls it snug against whichever column ends lower.
        let aliasTopSpring = aliasTokenField.topAnchor.constraint(
            equalTo: groupPopup.bottomAnchor,
            constant: 6
        )
        aliasTopSpring.priority = .defaultLow

        let aliasCollapsedHeight = aliasTokenField.heightAnchor.constraint(equalToConstant: 0)
        aliasCollapsedHeightConstraint = aliasCollapsedHeight

        let ruleToAlias = triggerRuleLabel.topAnchor.constraint(
            equalTo: aliasTokenField.bottomAnchor,
            constant: 0
        )
        aliasTopConstraint = ruleToAlias

        var extraConstraints: [NSLayoutConstraint] = []
        if let guide {
            extraConstraints = [
                guide.topAnchor.constraint(equalTo: stage.bottomAnchor, constant: 8),
                guide.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
                guide.trailingAnchor.constraint(equalTo: stage.trailingAnchor)
            ]
        }

        // When the guide strip exists (new snippets) the form hangs off its
        // bottom edge; otherwise it hugs the stage. Anchoring the caption to the
        // stage in both cases would put the guide on top of the Title field.
        let nameTopConstraint = nameCaption.topAnchor.constraint(
            equalTo: guide?.bottomAnchor ?? stage.bottomAnchor,
            constant: 8
        )

        NSLayoutConstraint.activate(extraConstraints)
        NSLayoutConstraint.activate([
            sheetScroll.topAnchor.constraint(equalTo: glass.contentView.topAnchor),
            sheetScroll.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor),
            sheetScroll.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor),
            sheetScroll.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
            bodyFillsViewport,
            bodyHugsViewport,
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
            errorTop,
            errorBottom,
            aliasTopSpring,
            aliasCollapsedHeight,
            ruleToAlias,
            badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            headerLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            headerLabel.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            headerLabel.trailingAnchor.constraint(lessThanOrEqualTo: headerAccessories.leadingAnchor, constant: -10),
            headerAccessories.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            headerAccessories.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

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
            aliasTokenField.topAnchor.constraint(greaterThanOrEqualTo: triggerField.bottomAnchor, constant: 6),
            aliasTokenField.topAnchor.constraint(greaterThanOrEqualTo: groupPopup.bottomAnchor, constant: 6),
            aliasTokenField.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            aliasTokenField.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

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
            aiTransformPopup.widthAnchor.constraint(greaterThanOrEqualToConstant: 136),
            aiTransformPopup.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, multiplier: 0.42),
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
            delimiterModeRow.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            delimiterModeRow.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            delimiterModeRow.bottomAnchor.constraint(equalTo: caseModeRow.topAnchor, constant: -6),
            caseModeRow.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            // One caption column, so the two menus below each other line up.
            caseModeCaption.widthAnchor.constraint(equalTo: delimiterModeCaption.widthAnchor),
            caseModeRow.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            caseModeRow.bottomAnchor.constraint(equalTo: behaviorCaption.topAnchor, constant: -8),
            behaviorCaption.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            behaviorCaption.bottomAnchor.constraint(equalTo: chipsRow.topAnchor, constant: -6),
            chipsRow.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            // The trailing edge is the whole point: it is the width the chips wrap at.
            chipsRow.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),

            tagErrorStrip.leadingAnchor.constraint(equalTo: titleField.leadingAnchor),
            tagErrorStrip.trailingAnchor.constraint(equalTo: titleField.trailingAnchor),
            tagErrorStrip.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),

            // §3: in the pinned footer, so a save error stays on screen wherever the form is
            // scrolled. It grows upwards and takes the space from the form.
            errorLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 20),
            errorLabel.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -20),

            hairline.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),
            hairline.bottomAnchor.constraint(equalTo: cancelButton.topAnchor, constant: -10),

            hintStack.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 20),
            hintStack.centerYAnchor.constraint(equalTo: cancelButton.centerYAnchor),

            savingStatusStack.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 20),
            savingStatusStack.centerYAnchor.constraint(equalTo: cancelButton.centerYAnchor),
            savingStatusStack.trailingAnchor.constraint(lessThanOrEqualTo: cancelButton.leadingAnchor, constant: -10),

            cancelButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -10),
            cancelButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -14),
            saveButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -20),
            saveButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -14)
        ])

        lastTextLength = (replacementView.string as NSString).length
        stage.updateTrigger(triggerField.stringValue)
        applyGuideVisibility()
        refreshAliasSectionVisibility(isAllowed: false)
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
        composerMinimumHeightConstraint?.constant = snapshot.scaled(SnippetEditorSheet.composerMinimumHeight)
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

    override func viewDidLayout() {
        super.viewDidLayout()
        // The panel width follows the text size, so the wrap widths follow the panel.
        let ruleWidth = triggerRuleLabel.alignmentRect(forFrame: triggerRuleLabel.frame).width
        if ruleWidth > 0, abs(triggerRuleLabel.preferredMaxLayoutWidth - ruleWidth) > 0.5 {
            triggerRuleLabel.preferredMaxLayoutWidth = ruleWidth
        }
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
        if !aliasTokenField.isHidden {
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
        let chipsSection: [NSView] = chipsRow?.arrangedViews ?? [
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
